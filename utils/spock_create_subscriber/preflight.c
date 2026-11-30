/*-------------------------------------------------------------------------
 *
 * preflight.c
 *		The bidirectional join's checks on the source and its peers: replication sets, mesh health and readiness.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres_fe.h"

#include <time.h>
#include <unistd.h>

#include "libpq-fe.h"
#include "pqexpbuffer.h"

#include "spock_create_subscriber.h"

/*
 * Seconds the outbound-drain wait tolerates without any slot making progress
 * before it gives up.
 */
#define OUTBOUND_DRAIN_STALL_SECS 30

/*
 * Build a canonical, comparable fingerprint of one replication set as
 * defined by its owning node: operation flags, each member table (sorted,
 * with column list, row filter, and schema), then each member sequence
 * (sorted).  Scoped by node_id since spock.replication_set is keyed
 * UNIQUE(set_nodeid, set_name) -- a set replicated via DDL becomes the
 * replaying node's own row, not an echo.  selected_filter restricts this
 * to sets actually referenced by a subscription's sub_replication_sets,
 * since unused/scratch repsets can legitimately differ between nodes.
 */
void
compute_repset_fingerprints(PGconn *conn, Oid node_id, const char *selected_filter,
							RepsetFingerprintEntry **out, int *nout)
{
	PGresult   *res;
	RepsetFingerprintEntry *entries;
	int			n;
	int			i;
	PQExpBuffer query = createPQExpBuffer();

	/*
	 * regclass::text, regtype::text and pg_get_expr() leave out the schema of
	 * whatever the session's search_path makes visible, so two nodes whose
	 * role or database settings differ would print the same table under
	 * different names, and a.t on one node and public.t on another could both
	 * print as t.  Fingerprint under an empty search_path, for this one
	 * transaction.
	 */
	res = debug_exec(conn, "BEGIN; SET LOCAL search_path = ''");
	if (PQresultStatus(res) != PGRES_COMMAND_OK)
		die(_("could not set the search_path for the fingerprint: %s\n"),
			PQerrorMessage(conn));
	PQclear(res);

	printfPQExpBuffer(query,
					  "SELECT set_name, replicate_insert, replicate_update,"
					  " replicate_delete, replicate_truncate"
					  " FROM spock.replication_set WHERE set_nodeid = %u"
					  " AND (%s)"
					  " ORDER BY set_name", node_id, selected_filter);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		destroyPQExpBuffer(query);
		die(_("could not fingerprint replication sets: %s\n"), PQerrorMessage(conn));
	}

	n = PQntuples(res);
	entries = pg_malloc0(n * sizeof(RepsetFingerprintEntry));

	for (i = 0; i < n; i++)
	{
		PQExpBuffer fp = createPQExpBuffer();
		PGresult   *tres;
		PGresult   *sres;
		int			j;

		entries[i].set_name = pg_strdup(PQgetvalue(res, i, 0));
		appendPQExpBuffer(fp, "flags=%s%s%s%s;",
						  PQgetvalue(res, i, 1)[0] == 't' ? "i" : "",
						  PQgetvalue(res, i, 2)[0] == 't' ? "u" : "",
						  PQgetvalue(res, i, 3)[0] == 't' ? "d" : "",
						  PQgetvalue(res, i, 4)[0] == 't' ? "t" : "");

		printfPQExpBuffer(query,
						  "SELECT rts.set_reloid::regclass::text, rts.set_att_list,"
						  " pg_get_expr(rts.set_row_filter, rts.set_reloid)"
						  " FROM spock.replication_set_table rts"
						  " JOIN spock.replication_set rs ON rts.set_id = rs.set_id"
						  " WHERE rs.set_nodeid = %u AND rs.set_name = %s"
						  " ORDER BY rts.set_reloid::regclass::text",
						  node_id,
						  PQescapeLiteral(conn, entries[i].set_name, strlen(entries[i].set_name)));
		tres = debug_exec(conn, query->data);
		if (PQresultStatus(tres) != PGRES_TUPLES_OK)
		{
			PQclear(tres);
			PQclear(res);
			destroyPQExpBuffer(query);
			destroyPQExpBuffer(fp);
			die(_("could not fingerprint table memberships for set \"%s\": %s\n"),
				entries[i].set_name, PQerrorMessage(conn));
		}

		for (j = 0; j < PQntuples(tres); j++)
		{
			char	   *qualified_table = pg_strdup(PQgetvalue(tres, j, 0));
			PGresult   *cres;
			PQExpBuffer schema_query = createPQExpBuffer();
			int			k;

			appendPQExpBuffer(fp, "tbl=%s|cols=%s|filter=%s|schema=(",
							  qualified_table,
							  PQgetisnull(tres, j, 1) ? "*" : PQgetvalue(tres, j, 1),
							  PQgetisnull(tres, j, 2) ? "-" : PQgetvalue(tres, j, 2));

			/*
			 * Schema fingerprint: relation kind and replica identity, then
			 * per-column name, type, typmod (varchar(10) vs varchar(100) is
			 * otherwise invisible), collation, nullability, and
			 * generated/identity status -- so a divergent column or relation
			 * definition is caught even if repset membership itself matches.
			 */
			printfPQExpBuffer(schema_query,
							  "SELECT relkind::text, relreplident::text"
							  " FROM pg_class WHERE oid = %s::regclass",
							  PQescapeLiteral(conn, qualified_table, strlen(qualified_table)));
			cres = debug_exec(conn, schema_query->data);
			if (PQresultStatus(cres) != PGRES_TUPLES_OK || PQntuples(cres) != 1)
			{
				PQclear(cres);
				PQclear(tres);
				PQclear(res);
				destroyPQExpBuffer(schema_query);
				destroyPQExpBuffer(query);
				destroyPQExpBuffer(fp);
				die(_("could not fingerprint relation kind of \"%s\": %s\n"),
					qualified_table, PQerrorMessage(conn));
			}
			appendPQExpBuffer(fp, "relkind=%s|replident=%s|",
							  PQgetvalue(cres, 0, 0), PQgetvalue(cres, 0, 1));
			PQclear(cres);

			printfPQExpBuffer(schema_query,
							  "SELECT a.attname, a.atttypid::regtype::text, a.atttypmod,"
							  " a.attnotnull, a.attidentity, a.attgenerated,"
							  " COALESCE(co.collname, '')"
							  " FROM pg_attribute a"
							  " LEFT JOIN pg_collation co ON co.oid = a.attcollation"
							  " WHERE a.attrelid = %s::regclass AND a.attnum > 0"
							  " AND NOT a.attisdropped ORDER BY a.attnum",
							  PQescapeLiteral(conn, qualified_table, strlen(qualified_table)));
			cres = debug_exec(conn, schema_query->data);
			destroyPQExpBuffer(schema_query);
			if (PQresultStatus(cres) != PGRES_TUPLES_OK)
			{
				PQclear(cres);
				PQclear(tres);
				PQclear(res);
				destroyPQExpBuffer(query);
				destroyPQExpBuffer(fp);
				die(_("could not fingerprint schema of \"%s\": %s\n"),
					qualified_table, PQerrorMessage(conn));
			}
			for (k = 0; k < PQntuples(cres); k++)
				appendPQExpBuffer(fp, "%s%s:%s:%s:notnull=%s:ident=%s:gen=%s:coll=%s",
								  k > 0 ? "," : "",
								  PQgetvalue(cres, k, 0),
								  PQgetvalue(cres, k, 1),
								  PQgetvalue(cres, k, 2),
								  PQgetvalue(cres, k, 3),
								  PQgetvalue(cres, k, 4),
								  PQgetvalue(cres, k, 5),
								  PQgetvalue(cres, k, 6));
			appendPQExpBufferStr(fp, ");");
			PQclear(cres);
			pg_free(qualified_table);
		}
		PQclear(tres);

		printfPQExpBuffer(query,
						  "SELECT rss.set_seqoid::regclass::text"
						  " FROM spock.replication_set_seq rss"
						  " JOIN spock.replication_set rs ON rss.set_id = rs.set_id"
						  " WHERE rs.set_nodeid = %u AND rs.set_name = %s"
						  " ORDER BY rss.set_seqoid::regclass::text",
						  node_id,
						  PQescapeLiteral(conn, entries[i].set_name, strlen(entries[i].set_name)));
		sres = debug_exec(conn, query->data);
		if (PQresultStatus(sres) != PGRES_TUPLES_OK)
		{
			PQclear(sres);
			PQclear(res);
			destroyPQExpBuffer(query);
			destroyPQExpBuffer(fp);
			die(_("could not fingerprint sequence memberships for set \"%s\": %s\n"),
				entries[i].set_name, PQerrorMessage(conn));
		}
		for (j = 0; j < PQntuples(sres); j++)
			appendPQExpBuffer(fp, "seq=%s;", PQgetvalue(sres, j, 0));
		PQclear(sres);

		entries[i].fingerprint = pg_strdup(fp->data);
		destroyPQExpBuffer(fp);
	}
	PQclear(res);
	destroyPQExpBuffer(query);

	PQclear(debug_exec(conn, "COMMIT"));

	*out = entries;
	*nout = n;
}

