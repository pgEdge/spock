/*-------------------------------------------------------------------------
 *
 * spock_apply_heap.c
 *             spock apply functions using heap api
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 * IDENTIFICATION
 *		  spock_apply_heap.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "miscadmin.h"
#include "libpq-fe.h"
#include "pgstat.h"

#include "access/commit_ts.h"
#include "access/htup_details.h"
#include "access/xact.h"

#include "catalog/index.h"
#include "catalog/namespace.h"

#include "commands/dbcommands.h"
#include "commands/sequence.h"
#include "commands/tablecmds.h"

#include "access/tableam.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "executor/executor.h"
#include "executor/nodeModifyTable.h"

#include "libpq/pqformat.h"

#include "mb/pg_wchar.h"

#include "nodes/makefuncs.h"
#include "nodes/parsenodes.h"

#include "optimizer/clauses.h"
#include "optimizer/optimizer.h"

#include "parser/parse_relation.h"

#include "replication/origin.h"
#include "replication/reorderbuffer.h"
#include "replication/logicalrelation.h"

#include "rewrite/rewriteHandler.h"

#include "storage/ipc.h"
#include "storage/lmgr.h"
#include "storage/proc.h"

#include "tcop/pquery.h"
#include "tcop/utility.h"

#include "utils/attoptcache.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/snapmgr.h"

#include "spock_common.h"
#include "spock_conflict.h"
#if PG_VERSION_NUM >= 180000
#include "spock_conflict_stat.h"
#endif
#include "spock_executor.h"
#include "spock_injection.h"
#include "spock_node.h"
#include "spock_proto_native.h"
#include "spock_queue.h"
#include "spock_relcache.h"
#include "spock_repset.h"
#include "spock_rpc.h"
#include "spock_sync.h"
#include "spock_worker.h"
#include "spock_apply_heap.h"
#include "spock_apply.h"
#include "spock_exception_handler.h"
#include "spock.h"

typedef struct ApplyExecutionData
{
	EState	   *estate;			/* executor state, used to track resources */

	SpockRelation *targetRel;	/* replication target rel */
	ResultRelInfo *targetRelInfo;	/* ResultRelInfo for same */
} ApplyExecutionData;

typedef struct ApplyExecState
{
	EState	   *estate;
	EPQState	epqstate;
	ResultRelInfo *resultRelInfo;
	TupleTableSlot *slot;
} ApplyExecState;

#define TTS_TUP(slot) (((HeapTupleTableSlot *)slot)->tuple)

#ifndef NO_LOG_OLD_VALUE
static void build_delta_tuple(SpockRelation *rel, SpockTupleData *oldtup,
							  SpockTupleData *newtup, SpockTupleData *deltatup,
							  TupleTableSlot *localslot);
#endif
static bool physatt_in_attmap(SpockRelation *rel, int attid);

/*
 * Executor state preparation for evaluation of constraint expressions,
 * indexes and triggers for the specified relation.
 *
 * Note that the caller must open and close any indexes to be updated.
 */
static ApplyExecutionData *
create_edata_for_relation(SpockRelation *rel)
{
	ApplyExecutionData *edata;
	EState	   *estate;
	RangeTblEntry *rte;
	List	   *perminfos = NIL;
	ResultRelInfo *resultRelInfo;

	edata = (ApplyExecutionData *) palloc0(sizeof(ApplyExecutionData));
	edata->targetRel = rel;

	edata->estate = estate = CreateExecutorState();

	rte = makeNode(RangeTblEntry);
	rte->rtekind = RTE_RELATION;
	rte->relid = RelationGetRelid(rel->rel);
	rte->relkind = rel->rel->rd_rel->relkind;
	rte->rellockmode = AccessShareLock;

	addRTEPermissionInfo(&perminfos, rte);

	ExecInitRangeTable(estate, list_make1(rte), perminfos);

	edata->targetRelInfo = resultRelInfo = makeNode(ResultRelInfo);

	/*
	 * Use Relation opened by logicalrep_rel_open() instead of opening it
	 * again.
	 */
	InitResultRelInfo(resultRelInfo, rel->rel, 1, NULL, 0);

	/*
	 * We put the ResultRelInfo in the es_opened_result_relations list, even
	 * though we don't populate the es_result_relations array.  That's a bit
	 * bogus, but it's enough to make ExecGetTriggerResultRel() find them.
	 *
	 * ExecOpenIndices() is not called here either, each execution path doing
	 * an apply operation being responsible for that.
	 */
	estate->es_opened_result_relations =
		lappend(estate->es_opened_result_relations, resultRelInfo);

	estate->es_output_cid = GetCurrentCommandId(true);

	/* Prepare to catch AFTER triggers. */
	AfterTriggerBeginQuery();

	/* other fields of edata remain NULL for now */

	return edata;
}

/*
 * Finish any operations related to the executor state created by
 * create_edata_for_relation().
 */
static void
finish_edata(ApplyExecutionData *edata)
{
	EState	   *estate = edata->estate;

	/* Handle any queued AFTER triggers. */
	AfterTriggerEndQuery(estate);

	/*
	 * Cleanup.  It might seem that we should call ExecCloseResultRelations()
	 * here, but we intentionally don't.  It would close the rel we added to
	 * es_opened_result_relations above, which is wrong because we took no
	 * corresponding refcount.  We rely on ExecCleanupTupleRouting() to close
	 * any other relations opened during execution.
	 */
	ExecResetTupleTable(estate->es_tupleTable, false);
	FreeExecutorState(estate);
	pfree(edata);
}

/*
 * Executes default values for columns for which we can't map to remote
 * relation columns.
 *
 * This allows us to support tables which have more columns on the downstream
 * than on the upstream.
 */
static void
slot_fill_defaults(SpockRelation *rel, EState *estate,
				   TupleTableSlot *slot)
{
	TupleDesc	desc = RelationGetDescr(rel->rel);
	int			num_phys_attrs = desc->natts;
	int			i;
	int			attnum,
				num_defaults = 0;
	int		   *defmap;
	ExprState **defexprs;
	ExprContext *econtext;

	econtext = GetPerTupleExprContext(estate);

	/* We got all the data via replication, no need to evaluate anything. */
	if (num_phys_attrs == rel->natts)
		return;

	defmap = (int *) palloc(num_phys_attrs * sizeof(int));
	defexprs = (ExprState **) palloc(num_phys_attrs * sizeof(ExprState *));

	for (attnum = 0; attnum < num_phys_attrs; attnum++)
	{
		Expr	   *defexpr;

		if (TupleDescAttr(desc, attnum)->attisdropped || TupleDescAttr(desc, attnum)->attgenerated)
			continue;

		if (physatt_in_attmap(rel, attnum))
			continue;

		defexpr = (Expr *) build_column_default(rel->rel, attnum + 1);

		if (defexpr != NULL)
		{
			/* Run the expression through planner */
			defexpr = expression_planner(defexpr);

			/* Initialize executable expression in copycontext */
			defexprs[num_defaults] = ExecInitExpr(defexpr, NULL);
			defmap[num_defaults] = attnum;
			num_defaults++;
		}
	}

	for (i = 0; i < num_defaults; i++)
		slot->tts_values[defmap[i]] =
			ExecEvalExpr(defexprs[i], econtext, &slot->tts_isnull[defmap[i]]);
}

/*
 * Store tuple data into slot.
 *
 * Incoming data can be either text or binary format.
 */
