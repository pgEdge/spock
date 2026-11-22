/*-------------------------------------------------------------------------
 *
 * spock_manager.c
 * 		spock worker for managing apply workers in a database
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "miscadmin.h"

#include "access/commit_ts.h"
#include "access/xact.h"

#include "commands/dbcommands.h"
#include "commands/extension.h"

#include "postmaster/interrupt.h"

#include "storage/ipc.h"
#include "storage/proc.h"

#include "utils/guc.h"
#include "utils/lsyscache.h"	/* PG19 moved get_database_name() here */
#include "utils/memutils.h"
#include "utils/resowner.h"
#include "utils/timestamp.h"

#include "pgstat.h"

#include "spock_node.h"
#include "spock_toast_repair.h"
#include "spock_worker.h"
#include "spock.h"

PGDLLEXPORT void spock_manager_main(Datum main_arg);

/*
 * What the manager needs to know about an apply worker slot.  It is copied
 * while the lock is held: once the lock is released the slot can be given to
 * another worker, of another subscription or of another type.
 */
typedef struct ListedWorker
{
	int			slot;			/* index into SpockCtx->workers */
	uint16		generation;
	Oid			subid;
	bool		running;
	bool		matched;		/* belongs to an enabled subscription */
	TimestampTz terminated_at;
	int			restart_delay;
} ListedWorker;

/*
 * Manage the apply workers - start new ones, kill old ones.
 */
static long
manage_apply_workers(void)
{
	SpockLocalNode *node;
	List	   *subscriptions;
	List	   *workers;
	List	   *subs_to_start = NIL;
	ListCell   *slc,
			   *wlc;
	long		ret = restart_delay_default;
	ListedWorker *listed;
	int			nlisted = 0;
	int			i;

	/*
	 * Get list of existing workers.  The subscriptions are read without the
	 * lock, so they are matched against this copy and not against the slots.
	 */
	LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
	workers = spock_apply_find_all(MySpockWorker->dboid);
	listed = palloc0(sizeof(ListedWorker) * Max(list_length(workers), 1));
	foreach(wlc, workers)
	{
		SpockWorker *worker = (SpockWorker *) lfirst(wlc);
		ListedWorker *lw = &listed[nlisted++];

		lw->slot = worker - &SpockCtx->workers[0];
		lw->generation = worker->generation;
		lw->subid = worker->worker.apply.subid;
		lw->running = spock_worker_running(worker);
		lw->terminated_at = worker->terminated_at;
		lw->restart_delay = worker->restart_delay;
	}
	LWLockRelease(SpockCtx->lock);
	list_free(workers);

	StartTransactionCommand();

	/* Get local node, exit if not found. */
	node = get_local_node(true, true);
	if (!node)
		proc_exit(0);

	/* Get list of subscribers. */
	subscriptions = get_node_subscriptions(node->node->id, false);

	/* Check for active workers for each subscription. */
	foreach(slc, subscriptions)
	{
		SpockSubscription *sub = (SpockSubscription *) lfirst(slc);
		ListedWorker *apply = NULL;

		/*
		 * Skip if subscription not enabled. This must be called before the
		 * following search loop because we want to kill any workers for
		 * disabled subscription.
		 */
		if (!sub->enabled)
			continue;

		/* Check if the subscription already has registered worker. */
		for (i = 0; i < nlisted; i++)
		{
			if (!listed[i].matched && listed[i].subid == sub->id)
			{
				apply = &listed[i];
				apply->matched = true;
				break;
			}
		}

		/* Skip if the worker was already registered. */
		if (apply && apply->running)
			continue;

		/*
		 * Check if this is a terminated worker and if we want to restart it
		 * now.
		 */
		if (apply && apply->terminated_at != 0)
		{
			TimestampTz restart_time;
			TimestampTz now = GetCurrentTimestamp();

			/*
			 * The requested restart time is restart_delay ms after the
			 * apply-worker had terminated.
			 */
			restart_time = TimestampTzPlusMilliseconds(apply->terminated_at,
													   apply->restart_delay);

			/*
			 * If it is not time to restart this apply-worker yet then skip
			 * it, but adjust the return value to the lowest ms when this
			 * function needs to be called again.
			 */
			if (restart_time >= now)
			{
				long		delay;

				delay = TimestampDifferenceMilliseconds(now,
														restart_time);

				if (delay < ret)
					ret = delay;

				continue;
			}
		}

		subs_to_start = lappend(subs_to_start, sub);
	}

	foreach(slc, subs_to_start)
	{
		SpockSubscription *sub = (SpockSubscription *) lfirst(slc);
		SpockWorker apply;

		memset(&apply, 0, sizeof(SpockWorker));
		apply.worker_type = SPOCK_WORKER_APPLY;
		apply.dboid = MySpockWorker->dboid;
		apply.worker.apply.subid = sub->id;
		apply.worker.apply.sync_pending = true;
		apply.worker.apply.replay_stop_lsn = InvalidXLogRecPtr;

		spock_worker_register(&apply);
	}

	CommitTransactionCommand();

	/* Kill any remaining running workers that should not be running. */
	LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
	for (i = 0; i < nlisted; i++)
	{
		SpockWorker *worker = &SpockCtx->workers[listed[i].slot];

		if (listed[i].matched)
			continue;

		/*
		 * The slot was registered again since the list was made: by the apply
		 * worker started above, or by a table sync worker.  It is not the
		 * worker that was found to be left over.
		 */
		if (worker->worker_type != SPOCK_WORKER_APPLY ||
			worker->generation != listed[i].generation)
			continue;

		spock_worker_kill(worker);

		/* Cleanup old info about crashed apply workers. */
		if (worker->terminated_at != 0)
		{
			elog(DEBUG2, "cleaning spock worker slot %d", listed[i].slot);
			worker->worker_type = SPOCK_WORKER_NONE;
			worker->terminated_at = 0;
		}
	}
	LWLockRelease(SpockCtx->lock);
	pfree(listed);

	/*
	 * Let's guard against a zero restart delay so that an external latch
	 * would have some timeout.
	 */
	return Max(ret, SPOCK_RESTART_MIN_DELAY);
}

