/*-------------------------------------------------------------------------
 *
 * spock_apply.c
 * 		spock apply logic
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "miscadmin.h"
#include "libpq-fe.h"
#include "pgstat.h"

#include "access/htup_details.h"
#include "access/xact.h"

#include "catalog/namespace.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_type.h"
#include "catalog/catalog.h"

#include "commands/async.h"
#include "commands/dbcommands.h"
#include "commands/sequence.h"
#include "commands/tablecmds.h"

#include "executor/executor.h"
#include "executor/spi.h"

#include "libpq/pqformat.h"

#include "mb/pg_wchar.h"

#include "nodes/makefuncs.h"
#include "nodes/parsenodes.h"

#include "optimizer/planner.h"
#include "postmaster/interrupt.h"
#include "access/xlog_internal.h"
#include "access/xloginsert.h"
#include "replication/origin.h"
#include "replication/reorderbuffer.h"
#include "replication/walsender.h"

#include "rewrite/rewriteHandler.h"

#include "storage/buffile.h"
#include "storage/ipc.h"
#include "storage/lmgr.h"
#include "storage/proc.h"

#include "tcop/pquery.h"
#include "tcop/utility.h"

#include "utils/builtins.h"

#include "utils/builtins.h"

#include "utils/acl.h"
#include "utils/fmgroids.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/pg_lsn.h"
#include "utils/snapmgr.h"
/* PG19 no longer pulls wait_event.h in via pgstat.h; include it explicitly */
#include "utils/wait_event.h"
#include "replication/syncrep.h"
#include "replication/walsender_private.h"

#include "spock_autoddl.h"
#include "spock_change_log.h"
#include "spock_common.h"
#include "spock_conflict.h"
#include "spock_executor.h"
#include "spock_monitor.h"
#include "spock_node.h"
#include "spock_progress_recovery.h"
#include "spock_proto_native.h"
#include "spock_queue.h"
#include "spock_relcache.h"
#include "spock_repset.h"
#include "spock_rpc.h"
#include "spock_sync.h"
#include "spock_worker.h"
#include "spock_apply.h"
#include "spock_apply_heap.h"
#include "spock_exception_handler.h"
#include "spock_common.h"
#include "spock_readonly.h"
#include "spock.h"
#include "spock_injection.h"
#include "spock_jsonb_utils.h"

#include "spock_compat.h"

PGDLLEXPORT void spock_apply_main(Datum main_arg);

static bool in_remote_transaction = false;
static bool first_begin_at_startup = true;
static XLogRecPtr remote_origin_lsn = InvalidXLogRecPtr;
static RepOriginId remote_origin_id = InvalidRepOriginId;

/*
 * The replication origin this worker's session set up, whose progress the
 * commit records do not carry; see log_origin_progress().  Set by the apply
 * worker and by the sync worker before its catch-up.
 */
RepOriginId spock_session_origin_id = InvalidRepOriginId;
static char *remote_origin_name = NULL;
static TimeOffset apply_delay = 0;
static TimestampTz required_commit_ts = 0;

/*
 * Local origin for the current forwarded transaction's peer, if any.
 * Resolved fresh per ORIGIN message (handle_origin()), not cached --
 * a cached RepOriginId can be silently reassigned to an unrelated
 * origin once its subscription is dropped.
 */
static RepOriginId forwarded_local_origin_id = InvalidRepOriginId;

static Oid	QueueRelid = InvalidOid;

static List *SyncingTables = NIL;

SpockApplyWorker *MyApplyWorker = NULL;
SpockSubscription *MySubscription = NULL;
int			my_exception_log_index = -1;

static PGconn *applyconn = NULL;

typedef struct ApplyReplayEntryData ApplyReplayEntry;
struct ApplyReplayEntryData
{
	StringInfoData copydata;
	bool		from_pq;		/* true if data was allocated by libpq
								 * (PQgetCopyData) */
	ApplyReplayEntry *next;
};
static MemoryContext ApplyReplayContext = NULL;
static ApplyReplayEntry * apply_replay_head = NULL;
static ApplyReplayEntry * apply_replay_tail = NULL;

/*
 * NULL if apply worker is in normal mode.  Points to the current element of
 * the replay queue (to be replayed in DISCARD mode or logged during dry-run
 * in TRANSDISCARD or SUB_DISABLE modes).  Must be NULL when a spilled record
 * is read from disk.
 */
static ApplyReplayEntry * apply_replay_next = NULL;

/* Total bytes of libpq-allocated data held by in-memory queue entries */
static uint64 apply_replay_bytes = 0;

static bool apply_replay_mode = false;	/* true when replaying */
static BufFile *apply_replay_spill_file = NULL;
static bool apply_replay_spilling = false;
static int	apply_replay_spill_count = 0;
static int	apply_replay_spill_read = 0;

/*
 * A message counter for the xact, for debugging. We don't send
 * the remote change LSN with messages, so this aids identification
 * of which change causes an error.
 */
static uint32 xact_action_counter;

/*
 * Flag if trasaction had any exceptions for sub_disable handling
 * at commit time.
 */
static bool xact_had_exception = false;

/* The failing transaction's first error has been reported to the monitor. */
static bool xact_error_reported = false;

typedef struct SPKFlushPosition
{
	dlist_node	node;
	XLogRecPtr	local_end;
	XLogRecPtr	remote_end;
} SPKFlushPosition;

static dlist_head lsn_mapping = DLIST_STATIC_INIT(lsn_mapping);

typedef struct ApplyExecState
{
	EState	   *estate;
	EPQState	epqstate;
	ResultRelInfo *resultRelInfo;
	TupleTableSlot *slot;
} ApplyExecState;

typedef struct ActionErrCallbackArg
{
	const char *action_name;
	SpockRelation *rel;
	bool		is_ddl_or_drop;
} ActionErrCallbackArg;

static ActionErrCallbackArg errcallback_arg;
TransactionId remote_xid;

/*
 * Per-transaction feedback hold for the synchronous-replica path.
 *
 * When a local synchronous standby is configured (synchronous_standby_names
 * is set), we cannot report a remote commit LSN back to the publisher until
 * the corresponding local commit has been flushed on that sync standby --
 * otherwise the publisher could advance its slot past changes that a
 * fail-over of THIS node has not yet preserved.
 *
 * The two LSNs are not interchangeable:
 *   - local_commit_lsn  is the subscriber's XactLastCommitEnd, used ONLY to
 *                       compare against WalSndCtl->lsn[SYNC_REP_WAIT_FLUSH]
 *                       to decide when the hold can be released.
 *   - remote_recvpos / remote_writepos / remote_flushpos are positions in
 *                       the publisher's WAL stream.  These are what we send
 *                       in the standby-status feedback message; the
 *                       publisher writes flushpos into the slot's
 *                       confirmed_flush_lsn.
 *
 * A prior version of this struct stored only "recvpos" and reused it for
 * both purposes -- the local LSN ended up being sent to the publisher,
 * which then poisoned the slot's confirmed_flush_lsn with a value from a
 * different WAL space.  After a failover, the new primary would resume from
 * that bogus LSN and silently drop every transaction in the window.
 */
typedef struct RemoteSyncPosition
{
	dlist_node	node;
	XLogRecPtr	local_commit_lsn;	/* gating: subscriber's XactLastCommitEnd */
	XLogRecPtr	remote_recvpos; /* feedback: publisher write LSN */
	XLogRecPtr	remote_flushpos;	/* feedback: publisher flush LSN */
	XLogRecPtr	remote_writepos;	/* feedback: publisher apply LSN */
} RemoteSyncPosition;

/*
 * Queue of structure RemoteSyncPosition to Save the LSN in
 * case of Synchronous replica is attached
 */
static dlist_head sync_replica_lsn = DLIST_STATIC_INIT(sync_replica_lsn);

/*
 * We enable skipping all data modification changes (INSERT, UPDATE, etc.) for
 * the subscription if the remote transaction's finish LSN matches the sub_skip_lsn.
 * Once we start skipping changes, we don't stop it until we skip all changes of
 * the transaction even if spock.subscription is updated and MySubscription->skiplsn
 * gets changed or reset during that. The sub_skip_lsn is cleared after successfully
 * skipping the transaction or applying non-empty transaction. The latter prevents
 * the mistakenly specified sub_skip_lsn from being left.
 */
static XLogRecPtr skip_xact_finish_lsn = InvalidXLogRecPtr;
#define is_skipping_changes() (unlikely(!XLogRecPtrIsInvalid(skip_xact_finish_lsn)))

/* How often the apply worker runs spock_cleanup_resolutions() (milliseconds). */
#define RESOLUTIONS_CLEANUP_INTERVAL_MS (86400L * 1000L)

/* Poll interval for releasing commits held for the sync standby */
#define SYNC_HOLD_POLL_MS 50L

/*
 * Is a physical synchronous standby configured?
 *
 * Holds protect a failover of this node to its physical standby, so a
 * synchronous_standby_names that names only subscribers of other nodes does
 * not count: waiting on them is what the other node waits on in turn.  A
 * physical standby that is named but down does count.
 *
 * The checkpointer evaluates synchronous_standby_names into
 * sync_standbys_status and sets SYNC_STANDBY_INIT when done.  Until then
 * DEFINED is not meaningful, so fall back to the GUC value, as core does.
 * Treating the uninitialized state as "none" would let a starting worker
 * report positions the standby has not flushed.
 */
static bool
sync_standby_configured(void)
{
	uint8		status = WalSndCtl->sync_standbys_status;
	bool		defined;

	if (status & SYNC_STANDBY_INIT)
		defined = (status & SYNC_STANDBY_DEFINED) != 0;
	else
		defined = SyncRepStandbyNames != NULL && SyncRepStandbyNames[0] != '\0';

	return defined && spock_physical_sync_standby_configured();
}

/*
 * Whereas MessageContext is used for the duration of a transaction,
 * ApplyOperationContext can be used for individual operations
 */
static MemoryContext ApplyOperationContext = NULL;

/* Functions for skipping changes */
static void maybe_start_skipping_changes(XLogRecPtr finish_lsn);
static void stop_skipping_changes(void);
static void clear_subscription_skip_lsn(XLogRecPtr finish_lsn);

static void handle_queued_message(HeapTuple msgtup, bool tx_just_started);
static void handle_startup_param(const char *key, const char *value);
static bool parse_bool_param(const char *key, const char *value);
static void process_syncing_tables(XLogRecPtr end_lsn);
static void reread_unsynced_tables(Oid subid);
static void start_sync_worker(Name nspname, Name relname);
static void spock_apply_worker_shmem_exit(int code, Datum arg);
static void spock_apply_worker_on_exit(int code, Datum arg);
static void spock_apply_worker_attach(void);
static void spock_apply_worker_detach(void);

static bool should_log_exception(bool failed);
static void clear_transient_exception_state(const char *reason);
static char *errmsg_with_sqlstate(ErrorData *edata);
static void prepare_transient_error_retry(ErrorData *edata, const char *what);

static ApplyReplayEntry * apply_replay_entry_create(int r, char *buf);
static void apply_replay_entry_free(ApplyReplayEntry * entry);
static void apply_replay_queue_reset(void);
static void append_feedback_position(XLogRecPtr local_commit_lsn,
									 XLogRecPtr remote_commit_lsn);
static void get_feedback_position(XLogRecPtr *recvpos, XLogRecPtr *writepos,
								  XLogRecPtr *flushpos, XLogRecPtr *max_recvpos);
static void UpdateWorkerStats(XLogRecPtr last_received, XLogRecPtr last_inserted);
static RepOriginId resolve_forward_peer_origin(RepOriginId remote_origin_id);
static void resolve_forwarded_origin_for_transaction(RepOriginId remote_origin_id);
static void maybe_advance_forwarded_origin(XLogRecPtr local_lsn, bool xact_had_exception);
static ApplyReplayEntry * apply_replay_queue_next_entry(void);
static bool apply_replay_queue_append_entry(ApplyReplayEntry * *entry_p,
											StringInfo *msg_p);
static void apply_replay_queue_start_replay(void);
static void apply_replay_spill_write_entry(int len, char *data);
static ApplyReplayEntry * apply_replay_spill_read_entry(void);
static void request_initial_status_update(PGconn *conn, XLogRecPtr startpos);

/* Wrapper for latch for waiting for previous transaction to commit */
void
wait_for_previous_transaction(void)
{
	/*
	 * Sleep on a cv to be woken up once our the required predecessor has
	 * commited.
	 */
	for (;;)
	{
		/*
		 * If our immediate predecessor has been processed, then break this
		 * loop and process this transaction. Otherwise, wait for the
		 * predecessor to commit.
		 */
		if (apply_worker_get_prev_remote_ts() == required_commit_ts ||
			required_commit_ts == 0)
		{
			break;
		}

		CHECK_FOR_INTERRUPTS();

		if (ConfigReloadPending)
		{
			ConfigReloadPending = false;
			ProcessConfigFile(PGC_SIGHUP);
		}

		/*
		 * The value of prev_remote_ts might be erroneous as it could have
		 * changed since we we last checked it.
		 */
		elog(DEBUG1, "SPOCK: slot-group '%s' WAIT for ts [current proccessed"
			 ", required] [" INT64_FORMAT ", " INT64_FORMAT "]",
			 MySubscription->slot_name,
			 apply_worker_get_prev_remote_ts(),
			 required_commit_ts);

		/* Latch */
		ConditionVariableTimedSleep(&MyApplyWorker->apply_group->prev_processed_cv,
									1,
									WAIT_EVENT_LOGICAL_APPLY_MAIN);
	}
	ConditionVariableCancelSleep();
}

/* Wrapper to wake up all waiters for previous transaction to commit */
void
awake_transaction_waiters(void)
{
	ConditionVariableBroadcast(&MyApplyWorker->apply_group->prev_processed_cv);
}

/*
 * This function returns true when:
 * - exception_logging is not equal to LOG_NONE, and
 *   - Subtransaction failed
 *   OR
 *   - Subtransaction succeeded, and
 *   - exception_behaviour is TRANSDISCARD | SUB_DISABLE or
 *     exception_logging is LOG_ALL
 */
static bool
should_log_exception(bool failed)
{
	if (exception_logging != LOG_NONE)
	{
		if (failed)
			return true;
		else if (exception_logging == LOG_ALL ||
				 exception_behaviour == TRANSDISCARD ||
				 exception_behaviour == SUB_DISABLE)
			return true;
	}

	return false;
}

/*
 * Reset one exception log entry to the "no failure recorded" state.
 *
 * Only the apply worker of the subscription named in slot_name ever writes its
 * own entry, so no lock is taken here.  The caller must have established that
 * the recorded failure is not the transaction about to be applied; wiping the
 * entry of a failure that is still pending would lose the root cause we report
 * for it.
 *
 * local_tuple is included deliberately.  It is a HeapTuple copied into
 * ApplyOperationContext by the conflict handling code, and every path that
 * reaches here has already reset that context, so the pointer parked in shared
 * memory is dangling.
 */
static void
clear_exception_log_entry(SpockExceptionLog *entry)
{
	Assert(entry != NULL);

	entry->commit_lsn = InvalidXLogRecPtr;
	entry->local_tuple = NULL;
	entry->initial_error_message[0] = '\0';
	entry->failed_action = 0;
}

/*
 * Name of this worker's entry in the shared exception log.
 *
 * A table sync worker runs for the same subscription as its apply worker,
 * and while it catches up it is sent the transaction the apply worker is in
 * the middle of.  The apply worker has put that transaction's commit LSN in
 * its entry, so a sync worker sharing the entry would take the transaction
 * for one that failed before, and discard it or disable the subscription.
 * A sync worker therefore has an entry of its own, under its slot name,
 * which it gives back when it exits.
 */
static const char *
exception_log_entry_name(void)
{
	if (MySpockWorker->worker_type == SPOCK_WORKER_SYNC)
		return MySubscription->slot_name;
	return MySubscription->name;
}

/*
 * Give back a sync worker's entry.  No lock: the worker may be exiting on
 * an error raised while it held one, and clearing the first byte of the
 * name is all that makes the entry free.
 */
static void
exception_log_entry_release(int code, Datum arg)
{
	SpockExceptionLog *entry = &exception_log_ptr[DatumGetInt32(arg)];

	clear_exception_log_entry(entry);
	NameStr(entry->slot_name)[0] = '\0';
}

/*
 * Forget the in-flight transaction marker after a transient failure on the
 * normal apply path.
 *
 * handle_begin() records commit_lsn in shared memory before any changes are
 * applied.  That marker normally lets a restarted worker recognize a
 * transaction which failed during apply and replay it under the configured
 * exception policy.  A transient failure is different -- a provider disconnect,
 * or a retryable local abort such as being chosen as a deadlock victim:
 * PostgreSQL aborts the local transaction and the replication origin is
 * deliberately left at the last durable commit so the provider can send the
 * transaction again.
 *
 * Leaving commit_lsn behind makes the replacement worker misclassify that
 * retransmitted transaction as an apply failure.  In SUB_DISABLE mode it then
 * performs a read-only exception replay and disables the subscription instead
 * of applying the transaction.  Clear the marker only for a first-pass
 * transient failure.  Genuine apply failures and failures during exception
 * replay retain their state.  reason names the cause for the debug message.
 */
static void
clear_transient_exception_state(const char *reason)
{
	SpockExceptionLog *exception_log;

	if (!in_remote_transaction ||
		MyApplyWorker == NULL ||
		MyApplyWorker->use_try_block ||
		xact_had_exception ||
		exception_log_ptr == NULL ||
		my_exception_log_index < 0)
		return;

	exception_log = &exception_log_ptr[my_exception_log_index];
	clear_exception_log_entry(exception_log);

	elog(DEBUG1, "SPOCK %s: cleared transient exception state after %s",
		 MySubscription->name, reason);
}

/*
 * Common bookkeeping before rethrowing a transient apply error.  what names
 * the class of error for the log line.  The caller must PG_RE_THROW() straight
 * afterwards, which has to happen in the PG_CATCH() scope itself.
 */
static void
prepare_transient_error_retry(ErrorData *edata, const char *what)
{
	clear_transient_exception_state("transient apply error");

	/*
	 * Pace retries with restart_delay_default rather than the
	 * restart_delay_on_exception (default 0) that handle_begin() installs, so
	 * a condition that never clears does not spin the worker.
	 */
	MySpockWorker->restart_delay = restart_delay_default;

	elog(LOG, "SPOCK %s: %s, will restart and retry: %s",
		 MySubscription->name, what, errmsg_with_sqlstate(edata));
}

/*
 * Are changes to the table skipped at this sync status?  Its contents arrive
 * from the sync worker until the table is ready.
 */
static bool
sync_status_skips_changes(SpockSyncStatus *sync)
{
	return sync->status != SYNC_STATUS_READY &&
		!(sync->status == SYNC_STATUS_SYNCDONE &&
		  sync->statuslsn <= replorigin_session_origin_lsn);
}

/*
 * Are changes to the named table skipped because of its cached sync status?
 */
static bool
table_sync_skips_changes(const char *nspname, const char *relname)
{
	ListCell   *lc;

	foreach(lc, SyncingTables)
	{
		SpockSyncStatus *sync = (SpockSyncStatus *) lfirst(lc);

		if (namestrcmp(&sync->nspname, nspname) == 0 &&
			namestrcmp(&sync->relname, relname) == 0 &&
			sync_status_skips_changes(sync))
		{
			elog(DEBUG1, "SPOCK %s: skipping change to %s.%s at %X/%X, "
				 "table sync status is '%c'",
				 MySubscription->name, nspname, relname,
				 LSN_FORMAT_ARGS(replorigin_session_origin_lsn),
				 sync->status);
			return true;
		}
	}

	return false;
}

/*
 * Check if given relation is in process of being synchronized.
 *
 * Only a partitioned table is synchronized, as a whole, so the status of any
 * of its ancestors applies to a partition as well.
 */
static bool
should_apply_changes_for_rel(SpockRelation *rel)
{
	ListCell   *lc;

	/*
	 * A change to the synchronization state is signalled at commit, before
	 * the committing backend releases its locks.  A resync that truncates the
	 * table holds AccessExclusiveLock on it until then, and the caller holds
	 * RowExclusiveLock on the relation by now, so such a resync has committed
	 * and its signal is already visible.  Don't act on the cached list in
	 * that case: the table was just emptied and its contents will arrive from
	 * the sync worker.
	 *
	 * A resync without truncate takes no conflicting lock, so there is no
	 * such ordering, but nothing was removed and the change still applies.
	 */
	if (MyApplyWorker->sync_pending)
	{
		/* See the commit that raised the flag, not a snapshot from before. */
		InvalidateCatalogSnapshot();
		MyApplyWorker->sync_pending = false;
		reread_unsynced_tables(MyApplyWorker->subid);
	}

	if (SyncingTables == NIL)
		return true;

	if (table_sync_skips_changes(rel->nspname, rel->relname))
		return false;

	foreach(lc, rel->ancestorNames)
	{
		RangeVar   *ancestor = (RangeVar *) lfirst(lc);

		if (table_sync_skips_changes(ancestor->schemaname, ancestor->relname))
			return false;
	}

	return true;
}

/*
 * Prepare apply state details for errcontext or direct logging.
 *
 * This callback could be invoked at all sorts of weird times
 * so it should assume as little as psosible about the invoking
 * context.
 */
static void
format_action_description(
						  StringInfo si,
						  const char *action_name,
						  SpockRelation *rel,
						  bool is_ddl_or_drop)
{
	appendStringInfoString(si, "apply ");
	appendStringInfoString(si,
						   action_name == NULL ? "(unknown action)" : action_name);

	if (rel != NULL &&
		rel->nspname != NULL
		&& rel->relname != NULL
		&& !is_ddl_or_drop)
	{
		appendStringInfo(si, " from remote relation %s.%s",
						 rel->nspname, rel->relname);
	}

	appendStringInfo(si,
					 " in commit before %X/%X, xid %u committed at %s (action #%u)",
					 (uint32) (replorigin_session_origin_lsn >> 32),
					 (uint32) replorigin_session_origin_lsn,
					 remote_xid,
					 timestamptz_to_str(replorigin_session_origin_timestamp),
					 xact_action_counter);

	if (replorigin_session_origin != InvalidRepOriginId)
	{
		appendStringInfo(si, " from node replorigin %u",
						 replorigin_session_origin);
	}

	if (remote_origin_id != InvalidRepOriginId)
	{
		appendStringInfo(si, " forwarded from commit %X/%X on node %u",
						 (uint32) (remote_origin_lsn >> 32),
						 (uint32) remote_origin_lsn,
						 remote_origin_id);
	}
}

static void
action_error_callback(void *arg)
{
	StringInfoData si;

	initStringInfo(&si);

	format_action_description(&si,
							  errcallback_arg.action_name,
							  errcallback_arg.rel,
							  errcallback_arg.is_ddl_or_drop);

	errcontext("%s", si.data);
	pfree(si.data);
}

/*
 * Begin one step (one INSERT, UPDATE, etc) of a replication transaction.
 *
 * Start a transaction, if this is the first step (else we keep using the
 * existing transaction).
 * Also provide a global snapshot and ensure we run in ApplyMessageContext.
 */

/*
 * If the pause flag is set (slot creation in progress for add_node),
 * sleep on the ConditionVariable until resumed or timed out.
 */
static void
maybe_pause_for_slot_creation(void)
{
	if (pg_atomic_read_u32(&SpockCtx->pause_apply) != 0)
	{
		MyApplyWorker->paused = true;
		ConditionVariablePrepareToSleep(&SpockCtx->pause_cv);
		while (pg_atomic_read_u32(&SpockCtx->pause_apply) != 0)
		{
			if (ConditionVariableTimedSleep(&SpockCtx->pause_cv,
											spock_pause_timeout * 1000L,
											WAIT_EVENT_LOGICAL_APPLY_MAIN))
			{
				elog(WARNING, "SPOCK: apply worker pause timed out after %ds, resuming",
					 spock_pause_timeout);
				pg_atomic_write_u32(&SpockCtx->pause_apply, 0);
				break;
			}
		}
		ConditionVariableCancelSleep();
		MyApplyWorker->paused = false;
	}
}

static bool
begin_replication_step(void)
{
	bool		result = false;

	/*
	 * spock doesn't have "statements" as such, so we'll report one statement
	 * per applied transaction. We must set the statement start time because
	 * StartTransaction() uses it to initialize the transaction cached
	 * timestamp used by current_timestamp. If we don't set it, every xact
	 * will get the same current_timestamp. See 2ndQuadrant/spock_internal#148
	 */
	SetCurrentStatementStartTimestamp();

	if (!IsTransactionState())
	{
		/*
		 * Check if slot creation (add_node) needs us to pause.  This only
		 * fires during add_node (a rare operation).  The fast path is a
		 * single atomic read that almost always sees 0.
		 *
		 * Runs before StartTransactionCommand, so the previous transaction's
		 * commit is complete and progress reflects only committed state;
		 * pause_apply_workers() waits for the paused flag.
		 */
		maybe_pause_for_slot_creation();

		StartTransactionCommand();
		spock_apply_heap_begin();

		/*
		 * In TRANSDISCARD/SUB_DISABLE mode, set the transaction read-only to
		 * prevent any actual DML from being applied. Direct catalog writes
		 * (exception_log entries) are still allowed.
		 */

		if (MyApplyWorker->use_try_block &&
			(exception_behaviour == TRANSDISCARD ||
			 exception_behaviour == SUB_DISABLE))
		{
			set_config_option("transaction_read_only", "on",
							  PGC_USERSET, PGC_S_SESSION,
							  GUC_ACTION_LOCAL, true, 0, false);
		}

		result = true;
	}

	PushActiveSnapshot(GetTransactionSnapshot());

	return result;
}

