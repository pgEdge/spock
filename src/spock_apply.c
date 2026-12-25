/*-------------------------------------------------------------------------
 *
 * spock_apply.c
 * 		spock apply logic
 *
 * Copyright (c) 2022-2024, pgEdge, Inc.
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
#include "catalog/catalog.h"

#include "commands/async.h"
#include "commands/dbcommands.h"
#include "commands/sequence.h"
#include "commands/tablecmds.h"

#include "executor/executor.h"

#include "libpq/pqformat.h"

#include "mb/pg_wchar.h"

#include "nodes/makefuncs.h"
#include "nodes/parsenodes.h"

#include "optimizer/planner.h"

#ifdef XCP
#include "pgxc/pgxcnode.h"
#endif

#include "postmaster/interrupt.h"
#include "access/xloginsert.h"
#include "replication/origin.h"
#include "replication/reorderbuffer.h"
#include "replication/walsender.h"

#include "rewrite/rewriteHandler.h"

#include "storage/ipc.h"
#include "storage/lmgr.h"
#include "storage/proc.h"

#include "tcop/pquery.h"
#include "tcop/utility.h"

#include "utils/builtins.h"

#if PG_VERSION_NUM < 150000
#include "utils/int8.h"
#else
#include "utils/builtins.h"
#endif

#include "utils/acl.h"
#include "utils/fmgroids.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/pg_lsn.h"
#include "utils/snapmgr.h"
/* PG19 no longer pulls wait_event.h in via pgstat.h; include it explicitly */
#include "utils/wait_event.h"
#include "replication/slot.h"
#include "replication/syncrep.h"
#include "replication/walsender_private.h"

#include "spock_common.h"
#include "spock_conflict.h"
#include "spock_executor.h"
#include "spock_node.h"
#include "spock_queue.h"
#include "spock_relcache.h"
#include "spock_repset.h"
#include "spock_rpc.h"
#include "spock_sync.h"
#include "spock_worker.h"
#include "spock_apply.h"
#include "spock_apply_heap.h"
#include "spock_apply_spi.h"
#include "spock_exception_handler.h"
#include "spock_common.h"
#include "spock_readonly.h"
#include "spock.h"

#include "spock_compat.h"

#if PG_VERSION_NUM >= 170000
#include "utils/injection_point.h"
#endif

/* Test hook; compiles to nothing unless the server has injection points. */
#if PG_VERSION_NUM >= 180000
#define SPOCK_INJECTION_POINT(name) INJECTION_POINT(name, NULL)
#elif PG_VERSION_NUM >= 170000
#define SPOCK_INJECTION_POINT(name) INJECTION_POINT(name)
#else
#define SPOCK_INJECTION_POINT(name) ((void) 0)
#endif

#define CATALOG_PROGRESS			"progress"
#define CATALOG_PROGRESS_PKEY		"progress_pkey"

typedef struct ProgressTuple
{
	Oid			node_id;
	Oid			remote_node_id;
	TimestampTz	remote_commit_ts;
	XLogRecPtr	remote_lsn;
	XLogRecPtr	remote_insert_lsn;
	TimestampTz	last_updated_ts;
	bool		updated_by_decode;
} ProgressTuple;

#define Natts_progress			7
#define Anum_target_node_id		1
#define Anum_remote_node_id		2
#define Anum_remote_commit_ts	3
#define Anum_remote_lsn			4
#define Anum_remote_insert_lsn	5
#define Anum_last_updated_ts	6
#define Anum_updated_by_decode	7


PGDLLEXPORT void spock_apply_main(Datum main_arg);

#if PG_VERSION_NUM >= 150000
static shmem_request_hook_type prev_shmem_request_hook = NULL;
#endif
static shmem_startup_hook_type prev_shmem_startup_hook = NULL;

static void spock_apply_group_shmem_request(void);
static void spock_apply_group_shmem_startup(void);
static Size spock_apply_group_shmem_size(int napply_groups);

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
static TimeOffset apply_delay = 0;
static TimestampTz required_commit_ts = 0;

/* Deferred spock.progress catalog write state */
static bool        progress_dirty = false;
static bool        progress_updated_by_decode = false;
static TimestampTz progress_last_flush_ts = 0;

static Oid	QueueRelid = InvalidOid;

static List *SyncingTables = NIL;

SpockApplyWorker *MyApplyWorker = NULL;
SpockSubscription *MySubscription = NULL;
int			my_exception_log_index = -1;

static PGconn *applyconn = NULL;

typedef struct ApplyReplayEntryData ApplyReplayEntry;
struct ApplyReplayEntryData
{
	StringInfoData		copydata;
	ApplyReplayEntry   *next;
};
static MemoryContext		ApplyReplayContext = NULL;
static ApplyReplayEntry	   *apply_replay_head = NULL;
static ApplyReplayEntry	   *apply_replay_tail = NULL;
static ApplyReplayEntry	   *apply_replay_next = NULL;
static uint64				apply_replay_bytes = 0;
static bool					apply_replay_overflow = false;

typedef struct SpockApplyFunctions
{
	spock_apply_begin_fn on_begin;
	spock_apply_commit_fn on_commit;
	spock_apply_insert_fn do_insert;
	spock_apply_update_fn do_update;
	spock_apply_delete_fn do_delete;
	spock_apply_can_mi_fn can_multi_insert;
	spock_apply_mi_add_tuple_fn multi_insert_add_tuple;
	spock_apply_mi_finish_fn multi_insert_finish;
} SpockApplyFunctions;

static SpockApplyFunctions apply_api =
{
	.on_begin = spock_apply_heap_begin,
	.on_commit = spock_apply_heap_commit,
	.do_insert = spock_apply_heap_insert,
	.do_update = spock_apply_heap_update,
	.do_delete = spock_apply_heap_delete,
	.can_multi_insert = spock_apply_heap_can_mi,
	.multi_insert_add_tuple = spock_apply_heap_mi_add_tuple,
	.multi_insert_finish = spock_apply_heap_mi_finish
};

/* Number of tuples inserted after which we switch to multi-insert. */
#define MIN_MULTI_INSERT_TUPLES 5
static SpockRelation *last_insert_rel = NULL;
static int	last_insert_rel_cnt = 0;
static bool use_multi_insert = false;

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

typedef struct SPKFlushPosition
{
	dlist_node	node;
	XLogRecPtr	local_end;
	XLogRecPtr	remote_end;
} SPKFlushPosition;

static dlist_head	lsn_mapping = DLIST_STATIC_INIT(lsn_mapping);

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
 * When a local physical synchronous standby is configured (see
 * sync_standby_configured()), we cannot report a remote commit LSN back to
 * the publisher until the corresponding local commit has been flushed on that
 * sync standby -- otherwise the publisher could advance its slot past changes
 * that a fail-over of THIS node has not yet preserved.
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
	XLogRecPtr	remote_recvpos;		/* feedback: publisher write LSN */
	XLogRecPtr	remote_flushpos;	/* feedback: publisher flush LSN */
	XLogRecPtr	remote_writepos;	/* feedback: publisher apply LSN */
} RemoteSyncPosition;

/*
 * Queue of structure RemoteSyncPosition to Save the LSN in
 * case of Synchronous replica is attached
 */
static dlist_head sync_replica_lsn = DLIST_STATIC_INIT(sync_replica_lsn);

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
 * Does synchronous_standby_names name a physical standby?
 *
 * Holds protect a failover of this node to its physical standby.  When only
 * subscribers of this node are named there is none, and two nodes that name
 * each other's subscription would wait for each other's feedback forever.  A
 * physical standby that is down still counts, and so does a wildcard, which
 * can match one.
 */
static bool
sync_standby_configured(void)
{
	const char *member;
	int			i;

	if (!(WalSndCtl->sync_standbys_status & SYNC_STANDBY_DEFINED))
		return false;

	/*
	 * This process may not have loaded the setting that the checkpointer
	 * has.  Keep the holds until it does.
	 */
	if (SyncRepConfig == NULL)
		return true;

	/* member_names holds nmembers null-terminated names back to back */
	member = SyncRepConfig->member_names;
	for (i = 0; i < SyncRepConfig->nmembers; i++)
	{
		if (strcmp(member, "*") == 0 || !is_logical_slot_name(member))
			return true;
		member += strlen(member) + 1;
	}

	return false;
}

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

/*
 * Whereas MessageContext is used for the duration of a transaction,
 * ApplyOperationContext can be used for individual operations
 */
static MemoryContext ApplyOperationContext = NULL;

/* Functions for skipping changes */
static void maybe_start_skipping_changes(XLogRecPtr finish_lsn);
static void stop_skipping_changes(void);
static void clear_subscription_skip_lsn(XLogRecPtr finish_lsn);

static void multi_insert_finish(void);

static void handle_queued_message(HeapTuple msgtup, bool tx_just_started);
static void handle_startup_param(const char *key, const char *value);
static bool parse_bool_param(const char *key, const char *value);
static void process_syncing_tables(XLogRecPtr end_lsn);
static void start_sync_worker(Name nspname, Name relname);
static void spock_apply_worker_shmem_exit(int code, Datum arg);
static void spock_apply_worker_on_exit(int code, Datum arg);
static void spock_apply_worker_attach(void);
static void spock_apply_worker_detach(void);

static bool should_log_exception(bool failed);
static void clear_transient_exception_state(const char *reason);
static char *errmsg_with_sqlstate(ErrorData *edata);
static void prepare_transient_error_retry(ErrorData *edata, const char *what);

static void set_apply_group_entry(Oid dbid, RepOriginId replorigin);

static void update_progress_entry(Oid target_node_id,
								Oid remote_node_id,
								TimestampTz remote_commit_ts,
								XLogRecPtr remote_lsn,
								XLogRecPtr remote_insert_lsn,
								TimestampTz last_updated_ts,
								bool updated_by_decode);
static void check_and_update_progress(XLogRecPtr last_received_lsn,
								TimestampTz timestamp);
static void flush_progress_if_needed(bool force);

static ApplyReplayEntry *apply_replay_entry_create(int r, char *buf);
static void apply_replay_entry_free(ApplyReplayEntry *entry);
static void apply_replay_queue_reset(void);
static void maybe_send_feedback(PGconn *applyconn, XLogRecPtr lsn_to_send,
								TimestampTz *last_receive_timestamp);
static void append_feedback_position(XLogRecPtr local_commit_lsn,
									 XLogRecPtr remote_commit_lsn);
static void get_feedback_position(XLogRecPtr *recvpos, XLogRecPtr *writepos,
								  XLogRecPtr *flushpos, XLogRecPtr *max_recvpos);


/*
 * Install hooks to request shared resources for apply workers
 */
void
spock_apply_group_shmem_init(void)
{
#if PG_VERSION_NUM < 150000
	spock_apply_group_shmem_request();
#else
	prev_shmem_request_hook = shmem_request_hook;
	shmem_request_hook = spock_apply_group_shmem_request;
#endif
	prev_shmem_startup_hook = shmem_startup_hook;
	shmem_startup_hook = spock_apply_group_shmem_startup;
}

/*
 * Reserve additional shared resources for db-origin management
 */