static void
slot_store_data(TupleTableSlot *slot, SpockRelation *rel,
				SpockTupleData *tupleData)
{
	int			natts = slot->tts_tupleDescriptor->natts;
	int			i;

	ExecClearTuple(slot);
	memset(slot->tts_values, 0, natts * sizeof(Datum));
	memset(slot->tts_isnull, 1, natts * sizeof(bool));

	/* Call the "in" function for each non-dropped, non-null attribute */
	for (i = 0; i < rel->natts; i++)
	{
		int			remoteattnum = rel->attmap[i];
		Form_pg_attribute att = TupleDescAttr(slot->tts_tupleDescriptor, remoteattnum);

		Assert(remoteattnum < natts);
		if (!tupleData->nulls[remoteattnum])
		{
			/*
			 * Fill in the Datum for this attribute
			 */
			slot->tts_values[att->attnum - 1] = tupleData->values[remoteattnum];
			slot->tts_isnull[att->attnum - 1] = false;
		}
		else
		{
			/*
			 * Set the attribute to NULL
			 */
			slot->tts_isnull[att->attnum - 1] = true;
		}
	}

	ExecStoreVirtualTuple(slot);
}

#ifndef NO_LOG_OLD_VALUE

/*
 * Store tuple data into slot from HeapTuple.  Only delta apply needs it.
 */
static void
slot_store_htup(TupleTableSlot *slot, SpockRelation *rel,
				HeapTuple htup)
{
	int			natts = slot->tts_tupleDescriptor->natts;
	int			i;

	ExecClearTuple(slot);
	memset(slot->tts_values, 0, natts * sizeof(Datum));
	memset(slot->tts_isnull, 1, natts * sizeof(bool));

	/* Call the "in" function for each non-dropped, non-null attribute */
	for (i = 0; i < rel->natts; i++)
	{
		int			remoteattnum = rel->attmap[i];
		Form_pg_attribute att = TupleDescAttr(slot->tts_tupleDescriptor, remoteattnum);

		Assert(remoteattnum < natts);
		slot->tts_values[att->attnum - 1] = heap_getattr(htup, remoteattnum + 1,
														 slot->tts_tupleDescriptor,
														 &slot->tts_isnull[remoteattnum]);
	}

	ExecStoreVirtualTuple(slot);
}
#endif							/* NO_LOG_OLD_VALUE */

/*
 * Replace updated columns with data from the SpockTupleData struct.
 * This is somewhat similar to heap_modify_tuple but also calls the type
 * input functions on the user data.
 *
 * "slot" is filled with a copy of the tuple in "srcslot", replacing
 * columns provided in "tupleData" and leaving others as-is.
 *
 * Caution: unreplaced pass-by-ref columns in "slot" will point into the
 * storage for "srcslot".  This is OK for current usage, but someday we may
 * need to materialize "slot" at the end to make it independent of "srcslot".
 */
static void
slot_modify_data(TupleTableSlot *slot, TupleTableSlot *srcslot,
				 SpockRelation *rel,
				 SpockTupleData *tupleData)
{
	int			natts = slot->tts_tupleDescriptor->natts;
	int			i;

	/* We'll fill "slot" with a virtual tuple, so we must start with ... */
	ExecClearTuple(slot);

	/*
	 * Copy all the column data from srcslot, so that we'll have valid values
	 * for unreplaced columns.
	 */
	Assert(natts == srcslot->tts_tupleDescriptor->natts);
	slot_getallattrs(srcslot);
	memcpy(slot->tts_values, srcslot->tts_values, natts * sizeof(Datum));
	memcpy(slot->tts_isnull, srcslot->tts_isnull, natts * sizeof(bool));

	/* Call the "in" function for each replaced attribute */
	for (i = 0; i < rel->natts; i++)
	{
		int			remoteattnum = rel->attmap[i];
		Form_pg_attribute att = TupleDescAttr(slot->tts_tupleDescriptor, remoteattnum);

		Assert(remoteattnum < natts);

		/* skip if a column is unchanged */
		if (!tupleData->changed[remoteattnum])
			continue;

		if (!tupleData->nulls[remoteattnum])
		{
			/* Use the value from the NEW remote tuple */
			slot->tts_values[att->attnum - 1] = tupleData->values[remoteattnum];
			slot->tts_isnull[att->attnum - 1] = false;
		}
		else
		{
			/* Set the value to NULL */
			slot->tts_isnull[att->attnum - 1] = true;
		}
	}

	/* And finally, declare that "slot" contains a valid virtual tuple */
	ExecStoreVirtualTuple(slot);
}

/*
 * Try to find a tuple received from the publication side (in 'remoteslot') in
 * the corresponding local relation using either replica identity index,
 * primary key, index or if needed, sequential scan.
 *
 * Local tuple, if found, is returned in '*localslot'.
 */
static bool
FindReplTupleInLocalRel(ApplyExecutionData *edata, Relation localrel,
						Oid localidxoid,
						TupleTableSlot *remoteslot,
						TupleTableSlot **localslot,
						bool is_insert_stmt)
{
	EState	   *estate = edata->estate;
	bool		found = false;

	*localslot = table_slot_create(localrel, &estate->es_tupleTable);

	if (OidIsValid(localidxoid))
	{
#if PG_VERSION_NUM >= 160000	/* GetRelationIdentityOrPK() added in PG16 */
#ifdef USE_ASSERT_CHECKING
		Relation	idxrel = index_open(localidxoid, AccessShareLock);

		/* Index must be PK, or RI */
		Assert(GetRelationIdentityOrPK(localrel) == localidxoid);
		index_close(idxrel, AccessShareLock);
#endif
#endif

#if PG_VERSION_NUM >= 190000

		/*
		 * Since PG 19 the caller tells whether the first index match can be
		 * taken without comparing it to the search slot (upstream
		 * 2f7bf51b7b). localidxoid is the replica identity index recorded in
		 * the relation map, so it can.  Back branches kept the old signature.
		 */
		found = RelationFindReplTupleByIndex(localrel, localidxoid, true,
											 LockTupleExclusive,
											 remoteslot, *localslot);
#else
		found = RelationFindReplTupleByIndex(localrel, localidxoid,
											 LockTupleExclusive,
											 remoteslot, *localslot);
#endif
	}
	else
	{
		/*
		 * If we don't have a replica identity index, we must use the
		 * RelationFindReplTupleSeq() function to find the tuple. However, for
		 * INSERT statements, if there is no PK or RI, we do not need to find
		 * the tuple using sequential scan.
		 */
		if (!is_insert_stmt)
		{
			found = RelationFindReplTupleSeq(localrel, LockTupleExclusive,
											 remoteslot, *localslot);
		}
	}

	return found;
}

/*
 * Find a matching tuple using all usable unique indexes (excluding PK and RI
 * indexes)
 *
 * Fallback for INSERT conflict resolution when PK/RI indexes do not match.
 * Iterates over the indexes already opened and locked by ExecOpenIndices so
 * the apply path does not re-open and re-lock every index per row.
 */
static bool
FindReplTupleByUCIndex(ApplyExecutionData *edata,
					   Relation localrel,
					   TupleTableSlot *remoteslot,
					   TupleTableSlot **localslot,
					   Oid *indexoid)
{
	ResultRelInfo *relinfo;
	int			i;
	bool		found = false;

	if (!check_all_uc_indexes)
		elog(ERROR, "spock.check_all_uc_indexes must be enabled to call this function");

	*indexoid = InvalidOid;
	relinfo = edata->targetRelInfo;

	for (i = 0; i < relinfo->ri_NumIndices; i++)
	{
		Relation	idxrel = relinfo->ri_IndexRelationDescs[i];

		if (!IsIndexUsableForInsertConflict(idxrel))
			continue;

		found = SpockRelationFindReplTupleByIndex(edata->estate, localrel, idxrel,
												  LockTupleExclusive,
												  remoteslot, *localslot);
		if (found)
		{
			*indexoid = RelationGetRelid(idxrel);
			break;
		}
	}

	return found;
}

void
spock_apply_heap_begin(void)
{
	return;
}

void
spock_apply_heap_commit(void)
{
}

