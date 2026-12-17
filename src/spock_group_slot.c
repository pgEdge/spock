/*-------------------------------------------------------------------------
 *
 * spock_group_slot.c
 *		Group replication slot subsystem.
 *
 * Thin C layer: slot naming, the per-database worker that drives the SQL
 * tick, and node create/drop hooks. All safety logic lives in the
 * spock.group_slot_* SQL functions so it is durable and survives restarts.
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "miscadmin.h"

#include "libpq/libpq-be.h"

#include "access/xact.h"
#include "catalog/pg_type.h"
#include "commands/dbcommands.h"
#include "executor/spi.h"
#include "postmaster/interrupt.h"
#include "storage/ipc.h"
#include "storage/latch.h"
#include "storage/proc.h"
#include "utils/builtins.h"
#include "utils/guc.h"
/* get_database_name() moved here from dbcommands.h in PG19 */
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/resowner.h"
#include "utils/snapmgr.h"

#include "pgstat.h"

#include "spock.h"
#include "spock_node.h"
#include "spock_worker.h"
#include "spock_group_slot.h"

PG_FUNCTION_INFO_V1(spock_local_group_slot_name_sql);

/* Build the slot name; sanitize to [a-z0-9_] like gen_slot_name(). */
static void
build_group_slot_name(Name out_name, const char *dbname, const char *nodename)
{
	char	   *cp;

	memset(NameStr(*out_name), 0, NAMEDATALEN);
	snprintf(NameStr(*out_name), NAMEDATALEN,
			 "%s%s_%s",
			 SPOCK_GROUP_SLOT_PREFIX,
			 shorten_hash(dbname, 20),
			 shorten_hash(nodename, 20));
	NameStr(*out_name)[NAMEDATALEN - 1] = '\0';

	for (cp = NameStr(*out_name); *cp; cp++)
	{
		if (!((*cp >= 'a' && *cp <= 'z') ||
			  (*cp >= '0' && *cp <= '9') ||
			  (*cp == '_')))
			*cp = '_';
	}
}

/* Fill out_name for the local node; false when there is no local node. */
bool
spock_build_local_group_slot_name(Name out_name)
{
	SpockLocalNode *local;
	char	   *dbname;

	local = get_local_node(false, true);
	if (local == NULL)
		return false;

	dbname = get_database_name(MyDatabaseId);
	build_group_slot_name(out_name, dbname, local->node->name);
	return true;
}

/* SQL: spock.local_group_slot_name() -> name (NULL when not a spock node). */
Datum
spock_local_group_slot_name_sql(PG_FUNCTION_ARGS)
{
	Name		out_name = (Name) palloc0(NAMEDATALEN);

	if (!spock_build_local_group_slot_name(out_name))
		PG_RETURN_NULL();

	PG_RETURN_NAME(out_name);
}

/*
 * Does the installed extension provide the group-slot SQL function with the
 * given signature?
 *
 * The new library can be loaded while the extension is still at the previous
 * version, in which case the group-slot objects do not exist yet.  Must be
 * called with an SPI connection and a snapshot already established.
 */
static bool
group_slot_function_exists(const char *signature)
{
	Oid			argtypes[1] = {TEXTOID};
	Datum		values[1];
	bool		isnull;
	Datum		present;

	values[0] = CStringGetTextDatum(signature);
	if (SPI_execute_with_args("SELECT pg_catalog.to_regprocedure($1) IS NOT NULL",
							  1, argtypes, values, NULL, true, 1) != SPI_OK_SELECT ||
		SPI_processed != 1)
		return false;

	present = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
							1, &isnull);
	return !isnull && DatumGetBool(present);
}

/*
 * Seed group-slot metadata for a freshly created local node. The physical
 * slot is created later by the worker: a logical slot cannot be created in a
 * transaction that has already written. No-op when the feature is disabled.
 */
void
spock_group_slot_init_local(Oid node_id)
{
	SpockNode  *node;
	NameData	slotname;
	char	   *dbname;
	Oid			argtypes[3];
	Datum		values[3];
	int			rc;

	if (!spock_group_slots_enabled)
		return;

	node = get_node(node_id, true);
	if (node == NULL)
		return;

	dbname = get_database_name(MyDatabaseId);
	build_group_slot_name(&slotname, dbname, node->name);

	if (SPI_connect() != SPI_OK_CONNECT)
	{
		elog(WARNING, "spock group slot: SPI_connect failed during node init");
		return;
	}

	/*
	 * With the new library loaded but the extension not updated yet, the
	 * group-slot tables do not exist.  Skip the seed then; the worker makes
	 * the row at its first tick after the update.
	 */
	if (!group_slot_function_exists("spock.group_slot_worker_tick()"))
	{
		SPI_finish();
		return;
	}

	argtypes[0] = OIDOID;
	values[0] = ObjectIdGetDatum(node_id);
	argtypes[1] = OIDOID;
	values[1] = ObjectIdGetDatum(MyDatabaseId);
	argtypes[2] = NAMEOID;
	values[2] = NameGetDatum(&slotname);

	rc = SPI_execute_with_args("INSERT INTO spock.group_slot_state (node_id, dboid, slot_name) "
							   "VALUES ($1, $2, $3) "
							   "ON CONFLICT (node_id) DO NOTHING",
							   3, argtypes, values, NULL, false, 0);

	if (rc != SPI_OK_INSERT && rc != SPI_OK_INSERT_RETURNING)
		elog(WARNING, "spock group slot: metadata seed failed (rc=%d)", rc);

	SPI_finish();
}

