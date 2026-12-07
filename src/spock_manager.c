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

#include "access/xact.h"

#include "commands/dbcommands.h"
#include "commands/extension.h"

#include "postmaster/interrupt.h"

#include "storage/ipc.h"
#include "storage/proc.h"

#include "utils/lsyscache.h"	/* PG19 moved get_database_name() here */
#include "utils/memutils.h"
#include "utils/guc.h"
#include "utils/resowner.h"
#include "utils/timestamp.h"

#include "pgstat.h"

#include "spock_node.h"
#include "spock_worker.h"
#include "spock_group_slot.h"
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

	/*
	 * Maintain the per-database group-slot worker.  Start one when the
	 * feature is enabled and none is running; stop any running worker when
	 * the feature is turned off.  The group-slot worker only exists while a
	 * local node is configured (we already returned above otherwise).
	 */
	{
		SpockWorker *gsw;
		bool		gs_running;

		LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
		gsw = spock_group_slot_find(MySpockWorker->dboid);
		gs_running = spock_worker_running(gsw);
		LWLockRelease(SpockCtx->lock);

		if (spock_group_slots_enabled && !gs_running)
		{
			SpockWorker gw;

			memset(&gw, 0, sizeof(SpockWorker));
			gw.worker_type = SPOCK_WORKER_GROUP_SLOT;
			gw.dboid = MySpockWorker->dboid;
			spock_worker_register(&gw);
		}
		else if (!spock_group_slots_enabled && gs_running)
		{
			LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
			gsw = spock_group_slot_find(MySpockWorker->dboid);
			if (spock_worker_running(gsw))
				spock_worker_kill(gsw);
			LWLockRelease(SpockCtx->lock);
		}
	}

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

		/*
		 * Pick up configuration changes so that runtime toggles (for example
		 * spock.group_slots_enabled) take effect without a restart.
		 */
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