static bool
physatt_in_attmap(SpockRelation *rel, int attid)
{
	AttrNumber	i;

	for (i = 0; i < rel->natts; i++)
		if (rel->attmap[i] == attid)
			return true;

	return false;
}


#ifndef NO_LOG_OLD_VALUE

static void
build_delta_tuple(SpockRelation *rel, SpockTupleData *oldtup,
				  SpockTupleData *newtup,
				  SpockTupleData *deltatup,
				  TupleTableSlot *localslot)
{
	TupleDesc	tupdesc = RelationGetDescr(rel->rel);
	int			attidx;
	Datum		loc_value;
	Datum		result;
	bool		loc_isnull;

	Assert(rel->natts <= tupdesc->natts);
	memset(deltatup->values, 0, tupdesc->natts * sizeof(Datum));
	memset(deltatup->nulls, 1, tupdesc->natts * sizeof(bool));

	for (attidx = 0; attidx < rel->natts; attidx++)
	{
		int			remoteattnum = rel->attmap[attidx];

		Assert(remoteattnum < tupdesc->natts);
		if (rel->delta_apply_functions[remoteattnum] == InvalidOid)
		{
			deltatup->values[remoteattnum] = 0xdeadbeef;
			deltatup->nulls[remoteattnum] = true;
			deltatup->changed[remoteattnum] = false;
			continue;
		}

		/*
		 * Column is marked LOG_OLD_VALUE=true. We use that as flag to apply
		 * the delta between the remote old and new instead of the plain new
		 * value.
		 *
		 * To perform the actual delta math we need the functions behind the
		 * '+' and '-' operators for the data type.
		 *
		 * XXX: This is currently hardcoded for the builtin data types we
		 * support. Ideally we would lookup those operators in the system
		 * cache, but that isn't straight forward and we get into all sorts of
		 * trouble when it comes to user defined data types and the search
		 * path.
		 */

		if (oldtup->nulls[remoteattnum])
		{
			/*
			 * This is a special case. Columns for delta apply need to be
			 * marked NOT NULL and LOG_OLD_VALUE=true. During this remote
			 * UPDATE LOG_OLD_VALUE setting was false. We use this as a flag
			 * to force plain NEW value application. This is useful in case a
			 * server ever gets out of sync.
			 */
			deltatup->values[remoteattnum] = newtup->values[remoteattnum];
			deltatup->nulls[remoteattnum] = false;
			deltatup->changed[remoteattnum] = true;
		}
		else
		{
			loc_value = heap_getattr(TTS_TUP(localslot), remoteattnum + 1, tupdesc,
									 &loc_isnull);

			result = OidFunctionCall3Coll(rel->delta_apply_functions[remoteattnum],
										  InvalidOid, oldtup->values[remoteattnum],
										  newtup->values[remoteattnum], loc_value);
			deltatup->values[remoteattnum] = result;
			deltatup->nulls[remoteattnum] = false;
			deltatup->changed[remoteattnum] = true;
		}
	}
}
#endif							/* NO_LOG_OLD_VALUE */


/**
 * This is called when there is a potential conflict that may be able to be resolved
 * according to resolution rules
 */
static bool
spock_handle_conflict_and_apply(SpockRelation *rel, EState *estate,
								TupleTableSlot *localslot, TupleTableSlot *remoteslot,
								SpockTupleData *oldtup, SpockTupleData *newtup,
								ResultRelInfo *relinfo, EPQState *epqstate,
								Oid idxused,
								bool is_insert)
{
	TransactionId xmin;
	TimestampTz local_ts;
	RepOriginId local_origin;
	bool		local_origin_found;
	bool		apply;
	HeapTuple	applytuple;
	HeapTuple	local_tuple;
	HeapTuple	remotetuple;
	SpockConflictResolution resolution;
	bool		is_delta_apply = false;
	bool		clear_remoteslot = false;
	bool		clear_localslot = false;
	MemoryContext oldctx;
	SpockExceptionLog *exception_log = &exception_log_ptr[my_exception_log_index];

	/*
	 * Fetch the contents of the local slot and store it in the error log
	 */
	local_tuple = ExecFetchSlotHeapTuple(localslot, true, &clear_localslot);
	oldctx = MemoryContextSwitchTo(MessageContext);
	exception_log->local_tuple = heap_copytuple(local_tuple);
	MemoryContextSwitchTo(oldctx);

	/* Process and store remote tuple in the slot */
	oldctx = MemoryContextSwitchTo(GetPerTupleMemoryContext(estate));
	remotetuple = ExecFetchSlotHeapTuple(remoteslot, true,
										 &clear_remoteslot);
	MemoryContextSwitchTo(oldctx);

	local_origin_found = get_tuple_origin(rel, TTS_TUP(localslot),
										  &(localslot->tts_tid), &xmin,
										  &local_origin, &local_ts);

	apply = try_resolve_conflict(rel->rel, TTS_TUP(localslot),
								 remotetuple, &applytuple,
								 local_origin, local_ts,
								 &resolution);

	/*
	 * If remote tuple won we go forward with that as a base.
	 */
	if (apply && applytuple == remotetuple)
	{
		slot_modify_data(remoteslot, localslot, rel, newtup);
	}

	/*
	 * See if we need to log any conflict to the server log and
	 * spock.resolutions Calling this does not necessarily mean that there is
	 * a conflict
	 */
	spock_report_conflict(is_insert ? SPOCK_CT_INSERT_EXISTS : SPOCK_CT_UPDATE_EXISTS,
						  rel, TTS_TUP(localslot), oldtup,
						  remotetuple, applytuple, resolution,
						  xmin, local_origin_found, local_origin,
						  local_ts, idxused);

#ifndef NO_LOG_OLD_VALUE
	if (rel->has_delta_columns)
	{
		SpockTupleData deltatup;
		HeapTuple	currenttuple;

		/*
		 * Depending on previous conflict resolution our final NEW tuple will
		 * be based on either the incoming remote tuple or the existing local
		 * one and then the delta processing on top of that.
		 */
		if (apply)
		{
			currenttuple = ExecFetchSlotHeapTuple(remoteslot, true,
												  &clear_remoteslot);
		}
		else
		{
			currenttuple = ExecFetchSlotHeapTuple(localslot, true,
												  &clear_localslot);
		}
		oldctx = MemoryContextSwitchTo(GetPerTupleMemoryContext(estate));
		build_delta_tuple(rel, oldtup, newtup, &deltatup, localslot);
		if (!apply)
		{
			/*
			 * We are overriding apply=false because of delta apply.
			 */
			apply = true;
			is_delta_apply = true;

			/* Count the DCA event in stats */
			handle_stats_counter(rel->rel, MyApplyWorker->subid,
								 SPOCK_STATS_DCA_COUNT, 1);
		}
		applytuple = heap_modify_tuple(currenttuple,
									   RelationGetDescr(rel->rel),
									   deltatup.values,
									   deltatup.nulls,
									   deltatup.changed);
		MemoryContextSwitchTo(oldctx);
		slot_store_htup(remoteslot, rel, applytuple);
	}
#endif							/* NO_LOG_OLD_VALUE */

	/*
	 * Finally do the actual tuple update if needed.
	 */
	if (apply)
	{
		UserContext ucxt;
		ResourceOwner save_resowner = NULL;

		/* Make sure that any user-supplied code runs as the table owner. */
		SwitchToUntrustedUser(rel->rel->rd_rel->relowner, &ucxt);

		/*
		 * If this is a forced delta-apply we execute it in a subtransaction
		 * and record the local_ts & local_origin for CommitTsData override.
		 *
		 * Inside the subtransaction we redirect CurrentResourceOwner to
		 * TopTransactionResourceOwner for the executor call.  Without this,
		 * TupleDesc refs acquired by the executor are registered under the
		 * SubTxn and force-released at ReleaseCurrentSubTransaction(),
		 * causing "tupdesc reference not owned by TopTransaction" during
		 * ExecResetTupleTable.  Restored before ReleaseCurrentSubTransaction
		 * so the assertion holds, and inside PG_CATCH before re-throw so any
		 * outer error handler sees a sane state.
		 */
		if (is_delta_apply)
		{
			BeginInternalSubTransaction("SpockDeltaApply");
			save_resowner = CurrentResourceOwner;
			CurrentResourceOwner = TopTransactionResourceOwner;
		}

		EvalPlanQualSetSlot(epqstate, remoteslot);

		PG_TRY();
		{
			ExecSimpleRelationUpdate(relinfo, estate, epqstate,
									 localslot, remoteslot);
		}
		PG_CATCH();
		{
			if (is_delta_apply)
				CurrentResourceOwner = save_resowner;

			/*
			 * If the UPDATE's new values violated a unique constraint, report
			 * it as an update_exists conflict before re-throwing. This
			 * matches PG18 native conflict detection behavior.
			 *
			 * We cannot safely call spock_report_conflict() here because the
			 * executor may have invalidated tuple slot data during its
			 * partial execution.  Use a simple elog that is similar instead
			 */
			if (!is_insert)
			{
				ErrorData  *edata;

				MemoryContextSwitchTo(MessageContext);
				edata = CopyErrorData();

				if (edata->sqlerrcode == ERRCODE_UNIQUE_VIOLATION)
				{
					elog(spock_conflict_log_level,
						 "CONFLICT: detected %s on %s.%s: %s",
						 SpockConflictTypeName(SPOCK_CT_UPDATE_EXISTS),
						 rel->nspname,
						 RelationGetRelationName(rel->rel),
						 edata->message);
#if PG_VERSION_NUM >= 180000
					spock_stat_report_subscription_conflict(
															MyApplyWorker->subid, SPOCK_CT_UPDATE_EXISTS);
#endif
				}
				FreeErrorData(edata);
			}
			PG_RE_THROW();
		}
		PG_END_TRY();

		if (is_delta_apply)
		{
			CurrentResourceOwner = save_resowner;
			SubTransactionIdSetCommitTsData(GetCurrentTransactionId(),
											local_ts, local_origin);
			ReleaseCurrentSubTransaction();
		}

		RestoreUserContext(&ucxt);
	}

	if (clear_remoteslot)
		ExecClearTuple(remoteslot);
	if (clear_localslot)
		ExecClearTuple(localslot);

	return apply;
}

