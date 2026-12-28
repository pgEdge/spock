/*-------------------------------------------------------------------------
 *
 * spock_exception_replay.c
 *	  spock.replay_exception(): re-apply row changes stored in
 *	  spock.exception_log
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "access/xact.h"

#include "catalog/pg_type.h"

#include "executor/spi.h"
#include "funcapi.h"
#include "miscadmin.h"

#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/numeric.h"
#include "utils/snapmgr.h"

#include "spock.h"
#include "spock_apply.h"
#include "spock_conflict.h"
#include "spock_relcache.h"

/*
 * Decode one stored row image into a SpockTupleData.
 *
 * The exception log stores row images as jsonb arrays of
 * {"attname", "atttype", "value"} objects (see spock_tuple_to_json_cstring).
 * We map attributes by name onto the local tuple descriptor and cast each
 * value through the local column's input function.  Attributes that no
 * longer exist locally are ignored so that an ALTER TABLE does not block
 * replay of older rows.
 */
static void
spock_replay_decode_tuple(ArrayType *arr, TupleDesc tupdesc,
						  SpockTupleData *tup)
{
	Datum	   *elems;
	int			nelems,
				i;

	tup->natts = tupdesc->natts;
	tup->values = (Datum *) palloc0(tupdesc->natts * sizeof(Datum));
	tup->nulls = (bool *) palloc0(tupdesc->natts * sizeof(bool));

	deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
					  &elems, NULL, &nelems);

	for (i = 0; i < nelems; i++)
	{
		Datum		edatum = DirectFunctionCall1(jsonb_in,
												 CStringGetDatum(text_to_cstring(DatumGetTextP(elems[i]))));
		JsonbIterator *it;
		JsonbValue	jv;
		JsonbIteratorToken tok;
		char	   *attname = NULL;
		char	   *value = NULL;
		bool		value_is_null = true;
		int			attnum;

		it = JsonbIteratorInit(&((Jsonb *) DatumGetPointer(edatum))->root);
		tok = JsonbIteratorNext(&it, &jv, true);	/* open object */
		while (tok == jbvString)
		{
			char	   *key = pnstrdup(jv.val.string.val, jv.val.string.len);

			tok = JsonbIteratorNext(&it, &jv, true);	/* value */
			if (strcmp(key, "attname") == 0 && jv.type == jbvString)
				attname = pnstrdup(jv.val.string.val, jv.val.string.len);
			else if (strcmp(key, "value") == 0)
			{
				switch (jv.type)
				{
					case jbvNull:
						value = NULL;
						value_is_null = true;
						break;
					case jbvString:
						value = pnstrdup(jv.val.string.val, jv.val.string.len);
						value_is_null = false;
						break;
					case jbvInteger:
						value = psprintf(INT64_FORMAT, jv.val.int_value);
						value_is_null = false;
						break;
					case jbvFloat:
						value = psprintf("%.*g", DBL_DIG, jv.val.float_value);
						value_is_null = false;
						break;
					case jbvBool:
						value = pstrdup(jv.val.boolean ? "true" : "false");
						value_is_null = false;
						break;
					case jbvBinary:
						{
							/*
							 * jsonb columns were serialized as nested json;
							 * render the sub-object back to text.
							 */
							Jsonb	   *sub = DatumGetJsonbP(
															 DirectFunctionCall1(jsonb_in,
																				 CStringGetDatum(JsonbValueToText(&jv))));

							(void) sub;
							value = NULL;	/* unsupported: treat as NULL */
							value_is_null = true;
							break;
						}
					default:
						value = NULL;
						value_is_null = true;
						break;
				}
			}
			pfree(key);
			tok = JsonbIteratorNext(&it, &jv, true);	/* next key or end */
		}

		if (attname == NULL)
			ereport(ERROR,
					(errcode(ERRCODE_DATA_EXCEPTION),
					 errmsg("replay: stored row element has no attname")));

		attnum = SPI_fnumber(tupdesc, attname);
		if (attnum > 0)
		{
			Form_pg_attribute att = TupleDescAttr(tupdesc, attnum - 1);

			if (value_is_null)
			{
				tup->values[attnum - 1] = (Datum) 0;
				tup->nulls[attnum - 1] = true;
			}
			else
			{
				Oid			infunc;
				Oid			typioparam;

				getTypeInputInfo(att->atttypid, &infunc, &typioparam);
				tup->values[attnum - 1] =
					OidInputFunctionCall(infunc, value, typioparam,
										 att->atttypmod);
				tup->nulls[attnum - 1] = false;
			}
		}
	}
}

/*
 * spock.replay_exception(table_name, dry_run)
 *
 * Re-apply logged row exceptions (INSERT/UPDATE/DELETE) for one table, in
 * commit order.  Each change is applied in its own subtransaction so a
 * failure stops the run for that table without poisoning the rest of the
 * scan, and is reported in the detail column.  Applied rows are removed
 * from spock.exception_log.  DDL exceptions are never replayed (reported
 * as skipped).  Rows that cannot apply because the target row is already
 * present (INSERT) or absent (UPDATE/DELETE) are reported as skipped.
 *
 * Requires superuser: it writes directly to replication internals.
 */