void
free_repset_fingerprints(RepsetFingerprintEntry *entries, int n)
{
	int			i;

	for (i = 0; i < n; i++)
	{
		pg_free(entries[i].set_name);
		pg_free(entries[i].fingerprint);
	}
	pg_free(entries);
}

/*
 * Return a comma-separated list of every replication set actually
 * referenced by conn's own subscriptions (sub_replication_sets), rather
 * than every set that happens to exist locally.  A --bidirectional join
 * uses this to make the joining node inherit the sets already in use by
 * the cluster it's joining, instead of accepting a separately specified
 * list that could diverge from what check_replication_set_equivalence()
 * (just below, via the identical query) validates.  Caller frees the
 * result.
 */
char *
get_source_mesh_replication_sets(PGconn *conn)
{
	PGresult   *res;
	PQExpBuffer list;
	char	   *result;
	int			i;

	/*
	 * The joining node selects one list of sets on every subscription, so
	 * every edge of the source must already select the same list: the
	 * forwarded path (peer -> source -> joining node) uses the source's
	 * selection of each peer, the direct path the joining node's.
	 */
	res = debug_exec(conn,
					 "SELECT DISTINCT array_to_string(ARRAY(SELECT unnest(sub_replication_sets)"
					 " ORDER BY 1), ',') FROM spock.subscription ORDER BY 1");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not determine the cluster's replication sets: %s\n"),
			PQerrorMessage(conn));
	}
	if (PQntuples(res) > 1)
	{
		list = createPQExpBuffer();
		for (i = 0; i < PQntuples(res); i++)
			appendPQExpBuffer(list, "%s{%s}", i > 0 ? ", " : "", PQgetvalue(res, i, 0));
		PQclear(res);
		die(_("the source's subscriptions do not all select the same replication "
			  "sets (%s); a bidirectional join requires them to match\n"),
			list->data);
	}
	PQclear(res);

	res = debug_exec(conn,
					 "SELECT DISTINCT s FROM spock.subscription,"
					 " unnest(sub_replication_sets) AS s ORDER BY 1");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not determine the cluster's replication sets: %s\n"),
			PQerrorMessage(conn));
	}
	if (PQntuples(res) == 0)
	{
		PQclear(res);
		die(_("no subscription references any replication set; cannot "
			  "determine which replication sets to use\n"));
	}

	list = createPQExpBuffer();
	for (i = 0; i < PQntuples(res); i++)
	{
		/*
		 * the list is passed on comma-separated, so a comma cannot be told
		 * apart
		 */
		if (strchr(PQgetvalue(res, i, 0), ',') != NULL)
		{
			char	   *name = pg_strdup(PQgetvalue(res, i, 0));

			PQclear(res);
			die(_("replication set \"%s\" has a comma in its name, which "
				  "--bidirectional does not support\n"), name);
		}
		appendPQExpBuffer(list, "%s%s", i > 0 ? "," : "", PQgetvalue(res, i, 0));
	}
	PQclear(res);

	result = pg_strdup(list->data);
	destroyPQExpBuffer(list);
	return result;
}

