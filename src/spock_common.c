/*-------------------------------------------------------------------------
 *
 * spock_common.c
 * 		Common code for Spock.
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */

#include <unistd.h>

#include "postgres.h"
#include "miscadmin.h"
#include "fmgr.h"

#include "executor/executor.h"
#include "replication/slot.h"
#include "replication/syncrep.h"
#include "replication/walsender_private.h"
#include "storage/ipc.h"
#include "storage/lmgr.h"
#include "storage/proc.h"
#include "storage/procarray.h"
#include "utils/builtins.h"
#include "utils/datetime.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/pg_lsn.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "spock.h"
#include "spock_common.h"
#include "spock_compat.h"

#if PG_VERSION_NUM >= 170000 && PG_VERSION_NUM < 180000
static StrategyNumber spock_get_equal_strategy_number(Oid opclass);
#endif
static int	spock_build_replindex_scan_key(ScanKey skey, Relation rel,
										   Relation idxrel, TupleTableSlot *searchslot);

/*
 * Temporarily switch to a new user ID.
 *
 * SECURITY_RESTRICTED_OPERATION is imposed and a new GUC nest level is
 * created so that any settings changes can be rolled back.
 */
void
SPKSwitchToUntrustedUser(Oid userid, UserContext *context)
{
	int			sec_context;

	/* Get the current user ID and security context. */
	GetUserIdAndSecContext(&context->save_userid,
						   &context->save_sec_context);
	sec_context = context->save_sec_context;

	/*
	 * This user can SET ROLE to the target user, but not the other way
	 * around, so protect ourselves against the target user by setting
	 * SECURITY_RESTRICTED_OPERATION to prevent certain changes to the session
	 * state. Also set up a new GUC nest level, so that we can roll back any
	 * GUC changes that may be made by code running as the target user,
	 * inasmuch as they could be malicious.
	 */
	sec_context |= SECURITY_RESTRICTED_OPERATION;
	SetUserIdAndSecContext(userid, sec_context);
	context->save_nestlevel = NewGUCNestLevel();
}

/*
 * Switch back to the original user ID.
 *
 * If we created a new GUC nest level, also roll back any changes that were
 * made within it.
 */
void
SPKRestoreUserContext(UserContext *context)
{
	if (context->save_nestlevel != -1)
		AtEOXact_GUC(false, context->save_nestlevel);
	SetUserIdAndSecContext(context->save_userid, context->save_sec_context);
}

bool
SPKExecBRDeleteTriggers(EState *estate,
						EPQState *epqstate,
						ResultRelInfo *relinfo,
						ItemPointer tupleid,
						HeapTuple fdw_trigtuple)
{
	UserContext ucxt;
	bool		ret;

	SwitchToUntrustedUser(relinfo->ri_RelationDesc->rd_rel->relowner, &ucxt);
	ret = ExecBRDeleteTriggers(estate, epqstate, relinfo, tupleid, fdw_trigtuple);
	RestoreUserContext(&ucxt);

	return ret;
}

void
SPKExecARDeleteTriggers(EState *estate,
						ResultRelInfo *relinfo,
						ItemPointer tupleid,
						HeapTuple fdw_trigtuple)
{
	UserContext ucxt;

	SwitchToUntrustedUser(relinfo->ri_RelationDesc->rd_rel->relowner, &ucxt);
	ExecARDeleteTriggers(estate, relinfo, tupleid, fdw_trigtuple);
	RestoreUserContext(&ucxt);
}

bool
SPKExecBRUpdateTriggers(EState *estate,
						EPQState *epqstate,
						ResultRelInfo *relinfo,
						ItemPointer tupleid,
						HeapTuple fdw_trigtuple,
						TupleTableSlot *slot)
{
	UserContext ucxt;
	bool		ret;

	SwitchToUntrustedUser(relinfo->ri_RelationDesc->rd_rel->relowner, &ucxt);
	ret = ExecBRUpdateTriggers(estate, epqstate, relinfo, tupleid, fdw_trigtuple, slot);
	RestoreUserContext(&ucxt);

	return ret;
}

void
SPKExecARUpdateTriggers(EState *estate,
						ResultRelInfo *relinfo,
						ItemPointer tupleid,
						HeapTuple fdw_trigtuple,
						TupleTableSlot *slot,
						List *recheckIndexes)
{
	UserContext ucxt;

	SwitchToUntrustedUser(relinfo->ri_RelationDesc->rd_rel->relowner, &ucxt);
	ExecARUpdateTriggers(estate, relinfo, tupleid, fdw_trigtuple, slot, recheckIndexes);
	RestoreUserContext(&ucxt);
}