/*
 * Finish up one step of a replication transaction.
 * Callers of begin_replication_step() must also call this.
 *
 * We don't close out the transaction here, but we should increment
 * the command counter to make the effects of this step visible.
 */
static void
end_replication_step(void)
{
	PopActiveSnapshot();

	CommandCounterIncrement();

	MemoryContextSwitchTo(MessageContext);
}

static void
handle_begin(StringInfo s)
{
	SpockExceptionLog *exception_log = NULL;
	SpockExceptionLog *new_elog_entry;
	XLogRecPtr	commit_lsn;
	TimestampTz commit_time;
	bool		slot_found = false;

	SPOCK_WORKER_DELAY();

	/*
	 * To get here we must have connected successfully and the replication
	 * stream is delivering the first transaction. At this point we switch to
	 * restart_delay_on_exception assuming that we are just replicating a
	 * transaction without exception handling.
	 */
	MySpockWorker->restart_delay = restart_delay_on_exception;

	xact_action_counter = 1;
	xact_had_exception = false;
	errcallback_arg.action_name = "BEGIN";

	/* A replay repeats the same transaction; only a new one starts afresh. */
	if (!MyApplyWorker->use_try_block)
		xact_error_reported = false;

	spock_read_begin(s, &commit_lsn, &commit_time, &remote_xid);
	maybe_start_skipping_changes(commit_lsn);

	replorigin_session_origin_timestamp = commit_time;
	replorigin_session_origin_lsn = commit_lsn;
	remote_origin_id = InvalidRepOriginId;

	/*
	 * Free and clear remote_origin_name - it's allocated in TopMemoryContext
	 * to avoid MessageContext corruption issues.
	 */
	if (remote_origin_name != NULL)
	{
		pfree(remote_origin_name);
		remote_origin_name = NULL;
	}

	elog(DEBUG1, "SPOCK %s: current commit ts is: " INT64_FORMAT,
		 MySubscription->name,
		 replorigin_session_origin_timestamp);

	/*
	 * We either create a new shared memory struct in the error log for
	 * ourselves if it doesn't exist, or check the commit lsn of the existing
	 * entry.  An entry belongs to one apply worker and is identified by
	 * database and subscription name: the name alone is not unique across
	 * databases, and the entry holds process-local pointers.  There are four
	 * cases here:
	 *
	 * 1. The error log is empty and we need to create a new slot anyway.
	 *
	 * 2. The error log is not empty, but we didn't find ourselves in any of
	 * the entries. We need to create a slot here as well.
	 *
	 * 3. The error log is not empty and we found our entry, but the commit
	 * lsn does not match. The recorded failure is not this transaction, so we
	 * clear the entry, leave exception handling off and apply normally.
	 *
	 * 4. The error log is not empty, we found our entry and the commit lsn.
	 * This would mean that we previously errored and restarted. We set the
	 * MyApplyWorker->use_try_block = true.
	 */

	if (first_begin_at_startup)
	{
		first_begin_at_startup = false;

		/*
		 * The database and the name are two reads, and an entry can be given
		 * to another worker between them.
		 */
		LWLockAcquire(SpockCtx->lock, LW_SHARED);

		for (int i = 0; i < SpockCtx->total_workers; i++)
		{
			exception_log = &exception_log_ptr[i];

			if (exception_log->dboid == MyDatabaseId &&
				namestrcmp(&exception_log->slot_name,
						   exception_log_entry_name()) == 0)
			{
				/* We found our slot in shared memory. */
				slot_found = true;
				my_exception_log_index = i;

				/*
				 * Break out out of the loop whether we've found the commit
				 * LSN or not since we have already found our slot
				 */
				break;
			}
		}

		LWLockRelease(SpockCtx->lock);

		if (!slot_found)
		{
			int			free_slot_index = -1;

			/*
			 * If we don't find ourselves in shared memory, then we get the
			 * pointer to the first free slot we remembered earlier, and fill
			 * in our slot name, commit_lsn and set local_tuple = NULL
			 */
			MyApplyWorker->use_try_block = false;

			/*
			 * Let's acquire an exclusive lock to ensure no changes are made
			 * by another process while we attempt to check again subscription
			 * name exists, if so, we'll take that. Otherwise, remember the
			 * first free slot index.
			 */
			LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);

			for (int i = 0; i < SpockCtx->total_workers; i++)
			{
				exception_log = &exception_log_ptr[i];

				if (exception_log->dboid == MyDatabaseId &&
					namestrcmp(&exception_log->slot_name,
							   exception_log_entry_name()) == 0)
				{
					/* We found our slot in shared memory. */
					slot_found = true;
					my_exception_log_index = i;

					/*
					 * Break out out of the loop whether we've found the
					 * commit LSN or not since we have already found our slot
					 */
					break;
				}

				if (free_slot_index < 0 &&
					NameStr(exception_log->slot_name)[0] == '\0')
				{
					free_slot_index = i;
				}
			}

			/* We didn't find a slot, but we have a valid index. */
			if (!slot_found)
			{
				/*
				 * Only an error if we need a new entry: another worker may
				 * have taken our name since the first search, and the loop
				 * stops there before seeing a free entry.  Release the lock
				 * first, since we are outside a transaction and nothing else
				 * will.  Class 53 makes apply_work() restart the worker
				 * instead of replaying with no entry.
				 */
				if (free_slot_index == -1)
				{
					LWLockRelease(SpockCtx->lock);
					ereport(ERROR,
							(errcode(ERRCODE_CONFIGURATION_LIMIT_EXCEEDED),
							 errmsg("SPOCK %s: unable to find an empty exception log slot",
									MySubscription->name),
							 errdetail("All %d entries of the exception log are in use.",
									   SpockCtx->total_workers),
							 errhint("Entries are freed only when the server restarts.  "
									 "Restart the server, or increase max_worker_processes.")));
				}

				/*
				 * TODO: What happens if a subscription is dropped? Memory
				 * leak
				 */
				new_elog_entry = &exception_log_ptr[free_slot_index];
				new_elog_entry->dboid = MyDatabaseId;
				namestrcpy(&new_elog_entry->slot_name,
						   exception_log_entry_name());
				if (MySpockWorker->worker_type == SPOCK_WORKER_SYNC)
					before_shmem_exit(exception_log_entry_release,
									  Int32GetDatum(free_slot_index));

				/*
				 * Redundant, since it's happening below. But we'll have it
				 * for now
				 */
				new_elog_entry->commit_lsn = commit_lsn;
				new_elog_entry->local_tuple = NULL;

				my_exception_log_index = free_slot_index;
			}

			/* We've occupied the free slot. Let's release the lock now. */
			LWLockRelease(SpockCtx->lock);
		}

		/*
		 * After first BEGIN, my_exception_log_index must be valid. This
		 * ensures exception handling can safely access exception_log_ptr.
		 */
		Assert(my_exception_log_index >= 0);
	}

	if (slot_found)
	{
		/*
		 * If we find our slot in shared memory, check for commit LSN
		 */
		Assert(exception_log);
		if (exception_log->commit_lsn == commit_lsn)
		{
			MyApplyWorker->use_try_block = true;

			elog(DEBUG1, "SPOCK %s: entering exception handling",
				 MySubscription->name);

			/*
			 * If we unexpectedly terminate again with error during exception
			 * handling, don't go into a fast error loop.
			 */
			MySpockWorker->restart_delay = restart_delay_default;
		}
		else
		{
			/*
			 * The recorded failure is not this transaction, so this one has
			 * not been attempted yet and must be applied normally.
			 *
			 * use_try_block lives in the worker's shared memory slot and is
			 * not per-transaction state, so it can still be set from an
			 * earlier failure.  The case that matters is an error raised
			 * between remote transactions: apply_work() switches to replay
			 * mode even though nothing was queued for this cycle, and the
			 * flag then belongs to whichever transaction the provider sends
			 * next.  Leaving it set would replay that transaction read-only
			 * and, under TRANSDISCARD or SUB_DISABLE, discard it -- a
			 * transaction that never failed, reported as if the exception
			 * policy had fired.
			 *
			 * Drop the recorded root cause along with the flag.  Nothing will
			 * be attributed to it now, and leaving it behind would make the
			 * next genuine exception surface a stale "Initial error".
			 *
			 * We only get here on the first BEGIN of an apply cycle, which is
			 * also the first BEGIN after an exception: apply_work() sets
			 * first_begin_at_startup back to true when it catches one.
			 */
			MyApplyWorker->use_try_block = false;
			clear_exception_log_entry(exception_log);
		}
	}

	exception_log = &exception_log_ptr[my_exception_log_index];
	exception_log->commit_lsn = commit_lsn;

	/*
	 * local_tuple is a copy made in MessageContext and is not cleared when a
	 * transaction commits, so at BEGIN it can only be a dangling pointer left
	 * by an earlier transaction or, after a restart, by another process.
	 * Anything that needs it sets it again while applying this transaction.
	 */
	exception_log->local_tuple = NULL;

	/* don't want the overhead otherwise */
	if (apply_delay > 0)
	{
		TimestampTz current;

		current = GetCurrentIntegerTimestamp();

		/* ensure no weirdness due to clock drift */
		if (current > replorigin_session_origin_timestamp)
		{
			long		sec;
			int			usec;

			current = TimestampTzPlusMilliseconds(current,
												  -apply_delay);

			TimestampDifference(current, replorigin_session_origin_timestamp,
								&sec, &usec);
			/* FIXME: deal with overflow? */
			pg_usleep(usec + (sec * USECS_PER_SEC));
		}
	}

	in_remote_transaction = true;

	pgstat_report_activity(STATE_RUNNING, NULL);
}

/*
 * Make the subscription origin's progress durable.
 *
 * The commit record names the transaction's origin node, which is what
 * conflict resolution and forwarding need, so the progress it carries is
 * that node's, not this subscription's.  Crash recovery and a physical
 * standby replay only what the WAL says, and would leave our origin where
 * the last checkpoint or base backup put it; a worker started after a crash
 * or a failover would then ask the provider to resend transactions this node
 * already holds, and a table without a primary key would get them twice.
 *
 * So log the progress as a record of its own, as replorigin_advance() would;
 * that function itself refuses to touch an origin a session holds, and the
 * in-memory state was already advanced by the commit.  A crash between the
 * commit and this record can still replay one transaction.
 */
static void
log_origin_progress(XLogRecPtr remote_lsn)
{
	xl_replorigin_set xlrec;

	if (spock_session_origin_id == InvalidRepOriginId)
		return;

	xlrec.remote_lsn = remote_lsn;
	xlrec.node_id = spock_session_origin_id;
	xlrec.force = false;

	XLogBeginInsert();
	XLogRegisterData((char *) &xlrec, sizeof(xlrec));
	XLogInsert(RM_REPLORIGIN_ID, XLOG_REPLORIGIN_SET);
}

/*
 * Handle COMMIT message.
 */