/*
 * Build a SQL boolean expression ("set_name IN (...)") over the union of
 * every replication set actually referenced by conn's own subscriptions
 * (sub_replication_sets), rather than every set that happens to exist
 * locally.  Caller frees the result.
 */
char *
build_selected_set_name_filter(PGconn *conn)
{
	PGresult   *res;
	PQExpBuffer filter;
	char	   *result;
	int			i;

	res = debug_exec(conn,
					 "SELECT DISTINCT s FROM spock.subscription,"
					 " unnest(sub_replication_sets) AS s ORDER BY 1");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not determine selected replication sets: %s\n"), PQerrorMessage(conn));
	}
	if (PQntuples(res) == 0)
	{
		PQclear(res);
		die(_("no subscription references any replication set; cannot "
			  "verify replication-set equivalence\n"));
	}

	filter = createPQExpBuffer();
	appendPQExpBufferStr(filter, "set_name IN (");
	for (i = 0; i < PQntuples(res); i++)
	{
		char	   *name = PQgetvalue(res, i, 0);

		appendPQExpBuffer(filter, "%s%s", i > 0 ? ", " : "",
						  PQescapeLiteral(conn, name, strlen(name)));
	}
	appendPQExpBufferStr(filter, ")");
	PQclear(res);

	result = pg_strdup(filter->data);
	destroyPQExpBuffer(filter);
	return result;
}