bool
SPKExecBRInsertTriggers(EState *estate,
						ResultRelInfo *relinfo,
						TupleTableSlot *slot)
{
	UserContext ucxt;
	bool		ret;

	SwitchToUntrustedUser(relinfo->ri_RelationDesc->rd_rel->relowner, &ucxt);
	ret = ExecBRInsertTriggers(estate, relinfo, slot);
	RestoreUserContext(&ucxt);

	return ret;
}

void
SPKExecARInsertTriggers(EState *estate,
						ResultRelInfo *relinfo,
						TupleTableSlot *slot,
						List *recheckIndexes)
{
	UserContext ucxt;

	SwitchToUntrustedUser(relinfo->ri_RelationDesc->rd_rel->relowner, &ucxt);
	ExecARInsertTriggers(estate, relinfo, slot, recheckIndexes);
	RestoreUserContext(&ucxt);
}

/*
 * Check if an index is usable for INSERT conflict detection (Insert-Exists).
 *
 * Usable indexes must be:
 * - Valid
 * - Unique and immediate (not deferrable)
 * - Can be partial
 *
 * PK and RI indexes are excluded, as they are already used by default for
 * conflict resolution.
 */
bool
IsIndexUsableForInsertConflict(Relation idxrel)
{
	/* Skip if already used for replica identity or primary key */
	if (idxrel->rd_index->indisprimary || idxrel->rd_index->indisreplident)
		return false;

	/* Skip if index is invalid, non-unique, non-immediate */
	if (!idxrel->rd_index->indisvalid ||
		!idxrel->rd_index->indisunique ||
		!idxrel->rd_index->indimmediate)
		return false;

	return true;
}

/*
 * SpockBuildInsertArbiterIndexes
 *		List the indexes that can arbitrate an applied INSERT on this relation.
 *
 * Every immediate unique index qualifies: any of them can reject the tuple, so
 * any of them has to be able to report that rather than raise it.  Note this
 * is not the set spock.check_all_uc_indexes selects -- that GUC picks the
 * indexes searched when looking for the local row, a different question with a
 * different answer.
 *
 * Deferrable indexes are omitted because ExecInsertIndexTuples() only reports
 * a speculative conflict for immediate ones.  Invalid indexes are omitted as
 * core's infer_arbiter_indexes() omits them, although one that is ready for
 * inserts -- still being built concurrently, or left behind by a failed
 * build -- does enforce uniqueness: a clash on it is raised rather than
 * reported, as it was before arbitration.  Exclusion constraints are not
 * unique indexes, so violating one is raised too.
 *
 * The result is palloc'd in the current memory context.
 */
List *
SpockBuildInsertArbiterIndexes(Relation rel)
{
	List	   *indexoids;
	List	   *arbiters = NIL;
	ListCell   *lc;

	indexoids = RelationGetIndexList(rel);

	foreach(lc, indexoids)
	{
		Oid			indexoid = lfirst_oid(lc);
		HeapTuple	tuple;
		Form_pg_index index;
		bool		usable;

		tuple = SearchSysCache1(INDEXRELID, ObjectIdGetDatum(indexoid));
		if (!HeapTupleIsValid(tuple))
			elog(ERROR, "cache lookup failed for index %u", indexoid);

		index = (Form_pg_index) GETSTRUCT(tuple);
		usable = index->indisunique &&
			index->indisvalid &&
			index->indimmediate;
		ReleaseSysCache(tuple);

		if (usable)
			arbiters = lappend_oid(arbiters, indexoid);
	}

	list_free(indexoids);

	return arbiters;
}

/*
 * Does this unique index treat NULLs as distinct (the default)?
 *
 * For such an index a NULL in any key column means the row can never have a
 * uniqueness conflict, because NULL is never equal to anything -- including
 * another NULL.  With NULLS NOT DISTINCT a single NULL row is allowed and
 * NULLs do compare equal, so a NULL search value can legitimately match.
 */
static inline bool
SpockIndexNullsAreDistinct(Relation idxrel)
{
	return !idxrel->rd_index->indnullsnotdistinct;
}

/*
 * Check whether the index key columns of the two tuples match, applying the
 * index's NULL semantics.
 *
 * This does not compare non-NULL values for equality -- the index scan already
 * did that.  It only decides the NULL cases:
 *
 *   - NULLS DISTINCT (the default): a NULL is never equal to anything, even
 *     another NULL, so any NULL in a key column means the rows do not match.
 *   - NULLS NOT DISTINCT: two NULLs in the same key column compare equal, so a
 *     column that is NULL on both sides is a match; a column that is NULL on
 *     only one side is not.
 *
 * Dropped and generated columns are ignored (the publisher doesn't send them).
 */