/*
 * Start the TOAST repair worker when spock.toast_divergence_repair is on
 * and stop it when the GUC is turned off.  A worker that exited with an
 * error is restarted after its restart delay, like an apply worker.
 */
static void
manage_toast_repair_worker(void)
{
	static bool register_warned = false;
	MemoryContext oldcxt = CurrentMemoryContext;
	SpockWorker *w;
	SpockWorker reg;

	/*
	 * The repair reads and stamps commit timestamps.  The setting needs a
	 * restart to change, so warn once and never start the worker.
	 */
	if (spock_toast_divergence_repair && !track_commit_timestamp)
	{
		static bool warned = false;

		if (!warned)
			ereport(WARNING,
					(errmsg("spock.toast_divergence_repair is on but track_commit_timestamp is off; not starting the TOAST repair worker")));
		warned = true;
		return;
	}

	LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
	w = spock_toast_repair_find(MySpockWorker->dboid);

	if (!spock_toast_divergence_repair)
	{
		if (spock_worker_running(w))
			spock_worker_kill(w);
		else if (w != NULL && w->terminated_at != 0)
		{
			/* The slot of a worker that ended in an error. */
			w->worker_type = SPOCK_WORKER_NONE;
			w->terminated_at = 0;
		}
		LWLockRelease(SpockCtx->lock);
		return;
	}

	if (spock_worker_running(w))
	{
		LWLockRelease(SpockCtx->lock);
		return;
	}

	if (w != NULL && w->terminated_at != 0)
	{
		TimestampTz restart_time;

		restart_time = TimestampTzPlusMilliseconds(w->terminated_at,
												   w->restart_delay);
		if (restart_time >= GetCurrentTimestamp())
		{
			LWLockRelease(SpockCtx->lock);
			return;
		}
	}
	LWLockRelease(SpockCtx->lock);

	memset(&reg, 0, sizeof(SpockWorker));
	reg.worker_type = SPOCK_WORKER_REPAIR;
	reg.dboid = MySpockWorker->dboid;

	/*
	 * Registering fails when no background worker slot is free.  That must
	 * not take the manager down with it: warn once and try again on a later
	 * round.
	 */
	PG_TRY();
	{
		StartTransactionCommand();
		spock_worker_register(&reg);
		CommitTransactionCommand();
		register_warned = false;
	}
	PG_CATCH();
	{
		ErrorData  *edata;

		MemoryContextSwitchTo(oldcxt);
		edata = CopyErrorData();
		FlushErrorState();
		AbortCurrentTransaction();
		MemoryContextSwitchTo(oldcxt);
		if (!register_warned)
			ereport(WARNING,
					(errmsg("could not start the TOAST repair worker: %s", edata->message),
					 errhint("Raise max_worker_processes, or turn spock.toast_divergence_repair off.")));
		register_warned = true;
		FreeErrorData(edata);
	}
	PG_END_TRY();
}

/*
 * Entry point for manager worker.
 */
void
spock_manager_main(Datum main_arg)
{
	int			slot = DatumGetInt32(main_arg);
	Oid			extoid;

	/* Setup shmem. */
	spock_worker_attach(slot, SPOCK_WORKER_MANAGER);

	CurrentResourceOwner = ResourceOwnerCreate(NULL, "spock manager");

	StartTransactionCommand();

	/* If the extension is not installed in this DB, exit. */
	extoid = get_extension_oid(EXTENSION_NAME, true);
	if (!OidIsValid(extoid))
		proc_exit(0);

	elog(LOG, "starting spock database manager for database %s",
		 get_database_name(MyDatabaseId));

	CommitTransactionCommand();

	/* Use separate transaction to avoid lock escalation. */
	StartTransactionCommand();
	spock_manage_extension();
	CommitTransactionCommand();

	/* Main wait loop. */
	while (!got_SIGTERM)
	{
		int			rc;
		int			sleep_timer;

		if (ConfigReloadPending)
		{
			ConfigReloadPending = false;
			ProcessConfigFile(PGC_SIGHUP);
		}

		/*
		 * Launch or restart apply-workers. This determines how long we have
		 * to wait before doing this again based on the restart delay of any
		 * abnormally terminated worker (possibly due to connection errors or
		 * exception handling).
		 */
		sleep_timer = manage_apply_workers();

		manage_toast_repair_worker();

		rc = WaitLatch(&MyProc->procLatch,
					   WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH,
					   sleep_timer);

		ResetLatch(&MyProc->procLatch);

		/* emergency bailout if postmaster has died */
		if (rc & WL_POSTMASTER_DEATH)
			proc_exit(1);

		CHECK_FOR_INTERRUPTS();
	}

	proc_exit(0);
}