/*
 * Validate the actual directed subscription graph from one node's own
 * catalog, not just a count: exactly one healthy (status = 'replicating')
 * subscription from every other node in the set, no self-reference, no
 * edge from outside the set, and no duplicate edge from the same origin
 * regardless of status.
 */
void
check_mesh_edges(PGconn *conn, const char *this_node_name,
				 char **all_names, int total_nodes)
{
	PGresult   *res;
	bool	   *healthy;
	int		   *edge_count;
	int			i;

	/*
	 * spock.sub_show_status() (not raw sub_enabled) so "enabled" also means
	 * "actually replicating" -- a worker that's down or still initializing
	 * must not satisfy the mesh.
	 */
	res = debug_exec(conn, "SELECT provider_node, status FROM spock.sub_show_status()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not check subscription topology on \"%s\": %s"),
			this_node_name, PQerrorMessage(conn));
	}

	healthy = pg_malloc0(total_nodes * sizeof(bool));
	edge_count = pg_malloc0(total_nodes * sizeof(int));

	for (i = 0; i < PQntuples(res); i++)
	{
		const char *origin_name = PQgetvalue(res, i, 0);
		const char *status = PQgetvalue(res, i, 1);
		int			idx = -1;
		int			k;

		if (strcmp(origin_name, this_node_name) == 0)
			die(_("node \"%s\" has a subscription whose origin is itself; "
				  "corrupt or misconfigured topology"), this_node_name);

		for (k = 0; k < total_nodes; k++)
		{
			if (strcmp(all_names[k], origin_name) == 0)
			{
				idx = k;
				break;
			}
		}
		if (idx == -1)
			die(_("node \"%s\" has a subscription from \"%s\", which is not "
				  "part of the discovered node set; partial-mesh or "
				  "unknown-node topologies are not supported"),
				this_node_name, origin_name);

		/*
		 * Count regardless of status: an extra disabled duplicate from the
		 * same origin is still a duplicate edge.
		 */
		edge_count[idx]++;
		if (edge_count[idx] > 1)
			die(_("node \"%s\" has more than one subscription from \"%s\" "
				  "(status \"%s\"); duplicate edges are not supported"),
				this_node_name, origin_name, status);

		if (strcmp(status, "replicating") == 0)
			healthy[idx] = true;
	}
	PQclear(res);

	for (i = 0; i < total_nodes; i++)
	{
		if (strcmp(all_names[i], this_node_name) == 0)
			continue;			/* skip self */
		if (!healthy[i])
		{
			pg_free(healthy);
			pg_free(edge_count);
			die(_("node \"%s\" has no healthy (status = 'replicating') "
				  "subscription from \"%s\"; full-mesh topology of live "
				  "replication is required for bidirectional join"),
				this_node_name, all_names[i]);
		}
	}
	pg_free(healthy);
	pg_free(edge_count);
}

/*
 * The join reads pg_replication_origin_status, creates replication slots and
 * runs spock functions on every node it touches, which takes a superuser.
 * Find out before the first side effect instead of in the middle of the
 * cutover.  Checked before anything that calls a spock function, so the
 * answer is this one, not "permission denied for schema spock".
 */
void
check_node_superuser(PGconn *conn, const char *node_label)
{
	PGresult   *res;

	res = debug_exec(conn,
					 "SELECT rolsuper, current_user FROM pg_roles"
					 " WHERE rolname = current_user");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		die(_("could not check the privileges of the connecting role on \"%s\": %s"),
			node_label, PQerrorMessage(conn));
	if (strcmp(PQgetvalue(res, 0, 0), "t") != 0)
	{
		char	   *role = pg_strdup(PQgetvalue(res, 0, 1));

		PQclear(res);
		die(_("role \"%s\" on \"%s\" is not a superuser; the join reads "
			  "pg_replication_origin_status, creates replication slots and "
			  "runs spock functions there, so it needs one"),
			role, node_label);
	}
	PQclear(res);
}