static bool
index_keys_match(TupleTableSlot *slot1, TupleTableSlot *slot2, Relation idxrel,
				 ScanKey skey, int ncols)
{
	bool		nulls_distinct = SpockIndexNullsAreDistinct(idxrel);
	int			i;
	int			attrnum;

	Assert(slot1->tts_tupleDescriptor->natts ==
		   slot2->tts_tupleDescriptor->natts);

	slot_getallattrs(slot1);
	slot_getallattrs(slot2);

	/* Check equality of the attributes. */
	for (i = 0; i < ncols; i++)
	{
		Form_pg_attribute att;
		bool		isnull1;
		bool		isnull2;

		attrnum = idxrel->rd_index->indkey.values[skey[i].sk_attno - 1] - 1;

		att = TupleDescAttr(slot1->tts_tupleDescriptor, attrnum);

		/*
		 * Ignore dropped and generated columns as the publisher doesn't send
		 * those
		 */
		if (att->attisdropped || att->attgenerated)
			continue;

		isnull1 = slot1->tts_isnull[attrnum];
		isnull2 = slot2->tts_isnull[attrnum];

		if (isnull1 || isnull2)
		{
			/*
			 * Under NULLS NOT DISTINCT, two NULLs in the same column compare
			 * equal, so a both-NULL column is a match.  Every other NULL
			 * pairing (and any NULL under NULLS DISTINCT) means no match.
			 */
			if (isnull1 && isnull2 && !nulls_distinct)
				continue;

			return false;
		}
	}

	return true;
}

/*
 * If the index is partial (has a WHERE clause), prepare the predicate
 * expression for evaluation.  Build the raw predicate tree in a scratch
 * context so it is freed once ExecPrepareQual has consumed it; the
 * resulting ExprState is owned by estate->es_query_cxt.
 */
static ExprState *
SpockPreparePredicateExpr(Relation idxrel, EState *estate)
{
	List	   *predExprList;
	ExprState  *result;
	MemoryContext oldcxt;

	if (heap_attisnull(idxrel->rd_indextuple, Anum_pg_index_indpred, NULL))
		return NULL;

	oldcxt = MemoryContextSwitchTo(estate->es_query_cxt);
	predExprList = RelationGetIndexPredicate(idxrel);
	result = (predExprList != NIL) ? ExecPrepareQual(predExprList, estate) : NULL;
	MemoryContextSwitchTo(oldcxt);
	return result;
}

/*
 * Check if the predicate matches by evaluating the index predicate on the
 * given tuple slot. This is used for both remote and local tuples.
 *
 * Returns true if the predicate matches, or if the predicate is NULL.
 */
static bool
SpockPredicateMatches(EState *estate, ExprState *predExpr, TupleTableSlot *slot)
{
	ExprContext *econtext;

	if (!predExpr)
		return true;

	ResetPerTupleExprContext(estate);
	econtext = GetPerTupleExprContext(estate);
	econtext->ecxt_scantuple = slot;
	return ExecQual(predExpr, econtext);
}

/*
 * Search the relation 'rel' for tuple using the index.
 *
 * If a matching tuple is found, lock it with lockmode, fill the slot with its
 * contents, and return true.  Return false otherwise.
 */