static void
spock_apply_group_shmem_request(void)
{
	int		napply_groups;

#if PG_VERSION_NUM >= 150000
	if (prev_shmem_request_hook != NULL)
		prev_shmem_request_hook();
#endif

	/*
	 * This is cludge for Windows (Postgres des not define the GUC variable
	 * as PGDDLIMPORT)
	 */
	napply_groups = atoi(GetConfigOptionByName("max_worker_processes", NULL,
										  false));

	/*
	 * Request enough shared memory for napply_groups (dbid and origin id)
	 */
	RequestAddinShmemSpace(spock_apply_group_shmem_size(napply_groups));

	/*
	 * Request the LWlocks needed
	 */
	RequestNamedLWLockTranche("spock_apply_groups", napply_groups + 1);
}

/*
 * Calculate the shared memory needed for db-origin management
 */
static Size
spock_apply_group_shmem_size(int napply_groups)
{
	return(napply_groups * sizeof(SpockApplyGroupData));
}

/*
 * Initialize shared resources for db-origin management
 */
static void
spock_apply_group_shmem_startup(void)
{
	bool					found;
	int						napply_groups;
	SpockApplyGroupData	   *apply_groups;

	if (prev_shmem_startup_hook != NULL)
		prev_shmem_startup_hook();

	/*
	 * This is kludge for Windows (Postgres does not define the GUC variable
	 * as PGDLLIMPORT)
	 */
	napply_groups = atoi(GetConfigOptionByName("max_worker_processes", NULL,
										  false));

	/* Get the shared resources */
	LWLockAcquire(AddinShmemInitLock, LW_EXCLUSIVE);

	apply_groups = ShmemInitStruct("spock_apply_groups",
								 spock_apply_group_shmem_size(napply_groups),
								 &found);
	if (!found)
	{
		int i;

		SpockCtx->apply_group_master_lock = &((GetNamedLWLockTranche("spock_apply_groups")[0]).lock);

		memset(apply_groups, 0, spock_apply_group_shmem_size(napply_groups));

		/* Let's initialize all attributes */
		for (i = 0; i < napply_groups; i++)
		{
			pg_atomic_init_u32(&(apply_groups[i].nattached), 0);

			ConditionVariableInit(&apply_groups[i].prev_processed_cv);
		}
	}

	SpockCtx->napply_groups = napply_groups;
	SpockCtx->apply_groups = apply_groups;

	LWLockRelease(AddinShmemInitLock);
}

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
		 * If our immediate predecessor has been processed, then break
		 * this loop and process this transaction. Otherwise, wait for
		 * the predecessor to commit.
		 */
		if (MyApplyWorker->apply_group->prev_remote_ts == required_commit_ts ||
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
						MyApplyWorker->apply_group->prev_remote_ts,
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
 * Creates an new entry if none exists, otherwise returns the existing one.
 */
static void
set_apply_group_entry(Oid dbid, RepOriginId replorigin)
{
	int index = 0;
	bool found = false;
	bool missing = false;
	TimestampTz remote_commit_ts = 0;
	XLogRecPtr	remote_lsn;
	XLogRecPtr	remote_insert_lsn;
	MemoryContext oldctx;

	Assert(LWLockHeldByMeInMode(SpockCtx->apply_group_master_lock, LW_EXCLUSIVE));

	/* Entry is already set. Simply return. */
	if (MyApplyWorker->apply_group)
		return;

	/* Let's see if we can find one our entry in shared memory */
	get_apply_group_entry(dbid, replorigin, &index, &found);

	if (found)
	{
		MyApplyWorker->apply_group = &SpockCtx->apply_groups[index];
		return;
	}

	/*
	 * We didn't find the entry. So, let's create one. Let's find the
	 * first free entry.
	 */
	get_apply_group_entry(InvalidOid, InvalidRepOriginId, &index, &found);

	/* If we can't find a free entry in the array, throw an error */
	if (!found)
		elog(ERROR, "SPOCK: no free entries available for apply "
					"group data in shared memory.");

	/*
	 * Let's find the entry in the catalog table. No need to create
	 * one here. That should be done once we commit the transaction.
	 */
	oldctx = CurrentMemoryContext;

	StartTransactionCommand();
	remote_commit_ts = get_progress_entry_ts(
							MySubscription->target->id,
							MySubscription->origin->id,
							&remote_lsn,
							&remote_insert_lsn,
							&missing);

	/*
	 * Ensure that if there is no entry in the catalog table,
	 * we set the ts to zero.
	 */
	if (missing)
	{
		elog(ERROR, "SPOCK %s: unable to find entry for target"
					" origin %u and remote origin %u",
					MySubscription->name,
					MySubscription->target->id,
					MySubscription->origin->id);
	}

	CommitTransactionCommand();
	MemoryContextSwitchTo(oldctx);

	/* Set the values in shared memory for this dbid-origin */
	MyApplyWorker->apply_group = &SpockCtx->apply_groups[index];

	MyApplyWorker->apply_group->dbid = dbid;
	MyApplyWorker->apply_group->replorigin = MySubscription->origin->id;
	MyApplyWorker->apply_group->prev_remote_ts = remote_commit_ts;
	MyApplyWorker->apply_group->remote_lsn = remote_lsn;
	MyApplyWorker->apply_group->remote_insert_lsn = remote_insert_lsn;
}

/*
 * Searches for a given pair of dbid and origin id in the share memory.
 * If the entry is found, foundPtr is set to true, and the indexPtr is set
 * to the index in the array. If not found, foundPtr is set to false and
 * indexPtr is unchanged.
 *
 * The caller must hold "apply_group_master_lock" lock in the desired mode.
 *
 * If dbid is InvalidOid, it is expected that we want to find the first
 * empty entry. In that case, we we can either look for:
 *	- dbid is InvalidOid and target_origin_id is InvalidRepOriginId
 *  OR
 *  - dbid is InvalidOid, nattached is zero.
 *
 * This strategy attempts to reclaim no-longer-in-use entries.
 */
void
get_apply_group_entry(Oid dbid, RepOriginId replorigin, int *indexPtr, bool *foundPtr)
{
	int i;

	Assert(LWLockHeldByMe(SpockCtx->apply_group_master_lock));

	for (i = 0; i < SpockCtx->napply_groups; i++)
	{
		/*
		 * Check for our entry, or in case dbid is InvalidOid, we want to
		 * find an empty position. In that case, the caller has an
		 * exclusive lock, so it's safe to pick one with zero nattached workers.
		 */
		if ((SpockCtx->apply_groups[i].dbid == dbid &&
		     SpockCtx->apply_groups[i].replorigin == replorigin) ||
			 (dbid == InvalidOid &&
			  pg_atomic_read_u32(&SpockCtx->apply_groups[i].nattached) == 0))
		{
			*foundPtr = true;
			*indexPtr = i;

			return;
		}
	}

	*foundPtr = false;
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
	 * restart_delay_on_exception (default 0) that handle_begin() installs, so a
	 * condition that never clears does not spin the worker.
	 */
	MySpockWorker->restart_delay = restart_delay_default;

	elog(LOG, "SPOCK %s: %s, will restart and retry: %s",
		 MySubscription->name, what, errmsg_with_sqlstate(edata));
}

/*
 * Check if given relation is in process of being synchronized.
 *
 * TODO: performance
 */
static bool
should_apply_changes_for_rel(const char *nspname, const char *relname)
{
	if (list_length(SyncingTables) > 0)
	{
		ListCell   *lc;

		foreach(lc, SyncingTables)
		{
			SpockSyncStatus *sync = (SpockSyncStatus *) lfirst(lc);

			if (namestrcmp(&sync->nspname, nspname) == 0 &&
				namestrcmp(&sync->relname, relname) == 0 &&
				(sync->status != SYNC_STATUS_READY &&
				 !(sync->status == SYNC_STATUS_SYNCDONE &&
				   sync->statuslsn <= replorigin_session_origin_lsn)))
				return false;
		}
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
	uint32		pause;

	while ((pause = pg_atomic_read_u32(&SpockCtx->pause_apply)) & 1)
	{
		bool		timed_out = false;

		MyApplyWorker->paused = true;
		ConditionVariablePrepareToSleep(&SpockCtx->pause_cv);
		while (pg_atomic_read_u32(&SpockCtx->pause_apply) == pause)
		{
			if (ConditionVariableTimedSleep(&SpockCtx->pause_cv,
											spock_pause_timeout * 1000L,
											WAIT_EVENT_LOGICAL_APPLY_MAIN))
			{
				elog(WARNING, "SPOCK: apply worker pause timed out after %ds, resuming",
					 spock_pause_timeout);
				spock_end_apply_pause(pause);
				timed_out = true;
				break;
			}
		}
		ConditionVariableCancelSleep();

		/* This ends the pause for every worker, so wake the others too. */
		if (timed_out)
			ConditionVariableBroadcast(&SpockCtx->pause_cv);
		MyApplyWorker->paused = false;

		/*
		 * A new pause can have started before the line above and counted this
		 * worker as paused, so check the flag again before going on.
		 */
		pg_memory_barrier();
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
		apply_api.on_begin();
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
	char	   *slot_name;

	/*
	 * To get here we must have connected successfully and the
	 * replication stream is delivering the first transaction.
	 * At this point we switch to restart_delay_on_exception
	 * assuming that we are just replicating a transaction without
	 * exception handling.
	 */
	MySpockWorker->restart_delay = restart_delay_on_exception;

	xact_action_counter = 1;
	xact_had_exception = false;
	errcallback_arg.action_name = "BEGIN";

	spock_read_begin(s, &commit_lsn, &commit_time, &remote_xid);
	maybe_start_skipping_changes(commit_lsn);

	replorigin_session_origin_timestamp = commit_time;
	replorigin_session_origin_lsn = commit_lsn;
	remote_origin_id = InvalidRepOriginId;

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

		for (int i = 0; i < SpockCtx->total_workers; i++)
		{
			exception_log = &exception_log_ptr[i];

			if (exception_log->dboid == MyDatabaseId &&
				namestrcmp(&exception_log->slot_name,
						   MySubscription->name) == 0)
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

		if (!slot_found)
		{
			int free_slot_index = -1;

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
				slot_name = NameStr(exception_log->slot_name);

				if (exception_log->dboid == MyDatabaseId &&
					namestrcmp(&exception_log->slot_name,
							   MySubscription->name) == 0)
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

				if (free_slot_index < 0 && strlen(slot_name) == 0)
				{
					free_slot_index = i;
				}
			}

			/* We didn't find a slot, but we have a valid index. */
			if (!slot_found)
			{
				/*
				 * Only an error if we need a new entry: another worker may
				 * have taken our name since the unlocked search, and the loop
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
							 errmsg("SPOCK %s: unable to find an empty exception log slot.",
									MySubscription->name)));
				}

				/* TODO: What happens if a subscription is dropped? Memory leak */
				new_elog_entry = &exception_log_ptr[free_slot_index];
				new_elog_entry->dboid = MyDatabaseId;
				namestrcpy(&new_elog_entry->slot_name, MySubscription->name);

				/*
				 * Redundant, since it's happening below. But we'll have it for
				 * now
				 */
				new_elog_entry->commit_lsn = commit_lsn;
				new_elog_entry->local_tuple = NULL;

				my_exception_log_index = free_slot_index;
			}

			/* We've occupied the free slot. Let's release the lock now. */
			LWLockRelease(SpockCtx->lock);
		}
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
			 * If we unexpectedly terminate again with error during
			 * exception handling, don't go into a fast error loop.
			 */
			MySpockWorker->restart_delay = restart_delay_default;
		}
		else
		{
			/*
			 * The recorded failure is not this transaction, so this one has not
			 * been attempted yet and must be applied normally.
			 *
			 * use_try_block lives in the worker's shared memory slot and is not
			 * per-transaction state, so it can still be set from an earlier
			 * failure.  The case that matters is an error raised between remote
			 * transactions: apply_work() switches to replay mode even though
			 * nothing was queued for this cycle, and the flag then belongs to
			 * whichever transaction the provider sends next.  Leaving it set
			 * would replay that transaction read-only and, under TRANSDISCARD
			 * or SUB_DISABLE, discard it -- a transaction that never failed,
			 * reported as if the exception policy had fired.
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
	XLogRecPtr	remote_insert_lsn;
	TimestampTz commit_time;
	bool		xact_was_skipped = false;

	errcallback_arg.action_name = "COMMIT";
	xact_action_counter++;

	spock_read_commit(s, &commit_lsn, &end_lsn, &commit_time, &remote_insert_lsn);

	Assert(commit_time == replorigin_session_origin_timestamp);

	/* Wait for the previous transaction to commit */
	wait_for_previous_transaction();

	if (is_skipping_changes())
	{
		xact_was_skipped = true;
		stop_skipping_changes();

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
		 * Decide whether this transaction may be committed at all before we
		 * finalise anything.
		 *
		 * Under TRANSDISCARD and SUB_DISABLE every replayed action runs in a
		 * subtransaction that is rolled back unconditionally, so a replay pass
		 * never applies any row.  In case of a "transient conflict" or an
		 * internal error it might cause eventual data divergency between nodes.
		 * Let's give it a second chance, send the apply worker to restart and
		 * retry the transaction.
		 */
		if (MyApplyWorker->use_try_block &&
			!xact_had_exception &&
			!xact_was_skipped &&
			(exception_behaviour == TRANSDISCARD ||
			 exception_behaviour == SUB_DISABLE))
		{
			SpockExceptionLog *exception_log;

			/*
			 * handle_begin() always assigns a slot before any change is
			 * applied, so this cannot fire.  Check it anyway rather than
			 * Assert: my_exception_log_index starts out negative, and the
			 * writes below would corrupt the shared memory preceding the
			 * array in a build without assertions.
			 */
			if (exception_log_ptr == NULL || my_exception_log_index < 0)
				elog(ERROR, "SPOCK %s: no exception log slot assigned for "
					 "transaction at %X/%X",
					 MySubscription->name, LSN_FORMAT_ARGS(end_lsn));

			exception_log = &exception_log_ptr[my_exception_log_index];
			elog(LOG, "SPOCK %s: replay at LSN %X/%X applied nothing, "
				 "retrying without exception handling%s%s",
				 MySubscription->name,
				 LSN_FORMAT_ARGS(end_lsn),
				 exception_log->initial_error_message[0] != '\0' ? ". Initial error: " : "",
				 exception_log->initial_error_message[0] != '\0' ? exception_log->initial_error_message : "");
			clear_exception_log_entry(exception_log);
			MySpockWorker->restart_delay = 0;

			elog(ERROR, "SPOCK %s: exception handling had no exception(s) "
				 "during replay in TRANSDISCARD or SUB_DISABLE mode",
				 MySubscription->name);
		}

		/*
		 * The transaction is either non-empty or skipped, so we clear the
		 * subskiplsn.
		 */
		clear_subscription_skip_lsn(end_lsn);

		multi_insert_finish();

		apply_api.on_commit();


		/*
		* Advance the replication origin LSN to end_lsn. This LSN marks the
		* position from which streaming will resume in case of a crash.
		*
		* Only update the origin LSN if there was no exception, or if the
		* exception behavior is DISCARD or TRANSDISCARD. This ensures that
		* replication resumes correctly without unintentionally skipping data
		* after restarts or when a disabled subscription is re-enabled.
		*
		* Previously, due to an exception-handling change (commit: cfb1f5404d),
		* replorigin_session_origin_lsn was being advanced even when a transaction
		* failed. This caused the erroneous transaction to be skipped and made it
		* unavailable when re-enabling the subscription. Skipping such transactions
		* should be an explicit user action via spock.sub_alter_skiplsn.
		*/
		if (!xact_had_exception ||
			exception_behaviour == DISCARD ||
			exception_behaviour == TRANSDISCARD)
		{
			replorigin_session_origin_lsn = end_lsn;
		}

		/* Have the commit code adjust our logical clock if needed */
		remoteTransactionStopTimestamp = commit_time;

		CommitTransactionCommand();

		if (replorigin_session_origin_lsn == end_lsn)
			log_origin_progress(end_lsn);

		if (sync_standby_configured())
			append_feedback_position(XactLastCommitEnd, end_lsn);

		remoteTransactionStopTimestamp = 0;

		MemoryContextSwitchTo(TopMemoryContext);

		if (xact_had_exception)
		{
			/*
			 * If we had exception(s) and are in SUB_DISABLE mode then
			 * the subscription got disabled earlier in the code path.
			 * We need to exit here to disconnect.
			 */
			if (exception_behaviour == SUB_DISABLE)
			{
				SpockExceptionLog *exception_log;

				exception_log = &exception_log_ptr[my_exception_log_index];
				elog(LOG, "SPOCK %s: disabling subscription%s%s",
					 MySubscription->name,
					 exception_log->initial_error_message[0] != '\0' ? ". Initial error: " : "",
					 exception_log->initial_error_message[0] != '\0' ? exception_log->initial_error_message : "");
				clear_exception_log_entry(exception_log);
				MySpockWorker->restart_delay = 0;

				elog(ERROR, "SPOCK %s: exiting because subscription disabled",
					 MySubscription->name);
			}
		}

		/* Track commit lsn  */
		flushpos = (SPKFlushPosition *) palloc(sizeof(SPKFlushPosition));
		flushpos->local_end = XactLastCommitEnd;
		flushpos->remote_end = end_lsn;

		dlist_push_tail(&lsn_mapping, &flushpos->node);
		MemoryContextSwitchTo(MessageContext);
	}

	/*
	 * If the xact isn't from the immediate upstream, advance the slot of the
	 * node it originally came from so we start replay of that node's change
	 * data at the right place.
	 *
	 * This is only necessary when we're streaming data from one peer (A) that
	 * in turn receives from other peers (B, C), and we plan to later switch
	 * to replaying directly from B and/or C, no longer receiving forwarded
	 * xacts from A. When we do the switchover we need to know the right place
	 * at which to start replay from B and C. We don't actually do that yet,
	 * but we'll want to be able to do cascaded initialisation in future, so
	 * it's worth keeping track.
	 *
	 * A failure can occur here (see #79) if there's a cascading replication
	 * configuration like:
	 *
	 * X--> Y -> Z |         ^ |         | \---------/
	 *
	 * where the direct and indirect connections from X to Z use different
	 * replication sets so as not to conflict, and where Y and Z are on the
	 * same PostgreSQL instance. In this case our attempt to advance the
	 * replication identifier here will ERROR because it's already in use for
	 * the direct connection from X to Z. So don't do that.
	 */
#if 0

	/*
	 * XXX: This needs to be redone with Spock style forwarding in mind.
	 */
	if (remote_origin_id != InvalidRepOriginId &&
		remote_origin_id != replorigin_session_origin)
	{
		Relation	replorigin_rel;

		elog(DEBUG3, "SPOCK %s: advancing origin oid %u for forwarded "
			 "row to %X/%X",
			 MySubscription->name,
			 remote_origin_id,
			 (uint32) (XactLastCommitEnd >> 32), (uint32) XactLastCommitEnd);

		replorigin_rel = table_open(ReplicationOriginRelationId, RowExclusiveLock);
		replorigin_advance(remote_origin_id, remote_origin_lsn,
						   XactLastCommitEnd, false, false /* XXX ? */ );
		table_close(replorigin_rel, RowExclusiveLock);
	}
#endif

	/* Update the value in shared memory */
	MyApplyWorker->apply_group->prev_remote_ts = replorigin_session_origin_timestamp;
	MyApplyWorker->apply_group->remote_lsn = replorigin_session_origin_lsn;
	MyApplyWorker->apply_group->remote_insert_lsn = remote_insert_lsn;

	/* Mark catalog as needing a flush (deferred to main loop) */
	progress_dirty = true;
	progress_updated_by_decode = true;

	elog(DEBUG1, "SPOCK %s: updating progress for node_id %d" \
				" and remote node id %d with remote commit ts"  \
				" to " INT64_FORMAT,
				MySubscription->name,
				MySubscription->target->id,
				MySubscription->origin->id,
				replorigin_session_origin_timestamp);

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

		/* Flush any pending progress before exiting */
		flush_progress_if_needed(true);

		/* Stop gracefully */
		proc_exit(0);
	}

	VALGRIND_PRINTF("SPOCK_APPLY: commit %u\n", remote_xid);

	xact_action_counter = 0;
	remote_xid = InvalidTransactionId;
	xact_had_exception = false;

	/*
	 * Clearing use_try_block here cannot start an error deathloop: the
	 * transaction has committed, so there is nothing left to retry.  The only
	 * other places that may clear it are the ones which have established that
	 * the incoming transaction is not the failure recorded in the exception log
	 * (see handle_begin).
	 */
	MyApplyWorker->use_try_block = false;

	/* Reset the ApplyReplayContext and poiners */
	apply_replay_queue_reset();

	process_syncing_tables(end_lsn);

	/*
	 * Ensure any pending signals/self-notifies are sent out.
	 *
	 * Note that there is a possibility that this will result in an ERROR,
	 * which will result in the apply worker being killed and restarted. As
	 * the notification queues have already been flushed, the same error won't
	 * occur again, however if errors continue, they will dramatically slow
	 * down - but not stop - replication.
	 *
	 * For PG15 and above, such notifications are sent at transaction commit.
	 * (This is also true of previous version branches that received a fix[1]
	 * but where ProcessCompletedNotifies() was converted to a no-op routine
	 * to avoid breaking ABI.)
	 *
	 * [1] -- Discussion:
	 * https://www.postgresql.org/message-id/flat/153243441449.1404.2274116228506175596@wrigleys.postgresql.org
	 */
#if PG_VERSION_NUM < 150000
	ProcessCompletedNotifies();
#endif

	pgstat_report_activity(STATE_IDLE, NULL);
}

/*
 * Handle ORIGIN message.
 */
static void
handle_origin(StringInfo s)
{
	/*
	 * ORIGIN message can only come inside remote transaction and before any
	 * actual writes.
	 */
	if (!in_remote_transaction || IsTransactionState())
		elog(ERROR, "SPOCK %s: ORIGIN message sent out of order",
			 MySubscription->name);

	/*
	 * Read the message and adjust the replorigin_session_origin to the real
	 * origin_id. PostgreSQL builtin logical replication uses the non-sensical
	 * roident, which is linked to the slot of the provider and has nothing to
	 * do with the actual origin of the original transaction.
	 */
	remote_origin_id = spock_read_origin(s, &remote_origin_lsn);
	replorigin_session_origin = remote_origin_id;
}

/*
 * Handle LAST commit ts message.
 */
static void
handle_commit_order(StringInfo s)
{
	/*
	 * LAST commit ts message can only come inside remote transaction,
	 * immediately after origin information, and before any actual writes.
	 */
	if (!in_remote_transaction || IsTransactionState()
		|| replorigin_session_origin == InvalidRepOriginId)
		elog(ERROR, "SPOCK %s: LATEST commit order message sent out of order",
			 MySubscription->name);

	/*
	 * Read the message and adjust the locally maintained last commit ts.
	 * We don't need to track the origin here since we can only apply
	 * changes from one origin.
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
	/* Let's wait to avoid concurrent updates to spock cache */
	wait_for_previous_transaction();

	multi_insert_finish();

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
 * Format an error message with its SQLSTATE prefix so the root cause recorded
 * in spock.exception_log (and the apply log) is unambiguous.  exception_log has
 * no dedicated sqlstate column, so we carry it inline in the message text.
 *
 * The result is allocated in ApplyOperationContext (reset per row/message)
 * rather than the long-lived TopTransactionContext that is current on the
 * exception path, so repeated logging within one large transaction does not
 * accumulate.  Callers copy it into the durable tuple immediately.
 */
static char *
errmsg_with_sqlstate(ErrorData *edata)
{
	MemoryContext	oldctx = MemoryContextSwitchTo(ApplyOperationContext);
	char		   *msg;
	int				sqlerrcode = edata ? edata->sqlerrcode : ERRCODE_INTERNAL_ERROR;
	const char	   *detail = (edata && edata->message) ? edata->message
													   : "(no error detail captured)";

	/*
	 * Prefix the SQLSTATE only when it carries information.  A bare
	 * elog(ERROR) defaults to ERRCODE_INTERNAL_ERROR (XX000), which is just
	 * noise (e.g. spock's own "did not find row to update").  Real errors --
	 * constraint violations, deadlocks, connection failures -- keep their
	 * code, which is what makes the cause unambiguous.
	 */
	if (sqlerrcode == ERRCODE_INTERNAL_ERROR)
		msg = pstrdup(detail);
	else
		msg = psprintf("[SQLSTATE %s] %s", unpack_sql_state(sqlerrcode), detail);

	MemoryContextSwitchTo(oldctx);
	return msg;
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
	SpockExceptionLog  *e;
	MemoryContext		oldctx;
	char			   *msg;

	/*
	 * Match the paranoia level of the surrounding code: every caller reaches
	 * this only after exception logging has been set up for this worker.
	 */
	Assert(exception_log_ptr != NULL && my_exception_log_index >= 0);

	e = &exception_log_ptr[my_exception_log_index];

	/*
	 * Allocate in ApplyOperationContext (reset per row/message) so logging
	 * every discarded row of a large transaction does not pile up in the
	 * long-lived TopTransactionContext current on the exception path.
	 */
	oldctx = MemoryContextSwitchTo(ApplyOperationContext);

	if (e->failed_action != 0)
		msg = psprintf("%s: %s discarded due to exception at command_counter %u",
					   get_exception_behaviour_name(), what, e->failed_action);
	else if (e->initial_error_message[0] != '\0')
		msg = psprintf("%s: %s discarded due to exception: %s",
					   get_exception_behaviour_name(), what, e->initial_error_message);
	else
		msg = psprintf("%s: %s discarded due to exception (root cause not captured)",
					   get_exception_behaviour_name(), what);

	MemoryContextSwitchTo(oldctx);
	return msg;
}

static void
log_insert_exception(bool failed, char *errmsg, SpockRelation *rel,
					 SpockTupleData *oldtup, SpockTupleData *newtup,
					 const char *action_name)
{
	MemoryContext	oldctx;
	RepOriginId		local_origin = InvalidRepOriginId;
	TimestampTz		local_commit_ts = 0;
	TransactionId	xmin = InvalidTransactionId;
	bool			local_origin_found = false;
	HeapTuple		localtup;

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
	 * A NULL message means this entry is collateral damage -- some other
	 * command in the same transaction failed, not this one.  Build an
	 * informative message rather than recording the opaque "unavailable".
	 */
	if (errmsg == NULL)
		errmsg = discard_collateral_message("tuple");

	/*
	 * Run the exception-log work in ApplyOperationContext so its JSON and
	 * tuple allocations get released by the per-message reset instead of
	 * piling up in TopTransactionContext for the outer apply transaction.
	 */
	oldctx = MemoryContextSwitchTo(ApplyOperationContext);

	SPOCK_INJECTION_POINT("spock-apply-exception-log-before-local-tuple");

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

static void
handle_insert(StringInfo s)
{
	SpockTupleData newtup;
	SpockRelation *rel;
	ErrorData  *edata = NULL;
	MemoryContext	oldcontext;
	bool		started_tx;
	bool		failed = false;

	/*
	 * Quick return if we are skipping data modification changes.
	 */
	if (is_skipping_changes())
		return;

	oldcontext = MemoryContextSwitchTo(ApplyOperationContext);

	started_tx = begin_replication_step();

	rel = spock_read_insert(s, RowExclusiveLock, &newtup);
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
		 * Clear the local tuple pointer if it was left over from a
		 * previous operation.
		 */
		exception_log_ptr[my_exception_log_index].local_tuple = NULL;

		log_insert_exception(true, "Spock can't find relation", NULL,
							 NULL, NULL, "INSERT");
		end_replication_step();
		MemoryContextSwitchTo(oldcontext);
		MemoryContextReset(ApplyOperationContext);
		return;
	}

	errcallback_arg.action_name = "INSERT";
	errcallback_arg.rel = rel;
	xact_action_counter++;

	/* If in list of relations which are being synchronized, skip. */
	if (!should_apply_changes_for_rel(rel->nspname, rel->relname))
	{
		spock_relation_close(rel, NoLock);
		end_replication_step();
		MemoryContextSwitchTo(oldcontext);
		MemoryContextReset(ApplyOperationContext);
		return;
	}

	/*
	 * Handle multi_insert capabilities. TODO: Don't do multi- or
	 * batch-inserts when in use_try_block mode
	 */
	if (use_multi_insert && MyApplyWorker->use_try_block == false)
	{
		if (rel != last_insert_rel)
		{
			multi_insert_finish();
			/* Fall through to normal insert. */
		}
		else
		{
			apply_api.multi_insert_add_tuple(rel, &newtup);
			last_insert_rel_cnt++;
			MemoryContextSwitchTo(oldcontext);
			MemoryContextReset(ApplyOperationContext);
			return;
		}
	}
	else if (spock_batch_inserts &&
			 RelationGetRelid(rel->rel) != QueueRelid &&
			 apply_api.can_multi_insert &&
			 apply_api.can_multi_insert(rel) &&
			 MyApplyWorker->use_try_block == false)
	{
		if (rel != last_insert_rel)
		{
			last_insert_rel = rel;
			last_insert_rel_cnt = 0;
		}
		else if (last_insert_rel_cnt++ >= MIN_MULTI_INSERT_TUPLES)
		{
			use_multi_insert = true;
			last_insert_rel_cnt = 0;
		}
	}

	/* Normal insert. */

	/* TODO: Handle multiple inserts */
	if (MyApplyWorker->use_try_block)
	{
		PG_TRY();
		{
			exception_command_counter++;
			BeginInternalSubTransaction(NULL);
			apply_api.do_insert(rel, &newtup);
		}
		PG_CATCH();
		{
			failed = true;
			RollbackAndReleaseCurrentSubTransaction();
			edata = CopyErrorData();
			xact_had_exception = true;
		}
		PG_END_TRY();

		if (!failed)
		{
			if (exception_behaviour == TRANSDISCARD ||
				exception_behaviour == SUB_DISABLE)
				RollbackAndReleaseCurrentSubTransaction();
			else
				ReleaseCurrentSubTransaction();
		}

		/* Let's create an exception log entry if true. */
		{
			char	   *err_msg = failed ? errmsg_with_sqlstate(edata) :
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message : NULL;

			log_insert_exception(failed, err_msg, rel, NULL, &newtup, "INSERT");
		}
	}
	else
	{
		MemoryContextSwitchTo(ApplyOperationContext);
		apply_api.do_insert(rel, &newtup);
		MemoryContextSwitchTo(oldcontext);
	}

	/* if INSERT was into our queue, process the message. */
	if (RelationGetRelid(rel->rel) == QueueRelid)
	{
		HeapTuple	ht;
		LockRelId	lockid = rel->rel->rd_lockInfo.lockRelId;
		Relation	qrel;

		multi_insert_finish();

		MemoryContextSwitchTo(ApplyOperationContext);

		ht = heap_form_tuple(RelationGetDescr(rel->rel),
							 newtup.values, newtup.nulls);

		LockRelationIdForSession(&lockid, RowExclusiveLock);
		spock_relation_close(rel, NoLock);

		end_replication_step();

		apply_api.on_commit();

		handle_queued_message(ht, started_tx);

		heap_freetuple(ht);

		qrel = table_open(QueueRelid, RowExclusiveLock);

		UnlockRelationIdForSession(&lockid, RowExclusiveLock);

		table_close(qrel, NoLock);

		apply_api.on_begin();
		MemoryContextSwitchTo(MessageContext);
	}
	else
	{
		spock_relation_close(rel, NoLock);
		end_replication_step();
	}
	MemoryContextSwitchTo(MessageContext);
}

static void
multi_insert_finish(void)
{
	if (use_multi_insert && last_insert_rel_cnt)
	{
		const char *old_action = errcallback_arg.action_name;
		SpockRelation *old_rel = errcallback_arg.rel;

		errcallback_arg.action_name = "multi INSERT";
		errcallback_arg.rel = last_insert_rel;

		apply_api.multi_insert_finish(last_insert_rel);
		spock_relation_close(last_insert_rel, NoLock);
		use_multi_insert = false;
		last_insert_rel = NULL;
		last_insert_rel_cnt = 0;

		errcallback_arg.rel = old_rel;
		errcallback_arg.action_name = old_action;
	}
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

	multi_insert_finish();

	rel = spock_read_update(s, RowExclusiveLock, &hasoldtup, &oldtup, &newtup);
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
		 * NOTE:
		 * Considering that the apply worker regularly reset MessageContext that
		 * contains local tuple, it make sense to centralyze management of an
		 * exception log slot.
		 */
		exception_log_ptr[my_exception_log_index].local_tuple = NULL;

		log_insert_exception(true, "Spock can't find relation", NULL,
							 NULL, NULL, "UPDATE");
		end_replication_step();
		return;
	}

	errcallback_arg.rel = rel;

	/* If in list of relations which are being synchronized, skip. */
	if (!should_apply_changes_for_rel(rel->nspname, rel->relname))
	{
		spock_relation_close(rel, NoLock);
		end_replication_step();
		return;
	}

	if (MyApplyWorker->use_try_block == true)
	{
		PG_TRY();
		{
			exception_command_counter++;
			BeginInternalSubTransaction(NULL);
			apply_api.do_update(rel, hasoldtup ? &oldtup : &newtup, &newtup);
		}
		PG_CATCH();
		{
			failed = true;
			RollbackAndReleaseCurrentSubTransaction();
			edata = CopyErrorData();
			xact_had_exception = true;
		}
		PG_END_TRY();

		if (!failed)
		{
			if (exception_behaviour == TRANSDISCARD ||
				exception_behaviour == SUB_DISABLE)
				RollbackAndReleaseCurrentSubTransaction();
			else
				ReleaseCurrentSubTransaction();
		}

		/* Let's create an exception log entry if true. */
		{
			char	   *err_msg = failed ? errmsg_with_sqlstate(edata) :
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message : NULL;

			log_insert_exception(failed, err_msg, rel,
								 hasoldtup ? &oldtup : NULL, &newtup, "UPDATE");
		}
	}
	else
	{
		apply_api.do_update(rel, hasoldtup ? &oldtup : &newtup, &newtup);
	}

	spock_relation_close(rel, NoLock);

	end_replication_step();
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
	xact_action_counter++;

	begin_replication_step();

	multi_insert_finish();

	rel = spock_read_delete(s, RowExclusiveLock, &oldtup);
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
		 * NOTE:
		 * Considering that the apply worker regularly reset MessageContext that
		 * contains local tuple, it make sense to centralyze management of an
		 * exception log slot.
		 */
		exception_log_ptr[my_exception_log_index].local_tuple = NULL;

		log_insert_exception(true, "Spock can't find relation", NULL,
							 NULL, NULL, "DELETE");
		end_replication_step();
		return;
	}

	errcallback_arg.rel = rel;

	/* If in list of relations which are being synchronized, skip. */
	if (!should_apply_changes_for_rel(rel->nspname, rel->relname))
	{
		spock_relation_close(rel, NoLock);
		end_replication_step();
		return;
	}

	if (MyApplyWorker->use_try_block)
	{
		PG_TRY();
		{
			exception_command_counter++;
			BeginInternalSubTransaction(NULL);
			apply_api.do_delete(rel, &oldtup);
		}
		PG_CATCH();
		{
			failed = true;
			RollbackAndReleaseCurrentSubTransaction();
			edata = CopyErrorData();
			xact_had_exception = true;
		}
		PG_END_TRY();

		if (!failed)
		{
			if (exception_behaviour == TRANSDISCARD ||
				exception_behaviour == SUB_DISABLE)
				RollbackAndReleaseCurrentSubTransaction();
			else
				ReleaseCurrentSubTransaction();
		}

		/* Let's create an exception log entry if true. */
		{
			char	   *err_msg = failed ? errmsg_with_sqlstate(edata) :
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message : NULL;

			log_insert_exception(failed, err_msg, rel, &oldtup, NULL, "DELETE");
		}
	}
	else
	{
		apply_api.do_delete(rel, &oldtup);
	}

	spock_relation_close(rel, NoLock);

	end_replication_step();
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
	List	   *remote_rels = NIL;
	List	   *rels = NIL;
	List	   *part_rels = NIL;
	List	   *relids = NIL;
	List	   *relids_logged = NIL;
	ListCell   *lc;
	LOCKMODE	lockmode = AccessExclusiveLock;

	/*
	 * Quick return if we are skipping data modification changes.
	 */
	if (is_skipping_changes())
		return;

	begin_replication_step();

	errcallback_arg.action_name = "TRUNCATE";
	remote_relids = spock_read_truncate(s, &cascade, &restart_seqs);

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
		if (!should_apply_changes_for_rel(rel->nspname, rel->relname))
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

	end_replication_step();
}

inline static bool
getmsgisend(StringInfo msg)
{
	return msg->cursor == msg->len;
}

static void
handle_startup(StringInfo s)
{
	uint8		msgver = pq_getmsgbyte(s);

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

	/* Attach this worker. */
	spock_apply_worker_attach();

	/* Register callback for cleaning up */
	before_shmem_exit(spock_apply_worker_shmem_exit, 0);
	on_proc_exit(spock_apply_worker_on_exit, 0);
}

/*
 * Cleanup called on before_shmem_exit
 */
static void
spock_apply_worker_shmem_exit(int code, Datum arg)
{
	/*
	 * Reset replication session to avoid reuse after an error.
	 * This is done in a before_shmem_exit callback instead of
	 * on_proc_exit because the backend may also clean up the origin
	 * in certain cases, and we want to avoid duplicate cleanup.
	 *
	 * Ordering matters: this must run before ShutdownPostgres()
	 * (also a before_shmem_exit, registered earlier during
	 * InitPostgres) so the origin is Invalid by the time
	 * ShutdownPostgres calls AbortOutOfAnyTransaction().  Otherwise
	 * RecordTransactionAbort advances the origin to the in-flight
	 * transaction's stale final_lsn, silently skipping that txn on
	 * reconnect.  LIFO callback order makes this work.  The
	 * connection-error rethrow path in apply_work's PG_CATCH
	 * relies on it.
	 */
	replorigin_session_origin = InvalidRepOriginId;
	replorigin_session_origin_lsn = InvalidXLogRecPtr;
	replorigin_session_origin_timestamp = 0;
}

/*
 * Cleanup called on proc_exit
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
	if(MyApplyWorker->apply_group != NULL)
		return;

	LWLockAcquire(SpockCtx->apply_group_master_lock, LW_EXCLUSIVE);

	/* Set the apply_group to the shmem entry and increment nattached */
	set_apply_group_entry(MySpockWorker->dboid, MySubscription->origin->id);
	pg_atomic_add_fetch_u32(&MyApplyWorker->apply_group->nattached, 1);

	LWLockRelease(SpockCtx->apply_group_master_lock);
}