static inline Datum
zero_datum_for_type(Oid typid)
{
	switch (typid)
	{
		case INT2OID:
			return Int16GetDatum(0);
		case INT4OID:
			return Int32GetDatum(0);
		case INT8OID:
			return Int64GetDatum(0);
		case FLOAT4OID:
			return Float4GetDatum(0);
		case FLOAT8OID:
			return Float8GetDatum(0);
		case NUMERICOID:
			return DirectFunctionCall1(int4_numeric, Int32GetDatum(0));
		case MONEYOID:
			return Int64GetDatum(0);
	}

	return (Datum) 0;
}

static void
init_tuple_with_defaults(SpockTupleData *oldtup, TupleDesc tupdesc)
{
	for (int i = 0; i < tupdesc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(tupdesc, i);

		if (att->attisdropped)
			continue;

		oldtup->values[i] = zero_datum_for_type(att->atttypid);
		oldtup->nulls[i] = false;
		oldtup->changed[i] = false;
	}
}

/*
 * How many times an applied INSERT may go round the "store speculatively, lose
 * the race, look the winner up, resolve" loop.  Two passes resolve an ordinary
 * race, and a third covers the winner being deleted in between.
 *
 * The arbiter reports a conflict without waiting for the competing inserter
 * (see spock_speculative_insert), so after each lost race the loop waits for
 * in-progress holders of the key itself (spock_wait_for_key_holders) before
 * it starts the next pass, instead of relying on the lookup to wait for them.
 * A holder that commits on an index the lookup searches is found by the next
 * pass and resolved.  One that commits on an index the lookup does not search
 * can never be found that way, so the wait raises the duplicate key at once,
 * naming the local row, rather than spend the remaining passes on it.
 *
 * The wait has no bound of its own.  A local transaction that holds the key
 * and stays open -- idle in transaction, say -- holds the apply worker up for
 * as long as it lives, and every change queued behind this one waits too.  The
 * plain insert after the last pass would block the same way, so the hazard is
 * not new, but now any lost race can reach it, not only the last one.  What
 * bounds it is lock_timeout on the apply worker, which apply_work() treats as
 * a transient error and retries, or idle_in_transaction_session_timeout on
 * the local side; a deadlock with the holder is broken by the deadlock
 * detector as usual.
 */
#define SPOCK_SPECULATIVE_MAX_ATTEMPTS			3

/*
 * spock_prepare_insert_tuple
 *		Run everything ExecSimpleRelationInsert() would run before storing a
 *		tuple: BEFORE ROW INSERT triggers, stored generated columns and the
 *		relation's constraints.
 *
 * Returns false if a trigger asked for the row to be skipped, in which case
 * the caller must not store it.
 *
 * Mirrors the preamble of ExecSimpleRelationInsert(), which the speculative
 * path cannot call because it stores the tuple itself.  Keep the two in step.
 */
static bool
spock_prepare_insert_tuple(ApplyExecutionData *edata, TupleTableSlot *slot)
{
	ResultRelInfo *relinfo = edata->targetRelInfo;
	EState	   *estate = edata->estate;
	Relation	rel = relinfo->ri_RelationDesc;

	/* For now we support only tables. */
	Assert(rel->rd_rel->relkind == RELKIND_RELATION);

	CheckCmdReplicaIdentity(rel, CMD_INSERT);

	/* BEFORE ROW INSERT Triggers */
	if (relinfo->ri_TrigDesc &&
		relinfo->ri_TrigDesc->trig_insert_before_row)
	{
		if (!SPKExecBRInsertTriggers(estate, relinfo, slot))
			return false;		/* "do nothing" */
	}

	/* Compute stored generated columns */
	if (rel->rd_att->constr &&
		rel->rd_att->constr->has_generated_stored)
		ExecComputeStoredGenerated(relinfo, estate, slot, CMD_INSERT);

	/* Check the constraints of the tuple */
	if (rel->rd_att->constr)
		ExecConstraints(relinfo, slot, estate);
	if (rel->rd_rel->relispartition)
		ExecPartitionCheck(relinfo, slot, estate, true);

	return true;
}

/*
 * spock_speculative_insert
 *		Store the tuple, asking the arbiter indexes to report a duplicate key
 *		back to us instead of raising an error.
 *
 * Returns true if the tuple was stored.  Returns false if one of the arbiter
 * indexes already holds this key; nothing remains stored in that case - the
 * speculative tuple has been super-deleted - and the caller is expected to
 * look the conflicting row up and hand it to conflict resolution.
 *
 * Caller must have prepared the tuple (spock_prepare_insert_tuple) and must
 * pass a non-empty arbiter list.
 */