static void
handle_commit(StringInfo s)
{
	XLogRecPtr	commit_lsn;
	XLogRecPtr	end_lsn;
	TimestampTz commit_time;
	XLogRecPtr	remote_insert_lsn;
	XLogRecPtr	local_commit_lsn = InvalidXLogRecPtr;
	bool		xact_discarded = false;
	bool		xact_skipped = false;

	errcallback_arg.action_name = "COMMIT";
	xact_action_counter++;

	spock_read_commit(s, &commit_lsn, &end_lsn, &commit_time, &remote_insert_lsn);

	/*
	 * For protocol version 4, remote_insert_lsn is read from the end of
	 * COMMIT message. For protocol version 5+, it's read at the beginning of
	 * all messages in apply_work.
	 */
	if (remote_insert_lsn != InvalidXLogRecPtr)
		UpdateWorkerStats(end_lsn, remote_insert_lsn);

	Assert(commit_time == replorigin_session_origin_timestamp);

	/* Wait for the previous transaction to commit */
	wait_for_previous_transaction();

	if (is_skipping_changes())
	{
		SpockExceptionLog *exception_log;

		stop_skipping_changes();
		xact_skipped = true;

		/*
		 * Clear exception handling state since we successfully skipped the
		 * transaction. This prevents the code from treating the skipped
		 * transaction as a failure in SUB_DISABLE mode.
		 */
		if (MyApplyWorker->use_try_block)
		{
			exception_log = &exception_log_ptr[my_exception_log_index];
			clear_exception_log_entry(exception_log);
			MyApplyWorker->use_try_block = false;
			MySpockWorker->restart_delay = 0;

			elog(DEBUG1, "SPOCK %s: cleared exception handling state after successful skip",
				 MySubscription->name);
		}

		/*
		 * Start a new transaction to clear the subskiplsn, if not started
		 * yet.
		 */
		if (!IsTransactionState())
			StartTransactionCommand();
	}

	if (IsTransactionState())
	{
		SPKFlushPosition *flushpos;

		/*
		 * The transaction is either non-empty or skipped, so we clear the
		 * subskiplsn. Use replorigin_session_origin_lsn (BEGIN commit_lsn).
		 */
		clear_subscription_skip_lsn(replorigin_session_origin_lsn);

		spock_apply_heap_commit();


		/*
		 * Advance the replication origin LSN to end_lsn. This LSN marks the
		 * position from which streaming will resume in case of a crash.
		 *
		 * Only update the origin LSN if there was no exception, or if the
		 * exception behavior is DISCARD or TRANSDISCARD. This ensures that
		 * replication resumes correctly without unintentionally skipping data
		 * after restarts or when a disabled subscription is re-enabled.
		 *
		 * Previously, due to an exception-handling change (commit:
		 * cfb1f5404d), replorigin_session_origin_lsn was being advanced even
		 * when a transaction failed. This caused the erroneous transaction to
		 * be skipped and made it unavailable when re-enabling the
		 * subscription. Skipping such transactions should be an explicit user
		 * action via spock.sub_alter_skiplsn.
		 *
		 * For SUB_DISABLE mode during a retry (use_try_block), do not advance
		 * the LSN even if the replay succeeded. This allows the transaction
		 * to be re-applied after the user fixes the root cause and re-enables
		 * the subscription.
		 */
		if ((!xact_had_exception &&
			 !(MyApplyWorker->use_try_block &&
			   exception_behaviour == SUB_DISABLE)) ||
			exception_behaviour == DISCARD ||
			exception_behaviour == TRANSDISCARD)
		{
			replorigin_session_origin_lsn = end_lsn;
		}

		/*
		 * Check if we're in TRANSDISCARD/SUB_DISABLE mode with no exceptions
		 * during replay. In this case, all DML operations were rolled back in
		 * their subtransactions (even successful retries), and we need to
		 * discard the entire transaction by aborting it instead of
		 * committing.
		 *
		 * This must be checked BEFORE committing the transaction.
		 */
		if (!xact_had_exception &&
			MyApplyWorker->use_try_block &&
			(exception_behaviour == TRANSDISCARD ||
			 exception_behaviour == SUB_DISABLE))
		{
			SpockExceptionLog *exception_log;

			exception_log = &exception_log_ptr[my_exception_log_index];

			/*
			 * In TRANSDISCARD/SUB_DISABLE mode, DML operations were never
			 * attempted — they were skipped and logged to exception_log.
			 * Let the transaction commit normally so those entries are
			 * preserved.
			 */
			elog(LOG, "SPOCK %s: %s at LSN %X/%X%s%s",
				 MySubscription->name,
				 (exception_behaviour == TRANSDISCARD)
				 ? "Transaction discarded in TRANSDISCARD mode"
				 : "Transaction failed, subscription will be disabled",
				 LSN_FORMAT_ARGS(end_lsn),
				 exception_log->initial_error_message[0] != '\0' ? ". Initial error: " : "",
				 exception_log->initial_error_message[0] != '\0' ? exception_log->initial_error_message : "");

			if (exception_behaviour == TRANSDISCARD)
			{
				xact_discarded = true;
				spock_monitor_record_event(SPOCK_EVENT_TRANSACTION_DISCARDED,
										   MySubscription->id, end_lsn, "%s",
										   exception_log->initial_error_message[0] != '\0'
										   ? exception_log->initial_error_message
										   : "transaction discarded");
			}

			/*
			 * Clear the exception state so we don't enter exception handling
			 * mode again on the next transaction.
			 */
			clear_exception_log_entry(exception_log);
			MySpockWorker->restart_delay = 0;

			/* Defensive check */
			Assert(XactReadOnly);
		}

		/* Have the commit code adjust our logical clock if needed */
		remoteTransactionStopTimestamp = commit_time;

		CommitTransactionCommand();

		if (replorigin_session_origin_lsn == end_lsn)
			log_origin_progress(end_lsn);

		/*
		 * Count what this commit actually did.  stop_skipping_changes()
		 * already counted a skipped transaction, and the commit here only
		 * clears subskiplsn, so counting it again would have it appear as
		 * both skipped and applied.  A SUB_DISABLE retry likewise commits
		 * nothing but its exception_log rows before the ERROR below disables
		 * the subscription, so it was not applied either.
		 */
		if (xact_discarded)
			spock_monitor_count(SPOCK_MONITOR_XACTS_DISCARDED, 1);
		else if (!xact_skipped &&
				 !(exception_behaviour == SUB_DISABLE &&
				   (xact_had_exception || MyApplyWorker->use_try_block)))
			spock_monitor_count(SPOCK_MONITOR_XACTS_APPLIED, 1);

		if (sync_standby_configured())
			append_feedback_position(XactLastCommitEnd, end_lsn);

		remoteTransactionStopTimestamp = 0;

		MemoryContextSwitchTo(TopMemoryContext);

		if (exception_behaviour == SUB_DISABLE &&
			(xact_had_exception || MyApplyWorker->use_try_block))
		{
			/*
			 * SUB_DISABLE: after committing exception_log entries, throw an
			 * ERROR to trigger subscription disable in the PG_CATCH block.
			 * This covers both the case where DML actually failed
			 * (xact_had_exception) and the retry path where all DML was
			 * skipped but the original error was logged (use_try_block).
			 */
			SpockExceptionLog *exception_log;

			exception_log = &exception_log_ptr[my_exception_log_index];
			clear_exception_log_entry(exception_log);
			MySpockWorker->restart_delay = 0;

			elog(ERROR, "SPOCK %s: disabling subscription due to exception in SUB_DISABLE mode",
				 MySubscription->name);
		}
		else if (MyApplyWorker->use_try_block &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0')
		{
			/*
			 * In DISCARD mode with no exceptions, we don't log anything
			 * special (only operation-level failures are logged), but we
			 * should clear the saved error message to prevent it from leaking
			 * into future transactions.
			 *
			 * The transaction has committed and the origin has been advanced,
			 * so the recorded failure is resolved: drop the whole entry
			 * rather than just the message, which also releases the
			 * local_tuple pointer into the now-reset ApplyOperationContext.
			 */
			clear_exception_log_entry(&exception_log_ptr[my_exception_log_index]);
		}

		/* Track commit lsn  */
		flushpos = (SPKFlushPosition *) palloc(sizeof(SPKFlushPosition));
		flushpos->local_end = XactLastCommitEnd;
		flushpos->remote_end = end_lsn;
		local_commit_lsn = XactLastCommitEnd;

		dlist_push_tail(&lsn_mapping, &flushpos->node);
		MemoryContextSwitchTo(MessageContext);
	}
	else
	{
		/*
		 * Empty transaction (e.g., sync_event message with no actual DML).
		 * PostgreSQL's RecordTransactionCommit() only calls
		 * replorigin_session_advance() when WAL is written, which doesn't
		 * happen for empty transactions.
		 *
		 * We explicitly advance the replication origin here to ensure
		 * pg_replication_origin_status.remote_lsn is updated.
		 */
		if (replorigin_session_origin != InvalidRepOriginId &&
			replorigin_session_origin != DoNotReplicateId)
		{
			replorigin_session_advance(end_lsn, InvalidXLogRecPtr);
		}
	}

	/*
	 * For forwarded transactions, advance the replication origin for the
	 * original source node.  The local LSN passed here must be OUR commit
	 * position (XactLastCommitEnd), not end_lsn — end_lsn is the provider's
	 * WAL position, a different WAL space entirely.  For an empty forwarded
	 * transaction there is no local commit, so InvalidXLogRecPtr is passed.
	 */
	maybe_advance_forwarded_origin(local_commit_lsn, xact_had_exception);

	/* Update the entry in the progress table. */
	elog(DEBUG1, "SPOCK %s: updating progress table for node_id %d" \
		 " and remote node id %d with remote commit ts" \
		 " to " INT64_FORMAT,
		 MySubscription->name,
		 MySubscription->target->id,
		 MySubscription->origin->id,
		 replorigin_session_origin_timestamp);

	{
		/* build new/update entry */
		SpockApplyProgress sap = {
			.key.dbid = MyDatabaseId,
			.key.node_id = MySubscription->target->id,
			.key.remote_node_id = MySubscription->origin->id,
			.remote_commit_ts = commit_time,
			.prev_remote_ts = replorigin_session_origin_timestamp,
			.remote_commit_lsn = end_lsn,
			.received_lsn = end_lsn,

			/*
			 * Carry forward the remote_insert_lsn already in shmem (set by
			 * UpdateWorkerStats on the most-recent keepalive or 'w' message).
			 * This keeps the shmem entry coherent after the update below;
			 * crash recovery of this field is handled by the forced keepalive
			 * sent right after spock_start_replication, not by any WAL
			 * record.
			 */
			.remote_insert_lsn = MyApplyWorker->apply_group->progress.remote_insert_lsn,
			/* XXX: Could we use commit_ts value instead? */
			.last_updated_ts = GetCurrentTimestamp(),
			.updated_by_decode = true,
		};

		/*
		 * remote_commit_ts comes from the origin's commit clock;
		 * last_updated_ts comes from this node's system clock. They have no
		 * ordering relationship.
		 */

		Assert(MyApplyWorker && MyApplyWorker->apply_group);

		spock_group_progress_update_ptr(MyApplyWorker->apply_group, &sap);
	}

	/* Wakeup all waiters for waiting for the previous transaction to commit */
	awake_transaction_waiters();

	in_remote_transaction = false;

	maybe_pause_for_slot_creation();

	/*
	 * Stop replay if we're doing limited replay and we've replayed up to the
	 * last record we're supposed to process.
	 */
	if (MyApplyWorker->replay_stop_lsn != InvalidXLogRecPtr
		&& MyApplyWorker->replay_stop_lsn <= end_lsn)
	{
		ereport(LOG,
				(errmsg("SPOCK %s: %s finished processing; replayed "
						"to %X/%X of required %X/%X",
						MySubscription->name,
						MySpockWorker->worker_type == SPOCK_WORKER_SYNC ? "sync" : "apply",
						(uint32) (end_lsn >> 32), (uint32) end_lsn,
						(uint32) (MyApplyWorker->replay_stop_lsn >> 32),
						(uint32) MyApplyWorker->replay_stop_lsn)));

		/*
		 * If this is sync worker, update syncing table state to done.
		 */
		if (MySpockWorker->worker_type == SPOCK_WORKER_SYNC)
		{
			StartTransactionCommand();
			set_table_sync_status(MyApplyWorker->subid,
								  NameStr(MySpockWorker->worker.sync.nspname),
								  NameStr(MySpockWorker->worker.sync.relname),
								  SYNC_STATUS_SYNCDONE, end_lsn);
			CommitTransactionCommand();
		}

		/*
		 * Flush all writes so the latest position can be reported back to the
		 * sender.
		 */
		XLogFlush(GetXLogWriteRecPtr());

		/*
		 * Disconnect.
		 *
		 * This needs to happen before the spock_sync_worker_finish() call
		 * otherwise slot drop will fail.
		 */
		PQfinish(applyconn);

		/*
		 * If this is sync worker, finish it.
		 */
		if (MySpockWorker->worker_type == SPOCK_WORKER_SYNC)
			spock_sync_worker_finish();

		/* Stop gracefully */
		proc_exit(0);
	}

	VALGRIND_PRINTF("SPOCK_APPLY: commit %u\n", remote_xid);

	xact_action_counter = 0;
	remote_xid = InvalidTransactionId;
	xact_had_exception = false;

	/* Reset the ApplyReplayContext and pointers */
	apply_replay_queue_reset();

	/*
	 * Clearing use_try_block here cannot start an error deathloop: the
	 * transaction has committed, so there is nothing left to retry.  The only
	 * other places that may clear it are the ones which have established that
	 * the incoming transaction is not the failure recorded in the exception
	 * log (see handle_begin).
	 */
	MyApplyWorker->use_try_block = false;

	process_syncing_tables(end_lsn);

	pgstat_report_activity(STATE_IDLE, NULL);
}

/*
 * Resolve a forwarding peer to its local subscription origin.
 *
 * Forwarded transactions may arrive before, or without, a direct subscription
 * to that peer. Return InvalidRepOriginId if none exists. If found, its origin
 * records progress for a later enable without requiring a full resync.
 *
 * Multiple matches are ambiguous -- sub_create() doesn't prevent a second
 * subscription to the same peer. This only affects pre-positioning for a
 * later sub_enable(), not data apply, so warn and skip rather than erroring
 * on every forwarded transaction from that peer.
 */
static RepOriginId
resolve_forward_peer_origin(RepOriginId remote_origin_id)
{
	List	   *subs;

	subs = get_node_subscriptions((Oid) remote_origin_id, true);
	if (subs == NIL)
		return InvalidRepOriginId;

	if (list_length(subs) > 1)
	{
		elog(WARNING, "SPOCK %s: ambiguous forwarded origin: more than one "
			 "local subscription matches peer node (origin id %u), "
			 "skipping forwarded-origin advance",
			 MySubscription->name, remote_origin_id);
		return InvalidRepOriginId;
	}

	return replorigin_by_name(((SpockSubscription *) linitial(subs))->slot_name, true);
}

/*
 * Handle ORIGIN message.
 */
static void
handle_origin(StringInfo s)
{
	errcallback_arg.action_name = "ORIGIN";

	/*
	 * ORIGIN message can only come inside remote transaction and before any
	 * actual writes.
	 */
	if (!in_remote_transaction || IsTransactionState())
		elog(ERROR, "SPOCK %s: ORIGIN message sent out of order",
			 MySubscription->name);

	/*
	 * Free previous origin name if any.
	 */
	if (remote_origin_name != NULL)
	{
		pfree(remote_origin_name);
		remote_origin_name = NULL;
	}

	/*
	 * Read the message and adjust the replorigin_session_origin to the real
	 * origin_id. PostgreSQL builtin logical replication uses the non-sensical
	 * roident, which is linked to the slot of the provider and has nothing to
	 * do with the actual origin of the original transaction.
	 *
	 * The origin_name is also read and stored for use in handle_commit() to
	 * advance the forwarded origin's LSN tracking.
	 */
	remote_origin_id = spock_read_origin(s, &remote_origin_lsn, &remote_origin_name);
	replorigin_session_origin = remote_origin_id;

	resolve_forwarded_origin_for_transaction(remote_origin_id);
}

/*
 * Resolve the local subscription origin for remote_origin_id, if one
 * exists, for use by maybe_advance_forwarded_origin() at commit time.
 * Called for every ORIGIN message.
 *
 * ORIGIN may also identify the direct provider's own transactions, so
 * ignore invalid and direct-provider origins -- there's nothing to
 * forward in that case.
 */
static void
resolve_forwarded_origin_for_transaction(RepOriginId remote_origin_id)
{
	forwarded_local_origin_id = InvalidRepOriginId;

	if (remote_origin_id == InvalidRepOriginId ||
		remote_origin_id == (RepOriginId) MySubscription->origin->id)
		return;

	StartTransactionCommand();
	forwarded_local_origin_id = resolve_forward_peer_origin(remote_origin_id);
	CommitTransactionCommand();
	MemoryContextSwitchTo(MessageContext);
}

/*
 * Handle LAST commit ts message.
 */
static void
handle_commit_order(StringInfo s)
{
	errcallback_arg.action_name = "COMMIT_ORDER";

	/*
	 * LAST commit ts message can only come inside remote transaction,
	 * immediately after origin information, and before any actual writes.
	 */
	if (!in_remote_transaction || IsTransactionState()
		|| replorigin_session_origin == InvalidRepOriginId)
		elog(ERROR, "SPOCK %s: LATEST commit order message sent out of order",
			 MySubscription->name);

	/*
	 * Read the message and adjust the locally maintained last commit ts. We
	 * don't need to track the origin here since we can only apply changes
	 * from one origin.
	 */
	required_commit_ts = spock_read_commit_order(s);

	elog(DEBUG1, "SPOCK: slot-group '%s' previous commit ts received: "
		 INT64_FORMAT " - commit ts " INT64_FORMAT,
		 MySubscription->slot_name,
		 required_commit_ts,
		 replorigin_session_origin_timestamp);
}

/*
 * Handle RELATION message.
 *
 * Note we don't do validation against local schema here. The validation is
 * posponed until first change for given relation comes.
 */
static void
handle_relation(StringInfo s)
{
	errcallback_arg.action_name = "RELATION";

	/* Let's wait to avoid concurrent updates to spock cache */
	wait_for_previous_transaction();

	(void) spock_read_rel(s);
}

/* Return the GUC name of the active exception behaviour mode. */
static const char *
get_exception_behaviour_name(void)
{
	switch (exception_behaviour)
	{
		case DISCARD:
			return "discard";
		case TRANSDISCARD:
			return "transdiscard";
		case SUB_DISABLE:
			return "sub_disable";
		default:
			return "unknown";
	}
}

/*
 * Build the error_message for an entry discarded as collateral -- i.e. it was
 * not itself the failing command (the caller passed a NULL message).  'what'
 * names the discarded entry for the message: "tuple" on the DML path,
 * "statement" on the SQL/DDL path (where no tuple is involved).
 *
 * Normally we just point the operator at the entry that carries the real error
 * via its command_counter, which avoids repeating the same message on every
 * discarded entry.  But when the failure is not attributable to a specific row,
 * failed_action is 0 and that pointer dangles (no entry's counter is 0), so we
 * surface the captured root cause instead -- or note that none was captured.
 */
static char *
discard_collateral_message(const char *what)
{
	SpockExceptionLog *e;

	/*
	 * Match the paranoia level of the surrounding code: every caller reaches
	 * this only after exception logging has been set up for this worker.
	 */
	Assert(exception_log_ptr != NULL && my_exception_log_index >= 0);

	e = &exception_log_ptr[my_exception_log_index];

	if (e->failed_action != 0)
		return psprintf("%s: %s discarded due to exception at command_counter %u",
						get_exception_behaviour_name(), what, e->failed_action);
	if (e->initial_error_message[0] != '\0')
		return psprintf("%s: %s discarded due to exception: %s",
						get_exception_behaviour_name(), what, e->initial_error_message);
	return psprintf("%s: %s discarded due to exception (root cause not captured)",
					get_exception_behaviour_name(), what);
}

/*
 * Format an error message with its SQLSTATE prefix so the root cause recorded
 * in spock.exception_log (and the apply log) is unambiguous.  exception_log has
 * no dedicated sqlstate column, so we carry it inline in the message text.
 *
 * The SQLSTATE prefix is omitted when the code is the uninformative
 * ERRCODE_INTERNAL_ERROR (XX000): a bare elog(ERROR) -- e.g. spock's own
 * "did not find row to update" -- defaults to it, and the prefix is just noise.
 * Real errors (constraint violations, deadlocks, connection failures) keep
 * their code, which is what makes the cause unambiguous.
 *
 * The result is allocated in ApplyOperationContext (reset per row/message)
 * rather than the long-lived TopTransactionContext that is current on the
 * exception path, so repeated logging within one large transaction does not
 * accumulate.  Callers copy it into the durable tuple immediately.
 */
static char *
errmsg_with_sqlstate(ErrorData *edata)
{
	MemoryContext oldctx = MemoryContextSwitchTo(ApplyOperationContext);
	char	   *msg;
	int			sqlerrcode = edata ? edata->sqlerrcode : ERRCODE_INTERNAL_ERROR;
	const char *detail = (edata && edata->message) ? edata->message
		: "(no error detail captured)";

	if (sqlerrcode == ERRCODE_INTERNAL_ERROR)
		msg = pstrdup(detail);
	else
		msg = psprintf("[SQLSTATE %s] %s", unpack_sql_state(sqlerrcode), detail);

	MemoryContextSwitchTo(oldctx);
	return msg;
}

/*
 * Log a replication exception to spock.exception_log.
 *
 * Called for INSERT, UPDATE, DELETE, and TRUNCATE operations.  'failed'
 * is true when an actual error occurred (relation not found, or subtransaction
 * raised an error in DISCARD mode) and false when the operation was
 * deliberately skipped during dry-run replay (TRANSDISCARD/SUB_DISABLE mode).
 *
 * When 'errmsg' is NULL the tuple is being discarded as collateral (another
 * command in the same transaction failed); discard_collateral_message() builds
 * the message in that case.
 */
static void
log_insert_exception(bool failed, char *errmsg, SpockRelation *rel,
					 SpockTupleData *oldtup, SpockTupleData *newtup,
					 const char *action_name)
{
	MemoryContext oldctx;
	RepOriginId local_origin = InvalidRepOriginId;
	TimestampTz local_commit_ts = 0;
	TransactionId xmin = InvalidTransactionId;
	bool		local_origin_found = false;
	HeapTuple	localtup;

	if (!should_log_exception(failed))
	{
		/*
		 * Nothing consumes the tuple stored by this operation, so don't leave
		 * it for the next one.
		 */
		exception_log_ptr[my_exception_log_index].local_tuple = NULL;
		return;
	}

	/*
	 * Run the exception-log work in ApplyOperationContext so its JSON and
	 * tuple allocations get released by the per-message reset instead of
	 * piling up in TopTransactionContext for the outer apply transaction.
	 */
	oldctx = MemoryContextSwitchTo(ApplyOperationContext);

	if (errmsg == NULL)
		errmsg = discard_collateral_message("tuple");

	SPOCK_EXCEPTION_LOG_TUPLE_STALL();

	localtup = exception_log_ptr[my_exception_log_index].local_tuple;

	/*
	 * The copy lives in MessageContext, which is reset before the next
	 * message.  An operation that fails before it stores or clears its own
	 * local tuple must not find this one.
	 */
	exception_log_ptr[my_exception_log_index].local_tuple = NULL;

	if (localtup != NULL)
	{
		local_origin_found = get_tuple_origin(rel, localtup,
											  &(localtup->t_self),
											  &xmin,
											  &local_origin,
											  &local_commit_ts);

		if (local_origin_found && local_origin == 0)
		{
			SpockLocalNode *local_node = get_local_node(false, false);

			local_origin = local_node->node->id;
		}
	}

	add_entry_to_exception_log(remote_origin_id,
							   replorigin_session_origin_timestamp,
							   remote_xid,
							   local_origin, local_commit_ts,
							   rel, localtup, oldtup, newtup,
							   NULL, NULL,
							   action_name,
							   errmsg);

	MemoryContextSwitchTo(oldctx);
}

/*
 * True for sqlerrcodes that apply_work()'s own PG_CATCH already retries
 * indefinitely rather than treating as a permanent, discardable data fault
 * (connection loss, deadlock/lock timeout, resource exhaustion -- see the
 * detailed rationale on that PG_CATCH). Used by the read-time exception
 * guards in handle_insert/handle_update/handle_delete below so a transient
 * failure while decoding a message is never mistaken for a permanent one
 * and wrongly discarded.
 */
static bool
is_transient_apply_sqlerrcode(int sqlerrcode)
{
	return sqlerrcode == ERRCODE_CONNECTION_FAILURE ||
		sqlerrcode == ERRCODE_CONNECTION_EXCEPTION ||
		sqlerrcode == ERRCODE_CONNECTION_DOES_NOT_EXIST ||
		sqlerrcode == ERRCODE_ADMIN_SHUTDOWN ||
		sqlerrcode == ERRCODE_CRASH_SHUTDOWN ||
		sqlerrcode == ERRCODE_CANNOT_CONNECT_NOW ||
		sqlerrcode == ERRCODE_T_R_DEADLOCK_DETECTED ||
		sqlerrcode == ERRCODE_LOCK_NOT_AVAILABLE ||
		ERRCODE_TO_CATEGORY(sqlerrcode) == ERRCODE_INSUFFICIENT_RESOURCES;
}

/*
 * All the memory operations of this function is covered under the
 * ApplyOperationContext's umbrella: in case of an error necessary data is
 * copied into more stable memory context in the upper CATCH section.
 */
static void
handle_insert(StringInfo s)
{
	SpockTupleData newtup;
	SpockRelation *rel;
	ErrorData  *edata = NULL;
	MemoryContext oldcontext;
	bool		started_tx;
	bool		failed = false;

	/*
	 * Quick return if we are skipping data modification changes.
	 */
	if (is_skipping_changes())
		return;

	started_tx = begin_replication_step();

	errcallback_arg.action_name = "INSERT";
	xact_action_counter++;

	oldcontext = MemoryContextSwitchTo(ApplyOperationContext);

	if (MyApplyWorker->use_try_block)
	{
		/*
		 * During replay, a decode-time fault (e.g. a schema mismatch between
		 * providers -- see spock_read_tuple()'s internal-format type check)
		 * must not be allowed to propagate uncaught: unlike an apply-time
		 * fault, it recurs identically on every replay attempt since the same
		 * wire bytes get re-decoded each time, and replay-of-replay is fatal
		 * (see the "error during exception handling" path in apply_work()'s
		 * own PG_CATCH), producing an unbounded crash-restart loop instead of
		 * a clean discard. Catch it here exactly like the existing rel==NULL
		 * ("can't find relation") case just below already does for a
		 * different kind of unreadable message -- but re-throw anything the
		 * outer PG_CATCH already knows is transient and retries indefinitely,
		 * so a genuinely transient failure (e.g. lock contention while
		 * opening the relation) is never mistaken for a permanent one.
		 */
		PG_TRY();
		{
			BeginInternalSubTransaction(NULL);
			rel = spock_read_insert(s, RowExclusiveLock, &newtup);

			/*
			 * spock_read_insert() opens the target relation as a side effect
			 * of decoding the tuple, and that reference is meant to outlive
			 * this subtransaction -- the caller closes it itself once the
			 * change (or, for spock.queue, the queued message) has been
			 * applied. ReleaseCurrentSubTransaction() doesn't know that: it
			 * treats any relcache reference still open under the
			 * subtransaction's resource owner as a leak, warns "resource was
			 * not closed", and force-closes it -- leaving the caller's later
			 * spock_relation_close() to fail with "relcache reference ... is
			 * not owned by resource owner TopTransaction", since the
			 * reference was never registered under the parent owner. Take a
			 * second reference under the parent before releasing, so one
			 * survives for the caller; the subtransaction's own reference
			 * still gets force-closed (and still logs the warning) below,
			 * which is expected and harmless.
			 */
			if (rel != NULL)
			{
				ResourceOwner subxact_owner = CurrentResourceOwner;

				CurrentResourceOwner = ResourceOwnerGetParent(subxact_owner);
				RelationIncrementReferenceCount(rel->rel);
				CurrentResourceOwner = subxact_owner;
			}

			ReleaseCurrentSubTransaction();

			/*
			 * Releasing the subtransaction leaves us in the parent's
			 * transaction context; get back to the per-operation context.
			 */
			MemoryContextSwitchTo(ApplyOperationContext);
		}
		PG_CATCH();
		{
			ErrorData  *read_edata;

			MemoryContextSwitchTo(ApplyOperationContext);
			read_edata = CopyErrorData();
			FlushErrorState();
			RollbackAndReleaseCurrentSubTransaction();

			/*
			 * spock_read_*() opened the relation inside the subtransaction
			 * just rolled back, which released the relcache reference but
			 * left the Spock relation cache holding a dangling ->rel; the
			 * next transaction would reuse it and fail to close it ("not
			 * owned by resource owner TopTransaction"), discarding an
			 * unrelated good transaction. Invalidate so the next open
			 * re-resolves the relation.
			 */
			spock_relation_cache_reset();
			MemoryContextSwitchTo(oldcontext);

			if (is_transient_apply_sqlerrcode(read_edata->sqlerrcode))
				ReThrowError(read_edata);

			xact_had_exception = true;
			exception_command_counter++;
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			log_insert_exception(true, errmsg_with_sqlstate(read_edata), NULL,
								 NULL, NULL, "INSERT");

			MemoryContextReset(ApplyOperationContext);
			end_replication_step();
			return;
		}
		PG_END_TRY();
	}
	else
	{
		rel = spock_read_insert(s, RowExclusiveLock, &newtup);
	}

	if (unlikely(rel == NULL))
	{
		Assert(MyApplyWorker->use_try_block);

		/*
		 * Correctly interrupt the process: set exception flag and log the
		 * exception itself.
		 */
		xact_had_exception = true;
		exception_command_counter++;

		/*
		 * Clear the local tuple pointer if it was left over from a previous
		 * operation.
		 */
		exception_log_ptr[my_exception_log_index].local_tuple = NULL;

		log_insert_exception(true, "Spock can't find relation", NULL,
							 NULL, NULL, "INSERT");
		MemoryContextSwitchTo(oldcontext);
		MemoryContextReset(ApplyOperationContext);
		end_replication_step();
		return;
	}

	errcallback_arg.rel = rel;

	/* If in list of relations which are being synchronized, skip. */
	if (!should_apply_changes_for_rel(rel))
	{
		spock_relation_close(rel, NoLock);
		MemoryContextSwitchTo(oldcontext);
		MemoryContextReset(ApplyOperationContext);
		end_replication_step();
		return;
	}

	/* Normal insert. */

	/* TODO: Handle multiple inserts */
	if (MyApplyWorker->use_try_block)
	{
		if (exception_behaviour == TRANSDISCARD ||
			exception_behaviour == SUB_DISABLE)
		{
			/*
			 * TRANSDISCARD and SUB_DISABLE: skip the DML and log the
			 * discarded operation directly to spock.exception_log.  The
			 * transaction is read-only, but exception_log has
			 * user_catalog_table=true so CatalogTupleInsert works.
			 *
			 * Only the record that originally caused the error gets the real
			 * error message; other records get NULL.
			 */
			char	   *error_msg =
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message :
				NULL;

			exception_command_counter++;
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			log_insert_exception(false, error_msg, rel, NULL, &newtup, "INSERT");
		}
		else
		{
			/* DISCARD mode: try block with subtransactions */
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			PG_TRY();
			{
				exception_command_counter++;
				BeginInternalSubTransaction(NULL);
				spock_apply_heap_insert(rel, &newtup);
				ReleaseCurrentSubTransaction();
			}
			PG_CATCH();
			{
				/* Set per-operation error flag */
				failed = true;
				/* Set transaction-wide error flag */
				xact_had_exception = true;

				MemoryContextSwitchTo(ApplyOperationContext);
				edata = CopyErrorData();

				FlushErrorState();
				RollbackAndReleaseCurrentSubTransaction();
			}
			PG_END_TRY();

			/*
			 * Rollback switches to the parent transaction context; restore
			 * ApplyOperationContext for the code below.
			 */
			MemoryContextSwitchTo(ApplyOperationContext);

			if (failed)
			{
				/*
				 * Need to keep this database operation out of the CATCH
				 * section to avoid FATAL error in case if an ERROR happens
				 * there.
				 */
				log_insert_exception(true, errmsg_with_sqlstate(edata), rel,
									 NULL, &newtup, "INSERT");
			}
		}
	}
	else
	{
		spock_apply_heap_insert(rel, &newtup);
	}

	if (!failed)
		spock_log_apply_change("INSERT", rel, NULL, &newtup,
							   remote_origin_name);

	/*
	 * DML operation is finished. Be paranoid and check memory context before
	 * switching out and cleaning the per-operation memory context
	 */
	Assert(CurrentMemoryContext == ApplyOperationContext);
	MemoryContextSwitchTo(oldcontext);

	/* if INSERT was into our queue, process the message. */
	if (RelationGetRelid(rel->rel) == QueueRelid)
	{
		HeapTuple	ht;
		LockRelId	lockid = rel->rel->rd_lockInfo.lockRelId;
		Relation	qrel;

		ht = heap_form_tuple(RelationGetDescr(rel->rel),
							 newtup.values, newtup.nulls);

		LockRelationIdForSession(&lockid, RowExclusiveLock);
		spock_relation_close(rel, NoLock);

		end_replication_step();

		spock_apply_heap_commit();

		handle_queued_message(ht, started_tx);

		heap_freetuple(ht);

		qrel = table_open(QueueRelid, RowExclusiveLock);

		UnlockRelationIdForSession(&lockid, RowExclusiveLock);

		table_close(qrel, NoLock);

		spock_apply_heap_begin();
	}
	else
	{
		spock_relation_close(rel, NoLock);
		end_replication_step();
	}

	MemoryContextReset(ApplyOperationContext);
}

static void
handle_update(StringInfo s)
{
	SpockTupleData oldtup;
	SpockTupleData newtup;
	SpockRelation *rel;
	ErrorData  *edata = NULL;
	bool		hasoldtup;
	bool		failed = false;

	/*
	 * Quick return if we are skipping data modification changes.
	 */
	if (is_skipping_changes())
		return;

	begin_replication_step();

	errcallback_arg.action_name = "UPDATE";
	xact_action_counter++;

	SPOCK_APPLY_UPDATE_STALL();

	if (MyApplyWorker->use_try_block)
	{
		/* See the matching block in handle_insert() for the full rationale. */
		PG_TRY();
		{
			BeginInternalSubTransaction(NULL);
			rel = spock_read_update(s, RowExclusiveLock, &hasoldtup, &oldtup, &newtup);

			/*
			 * See the matching block in handle_insert() for the full
			 * rationale.
			 */
			if (rel != NULL)
			{
				ResourceOwner subxact_owner = CurrentResourceOwner;

				CurrentResourceOwner = ResourceOwnerGetParent(subxact_owner);
				RelationIncrementReferenceCount(rel->rel);
				CurrentResourceOwner = subxact_owner;
			}

			ReleaseCurrentSubTransaction();

			/*
			 * Releasing the subtransaction leaves us in the parent's
			 * transaction context; get back to the per-operation context.
			 */
			MemoryContextSwitchTo(ApplyOperationContext);
		}
		PG_CATCH();
		{
			ErrorData  *read_edata;

			MemoryContextSwitchTo(ApplyOperationContext);
			read_edata = CopyErrorData();
			FlushErrorState();
			RollbackAndReleaseCurrentSubTransaction();

			/*
			 * spock_read_*() opened the relation inside the subtransaction
			 * just rolled back, which released the relcache reference but
			 * left the Spock relation cache holding a dangling ->rel; the
			 * next transaction would reuse it and fail to close it ("not
			 * owned by resource owner TopTransaction"), discarding an
			 * unrelated good transaction. Invalidate so the next open
			 * re-resolves the relation.
			 */
			spock_relation_cache_reset();
			MemoryContextSwitchTo(ApplyOperationContext);

			if (is_transient_apply_sqlerrcode(read_edata->sqlerrcode))
				ReThrowError(read_edata);

			xact_had_exception = true;
			exception_command_counter++;
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			log_insert_exception(true, errmsg_with_sqlstate(read_edata), NULL,
								 NULL, NULL, "UPDATE");

			MemoryContextReset(ApplyOperationContext);
			end_replication_step();
			return;
		}
		PG_END_TRY();
	}
	else
	{
		rel = spock_read_update(s, RowExclusiveLock, &hasoldtup, &oldtup, &newtup);
	}

	if (unlikely(rel == NULL))
	{
		Assert(MyApplyWorker->use_try_block);

		/*
		 * Correctly interrupt the process: set exception flag and log the
		 * exception itself.
		 */
		xact_had_exception = true;
		exception_command_counter++;

		/*
		 * NOTE: Considering that the apply worker regularly reset
		 * MessageContext that contains local tuple, it make sense to
		 * centralyze management of an exception log slot.
		 */
		exception_log_ptr[my_exception_log_index].local_tuple = NULL;

		log_insert_exception(true, "Spock can't find relation", NULL,
							 NULL, NULL, "UPDATE");
		end_replication_step();
		return;
	}

	errcallback_arg.rel = rel;

	/* If in list of relations which are being synchronized, skip. */
	if (!should_apply_changes_for_rel(rel))
	{
		spock_relation_close(rel, NoLock);
		end_replication_step();
		return;
	}

	if (MyApplyWorker->use_try_block == true)
	{
		if (exception_behaviour == TRANSDISCARD ||
			exception_behaviour == SUB_DISABLE)
		{
			/*
			 * TRANSDISCARD and SUB_DISABLE: skip the DML and log the
			 * discarded operation directly to spock.exception_log.
			 */
			char	   *error_msg =
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message :
				NULL;

			exception_command_counter++;
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			log_insert_exception(false, error_msg, rel,
								 hasoldtup ? &oldtup : NULL, &newtup, "UPDATE");
		}
		else
		{
			/* DISCARD mode: try block with subtransactions */
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			PG_TRY();
			{
				exception_command_counter++;
				BeginInternalSubTransaction(NULL);
				spock_apply_heap_update(rel, hasoldtup ? &oldtup : &newtup, &newtup);
			}
			PG_CATCH();
			{
				failed = true;
				xact_had_exception = true;

				MemoryContextSwitchTo(ApplyOperationContext);
				edata = CopyErrorData();

				FlushErrorState();
				RollbackAndReleaseCurrentSubTransaction();

				/*
				 * Rollback switches to the parent transaction context;
				 * restore ApplyOperationContext for the code below.
				 */
				MemoryContextSwitchTo(ApplyOperationContext);
			}
			PG_END_TRY();

			if (!failed)
				ReleaseCurrentSubTransaction();

			if (failed)
			{
				log_insert_exception(true, errmsg_with_sqlstate(edata), rel,
									 hasoldtup ? &oldtup : NULL, &newtup,
									 "UPDATE");
			}
		}
	}
	else
	{
		spock_apply_heap_update(rel, hasoldtup ? &oldtup : &newtup, &newtup);
	}

	if (!failed)
		spock_log_apply_change("UPDATE", rel,
							   hasoldtup ? &oldtup : NULL, &newtup,
							   remote_origin_name);

	spock_relation_close(rel, NoLock);

	end_replication_step();

	/* Free CopyErrorData allocations from the DISCARD-mode PG_CATCH path. */
	MemoryContextReset(ApplyOperationContext);
}

static void
handle_delete(StringInfo s)
{
	SpockTupleData oldtup;
	SpockRelation *rel;
	ErrorData  *edata = NULL;
	bool		failed = false;

	/*
	 * Quick return if we are skipping data modification changes.
	 */
	if (is_skipping_changes())
		return;

	memset(&errcallback_arg, 0, sizeof(struct ActionErrCallbackArg));
	errcallback_arg.action_name = "DELETE";
	xact_action_counter++;

	begin_replication_step();

	if (MyApplyWorker->use_try_block)
	{
		/* See the matching block in handle_insert() for the full rationale. */
		PG_TRY();
		{
			BeginInternalSubTransaction(NULL);
			rel = spock_read_delete(s, RowExclusiveLock, &oldtup);

			/*
			 * See the matching block in handle_insert() for the full
			 * rationale.
			 */
			if (rel != NULL)
			{
				ResourceOwner subxact_owner = CurrentResourceOwner;

				CurrentResourceOwner = ResourceOwnerGetParent(subxact_owner);
				RelationIncrementReferenceCount(rel->rel);
				CurrentResourceOwner = subxact_owner;
			}

			ReleaseCurrentSubTransaction();

			/*
			 * Releasing the subtransaction leaves us in the parent's
			 * transaction context; get back to the per-operation context.
			 */
			MemoryContextSwitchTo(ApplyOperationContext);
		}
		PG_CATCH();
		{
			ErrorData  *read_edata;

			MemoryContextSwitchTo(ApplyOperationContext);
			read_edata = CopyErrorData();
			FlushErrorState();
			RollbackAndReleaseCurrentSubTransaction();

			/*
			 * spock_read_*() opened the relation inside the subtransaction
			 * just rolled back, which released the relcache reference but
			 * left the Spock relation cache holding a dangling ->rel; the
			 * next transaction would reuse it and fail to close it ("not
			 * owned by resource owner TopTransaction"), discarding an
			 * unrelated good transaction. Invalidate so the next open
			 * re-resolves the relation.
			 */
			spock_relation_cache_reset();
			MemoryContextSwitchTo(ApplyOperationContext);

			if (is_transient_apply_sqlerrcode(read_edata->sqlerrcode))
				ReThrowError(read_edata);

			xact_had_exception = true;
			exception_command_counter++;
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			log_insert_exception(true, errmsg_with_sqlstate(read_edata), NULL,
								 NULL, NULL, "DELETE");

			MemoryContextReset(ApplyOperationContext);
			end_replication_step();
			return;
		}
		PG_END_TRY();
	}
	else
	{
		rel = spock_read_delete(s, RowExclusiveLock, &oldtup);
	}

	if (unlikely(rel == NULL))
	{
		Assert(MyApplyWorker->use_try_block);

		/*
		 * Correctly interrupt the process: set exception flag and log the
		 * exception itself.
		 */
		xact_had_exception = true;
		exception_command_counter++;

		/*
		 * NOTE: Considering that the apply worker regularly reset
		 * MessageContext that contains local tuple, it make sense to
		 * centralyze management of an exception log slot.
		 */
		exception_log_ptr[my_exception_log_index].local_tuple = NULL;

		log_insert_exception(true, "Spock can't find relation", NULL,
							 NULL, NULL, "DELETE");
		end_replication_step();
		return;
	}

	errcallback_arg.rel = rel;

	/* If in list of relations which are being synchronized, skip. */
	if (!should_apply_changes_for_rel(rel))
	{
		spock_relation_close(rel, NoLock);
		end_replication_step();
		return;
	}

	if (MyApplyWorker->use_try_block)
	{
		if (exception_behaviour == TRANSDISCARD ||
			exception_behaviour == SUB_DISABLE)
		{
			/*
			 * TRANSDISCARD and SUB_DISABLE: skip the DML and log the
			 * discarded operation directly to spock.exception_log.
			 */
			char	   *error_msg =
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message :
				NULL;

			exception_command_counter++;
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			log_insert_exception(false, error_msg, rel,
								 &oldtup, NULL, "DELETE");
		}
		else
		{
			/* DISCARD mode: try block with subtransactions */
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			PG_TRY();
			{
				exception_command_counter++;
				BeginInternalSubTransaction(NULL);
				spock_apply_heap_delete(rel, &oldtup);
			}
			PG_CATCH();
			{
				failed = true;
				xact_had_exception = true;

				MemoryContextSwitchTo(ApplyOperationContext);
				edata = CopyErrorData();

				FlushErrorState();
				RollbackAndReleaseCurrentSubTransaction();

				/*
				 * Rollback switches to the parent transaction context;
				 * restore ApplyOperationContext for the code below.
				 */
				MemoryContextSwitchTo(ApplyOperationContext);
			}
			PG_END_TRY();

			if (!failed)
				ReleaseCurrentSubTransaction();

			if (failed)
			{
				log_insert_exception(true, errmsg_with_sqlstate(edata), rel,
									 &oldtup, NULL, "DELETE");
			}
		}
	}
	else
	{
		spock_apply_heap_delete(rel, &oldtup);
	}

	if (!failed)
		spock_log_apply_change("DELETE", rel, &oldtup, NULL,
							   remote_origin_name);

	spock_relation_close(rel, NoLock);

	end_replication_step();

	/* Free CopyErrorData allocations from the DISCARD-mode PG_CATCH path. */
	MemoryContextReset(ApplyOperationContext);
}

/*
 * apply_truncate
 *		Resolve the remote relation OIDs to local relations -- expanding any
 *		partitioned table to its leaf partitions -- and TRUNCATE them.
 *
 *		May throw: a relation missing on this node, or a constraint or trigger
 *		fired by the truncate.  Callers replaying under exception handling must
 *		wrap this in a subtransaction so such a failure can be discarded; see
 *		handle_truncate().
 */
static void
apply_truncate(List *remote_relids, bool restart_seqs)
{
	List	   *remote_rels = NIL;
	List	   *rels = NIL;
	List	   *part_rels = NIL;
	List	   *relids = NIL;
	List	   *relids_logged = NIL;
	ListCell   *lc;
	LOCKMODE	lockmode = AccessExclusiveLock;

	foreach(lc, remote_relids)
	{
		SpockRelation *rel;
		Oid			relid = lfirst_oid(lc);

		rel = spock_relation_open(relid, lockmode);
		if (rel == NULL)
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_TABLE),
					 errmsg("Spock can't find relation with oid %u", relid)));

		errcallback_arg.rel = rel;

		/* If in list of relations which are being synchronized, skip. */
		if (!should_apply_changes_for_rel(rel))
		{
			spock_relation_close(rel, NoLock);
			continue;
		}

		remote_rels = lappend(remote_rels, rel);
		rels = lappend(rels, rel->rel);
		relids = lappend_oid(relids, rel->reloid);
		if (RelationIsLogicallyLogged(rel->rel))
			relids_logged = lappend_oid(relids_logged, rel->reloid);

		/*
		 * Truncate partitions if we got a message to truncate a partitioned
		 * table.
		 */
		if (rel->rel->rd_rel->relkind == RELKIND_PARTITIONED_TABLE)
		{
			ListCell   *child;
			List	   *children = find_all_inheritors(rel->reloid,
													   lockmode,
													   NULL);

			foreach(child, children)
			{
				Oid			childrelid = lfirst_oid(child);
				Relation	childrel;

				if (list_member_oid(relids, childrelid))
					continue;

				/* find_all_inheritors already got lock */
				childrel = table_open(childrelid, NoLock);

				/*
				 * Ignore temp tables of other backends.  See similar code in
				 * ExecuteTruncate().
				 */
				if (RELATION_IS_OTHER_TEMP(childrel))
				{
					table_close(childrel, lockmode);
					continue;
				}

				rels = lappend(rels, childrel);
				part_rels = lappend(part_rels, childrel);
				relids = lappend_oid(relids, childrelid);
				/* Log this relation only if needed for logical decoding */
				if (RelationIsLogicallyLogged(childrel))
					relids_logged = lappend_oid(relids_logged, childrelid);
			}
		}
	}

	/*
	 * Even if we used CASCADE on the upstream primary we explicitly default
	 * to replaying changes without further cascading. This might be later
	 * changeable with a user specified option.
	 */
	ExecuteTruncateGuts(rels,
						relids,
						relids_logged,
						DROP_RESTRICT,
						restart_seqs,
						false);
	foreach(lc, remote_rels)
	{
		SpockRelation *rel = lfirst(lc);

		spock_relation_close(rel, NoLock);
	}
	foreach(lc, part_rels)
	{
		Relation	rel = lfirst(lc);

		table_close(rel, NoLock);
	}
}