bool
SpockRelationFindReplTupleByIndex(EState *estate,
								  Relation rel,
								  Relation idxrel,
								  LockTupleMode lockmode,
								  TupleTableSlot *searchslot,
								  TupleTableSlot *outslot)
{
	ScanKeyData skey[INDEX_MAX_KEYS];
	int			skey_attoff;
	IndexScanDesc scan;
	SnapshotData snap;
	TransactionId xwait;
	bool		found;
	ExprState  *predExpr;

	Assert(idxrel->rd_index->indisunique);
	predExpr = SpockPreparePredicateExpr(idxrel, estate);

	/*
	 * Partial unique indexes only apply to rows that satisfy the predicate.
	 * So if the remote tuple doesn't match the predicate, it's not part of
	 * the index and can't conflict with anything in it.
	 *
	 * We can skip scanning the index entirely in that case.
	 */
	if (!SpockPredicateMatches(estate, predExpr, searchslot))
		return false;

	/*
	 * Under NULLS DISTINCT (the default), a remote row with a NULL in any of
	 * this index's key columns can never conflict with an existing row here
	 * -- NULL is never equal to anything, including another NULL -- so skip
	 * the probe entirely.
	 *
	 * This is not just an optimization: spock_build_replindex_scan_key()
	 * emits SK_SEARCHNULL for a NULL key value, which makes the btree return
	 * *every* row whose key IS NULL.  index_keys_match() below then discards
	 * each of them, so without this short-circuit every applied insert would
	 * run an O(rows) scan -- guaranteed to find nothing -- on a unique index
	 * over a mostly-NULL key column.
	 *
	 * Under NULLS NOT DISTINCT, NULLs compare equal, so a NULL-keyed row CAN
	 * conflict; don't short-circuit -- let the scan run and let
	 * index_keys_match() apply the right semantics.
	 */
	if (SpockIndexNullsAreDistinct(idxrel))
	{
		int2vector *indkey = &idxrel->rd_index->indkey;
		int			i;

		slot_getallattrs(searchslot);
		for (i = 0; i < IndexRelationGetNumberOfKeyAttributes(idxrel); i++)
		{
			int			table_attno = indkey->values[i];

			if (AttributeNumberIsValid(table_attno) &&
				searchslot->tts_isnull[table_attno - 1])
				return false;
		}
	}

	InitDirtySnapshot(snap);

	/* Build scan key. */
	skey_attoff = spock_build_replindex_scan_key(skey, rel, idxrel, searchslot);

	/* Start an index scan. */
	scan = index_beginscan(rel, idxrel, &snap, skey_attoff, 0);

retry:
	found = false;

	index_rescan(scan, skey, skey_attoff, NULL, 0);

	/* Try to find the tuple */
	while (index_getnext_slot(scan, ForwardScanDirection, outslot))
	{
		if (!index_keys_match(outslot, searchslot, idxrel, skey, skey_attoff))
			continue;

		/* Skip if local tuple does not satisfy the index predicate */
		if (!SpockPredicateMatches(estate, predExpr, outslot))
			continue;

		ExecMaterializeSlot(outslot);
		xwait = TransactionIdIsValid(snap.xmin) ?
			snap.xmin : snap.xmax;

		/*
		 * If the tuple is locked, wait for locking transaction to finish and
		 * retry.
		 */
		if (TransactionIdIsValid(xwait))
		{
			XactLockTableWait(xwait, NULL, NULL, XLTW_None);
			goto retry;
		}

		/* Found our tuple and it's not locked */
		found = true;
		break;
	}

	/* Found tuple, try to lock it in the lockmode. */
	if (found)
	{
		TM_FailureData tmfd;
		TM_Result	res;

		PushActiveSnapshot(GetLatestSnapshot());

		res = table_tuple_lock(rel, &(outslot->tts_tid), GetActiveSnapshot(),
							   outslot,
							   GetCurrentCommandId(false),
							   lockmode,
							   LockWaitBlock,
							   0 /* don't follow updates */ ,
							   &tmfd);

		PopActiveSnapshot();

		switch (res)
		{
			case TM_Ok:
				break;
			case TM_Updated:
				/* XXX: Improve handling here */
				if (ItemPointerIndicatesMovedPartitions(&tmfd.ctid))
					ereport(SPOCK_DEBUG1,
							(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
							 errmsg("tuple to be locked was already moved to another partition due to concurrent update, retrying")));
				else
					ereport(SPOCK_DEBUG1,
							(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
							 errmsg("concurrent update, retrying")));
				goto retry;
			case TM_Deleted:
				/* XXX: Improve handling here */
				ereport(SPOCK_DEBUG1,
						(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
						 errmsg("concurrent delete, retrying")));
				goto retry;
			case TM_Invisible:
				elog(ERROR, "attempted to lock invisible tuple");
				break;
			default:
				elog(ERROR, "unexpected table_tuple_lock status: %u", res);
				break;
		}
	}

	index_endscan(scan);

	return found;
}

#if PG_VERSION_NUM >= 170000 && PG_VERSION_NUM < 180000
/*
 * Return the appropriate strategy number which corresponds to the equality
 * operator.
 */
static StrategyNumber
spock_get_equal_strategy_number(Oid opclass)
{
	Oid			am = get_opclass_method(opclass);

	return get_equal_strategy_number_for_am(am);
}
#endif

/*
 * Setup a ScanKey for a search in the relation 'rel' for a tuple 'key' that
 * is setup to match 'rel' (*NOT* idxrel!).
 *
 * Returns how many columns to use for the index scan.
 */