/*
 * Confirm the peer identifies itself as the name it was discovered
 * under, so a node-name collision or wrong DSN can't silently validate
 * the mesh against the wrong node.
 */
void
check_peer_identity(PGconn *peer_conn, const char *expected_name)
{
	PGresult   *res;

	check_node_superuser(peer_conn, expected_name);

	res = debug_exec(peer_conn, "SELECT node_name FROM spock.node_info()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("could not verify identity of peer \"%s\": %s"),
			expected_name, PQerrorMessage(peer_conn));
	}
	if (strcmp(PQgetvalue(res, 0, 0), expected_name) != 0)
	{
		char	   *actual_name = pg_strdup(PQgetvalue(res, 0, 0));

		PQclear(res);
		die(_("peer discovered as \"%s\" identifies itself as \"%s\" once "
			  "connected; node-name/identity mismatch, refusing to trust "
			  "this topology\n"), expected_name, actual_name);
	}
	PQclear(res);
}

/*
 * Read-only checks that a node taking part in the join can still do its share
 * of it, so a problem surfaces before the first side effect rather than after
 * the base backup.  Peers' slots and the reverse subscriptions are created
 * only after the backup and promotion, where a failure costs a full re-copy.
 *
 * slots_needed/senders_needed/workers_needed are the logical slots, walsenders
 * and background workers the join will add on this node; reverse_sub_name must not exist already (left behind
 * by an earlier attempt, it would make creating the reverse subscription
 * fail); peer_slot_name, if not NULL, is the slot the join will create here
 * and must not exist.
 */
void
check_node_ready_for_join(PGconn *conn, const char *node_label,
						  int slots_needed, int senders_needed,
						  int workers_needed,
						  const char *subscriber_name,
						  const char *reverse_sub_name, const char *peer_slot_name)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			free_slots;
	int			free_senders;
	int			free_workers;

	check_node_superuser(conn, node_label);

	res = debug_exec(conn, "SHOW wal_level");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not check wal_level on \"%s\": %s"),
			node_label, PQerrorMessage(conn));
	if (strcmp(PQgetvalue(res, 0, 0), "logical") != 0)
		die(_("wal_level is \"%s\" on \"%s\"; it must be \"logical\""),
			PQgetvalue(res, 0, 0), node_label);
	PQclear(res);

	res = debug_exec(conn,
					 "SELECT current_setting('max_replication_slots')::int"
					 "       - (SELECT count(*) FROM pg_replication_slots),"
					 "       current_setting('max_wal_senders')::int"
					 "       - (SELECT count(*) FROM pg_stat_replication)");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		die(_("could not check replication capacity on \"%s\": %s"),
			node_label, PQerrorMessage(conn));
	free_slots = atoi(PQgetvalue(res, 0, 0));
	free_senders = atoi(PQgetvalue(res, 0, 1));
	PQclear(res);
	if (free_slots < slots_needed)
		die(_("\"%s\" has %d free replication slot(s) but the join needs %d; "
			  "raise max_replication_slots there"),
			node_label, free_slots, slots_needed);
	if (free_senders < senders_needed)
		die(_("\"%s\" has %d free WAL sender(s) but the join needs %d; "
			  "raise max_wal_senders there"),
			node_label, free_senders, senders_needed);

	/*
	 * Each reverse subscription is an apply worker, and a background worker
	 * that cannot be registered is only logged: the subscription stays down
	 * and the join waits for it.  Count what holds a slot of
	 * max_worker_processes -- every backend that is not a client backend, an
	 * autovacuum or WAL process or another auxiliary one.
	 */
	res = debug_exec(conn,
					 "SELECT current_setting('max_worker_processes')::int"
					 "       - (SELECT count(*) FROM pg_stat_activity"
					 "          WHERE backend_type NOT IN ("
					 "'client backend', 'autovacuum worker', 'autovacuum launcher',"
					 " 'walsender', 'walreceiver', 'walsummarizer', 'archiver',"
					 " 'checkpointer', 'background writer', 'walwriter', 'startup',"
					 " 'standalone backend', 'io worker', 'slotsync worker'))");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		die(_("could not check background worker capacity on \"%s\": %s"),
			node_label, PQerrorMessage(conn));
	free_workers = atoi(PQgetvalue(res, 0, 0));
	PQclear(res);
	if (free_workers < workers_needed)
		die(_("\"%s\" has %d free background worker slot(s) but the join needs "
			  "%d (one apply worker per database); raise max_worker_processes "
			  "there"),
			node_label, free_workers, workers_needed);

	{
		char	   *lit = PQescapeLiteral(conn, reverse_sub_name,
										  strlen(reverse_sub_name));

		if (lit == NULL)
			die(_("out of memory"));
		printfPQExpBuffer(query,
						  "SELECT 1 FROM spock.subscription WHERE sub_name = %s",
						  lit);
		PQfreemem(lit);
	}
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not check for an existing subscription \"%s\" on \"%s\": %s"),
			reverse_sub_name, node_label, PQerrorMessage(conn));
	if (PQntuples(res) > 0)
		die(_("subscription \"%s\" already exists on \"%s\", probably left "
			  "behind by an earlier join attempt; drop it (or run --cleanup) "
			  "and retry"), reverse_sub_name, node_label);
	PQclear(res);

	/*
	 * A node row for the new node (spock.sub_drop() removes the one of its
	 * last subscription, so this is left by hand or by a crash) makes
	 * creating the reverse subscription fail after promotion when its address
	 * differs from the new node's.  No node of that name may be known yet.
	 */
	{
		char	   *lit = PQescapeLiteral(conn, subscriber_name,
										  strlen(subscriber_name));

		if (lit == NULL)
			die(_("out of memory"));
		printfPQExpBuffer(query,
						  "SELECT 1 FROM spock.node WHERE node_name = %s", lit);
		PQfreemem(lit);
	}
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not check for an existing node \"%s\" on \"%s\": %s"),
			subscriber_name, node_label, PQerrorMessage(conn));
	if (PQntuples(res) > 0)
		die(_("a spock node named \"%s\" is already known on \"%s\", "
			  "probably left behind by an earlier join attempt; remove it "
			  "(spock.node and spock.node_interface) and retry"),
			subscriber_name, node_label);
	PQclear(res);

	if (peer_slot_name != NULL && replication_slot_exists(conn, peer_slot_name))
		die(_("replication slot \"%s\" already exists on \"%s\"; it was not "
			  "created by this run, drop it and retry"),
			peer_slot_name, node_label);

	destroyPQExpBuffer(query);
}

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