/*
 * Handle TRUNCATE
 */
static void
handle_truncate(StringInfo s)
{
	bool		cascade = false;
	bool		restart_seqs = false;
	List	   *remote_relids = NIL;

	/*
	 * Quick return if we are skipping data modification changes.
	 */
	if (is_skipping_changes())
		return;

	begin_replication_step();

	errcallback_arg.action_name = "TRUNCATE";
	xact_action_counter++;
	remote_relids = spock_read_truncate(s, &cascade, &restart_seqs);

	if (MyApplyWorker->use_try_block)
	{
		if (exception_behaviour == TRANSDISCARD ||
			exception_behaviour == SUB_DISABLE)
		{
			/*
			 * TRANSDISCARD/SUB_DISABLE: the whole transaction is being
			 * abandoned, so skip the TRUNCATE outright and log it as
			 * discarded -- do not attempt it.  (ExecuteTruncateGuts is called
			 * directly, not via ProcessUtility, so transaction_read_only
			 * would not have protected us anyway.)
			 */
			char	   *error_msg =
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message :
				NULL;

			exception_command_counter++;
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			log_insert_exception(false, error_msg, NULL, NULL, NULL, "TRUNCATE");
		}
		else
		{
			/*
			 * DISCARD: attempt the TRUNCATE in a subtransaction.  If it fails
			 * -- including a relation that is missing on this node -- discard
			 * it and carry on, rather than letting the error escape and be
			 * re-thrown on every retry, which would loop the apply worker.
			 * Matches the pattern in handle_insert/update/delete and
			 * handle_sql_or_exception().
			 */
			bool		failed = false;
			ErrorData  *edata = NULL;

			PG_TRY();
			{
				exception_command_counter++;
				BeginInternalSubTransaction(NULL);
				apply_truncate(remote_relids, restart_seqs);
			}
			PG_CATCH();
			{
				failed = true;
				xact_had_exception = true;

				MemoryContextSwitchTo(ApplyOperationContext);
				edata = CopyErrorData();

				FlushErrorState();
				RollbackAndReleaseCurrentSubTransaction();

				/*
				 * Rollback switches to the parent transaction context;
				 * restore ApplyOperationContext for the code below.
				 */
				MemoryContextSwitchTo(ApplyOperationContext);

				/*
				 * apply_truncate() opens its target relations inside the
				 * subtransaction we just rolled back -- unlike
				 * handle_insert/update/delete, which open the relation in the
				 * parent transaction.  The abort released those relation
				 * references, but the Spock relation cache still holds the
				 * now-stale ->rel handles (the spock_relation_close() calls
				 * at the tail of apply_truncate() never ran).  Invalidate the
				 * cache so the next open re-resolves the relation instead of
				 * returning a dangling Relation pointer.
				 */
				spock_relation_cache_reset();
			}
			PG_END_TRY();

			if (!failed)
				ReleaseCurrentSubTransaction();
			else
			{
				exception_log_ptr[my_exception_log_index].local_tuple = NULL;
				log_insert_exception(true, errmsg_with_sqlstate(edata), NULL, NULL, NULL,
									 "TRUNCATE");
			}
		}
	}
	else
		apply_truncate(remote_relids, restart_seqs);

	end_replication_step();

	/* Free CopyErrorData allocations from the DISCARD-mode PG_CATCH path. */
	MemoryContextReset(ApplyOperationContext);
}

inline static bool
getmsgisend(StringInfo msg)
{
	return msg->cursor == msg->len;
}

static void
handle_startup(StringInfo s)
{
	uint8		msgver;

	errcallback_arg.action_name = "STARTUP";

	msgver = pq_getmsgbyte(s);

	if (msgver != SPOCK_STARTUP_MSG_FORMAT_FLAT)
		elog(ERROR, "SPOCK %s: Expected startup message version %u, but got %u",
			 MySubscription->name, SPOCK_STARTUP_MSG_FORMAT_FLAT, msgver);

	/*
	 * The startup message consists of null-terminated strings as key/value
	 * pairs. The first entry is always the format identifier.
	 */
	do
	{
		const char *k,
				   *v;

		k = pq_getmsgstring(s);
		if (strlen(k) == 0)
			ereport(ERROR,
					(errcode(ERRCODE_PROTOCOL_VIOLATION),
					 errmsg("SPOCK %s: invalid startup message: key has "
							"zero length",
							MySubscription->name)));

		if (getmsgisend(s))
			ereport(ERROR,
					(errcode(ERRCODE_PROTOCOL_VIOLATION),
					 errmsg("SPOCK %s: invalid startup message: key '%s' "
							"has no following value",
							MySubscription->name, k)));

		/* It's OK to have a zero length value */
		v = pq_getmsgstring(s);

		handle_startup_param(k, v);
	} while (!getmsgisend(s));

	Assert(MyApplyWorker->apply_group != NULL);

	/* Register callback for cleaning up */
	before_shmem_exit(spock_apply_worker_shmem_exit, 0);
}

/*
 * Cleanup called on before_shmem_exit
 */
static void
spock_apply_worker_shmem_exit(int code, Datum arg)
{
	/*
	 * Reset replication session to avoid reuse after an error. This is done
	 * in a before_shmem_exit callback instead of on_proc_exit because the
	 * backend may also clean up the origin in certain cases, and we want to
	 * avoid duplicate cleanup.
	 *
	 * Ordering matters: this must run before ShutdownPostgres() (also a
	 * before_shmem_exit, registered earlier during InitPostgres) so the
	 * origin is Invalid by the time ShutdownPostgres calls
	 * AbortOutOfAnyTransaction().  Otherwise RecordTransactionAbort advances
	 * the origin to the in-flight transaction's stale final_lsn, silently
	 * skipping that txn on reconnect.  LIFO callback order makes this work.
	 * The connection-error rethrow path in apply_work's PG_CATCH relies on
	 * it.
	 */
	replorigin_session_origin = InvalidRepOriginId;
	replorigin_session_origin_lsn = InvalidXLogRecPtr;
	replorigin_session_origin_timestamp = 0;
}

/*
 * Cleanup callback: decrement the group's nattached.
 *
 * Must run BEFORE spock_worker_on_exit() releases our shmem worker slot:
 * once the slot is released the manager can hand it to a new worker, whose
 * spock_worker_attach() zeroes worker.apply.apply_group - and an on_proc_exit
 * callback (which runs after all shmem-exit callbacks) would then read NULL
 * through MyApplyWorker and silently skip the decrement, leaking nattached.
 * Registering this as before_shmem_exit AFTER spock_worker_attach()'s
 * registration makes LIFO ordering run it first, while the slot is still
 * ours.
 */
static void
spock_apply_worker_on_exit(int code, Datum arg)
{
	spock_apply_worker_detach();
}

/* Attach a worker to a group. */
static void
spock_apply_worker_attach(void)
{
	if (MyApplyWorker->apply_group != NULL)
		return;

	LWLockAcquire(SpockCtx->apply_group_master_lock, LW_EXCLUSIVE);

	/* Set the values in shared memory for this dbid-origin */
	MyApplyWorker->apply_group = spock_group_attach(MySpockWorker->dboid,
													MySubscription->target->id,
													MySubscription->origin->id);

	Assert(MyApplyWorker->apply_group != NULL);
	LWLockRelease(SpockCtx->apply_group_master_lock);

	/*
	 * Pair the attachment with its cleanup right here, so a worker that fails
	 * before the startup message still detaches. See the ordering note on
	 * spock_apply_worker_on_exit().
	 */
	before_shmem_exit(spock_apply_worker_on_exit, 0);
}

/* Remove a worker from it's group. */
static void
spock_apply_worker_detach(void)
{
	spock_group_detach();
}

static bool
parse_bool_param(const char *key, const char *value)
{
	bool		result;

	if (!parse_bool(value, &result))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("SPOCK %s: couldn't parse value '%s' for key '%s' "
						"as boolean",
						MySubscription->name, value, key)));

	return result;
}

static void
handle_startup_param(const char *key, const char *value)
{
	elog(DEBUG2, "SPOCK %s: apply got spock startup msg param  %s=%s",
		 MySubscription->name, key, value);

	if (strcmp(key, "pg_version") == 0)
		elog(DEBUG1, "SPOCK %s: upstream Pg version is %s",
			 MySubscription->name, value);

	if (strcmp(key, "encoding") == 0)
	{
		int			encoding = pg_char_to_encoding(value);

		if (encoding != GetDatabaseEncoding())
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("SPOCK %s: expected encoding=%s from upstream "
							"but got %s",
							MySubscription->name,
							GetDatabaseEncodingName(), value)));
	}

	if (strcmp(key, "forward_changeset_origins") == 0)
	{
		bool		fwd = parse_bool_param(key, value);

		/* FIXME: Store this somewhere */
		elog(DEBUG1, "SPOCK %s: changeset origin forwarding enabled: %s",
			 MySubscription->name, fwd ? "t" : "f");
	}

	/*
	 * Extract the negotiated protocol version from the publisher. This is the
	 * protocol version the publisher decided to use based on what both sides
	 * support. The subscriber must use this version when reading messages.
	 */
	if (strcmp(key, "proto_version") == 0)
	{
		uint32		proto_version;
		char	   *endptr;

		errno = 0;
		proto_version = strtoul(value, &endptr, 10);

		if (errno != 0 || *endptr != '\0')
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("SPOCK %s: invalid proto_version value: %s",
							MySubscription->name, value)));

		/* Set the protocol version for the subscriber */
		spock_apply_set_proto_version(proto_version);

		elog(LOG, "SPOCK %s: using protocol version %u from publisher",
			 MySubscription->name, proto_version);
	}

	/*
	 * We just ignore a bunch of parameters here because we specify what we
	 * require when we send our params to the upstream. It's required to ERROR
	 * if it can't match what we asked for. It may send the startup message
	 * first, but it'll be followed by an ERROR if it does. There's no need to
	 * check params we can't do anything about mismatches of, like protocol
	 * versions and type sizes.
	 */
}

static RangeVar *
parse_relation_message(Jsonb *message)
{
	JsonbIterator *it;
	JsonbValue	v;
	int			r;
	int			level = 0;
	char	   *key = NULL;
	char	  **parse_res = NULL;
	char	   *nspname = NULL;
	char	   *relname = NULL;

	/* Parse and validate the json message. */
	if (!JB_ROOT_IS_OBJECT(message))
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple: "
			 "root is not object",
			 MySubscription->name);

	it = JsonbIteratorInit(&message->root);
	while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
	{
		if (level == 0 && r != WJB_BEGIN_OBJECT)
			elog(ERROR, "SPOCK %s: root element needs to be an object",
				 MySubscription->name);
		else if (level == 0 && r == WJB_BEGIN_OBJECT)
		{
			level++;
		}
		else if (level == 1 && r == WJB_KEY)
		{
			if (strncmp(v.val.string.val, "schema_name", v.val.string.len) == 0)
				parse_res = &nspname;
			else if (strncmp(v.val.string.val, "table_name", v.val.string.len) == 0)
				parse_res = &relname;
			else
				elog(ERROR, "SPOCK %s: unexpected key: %s",
					 MySubscription->name,
					 pnstrdup(v.val.string.val, v.val.string.len));

			key = v.val.string.val;
		}
		else if (level == 1 && r == WJB_VALUE)
		{
			if (!key)
				elog(ERROR, "SPOCK %s: in wrong state when parsing key",
					 MySubscription->name);

			if (v.type != jbvString)
				elog(ERROR, "SPOCK %s: unexpected type for key '%s': %u",
					 MySubscription->name, key, v.type);

			*parse_res = pnstrdup(v.val.string.val, v.val.string.len);
		}
		else if (level == 1 && r != WJB_END_OBJECT)
		{
			elog(ERROR, "SPOCK %s: unexpected content: %u at level %d",
				 MySubscription->name, r, level);
		}
		else if (r == WJB_END_OBJECT)
		{
			level--;
			parse_res = NULL;
			key = NULL;
		}
		else
			elog(ERROR, "SPOCK %s: unexpected content: %u at level %d",
				 MySubscription->name, r, level);

	}

	/* Check if we got both schema and table names. */
	if (!nspname)
		elog(ERROR, "SPOCK %s: missing schema_name in relation message",
			 MySubscription->name);

	if (!relname)
		elog(ERROR, "SPOCK %s: missing table_name in relation message",
			 MySubscription->name);

	return makeRangeVar(nspname, relname, -1);
}

/*
 * Handle TABLESYNC message comming via queue table.
 */
static void
handle_table_sync(QueuedMessage *queued_message)
{
	RangeVar   *rv;
	SpockSyncStatus *oldsync;
	SpockSyncStatus newsync;

	rv = parse_relation_message(queued_message->message);

	oldsync = get_table_sync_status(MyApplyWorker->subid, rv->schemaname,
									rv->relname, true);

	if (oldsync)
	{
		elog(INFO, "SPOCK %s: table sync came from queue for table %s.%s "
			 "which already being synchronized, skipping",
			 MySubscription->name,
			 rv->schemaname, rv->relname);

		return;
	}

	memset(&newsync, 0, sizeof(newsync));
	newsync.kind = SYNC_KIND_DATA;
	newsync.subid = MyApplyWorker->subid;
	newsync.status = SYNC_STATUS_INIT;
	namestrcpy(&newsync.nspname, rv->schemaname);
	namestrcpy(&newsync.relname, rv->relname);
	create_local_sync_status(&newsync);

	/*
	 * Make the new row visible to the rest of this transaction.  A later
	 * change in the same remote transaction rereads the sync status in
	 * should_apply_changes_for_rel() and clears sync_pending; without this
	 * the reread misses the table and no sync worker is started for it.
	 */
	CommandCounterIncrement();

	MyApplyWorker->sync_pending = true;
}

/*
 * Handle SEQUENCE message comming via queue table.
 */
static void
handle_sequence(QueuedMessage *queued_message)
{
	Jsonb	   *message = queued_message->message;
	JsonbIterator *it;
	JsonbValue	v;
	int			r;
	int			level = 0;
	char	   *key = NULL;
	char	  **parse_res = NULL;
	char	   *nspname = NULL;
	char	   *relname = NULL;
	char	   *last_value_raw = NULL;
	int64		last_value;
	Oid			nspoid;
	Oid			reloid;

	/* Parse and validate the json message. */
	if (!JB_ROOT_IS_OBJECT(message))
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple: "
			 "root is not object",
			 MySubscription->name);

	it = JsonbIteratorInit(&message->root);
	while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
	{
		if (level == 0 && r != WJB_BEGIN_OBJECT)
			elog(ERROR, "SPOCK %s: root element needs to be an object",
				 MySubscription->name);
		else if (level == 0 && r == WJB_BEGIN_OBJECT)
		{
			level++;
		}
		else if (level == 1 && r == WJB_KEY)
		{
			if (strncmp(v.val.string.val, "schema_name", v.val.string.len) == 0)
				parse_res = &nspname;
			else if (strncmp(v.val.string.val, "sequence_name", v.val.string.len) == 0)
				parse_res = &relname;
			else if (strncmp(v.val.string.val, "last_value", v.val.string.len) == 0)
				parse_res = &last_value_raw;
			else
				elog(ERROR, "SPOCK %s: unexpected key: %s",
					 MySubscription->name,
					 pnstrdup(v.val.string.val, v.val.string.len));

			key = v.val.string.val;
		}
		else if (level == 1 && r == WJB_VALUE)
		{
			if (!key)
				elog(ERROR, "SPOCK %s: in wrong state when parsing key",
					 MySubscription->name);

			if (v.type != jbvString)
				elog(ERROR, "SPOCK %s: unexpected type for key '%s': %u",
					 MySubscription->name, key, v.type);

			*parse_res = pnstrdup(v.val.string.val, v.val.string.len);
		}
		else if (level == 1 && r != WJB_END_OBJECT)
		{
			elog(ERROR, "SPOCK %s: unexpected content: %u at level %d",
				 MySubscription->name, r, level);
		}
		else if (r == WJB_END_OBJECT)
		{
			level--;
			parse_res = NULL;
			key = NULL;
		}
		else
			elog(ERROR, "SPOCK %s: unexpected content: %u at level %d",
				 MySubscription->name, r, level);

	}

	/* Check if we got both schema and table names. */
	if (!nspname)
		elog(ERROR, "SPOCK %s: missing schema_name in sequence message",
			 MySubscription->name);

	if (!relname)
		elog(ERROR, "SPOCK %s: missing table_name in sequence message",
			 MySubscription->name);

	if (!last_value_raw)
		elog(ERROR, "SPOCK %s: missing last_value in sequence message",
			 MySubscription->name);

	nspoid = get_namespace_oid(nspname, false);
	reloid = get_relname_relid(relname, nspoid);
	last_value = pg_strtoint64(last_value_raw);

	DirectFunctionCall2(setval_oid, ObjectIdGetDatum(reloid),
						Int64GetDatum(last_value));
}

/*
 * Handle SQL message comming via queue table.
 */