/* Remove a worker from it's group. */
static void
spock_apply_worker_detach(void)
{
	if (MyApplyWorker->apply_group)
		pg_atomic_sub_fetch_u32(&MyApplyWorker->apply_group->nattached, 1);

	MyApplyWorker->apply_group = NULL;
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
	MemoryContext oldcontext;
	SpockSyncStatus *oldsync;
	SpockSyncStatus *newsync;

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

	/* Keep the lists persistent. */
	oldcontext = MemoryContextSwitchTo(TopMemoryContext);
	newsync = palloc0(sizeof(SpockSyncStatus));
	MemoryContextSwitchTo(oldcontext);

	newsync->kind = SYNC_KIND_DATA;
	newsync->subid = MyApplyWorker->subid;
	newsync->status = SYNC_STATUS_INIT;
	namestrcpy(&newsync->nspname, rv->schemaname);
	namestrcpy(&newsync->relname, rv->relname);
	create_local_sync_status(newsync);

	oldcontext = MemoryContextSwitchTo(TopMemoryContext);
	MemoryContextSwitchTo(oldcontext);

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
#if PG_VERSION_NUM < 150000
	scanint8(last_value_raw, false, &last_value);
#else
	last_value = pg_strtoint64(last_value_raw);
#endif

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
		PG_TRY();
		{
			exception_command_counter++;
			BeginInternalSubTransaction(NULL);
			handle_sql(queued_message, tx_just_started, &sql);
		}
		PG_CATCH();
		{
			failed = true;
			RollbackAndReleaseCurrentSubTransaction();
			edata = CopyErrorData();
			xact_had_exception = true;
		}
		PG_END_TRY();

		if (!failed)
		{
			if (exception_behaviour == TRANSDISCARD ||
				exception_behaviour == SUB_DISABLE)
				RollbackAndReleaseCurrentSubTransaction();
			else
				ReleaseCurrentSubTransaction();
		}

		/* Let's create an exception log entry if true. */
		if (should_log_exception(failed))
		{
			MemoryContext oldctx;
			char	   *err_msg = failed ? errmsg_with_sqlstate(edata) :
				(xact_action_counter ==
				 exception_log_ptr[my_exception_log_index].failed_action &&
				 exception_log_ptr[my_exception_log_index].initial_error_message[0] != '\0') ?
				exception_log_ptr[my_exception_log_index].initial_error_message : NULL;

			/*
			 * A NULL message means this statement is collateral damage -- some
			 * other command in the same transaction failed.  Build an
			 * informative message rather than recording "unavailable".
			 */
			if (err_msg == NULL)
				err_msg = discard_collateral_message("statement");

			/* See note in log_insert_exception about the context switch. */
			oldctx = MemoryContextSwitchTo(ApplyOperationContext);

			add_entry_to_exception_log(remote_origin_id,
									   replorigin_session_origin_timestamp,
									   remote_xid,
									   0, 0,
									   NULL, NULL, NULL, NULL,
									   sql, queued_message->role,
									   "SQL",
									   err_msg);

			MemoryContextSwitchTo(oldctx);
		}
	}
	else
	{
		handle_sql(queued_message, tx_just_started, &sql);
	}

	end_replication_step();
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

