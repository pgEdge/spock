/*-------------------------------------------------------------------------
 *
 * preflight.c
 *		Checks spock_create_subscriber makes on the source before it takes a
 *		base backup.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres_fe.h"

#include "libpq-fe.h"
#include "pqexpbuffer.h"

#include "spock_create_subscriber.h"

/*
 * A physical base backup copies native (non-spock) logical subscriptions
 * too, which DROP EXTENSION spock doesn't touch.  Once n3 is promoted and
 * restarted, an enabled native subscription would start consuming from
 * its provider as a second, unintended consumer.  pg_subscription is a
 * shared catalog, so one query sees every database's rows.
 */
void
check_no_native_subscriptions(PGconn *conn)
{
	PGresult   *res;

	res = debug_exec(conn,
					 "SELECT s.subname, d.datname"
					 " FROM pg_subscription s"
					 " JOIN pg_database d ON d.oid = s.subdbid"
					 " WHERE s.subenabled");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not check for native logical subscriptions on the "
			  "source instance: %s\n"), PQerrorMessage(conn));
	}

	if (PQntuples(res) > 0)
	{
		PQExpBuffer list = createPQExpBuffer();
		int			i;

		for (i = 0; i < PQntuples(res); i++)
			appendPQExpBuffer(list, "\n  - %s (database %s)",
							  PQgetvalue(res, i, 0), PQgetvalue(res, i, 1));

		PQclear(res);
		die(_("the source must have no enabled native (non-spock) logical "
			  "subscriptions anywhere on its instance -- a physical "
			  "backup would copy them, and they would start consuming on "
			  "the new node as an unintended second consumer once "
			  "promoted: %s\nDisable or drop these subscriptions before "
			  "retrying.\n"), list->data);
	}
	PQclear(res);
}