static int
spock_build_replindex_scan_key(ScanKey skey, Relation rel, Relation idxrel,
							   TupleTableSlot *searchslot)
{
	int			index_attoff;
	int			skey_attoff = 0;
	Datum		indclassDatum;
	oidvector  *opclass;
	int2vector *indkey = &idxrel->rd_index->indkey;

#if PG_VERSION_NUM < 160000
	bool		isnull;

	indclassDatum = SysCacheGetAttr(INDEXRELID, idxrel->rd_indextuple,
									Anum_pg_index_indclass, &isnull);
	Assert(!isnull);
#else
	indclassDatum = SysCacheGetAttrNotNull(INDEXRELID, idxrel->rd_indextuple,
										   Anum_pg_index_indclass);
#endif

	opclass = (oidvector *) DatumGetPointer(indclassDatum);

	/* Build scankey for every non-expression attribute in the index. */
	for (index_attoff = 0; index_attoff < IndexRelationGetNumberOfKeyAttributes(idxrel);
		 index_attoff++)
	{
		Oid			operator;
		Oid			optype;
		Oid			opfamily;
		RegProcedure regop;
		int			table_attno = indkey->values[index_attoff];
		StrategyNumber eq_strategy;

		if (!AttributeNumberIsValid(table_attno))
		{
			/*
			 * XXX: Currently, we don't support expressions in the scan key,
			 * see code below.
			 */
			continue;
		}

		/*
		 * Load the operator info.  We need this to get the equality operator
		 * function for the scan key.
		 */
		optype = get_opclass_input_type(opclass->values[index_attoff]);
		opfamily = get_opclass_family(opclass->values[index_attoff]);
#if PG_VERSION_NUM < 170000
		eq_strategy = BTEqualStrategyNumber;
#elif PG_VERSION_NUM < 180000
		eq_strategy = spock_get_equal_strategy_number(opclass->values[index_attoff]);
#else
		/* PostgreSQL commit 622f678 */
		eq_strategy = IndexAmTranslateCompareType(COMPARE_EQ, idxrel->rd_rel->relam, opfamily, false);
#endif
		operator = get_opfamily_member(opfamily, optype,
									   optype,
									   eq_strategy);

		if (!OidIsValid(operator))
			elog(ERROR, "missing operator %d(%u,%u) in opfamily %u",
				 eq_strategy, optype, optype, opfamily);

		regop = get_opcode(operator);

		/* Initialize the scankey. */
		ScanKeyInit(&skey[skey_attoff],
					index_attoff + 1,
					eq_strategy,
					regop,
					searchslot->tts_values[table_attno - 1]);

		skey[skey_attoff].sk_collation = idxrel->rd_indcollation[index_attoff];

		/* Check for null value. */
		if (searchslot->tts_isnull[table_attno - 1])
			skey[skey_attoff].sk_flags |= (SK_ISNULL | SK_SEARCHNULL);

		skey_attoff++;
	}

	/* There must always be at least one attribute for the index scan. */
	Assert(skey_attoff > 0);

	return skey_attoff;
}


/*
 * Read exactly nbytes into buf or ERROR out. Never returns partial.
 */
void
read_buf(int fd, void *buf, size_t nbytes, const char *filename)
{
	const char *fname = filename ? filename : "file";
	size_t		off = 0;

	/* Input validation (CWE-20) */
	if (fd < 0 || buf == NULL || nbytes == 0 || nbytes > (size_t) SSIZE_MAX)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("invalid fd/buffer/size for %s", fname)));

	while (off < nbytes)
	{
		ssize_t		n = read(fd, (char *) buf + off, nbytes - off);

		if (n == 0)
			ereport(ERROR,
					(errcode(ERRCODE_DATA_CORRUPTED),
					 errmsg("could not read file \"%s\": read %zu of %zu",
							fname, off, nbytes)));

		/* One consolidated error path: EOF or hard error */
		if (n < 0)
		{
			if (errno == EINTR)
				continue;		/* retry */

			ereport(ERROR,
					(errcode(ERRCODE_DATA_CORRUPTED),
					 errmsg("could not read file \"%s\": %m", fname)));

		}
		off += (size_t) n;
	}
}


/*
 * Write exactly nbytes into file or ERROR out. Never partial.
 */
void
write_buf(int fd, const void *buf, size_t nbytes, const char *filename)
{
	const char *fname = filename ? filename : "file";
	size_t		off = 0;

	/* Input validation (CWE-20) */
	if (fd < 0 || buf == NULL || nbytes == 0 || nbytes > (size_t) SSIZE_MAX)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("invalid fd/buffer/size for %s", fname)));

	while (off < nbytes)
	{
		ssize_t		n = write(fd, (char *) buf + off, nbytes - off);

		if (n <= 0)
		{
			if (errno == EINTR)
				continue;		/* retry */

			ereport(ERROR,
					(errcode(ERRCODE_DATA_CORRUPTED),
					 errmsg("could not write file \"%s\": %m", fname)));
		}
		off += (size_t) n;
	}
}