static void
handle_sql(QueuedMessage *queued_message, bool tx_just_started, char **sql)
{
	JsonbIterator *it;
	JsonbValue	v;
	int			r;
	MemoryContext oldctx;

	/* Validate the json and extract the SQL string from it. */
	if (!JB_ROOT_IS_SCALAR(queued_message->message))
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple: "
			 "root is not scalar",
			 MySubscription->name);

	it = JsonbIteratorInit(&queued_message->message->root);
	r = JsonbIteratorNext(&it, &v, false);
	if (r != WJB_BEGIN_ARRAY)
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple, "
			 "item type %d expected %d",
			 MySubscription->name, r, WJB_BEGIN_ARRAY);

	r = JsonbIteratorNext(&it, &v, false);
	if (r != WJB_ELEM)
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple, "
			 "item type %d expected %d",
			 MySubscription->name, r, WJB_ELEM);

	if (v.type != jbvString)
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple, "
			 "expected value type %d got %d",
			 MySubscription->name, jbvString, v.type);

	oldctx = MemoryContextSwitchTo(MessageContext);
	*sql = pnstrdup(v.val.string.val, v.val.string.len);
	MemoryContextSwitchTo(oldctx);

	r = JsonbIteratorNext(&it, &v, false);
	if (r != WJB_END_ARRAY)
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple, "
			 "item type %d expected %d",
			 MySubscription->name, r, WJB_END_ARRAY);

	r = JsonbIteratorNext(&it, &v, false);
	if (r != WJB_DONE)
		elog(ERROR, "SPOCK %s: malformed message in queued message tuple, "
			 "item type %d expected %d",
			 MySubscription->name, r, WJB_DONE);

	/*
	 * Emit the DDL change-log record (in both 'key_only' and 'verbose' modes)
	 * BEFORE execution.  Logging at this point means the operator always sees
	 * what SQL was about to run, even if the execution itself later errors
	 * out.
	 */
	spock_log_apply_ddl(*sql, remote_origin_name);

	/* Run the extracted SQL. */
	spock_execute_sql_command(*sql, queued_message->role, tx_just_started);
}

/*
 * Handle SQL message comming via queue table.
 */
static void
handle_sql_or_exception(QueuedMessage *queued_message, bool tx_just_started)
{
	bool		failed = false;
	char	   *sql = NULL;
	ErrorData  *edata = NULL;

	/*
	 * Start transaction before making any changes to Spock's internal state.
	 */
	begin_replication_step();
	errcallback_arg.action_name = "SQL";

	/*
	 * This is likely to be a DDL. So let's wait here before we acquire any
	 * exclusive locks that may conflict with other DDLs.
	 */
	wait_for_previous_transaction();

	if (MyApplyWorker->use_try_block)
	{
		if (exception_behaviour == TRANSDISCARD ||
			exception_behaviour == SUB_DISABLE)
		{
			/*
			 * TRANSDISCARD and SUB_DISABLE: skip the DDL, just extract SQL
			 * for logging below.  JsonbToCString is simpler than the full
			 * JSONB iterator extraction used in handle_sql(); the result
			 * includes JSON quoting but that's acceptable for a log entry
			 * (handle_sql() needs the raw string for execution).
			 */
			sql = JsonbToCString(NULL,
								 &queued_message->message->root, 0);
			exception_command_counter++;
			failed = false;
		}
		else
		{
			/* DISCARD mode: try block with subtransactions */
			exception_log_ptr[my_exception_log_index].local_tuple = NULL;
			PG_TRY();
			{
				exception_command_counter++;
				BeginInternalSubTransaction(NULL);
				handle_sql(queued_message, tx_just_started, &sql);
			}
			PG_CATCH();
			{
				failed = true;
				xact_had_exception = true;

				MemoryContextSwitchTo(ApplyOperationContext);
				edata = CopyErrorData();

				FlushErrorState();
				RollbackAndReleaseCurrentSubTransaction();

				/*
				 * Rollback switches to the parent transaction context;
				 * restore ApplyOperationContext for the code below.
				 */
				MemoryContextSwitchTo(ApplyOperationContext);
			}
			PG_END_TRY();

			if (!failed)
				ReleaseCurrentSubTransaction();
		}

		if (should_log_exception(failed))
		{
			char	   *error_msg;

			/* Just to be paranoid */
			Assert(my_exception_log_index >= 0);

			if (failed)
				error_msg = errmsg_with_sqlstate(edata);
			else if (xact_action_counter ==
					 exception_log_ptr[my_exception_log_index].failed_action &&
					 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0')
				error_msg = exception_log_ptr[my_exception_log_index].initial_error_message;
			else
				error_msg = discard_collateral_message("statement");

			add_entry_to_exception_log(remote_origin_id,
									   replorigin_session_origin_timestamp,
									   remote_xid,
									   0, 0,
									   NULL, NULL, NULL, NULL,
									   sql, queued_message->role,
									   "SQL",
									   error_msg);
		}
	}
	else
	{
		handle_sql(queued_message, tx_just_started, &sql);
	}

	end_replication_step();

	/* Free CopyErrorData allocations from the DISCARD-mode PG_CATCH path. */
	MemoryContextReset(ApplyOperationContext);
}

/*
 * Handles messages comming from the queue.
 */
static void
handle_queued_message(HeapTuple msgtup, bool tx_just_started)
{
	QueuedMessage *queued_message;
	const char *old_action_name;

	old_action_name = errcallback_arg.action_name;
	errcallback_arg.is_ddl_or_drop = true;

	queued_message = queued_message_from_tuple(msgtup);

	switch (queued_message->message_type)
	{
		case QUEUE_COMMAND_TYPE_DDL:
			in_spock_queue_ddl_command = true;
			pg_fallthrough;
		case QUEUE_COMMAND_TYPE_SQL:
			errcallback_arg.action_name = "QUEUED_SQL";
			handle_sql_or_exception(queued_message, tx_just_started);
			in_spock_queue_ddl_command = false;
			break;
		case QUEUE_COMMAND_TYPE_TABLESYNC:
			errcallback_arg.action_name = "QUEUED_TABLESYNC";
			handle_table_sync(queued_message);
			break;
		case QUEUE_COMMAND_TYPE_SEQUENCE:
			errcallback_arg.action_name = "QUEUED_SEQUENCE";
			handle_sequence(queued_message);
			break;
		default:
			elog(ERROR, "SPOCK %s: unknown message type '%c'",
				 MySubscription->name,
				 queued_message->message_type);
	}

	errcallback_arg.action_name = old_action_name;
	errcallback_arg.is_ddl_or_drop = false;
}

/*
 * Is str an integer that fits in int32? Mirrors what spock.node_alter()
 * stores for a "tiebreaker" value.
 */
static bool
tiebreaker_text_is_valid(const char *str)
{
	char	   *end;
	long		val;

	errno = 0;
	val = strtol(str, &end, 10);
	return end != str && *end == '\0' && errno == 0 &&
		val >= PG_INT32_MIN && val <= PG_INT32_MAX;
}

/*
 * Overwrite location, country and info of the existing spock.node row named
 * node_name via spock.node_info_apply(). A NULL argument stores NULL. No row
 * is created if the node is unknown locally; the caller checks node identity.
 */
static void
apply_node_info(const char *node_name, const char *location,
				const char *country, Jsonb *info)
{
	Oid			argtypes[4] = {NAMEOID, TEXTOID, TEXTOID, JSONBOID};
	Datum		values[4];
	char		nulls[4];
	NameData	name_data;
	int			ret;

	namestrcpy(&name_data, node_name);
	values[0] = NameGetDatum(&name_data);
	nulls[0] = ' ';

	if (location != NULL)
	{
		values[1] = CStringGetTextDatum(location);
		nulls[1] = ' ';
	}
	else
		nulls[1] = 'n';

	if (country != NULL)
	{
		values[2] = CStringGetTextDatum(country);
		nulls[2] = ' ';
	}
	else
		nulls[2] = 'n';

	if (info != NULL)
	{
		values[3] = JsonbPGetDatum(info);
		nulls[3] = ' ';
	}
	else
		nulls[3] = 'n';

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPOCK %s: SPI_connect failed in apply_node_info",
			 MySubscription->name);

	ret = SPI_execute_with_args("SELECT spock.node_info_apply($1, $2, $3, $4)",
								4, argtypes, values, nulls, false, 1);
	if (ret != SPI_OK_SELECT || SPI_processed != 1)
		elog(ERROR, "SPOCK %s: spock.node_info_apply() call failed (%d)",
			 MySubscription->name, ret);

	SPI_finish();
}

/*
 * Handle a node-info message: a snapshot of location, country and info of the
 * node that originated the transaction, emitted by spock.node_info_emit().
 *
 * The cached spock.node row of the originating node is overwritten. The
 * message is ignored with a WARNING if the transaction has no origin, if it
 * describes this node, if the node name in the message does not match the
 * node identified by the transaction's origin id, or if its "tiebreaker" is
 * not a valid integer. Rows are never created, and the update is not subject
 * to conflict resolution.
 */
static void
handle_node_info(Jsonb *message)
{
	char	   *node_name;
	char	   *location;
	char	   *country;
	Jsonb	   *info;
	Oid			node_id;
	Oid			local_node_id;
	SpockNode  *known;

	/* Keep replay bookkeeping on handle_commit()'s non-empty path. */
	begin_replication_step();

	/* Dry-run replay must retain the transaction but suppress this write. */
	if (MyApplyWorker->use_try_block &&
		(exception_behaviour == TRANSDISCARD ||
		 exception_behaviour == SUB_DISABLE))
	{
		end_replication_step();
		return;
	}

	if (!JB_ROOT_IS_OBJECT(message))
		elog(ERROR, "SPOCK %s: malformed node-info message: root is not object",
			 MySubscription->name);

	node_name = spock_jsonb_get_text(message, "node_name");
	location = spock_jsonb_get_text(message, "location");
	country = spock_jsonb_get_text(message, "country");
	info = spock_jsonb_get_field(message, "info");

	if (!node_name)
		elog(ERROR, "SPOCK %s: missing node_name in node-info message",
			 MySubscription->name);

	/*
	 * Ignore, rather than store, a tiebreaker that readers could not parse;
	 * spock.node_alter() on the sending node never produces one.
	 */
	if (info != NULL)
	{
		char	   *tiebreaker = spock_jsonb_get_text(info, "tiebreaker");

		if (tiebreaker != NULL && !tiebreaker_text_is_valid(tiebreaker))
		{
			ereport(WARNING,
					(errmsg("SPOCK %s: ignoring node-info message for node \"%s\": "
							"invalid \"tiebreaker\" value \"%s\"",
							MySubscription->name, node_name, tiebreaker)));
			end_replication_step();
			return;
		}
	}

	/*
	 * The message describes the node that originated the transaction, whose
	 * node id is the transaction's origin.
	 */
	if (replorigin_session_origin == InvalidRepOriginId)
	{
		ereport(WARNING,
				(errmsg("SPOCK %s: ignoring node-info message for node \"%s\": "
						"transaction has no origin",
						MySubscription->name, node_name)));
		end_replication_step();
		return;
	}
	node_id = replorigin_session_origin;

	/* Never update the subscriber's own node row. */
	local_node_id = get_local_node(false, false)->node->id;
	if (node_id == local_node_id)
	{
		ereport(WARNING,
				(errmsg("SPOCK %s: ignoring node-info message describing "
						"this node's own id %u", MySubscription->name,
						node_id)));
		end_replication_step();
		return;
	}

	/*
	 * The name in the message must identify the node that originated the
	 * transaction; otherwise a provider could rewrite another node's row.
	 */
	known = get_node_by_name(node_name, true);
	if (known == NULL || known->id != node_id)
	{
		SpockNode  *by_id = get_node(node_id, true);

		if (known == NULL && by_id == NULL)
			ereport(WARNING,
					(errmsg("SPOCK %s: ignoring node-info message for unknown "
							"node %u (\"%s\")",
							MySubscription->name, node_id, node_name),
					 errhint("Node rows are not created from node-info messages.")));
		else
			ereport(WARNING,
					(errmsg("SPOCK %s: identity conflict applying node-info "
							"update for node %u (\"%s\")",
							MySubscription->name, node_id, node_name),
					 known != NULL ?
					 errdetail("Node name \"%s\" is known locally as node %u.",
							   node_name, known->id) :
					 errdetail("Node %u is known locally as \"%s\".",
							   node_id, by_id->name),
					 errhint("Investigate the identity mismatch before resolving it; "
							 "spock.node_refresh_info() may help once a usable "
							 "interface to the correct node exists.")));

		end_replication_step();
		return;
	}

	apply_node_info(node_name, location, country, info);

	end_replication_step();
}

static void
handle_message(StringInfo s)
{
	TransactionId xid;
	XLogRecPtr	lsn;
	bool		transactional;
	const char *prefix;
	const char *temp;
	int32		mtype;
	Size		sz;

	errcallback_arg.action_name = "MESSAGE";

	/* read fields */
	xid = pq_getmsgint(s, sizeof(int32));
	(void) xid;					/* unused */

	lsn = pq_getmsgint64(s);
	transactional = pq_getmsgbyte(s);
	prefix = pq_getmsgstring(s);
	if (lsn == InvalidXLogRecPtr ||
		strcmp(prefix, SPOCK_MESSAGE_PREFIX) != 0)

		/*
		 * Should never happen. It means the protocol breach. Stop replication
		 * immediately. Do not send the instance into reboot to let
		 * applications be served.
		 */
		elog(FATAL, "incorrect spock message");

	sz = pq_getmsgint(s, sizeof(int32));

	/* Every message body starts with its type; guard the reads below. */
	if (sz < sizeof(SpockWalMessageSimple))
		elog(ERROR, "SPOCK %s: spock message too short (%zu bytes)",
			 MySubscription->name, sz);

	temp = (char *) pq_getmsgbytes(s, sz);

	/* The body follows a byte-packed header, so it isn't int32-aligned. */
	memcpy(&mtype, temp, sizeof(mtype));

	switch (mtype)
	{
		case SPOCK_SYNC_EVENT_MSG:
			{
				/* consume message data */
				SpockSyncEventMessage msg;

				(void) msg;		/* unused */

				/*
				 * For non-transactional sync events, explicitly advance the
				 * replication origin so
				 * pg_replication_origin_status.remote_lsn reflects this
				 * position immediately.  For transactional messages the
				 * origin is advanced at commit time in handle_commit().
				 */
				elog(DEBUG1, "SPOCK %s: received sync_event at %X/%X "
					 "(transactional=%d, origin=%d)",
					 MySubscription->name,
					 LSN_FORMAT_ARGS(lsn),
					 transactional,
					 replorigin_session_origin);

				if (!transactional &&
					replorigin_session_origin != InvalidRepOriginId &&
					replorigin_session_origin != DoNotReplicateId)
				{
					replorigin_session_advance(lsn, InvalidXLogRecPtr);
					elog(DEBUG1, "SPOCK %s: advanced origin to %X/%X",
						 MySubscription->name,
						 LSN_FORMAT_ARGS(lsn));
				}
			}
			break;

		case SPOCK_NODE_INFO_MSG:
			{
				const char *json_ptr;
				Size		json_len;
				char	   *json_cstr;
				Jsonb	   *message_json;

				/* Skip the entire message when its transaction is skipped. */
				if (is_skipping_changes())
					break;

				json_ptr = temp + sizeof(int32);
				json_len = sz - sizeof(int32);
				json_cstr = pnstrdup(json_ptr, json_len);
				message_json = DatumGetJsonbP(
											  DirectFunctionCall1(jsonb_in, CStringGetDatum(json_cstr)));

				handle_node_info(message_json);
			}
			break;

		default:
			elog(ERROR, "Spock custom WAL message: unknown message type %d", mtype);
			break;
	}
}

static void
replication_handler(StringInfo s)
{
	ErrorContextCallback errcallback;
	char		action = pq_getmsgbyte(s);

	if (spock_readonly == READONLY_ALL)
		elog(FATAL, "SPOCK %s: cluster is in read-only mode, not performing replication",
			 MySubscription->name);

	memset(&errcallback_arg, 0, sizeof(struct ActionErrCallbackArg));
	errcallback.callback = action_error_callback;
	errcallback.arg = &errcallback_arg;
	errcallback.previous = error_context_stack;
	error_context_stack = &errcallback;

	Assert(CurrentMemoryContext == MessageContext);

	switch (action)
	{
			/* BEGIN */
		case 'B':
			handle_begin(s);
			break;
			/* COMMIT */
		case 'C':
			handle_commit(s);
			break;
			/* ORIGIN */
		case 'O':
			handle_origin(s);
			break;
			/* LAST commit ts */
		case 'L':
			handle_commit_order(s);
			break;
			/* RELATION */
		case 'R':
			handle_relation(s);
			break;
			/* INSERT */
		case 'I':
			handle_insert(s);
			break;
			/* UPDATE */
		case 'U':
			handle_update(s);
			break;
			/* DELETE */
		case 'D':
			handle_delete(s);
			break;
			/* TRUNCATE */
		case 'T':
			handle_truncate(s);
			break;
			/* STARTUP MESSAGE */
		case 'S':
			handle_startup(s);
			break;
			/* GENERIC MESSAGE */
		case 'M':
			handle_message(s);
			break;
		default:
			elog(ERROR, "SPOCK %s: unknown action of type %c",
				 MySubscription->name, action);
	}

	Assert(CurrentMemoryContext == MessageContext);

	if (error_context_stack == &errcallback)
		error_context_stack = errcallback.previous;

	/*
	 * Release per-message palloc in ApplyOperationContext.  The handlers
	 * route per-row exception logging and similar work through this context
	 * so it can be cleaned up at one place instead of every call site.
	 */
	MemoryContextReset(ApplyOperationContext);

	if (action == 'C')
	{
		/*
		 * We clobber MessageContext on commit. It doesn't matter much when we
		 * do it so long as we do so periodically, to prevent the context from
		 * growing too much. We might want to clean it up even 'n'th message
		 * too, but that adds testing burden and isn't done for now.
		 */
		MemoryContextReset(MessageContext);
	}
}

/*
 * Figure out which write/flush positions to report to the walsender process.
 *
 * We can't simply report back the last LSN the walsender sent us because the
 * local transaction might not yet be flushed to disk locally. Instead we
 * build a list that associates local with remote LSNs for every commit. When
 * reporting back the flush position to the sender we iterate that list and
 * check which entries on it are already locally flushed. Those we can report
 * as having been flushed.
 *
 * Returns true if there's no outstanding transactions that need to be
 * flushed.
 */
static bool
get_flush_position(XLogRecPtr *write, XLogRecPtr *flush)
{
	dlist_mutable_iter iter;
	XLogRecPtr	local_flush = GetFlushRecPtr(NULL);

	*write = InvalidXLogRecPtr;
	*flush = InvalidXLogRecPtr;

	dlist_foreach_modify(iter, &lsn_mapping)
	{
		SPKFlushPosition *pos =
			dlist_container(SPKFlushPosition, node, iter.cur);

		*write = pos->remote_end;

		if (pos->local_end <= local_flush)
		{
			*flush = pos->remote_end;
			dlist_delete(iter.cur);
			pfree(pos);
		}
		else
		{
			/*
			 * Don't want to uselessly iterate over the rest of the list which
			 * could potentially be long. Instead get the last element and
			 * grab the write position from there.
			 */
			pos = dlist_tail_element(SPKFlushPosition, node,
									 &lsn_mapping);
			*write = pos->remote_end;
			return false;
		}
	}

	return dlist_is_empty(&lsn_mapping);
}

/*
 * If a synchronous replica is attached, we cannot send feedback to the
 * publisher the instant the apply transaction commits locally: the local
 * commit is not yet durable until the sync standby has flushed it, and
 * if we tell the publisher we have flushed the change it may advance its
 * slot past changes that a fail-over of THIS node would lose.
 *
 * To bridge that gap without blocking apply (we run with synchronous_commit
 * off internally), we record a hold entry per transaction with two
 * independent positions:
 *
 *   local_commit_lsn  -- subscriber's XactLastCommitEnd; compared against
 *                        WalSndCtl->lsn[SYNC_REP_WAIT_FLUSH] in
 *                        get_feedback_position() to know when the sync
 *                        standby has the commit.
 *   remote_*          -- the publisher-side positions we will eventually
 *                        report (recv = write position in the publisher's
 *                        WAL stream we have processed, flush/write are the
 *                        equivalent positions returned by get_flush_position
 *                        once the local commit is durable).
 *
 * Note that the publisher's slot does not advance past a held commit until
 * the sync standby has flushed it.  If the standby is unavailable while
 * synchronous_standby_names is still set, holds accumulate, the publisher's
 * slot stays pinned and it retains WAL until the standby returns or
 * synchronous_standby_names is changed.
 */
static void
append_feedback_position(XLogRecPtr local_commit_lsn, XLogRecPtr remote_commit_lsn)
{
	XLogRecPtr	remote_writepos;
	XLogRecPtr	remote_flushpos;
	RemoteSyncPosition *syncpos;
	MemoryContext oldctx;

	/*
	 * A commit that wrote no WAL leaves XactLastCommitEnd unchanged (it is
	 * zero in a fresh worker), so it can be below the local LSN of a hold
	 * already queued, such as the startup hold.  The queue must stay ordered
	 * by local LSN so that no later hold is released ahead of an earlier one.
	 */
	if (!dlist_is_empty(&sync_replica_lsn))
	{
		RemoteSyncPosition *tail;

		tail = dlist_container(RemoteSyncPosition, node,
							   dlist_tail_node(&sync_replica_lsn));
		if (local_commit_lsn < tail->local_commit_lsn)
			local_commit_lsn = tail->local_commit_lsn;
	}

	if (get_flush_position(&remote_writepos, &remote_flushpos))
	{
		/*
		 * Nothing else outstanding -- the position we just committed is the
		 * tip of what we have applied from the publisher.  This must be the
		 * REMOTE LSN, not the local one.
		 */
		remote_flushpos = remote_writepos = remote_commit_lsn;
	}

	/* Ensure that we are allocating in the top memory context */
	oldctx = MemoryContextSwitchTo(TopMemoryContext);
	syncpos = (RemoteSyncPosition *) palloc0(sizeof(RemoteSyncPosition));
	MemoryContextSwitchTo(oldctx);

	syncpos->local_commit_lsn = local_commit_lsn;
	syncpos->remote_recvpos = remote_commit_lsn;
	syncpos->remote_writepos = remote_writepos;
	syncpos->remote_flushpos = remote_flushpos;
	dlist_push_tail(&sync_replica_lsn, &syncpos->node);
	elog(DEBUG2,
		 "SPOCK %s: queued sync-hold local=%X/%X remote_recv=%X/%X remote_write=%X/%X remote_flush=%X/%X",
		 MySubscription->name,
		 LSN_FORMAT_ARGS(local_commit_lsn),
		 LSN_FORMAT_ARGS(remote_commit_lsn),
		 LSN_FORMAT_ARGS(remote_writepos),
		 LSN_FORMAT_ARGS(remote_flushpos));
}

/*
 * The end of the last WAL record inserted.
 *
 * GetXLogInsertRecPtr() gives the start of the next record.  When the last
 * record ended exactly on a page boundary, that lies after the next page's
 * header, which XLogFlush() cannot reach until more WAL is written, so step
 * back to the boundary.  The next record starts right after a page header
 * only in that case: a record that crosses into a page puts its remaining
 * data after the header first.
 *
 * Core has GetXLogInsertEndRecPtr() for this, but only from 15.18, 16.14,
 * 17.10 and 18.4, and a library built against it does not load on an older
 * server of the same major version.
 */
static XLogRecPtr
insert_end_rec_ptr(void)
{
	XLogRecPtr	ptr = GetXLogInsertRecPtr();

	if (XLogSegmentOffset(ptr, wal_segment_size) == SizeOfXLogLongPHD)
		ptr -= SizeOfXLogLongPHD;
	else if (ptr % XLOG_BLCKSZ == SizeOfXLogShortPHD)
		ptr -= SizeOfXLogShortPHD;

	return ptr;
}

/*
 * Reconstruct the sync-standby hold for a freshly started apply worker.
 *
 * The hold queue lives in memory, but the replication origin the worker
 * resumes from already includes commits that an earlier worker applied and
 * that the sync standby may not have flushed yet.  With an empty queue the
 * first feedback message would report everything up to the origin position,
 * and the publisher would advance its slot past changes a failover of this
 * node could lose.
 *
 * Queue a barrier hold instead.  Every commit made by a previous worker
 * ends at or before the current WAL insert position, so gate the barrier on
 * the standby having flushed that far, and report the origin's start
 * position once it has.  Until then nothing beyond the (still clamped) slot
 * position is reported.
 *
 * The standby only receives WAL that has been flushed locally, and the WAL
 * writer may leave the tail unflushed on an idle node.  Flush up to the end
 * of the last inserted record and gate on the resulting flush position.
 */
static void
queue_startup_sync_hold(XLogRecPtr remote_startpos)
{
	RemoteSyncPosition *syncpos;
	MemoryContext oldctx;

	if (!sync_standby_configured() ||
		remote_startpos == InvalidXLogRecPtr)
		return;

	oldctx = MemoryContextSwitchTo(TopMemoryContext);
	syncpos = (RemoteSyncPosition *) palloc0(sizeof(RemoteSyncPosition));
	MemoryContextSwitchTo(oldctx);

	XLogFlush(insert_end_rec_ptr());
	syncpos->local_commit_lsn = GetFlushRecPtr(NULL);
	syncpos->remote_recvpos = remote_startpos;
	syncpos->remote_writepos = remote_startpos;
	syncpos->remote_flushpos = remote_startpos;
	dlist_push_tail(&sync_replica_lsn, &syncpos->node);
	elog(DEBUG2,
		 "SPOCK %s: queued startup sync-hold local=%X/%X remote=%X/%X",
		 MySubscription->name,
		 LSN_FORMAT_ARGS(syncpos->local_commit_lsn),
		 LSN_FORMAT_ARGS(remote_startpos));
}