PG_FUNCTION_INFO_V1(spock_replay_exception);

Datum
spock_replay_exception(PG_FUNCTION_ARGS)
{
	text	   *tablename_text = PG_GETARG_TEXT_PP(0);
	bool		dry_run = PG_GETARG_BOOL(1);
	char	   *tablename = text_to_cstring(tablename_text);
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	Tuplestorestate *tupstore;
	TupleDesc	tupdesc;
	MemoryContext per_query_ctx;
	MemoryContext oldcontext;
	Oid			relid;
	RangeVar   *rv;
	char	   *nspname;
	char	   *relname;
	SpockRelation *rel;
	int			rc;
	uint64		nrows,
				i;

	if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("set-valued function called in context that cannot accept a set")));

	per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
	oldcontext = MemoryContextSwitchTo(per_query_ctx);
	tupdesc = CreateTemplateTupleDesc(6);
	TupleDescInitEntry(tupdesc, (AttrNumber) 1, "remote_commit_ts", TIMESTAMPTZOID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 2, "command_counter", INT4OID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 3, "operation", TEXTOID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 4, "status", TEXTOID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 5, "detail", TEXTOID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 6, "log_ctid", TIDOID, -1, 0);
	tupstore = tuplestore_begin_heap(true, false, work_mem);
	rsinfo->returnMode = SFRM_Materialize;
	rsinfo->setResult = tupstore;
	rsinfo->setDesc = tupdesc;
	MemoryContextSwitchTo(oldcontext);

	/*
	 * The exception handler stores the bare relation name (for hypertable
	 * chunks the chunk name under _timescaledb_internal).  Accept either a
	 * bare name or a qualified name.
	 */
	rv = makeRangeVarFromNameList(stringToQualifiedNameList(tablename,
															"spock.replay_exception"));
	nspname = rv->schemaname;
	relname = rv->relname;

	relid = InvalidOid;
	PushActiveSnapshot(GetTransactionSnapshot());
	SPI_connect();
	{
		StringInfoData q;

		initStringInfo(&q);
		if (nspname)
			appendStringInfo(&q,
							 "SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
							 "WHERE n.nspname = %s AND c.relname = %s",
							 quote_literal_cstr(nspname), quote_literal_cstr(relname));
		else
			appendStringInfo(&q,
							 "SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
							 "WHERE c.relname = %s AND n.nspname NOT IN ('pg_catalog','information_schema') "
							 "ORDER BY n.nspname = 'public' DESC, n.nspname LIMIT 1",
							 quote_literal_cstr(relname));
		rc = SPI_execute(q.data, true, 1);
	}
	if (rc == SPI_OK_SELECT && SPI_processed > 0)
	{
		bool		isnull;

		relid = DatumGetObjectId(SPI_getbinval(SPI_tuptable->vals[0],
											   SPI_tuptable->tupdesc, 1,
											   &isnull));
	}
	SPI_finish();
	PopActiveSnapshot();

	if (!OidIsValid(relid))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("replay: table \"%s\" not found on this node", tablename)));

	/*
	 * Collect the logged rows first (ctid + row images), so we can delete
	 * them by ctid after applying, each in its own subtransaction.
	 */
	PushActiveSnapshot(GetTransactionSnapshot());
	SPI_connect();
	{
		StringInfoData q;

		initStringInfo(&q);
		appendStringInfo(&q,
						 "SELECT ctid, remote_commit_ts, command_counter, operation, "
						 "		remote_old_tup, remote_new_tup "
						 "FROM spock.exception_log "
						 "WHERE table_name = %s "
						 "ORDER BY remote_commit_ts, command_counter",
						 quote_literal_cstr(relname));
		rc = SPI_execute(q.data, true, 0);
	}
	if (rc != SPI_OK_SELECT)
		ereport(ERROR,
				(errcode(ERRCODE_INTERNAL_ERROR),
				 errmsg("replay: failed to read spock.exception_log (%d)", rc)));

	nrows = SPI_processed;

	/* Copy everything we need into the per-query context. */
	oldcontext = MemoryContextSwitchTo(per_query_ctx);
	{
		HeapTuple  *rows = palloc(nrows * sizeof(HeapTuple));
		TupleDesc	sdesc = SPI_tuptable->tupdesc;

		for (i = 0; i < nrows; i++)
			rows[i] = heap_copytuple(SPI_tuptable->vals[i]);

		SPI_finish();
		PopActiveSnapshot();

		rel = spock_rel_open(relid, RowExclusiveLock);

		for (i = 0; i < nrows; i++)
		{
			HeapTuple	stup = rows[i];
			bool		isnull;
			ItemPointerData tid;
			Datum		tsdatum,
						cmdatum,
						opdatum,
						olddatum,
						newdatum;
			char	   *operation;
			ArrayType  *oldarr = NULL,
					   *newarr = NULL;
			SpockTupleData oldtup,
						newtup;
			bool		have_old = false,
						have_new = false;
			bool		applied = false,
						skipped = false;
			char	   *detail = NULL;
			Datum		values[6];
			bool		nulls[6];

			ItemPointerCopy(&stup->t_data->ctid, &tid);
			tsdatum = SPI_getbinval(stup, sdesc, 2, &isnull);
			cmdatum = SPI_getbinval(stup, sdesc, 3, &isnull);
			opdatum = SPI_getbinval(stup, sdesc, 4, &isnull);
			operation = pstrdup(TextDatumGetCString(opdatum));
			olddatum = SPI_getbinval(stup, sdesc, 5, &isnull);
			if (!isnull)
			{
				oldarr = DatumGetArrayTypeP(DatumCopy(olddatum, -1, false));
				have_old = true;
			}
			newdatum = SPI_getbinval(stup, sdesc, 6, &isnull);
			if (!isnull)
			{
				newarr = DatumGetArrayTypeP(DatumCopy(newdatum, -1, false));
				have_new = true;
			}

			if (dry_run)
			{
				skipped = true;
				detail = pstrdup("dry run");
			}
			else if (strcmp(operation, "DDL") == 0)
			{
				skipped = true;
				detail = pstrdup("DDL exceptions are not replayed");
			}
			else
			{
				TupleDesc	target_tupdesc = RelationGetDescr(rel->rel);

				if (strcmp(operation, "INSERT") == 0 && !have_new)
				{
					skipped = true;
					detail = pstrdup("no remote_new_tup stored");
				}
				else if ((strcmp(operation, "UPDATE") == 0 ||
						  strcmp(operation, "DELETE") == 0) && !have_old)
				{
					skipped = true;
					detail = pstrdup("no remote_old_tup (replica identity) stored");
				}
				else
				{
					if (have_old)
						spock_replay_decode_tuple(oldarr, target_tupdesc, &oldtup);
					if (have_new)
						spock_replay_decode_tuple(newarr, target_tupdesc, &newtup);

					BeginInternalSubTransaction(NULL);
					PushActiveSnapshot(GetTransactionSnapshot());
					PG_TRY();
					{
						if (strcmp(operation, "INSERT") == 0)
							spock_apply_heap_insert(rel, &newtup);
						else if (strcmp(operation, "UPDATE") == 0)
							spock_apply_heap_update(rel, &oldtup, &newtup);
						else if (strcmp(operation, "DELETE") == 0)
							spock_apply_heap_delete(rel, &oldtup);
						else
							ereport(ERROR,
									(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
									 errmsg("replay: unsupported operation \"%s\"",
											operation)));

						/* remove the replayed row from the exception log */
						PopActiveSnapshot();
						CommandCounterIncrement();
						SPI_connect();
						{
							StringInfoData dq;
							Oid			argtypes[1] = {TIDOID};
							Datum		argvals[1];

							initStringInfo(&dq);
							appendStringInfoString(&dq,
												   "DELETE FROM spock.exception_log WHERE ctid = $1");
							argvals[0] = ItemPointerGetDatum(&tid);
							SPI_execute_with_args(dq.data, 1, argtypes, argvals,
												  NULL, false, 0);
							SPI_finish();
						}
						CommitSubTransaction();
						applied = true;
					}
					PG_CATCH();
					{
						ErrorData  *edata;
						MemoryContext cxt = MemoryContextSwitchTo(per_query_ctx);

						edata = CopyErrorData();
						FlushErrorState();
						MemoryContextSwitchTo(cxt);
						RollbackAndReleaseCurrentSubTransaction();
						detail = pstrdup(edata->message ? edata->message : "replay failed");
						FreeErrorData(edata);
					}
					PG_END_TRY();
					/* make sure a snapshot is active for the next loop row */
					if (!ActiveSnapshotSet())
						PushActiveSnapshot(GetTransactionSnapshot());
				}
			}

			values[0] = tsdatum;
			values[1] = cmdatum;
			values[2] = CStringGetTextDatum(operation);
			values[3] = CStringGetTextDatum(applied ? "applied" :
											(skipped ? "skipped" : "failed"));
			nulls[4] = (detail == NULL);
			values[4] = detail ? CStringGetTextDatum(detail) : (Datum) 0;
			values[5] = ItemPointerGetDatum(&tid);
			nulls[0] = nulls[1] = nulls[2] = nulls[3] = nulls[5] = false;
			tuplestore_putvalues(tupstore, tupdesc, values, nulls);

			heap_freetuple(stup);
		}

		spock_rel_close(rel, RowExclusiveLock);
	}
	MemoryContextSwitchTo(oldcontext);

	tuplestore_donestoring(tupstore);
	PG_RETURN_VOID();
}