static bool
spock_speculative_insert(ApplyExecutionData *edata, TupleTableSlot *slot,
						 List *arbiterIndexes)
{
	ResultRelInfo *relinfo = edata->targetRelInfo;
	EState	   *estate = edata->estate;
	List	   *recheckIndexes;
	uint32		specToken;
	bool		specConflict = false;

	Assert(arbiterIndexes != NIL);

	/*
	 * Take the token first: a local writer that reaches our index entry
	 * before we decide waits on the token rather than on our transaction,
	 * which carries a whole remote transaction and can run long.  If we lose
	 * and super-delete, the writer goes on at once; if we confirm, it ends up
	 * waiting on our transaction all the same.
	 */
	specToken = SpeculativeInsertionLockAcquire(GetCurrentTransactionId());

	/*
	 * Not estate->es_output_cid: that predates the BEFORE triggers, which may
	 * have run SQL of their own and moved the counter on.
	 */
	table_tuple_insert_speculative(relinfo->ri_RelationDesc, slot,
								   GetCurrentCommandId(true), 0, NULL,
								   specToken);

	/*
	 * noDupErr makes this a UNIQUE_CHECK_PARTIAL check: the AM reports a
	 * conflicting entry as soon as it sees one that is live or in progress,
	 * without waiting to learn whether its inserter commits.  A conflict here
	 * therefore means only that somebody holds the key -- committed or not.
	 * The caller waits for the holder (spock_wait_for_key_holders), and must
	 * do so after we have super-deleted our tuple below, not while it still
	 * sits in the index.
	 */
	recheckIndexes = ExecInsertIndexTuples(relinfo, slot, estate,
										   false,	/* update */
										   true,	/* noDupErr */
										   &specConflict,
										   arbiterIndexes,
										   false /* onlySummarizing */ );

	/* Confirm the tuple, or kill it if we lost the race. */
	table_tuple_complete_speculative(relinfo->ri_RelationDesc, slot, specToken,
									 !specConflict);

	/* Wake anyone waiting on the decision we just made. */
	SpeculativeInsertionLockRelease(GetCurrentTransactionId());

	if (specConflict)
	{
		list_free(recheckIndexes);
		return false;
	}

	/* AFTER ROW INSERT Triggers */
	SPKExecARInsertTriggers(estate, relinfo, slot, recheckIndexes);
	list_free(recheckIndexes);

	return true;
}

/*
 * spock_lookup_searches_index
 *		Can the lookup at the top of the apply-insert loop find a row that
 *		holds a key in this index?
 *
 * It searches the replica identity index, if there is one, plus every other
 * usable unique index when spock.check_all_uc_indexes is on
 * (FindReplTupleByUCIndex).  Without a replica identity index an applied
 * INSERT does no sequential scan (see FindReplTupleInLocalRel), so nothing
 * else is searched.
 */
static bool
spock_lookup_searches_index(ApplyExecutionData *edata, Relation idxrel)
{
	Oid			idxoid = edata->targetRel->idxoid;

	if (OidIsValid(idxoid) && RelationGetRelid(idxrel) == idxoid)
		return true;

	return check_all_uc_indexes && IsIndexUsableForInsertConflict(idxrel);
}

/*
 * spock_report_unreachable_holder
 *		Raise the duplicate key held by a local row that the lookup cannot
 *		find, naming that row.
 *
 * The error matches the one the index would raise on a plain insert, with
 * the holder's TID added, and the holder goes to the exception log as the
 * local tuple, as conflict resolution would have put it there.
 */
static void
spock_report_unreachable_holder(ApplyExecutionData *edata,
								TupleTableSlot *slot, Relation idxrel,
								IndexInfo *ii, ItemPointer conflictTid)
{
	Relation	rel = edata->targetRelInfo->ri_RelationDesc;
	EState	   *estate = edata->estate;
	SpockExceptionLog *exception_log = &exception_log_ptr[my_exception_log_index];
	TupleTableSlot *localslot;
	Datum		values[INDEX_MAX_KEYS];
	bool		isnull[INDEX_MAX_KEYS];
	char	   *keydesc;

	/*
	 * The holder has committed, or is our own transaction's row, so any
	 * snapshot that sees its TID will do.
	 */
	localslot = table_slot_create(rel, &estate->es_tupleTable);
	if (table_tuple_fetch_row_version(rel, conflictTid, SnapshotAny, localslot))
	{
		bool		shouldFree;
		HeapTuple	tuple = ExecFetchSlotHeapTuple(localslot, true, &shouldFree);
		MemoryContext oldctx = MemoryContextSwitchTo(MessageContext);

		exception_log->local_tuple = heap_copytuple(tuple);
		MemoryContextSwitchTo(oldctx);
		if (shouldFree)
			heap_freetuple(tuple);
	}

	GetPerTupleExprContext(estate)->ecxt_scantuple = slot;
	FormIndexDatum(ii, slot, estate, values, isnull);
	keydesc = BuildIndexValueDescription(idxrel, values, isnull);

	ereport(ERROR,
			(errcode(ERRCODE_UNIQUE_VIOLATION),
			 errmsg("duplicate key value violates unique constraint \"%s\"",
					RelationGetRelationName(idxrel)),
			 keydesc ?
			 errdetail("Key %s already exists in local row (%u,%u).",
					   keydesc,
					   ItemPointerGetBlockNumber(conflictTid),
					   ItemPointerGetOffsetNumber(conflictTid)) :
			 errdetail("The key already exists in local row (%u,%u).",
					   ItemPointerGetBlockNumber(conflictTid),
					   ItemPointerGetOffsetNumber(conflictTid)),
			 (!check_all_uc_indexes && IsIndexUsableForInsertConflict(idxrel)) ?
			 errhint("Conflicts on this index are resolved only when spock.check_all_uc_indexes is on.") : 0,
			 errtableconstraint(rel, RelationGetRelationName(idxrel))));
}

/*
 * spock_wait_for_key_holders
 *		Wait for the transactions that hold this tuple's key in the arbiter
 *		indexes to finish.
 *
 * A holder that has committed on an index the lookup searches is left for the
 * next pass to find.  One on an index the lookup does not search would only
 * make the remaining passes lose the same race again, so its duplicate key is
 * raised here -- but only after every arbiter has been waited for, and only
 * if no searched arbiter has a committed holder too.  If one has, the next
 * pass finds that row and hands it to conflict resolution, as before.
 *
 * Every arbiter must be an immediate, valid unique index.
 */
static void
spock_wait_for_key_holders(ApplyExecutionData *edata, TupleTableSlot *slot,
						   List *arbiterIndexes)
{
	ResultRelInfo *relinfo = edata->targetRelInfo;
	EState	   *estate = edata->estate;
	bool		reachable = false;
	Relation	unreachable_idx = NULL;
	IndexInfo  *unreachable_ii = NULL;
	ItemPointerData unreachable_tid;
	int			i;

	Assert(arbiterIndexes != NIL);
	ItemPointerSetInvalid(&unreachable_tid);

	for (i = 0; i < relinfo->ri_NumIndices; i++)
	{
		Relation	idxrel = relinfo->ri_IndexRelationDescs[i];
		IndexInfo  *ii = relinfo->ri_IndexRelationInfo[i];
		Oid			idxoid = RelationGetRelid(idxrel);
		ItemPointerData conflictTid;
		List	   *arbiter;
		bool		keyfree;

		if (!list_member_oid(arbiterIndexes, idxoid))
			continue;

		Assert(ii->ii_Unique);
		Assert(idxrel->rd_index->indimmediate);

		/*
		 * The indexes were opened without the unique-check info that
		 * ExecCheckIndexConstraints() needs: building it for every applied
		 * insert would tax the path that never meets a conflict.  Build it
		 * here, for the arbiters only, and only once.  A temporal unique
		 * constraint already has it as an exclusion constraint.
		 */
		if (ii->ii_UniqueOps == NULL && ii->ii_ExclusionOps == NULL)
		{
			MemoryContext oldctx;

			oldctx = MemoryContextSwitchTo(GetMemoryChunkContext(ii));
			BuildSpeculativeIndexInfo(idxrel, ii);
			MemoryContextSwitchTo(oldctx);
		}

		/*
		 * One arbiter at a time: ExecCheckIndexConstraints() stops at the
		 * first committed holder and does not say on which index it found it.
		 * Before answering, it waits for an in-progress inserter, deleter or
		 * speculative token.
		 */
		arbiter = list_make1_oid(idxoid);
		keyfree = ExecCheckIndexConstraints(relinfo, slot, estate,
											&conflictTid, arbiter);
		list_free(arbiter);

		if (keyfree)
			continue;

		if (spock_lookup_searches_index(edata, idxrel))
			reachable = true;
		else if (unreachable_idx == NULL)
		{
			unreachable_idx = idxrel;
			unreachable_ii = ii;
			ItemPointerCopy(&conflictTid, &unreachable_tid);
		}
	}

	if (unreachable_idx != NULL && !reachable)
		spock_report_unreachable_holder(edata, slot, unreachable_idx,
										unreachable_ii, &unreachable_tid);
}