/*
 * The new node does not exist yet, so no server may be listening at
 * --subscriber-dsn.  If one is, the DSN points at the source or at some other
 * server (or the port is taken), which would otherwise only be noticed after
 * the backup, when the new node fails to start or the sysid comparison fails.
 *
 * PQping() is used rather than a real connection: it reports a server that
 * answers even when it would refuse our login (wrong password, no pg_hba
 * entry, unknown role), which is still a server in the way.  Only
 * PQPING_NO_RESPONSE means the address is free.
 */
void
check_subscriber_dsn_unused(const char *sub_connstr)
{
	PQExpBuffer dsn = createPQExpBuffer();
	PGPing		status;

	/* sub_connstr is key=value form (see get_connstr()); the last key wins */
	printfPQExpBuffer(dsn, "%s connect_timeout=5", sub_connstr);
	status = PQping(dsn->data);
	destroyPQExpBuffer(dsn);

	if (status == PQPING_NO_ATTEMPT)
		die(_("--subscriber-dsn (\"%s\") is not a usable connection string\n"),
			redacted_connstr(sub_connstr));
	if (status != PQPING_NO_RESPONSE)
		die(_("a server is already listening at --subscriber-dsn "
			  "(\"%s\"); it must be the address of the new node, which does "
			  "not exist yet -- not the source or another server\n"),
			redacted_connstr(sub_connstr));
}

/*
 * Verify Spock version on conn (the source or a peer): an old apply
 * worker would advance the wrong-named origin, so this must be checked
 * everywhere up front, not just on the source.
 */
void
check_spock_version_at_least_6(PGconn *conn, const char *node_label)
{
	PGresult   *res;

	res = debug_exec(conn, "SELECT extversion FROM pg_extension WHERE extname = 'spock'");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not query Spock extension version on \"%s\": %s"),
			node_label, PQerrorMessage(conn));
	}
	if (PQntuples(res) == 0)
	{
		PQclear(res);
		die(_("Spock extension is not installed on \"%s\""), node_label);
	}
	{
		const char *ver = PQgetvalue(res, 0, 0);
		int			major = 0;

		/*
		 * die() exits immediately -- ver points inside res, so it must not be
		 * PQclear()'d first (that would be a use-after-free when die()'s own
		 * formatting reads ver).
		 */
		if (sscanf(ver, "%d.", &major) < 1)
			die(_("could not parse Spock version \"%s\" on \"%s\""), ver, node_label);
		if (major < 6)
			die(_("Spock version %s on \"%s\" is too old for bidirectional "
				  "join; require >= 6.0.0"), ver, node_label);
	}
	PQclear(res);
}