/*
 * commit_ts_str_has_offset
 *		Does this commit timestamp text representation carry an explicit UTC
 *		offset?
 *
 *		Uses ParseDateTime(), the same tokeniser timestamptz_in() runs, so that
 *		this predicate cannot drift away from what the parser actually accepts.
 *		Hand-rolled scanning was tried first and got the era suffix wrong: ISO
 *		output for a BC date is "0044-03-15 11:45:16-00:14:44 BC", where the
 *		offset is not the last field.
 *
 *		Only the presence of an offset is decided here.  Whether the value
 *		denotes a real instant is a separate question, and the caller answers it
 *		separately; do not fold the two together.
 */
static bool
commit_ts_str_has_offset(const char *s)
{
	char		workbuf[MAXDATELEN + MAXDATEFIELDS];
	char	   *field[MAXDATEFIELDS];
	int			ftype[MAXDATEFIELDS];
	int			nf;
	int			i;

	Assert(s != NULL);

	/*
	 * Not tokenisable as a datetime at all.  The caller parses before asking,
	 * so a string that reaches us has already satisfied timestamptz_in() and
	 * this should not happen; answer no rather than claim an offset we did
	 * not see. Note the contract is that negative means failure, zero or
	 * positive success.
	 */
	if (ParseDateTime(s, workbuf, sizeof(workbuf), field, ftype,
					  MAXDATEFIELDS, &nf) < 0)
		return false;

	/*
	 * DTK_TZ is a numeric UTC offset.  A zone abbreviation arrives as
	 * DTK_STRING instead and is deliberately not accepted here: an
	 * abbreviation is not unique across zones -- CST is China, Cuba and US
	 * Central -- so it does not pin down an instant even when the reader can
	 * resolve it.
	 */
	for (i = 0; i < nf; i++)
	{
		if (ftype[i] == DTK_TZ)
			return true;
	}

	return false;
}

/*
 * str_to_timestamptz
 *		Parse a commit timestamp that reached us from another node.
 *
 *		Deliberately not a general timestamptz parser.  Its only inputs are
 *		spock.progress.remote_commit_ts and .last_updated_ts, read from a peer
 *		over libpq, and both are instants stamped by a running server.  A finite
 *		value bearing an explicit offset is the only thing that can legitimately
 *		arrive, so everything else is refused rather than interpreted.
 *
 *		Peer sessions are started with datestyle=ISO (see spock_connect_base()),
 *		so the offset should always be there.  If it is not, something between us
 *		and the peer has changed the representation; timestamptz_in() would then
 *		quietly resolve the value in the local TimeZone and move the instant, so
 *		refuse rather than guess.
 *
 *		Both checks should be unreachable in a correctly configured cluster.
 *		They are ereport() and not Assert() on purpose: this string arrives over
 *		the network, which makes it input to be validated rather than an internal
 *		invariant, and an Assert would be compiled out of exactly the production
 *		builds where a mangled value does its damage.
 *
 *		Note the order.  Parsing comes first so that a malformed string draws
 *		timestamptz_in()'s own complaint, which is better than anything we could
 *		phrase, and so that "infinity" is diagnosed as the non-instant it is
 *		rather than as a missing time zone.  Checking the offset first looked
 *		tidier but made the finiteness test unreachable: no spelling of infinity
 *		carries an offset, so it was always rejected one branch earlier, under a
 *		message that would have sent the reader hunting through the peer's
 *		DateStyle for nothing.  Parsing a zone-less value here is harmless; the
 *		result is discarded before anyone can use it.
 */
TimestampTz
str_to_timestamptz(const char *s)
{
	TimestampTz result;

	result = DatumGetTimestampTz(DirectFunctionCall3(timestamptz_in,
													 CStringGetDatum(s),
													 ObjectIdGetDatum(InvalidOid),
													 Int32GetDatum(-1)));

	/*
	 * Rejects infinity and -infinity, which no server stamps a commit with.
	 * Letting one through would put INT64_MAX or INT64_MIN into
	 * SpockApplyProgress and from there into spock.progress, where every lag
	 * figure and every prev_remote_ts comparison derived from it turns into
	 * nonsense.  spock_sync.c already Asserts IS_VALID_TIMESTAMP on the
	 * result; this makes the same check hold in production builds, at the one
	 * place all such values pass through.
	 */
	if (!IS_VALID_TIMESTAMP(result))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_DATETIME_FORMAT),
				 errmsg("commit timestamp \"%s\" received from a peer node is not a finite instant",
						s)));

	if (!commit_ts_str_has_offset(s))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_DATETIME_FORMAT),
				 errmsg("commit timestamp \"%s\" received from a peer node carries no time zone",
						s),
				 errdetail("A commit timestamp denotes an absolute instant; "
						   "interpreting this one in the local time zone would "
						   "shift it."),
				 errhint("The peer session is expected to run with "
						 "datestyle=ISO, which Spock requests when it "
						 "connects.")));

	return result;
}