/*
 * Walk the queue of sync-replica holds populated by append_feedback_position()
 * and release any whose LOCAL commit has been flushed on the local sync
 * standby.  The caller's *recvpos / *writepos / *flushpos are raised to the
 * REMOTE end position of each released entry -- those are what go into the
 * standby-status reply to the publisher.  *max_recvpos is set to the remote
 * position of the last hold still queued.
 */
static void
get_feedback_position(XLogRecPtr *recvpos, XLogRecPtr *writepos, XLogRecPtr *flushpos, XLogRecPtr *max_recvpos)
{
	dlist_mutable_iter iter1;
	RemoteSyncPosition *syncpos;
	XLogRecPtr	standby_flush;

	if (dlist_is_empty(&sync_replica_lsn))
		return;

	/*
	 * The flush position of the physical standbys, not
	 * WalSndCtl->lsn[SYNC_REP_WAIT_FLUSH]: that one also depends on the
	 * feedback of subscribers named in synchronous_standby_names, which are
	 * themselves held on ours.  Nothing is released while too few physical
	 * standbys are streaming.
	 */
	standby_flush = spock_physical_sync_flush_lsn();
	if (standby_flush == InvalidXLogRecPtr)
		return;

	/* Iterate through the wait queue and update positions */
	dlist_foreach_modify(iter1, &sync_replica_lsn)
	{
		syncpos = dlist_container(RemoteSyncPosition, node, iter1.cur);
		if (syncpos == NULL)
			break;

		/*
		 * Gate on the LOCAL commit reaching the physical standbys' flush LSN
		 * (a LOCAL LSN).  Once that holds, it is safe to tell the publisher
		 * about the corresponding REMOTE position.
		 */
		if (syncpos->local_commit_lsn <= standby_flush)
		{

			/*
			 * The standby has flushed this commit and everything before it,
			 * so acknowledge up to its own remote end position.  The
			 * write/flush snapshots taken when it was queued can be lower, or
			 * zero when an earlier commit was not yet flushed locally.  Keep
			 * the highest value when several holds release in one call.
			 */
			if (syncpos->remote_recvpos > *recvpos)
				*recvpos = syncpos->remote_recvpos;
			if (syncpos->remote_recvpos > *writepos)
				*writepos = syncpos->remote_recvpos;
			if (syncpos->remote_recvpos > *flushpos)
				*flushpos = syncpos->remote_recvpos;
			elog(DEBUG2,
				 "SPOCK %s: releasing sync-hold local=%X/%X -> remote recv=%X/%X write=%X/%X flush=%X/%X",
				 MySubscription->name,
				 LSN_FORMAT_ARGS(syncpos->local_commit_lsn),
				 LSN_FORMAT_ARGS(*recvpos),
				 LSN_FORMAT_ARGS(*writepos),
				 LSN_FORMAT_ARGS(*flushpos));
			dlist_delete(iter1.cur);
			pfree(syncpos);
		}
		else
		{
			/*
			 * The queue is ordered by local LSN, so no later hold can be
			 * released either.  Stop here rather than walk a queue that grows
			 * by one entry per commit while the standby is down.
			 */
			syncpos = dlist_tail_element(RemoteSyncPosition, node,
										 &sync_replica_lsn);
			*max_recvpos = syncpos->remote_recvpos;
			break;
		}
	}
}

static bool
send_feedback(PGconn *conn, XLogRecPtr recvpos, int64 now, bool force)
{
	static StringInfo reply_message = NULL;

	static XLogRecPtr max_recvpos = InvalidXLogRecPtr;
	static XLogRecPtr last_recvpos = InvalidXLogRecPtr;
	static XLogRecPtr last_writepos = InvalidXLogRecPtr;
	static XLogRecPtr last_flushpos = InvalidXLogRecPtr;

	/* Highest positions the sync standby has released so far */
	static XLogRecPtr released_recvpos = InvalidXLogRecPtr;
	static XLogRecPtr released_writepos = InvalidXLogRecPtr;
	static XLogRecPtr released_flushpos = InvalidXLogRecPtr;

	XLogRecPtr	writepos;
	XLogRecPtr	flushpos;
	bool		sync_defined;

	sync_defined = sync_standby_configured();

	/*
	 * Holds only matter while synchronous_standby_names is set.  Drop what is
	 * queued when it is cleared, so entries do not outlive the setting and
	 * get released all at once if it is set again.
	 */
	if (!sync_defined)
	{
		while (!dlist_is_empty(&sync_replica_lsn))
		{
			dlist_node *node = dlist_pop_head_node(&sync_replica_lsn);

			pfree(dlist_container(RemoteSyncPosition, node, node));
		}
	}

	/*
	 * If a synchronous replica is attached, release the holds whose local
	 * commit the standby has flushed.  Remember the highest released remote
	 * positions: get_flush_position() below only knows about the local flush
	 * and must not be allowed to report beyond them while holds are queued.
	 * The caller's recvpos is deliberately left alone here; it is bounded by
	 * released_recvpos below.
	 */
	if (sync_defined)
	{
		XLogRecPtr	rel_recv = InvalidXLogRecPtr;
		XLogRecPtr	rel_write = InvalidXLogRecPtr;
		XLogRecPtr	rel_flush = InvalidXLogRecPtr;

		get_feedback_position(&rel_recv, &rel_write, &rel_flush, &max_recvpos);
		if (rel_recv > released_recvpos)
			released_recvpos = rel_recv;
		if (rel_write > released_writepos)
			released_writepos = rel_write;
		if (rel_flush > released_flushpos)
			released_flushpos = rel_flush;
	}

	/* It's legal to not pass a recvpos */
	if (recvpos < last_recvpos)
		recvpos = last_recvpos;

	if (get_flush_position(&writepos, &flushpos))
	{
		/*
		 * No outstanding transactions to flush, we can report the latest
		 * received position. This is important for synchronous replication.
		 */
		flushpos = writepos = recvpos;
	}

	/*
	 * While a commit is still held waiting for the sync standby, never report
	 * a position beyond what the standby has released, in any of the write,
	 * flush and apply fields, so that every synchronous_commit level on the
	 * publisher honours the hold.  Otherwise the publisher could advance its
	 * slot past changes that a failover of this node would lose.  When
	 * nothing is held, the above behaviour is kept so that positions carrying
	 * no applied change are still acknowledged.
	 *
	 * Report the released write and flush positions even when
	 * get_flush_position() gives less.  It forgets a commit once the commit
	 * is flushed locally, so with a later commit not yet flushed it can give
	 * nothing at all for a commit the standby has since released.  What the
	 * standby has flushed is flushed here too, since it only receives WAL
	 * that is.
	 */
	if (sync_defined && !dlist_is_empty(&sync_replica_lsn))
	{
		if (recvpos > released_recvpos)
			recvpos = released_recvpos;
		writepos = released_writepos;
		flushpos = released_flushpos;

		/* Never go backwards relative to what was already reported */
		if (recvpos < last_recvpos)
			recvpos = last_recvpos;
	}

	if (writepos < last_writepos)
		writepos = last_writepos;

	if (flushpos < last_flushpos)
		flushpos = last_flushpos;

	/* if we've already reported everything we're good */
	if (!force &&
		writepos == last_writepos &&
		flushpos == last_flushpos)
		return true;

	if (!reply_message)
	{
		MemoryContext oldcontext = MemoryContextSwitchTo(TopMemoryContext);

		reply_message = makeStringInfo();
		MemoryContextSwitchTo(oldcontext);
	}
	else
		resetStringInfo(reply_message);

	pq_sendbyte(reply_message, 'r');
	pq_sendint64(reply_message, recvpos);	/* write */
	pq_sendint64(reply_message, flushpos);	/* flush */
	pq_sendint64(reply_message, writepos);	/* apply */
	pq_sendint64(reply_message, now);	/* sendTime */
	pq_sendbyte(reply_message, false);	/* replyRequested */

	elog(DEBUG2, "SPOCK %s: sending feedback (force %d) to recv %X/%X, "
		 "write %X/%X, flush %X/%X, max_waiting_lsn %X/%X",
		 MySubscription->name, force,
		 (uint32) (recvpos >> 32), (uint32) recvpos,
		 (uint32) (writepos >> 32), (uint32) writepos,
		 (uint32) (flushpos >> 32), (uint32) flushpos,
		 (uint32) (max_recvpos >> 32), (uint32) max_recvpos
		);

	if (PQputCopyData(conn, reply_message->data, reply_message->len) <= 0 ||
		PQflush(conn))
	{
		ereport(ERROR,
				(errcode(ERRCODE_CONNECTION_FAILURE),
				 errmsg("SPOCK %s: could not send feedback packet: %s",
						MySubscription->name, PQerrorMessage(conn))));
		return false;
	}

	if (recvpos > last_recvpos)
		last_recvpos = recvpos;
	if (writepos > last_writepos)
		last_writepos = writepos;
	if (flushpos > last_flushpos)
		last_flushpos = flushpos;

	return true;
}

/*
 * Send a one-shot standby status update with replyRequested=1 so the
 * publisher responds immediately with a keepalive carrying its current
 * sentPtr. Called once per apply-worker (re)connect to refresh
 * remote_insert_lsn / received_lsn in shmem without waiting for
 * wal_sender_timeout/2. Independent of send_feedback's static state.
 *
 * Note on ordering: this 'r' message does not jump ahead of any pending
 * 'w' messages the walsender already has queued. That is fine -- in
 * protocol v5+ every 'w' header carries the publisher's current insert
 * position, so UpdateWorkerStats refreshes remote_insert_lsn on the
 * first 'w' that arrives, often sooner than the eventual 'k'. The
 * forced keepalive matters most when the publisher is otherwise idle;
 * when there is data flowing, the data messages do the job.
 *
 * Protocol-version note: the 'r' / 'k' framing is the streaming-replication
 * wire protocol (libpqwalreceiver level), not the spock output-plugin
 * protocol carried inside 'w' message bodies, so this works on every
 * negotiable spock protocol version. The 'k' response advances
 * received_lsn on both v4 and v5+. remote_insert_lsn refresh paths differ:
 * v5+ takes it from each 'w' header; v4 takes it from COMMIT message
 * payloads. Until the first commit/keepalive lands, v4's remote_insert_lsn
 * stays at whatever reconcile pinned it to (origin_lsn) -- correct, but
 * not "live" -- while v5+ catches up on the very next 'w'.
 */
static void
request_initial_status_update(PGconn *conn, XLogRecPtr startpos)
{
	StringInfoData msg;
	int64		now = GetCurrentTimestamp();
	XLogRecPtr	reportpos = startpos;

	/*
	 * With a synchronous standby the origin position may include commits the
	 * standby has not flushed yet, which queue_startup_sync_hold() holds
	 * back.  Do not report it here, or the publisher would advance its slot
	 * past them.  The reply is still requested; the positions are
	 * InvalidXLogRecPtr, which the publisher ignores for slot confirmation.
	 */
	if (sync_standby_configured() &&
		startpos != InvalidXLogRecPtr)
		reportpos = InvalidXLogRecPtr;

	initStringInfo(&msg);
	pq_sendbyte(&msg, 'r');
	pq_sendint64(&msg, reportpos);	/* write */
	pq_sendint64(&msg, reportpos);	/* flush */
	pq_sendint64(&msg, reportpos);	/* apply */
	pq_sendint64(&msg, now);	/* sendTime */
	pq_sendbyte(&msg, true);	/* replyRequested */

	elog(DEBUG2, "SPOCK %s: requesting initial status update at %X/%X",
		 MySubscription->name,
		 LSN_FORMAT_ARGS(startpos));

	if (PQputCopyData(conn, msg.data, msg.len) <= 0 || PQflush(conn))
		ereport(ERROR,
				(errcode(ERRCODE_CONNECTION_FAILURE),
				 errmsg("SPOCK %s: could not send initial status update: %s",
						MySubscription->name, PQerrorMessage(conn))));
}

/*
 * Update frequently changing statistics of the apply group
 */
static void
UpdateWorkerStats(XLogRecPtr last_received, XLogRecPtr last_inserted)
{
	SpockApplyProgress sap = {0};

	sap.key.dbid = MyDatabaseId;
	sap.key.node_id = MySubscription->target->id;
	sap.key.remote_node_id = MySubscription->origin->id;

	sap.received_lsn = last_received;
	sap.remote_insert_lsn = last_inserted;
	spock_group_progress_update_ptr(MyApplyWorker->apply_group, &sap);
}

/*
 * Apply main loop.
 */