/*
 * Wait until every outbound spock slot of the source has confirmed the WAL
 * position the source has reached right now.
 *
 * Comparing each slot with the current WAL position instead would never pass
 * on a source that is being written to: a slot is always a little behind the
 * end of WAL, and one background record is enough to fail the check at any
 * instant.  Fixing the target once means later WAL cannot matter, so a source
 * under steady load passes as soon as its peers have caught up with the target,
 * while a slot that stops advancing (a disabled or broken peer subscription, a
 * slot left behind by an earlier attempt) is still rejected after
 * OUTBOUND_DRAIN_STALL_SECS without progress.  This runs before the base
 * backup, so waiting here costs nothing and rejecting here wastes nothing.
 *
 * ignore_slots are the slots this run is about to create on the source, one
 * for each database.  One left behind by an earlier attempt never advances,
 * and --drop-slot-if-exists replaces it, so it must not count as pending work
 * (without the option the run is rejected before this point).
 */
void
wait_for_outbound_drain(PGconn *conn, char **ignore_slots, int num_ignore)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *target;
	char	   *target_lit;
	PQExpBuffer ignore_list = createPQExpBuffer();
	int			prev_count = -1;
	double		prev_total = -1;
	time_t		last_progress = time(NULL);
	bool		announced = false;
	int			k;

	res = debug_exec(conn, "SELECT pg_current_wal_lsn()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		die(_("could not read the source's WAL position: %s"),
			PQerrorMessage(conn));
	target = pg_strdup(PQgetvalue(res, 0, 0));
	PQclear(res);

	target_lit = PQescapeLiteral(conn, target, strlen(target));
	if (target_lit == NULL)
		die(_("out of memory"));
	appendPQExpBufferStr(ignore_list, "ARRAY[''");
	for (k = 0; k < num_ignore; k++)
	{
		char	   *lit = PQescapeLiteral(conn, ignore_slots[k],
										  strlen(ignore_slots[k]));

		if (lit == NULL)
			die(_("out of memory"));
		appendPQExpBuffer(ignore_list, ", %s", lit);
		PQfreemem(lit);
	}
	appendPQExpBufferStr(ignore_list, "]::text[]");
	printfPQExpBuffer(query,
					  "SELECT slot_name, active,"
					  " pg_wal_lsn_diff(%s::pg_lsn, confirmed_flush_lsn)"
					  " FROM pg_replication_slots"
					  " WHERE slot_type = 'logical' AND plugin = 'spock_output'"
					  " AND slot_name::text <> ALL(%s)"
					  " AND (confirmed_flush_lsn IS NULL"
					  "      OR confirmed_flush_lsn < %s::pg_lsn)"
					  " ORDER BY slot_name",
					  target_lit, ignore_list->data, target_lit);
	PQfreemem(target_lit);
	destroyPQExpBuffer(ignore_list);

	for (;;)
	{
		int			n;
		double		total = 0;
		int			i;

		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
			die(_("could not check replication slot lag: %s"),
				PQerrorMessage(conn));
		n = PQntuples(res);
		if (n == 0)
		{
			PQclear(res);
			break;
		}

		for (i = 0; i < n; i++)
			if (!PQgetisnull(res, i, 2))
				total += strtod(PQgetvalue(res, i, 2), NULL);

		/* progress: fewer slots behind, or fewer bytes behind in total */
		if (prev_count < 0 || n < prev_count || total < prev_total)
			last_progress = time(NULL);
		prev_count = n;
		prev_total = total;

		if (!announced)
		{
			print_msg(VERBOSITY_NORMAL,
					  _("Waiting for %d outbound replication slot(s) to confirm "
						"the changes committed up to %s ...\n"), n, target);
			announced = true;
		}

		if (time(NULL) - last_progress >= OUTBOUND_DRAIN_STALL_SECS)
		{
			PQExpBuffer list = createPQExpBuffer();

			for (i = 0; i < n; i++)
				appendPQExpBuffer(list, "%s%s (%s)", i > 0 ? ", " : "",
								  PQgetvalue(res, i, 0),
								  strcmp(PQgetvalue(res, i, 1), "t") == 0 ?
								  "active" : "inactive");
			PQclear(res);
			die(_("source has unreplicated changes pending to an existing peer: "
				  "no progress for %d seconds on %s; wait for replication to "
				  "drain before joining"),
				OUTBOUND_DRAIN_STALL_SECS, list->data);
		}
		PQclear(res);

		sleep(1);
		die_if_time_to_stop();
	}

	pg_free(target);
	destroyPQExpBuffer(query);
}