static void
handle_message(StringInfo s)
{
    TransactionId   xid;
    XLogRecPtr      lsn;
    bool            transactional;
    const char     *prefix;
	const char	   *temp;
    int32			mtype;
    Size            sz;

    /* read fields */
    xid = pq_getmsgint(s, sizeof(int32));
    (void) xid; /* unused */

	lsn = pq_getmsgint64(s);
	transactional = pq_getmsgbyte(s);
	prefix = pq_getmsgstring(s);
	if (lsn == InvalidXLogRecPtr ||
		strcmp(prefix, SPOCK_MESSAGE_PREFIX) != 0)
		/*
		 * Should never happen. It means the protocol breach. Stop replication
		 * immediately. Do not send the instance into reboot to let applications
		 * be served.
		 */
		elog(FATAL, "incorrect spock message");

    sz = pq_getmsgint(s, sizeof(int32));
    temp = (char *) pq_getmsgbytes(s, sz);
	mtype = ((SpockWalMessageSimple *) temp)->mtype;

	switch(mtype)
	{
		case SPOCK_SYNC_EVENT_MSG:
			{
				/* consume message data */
				SpockSyncEventMessage	msg;

				(void) msg; /* unused */

				/*
				 * For non-transactional sync events, explicitly advance the
				 * replication origin so pg_replication_origin_status.remote_lsn
				 * reflects this position immediately.  For transactional
				 * messages the origin is advanced at commit time in
				 * handle_commit().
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
		elog(ERROR, "SPOCK %s: cluster is in read-only mode, not performing replication",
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
	 * Release per-message palloc in ApplyOperationContext. The handlers
	 * route per-row exception logging and similar work through this
	 * context so it can be cleaned up at one place instead of every
	 * call site.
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
#if PG_VERSION_NUM < 150000
	XLogRecPtr	local_flush = GetFlushRecPtr();
#else
	XLogRecPtr	local_flush = GetFlushRecPtr(NULL);
#endif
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

	Assert(WalSndCtl->sync_standbys_status & SYNC_STANDBY_DEFINED);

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

	syncpos->local_commit_lsn = GetXLogInsertRecPtr();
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
 * standby.  For each released entry we overwrite the caller's *recvpos /
 * *writepos / *flushpos with the entry's REMOTE positions -- those are
 * what go into the standby-status reply to the publisher.
 */
static void
get_feedback_position(XLogRecPtr *recvpos, XLogRecPtr *writepos, XLogRecPtr *flushpos, XLogRecPtr *max_recvpos)
{
	dlist_mutable_iter iter1;
	RemoteSyncPosition *syncpos;

	Assert(WalSndCtl->sync_standbys_status & SYNC_STANDBY_DEFINED);
	if (dlist_is_empty(&sync_replica_lsn))
		return;

	/* Acquire lock to update the sync position */
	LWLockAcquire(SyncRepLock, LW_EXCLUSIVE);

	/* Iterate through the wait queue and update positions */
	dlist_foreach_modify(iter1, &sync_replica_lsn)
	{
		syncpos = dlist_container(RemoteSyncPosition, node, iter1.cur);
		if (syncpos == NULL)
			break;

		/*
		 * Gate on the LOCAL commit reaching the sync standby's flush LSN
		 * (WalSndCtl->lsn[SYNC_REP_WAIT_FLUSH] is a LOCAL LSN).  Once that
		 * holds, it is safe to tell the publisher about the corresponding
		 * REMOTE position.
		 */
		if (syncpos->local_commit_lsn <= WalSndCtl->lsn[SYNC_REP_WAIT_FLUSH])
		{
			*recvpos = syncpos->remote_recvpos;
			*writepos = syncpos->remote_writepos;
			*flushpos = syncpos->remote_flushpos;
			elog(DEBUG2,
				 "SPOCK %s: releasing sync-hold local=%X/%X -> remote recv=%X/%X write=%X/%X flush=%X/%X",
				 MySubscription->name,
				 LSN_FORMAT_ARGS(syncpos->local_commit_lsn),
				 LSN_FORMAT_ARGS(*recvpos),
				 LSN_FORMAT_ARGS(*writepos),
				 LSN_FORMAT_ARGS(*flushpos));
			dlist_delete(iter1.cur);
			pfree(syncpos);
			syncpos = NULL;
		}
		if (syncpos != NULL)
			*max_recvpos = syncpos->remote_recvpos;
	}
	/* Release the lock */
	LWLockRelease(SyncRepLock);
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
	 */
	if (sync_defined && !dlist_is_empty(&sync_replica_lsn))
	{
		if (recvpos > released_recvpos)
			recvpos = released_recvpos;
		if (writepos > released_writepos)
			writepos = released_writepos;
		if (flushpos > released_flushpos)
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
 * Apply main loop.
 */
void
apply_work(PGconn *streamConn)
{
	int			fd;
	XLogRecPtr	last_received = InvalidXLogRecPtr;
	TimestampTz last_receive_timestamp = GetCurrentTimestamp();
	bool		need_replay;
	ErrorData  *edata;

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
		spock_apply_worker_attach(); /* Attach this worker. */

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
	 * "connection to other side has died" exception — both caught as
	 * "error during exception handling".  Return instead so the worker
	 * restarts and reconnects cleanly.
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
			int			r;

            MySpockWorker->worker_status = SPOCK_WORKER_STATUS_RUNNING;

			/*
			 * Refresh fd at the top of every iteration.  On the previous
			 * iteration, PQconsumeInput may have detected a dead socket and
			 * caused libpq to close it (and possibly reset conn->sock to
			 * PGINVALID_SOCKET).  Reading PQsocket() again here ensures we
			 * pass libpq's current value to WaitLatchOrSocket -- never a
			 * stale fd, which would otherwise cause epoll_ctl(EINVAL) on
			 * Linux.  If the connection has gone bad, raise a tagged error
			 * so the PG_CATCH discriminator routes us to a clean exit.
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
			 * Background workers mustn't call usleep() or any direct equivalent
			 * instead, they may wait on their process latch, which sleeps as
			 * necessary, but is awakened if postmaster dies.  That way the
			 * background process goes away immediately in an emergency.
			 */
			rc = WaitLatchOrSocket(&MyProc->procLatch,
								   WL_SOCKET_READABLE | WL_LATCH_SET |
								   WL_TIMEOUT | WL_POSTMASTER_DEATH,
								   fd, 1000L);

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
			 * begin_replication_step() and handle_commit() only run when
			 * data arrives, so an idle worker pauses from here, between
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
			 * The walsender is supposed to ping us for a status update every
			 * wal_sender_timeout / 2 milliseconds. If we don't get those, we
			 * assume that we have lost the connection.
			 *
			 * Note: keepalive configuration is supposed to cover this but is
			 * apparently unreliable.
			 */
			if (rc & WL_TIMEOUT)
			{
				TimestampTz timeout;

				timeout = TimestampTzPlusMilliseconds(last_receive_timestamp,
													  (wal_sender_timeout * 3) / 2);
				if (GetCurrentTimestamp() > timeout)
				{
					MySpockWorker->worker_status = SPOCK_WORKER_STATUS_STOPPED;
					ereport(ERROR,
							(errcode(ERRCODE_CONNECTION_FAILURE),
							 errmsg("SPOCK %s: terminating apply due to missing "
									"walsender ping",
									MySubscription->name)));
				}
			}

			Assert(CurrentMemoryContext == MessageContext);

			/*
			 * Commits held for the synchronous standby are released from
			 * send_feedback(), which is otherwise only reached when a message
			 * arrives from the publisher.  On an idle connection that could
			 * delay the release by up to wal_sender_timeout / 2, so retry it
			 * on every wakeup while holds are queued.  Use the same condition
			 * as the per-message feedback below.
			 */
			if ((rc & WL_TIMEOUT) &&
				!in_remote_transaction &&
				!dlist_is_empty(&sync_replica_lsn) &&
				sync_standby_configured() &&
				(!MyApplyWorker->use_try_block ||
				 exception_behaviour == DISCARD))
				send_feedback(applyconn, last_received, GetCurrentTimestamp(),
							  false);

			/* Periodically flush deferred progress catalog updates */
			if (!in_remote_transaction)
				flush_progress_if_needed(false);

			for (;;)
			{
				ApplyReplayEntry   *entry;
				bool				queue_append;
				StringInfo			msg;
				int					c;

				if (got_SIGTERM)
					break;

				if (apply_replay_next == NULL)
				{
					char   *buf;

					/* We are not in replay mode so receive from the stream */
					r = PQgetCopyData(applyconn, &buf, 1);

					last_receive_timestamp = GetCurrentTimestamp();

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
					 * We have a valid message, create an apply queue
					 * entry but don't add it to the queue yet.
					 */
					entry = apply_replay_entry_create(r, buf);
					queue_append = true;
				}
				else
				{
					/* We are in replay mode so present the next queue entry */
					entry = apply_replay_next;
					apply_replay_next = apply_replay_next->next;
					queue_append = false;
				}

				if (ConfigReloadPending)
				{
					ConfigReloadPending = false;
					ProcessConfigFile(PGC_SIGHUP);
				}

				/* Handle the message received or replayed */
				msg = &entry->copydata;
				msg->cursor = 0;
				c = pq_getmsgbyte(msg);

				if (c == 'w')
				{
					XLogRecPtr start_lsn;
					XLogRecPtr end_lsn;

					start_lsn = pq_getmsgint64(msg);
					end_lsn = pq_getmsgint64(msg);
					pq_getmsgint64(msg); /* sendTime */

					/*
					 * Call maybe_send_feedback before last_received is updated.
					 * This ordering guarantees that feedback LSN never advertises
					 * a position beyond what has actually been received and processed.
					 * Prevents skipping over unapplied changes due to premature flush LSN.
					 */
					maybe_send_feedback(applyconn, last_received,
										&last_receive_timestamp);

					if (last_received < start_lsn)
						last_received = start_lsn;

					if (last_received < end_lsn)
						last_received = end_lsn;

					/*
					 * Append the entry to the end of the replay queue
					 * if we read it from the stream but check for overflow.
					 */
					if (queue_append)
					{
						apply_replay_bytes += msg->len;

						if (apply_replay_bytes < spock_replay_queue_size)
						{
							if (apply_replay_head == NULL)
							{
								apply_replay_head = apply_replay_tail = entry;
							}
							else
							{
								apply_replay_tail->next = entry;
								apply_replay_tail = entry;
							}
						}
						else
						{
							apply_replay_overflow = true;
						}
					}

					replication_handler(msg);

					if (queue_append && apply_replay_overflow)
					{
						apply_replay_entry_free(entry);
					}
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

					if (reply_requested)
						check_and_update_progress(endpos, GetCurrentTimestamp());

					/* We do not add 'k' messages to the replay queue */
					apply_replay_entry_free(entry);
				}
				else
				{
					/*
					 * Other message types are purposefully ignored and
					 * we don't add them to the replay queue.
					 */
					apply_replay_entry_free(entry);
				}

				/* We must not have fallen out of MessageContext by accident */
				Assert(CurrentMemoryContext == MessageContext);

				CHECK_FOR_INTERRUPTS();
			}

			if (xact_had_exception)
			{
				/*
				 * xact_had_exception implies that we are running under
				 * use_try_block == true. If this happens in SUB_DISABLE
				 * exception_behaviour, suspend the subscription here
				 * and suppress feedback.
				 */
				if (exception_behaviour == SUB_DISABLE)
				{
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
			}
			else
			{
				/*
				 * If we did not encounter any exception only send feedback
				 * if exception_behaviour == DISCARD or we are not using a
				 * try block at all (default transaction mode). The reason
				 * for this is that in TRANSDISCARD or SUB_DISABLE modes this
				 * not having an exception during use_try_block would lead
				 * to silently skipping the transaction altogether.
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
			 * Only do a leak check if we're between txns; we don't want lots of
			 * noise due to resources that only exist in a txn.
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

		/*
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
		if (edata->sqlerrcode == ERRCODE_CONNECTION_FAILURE ||
			edata->sqlerrcode == ERRCODE_CONNECTION_EXCEPTION ||
			edata->sqlerrcode == ERRCODE_CONNECTION_DOES_NOT_EXIST ||
			edata->sqlerrcode == ERRCODE_ADMIN_SHUTDOWN ||
			edata->sqlerrcode == ERRCODE_CRASH_SHUTDOWN ||
			edata->sqlerrcode == ERRCODE_CANNOT_CONNECT_NOW ||
			(applyconn != NULL && PQstatus(applyconn) == CONNECTION_BAD))
		{
			clear_transient_exception_state("provider connection loss");

			/*
			 * Pace the respawn as the transient branches below do.  An error
			 * raised once apply is under way leaves restart_delay at the
			 * restart_delay_on_exception (default 0) that handle_begin()
			 * installed, so a provider that fails every attempt -- 57P02 or
			 * 57P03 for the length of its crash recovery, say -- otherwise
			 * spins the worker as fast as it can reconnect and re-stream.
			 * Costs up to restart_delay_default of extra recovery latency on a
			 * one-off blip, which is the same trade native PG makes with
			 * wal_retrieve_retry_interval.
			 */
			MySpockWorker->restart_delay = restart_delay_default;

			elog(LOG, "SPOCK %s: connection error during apply, exiting via rethrow: %s",
				 MySubscription->name, edata->message);
			PG_RE_THROW();
		}

		/*
		 * Retryable local aborts must not enter the replay path either.  A
		 * deadlock victim or a lock_timeout abort is no fault of the replicated
		 * data: the same transaction succeeds once the contending local
		 * transaction is gone.  The replay path is for permanent data faults, so
		 * every spock.exception_behaviour loses data the provider would resend:
		 * SUB_DISABLE stops replication, TRANSDISCARD drops the transaction,
		 * DISCARD skips the row.
		 *
		 * Rethrow as above, leaving the origin at the last durable commit so the
		 * respawned worker re-applies from scratch.  Retry is INDEFINITE, as on
		 * the connection path and in native PG logical replication: contention
		 * that never clears surfaces as a restarting worker, whereas a bounded
		 * count would end in discarding data anyway.
		 *
		 * Serialization errors are absent because they reach apply only when
		 * the worker itself runs at REPEATABLE READ / SERIALIZABLE (from the
		 * default isolation level, which is not yet pinned to READ COMMITTED).
		 * Until then, a cluster-wide default_transaction_isolation can still
		 * produce 40001, which then takes the exception path.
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
		 * connections, configuration limit exceeded) is retryable for the same
		 * reason, and this makes the handling self-consistent -- the "error
		 * during exception handling" branch below already rethrows out-of-memory
		 * and disk-full, but only on a second occurrence.
		 *
		 * The whole-category test is safe here, unlike class 08 and class 40:
		 * every class 53 member can clear, whereas 40002
		 * (T_R_INTEGRITY_CONSTRAINT_VIOLATION) is a permanent data fault.
		 *
		 * A shortage that never clears -- a disk kept full by a bulk load --
		 * retries indefinitely instead of discarding: human intervention, but a
		 * restarting worker rather than data loss.
		 */
		if (ERRCODE_TO_CATEGORY(edata->sqlerrcode) == ERRCODE_INSUFFICIENT_RESOURCES)
		{
			prepare_transient_error_retry(edata, "transient resource error");
			PG_RE_THROW();
		}

		/*
		 * use_try_block == true indicates either:
		 * 1. An exception occurred during a DML operation,
		 * 2. Or we were replaying previously failed actions (via need_replay).
		 *
		 * If an exception occurs during handle_commit after prior handling,
		 * we still need to ensure proper cleanup (e.g., disabling the subscription).
		 */
		if (xact_had_exception)
		{
			/*
			 * xact_had_exception implies that we are running under
			 * use_try_block == true. If this happens in SUB_DISABLE
			 * exception_behaviour, suspend the subscription here
			 * and suppress feedback.
			 */
			if (exception_behaviour == SUB_DISABLE)
			{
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
		}
		else
		{
			/*
			 * This is the case where xact_had_exception == false, but we were
			 * inside an exception handling block that completed successfully,
			 * and an ERROR occurred afterward.
			 *
			 * This indicates an ERROR that is outside of the normal exception
			 * handling and we need to bail out.
			 */
			if (MyApplyWorker->use_try_block)
			{
				elog(LOG, "SPOCK: caught exception while use_try_block=true. The exception was:\n'%s'",
					 edata->message);
				PG_RE_THROW();
			}
		}

		/*
		 * If we ran out of queue space we also need to bail out.
		 */
		if (apply_replay_overflow)
		{
			elog(LOG, "SPOCK: caught exception after replay queue overrun "
				 "- forcing apply worker restart");
			PG_RE_THROW();
		}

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
		 * mode. We need to abort the current toplevel transactions and
		 * reset cache states so that we can retry the transaction in
		 * exception-handling mode by replaying from the queue.
		 */
		AbortOutOfAnyTransaction();

		MemoryContextSwitchTo(MessageContext);
		elog(LOG, "SPOCK: caught initial exception - %s",
			 errmsg_with_sqlstate(edata));

		/*
		 * Save the initial error message and which action triggered it.
		 * The message carries its SQLSTATE (via errmsg_with_sqlstate, which
		 * omits the uninformative XX000) so that whichever entry surfaces it
		 * later (the matching row, or every collateral row when the failure is
		 * not attributable) carries an unambiguous root cause.  On the retry
		 * pass, the matching row gets this message in exception_log; other
		 * rows get an informative collateral message built by
		 * discard_collateral_message().
		 */
		if (exception_log_ptr != NULL)
		{
			snprintf(exception_log_ptr[my_exception_log_index].initial_error_message,
					 sizeof(exception_log_ptr[my_exception_log_index].initial_error_message),
					 "%s", errmsg_with_sqlstate(edata));

			/*
			 * A failure during COMMIT (e.g. a deferred constraint trigger that
			 * fires at commit) is not attributable to any replayed row:
			 * handle_commit has already bumped the action counter, so no row's
			 * command_counter would match and the pointer would dangle.  Treat
			 * it as non-attributable (failed_action = 0) so the replay surfaces
			 * the captured root cause instead of a dangling command_counter.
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

		apply_replay_next = apply_replay_head;
		in_remote_transaction = false;

		/*
		 * Re-arm the exception log lookup in handle_begin().  The next BEGIN
		 * has to compare the recorded commit_lsn against the incoming one:
		 * that is where exception handling is entered for the transaction that
		 * failed, and where the recorded failure is dropped if the provider
		 * sends a different transaction instead.  Without this the stale entry
		 * would be left to govern transactions it knows nothing about.
		 */
		first_begin_at_startup = true;
		remote_origin_lsn = InvalidXLogRecPtr;
		remote_origin_id = InvalidRepOriginId;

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
	 * debug_query_string to prevent it from appearing a second time in
	 * the LOG output.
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
	 * before clearing it we don't update the catalog and the replication origin
	 * state won't get advanced. So in the worst case, if the server crashes
	 * before sending an acknowledgment of the flush position the transaction
	 * will be sent again and the user needs to set subskiplsn again. We can
	 * reduce the possibility by logging a replication origin WAL record to
	 * advance the origin LSN instead but there is no way to advance the
	 * origin timestamp and it doesn't seem to be worth doing anything about
	 * it since it's a very rare case.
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
#ifdef PGXC
	List	   *commandSourceQueries;
	ListCell   *commandSourceQuery_i;
#endif
	MemoryContext oldcontext;
	ErrorContextCallback errcallback;

	oldcontext = MemoryContextSwitchTo(MessageContext);

	errcallback.callback = execute_sql_command_error_cb;
	errcallback.arg = cmdstr;
	errcallback.previous = error_context_stack;
	error_context_stack = &errcallback;

	debug_query_string = cmdstr;

	/*
	 * XL distributes individual statements using just executing them as plain
	 * SQL query and can't handle multistatements this way so we need to get
	 * individual statements using API provided by XL itself.
	 */
#ifdef PGXC
	commands = pg_parse_query_get_source(cmdstr, &commandSourceQueries);
#else
	commands = pg_parse_query(cmdstr);
#endif

	MemoryContextSwitchTo(oldcontext);

	/*
	 * Do a limited amount of safety checking against CONCURRENTLY commands
	 * executed in situations where they aren't allowed. The sender side
	 * should provide protection, but better be safe than sorry.
	 */
	isTopLevel = isTopLevel && (list_length(commands) == 1);

#ifdef PGXC
	forboth(command_i, commands, commandSourceQuery_i, commandSourceQueries)
#else
	foreach(command_i, commands)
#endif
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


#ifdef PGXC
		cmdstr = (char *) lfirst(commandSourceQuery_i);
		errcallback.arg = cmdstr;
#endif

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

		PortalDrop(portal, false);

		CommandCounterIncrement();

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
#if PG_VERSION_NUM < 130000
		ListCell   *prev = NULL;
		ListCell   *next;
#endif

#if PG_VERSION_NUM >= 130000
		foreach(lc, SyncingTables)
#else
		for (lc = list_head(SyncingTables); lc; lc = next)
#endif
		{
			SpockSyncStatus *sync = (SpockSyncStatus *) lfirst(lc);
			SpockSyncStatus *newsync;

#if PG_VERSION_NUM < 130000
			/* We might delete the cell so advance it now. */
			next = lnext(lc);
#endif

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
				 * worker finds a status other than INIT and copies the table
				 * again.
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
						 * TODO:
						 * Here, should be a more sophisticated logic in case if
						 * worker exited on error or status record has lost.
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
#if PG_VERSION_NUM >= 130000
				SyncingTables = foreach_delete_current(SyncingTables, lc);
#else
				SyncingTables = list_delete_cell(SyncingTables, lc, prev);
#endif
				pfree(sync);
			}
			else
			{
#if PG_VERSION_NUM < 130000
				prev = lc;
#endif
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

		if (sync->status == SYNC_STATUS_SYNCDONE || sync->status == SYNC_STATUS_READY)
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

/*
 * Returns the remote commit ts for the pair of node_id and remote_node_id.
 * Sets the missing value to true if the required tuple is not found. This
 * can be then used to insert a new record if desired.
 */
TimestampTz
get_progress_entry_ts(Oid target_node_id,
					Oid remote_node_id,
					XLogRecPtr *remote_lsn,
					XLogRecPtr *remote_insert_lsn,
					bool *missing)
{
	RangeVar   *rv;
	Relation 	rel;
	RangeVar   *idxRv;
	Oid			idxId;
	HeapTuple 	tup;
	TupleDesc	desc;
	TimestampTz	remote_commit_ts;
	Snapshot	snap;
	SysScanDesc scan;
	ScanKeyData key[2];

	Assert(IsTransactionState());

	idxRv = makeRangeVar(EXTENSION_NAME, CATALOG_PROGRESS_PKEY, -1);
	idxId = RangeVarGetRelid(idxRv, NoLock, false);

	rv = makeRangeVar(EXTENSION_NAME, CATALOG_PROGRESS, -1);
	rel = table_openrv(rv, AccessShareLock);

	if (!rel)
	{
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("spock progress relation not found")));
	}

	/* Scan for the entry for node_id and remote_node_id */
	ScanKeyInit(&key[0],
				Anum_target_node_id,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(target_node_id));

	ScanKeyInit(&key[1],
				Anum_remote_node_id,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(remote_node_id));

	/*
	 * Scan the progress table using the latest snapshot.
	 * We do not need to Push/Pop that snapshot as the following
	 * operations are not going to modify that snapshot (like bumping
	 * the command counter).
	 */
	snap = RegisterSnapshot(GetLatestSnapshot());
	scan = systable_beginscan(rel, idxId, true, snap, 2, key);
	tup = systable_getnext(scan);
	desc = RelationGetDescr(rel);

	/* Set the data */
	remote_commit_ts = 0;
	if (missing)
		*missing = !HeapTupleIsValid(tup);
	if (remote_lsn)
		*remote_lsn = InvalidXLogRecPtr;
	if (remote_insert_lsn)
		*remote_insert_lsn = InvalidXLogRecPtr;

	if (HeapTupleIsValid(tup))
	{
		remote_commit_ts = ((ProgressTuple *) GETSTRUCT(tup))->remote_commit_ts;

		if (remote_lsn)
		{
			Datum		d;
			bool		isnull;

			*remote_lsn = InvalidXLogRecPtr;
			d = fastgetattr(tup, Anum_remote_lsn, desc, &isnull);
			if (!isnull)
				*remote_lsn = DatumGetLSN(d);
		}

		if (remote_insert_lsn)
			*remote_insert_lsn = ((ProgressTuple *) GETSTRUCT(tup))->remote_insert_lsn;
	}

	systable_endscan(scan);
	table_close(rel, NoLock);

	UnregisterSnapshot(snap);

	return remote_commit_ts;
}

/*
 * Create an entry in the progress catalog table during the
 * subscription process so that later apply worker will find
 * and update it for the remote commit ts.
 */
void
create_progress_entry(Oid target_node_id,
					Oid remote_node_id,
					TimestampTz remote_commit_ts)
{
	RangeVar		*rv;
	Relation		rel;
	TupleDesc		tupDesc;
	HeapTuple		tup;
	Datum			values[Natts_progress];
	bool			nulls[Natts_progress];
	bool			missing = false;

	Assert(IsTransactionState());

	/* Check if an entry already exists for this combination */
	get_progress_entry_ts(target_node_id, remote_node_id, NULL, NULL, &missing);

	/* Found one. Nothing to do, so simply return. */
	if (!missing)
		return;

	rv = makeRangeVar(EXTENSION_NAME, CATALOG_PROGRESS, -1);
	rel = table_openrv(rv, RowExclusiveLock);
	tupDesc = RelationGetDescr(rel);

	/* Form a tuple */
	memset(nulls, false, sizeof(nulls));

	values[Anum_target_node_id - 1] = ObjectIdGetDatum(target_node_id);
	values[Anum_remote_node_id - 1] = ObjectIdGetDatum(remote_node_id);
	values[Anum_remote_commit_ts - 1] = TimestampTzGetDatum(remote_commit_ts);
	values[Anum_remote_lsn - 1] = LSNGetDatum(InvalidXLogRecPtr);

	values[Anum_remote_insert_lsn - 1] = LSNGetDatum(InvalidXLogRecPtr);
	values[Anum_last_updated_ts - 1] = TimestampTzGetDatum(remote_commit_ts);
	values[Anum_updated_by_decode - 1] = BoolGetDatum(true);

	tup = heap_form_tuple(tupDesc, values, nulls);

	CatalogTupleInsert(rel, tup);

	/* Clean up */
	heap_freetuple(tup);
	table_close(rel, RowExclusiveLock);
}

/*
 * Update remote timestamp for the local and remote node pair.
 */
static void
update_progress_entry(Oid target_node_id,
					Oid remote_node_id,
					TimestampTz remote_commit_ts,
					XLogRecPtr remote_lsn,
					XLogRecPtr remote_insert_lsn,
					TimestampTz last_updated_ts,
					bool update_by_decode)
{
	RangeVar		*rv;
	Relation		rel;
	RangeVar		*idxRv;
	Oid				idxId;
	TupleDesc		tupDesc;
	HeapTuple		oldtup;
	HeapTuple		newtup;
	Snapshot		snap;
	SysScanDesc		scan;
	ScanKeyData		key[2];
	Datum			values[Natts_progress];
	bool			nulls[Natts_progress];
	bool			replaces[Natts_progress];

	idxRv = makeRangeVar(EXTENSION_NAME, CATALOG_PROGRESS_PKEY, -1);
	idxId = RangeVarGetRelid(idxRv, NoLock, false);

	rv = makeRangeVar(EXTENSION_NAME, CATALOG_PROGRESS, -1);
	rel = table_openrv(rv, RowExclusiveLock);
	tupDesc = RelationGetDescr(rel);

	/* Scan for the entry for node_id and remote_node_id */
	ScanKeyInit(&key[0],
				Anum_target_node_id,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(target_node_id));

	ScanKeyInit(&key[1],
				Anum_remote_node_id,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(remote_node_id));

	/* Scan the progress table using the transaction snapshot */
	snap = RegisterSnapshot(GetLatestSnapshot());
	scan = systable_beginscan(rel, idxId, true, snap, 2, key);
	oldtup = systable_getnext(scan);

	/* We must always have a valid entry for a subscription */
	if (!HeapTupleIsValid(oldtup))
	{
		elog(ERROR, "SPOCK %s: unable to find entry in the progress catalog"
				"for local node %d and remote node %d",
				MySubscription->name,
				target_node_id,
				remote_node_id);
	}

	/* Form a tuple */
	memset(nulls, false, sizeof(nulls));
	memset(replaces, true, sizeof(replaces));

	/* Ensure the PK is not being updated */
	replaces[Anum_target_node_id - 1] = false;
	replaces[Anum_remote_node_id - 1] = false;

	/* Update the remote commit ts */
	if (remote_commit_ts == 0)
		replaces[Anum_remote_commit_ts - 1] = false;
	else
		values[Anum_remote_commit_ts - 1] = TimestampTzGetDatum(remote_commit_ts);

	if (XLogRecPtrIsInvalid(remote_lsn))
		replaces[Anum_remote_lsn - 1] = false;
	else
		values[Anum_remote_lsn - 1] = LSNGetDatum(remote_lsn);

	values[Anum_remote_insert_lsn - 1] = LSNGetDatum(remote_insert_lsn);
	values[Anum_last_updated_ts - 1] = TimestampTzGetDatum(last_updated_ts);
	values[Anum_updated_by_decode - 1] = BoolGetDatum(update_by_decode);

	newtup = heap_modify_tuple(oldtup, tupDesc, values, nulls, replaces);

	/* Update the tuple in catalog */
	CatalogTupleUpdate(rel, &oldtup->t_self, newtup);

	/* Cleanup */
	heap_freetuple(newtup);
	systable_endscan(scan);
	table_close(rel, RowExclusiveLock);

	UnregisterSnapshot(snap);
}

/*
 * Checks whether the spock.progress table needs to be updated and performs the update if required.
 *
 * This function retrieves the current WAL insert location from the subscription's origin.
 * It compares the local progress with the provided 'last_received_lsn' to determine if an update is necessary.
 * If the local progress is behind, the function updates the spock.progress table with the new progress information.
 * The update also includes adjusting the timestamp if it's earlier than the previous remote timestamp.
 */
static void
check_and_update_progress(XLogRecPtr last_received_lsn,
						  TimestampTz timestamp)
{
	bool			 update_needed = false;

	if (last_received_lsn > MyApplyWorker->apply_group->remote_insert_lsn)
	{
		/*
		 * This function is invoked in response to a walsender keepalive, which
		 * can send either the "write" or "sent" WAL location. These locations can
		 * sometimes be behind the actual progress. To avoid a negative replication
		 * lag, we ensure that last_received_lsn is never smaller than the stored
		 * value.
		 */
		last_received_lsn = MyApplyWorker->apply_group->remote_insert_lsn;
		update_needed = true;
	}

	if (timestamp > MyApplyWorker->apply_group->prev_remote_ts)
		update_needed = true;

	if (update_needed)
	{
		MyApplyWorker->apply_group->remote_insert_lsn = last_received_lsn;
		progress_dirty = true;
	}
}

/*
 * Flush deferred spock.progress catalog update if progress_dirty is set.
 * Unless force is true, the write is skipped if less than 1 second has
 * elapsed since the last flush.
 */
static void
flush_progress_if_needed(bool force)
{
	MemoryContext oldctx;
	TimestampTz  now;

	if (!progress_dirty)
		return;

	now = GetCurrentTimestamp();
	if (!force &&
		progress_last_flush_ts != 0 &&
		now < TimestampTzPlusMilliseconds(progress_last_flush_ts, 1000))
		return;

	oldctx = CurrentMemoryContext;
	StartTransactionCommand();

	update_progress_entry(MySubscription->target->id,
						  MySubscription->origin->id,
						  MyApplyWorker->apply_group->prev_remote_ts,
						  MyApplyWorker->apply_group->remote_lsn,
						  MyApplyWorker->apply_group->remote_insert_lsn,
						  now,
						  progress_updated_by_decode);

	CommitTransactionCommand();
	MemoryContextSwitchTo(oldctx);

	progress_dirty = false;
	progress_updated_by_decode = false;
	progress_last_flush_ts = now;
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
	 * use_try_block lives in shared memory and outlives the process that set
	 * it.  What keeps replay mode from leaking into a replacement worker is
	 * that every caller of spock_worker_register() hands it a zeroed
	 * SpockWorker.  Assert that here so the dependency is stated where it
	 * matters.  The same goes for applying, which must be false until this
	 * worker may apply changes, or a pause waits for its initial sync.
	 */
	Assert(!MyApplyWorker->use_try_block);
	Assert(!MyApplyWorker->applying);

	/* Load correct apply API. */
	if (spock_use_spi)
	{
		if (spock_conflict_resolver != SPOCK_RESOLVE_ERROR)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("SPOCK %s: spock.use_spi can only be used when "
							"spock.conflict_resolution is set to 'error'",
							MySubscription->name)));

		apply_api.on_begin = spock_apply_spi_begin;
		apply_api.on_commit = spock_apply_spi_commit;
		apply_api.do_insert = spock_apply_spi_insert;
		apply_api.do_update = spock_apply_spi_update;
		apply_api.do_delete = spock_apply_spi_delete;
		apply_api.can_multi_insert = spock_apply_spi_can_mi;
		apply_api.multi_insert_add_tuple = spock_apply_spi_mi_add_tuple;
		apply_api.multi_insert_finish = spock_apply_spi_mi_finish;
	}

	/*
	 * The apply worker is not a regular backend and has no client query
	 * string. Initialize debug_query_string to NULL so that LOG reports
	 * do not print arbitrary memory contents.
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

#ifdef XCP

	/*
	 * When runnin under XL, initialise the XL executor so that the datanode
	 * and coordinator information is initialised properly.
	 */
	InitMultinodeExecutor(false);
#endif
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

	/*
	 * From here on spock_pause_apply_workers() has to wait for this worker.
	 * It sets its flag and then reads "applying"; do the reverse here, so
	 * that either it sees this worker or this worker sees the flag.
	 */
	MyApplyWorker->applying = true;
	pg_memory_barrier();
	maybe_pause_for_slot_creation();

	apply_work(streamConn);

	PQfinish(streamConn);

	/* Flush any pending progress before exiting */
	flush_progress_if_needed(true);

	/* We should only get here if we received sigTERM */
	proc_exit(0);
}


/* Create a new apply reply queue entry in the ApplyReplayContext */
static ApplyReplayEntry *
apply_replay_entry_create(int r, char *buf)
{
	MemoryContext		oldcontext;
	ApplyReplayEntry   *entry;

	Assert(r > 0);
	Assert(buf != NULL);

	oldcontext = MemoryContextSwitchTo(ApplyReplayContext);

	entry = (ApplyReplayEntry *)palloc(sizeof(ApplyReplayEntry));
	entry->copydata.len = r;
	entry->copydata.maxlen = -1;
	entry->copydata.cursor = 0;
	entry->copydata.data = buf;
	entry->next = NULL;

	MemoryContextSwitchTo(oldcontext);

	return entry;
}

/* Free on replay entry (unqueued message type or queue is overflowing) */
static void
apply_replay_entry_free(ApplyReplayEntry *entry)
{
	PQfreemem(entry->copydata.data);
	pfree(entry);
}

/* Free all queued messages and reset the apply replay queue */
static void
apply_replay_queue_reset(void)
{
	ApplyReplayEntry   *entry;

	for (entry = apply_replay_head; entry != NULL; entry = entry->next)
	{
		PQfreemem(entry->copydata.data);
	}

	apply_replay_head = NULL;
	apply_replay_tail = NULL;
	apply_replay_next = NULL;
	apply_replay_bytes = 0;
	apply_replay_overflow = false;

	MemoryContextReset(ApplyReplayContext);
}

/*
 * Check if we should send feedback based on message count or timeout.
 * Resets internal state if feedback is sent.
 */
static void
maybe_send_feedback(PGconn *applyconn, XLogRecPtr lsn_to_send,
					TimestampTz *last_receive_timestamp)
{
	static int w_message_count = 0;
	TimestampTz now = GetCurrentTimestamp();

	w_message_count++;

	/*
	 * Send feedback if wal_sender_timeout/2 has passed or after
	 * spock.feedback_frequency 'w' messages.
	 */
	if (TimestampDifferenceExceeds(*last_receive_timestamp, now, wal_sender_timeout / 2) ||
		w_message_count >= spock_feedback_frequency)
	{
		elog(DEBUG2, "SPOCK %s: force sending feedback after %d 'w' messages or timeout",
				MySubscription->name, w_message_count);
		/*
		 * We need to send feedback to the walsender process
		 * to avoid remote wal_sender_timeout.
		 */
		send_feedback(applyconn, lsn_to_send, now, true);
		*last_receive_timestamp = now;
		w_message_count = 0;
	}
}