XLogRecPtr
str_to_lsn(const char *s)
{
	return DatumGetLSN(DirectFunctionCall1(pg_lsn_in, CStringGetDatum(s)));
}

/*
 * Raise an ERROR for a failed libpq command, releasing its result first.
 *
 * The message is copied before PQclear() because it points into the result.
 */
void
spock_raise_pqresult_error(PGresult *res, const char *what)
{
	char	   *msg = pstrdup(PQresultErrorMessage(res));

	PQclear(res);
	elog(ERROR, "%s: %s", what, msg);
}

/*
 * Append "ident", quoted as an identifier for the server behind "conn", to
 * "buf".
 */
void
append_escaped_identifier(StringInfo buf, PGconn *conn, const char *ident)
{
	char	   *quoted = PQescapeIdentifier(conn, ident, strlen(ident));

	if (quoted == NULL)
		elog(ERROR, "could not escape identifier \"%s\": %s",
			 ident, PQerrorMessage(conn));
	appendStringInfoString(buf, quoted);
	PQfreemem(quoted);
}

/*
 * Append "str", quoted as a string literal for the server behind "conn", to
 * "buf".
 */
void
append_escaped_literal(StringInfo buf, PGconn *conn, const char *str)
{
	char	   *quoted = PQescapeLiteral(conn, str, strlen(str));

	if (quoted == NULL)
		elog(ERROR, "could not escape literal \"%s\": %s",
			 str, PQerrorMessage(conn));
	appendStringInfoString(buf, quoted);
	PQfreemem(quoted);
}

/* Append the schema-qualified, quoted name of a table to "buf". */
void
append_escaped_qualified_name(StringInfo buf, PGconn *conn,
							  const char *nspname, const char *relname)
{
	append_escaped_identifier(buf, conn, nspname);
	appendStringInfoChar(buf, '.');
	append_escaped_identifier(buf, conn, relname);
}

#if PG_VERSION_NUM < 160000
/*
 * Does the walsender with this pid stream from a logical slot?  A walsender
 * has no kind before PostgreSQL 16, so look at the slot it holds.
 */
bool
spock_walsender_slot_is_logical(pid_t pid)
{
	bool		logical = false;
	int			i;

	LWLockAcquire(ReplicationSlotControlLock, LW_SHARED);
	for (i = 0; i < max_replication_slots; i++)
	{
		ReplicationSlot *slot = &ReplicationSlotCtl->replication_slots[i];
		bool		found;

		if (!slot->in_use)
			continue;

		SpinLockAcquire(&slot->mutex);
		found = slot->active_pid == pid;
		SpinLockRelease(&slot->mutex);

		if (found)
		{
			logical = SlotIsLogical(slot);
			break;
		}
	}
	LWLockRelease(ReplicationSlotControlLock);

	return logical;
}

/*
 * Is the walsender with this pid known to be physical?
 *
 * The slot lookup above cannot tell: a logical walsender releases its slot
 * before it leaves the streaming state, and a physical one may hold no slot
 * at all.  Counting a logical walsender as physical would let a subscriber's
 * flush release a hold the physical standbys have not flushed, so ask for
 * positive evidence instead.  A logical walsender is always connected to a
 * database, a physical standby's is not.  A walsender that has exited is not
 * known to be anything.
 */
static bool
walsender_is_physical(pid_t pid)
{
	PGPROC	   *proc;
	bool		physical;

	LWLockAcquire(ProcArrayLock, LW_SHARED);
	proc = BackendPidGetProcWithLock(pid);
	physical = proc != NULL && proc->databaseId == InvalidOid;
	LWLockRelease(ProcArrayLock);

	return physical;
}
#endif

/*
 * Is there a logical replication slot with this name?  A Spock subscription
 * connects with the name of its slot as application_name, so such a name in
 * synchronous_standby_names is a subscriber of this node, connected or not.
 */
static bool
is_logical_slot_name(const char *name)
{
	bool		found = false;
	int			i;

	LWLockAcquire(ReplicationSlotControlLock, LW_SHARED);
	for (i = 0; i < max_replication_slots; i++)
	{
		ReplicationSlot *slot = &ReplicationSlotCtl->replication_slots[i];

		if (slot->in_use && SlotIsLogical(slot) &&
			pg_strcasecmp(NameStr(slot->data.name), name) == 0)
		{
			found = true;
			break;
		}
	}
	LWLockRelease(ReplicationSlotControlLock);

	return found;
}

/*
 * The number of members of synchronous_standby_names that are not subscribers
 * of this node, hence physical standbys.  A wildcard can match any number.
 */