/*
 * spock_plain_insert
 *		Store the tuple with the indexes left free to raise a duplicate key.
 *
 * The tail of ExecSimpleRelationInsert() without its preamble, for a caller
 * that has already run spock_prepare_insert_tuple() and now wants the index to
 * report the conflict itself.
 */
static void
spock_plain_insert(ApplyExecutionData *edata, TupleTableSlot *slot)
{
	ResultRelInfo *relinfo = edata->targetRelInfo;
	EState	   *estate = edata->estate;
	List	   *recheckIndexes = NIL;

	simple_table_tuple_insert(relinfo->ri_RelationDesc, slot);

	if (relinfo->ri_NumIndices > 0)
		recheckIndexes = ExecInsertIndexTuples(relinfo, slot, estate,
											   false,	/* update */
											   false,	/* noDupErr */
											   NULL,	/* specConflict */
											   NIL, /* arbiterIndexes */
											   false /* onlySummarizing */ );

	SPKExecARInsertTriggers(estate, relinfo, slot, recheckIndexes);
	list_free(recheckIndexes);
}

/* Forward declarations for the TimescaleDB columnstore helpers below. */
static bool spock_rel_is_ts_compressed(Relation rel);
static void spock_decompress_chunk_for_apply(SpockRelation *rel);

/*
 * Handle insert via low level api.
 */
void
spock_apply_heap_insert(SpockRelation *rel, SpockTupleData *newtup)
{
	ApplyExecutionData *edata;

	/*
	 * A TimescaleDB chunk whose rows were moved to its compressed companion
	 * (columnstore) has no ordinary tuple storage: an insert here would land
	 * in the chunk heap, where transparent decompression never looks, and be
	 * silently lost.  Decompress the chunk first, then re-enter against the
	 * row store.
	 */
	if (spock_rel_is_ts_compressed(rel->rel))
	{
		spock_decompress_chunk_for_apply(rel);
		spock_apply_heap_insert(rel, newtup);
		return;
	}
	EState	   *estate;
	TupleTableSlot *remoteslot;
	MemoryContext oldctx;
	UserContext ucxt;

	EPQState	epqstate;
	TupleTableSlot *localslot;
	ResultRelInfo *relinfo;
	List	   *arbiterIndexes;
	bool		found;
	bool		prepared = false;
	bool		done = false;
	int			attempt;
	Oid			idxused;

	/* Initialize the executor state. */
	edata = create_edata_for_relation(rel);
	estate = edata->estate;
	remoteslot = ExecInitExtraTupleSlot(estate,
										RelationGetDescr(rel->rel),
										&TTSOpsVirtual);

	/* update stats */
	handle_stats_counter(rel->rel, MyApplyWorker->subid,
						 SPOCK_STATS_INSERT_COUNT, 1);

	/* Process and store remote tuple in the slot */
	oldctx = MemoryContextSwitchTo(GetPerTupleMemoryContext(estate));
	slot_store_data(remoteslot, rel, newtup);
	slot_fill_defaults(rel, estate, remoteslot);
	MemoryContextSwitchTo(oldctx);

	EvalPlanQualInit(&epqstate, estate, NULL, NIL, -1, NIL);

	/*
	 * No speculative index info: only ExecCheckIndexConstraints() needs it,
	 * and only after a lost race, so spock_wait_for_key_holders() builds it
	 * then.
	 */
	ExecOpenIndices(edata->targetRelInfo, false);
	relinfo = edata->targetRelInfo;

	/*
	 * Empty means nothing can arbitrate and we fall back to a plain insert
	 * below -- not the same as the NIL that ExecInsertIndexTuples() reads as
	 * "every unique index arbitrates".
	 */
	arbiterIndexes = edata->targetRel->arbiterIndexes;

	/*
	 * Look the conflicting row up; if there is none, store ours speculatively
	 * so that the arbiter indexes report a duplicate rather than raise one.
	 * The lookup cannot settle this by itself: it races concurrent local
	 * writers, and it runs before the store in any case, so a row committed
	 * in between is missed either way.
	 */
	for (attempt = 1;; attempt++)
	{
		CHECK_FOR_INTERRUPTS();

		/*
		 * The operator has promised that an applied insert never collides
		 * with a local row, on the replica identity or on any other unique
		 * index.  Take them at their word: there is nothing for the lookup to
		 * find and nothing for the arbiter indexes to report, so store the
		 * tuple the ordinary way.  A promise that does not hold surfaces as
		 * the duplicate key the index raises on its own, which
		 * spock.exception_behaviour then decides what to do with.
		 */
		if (non_conflicting_inserts)
		{
			/* Make sure that any user-supplied code runs as the table owner. */
			SwitchToUntrustedUser(rel->rel->rd_rel->relowner, &ucxt);
			ExecSimpleRelationInsert(edata->targetRelInfo, estate, remoteslot);
			RestoreUserContext(&ucxt);
			break;
		}

		/*
		 * Reset: a previous pass that fell through to
		 * FindReplTupleByUCIndex() and found nothing left this invalid.
		 */
		idxused = edata->targetRel->idxoid;

		/* Find the current local tuple. */
		found = FindReplTupleInLocalRel(edata, relinfo->ri_RelationDesc,
										edata->targetRel->idxoid,
										remoteslot, &localslot,
										true);

		if (check_all_uc_indexes && !found)
		{
			/*
			 * Handle the special case of looking through all unique indexes
			 * defined on the relation.
			 */
			found = FindReplTupleByUCIndex(edata, relinfo->ri_RelationDesc,
										   remoteslot, &localslot, &idxused);
		}

		if (found)
		{
			SpockTupleData oldtup;

			/*
			 * When an INSERT is converted to an UPDATE on conflict, there is
			 * no existing old tuple. In such cases, we simulate an old tuple
			 * by initializing each attribute with a default value of 0 for
			 * supported integral and numeric types.
			 */
			init_tuple_with_defaults(&oldtup, RelationGetDescr(rel->rel));
			spock_handle_conflict_and_apply(rel, estate, localslot, remoteslot,
											&oldtup, newtup, relinfo, &epqstate,
											idxused, true);
			break;
		}
		else
		{
			SpockExceptionLog *exception_log = &exception_log_ptr[my_exception_log_index];

			/*
			 * Clear out any old value for when logging it in the resolutions
			 * table.
			 */
			exception_log->local_tuple = NULL;
		}

		/*
		 * Nothing to arbitrate against: the relation has no valid immediate
		 * unique index.  Store the tuple the ordinary way; a duplicate on a
		 * deferrable or not yet valid unique index is raised, as it always
		 * was.
		 */
		if (arbiterIndexes == NIL)
		{
			/* Make sure that any user-supplied code runs as the table owner. */
			SwitchToUntrustedUser(rel->rel->rd_rel->relowner, &ucxt);
			/* Do the actual INSERT */
			ExecSimpleRelationInsert(edata->targetRelInfo, estate, remoteslot);
			/* Switch back to the original user */
			RestoreUserContext(&ucxt);
			break;
		}

		/*
		 * Triggers and constraint checks run once, on the first attempt: a
		 * BEFORE trigger may have edited the slot, and re-running it for each
		 * lost race would apply its side effects again.
		 */
		if (!prepared)
		{
			bool		proceed;

			/*
			 * As the table owner, like the plain path above: CHECK
			 * constraints, generated columns and partition constraints all
			 * run user code.
			 */
			SwitchToUntrustedUser(rel->rel->rd_rel->relowner, &ucxt);
			proceed = spock_prepare_insert_tuple(edata, remoteslot);
			RestoreUserContext(&ucxt);

			if (!proceed)
				break;			/* trigger said skip the row */
			prepared = true;
		}

		/*
		 * Test hook: this is the window a concurrent local writer exploits,
		 * between the lookup that found nothing and the store that acts on
		 * it.
		 */
		SPOCK_INSERT_CONFLICT_STALL();

		/*
		 * Everything from here to the end of the pass runs user code.  Do it
		 * as the table owner, switching once for the whole pass.
		 */
		SwitchToUntrustedUser(rel->rel->rd_rel->relowner, &ucxt);

		if (spock_speculative_insert(edata, remoteslot, arbiterIndexes))
			done = true;

		/*
		 * Somebody holds one of these keys.  Once the attempts are spent,
		 * store the tuple the ordinary way and let the index raise the
		 * duplicate key.
		 */
		else if (attempt >= SPOCK_SPECULATIVE_MAX_ATTEMPTS)
		{
			spock_plain_insert(edata, remoteslot);
			done = true;
		}

		/*
		 * Wait for the holder to finish before going back to look it up; this
		 * also raises the duplicate key if the holder commits where the
		 * lookup will not find it.
		 */
		else
			spock_wait_for_key_holders(edata, remoteslot, arbiterIndexes);

		RestoreUserContext(&ucxt);

		if (done)
			break;
	}

	/* Cleanup */
	ExecCloseIndices(edata->targetRelInfo);
	EvalPlanQualEnd(&epqstate);
	finish_edata(edata);
}

