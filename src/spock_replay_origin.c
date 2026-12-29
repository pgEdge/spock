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
#include "replication/origin.h"

#include "spock.h"

/*
 * spock.replay_set_origin(origin oid)
 *
 * Set the session replication origin used to attribute subsequent writes,
 * and return the previous value so the caller can restore it.  Exception
 * replay stamps its writes with the origin of the node the change came from,
 * so the recovered rows are not decoded and sent back to that node.
 *
 * Restricted to superuser: setting the session origin directly affects how
 * writes are attributed in a multi-master mesh.
 */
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

	replorigin_session_origin = neworigin;

	PG_RETURN_OID(prev);
}