/*
 * Drop the group slot of the local node and delete its state.  Only called
 * from spock_drop_node(); ordinary cleanup never matches the "spkgrp_"
 * prefix.  A failure here is a warning, so that it cannot keep a node from
 * being dropped.
 */
void
spock_group_slot_drop_local(void)
{
	if (SPI_connect() != SPI_OK_CONNECT)
	{
		elog(WARNING, "spock group slot: SPI_connect failed during node drop");
		return;
	}

	if (group_slot_function_exists("spock.group_slot_remove()") &&
		SPI_execute("SELECT spock.group_slot_remove()", false, 0) != SPI_OK_SELECT)
		elog(WARNING, "spock group slot: could not remove the group slot");

	SPI_finish();
}

/*
 * Run one maintenance tick in its own transaction.
 *
 * An error is reported as a warning and the transaction is aborted, so the
 * worker stays up and tries again at the next tick.
 *
 * Returns false when the database has no local node any more: there is
 * nothing left for the worker to do then.
 */
static bool
spock_group_slot_do_tick(void)
{
	MemoryContext oldcontext = CurrentMemoryContext;
	volatile bool have_node = true;

	/* Latched while the extension is behind, so the notice is logged once. */
	static bool skew_reported = false;

	PG_TRY();
	{
		/*
		 * A background worker has to set the statement start time itself.
		 * Without this, now() would stay at the time the worker started, and
		 * the progress of a member would never look stale.
		 */
		SetCurrentStatementStartTimestamp();
		StartTransactionCommand();
		if (SPI_connect() != SPI_OK_CONNECT)
			elog(ERROR, "SPI_connect failed");
		PushActiveSnapshot(GetTransactionSnapshot());
		pgstat_report_activity(STATE_RUNNING,
							   "spock.group_slot_worker_tick()");

		if (get_local_node(false, true) == NULL)
			have_node = false;
		else if (!group_slot_function_exists("spock.group_slot_worker_tick()"))
		{
			if (!skew_reported)
			{
				ereport(LOG,
						(errmsg("spock group slot: the installed extension does "
								"not provide group-slot support yet"),
						 errhint("Run \"ALTER EXTENSION spock UPDATE\"; the "
								 "worker resumes on its own once it is done.")));
				skew_reported = true;
			}
		}
		else
		{
			int			rc;

			skew_reported = false;
			rc = SPI_execute("SELECT spock.group_slot_worker_tick()", false, 0);
			if (rc != SPI_OK_SELECT)
				elog(ERROR, "SPI_execute failed: %s",
					 SPI_result_code_string(rc));
		}

		if (SPI_finish() != SPI_OK_FINISH)
			elog(ERROR, "SPI_finish failed");
		PopActiveSnapshot();
		CommitTransactionCommand();
	}
	PG_CATCH();
	{
		ErrorData  *edata;

		MemoryContextSwitchTo(oldcontext);
		edata = CopyErrorData();
		FlushErrorState();

		AbortOutOfAnyTransaction();

		ereport(WARNING,
				(errmsg("spock group slot maintenance tick failed: %s",
						edata->message),
				 errhint("The group slot horizon was not advanced this cycle; "
						 "it will be retried on the next tick.")));
		FreeErrorData(edata);
	}
	PG_END_TRY();

	pgstat_report_activity(STATE_IDLE, NULL);

	return have_node;
}

/* Worker entry point. One per database, started by the manager. */
void
spock_group_slot_main(Datum main_arg)
{
	int			slot = DatumGetInt32(main_arg);

	spock_worker_attach(slot, SPOCK_WORKER_GROUP_SLOT);

	CurrentResourceOwner = ResourceOwnerCreate(NULL, "spock group slot");

	elog(LOG, "starting spock group slot worker for database %s",
		 MyProcPort && MyProcPort->database_name ? MyProcPort->database_name : "?");

	while (!got_SIGTERM)
	{
		int			rc;
		long		timeout_ms;

		if (ConfigReloadPending)
		{
			ConfigReloadPending = false;
			ProcessConfigFile(PGC_SIGHUP);
		}

		/* Turned off at runtime: exit; the manager restarts us if re-enabled. */
		if (!spock_group_slots_enabled)
		{
			elog(LOG, "spock group slot worker exiting: feature disabled");
			proc_exit(0);
		}

		if (!spock_group_slot_do_tick())
		{
			elog(LOG, "spock group slot worker exiting: no local node");
			proc_exit(0);
		}

		timeout_ms = (long) spock_group_slots_worker_interval * 1000L;
		if (timeout_ms < 1000L)
			timeout_ms = 1000L;

		rc = WaitLatch(&MyProc->procLatch,
					   WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH,
					   timeout_ms);

		ResetLatch(&MyProc->procLatch);

		if (rc & WL_POSTMASTER_DEATH)
			proc_exit(1);

		CHECK_FOR_INTERRUPTS();
	}

	proc_exit(0);
}