static int
count_physical_members(void)
{
	const char *member = SyncRepConfig->member_names;
	const char *end = (const char *) SyncRepConfig + SyncRepConfig->config_size;
	int			nphysical = 0;
	int			i;

	/*
	 * member_names holds nmembers NUL-terminated names back to back, and
	 * config_size covers them all.  Bound each name by the end of the block
	 * all the same.  A name running past it cannot happen; if it did, count
	 * it like a wildcard, which keeps the holds rather than dropping them.
	 */
	for (i = 0; i < SyncRepConfig->nmembers; i++)
	{
		size_t		len;

		if (member >= end)
			return INT_MAX;
		len = strnlen(member, end - member);
		if (len == (size_t) (end - member))
			return INT_MAX;
		if (strcmp(member, "*") == 0)
			return INT_MAX;
		if (!is_logical_slot_name(member))
			nphysical++;
		member += len + 1;
	}
	return nphysical;
}

/*
 * Is a physical standby named in synchronous_standby_names?
 *
 * A subscriber of another node can be named there too, and it is not a
 * failover target.  A physical standby that is down still counts.
 */
bool
spock_physical_sync_standby_configured(void)
{
	return SyncRepConfig != NULL && count_physical_members() > 0;
}

/* A physical walsender that can confirm a commit right now. */
typedef struct SyncWalSndCand
{
	int			priority;
	XLogRecPtr	flush;
} SyncWalSndCand;

static int
sync_cand_cmp_priority(const void *a, const void *b)
{
	return ((const SyncWalSndCand *) a)->priority -
		((const SyncWalSndCand *) b)->priority;
}

static int
sync_cand_cmp_flush_desc(const void *a, const void *b)
{
	XLogRecPtr	fa = ((const SyncWalSndCand *) a)->flush;
	XLogRecPtr	fb = ((const SyncWalSndCand *) b)->flush;

	if (fa == fb)
		return 0;
	return fa > fb ? -1 : 1;
}

/*
 * The position up to which the physical synchronous standbys have flushed, as
 * synchronous_standby_names asks for it, or InvalidXLogRecPtr when too few of
 * them are streaming.
 *
 * Candidates are the physical walsenders SyncRepGetCandidateStandbys() would
 * choose: named, streaming and with a flush position.  As in core, FIRST
 * takes the needed standbys in priority order and their lowest flush
 * position, and ANY the flush position that many standbys have reached.  The
 * number needed is num_sync, but no more than the physical members: a commit
 * the subscriber is held for must reach a physical standby however the
 * configuration would acknowledge it.
 */
XLogRecPtr
spock_physical_sync_flush_lsn(void)
{
	SyncWalSndCand *cands;
	XLogRecPtr	result = InvalidXLogRecPtr;
	int			ncands = 0;
	int			need;
	int			i;

	if (SyncRepConfig == NULL)
		return InvalidXLogRecPtr;

	need = Min(SyncRepConfig->num_sync, count_physical_members());
	cands = palloc(max_wal_senders * sizeof(SyncWalSndCand));

	for (i = 0; i < max_wal_senders; i++)
	{
		WalSnd	   *walsnd = &WalSndCtl->walsnds[i];
		pid_t		pid;
		WalSndState state;
		XLogRecPtr	flush;
		int			priority;
		bool		logical = false;

		SpinLockAcquire(&walsnd->mutex);
		pid = walsnd->pid;
		state = walsnd->state;
		flush = walsnd->flush;
		priority = walsnd->sync_standby_priority;
#if PG_VERSION_NUM >= 160000
		logical = walsnd->kind == REPLICATION_KIND_LOGICAL;
#endif
		SpinLockRelease(&walsnd->mutex);

		if (pid == 0 || priority == 0 || flush == InvalidXLogRecPtr ||
			(state != WALSNDSTATE_STREAMING && state != WALSNDSTATE_STOPPING))
			continue;

#if PG_VERSION_NUM < 160000
		logical = !walsender_is_physical(pid);
#endif
		if (logical)
			continue;

		cands[ncands].priority = priority;
		cands[ncands].flush = flush;
		ncands++;
	}

	if (need > 0 && ncands >= need)
	{
		if (SyncRepConfig->syncrep_method == SYNC_REP_PRIORITY)
		{
			qsort(cands, ncands, sizeof(SyncWalSndCand),
				  sync_cand_cmp_priority);
			result = cands[0].flush;
			for (i = 1; i < need; i++)
				result = Min(result, cands[i].flush);
		}
		else
		{
			qsort(cands, ncands, sizeof(SyncWalSndCand),
				  sync_cand_cmp_flush_desc);
			result = cands[need - 1].flush;
		}
	}

	pfree(cands);
	return result;
}
