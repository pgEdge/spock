/*-------------------------------------------------------------------------
 *
 * spock_replay_origin.c
 *	  session replication-origin control for exception replay
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "miscadmin.h"
#include "access/xact.h"
#include "replication/origin.h"
#include "utils/syscache.h"

#include "spock.h"
#include "spock_compat.h"

/*
 * Exception replay re-applies rows stored in spock.exception_log and stamps
 * the recovered writes with the origin of the node the change came from, so
 * they are not decoded and echoed back to that node, and so
 * pg_xact_commit_timestamp_origin() attributes the commit to the remote
 * change rather than to a fresh local write.
 *
 * A plain SQL session has no session replication origin attached.  Simply
 * assigning replorigin_session_origin would leave session_replication_state
 * NULL, and the next commit would crash in replorigin_session_advance()
 * (called from RecordTransactionCommit()).  The origin is therefore always
 * attached with replorigin_session_setup(), which allocates the session
 * state or fails cleanly -- for example when the origin does not exist, or
 * is already acquired by another session.
 *
 * A transaction callback restores the session afterwards:
 *
 *   - XACT_EVENT_COMMIT restores the previous origin only after the commit
 *     record (and the commit timestamp entry) were written with the replay
 *     origin still attached.  Restoring inside the replay function would
 *     stamp the commit as a local write and let last-update-wins treat the
 *     replayed row as the newest local change from then on.
 *
 *   - XACT_EVENT_ABORT detaches the origin when a replay is cancelled or
 *     times out.  PL/pgSQL's WHEN OTHERS handler does not catch
 *     query_canceled, so this is the only path that reliably runs on
 *     timeout or cancel.
 *
 * A session whose origin was attached outside this module (an apply or sync
 * worker owns its session origin for its whole lifetime) is refused:
 * re-attaching over it would tear down the worker's session state and crash
 * its next commit.
 */
static bool spock_replay_xact_cb_installed = false;
static bool spock_replay_touched = false;		/* we changed the session origin in this xact */
static bool spock_replay_session_attached = false;	/* session_replication_state allocated by us */
static RepOriginId spock_replay_prev_origin = InvalidRepOriginId;

static void
spock_replay_xact_callback(XactEvent event, void *arg)
{
	if ((event == XACT_EVENT_COMMIT ||
		 event == XACT_EVENT_PARALLEL_COMMIT ||
		 event == XACT_EVENT_ABORT ||
		 event == XACT_EVENT_PARALLEL_ABORT) &&
		spock_replay_touched)
	{
		if (spock_replay_session_attached)
		{
			replorigin_session_reset();
			spock_replay_session_attached = false;
		}
		replorigin_session_origin = spock_replay_prev_origin;
		spock_replay_touched = false;
	}
}

PG_FUNCTION_INFO_V1(spock_replay_set_origin);

Datum
spock_replay_set_origin(PG_FUNCTION_ARGS)
{
	RepOriginId neworigin = PG_GETARG_OID(0);
	RepOriginId prev = replorigin_session_origin;

	if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("must be superuser to set the session replication origin")));

	if (neworigin == InvalidRepOriginId)
	{
		/*
		 * Restore the previous origin.  Only a session origin this module
		 * attached may be detached; an apply or sync worker owns its own.
		 */
		if (spock_replay_touched)
		{
			if (spock_replay_session_attached)
			{
				replorigin_session_reset();
				spock_replay_session_attached = false;
			}
			replorigin_session_origin = InvalidRepOriginId;
			spock_replay_touched = false;
		}
		else if (replorigin_session_origin != InvalidRepOriginId)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("session replication origin was not attached by spock.replay_set_origin")));

		PG_RETURN_OID(prev);
	}

	if (neworigin == DoNotReplicateId)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("cannot replay with the reserved \"do not replicate\" origin")));

	if (replorigin_session_origin != InvalidRepOriginId &&
		!spock_replay_touched)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("session replication origin is already attached"),
				 errdetail("An apply or sync worker owns this session's origin; spock.replay_set_origin() must not replace it.")));

	if (!spock_replay_xact_cb_installed)
	{
		RegisterXactCallback(spock_replay_xact_callback, NULL);
		spock_replay_xact_cb_installed = true;
	}

	if (!spock_replay_touched)
		spock_replay_prev_origin = prev;
	spock_replay_touched = true;

	/*
	 * Fail cleanly on an origin that does not exist.  replorigin_by_oid()
	 * has version-dependent signatures and replorigin_session_setup() does
	 * not validate existence (it allocates in-memory state for any oid), so
	 * check the catalog directly via the stable REPLORIGIDENT syscache.
	 */
	{
		HeapTuple	tuple;

		tuple = SearchSysCache1(REPLORIGIDENT, ObjectIdGetDatum(neworigin));
		if (!HeapTupleIsValid(tuple))
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_OBJECT),
					 errmsg("replication origin with OID %u does not exist",
							neworigin)));
		ReleaseSysCache(tuple);
	}

	/* Switching between the origins of successive replayed rows. */
	if (spock_replay_session_attached)
	{
		replorigin_session_reset();
		spock_replay_session_attached = false;
	}

	replorigin_session_setup(neworigin);
	spock_replay_session_attached = true;
	replorigin_session_origin = neworigin;

	PG_RETURN_OID(prev);
}