/*
 * The physical backup copies the whole instance, so every database on the
 * source that has spock configured must be one of those being joined; an
 * unlisted one would arrive on the new node with the source's spock state and
 * never be stripped.  Checked against actual spock configuration, not
 * --databases/--provider-dsn, since the instance can host other unrelated
 * databases.  Fails closed: any database we cannot inspect aborts the run
 * rather than being treated as spock-free.  datallowconn is not used to skip
 * databases -- a database with connections disabled can still hold spock
 * catalog state -- only true templates are excluded.
 */
void
check_spock_databases_listed(PGconn *conn, const char *base_prov_connstr,
							 char **listed, int num_listed)
{
	PGresult   *res;
	int			i;
	int			j;
	PQExpBuffer others = createPQExpBuffer();
	int			other_count = 0;

	res = debug_exec(conn, "SELECT datname FROM pg_database WHERE NOT datistemplate");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not list databases on source: %s\n"), PQerrorMessage(conn));
	}

	for (i = 0; i < PQntuples(res); i++)
	{
		char	   *dbname = pg_strdup(PQgetvalue(res, i, 0));
		char	   *db_connstr;
		PGconn	   *db_conn;
		PGresult   *ext_res;
		PGresult   *node_res;

		for (j = 0; j < num_listed; j++)
			if (strcmp(dbname, listed[j]) == 0)
				break;
		if (j < num_listed)
		{
			pg_free(dbname);
			continue;
		}

		db_connstr = get_connstr((char *) base_prov_connstr, dbname);
		db_conn = PQconnectdb(db_connstr);
		if (PQstatus(db_conn) != CONNECTION_OK)
		{
			char	   *errmsg = pg_strdup(PQerrorMessage(db_conn));

			PQfinish(db_conn);
			PQclear(res);
			die(_("--bidirectional requires proving no unlisted database on the "
				  "source has spock configured, but could not connect to "
				  "\"%s\" to check: %s\n"), dbname, errmsg);
		}

		ext_res = debug_exec(db_conn, "SELECT 1 FROM pg_extension WHERE extname = 'spock'");
		if (PQresultStatus(ext_res) != PGRES_TUPLES_OK)
		{
			char	   *errmsg = pg_strdup(PQerrorMessage(db_conn));

			PQclear(ext_res);
			PQfinish(db_conn);
			PQclear(res);
			die(_("--bidirectional requires proving no unlisted database on the "
				  "source has spock configured, but could not query \"%s\": "
				  "%s\n"), dbname, errmsg);
		}

		if (PQntuples(ext_res) > 0)
		{
			node_res = debug_exec(db_conn, "SELECT 1 FROM spock.local_node");
			if (PQresultStatus(node_res) != PGRES_TUPLES_OK)
			{
				char	   *errmsg = pg_strdup(PQerrorMessage(db_conn));

				PQclear(node_res);
				PQclear(ext_res);
				PQfinish(db_conn);
				PQclear(res);
				die(_("--bidirectional requires proving no unlisted database on "
					  "the source has spock configured, but could not query "
					  "spock.local_node in \"%s\": %s\n"), dbname, errmsg);
			}

			if (PQntuples(node_res) > 0)
			{
				appendPQExpBuffer(others, "%s%s", other_count ? ", " : "", dbname);
				other_count++;
			}
			PQclear(node_res);
		}
		PQclear(ext_res);
		PQfinish(db_conn);
		pg_free(dbname);
	}
	PQclear(res);

	if (other_count > 0)
		die(_("--bidirectional requires every spock-configured database on "
			  "the source instance to be joined; also found spock configured "
			  "on: %s\nName them with --databases, or remove spock from "
			  "them.\n"),
			others->data);

	destroyPQExpBuffer(others);
}