void
apply_work(PGconn *streamConn)
{
	int			fd;
	XLogRecPtr	last_received = InvalidXLogRecPtr;
	XLogRecPtr	last_inserted = InvalidXLogRecPtr;
	TimestampTz last_receive_timestamp = GetCurrentTimestamp();
	TimestampTz last_cleanup_timestamp = 0;
	bool		need_replay;
	ErrorData  *edata = NULL;

	applyconn = streamConn;

	/* Init the ApplyReplayContext used to replay after an exception */
	ApplyReplayContext = AllocSetContextCreate(TopMemoryContext,
											   "ApplyReplayContext",
											   ALLOCSET_DEFAULT_SIZES);

	/* Init the MessageContext which we use for easier cleanup. */
	MessageContext = AllocSetContextCreate(TopMemoryContext,
										   "MessageContext",
										   ALLOCSET_DEFAULT_SIZES);

	/* Init the ApplyOperationContext for individual operations like DML */
	ApplyOperationContext = AllocSetContextCreate(TopMemoryContext,
												  "ApplyOperationContext",
												  ALLOCSET_DEFAULT_SIZES);

	MemoryContextSwitchTo(MessageContext);

	/* mark as idle, before starting to loop */
	pgstat_report_activity(STATE_IDLE, NULL);

	if (MyApplyWorker->apply_group == NULL)
		spock_apply_worker_attach();	/* Attach this worker. */

stream_replay:

	need_replay = false;

	/*
	 * Refresh fd before (re-)entering the wait loop.  On re-entry with
	 * use_try_block=true the previous exception may have been a connection
	 * failure: libpq's pqDropConnection closes conn->sock and sets status to
	 * CONNECTION_BAD before the ERROR is thrown.  The old fd value is now
	 * stale (closed, possibly reused by the OS).  Passing it to
	 * WaitLatchOrSocket causes epoll_ctl(EINVAL) on Linux; on macOS kqueue
	 * silently ignores the bad fd but PQconsumeInput then fires a second
	 * "connection to other side has died" exception — both caught as "error
	 * during exception handling".  Return instead so the worker restarts and
	 * reconnects cleanly.
	 */
	fd = PQsocket(applyconn);
	if (PQstatus(applyconn) == CONNECTION_BAD || fd == PGINVALID_SOCKET)
	{
		MySpockWorker->worker_status = SPOCK_WORKER_STATUS_STOPPED;
		return;
	}

	PG_TRY();
	{
		while (!got_SIGTERM)
		{
			int			rc;
			long		wait_ms;

			MySpockWorker->worker_status = SPOCK_WORKER_STATUS_RUNNING;

			/*
			 * Refresh fd at the top of every iteration.  On the previous
			 * iteration, PQconsumeInput may have detected a dead socket and
			 * caused libpq to close it (and possibly reset conn->sock to
			 * PGINVALID_SOCKET).  Reading PQsocket() again here ensures we
			 * pass libpq's current value to WaitLatchOrSocket -- never a
			 * stale fd, which would otherwise cause epoll_ctl(EINVAL) on
			 * Linux.  If the connection has gone bad, raise a tagged error so
			 * the PG_CATCH discriminator routes us to a clean exit.
			 */
			fd = PQsocket(applyconn);
			if (PQstatus(applyconn) == CONNECTION_BAD ||
				fd == PGINVALID_SOCKET)
			{
				MySpockWorker->worker_status = SPOCK_WORKER_STATUS_STOPPED;
				ereport(ERROR,
						(errcode(ERRCODE_CONNECTION_FAILURE),
						 errmsg("SPOCK %s: connection to other side has died",
								MySubscription->name)));
			}

			/*
			 * Background workers mustn't call usleep() or any direct
			 * equivalent instead, they may wait on their process latch, which
			 * sleeps as necessary, but is awakened if postmaster dies.  That
			 * way the background process goes away immediately in an
			 * emergency.
			 */

			/*
			 * Nothing wakes this worker when the local sync standby flushes,
			 * so poll for the release of held commits.  A publisher that
			 * lists this subscription in synchronous_standby_names holds its
			 * commit on that release and sends nothing else meanwhile.
			 */
			wait_ms = dlist_is_empty(&sync_replica_lsn) ? 1000L :
				SYNC_HOLD_POLL_MS;

			rc = WaitLatchOrSocket(&MyProc->procLatch,
								   WL_SOCKET_READABLE | WL_LATCH_SET |
								   WL_TIMEOUT | WL_POSTMASTER_DEATH,
								   fd, wait_ms);

			ResetLatch(&MyProc->procLatch);

			CHECK_FOR_INTERRUPTS();

			Assert(CurrentMemoryContext == MessageContext);

			if (ConfigReloadPending)
			{
				ConfigReloadPending = false;
				ProcessConfigFile(PGC_SIGHUP);
			}

			/*
			 * add_node pauses apply workers.  The checks in
			 * begin_replication_step() and handle_commit() only run when data
			 * arrives, so an idle worker pauses from here, between
			 * transactions.
			 */
			if (!in_remote_transaction)
				maybe_pause_for_slot_creation();

			/* emergency bailout if postmaster has died */
			if (rc & WL_POSTMASTER_DEATH)
			{
				MySpockWorker->worker_status = SPOCK_WORKER_STATUS_STOPPED;
				proc_exit(1);
			}
			if (rc & WL_SOCKET_READABLE)
				PQconsumeInput(applyconn);

			if (PQstatus(applyconn) == CONNECTION_BAD)
			{
				MySpockWorker->worker_status = SPOCK_WORKER_STATUS_STOPPED;
				ereport(ERROR,
						(errcode(ERRCODE_CONNECTION_FAILURE),
						 errmsg("SPOCK %s: connection to other side has died",
								MySubscription->name)));
			}

			/*
			 * Connection liveness is handled by TCP keepalive (primary) and
			 * PQstatus == CONNECTION_BAD (above). The idle timeout below is a
			 * safety net for the case where the walsender process is alive
			 * but hung -- TCP probes succeed because the kernel ACKs them,
			 * but no data is being sent.
			 *
			 * This can fire mid-transaction: handle_begin() may already have
			 * recorded the in-flight transaction's commit_lsn when the
			 * provider goes quiet for longer than apply_idle_timeout (a slow
			 * decode of a large transaction, a network stall). It is a
			 * liveness condition, not a data fault, so it must be tagged
			 * ERRCODE_CONNECTION_FAILURE like the other stream-level errors
			 * above -- otherwise the PG_CATCH discriminator below cannot
			 * distinguish it from a genuine apply exception, and would
			 * misclassify a merely-slow provider as a permanent data
			 * conflict: entering the same-process exception replay path for a
			 * transaction that never actually failed, and disabling the
			 * subscription (SUB_DISABLE) or discarding real rows
			 * (DISCARD/TRANSDISCARD) with nothing having gone wrong.
			 */
			if (rc & WL_TIMEOUT && spock_apply_idle_timeout > 0)
			{
				TimestampTz timeout;

				timeout = TimestampTzPlusMilliseconds(last_receive_timestamp,
													  (long) spock_apply_idle_timeout * 1000L);
				if (GetCurrentTimestamp() > timeout)
				{
					spock_monitor_count(SPOCK_MONITOR_IDLE_TIMEOUTS, 1);
					MySpockWorker->worker_status = SPOCK_WORKER_STATUS_STOPPED;
					ereport(ERROR,
							(errcode(ERRCODE_CONNECTION_FAILURE),
							 errmsg("SPOCK %s: no data received for %d seconds, "
									"reconnecting (spock.apply_idle_timeout)",
									MySubscription->name, spock_apply_idle_timeout)));
				}
			}

			/*
			 * Periodically clean up old rows from spock.resolutions.  We run
			 * at most once per day regardless of whether the worker is idle
			 * or processing traffic.  spock_cleanup_resolutions() manages its
			 * own transaction and error handling.
			 */
			if (!IsTransactionState() &&
				spock_resolutions_retention_days > 0)
			{
				TimestampTz cleanup_due;

				cleanup_due = TimestampTzPlusMilliseconds(last_cleanup_timestamp,
														  RESOLUTIONS_CLEANUP_INTERVAL_MS);
				if (GetCurrentTimestamp() >= cleanup_due)
				{
					spock_cleanup_resolutions();
					last_cleanup_timestamp = GetCurrentTimestamp();
				}
			}

			Assert(CurrentMemoryContext == MessageContext);

			for (;;)
			{
				ApplyReplayEntry *entry;
				bool		queue_append;
				bool		need_free = false;
				StringInfo	msg;
				int			c;

				CHECK_FOR_INTERRUPTS();

				if (got_SIGTERM)
					break;

				if (ConfigReloadPending)
				{
					ConfigReloadPending = false;
					ProcessConfigFile(PGC_SIGHUP);
				}

				/*
				 * Do not apply new transactions if cluster is switched to the
				 * readonly mode.
				 */
				if (spock_readonly == READONLY_ALL)
				{
					/*
					 * In case of an exception we can't break out of the loop
					 * because exception processing code may also modify the
					 * database. Wait briefly and continue to the next
					 * iteration.
					 */
					if (xact_had_exception)
					{
						rc = WaitLatch(&MyProc->procLatch, WL_LATCH_SET |
									   WL_TIMEOUT | WL_POSTMASTER_DEATH, 1000L);

						ResetLatch(&MyProc->procLatch);

						if (rc & WL_POSTMASTER_DEATH)
							proc_exit(1);

						continue;
					}
					break;
				}

				if (!apply_replay_mode)
				{
					char	   *buf;
					int			r;

					Assert(apply_replay_next == NULL);

					/* We are not in replay mode so receive from the stream */
					r = PQgetCopyData(applyconn, &buf, 1);

					/* Check for errors */
					if (r == -1)
					{
						if (buf != NULL)
							PQfreemem(buf);
						ereport(ERROR,
								(errcode(ERRCODE_CONNECTION_FAILURE),
								 errmsg("SPOCK %s: data stream ended",
										MySubscription->name)));
					}
					else if (r == -2)
					{
						if (buf != NULL)
							PQfreemem(buf);
						ereport(ERROR,
								(errcode(ERRCODE_CONNECTION_FAILURE),
								 errmsg("SPOCK %s: could not read COPY data: %s",
										MySubscription->name,
										PQerrorMessage(applyconn))));
					}
					else if (r < 0)
					{
						if (buf != NULL)
							PQfreemem(buf);
						ereport(ERROR,
								(errcode(ERRCODE_CONNECTION_FAILURE),
								 errmsg("SPOCK %s: invalid COPY status %d",
										MySubscription->name, r)));
					}
					else if (r == 0)
					{
						/* need to wait for new data */
						if (buf != NULL)
							PQfreemem(buf);
						break;
					}

					/*
					 * We received actual data. Update the idle-timeout clock
					 * only here, after confirming r > 0, so that a WL_TIMEOUT
					 * spin with no incoming data does not silently reset the
					 * timer and mask a hung walsender.
					 */
					last_receive_timestamp = GetCurrentTimestamp();

					/*
					 * We have a valid message, create an apply queue entry
					 * but don't add it to the queue yet.
					 */
					entry = apply_replay_entry_create(r, buf);
					spock_monitor_message_received(r, last_receive_timestamp);
					queue_append = true;
				}
				else
				{
					entry = apply_replay_queue_next_entry();
					if (entry == NULL)
						continue;
					queue_append = false;
				}

				/* Handle the message received or replayed */
				msg = &entry->copydata;
				msg->cursor = 0;
				c = pq_getmsgbyte(msg);

				if (c == 'w')
				{
					XLogRecPtr	start_lsn;
					XLogRecPtr	end_lsn;

					start_lsn = pq_getmsgint64(msg);
					end_lsn = pq_getmsgint64(msg);
					pq_getmsgint64(msg);	/* sendTime */

					if (last_received < start_lsn)
						last_received = start_lsn;

					if (last_received < end_lsn)
						last_received = end_lsn;

					/* Append the entry to the replay queue if from stream */
					if (queue_append)
						need_free = apply_replay_queue_append_entry(&entry,
																	&msg);
					else
					{
						/*
						 * Replay path: spill-read entries live in
						 * TopMemoryContext and must be freed explicitly.
						 * Capture this before replication_handler, which may
						 * reset ApplyReplayContext and free the entry.
						 */
						need_free = !entry->from_pq;
					}

					/*
					 * Update statistics before applying the record to let the
					 * apply machinery to check consistency of these values.
					 *
					 * Protocol version 5+ includes remote_insert_lsn at the
					 * beginning of all messages. Protocol version 4 only
					 * includes it at the end of COMMIT messages (handled in
					 * handle_commit).
					 */
					if (spock_apply_get_proto_version() >= 5)
						last_inserted = pq_getmsgint64(msg);
					else
						last_inserted = last_received;
					UpdateWorkerStats(last_received, last_inserted);

					replication_handler(msg);

					if (need_free)
						apply_replay_entry_free(entry);
				}
				else if (c == 'k')
				{
					XLogRecPtr	endpos;
					bool		reply_requested;

					endpos = pq_getmsgint64(msg);
					 /* timestamp = */ pq_getmsgint64(msg);
					reply_requested = pq_getmsgbyte(msg);

					send_feedback(applyconn, endpos,
								  GetCurrentTimestamp(),
								  reply_requested);

					if (last_received < endpos)
						last_received = endpos;

					/*
					 * It is important to update received_lsn on a keepalive
					 * message: last_received tells us the last WAL position
					 * that was processed by the remote walsender, even if
					 * that data has never be sent to our replica. It allows
					 * Spock to maintain LSN lag statistic.
					 *
					 * NOTE: we can't change the keepalive message format, so
					 * just apply the same last_inserted. It may cause
					 * negative delta, but it seems not important.
					 */
					UpdateWorkerStats(last_received, last_inserted);

					/* We do not add 'k' messages to the replay queue */
					apply_replay_entry_free(entry);
				}
				else
				{
					/*
					 * Other message types are purposefully ignored and we
					 * don't add them to the replay queue.
					 */
					apply_replay_entry_free(entry);
				}

				/* We must not have fallen out of MessageContext by accident */
				Assert(CurrentMemoryContext == MessageContext);
			}

			if (xact_had_exception)
			{
				/*
				 * xact_had_exception implies that we are running under
				 * use_try_block == true. If this happens in SUB_DISABLE
				 * exception_behaviour, suspend the subscription here and
				 * suppress feedback.
				 */
				if (exception_behaviour == SUB_DISABLE)
				{
					spock_disable_subscription(MySubscription,
											   remote_origin_id,
											   remote_xid,
											   replorigin_session_origin_lsn,
											   replorigin_session_origin_timestamp);

					/*
					 * The subscription is now disabled, and this apply worker
					 * will exit shortly. Since the process is terminating,
					 * memory contexts and replication origin state will be
					 * cleaned up automatically, so no explicit reset is
					 * needed.
					 */
					return;
				}
			}
			else
			{
				/*
				 * If we did not encounter any exception only send feedback if
				 * exception_behaviour == DISCARD or we are not using a try
				 * block at all (default transaction mode). The reason for
				 * this is that in TRANSDISCARD or SUB_DISABLE modes this not
				 * having an exception during use_try_block would lead to
				 * silently skipping the transaction altogether.
				 */
				if (!MyApplyWorker->use_try_block ||
					exception_behaviour == DISCARD)
				{
					send_feedback(applyconn, last_received, GetCurrentTimestamp(),
								  false);
				}
			}

			if (!in_remote_transaction)
				process_syncing_tables(last_received);

			/* We must not have switched out of MessageContext by mistake */
			Assert(CurrentMemoryContext == MessageContext);

			/* Cleanup the memory. */
			MemoryContextReset(MessageContext);

			/*
			 * Only do a leak check if we're between txns; we don't want lots
			 * of noise due to resources that only exist in a txn.
			 */
			if (!IsTransactionState())
			{
				VALGRIND_DO_ADDED_LEAK_CHECK;
				pgstat_report_stat(true);
			}
		}
	}
	PG_CATCH();
	{
		MemoryContextSwitchTo(MessageContext);
		edata = CopyErrorData();

		/*----------
		 * Connection-class errors must NOT enter the apply-side replay
		 * path (need_replay / use_try_block).  Two reasons:
		 *
		 * 1. The replay path re-enters the wait loop with stale libpq
		 *    state, producing an epoll_ctl(EINVAL) cascade on Linux.
		 *
		 * 2. With spock.exception_behaviour = transdiscard the replay
		 *    path eventually logs the in-flight remote transaction's
		 *    rows to spock.exception_log as if they had failed apply,
		 *    when in fact they were never applied -- producing a
		 *    "missing row" on the subscriber after reconnect.
		 *
		 * Re-throw instead.  apply_work has the only PG_TRY in this call
		 * stack; the error propagates to the bgworker error handler,
		 * which aborts the current transaction (RecordTransactionAbort
		 * does not advance replorigin) and runs proc_exit.  The
		 * before_shmem_exit callback spock_apply_worker_shmem_exit()
		 * (see ~line 2039) then clears
		 * replorigin_session_origin{,_lsn,_timestamp} so no later code
		 * path can advance the replication origin past the aborted
		 * in-flight remote transaction.  The post-apply_work
		 * flush_progress_if_needed(true) at the bottom of
		 * spock_apply_main is also bypassed by the rethrow, which is
		 * what we want -- it would otherwise be the path that advances
		 * origin via RecordTransactionCommit.  The manager respawns the
		 * worker, which resumes from the last durably-committed origin
		 * LSN and re-streams the aborted txn.
		 *
		 * Detect via sqlerrcode (preferred -- spock's own disconnect
		 * ereports are tagged ERRCODE_CONNECTION_FAILURE) with PQstatus
		 * as a fallback for libpq-internal raises (e.g. epoll_ctl) that
		 * don't tag.  Apply-side errors (constraint violations and the
		 * like) do NOT take this branch and continue through the
		 * existing exception_log replay path below.
		 *
		 * CRASH_SHUTDOWN and CANNOT_CONNECT_NOW join ADMIN_SHUTDOWN: all three
		 * mean the provider is going away or not ready yet, and all clear on
		 * their own.  DATABASE_DROPPED (57P04) is excluded -- it never does.
		 *
		 * Do not collapse this into an ERRCODE_TO_CATEGORY() class 08 test:
		 * handle_startup_message() raises PROTOCOL_VIOLATION (08P01) for a
		 * version-mismatched provider, which is permanent and would then retry
		 * forever.
		 */
		if (spock_monitor_is_connection_error(edata->sqlerrcode) ||
			(applyconn != NULL && PQstatus(applyconn) == CONNECTION_BAD))
		{
			clear_transient_exception_state("provider connection loss");
			spock_monitor_provider_disconnected(edata->message);

			/*
			 * Pace the respawn as the transient branches below do.  An error
			 * raised once apply is under way leaves restart_delay at the
			 * restart_delay_on_exception (default 0) that handle_begin()
			 * installed, so a provider that fails every attempt -- 57P02 or
			 * 57P03 for the length of its crash recovery, say -- otherwise
			 * spins the worker as fast as it can reconnect and re-stream.
			 * Costs up to restart_delay_default of extra recovery latency on
			 * a one-off blip, which is the same trade native PG makes with
			 * wal_retrieve_retry_interval.
			 */
			MySpockWorker->restart_delay = restart_delay_default;

			elog(LOG, "SPOCK %s: connection error during apply, exiting via rethrow: %s",
				 MySubscription->name, edata->message);
			PG_RE_THROW();
		}

		/*
		 * Retryable local aborts must not enter the replay path either.  A
		 * deadlock victim or a lock_timeout abort is no fault of the
		 * replicated data: the same transaction succeeds once the contending
		 * local transaction is gone.  The replay path is for permanent data
		 * faults, so every spock.exception_behaviour loses data the provider
		 * would resend: SUB_DISABLE stops replication, TRANSDISCARD drops the
		 * transaction, DISCARD skips the row.
		 *
		 * Rethrow as above, leaving the origin at the last durable commit so
		 * the respawned worker re-applies from scratch.  Retry is INDEFINITE,
		 * as on the connection path and in native PG logical replication:
		 * contention that never clears surfaces as a restarting worker,
		 * whereas a bounded count would end in discarding data anyway.
		 *
		 * Serialization errors are absent because they reach apply only when
		 * the worker itself runs at REPEATABLE READ / SERIALIZABLE (from the
		 * default isolation level, which is not yet pinned to READ
		 * COMMITTED). Until then, a cluster-wide
		 * default_transaction_isolation can still produce 40001, which then
		 * takes the exception path.
		 */
		if (edata->sqlerrcode == ERRCODE_T_R_DEADLOCK_DETECTED ||
			edata->sqlerrcode == ERRCODE_LOCK_NOT_AVAILABLE)
		{
			prepare_transient_error_retry(edata,
										  "transient error (deadlock/lock timeout)");
			PG_RE_THROW();
		}

		/*
		 * Resource exhaustion (class 53: disk full, out of memory, too many
		 * connections, configuration limit exceeded) is retryable for the
		 * same reason, and this makes the handling self-consistent -- the
		 * "error during exception handling" branch below already rethrows
		 * out-of-memory and disk-full, but only on a second occurrence.
		 *
		 * The whole-category test is safe here, unlike class 08 and class 40:
		 * every class 53 member can clear, whereas 40002
		 * (T_R_INTEGRITY_CONSTRAINT_VIOLATION) is a permanent data fault.
		 *
		 * A shortage that never clears -- a disk kept full by a bulk load --
		 * retries indefinitely instead of discarding: human intervention, but
		 * a restarting worker rather than data loss.
		 */
		if (ERRCODE_TO_CATEGORY(edata->sqlerrcode) == ERRCODE_INSUFFICIENT_RESOURCES)
		{
			prepare_transient_error_retry(edata, "transient resource error");
			PG_RE_THROW();
		}

		/*----------
		 * use_try_block == true indicates either:
		 * 1. An exception occurred during a DML operation,
		 * 2. Or we were replaying previously failed actions (via need_replay).
		 *
		 * If an exception occurs during handle_commit after prior handling,
		 * we still need to ensure proper cleanup (e.g., disabling the
		 * subscription).
		 *
		 * Handle SUB_DISABLE mode for both cases: xact_had_exception means DML
		 * operations failed during exception handling, while use_try_block
		 * without xact_had_exception means an error occurred after successful
		 * retry (e.g., TRANSDISCARD throwing ERROR).
		 *
		 * Note: spock_disable_subscription() handles transaction management
		 * internally, so no need to wrap it in StartTransactionCommand().
		 */
		if (exception_behaviour == SUB_DISABLE &&
			(xact_had_exception || MyApplyWorker->use_try_block))
		{
			/*
			 * The first error of this transaction was reported when it
			 * entered replay; the error that ends the replay is only the
			 * request to disable.
			 */
			if (!xact_error_reported)
				spock_monitor_report_error(edata);
			spock_disable_subscription(MySubscription,
									   remote_origin_id,
									   remote_xid,
									   replorigin_session_origin_lsn,
									   replorigin_session_origin_timestamp);

			/*
			 * The subscription is now disabled, and this apply worker will
			 * exit shortly. Since the process is terminating, memory contexts
			 * and replication origin state will be cleaned up automatically,
			 * so no explicit reset is needed.
			 */
			return;
		}

		/*
		 * For other exceptions with use_try_block, where xact_had_exception
		 * is false, this indicates an ERROR occurred during exception
		 * handling (e.g., connection died, CommitTransactionCommand failure
		 * during TRANSDISCARD logging, etc.).
		 *
		 * We log the error and re-throw to exit the worker. The background
		 * worker infrastructure will restart the worker automatically. This
		 * handles both transient errors (connection failures) and system
		 * errors (out of memory, disk full) uniformly.
		 */
		if (!xact_had_exception && MyApplyWorker->use_try_block)
		{
			elog(LOG, "SPOCK %s: error during exception handling: %s",
				 MySubscription->name, edata->message);
			elog(LOG, "SPOCK %s: exiting to allow worker restart",
				 MySubscription->name);
			PG_RE_THROW();
		}

		/*
		 * Note: Replay queue overflow handling removed - dynamic allocation
		 * prevents overflow. We no longer kill and restart apply workers for
		 * queue overflow. Exception handling now follows
		 * spock.exception_behavior setting.
		 */

		/*
		 * Replay needs this worker's exception log entry, which is assigned
		 * on the first BEGIN.  An error before that, from the startup message
		 * or a malformed BEGIN, would write to exception_log_ptr[-1] below,
		 * so restart the worker instead.  A permanent one, such as an
		 * unsupported startup message version, retries until it is fixed.
		 */
		if (my_exception_log_index < 0)
		{
			prepare_transient_error_retry(edata,
										  "error before the exception log entry was assigned");
			PG_RE_THROW();
		}

		/*
		 * Reaching this point means that we are dealing with the first
		 * occurrence of an exception in the default, non-exception-handling
		 * mode. We need to abort the current toplevel transactions and reset
		 * cache states so that we can retry the transaction in
		 * exception-handling mode by replaying from the queue.
		 *
		 * A caught error is never emitted, so the monitoring hook does not
		 * see it; report it here.  The rethrow paths above reach the hook
		 * through the worker's top-level error handler.
		 */
		spock_monitor_report_error(edata);
		xact_error_reported = true;
		AbortOutOfAnyTransaction();

		MemoryContextSwitchTo(MessageContext);
		elog(LOG, "SPOCK: caught initial exception - %s", errmsg_with_sqlstate(edata));

		/*
		 * Save the initial exception message and operation type so we can
		 * include them in the exception_log if operations succeed on retry.
		 * Store in the exception_log structure for this transaction.
		 */
		if (exception_log_ptr != NULL)
		{
			snprintf(exception_log_ptr[my_exception_log_index].initial_error_message,
					 sizeof(exception_log_ptr[my_exception_log_index].initial_error_message),
					 "%s", errmsg_with_sqlstate(edata));

			/*
			 * Remember which action in the transaction triggered the error.
			 * During the read-only replay, only this action gets the real
			 * error message; other records get NULL.
			 *
			 * A failure during COMMIT (e.g. a deferred constraint trigger
			 * that fires at commit) is not attributable to any replayed row:
			 * handle_commit has already bumped the counter, so no row's
			 * command_counter would match and the pointer would dangle. Treat
			 * it as non-attributable (failed_action = 0) so the replay
			 * surfaces the captured root cause instead of a dangling
			 * command_counter.
			 */
			if (errcallback_arg.action_name != NULL &&
				strcmp(errcallback_arg.action_name, "COMMIT") == 0)
				exception_log_ptr[my_exception_log_index].failed_action = 0;
			else
				exception_log_ptr[my_exception_log_index].failed_action =
					xact_action_counter;
		}

		FlushErrorState();

		MemoryContextReset(MessageContext);
		MemoryContextReset(ApplyOperationContext);
		spock_relation_cache_reset();

		apply_replay_queue_start_replay();

		in_remote_transaction = false;

		/*
		 * Re-arm the exception log lookup in handle_begin().  The next BEGIN
		 * has to compare the recorded commit_lsn against the incoming one:
		 * that is where exception handling is entered for the transaction
		 * that failed, and where the recorded failure is dropped if the
		 * provider sends a different transaction instead.  Without this the
		 * stale entry would be left to govern transactions it knows nothing
		 * about.
		 */
		first_begin_at_startup = true;
		remote_origin_lsn = InvalidXLogRecPtr;
		remote_origin_id = InvalidRepOriginId;
		/* Free origin name - it's in TopMemoryContext, not MessageContext */
		if (remote_origin_name != NULL)
		{
			pfree(remote_origin_name);
			remote_origin_name = NULL;
		}

		/* Don't want to use goto inside of PG_CATCH() */
		need_replay = true;
	}
	PG_END_TRY();

	if (need_replay)
	{
		MyApplyWorker->use_try_block = true;
		goto stream_replay;
	}

	/*
	 * A SIGTERM (e.g. sub_alter_options() restarting the worker to pick up a
	 * new setting) can land while a transaction is mid-flight: handle_begin()
	 * has already recorded its commit_lsn, but neither xact_had_exception nor
	 * an ERROR has occurred. The provider retransmits that same transaction
	 * to the replacement worker, which would otherwise misread the matching
	 * commit_lsn as a prior apply failure and enter exception replay under
	 * the configured policy. Clear the marker so the retransmission is
	 * applied normally; see clear_transient_exception_state()'s own comment
	 * for why this is safe (it no-ops when a genuine exception is already
	 * recorded).
	 */
	if (got_SIGTERM)
		clear_transient_exception_state("subscription worker restart");

	elog(LOG, "SPOCK %s: falling out of apply_work() sigterm=%s",
		 MySubscription->name, (got_SIGTERM) ? "true" : "false");
}

/*
 * Add context to the errors produced by spock_execute_sql_command().
 */
static void
execute_sql_command_error_cb(void *arg)
{
	errcontext("during execution of queued SQL statement: %s", (char *) arg);

	/*
	 * The errcontext above already includes the SQL statement, so clear
	 * debug_query_string to prevent it from appearing a second time in the
	 * LOG output.
	 */
	debug_query_string = NULL;
}

/*
 * Start skipping changes of the transaction if the given LSN matches the
 * LSN specified by subscription's skiplsn.
 */
static void
maybe_start_skipping_changes(XLogRecPtr finish_lsn)
{
	Assert(!is_skipping_changes());
	Assert(!in_remote_transaction);

	/*
	 * Quick return if it's not requested to skip this transaction. This
	 * function is called for every remote transaction and we assume that
	 * skipping the transaction is not used often.
	 */
	if (likely(XLogRecPtrIsInvalid(MySubscription->skiplsn) ||
			   MySubscription->skiplsn != finish_lsn))
		return;

	/* Start skipping all changes of this transaction */
	skip_xact_finish_lsn = finish_lsn;

	ereport(LOG,
			errmsg("SPOCK %s: logical replication starts skipping transaction at LSN %X/%X",
				   MySubscription->name, LSN_FORMAT_ARGS(skip_xact_finish_lsn)));
}

/*
 * Stop skipping changes by resetting skip_xact_finish_lsn if enabled.
 */
static void
stop_skipping_changes(void)
{
	if (!is_skipping_changes())
		return;

	ereport(LOG,
			(errmsg("SPOCK %s: logical replication completed skipping transaction at LSN %X/%X",
					MySubscription->name, LSN_FORMAT_ARGS(skip_xact_finish_lsn))));

	spock_monitor_count(SPOCK_MONITOR_XACTS_SKIPPED, 1);
	spock_monitor_record_event(SPOCK_EVENT_TRANSACTION_SKIPPED,
							   MySubscription->id, skip_xact_finish_lsn,
							   "transaction skipped by sub_skip_lsn");

	/* Stop skipping changes */
	skip_xact_finish_lsn = InvalidXLogRecPtr;
}

/*
 * Clear sub_skip_lsn of spock.subscription catalog.
 *
 * finish_lsn is the transaction's finish LSN that is used to check if the
 * sub_skip_lsn matches it. If not matched, we raise a warning when clearing the
 * sub_skip_lsn in order to inform users for cases e.g., where the user mistakenly
 * specified the wrong sub_skip_lsn.
 */
static void
clear_subscription_skip_lsn(XLogRecPtr finish_lsn)
{
	SpockSubscription *sub;
	XLogRecPtr	myskiplsn = MySubscription->skiplsn;
	bool		started_tx = false;

	if (likely(XLogRecPtrIsInvalid(myskiplsn)))
		return;

	if (!IsTransactionState())
	{
		StartTransactionCommand();
		started_tx = true;
	}

	sub = get_subscription(MySubscription->id);

	/*
	 * Clear the sub_skip_lsn. If the user has already changed sub_skip_lsn
	 * before clearing it we don't update the catalog and the replication
	 * origin state won't get advanced. So in the worst case, if the server
	 * crashes before sending an acknowledgment of the flush position the
	 * transaction will be sent again and the user needs to set subskiplsn
	 * again. We can reduce the possibility by logging a replication origin
	 * WAL record to advance the origin LSN instead but there is no way to
	 * advance the origin timestamp and it doesn't seem to be worth doing
	 * anything about it since it's a very rare case.
	 */
	if (sub->skiplsn == myskiplsn)
	{
		sub->skiplsn = LSNGetDatum(InvalidXLogRecPtr);
		alter_subscription(sub);

		if (myskiplsn != finish_lsn)
			ereport(WARNING,
					errmsg("skip-LSN of subscription \"%s\" cleared", MySubscription->name),
					errdetail("Remote transaction's finish WAL location (LSN) %X/%X did not match skip-LSN %X/%X.",
							  LSN_FORMAT_ARGS(finish_lsn),
							  LSN_FORMAT_ARGS(myskiplsn)));
		else
			ereport(WARNING,
					errmsg("skip-LSN of subscription \"%s\" cleared", MySubscription->name),
					errdetail("Remote transaction's finish WAL location (LSN) %X/%X equals skip-LSN %X/%X.",
							  LSN_FORMAT_ARGS(finish_lsn),
							  LSN_FORMAT_ARGS(myskiplsn)));
	}

	if (started_tx)
		CommitTransactionCommand();
}

/*
 * Execute an SQL command. This can be multiple multiple queries.
 */
void
spock_execute_sql_command(char *cmdstr, char *role, bool isTopLevel)
{
	const char *save_debug_query_string = debug_query_string;
	List	   *commands;
	ListCell   *command_i;

	MemoryContext oldcontext;
	ErrorContextCallback errcallback;

	oldcontext = MemoryContextSwitchTo(MessageContext);

	errcallback.callback = execute_sql_command_error_cb;
	errcallback.arg = cmdstr;
	errcallback.previous = error_context_stack;
	error_context_stack = &errcallback;

	debug_query_string = cmdstr;
	commands = pg_parse_query(cmdstr);

	MemoryContextSwitchTo(oldcontext);

	/*
	 * When executing statements coming from spock.queue on subscribers, force
	 * top-level from caller, so ProcessUtility sees a top-level context.
	 */
	if (!in_spock_queue_ddl_command)
	{
		/*
		 * Do a limited amount of safety checking against CONCURRENTLY
		 * commands executed in situations where they aren't allowed. The
		 * sender side should provide protection, but better be safe than
		 * sorry.
		 */
		isTopLevel = isTopLevel && (list_length(commands) == 1);
	}

	foreach(command_i, commands)
	{
		List	   *plantree_list;
		List	   *querytree_list;
		RawStmt    *command = (RawStmt *) lfirst(command_i);
		CommandTag	commandTag;
		Portal		portal;
		int			save_nestlevel;
		DestReceiver *receiver;
		Oid			save_userid;
		int			save_sec_context;

		/* temporarily push snapshot for parse analysis/planning */
		PushActiveSnapshot(GetTransactionSnapshot());

		oldcontext = MemoryContextSwitchTo(MessageContext);

		/*
		 * Set the current role to the user that executed the command on the
		 * origin server.
		 */
		GetUserIdAndSecContext(&save_userid, &save_sec_context);
		SetUserIdAndSecContext(get_role_oid(role, false),
							   save_sec_context | SECURITY_LOCAL_USERID_CHANGE);
		save_nestlevel = NewGUCNestLevel();
		commandTag = CreateCommandTag(command);

		/*
		 * check if it's a DDL statement. we only do this for
		 * in_spock_replicate_ddl_command
		 */
		if (in_spock_replicate_ddl_command &&
			GetCommandLogLevel(command->stmt) != LOGSTMT_DDL)
		{
			ereport(ERROR,
					(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
					 errmsg("spock.replicate_ddl() cannot execute %s statement",
							GetCommandTagName(commandTag))));
		}

		querytree_list = pg_analyze_and_rewrite(
												command,
												cmdstr,
												NULL, 0);

		plantree_list = pg_plan_queries(
										querytree_list, cmdstr, 0, NULL);

		PopActiveSnapshot();

		portal = CreatePortal("spock", true, true);
		PortalDefineQuery(portal, NULL,
						  cmdstr,
						  commandTag,
						  plantree_list, NULL);
		PortalStart(portal, NULL, 0, InvalidSnapshot);

		receiver = CreateDestReceiver(DestNone);

		(void) PortalRun(portal, FETCH_ALL,
						 isTopLevel,
						 receiver, receiver,
						 NULL);
		(*receiver->rDestroy) (receiver);

		/*
		 * If we are applying queued SQL on subscriber, register newly
		 * created/altered relations explicitly here after execution. Skip
		 * variable SET commands (e.g., SET search_path).
		 */
		if (in_spock_queue_ddl_command &&
			!IsA(command->stmt, VariableSetStmt))
		{
			PlannedStmt *pstmt = linitial_node(PlannedStmt, plantree_list);

			/*
			 * By the time SQL is in the queue it has already been filtered on
			 * origin, so we can just add it to the replication set here. The
			 * statement ran as the current user.
			 */
			add_ddl_to_repset(pstmt->utilityStmt, GetUserId());
		}

		PortalDrop(portal, false);

		CommandCounterIncrement();

		/*
		 * spock.replicate_ddl() has already queued the statement.  Refuse one
		 * aimed at a node-local extension; this runs after the statement so
		 * that a CREATE EXTENSION ... CASCADE can be checked against what it
		 * installed.
		 */
		if (in_spock_replicate_ddl_command)
			spock_refuse_ddl_local_extension(command->stmt);

		/*
		 * Restore the GUC variables we set above.
		 */
		AtEOXact_GUC(true, save_nestlevel);

		/* Restore previous session privileges */
		SetUserIdAndSecContext(save_userid, save_sec_context);

		MemoryContextSwitchTo(oldcontext);
	}

	/* protect against stack resets during CONCURRENTLY processing */
	if (error_context_stack == &errcallback)
		error_context_stack = errcallback.previous;

	debug_query_string = save_debug_query_string;
}

/*
 * Load list of tables currently pending sync.
 *
 * Must be inside transaction.
 */