/*
 * TimescaleDB compressed-chunk apply support.
 *
 * Once a chunk's rows are moved to its compressed companion (columnstore),
 * the plain tuple apply path cannot see them: an UPDATE or DELETE reports
 * "row not found" (dead-lettered) and an INSERT is written to the chunk heap
 * where transparent decompression never looks, so it is silently lost.
 * Detect that state from the TimescaleDB catalog and decompress the chunk
 * before applying, so the change is applied instead of lost.  Controlled by
 * spock.timescaledb_decompress_on_apply (default on; a no-op when TimescaleDB
 * is not installed, because the catalog lookup finds no rows).
 */
static bool
spock_rel_is_ts_compressed(Relation rel)
{
	int			ret;
	bool		compressed = false;

	if (!spock_timescaledb_decompress_on_apply)
		return false;

	/*
	 * TimescaleDB marks a chunk as converted to columnstore with bit 1 of
	 * _timescaledb_catalog.chunk.status; that catalog, not
	 * pg_class.reloptions, is the authoritative marker.  Read it through SPI
	 * so spock does not link against timescaledb (a missing catalog simply
	 * yields no rows), and under a fresh snapshot so a decompress_chunk()
	 * performed earlier in the same apply transaction is already visible:
	 * without it the caller would keep believing the chunk is compressed and
	 * retry forever.
	 */
	if (SPI_connect() != SPI_OK_CONNECT)
		return false;

	PushActiveSnapshot(GetLatestSnapshot());

	{
		StringInfoData	qbuf;

		initStringInfo(&qbuf);
		appendStringInfo(&qbuf,
						 "SELECT 1 FROM _timescaledb_catalog.chunk "
						 "WHERE relid = %u AND status & 1 = 1",
						 RelationGetRelid(rel));
		ret = SPI_execute(qbuf.data, true, 1);
		pfree(qbuf.data);
	}

	PopActiveSnapshot();

	if (ret == SPI_OK_SELECT && SPI_processed > 0)
		compressed = true;

	SPI_finish();

	return compressed;
}

static void
spock_decompress_chunk_for_apply(SpockRelation *rel)
{
	StringInfoData	buf;
	int				ret;

	initStringInfo(&buf);
	appendStringInfo(&buf,
					 "SELECT public.decompress_chunk(%s::regclass)",
					 quote_literal_cstr(quote_qualified_identifier(rel->nspname,
																   RelationGetRelationName(rel->rel))));

	SPI_connect();
	PushActiveSnapshot(GetTransactionSnapshot());
	ret = SPI_execute(buf.data, false, 0);
	PopActiveSnapshot();
	SPI_finish();

	if (ret != SPI_OK_SELECT)
		elog(ERROR, "spock: decompress_chunk(\"%s.%s\") for apply failed (%d)",
			 rel->nspname, RelationGetRelationName(rel->rel), ret);

	elog(LOG, "spock: decompressed TimescaleDB chunk \"%s.%s\" to apply a change",
		 rel->nspname, RelationGetRelationName(rel->rel));

	CommandCounterIncrement();
}

/*
 * Handle update via low level api.
 */
void
spock_apply_heap_update(SpockRelation *rel, SpockTupleData *oldtup,
						SpockTupleData *newtup)
{
	ApplyExecutionData *edata;
	EState	   *estate;
	EPQState	epqstate;
	TupleTableSlot *remoteslot;
	TupleTableSlot *localslot;
	MemoryContext oldctx;
	ResultRelInfo *relinfo;
	bool		found;
	int			retry;
	Oid			idxused;

	/* Initialize the executor state. */
	edata = create_edata_for_relation(rel);
	estate = edata->estate;
	remoteslot = ExecInitExtraTupleSlot(estate,
										RelationGetDescr(rel->rel),
										&TTSOpsVirtual);

	/* update stats */
	handle_stats_counter(rel->rel, MyApplyWorker->subid,
						 SPOCK_STATS_UPDATE_COUNT, 1);

	/* Build the search tuple. */
	oldctx = MemoryContextSwitchTo(GetPerTupleMemoryContext(estate));

	/*
	 * It is possible that the remoteoldtup is null because there were no
	 * delta-apply columns or pkey changes. In such a case, we do not try and
	 * reconstruct an oldtup based on pkey values and local tuple contents
	 * because the tuple may not exist locally.
	 */
	slot_store_data(remoteslot, rel, oldtup);

	MemoryContextSwitchTo(oldctx);

	/* Find the current local tuple */
	EvalPlanQualInit(&epqstate, estate, NULL, NIL, -1, NIL);
	ExecOpenIndices(edata->targetRelInfo, false);

	relinfo = edata->targetRelInfo;
	idxused = edata->targetRel->idxoid;

	retry = 0;
	while (retry < spock_read_retry_count)
	{
		found = FindReplTupleInLocalRel(edata, relinfo->ri_RelationDesc,
										edata->targetRel->idxoid,
										remoteslot, &localslot,
										false);
		if (found)
			break;

		/*
		 * We didn't find the local tuple. Let's wait here so that any
		 * impending insert can be processed.
		 */
		wait_for_previous_transaction();

		retry++;
	}

	if (retry > 0)
		elog(LOG, "spock_apply_heap_update() retried %d times", retry);

	/*
	 * Perform the UPDATE if Tuple found.
	 *
	 * Note this will fail if there are other conflicting unique indexes.
	 *
	 * spock_handle_conflict_and_apply is a misnomer as it is called for the
	 * normal UPDATE case, too.
	 */
	/*
	 * The row is invisible because the chunk is compressed: decompress it and
	 * retry the same change instead of dead-lettering it.
	 */
	if (!found && spock_rel_is_ts_compressed(rel->rel))
	{
		ExecCloseIndices(edata->targetRelInfo);
		EvalPlanQualEnd(&epqstate);
		finish_edata(edata);
		spock_decompress_chunk_for_apply(rel);
		spock_apply_heap_update(rel, oldtup, newtup);
		return;
	}

	if (found)
	{
		spock_handle_conflict_and_apply(rel, estate, localslot, remoteslot,
										oldtup, newtup, relinfo, &epqstate,
										idxused, false);
	}
	else
	{
		/*
		 * SPOCK_CT_UPDATE_MISSING case gets logged in exception_log, not
		 * resolutions
		 */
		SpockExceptionLog *exception_log = &exception_log_ptr[my_exception_log_index];

#if PG_VERSION_NUM >= 180000
		if (!MyApplyWorker->use_try_block)

			/*
			 * To avoid duplicate messages, only report the conflict on the
			 * successful pathway.  We skip counting when the update logic has
			 * already failed because the conflict would be misleading.
			 */
			spock_stat_report_subscription_conflict(MyApplyWorker->subid,
													SPOCK_CT_UPDATE_MISSING);
#endif

		/*
		 * The tuple to be updated could not be found.  Do nothing except for
		 * emitting a log message. TODO: Add pkey information as well.
		 */
		exception_log->local_tuple = NULL;
		elog(ERROR,
			 "logical replication did not find row to be updated "
			 "in replication target relation (%s.%s)", rel->nspname,
			 RelationGetRelationName(rel->rel));
	}

	/* Cleanup. */
	ExecCloseIndices(edata->targetRelInfo);
	EvalPlanQualEnd(&epqstate);
	finish_edata(edata);
}