static void
reread_unsynced_tables(Oid subid)
{
	MemoryContext saved_ctx;
	List	   *unsynced_tables;
	ListCell   *lc;

	/* Cleanup first. */
	list_free_deep(SyncingTables);
	SyncingTables = NIL;

	/* Read new state. */
	unsynced_tables = get_unsynced_tables(subid);
	saved_ctx = MemoryContextSwitchTo(TopMemoryContext);
	foreach(lc, unsynced_tables)
	{
		SpockSyncStatus *sync = palloc(sizeof(SpockSyncStatus));

		memcpy(sync, lfirst(lc), sizeof(SpockSyncStatus));
		SyncingTables = lappend(SyncingTables, sync);
	}

	MemoryContextSwitchTo(saved_ctx);
}

static void
process_syncing_tables(XLogRecPtr end_lsn)
{
	ListCell   *lc;

	Assert(CurrentMemoryContext == MessageContext);
	Assert(!IsTransactionState());

	/* First check if we need to update the cached information. */
	if (MyApplyWorker->sync_pending)
	{
		StartTransactionCommand();
		MyApplyWorker->sync_pending = false;
		reread_unsynced_tables(MyApplyWorker->subid);
		CommitTransactionCommand();
		MemoryContextSwitchTo(MessageContext);
	}

	/* Process currently pending sync tables. */
	if (list_length(SyncingTables) > 0)
	{
		foreach(lc, SyncingTables)
		{
			SpockSyncStatus *sync = (SpockSyncStatus *) lfirst(lc);
			SpockSyncStatus *newsync;

			StartTransactionCommand();
			newsync = get_table_sync_status(MyApplyWorker->subid,
											NameStr(sync->nspname),
											NameStr(sync->relname), true);

			/*
			 * TODO: what to do here? We don't really want to die, but this
			 * can mean many things, for now we just assume table is not
			 * relevant for us anymore and leave fixing to the user.
			 *
			 * The reason why this part happens in transaction is that the
			 * memory allocated for sync info will get automatically cleaned
			 * afterwards.
			 */
			if (!newsync)
			{
				sync->status = SYNC_STATUS_READY;
				sync->statuslsn = InvalidXLogRecPtr;
			}
			else if (newsync->status == SYNC_STATUS_FAILED)
			{
				/*
				 * Failed SYNC operation should be ignored until someone
				 * processes the error and changes the status.
				 */
				sync->status = SYNC_STATUS_FAILED;
				sync->statuslsn = InvalidXLogRecPtr;
			}
			else
				memcpy(sync, newsync, sizeof(SpockSyncStatus));

			CommitTransactionCommand();
			MemoryContextSwitchTo(MessageContext);

			if (sync->status == SYNC_STATUS_SYNCWAIT)
			{
				SpockWorker *worker;

				LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
				worker = spock_sync_find(MyDatabaseId,
										 MyApplyWorker->subid,
										 NameStr(sync->nspname),
										 NameStr(sync->relname));

				/*
				 * TODO: What if the SYNC worker has gone? It may be any
				 * trivial ERROR - memory allocation, or network connection,
				 * for example. We need to restart syncing process from the
				 * scratch.  Until that is done, the loop at the end of this
				 * function starts a new sync worker for the table.  That
				 * worker finds a status other than INIT and marks the table
				 * FAILED, so the table needs a manual resync.
				 */

				if (spock_worker_running(worker) &&
					replorigin_session_origin_lsn >= worker->worker.apply.replay_stop_lsn)
				{
					worker->worker.apply.replay_stop_lsn = replorigin_session_origin_lsn;
					sync->status = SYNC_STATUS_CATCHUP;

					StartTransactionCommand();
					set_table_sync_status(MyApplyWorker->subid,
										  NameStr(sync->nspname),
										  NameStr(sync->relname),
										  sync->status,
										  sync->statuslsn);
					CommitTransactionCommand();
					MemoryContextSwitchTo(MessageContext);

					if (spock_worker_running(worker))
						SetLatch(&worker->proc->procLatch);
					LWLockRelease(SpockCtx->lock);

					if (wait_for_sync_status_change(MyApplyWorker->subid,
													NameStr(sync->nspname),
													NameStr(sync->relname),
													SYNC_STATUS_SYNCDONE,
													&sync->statuslsn))
						sync->status = SYNC_STATUS_SYNCDONE;
					else

						/*
						 * TODO: Here, should be a more sophisticated logic in
						 * case if worker exited on error or status record has
						 * lost.
						 */
						elog(ERROR, "a table synchronisation operation is failed");
				}
				else
					LWLockRelease(SpockCtx->lock);
			}

			if (sync->status == SYNC_STATUS_SYNCDONE &&
				end_lsn >= sync->statuslsn)
			{
				sync->status = SYNC_STATUS_READY;
				sync->statuslsn = end_lsn;

				StartTransactionCommand();
				set_table_sync_status(MyApplyWorker->subid,
									  NameStr(sync->nspname),
									  NameStr(sync->relname),
									  sync->status,
									  sync->statuslsn);
				CommitTransactionCommand();
				MemoryContextSwitchTo(MessageContext);
			}

			/* Ready? Remove it from local cache. */
			if (sync->status == SYNC_STATUS_READY)
			{
				SyncingTables = foreach_delete_current(SyncingTables, lc);
				pfree(sync);
			}
		}
	}

	/*
	 * If there are still pending tables for synchronization, launch the sync
	 * worker.
	 */
	foreach(lc, SyncingTables)
	{
		List	   *workers;
		ListCell   *wlc;
		int			nworkers = 0;
		SpockSyncStatus *sync = (SpockSyncStatus *) lfirst(lc);

		/*
		 * Ignore already synced tables as well as failed ones
		 */
		if (sync->status == SYNC_STATUS_SYNCDONE ||
			sync->status == SYNC_STATUS_READY ||
			sync->status == SYNC_STATUS_FAILED)
			continue;

		LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
		workers = spock_sync_find_all(MyDatabaseId, MyApplyWorker->subid);
		foreach(wlc, workers)
		{
			SpockWorker *worker = (SpockWorker *) lfirst(wlc);

			if (spock_worker_running(worker))
				nworkers++;
		}
		LWLockRelease(SpockCtx->lock);

		if (nworkers < 1)
		{
			start_sync_worker(&sync->nspname, &sync->relname);
			break;
		}
	}

	Assert(CurrentMemoryContext == MessageContext);
}

static void
start_sync_worker(Name nspname, Name relname)
{
	SpockWorker worker;

	/* Start the sync worker. */
	memset(&worker, 0, sizeof(SpockWorker));
	worker.worker_type = SPOCK_WORKER_SYNC;
	worker.dboid = MySpockWorker->dboid;
	worker.worker.apply.subid = MyApplyWorker->subid;
	worker.worker.apply.sync_pending = false;	/* Makes no sense for sync
												 * worker. */

	/* Tell the worker to stop at current position. */
	worker.worker.sync.apply.replay_stop_lsn = replorigin_session_origin_lsn;
	memcpy(&worker.worker.sync.nspname, nspname, sizeof(NameData));
	memcpy(&worker.worker.sync.relname, relname, sizeof(NameData));

	(void) spock_worker_register(&worker);
}

static inline TimeOffset
interval_to_timeoffset(const Interval *interval)
{
	TimeOffset	span;

	span = interval->time;

#ifdef HAVE_INT64_TIMESTAMP
	span += interval->month * INT64CONST(30) * USECS_PER_DAY;
	span += interval->day * INT64CONST(24) * USECS_PER_HOUR;
#else
	span += interval->month * ((double) DAYS_PER_MONTH * SECS_PER_DAY);
	span += interval->day * ((double) HOURS_PER_DAY * SECS_PER_HOUR);
#endif

	return span;
}

void
spock_apply_main(Datum main_arg)
{
	int			slot = DatumGetInt32(main_arg);
	PGconn	   *streamConn;
	RepOriginId originid;
	XLogRecPtr	origin_startpos;
	MemoryContext saved_ctx;
	char	   *repsets;
	char	   *origins;

	/* Setup shmem. */
	spock_worker_attach(slot, SPOCK_WORKER_APPLY);
	Assert(MySpockWorker->worker_type == SPOCK_WORKER_APPLY);
	MyApplyWorker = &MySpockWorker->worker.apply;

	/*
	 * The apply worker is not a regular backend and has no client query
	 * string. Initialize debug_query_string to NULL so that LOG reports do
	 * not print arbitrary memory contents.
	 */
	debug_query_string = NULL;

	/* Setup synchronous commit according to the user's wishes */
	SetConfigOption("synchronous_commit",
					spock_synchronous_commit ? "local" : "off",
					PGC_BACKEND, PGC_S_OVERRIDE);	/* other context? */

	/* Run as replica session replication role. */
	SetConfigOption("session_replication_role", "replica",
					PGC_SUSET, PGC_S_OVERRIDE); /* other context? */

	/*
	 * Disable function body checks during replay. That's necessary because a)
	 * the creator of the function might have had it disabled b) the function
	 * might be search_path dependant and we don't fix the contents of
	 * functions.
	 */
	SetConfigOption("check_function_bodies", "off",
					PGC_INTERNAL, PGC_S_OVERRIDE);

	/* Load the subscription. */
	StartTransactionCommand();
	saved_ctx = MemoryContextSwitchTo(TopMemoryContext);
	MySubscription = get_subscription(MyApplyWorker->subid);
	MemoryContextSwitchTo(saved_ctx);

	CommitTransactionCommand();

	elog(DEBUG1, "SPOCK %s: starting apply worker", MySubscription->name);

	/* Set apply delay if any. */
	if (MySubscription->apply_delay)
		apply_delay =
			interval_to_timeoffset(MySubscription->apply_delay) / 1000;

	/* If the subscription isn't initialized yet, initialize it. */
	spock_sync_subscription(MySubscription);

	elog(DEBUG1, "SPOCK %s: connecting to provider %s, dsn %s",
		 MySubscription->name,
		 MySubscription->origin->name, MySubscription->origin_if->dsn);

	/*
	 * Cache the queue relation id. TODO: invalidation
	 */
	StartTransactionCommand();
	QueueRelid = get_queue_table_oid();

	originid = replorigin_by_name(MySubscription->slot_name, false);
	elog(DEBUG2, "SPOCK %s: setting up replication origin %s (oid %u)",
		 MySubscription->name,
		 MySubscription->slot_name, originid);
	replorigin_session_setup(originid);
	replorigin_session_origin = originid;
	spock_session_origin_id = originid;
	origin_startpos = replorigin_session_get_progress(false);

	spock_init_progress_state(origin_startpos);

	/* Start the replication. */
	streamConn = spock_connect_replica(MySubscription->origin_if->dsn,
									   MySubscription->slot_name, NULL);

	repsets = stringlist_to_identifierstr(MySubscription->replication_sets);
	origins = stringlist_to_identifierstr(MySubscription->forward_origins);

	/*
	 * IDENTIFY_SYSTEM sets up some internal state on walsender so call it
	 * even if we don't (yet) want to use any of the results.
	 */
	spock_identify_system(streamConn, NULL, NULL, NULL, NULL);

	spock_start_replication(streamConn, MySubscription->slot_name,
							origin_startpos, origins, repsets, NULL,
							MySubscription->force_text_transfer);
	pfree(repsets);

	/*
	 * Ask the publisher to immediately send a keepalive carrying its current
	 * sentPtr so we can refresh remote_insert_lsn/received_lsn in shmem
	 * without waiting for wal_sender_timeout/2.
	 */
	request_initial_status_update(streamConn, origin_startpos);

	CommitTransactionCommand();

	/*
	 * Do an initial leak check with reporting off; we don't want to see these
	 * results, just the later output from ADDED leak checks.
	 */
	VALGRIND_DISABLE_ERROR_REPORTING;
	VALGRIND_DO_LEAK_CHECK;
	VALGRIND_ENABLE_ERROR_REPORTING;

	/* Initialize the wait queue for replicated LSNs */
	dlist_init(&sync_replica_lsn);

	/* Commits applied by a previous worker may still be unflushed on standby */
	queue_startup_sync_hold(origin_startpos);

	apply_work(streamConn);

	PQfinish(streamConn);

	/* We should only get here if we received sigTERM */
	proc_exit(0);
}


/* Create a new apply replay queue entry in ApplyReplayContext */
static ApplyReplayEntry *
apply_replay_entry_create(int bufsize, char *buf)
{
	MemoryContext oldcontext;
	ApplyReplayEntry *entry;

	Assert(bufsize > 0);
	Assert(buf != NULL);

	oldcontext = MemoryContextSwitchTo(ApplyReplayContext);

	entry = (ApplyReplayEntry *) palloc(sizeof(ApplyReplayEntry));
	entry->copydata.len = bufsize;
	entry->copydata.maxlen = bufsize;
	entry->copydata.cursor = 0;
	entry->copydata.data = buf;
	entry->from_pq = true;
	entry->next = NULL;

	MemoryContextSwitchTo(oldcontext);

	return entry;
}

/*
 * Free one replay entry and its data buffer.
 *
 * Used for spilled entries whose structs live outside ApplyReplayContext
 * and therefore are not cleaned up by MemoryContextReset.  The data buffer
 * is freed with PQfreemem (libpq-allocated) or pfree (read from spill file).
 */
static void
apply_replay_entry_free(ApplyReplayEntry * entry)
{
	if (entry->from_pq)
		PQfreemem(entry->copydata.data);	/* libpq-allocated */
	else
		pfree(entry->copydata.data);	/* palloc'd from spill read */
	pfree(entry);
}

/*
 * Write one replay entry to the spill file.
 * Format: [int32 length][data bytes]
 */
static void
apply_replay_spill_write_entry(int len, char *data)
{
	Assert(apply_replay_spill_file != NULL);
	Assert(len > 0);
	Assert(data != NULL);

	/*
	 * Increment the count before writing so that a partial or failed write
	 * (ERROR from BufFileWrite) leaves the count higher than the number of
	 * complete records on disk.  During replay,
	 * apply_replay_spill_read_entry() will attempt to read this record, hit
	 * EOF or a short read, and raise ERROR — which triggers a clean worker
	 * restart via the outer PG_CATCH.
	 */
	apply_replay_spill_count++;
	BufFileWrite(apply_replay_spill_file, &len, sizeof(int));
	BufFileWrite(apply_replay_spill_file, data, len);
}

/*
 * Read one replay entry from the spill file.
 *
 * Returns a newly palloc'd ApplyReplayEntry.  Allocated in TopMemoryContext
 * so it survives MemoryContextReset(ApplyReplayContext); on error during
 * replay the apply worker restarts and cleans up all memory.
 */
static ApplyReplayEntry *
apply_replay_spill_read_entry(void)
{
	int			len;
	size_t		nread;
	char	   *data;
	ApplyReplayEntry *entry;
	MemoryContext oldcontext;

	Assert(MyApplyWorker->use_try_block && apply_replay_spill_file != NULL);

	nread = BufFileRead(apply_replay_spill_file, &len, sizeof(int));
	if (nread != sizeof(int) || len <= 0 || len >= (int) MaxAllocSize)
	{
		/*
		 * Corrupt data on disk.  Raise ERROR to force worker restart or
		 * subscription disablement.  The spill file is no longer a trusted
		 * source of data.
		 */
		elog(ERROR, "SPOCK %s: corrupt replay spill file: "
			 "read %zu bytes, record length %d",
			 MySubscription->name, nread, len);
	}

	/*
	 * Allocate in long-living memory context so the entry survives cleanup of
	 * the in-memory replay queue.
	 */
	oldcontext = MemoryContextSwitchTo(TopMemoryContext);

	data = palloc(len + 1);
	nread = BufFileRead(apply_replay_spill_file, data, len);
	if (nread != len)
		elog(ERROR, "SPOCK %s: corrupt replay spill file: "
			 "read %zu bytes, record length %d",
			 MySubscription->name, nread, len);
	data[len] = '\0';

	entry = (ApplyReplayEntry *) palloc(sizeof(ApplyReplayEntry));
	entry->copydata.len = len;
	entry->copydata.maxlen = len + 1;
	entry->copydata.cursor = 0;
	entry->copydata.data = data;
	entry->from_pq = false;
	entry->next = NULL;

	MemoryContextSwitchTo(oldcontext);

	apply_replay_spill_read++;
	return entry;
}

/*
 * Free all messages queued in memory and reset replay context.
 *
 * In-memory entries may hold data buffers allocated by libpq (indicated by
 * from_pq = true).  Those must be freed with PQfreemem before the
 * ApplyReplayContext is reset, because MemoryContextReset only releases
 * palloc'd memory.
 */
static void
apply_replay_queue_reset(void)
{
	ApplyReplayEntry *entry;

	/* Free libpq-allocated data buffers and in-memory queue itself */
	for (entry = apply_replay_head; entry != NULL; entry = entry->next)
	{
		Assert(entry->from_pq);
		PQfreemem(entry->copydata.data);
	}
	apply_replay_head = NULL;
	apply_replay_tail = NULL;
	apply_replay_next = NULL;
	apply_replay_bytes = 0;
	apply_replay_mode = false;

	/* Close and delete the spill file if it exists */
	if (apply_replay_spill_file != NULL)
	{
		BufFileClose(apply_replay_spill_file);
		apply_replay_spill_file = NULL;
	}
	apply_replay_spilling = false;
	apply_replay_spill_count = 0;
	apply_replay_spill_read = 0;

	MemoryContextReset(ApplyReplayContext);
}

/*
 * Return the next entry from the replay queue.
 *
 * Drains the in-memory linked list first, then reads from the spill file.
 * When all entries are exhausted, replay mode is turned off and NULL is
 * returned.  The caller is responsible for freeing spilled entries; in-memory
 * entries are freed by apply_replay_queue_reset via MemoryContextReset.
 */
static ApplyReplayEntry *
apply_replay_queue_next_entry(void)
{
	Assert(apply_replay_mode);
	Assert(MyApplyWorker->use_try_block);

	if (apply_replay_next != NULL)
	{
		ApplyReplayEntry *entry = apply_replay_next;

		apply_replay_next = apply_replay_next->next;

		/* XXX: keep DEBUG1 logging until spill-to-disk code is proven stable */
		elog(DEBUG1, "SPOCK: replay queue next entry from memory: len=%d",
			 entry->copydata.len);
		return entry;
	}
	else if (apply_replay_spilling &&
			 apply_replay_spill_read < apply_replay_spill_count)
	{
		ApplyReplayEntry *entry = apply_replay_spill_read_entry();

		/* XXX: keep DEBUG1 logging until spill-to-disk code is proven stable */
		if (xact_action_counter % 100 == 0)
			elog(DEBUG1, "SPOCK: replay queue next entry from disk: "
				 "len=%d, read=%d of %d",
				 entry->copydata.len, apply_replay_spill_read,
				 apply_replay_spill_count);
		Assert(entry != NULL);
		return entry;
	}
	else
	{
		/*
		 * Replay queue exhausted — switch back to stream reading. The
		 * remaining cleanup (spill file, PQfreemem of in-memory entries,
		 * MemoryContextReset) is deferred to apply_replay_queue_reset called
		 * from handle_commit.
		 */
		apply_replay_mode = false;
		return NULL;
	}
}

/*
 * Append an entry to the replay queue.
 *
 * If spock_replay_queue_size is configured and the in-memory limit is
 * exceeded, spill subsequent entries to a temporary file on disk.
 *
 * When spilled, the original entry (in ApplyReplayContext) is freed and
 * replaced by a copy in TopMemoryContext that survives
 * MemoryContextReset(ApplyReplayContext) in handle_commit.  The updated
 * entry and msg pointers are written back through entry_p and msg_p.
 *
 * Returns true if the caller must free the entry after processing
 * (i.e. it lives in TopMemoryContext), false if it will be cleaned up
 * automatically by MemoryContextReset(ApplyReplayContext).
 */
static bool
apply_replay_queue_append_entry(ApplyReplayEntry * *entry_p, StringInfo *msg_p)
{
	ApplyReplayEntry *entry = *entry_p;
	StringInfo	msg = *msg_p;
	MemoryContext oldctx;

	Assert(entry != NULL);
	Assert(msg != NULL);

	/* Activate spilling once the in-memory limit is exceeded */
	if (!apply_replay_spilling && spock_replay_queue_size > 0 &&
		apply_replay_bytes + msg->len > spock_replay_queue_size * 1024L * 1024L)
	{
		/*
		 * Allocate the BufFile in TopMemoryContext so it survives across
		 * transaction boundaries, as required by
		 * BufFileCreateTemp(interXact=true).
		 */
		oldctx = MemoryContextSwitchTo(TopMemoryContext);
		apply_replay_spill_file = BufFileCreateTemp(true);
		MemoryContextSwitchTo(oldctx);
		apply_replay_spilling = true;

		/* XXX: keep DEBUG1 logging until spill-to-disk code is proven stable */
		elog(DEBUG1,
			 "SPOCK %s: replay queue spill activated: "
			 "in-memory " UINT64_FORMAT " bytes exceeds %d MB limit",
			 MySubscription->name, apply_replay_bytes,
			 spock_replay_queue_size);

		/* Don't need it anymore */
		apply_replay_bytes = 0;
	}

	if (apply_replay_spilling)
	{
		ApplyReplayEntry *mc_entry;

		apply_replay_spill_write_entry(msg->len, msg->data);

		/*
		 * Move the entry struct from ApplyReplayContext to TopMemoryContext.
		 * handle_commit calls apply_replay_queue_reset which does
		 * MemoryContextReset(ApplyReplayContext).  Spilled entries are not in
		 * the in-memory linked list and must survive until the caller frees
		 * them explicitly after replication_handler returns.
		 */
		oldctx = MemoryContextSwitchTo(TopMemoryContext);
		mc_entry = (ApplyReplayEntry *) palloc(sizeof(ApplyReplayEntry));
		/* palloc and memcpy use the same sizeof — no overflow possible. */
		memcpy(mc_entry, entry, sizeof(ApplyReplayEntry));	/* nosemgrep */
		MemoryContextSwitchTo(oldctx);

		pfree(entry);
		*entry_p = mc_entry;
		*msg_p = &mc_entry->copydata;
		return true;			/* caller must free */
	}
	else
	{
		Assert(apply_replay_spill_file == NULL &&
			   apply_replay_spill_count == 0 &&
			   apply_replay_spill_read == 0);

		/* Keep in memory */
		apply_replay_bytes += msg->len;

		if (apply_replay_head == NULL)
			apply_replay_head = apply_replay_tail = entry;
		else
		{
			apply_replay_tail->next = entry;
			apply_replay_tail = entry;
		}

		/* XXX: keep DEBUG1 logging until spill-to-disk code is proven stable */
		if (xact_action_counter % 100 == 0)
			elog(DEBUG1, "SPOCK %s: replay queue keep in-memory entry %u: ",
				 MySubscription->name, xact_action_counter);

		return false;			/* freed by MemoryContextReset */
	}
}

/*
 * Begin replay of the queued entries after an exception.
 *
 * Positions the replay cursor at the head of the in-memory list and, if
 * entries were spilled to disk, seeks the spill file back to the start.
 */
static void
apply_replay_queue_start_replay(void)
{
	Assert(apply_replay_next == NULL && !apply_replay_mode);

	apply_replay_next = apply_replay_head;
	apply_replay_mode = true;

	/* Seek spill file to the beginning for re-read */
	if (apply_replay_spilling)
	{
		Assert(apply_replay_spill_file != NULL);
		if (BufFileSeek(apply_replay_spill_file, 0, 0, SEEK_SET) != 0)
			elog(ERROR, "SPOCK %s: could not seek replay spill file to start",
				 MySubscription->name);
		apply_replay_spill_read = 0;
	}

	/* XXX: keep DEBUG1 logging until spill-to-disk code is proven stable */
	elog(DEBUG1, "SPOCK: replay queue start: in-memory entries=%s, "
		 "spill file=%s (spill_count=%d)",
		 apply_replay_next != NULL ? "yes" : "none",
		 apply_replay_spilling ? "active" : "none",
		 apply_replay_spill_count);
}

/*
 * Advance the replication origin for forwarded transactions.
 *
 * forwarded_local_origin_id was resolved fresh for this transaction in
 * handle_origin(). If no matching subscription exists, no advance is
 * needed. remote_origin_lsn is in the peer's WAL space; local_lsn is this
 * node's commit position, or InvalidXLogRecPtr for an empty transaction.
 * Never use the provider's end_lsn as the local value, as that breaks
 * recovery ordering.
 *
 * wal_log=true makes the resume position durable. Because the advance is
 * logged separately after the data commit, a crash may lose the latest
 * advance and cause one transaction to be replayed, preserving at-least-once
 * semantics. last_update_wins handles the duplicate; delta-apply idempotency
 * is tracked separately.
 */
static void
maybe_advance_forwarded_origin(XLogRecPtr local_lsn, bool xact_had_exception)
{
	if (xact_had_exception ||
		remote_origin_id == InvalidRepOriginId ||
		remote_origin_id == (RepOriginId) MySubscription->origin->id ||
		remote_origin_name == NULL ||
		forwarded_local_origin_id == InvalidRepOriginId)
		return;

	elog(DEBUG2, "SPOCK %s: advancing forwarded origin (oid %u) "
		 "remote_lsn %X/%X local_lsn %X/%X",
		 MySubscription->name,
		 forwarded_local_origin_id,
		 (uint32) (remote_origin_lsn >> 32), (uint32) remote_origin_lsn,
		 (uint32) (local_lsn >> 32), (uint32) local_lsn);

	replorigin_advance(forwarded_local_origin_id, remote_origin_lsn,
					   local_lsn, false, true);
}