/*
 * Handle delete via low level api.
 */
void
spock_apply_heap_delete(SpockRelation *rel, SpockTupleData *oldtup)
{
	ApplyExecutionData *edata;
	EState	   *estate;
	EPQState	epqstate;
	TupleTableSlot *remoteslot;
	TupleTableSlot *localslot;
	MemoryContext oldctx;
	ResultRelInfo *relinfo;
	HeapTuple	local_tuple;
	bool		found;
	bool		clear_localslot = false;
	int			retry;

	/* Initialize the executor state. */
	edata = create_edata_for_relation(rel);
	estate = edata->estate;
	remoteslot = ExecInitExtraTupleSlot(estate,
										RelationGetDescr(rel->rel),
										&TTSOpsVirtual);

	/* update stats */
	handle_stats_counter(rel->rel, MyApplyWorker->subid,
						 SPOCK_STATS_DELETE_COUNT, 1);

	/* Build the search tuple. */
	oldctx = MemoryContextSwitchTo(GetPerTupleMemoryContext(estate));

	/*
	 * It is possible that the remoteoldtup is null because there were no
	 * delta-apply columns or pkey changes. In such a case, we do not try and
	 * reconstruct an oldtup based on pkey values and local tuple contents
	 * because the tuple may not exist locally.
	 */
	slot_store_data(remoteslot, rel, oldtup);

	MemoryContextSwitchTo(oldctx);

	/* Find the current local tuple */
	EvalPlanQualInit(&epqstate, estate, NULL, NIL, -1, NIL);
	ExecOpenIndices(edata->targetRelInfo, false);

	relinfo = edata->targetRelInfo;

	retry = 0;
	while (retry < spock_read_retry_count)
	{
		found = FindReplTupleInLocalRel(edata, relinfo->ri_RelationDesc,
										edata->targetRel->idxoid,
										remoteslot, &localslot,
										false);
		if (found)
			break;

		/*
		 * We didn't find the local tuple. Let's wait here so that any
		 * impending insert can be processed.
		 */
		wait_for_previous_transaction();

		retry++;
	}
	ExecClearTuple(remoteslot);

	if (retry > 0)
		elog(LOG, "spock_apply_heap_delete() retried %d times", retry);

	/*
	 * Perform the DELETE if Tuple found.
	 *
	 * Note this will fail if there are other conflicting unique indexes.
	 */
	if (found)
	{
		UserContext ucxt;
		TransactionId xmin;
		TimestampTz local_ts;
		RepOriginId local_origin;
		bool		local_origin_found;
		HeapTuple	applytuple;
		SpockConflictResolution resolution;


		SpockExceptionLog *exception_log = &exception_log_ptr[my_exception_log_index];

		/*
		 * Fetch the contents of the local slot and store it in the error log
		 */
		local_tuple = ExecFetchSlotHeapTuple(localslot, true, &clear_localslot);

		/* Save the old tuple in MessageContext for it to available later */
		oldctx = MemoryContextSwitchTo(MessageContext);
		exception_log->local_tuple = heap_copytuple(local_tuple);
		MemoryContextSwitchTo(oldctx);

		local_origin_found = get_tuple_origin(rel, local_tuple,
											  &(local_tuple->t_self), &xmin,
											  &local_origin, &local_ts);

		/*
		 * Check if the local tuple was inserted/updated after this DELETE.
		 */
		if (!try_resolve_conflict(rel->rel, TTS_TUP(localslot),
								  NULL, /* remotetuple */
								  &applytuple, local_origin,
								  local_ts, &resolution))
		{
			/* Current DELETE happened before current tuple */
			spock_report_conflict(SPOCK_CT_DELETE_EXISTS,
								  rel, TTS_TUP(localslot), oldtup,
								  NULL, /* remotetuple */
								  local_tuple, SpockResolution_Skip,
								  xmin, local_origin_found, local_origin,
								  local_ts, edata->targetRel->idxoid
				);
		}
		else
		{
			/* DELETE happened after (usual case) */

			if (local_origin_found && local_origin != replorigin_session_origin)
			{
				/* Check more carefully if we may need to log an origin change */
				spock_report_conflict(SPOCK_CT_DELETE_ORIGIN_DIFFERS,
									  rel, TTS_TUP(localslot), oldtup,
									  NULL,
									  local_tuple,
									  SpockResolution_ApplyRemote,
									  xmin, local_origin_found, local_origin,
									  local_ts,
									  edata->targetRel->idxoid
					);
			}

			/* Make sure that any user-supplied code runs as the table owner. */
			SwitchToUntrustedUser(rel->rel->rd_rel->relowner, &ucxt);

			/* Delete the tuple found */
			EvalPlanQualSetSlot(&epqstate, remoteslot);
			ExecSimpleRelationDelete(edata->targetRelInfo, estate, &epqstate,
									 localslot);
			RestoreUserContext(&ucxt);
		}
	}
	else if (spock_rel_is_ts_compressed(rel->rel))
	{
		/*
		 * The row is invisible because the chunk is compressed: decompress it
		 * and retry the same change instead of skipping the delete.
		 */
		ExecCloseIndices(edata->targetRelInfo);
		EvalPlanQualEnd(&epqstate);
		finish_edata(edata);
		spock_decompress_chunk_for_apply(rel);
		spock_apply_heap_delete(rel, oldtup);
		return;
	}
	else
	{
		HeapTuple	remotetuple;
		SpockExceptionLog *exception_log = &exception_log_ptr[my_exception_log_index];

		/*
		 * The tuple to be deleted could not be found.  Do nothing except for
		 * logging it in resolutions table.
		 */
		exception_log->local_tuple = NULL;
		remotetuple = heap_form_tuple(RelationGetDescr(rel->rel),
									  oldtup->values, oldtup->nulls);
		spock_report_conflict(SPOCK_CT_DELETE_MISSING,
							  rel, NULL, oldtup,
							  remotetuple, NULL, SpockResolution_Skip,
							  InvalidTransactionId, false, InvalidRepOriginId,
							  (TimestampTz) 0, edata->targetRel->idxoid);
		heap_freetuple(remotetuple);
	}

	/* Cleanup. */
	ExecCloseIndices(edata->targetRelInfo);
	EvalPlanQualEnd(&epqstate);
	finish_edata(edata);
}
