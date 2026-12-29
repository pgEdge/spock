/*-------------------------------------------------------------------------
 *
 * spock_functions.c
 *		spock SQL visible interfaces
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "access/commit_ts.h"
#include "access/genam.h"
#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/relation.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "access/tupconvert.h"
#include "access/xact.h"
#include "access/xlog.h"
#include "access/xlogrecovery.h"
#include "access/xlogutils.h"

#include "catalog/catalog.h"
#include "catalog/dependency.h"
#include "catalog/heap.h"
#include "catalog/indexing.h"
#include "catalog/namespace.h"
#include "catalog/pg_authid_d.h"
#include "catalog/pg_depend.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_type.h"

#include "commands/dbcommands.h"
#include "commands/defrem.h"
#include "commands/event_trigger.h"
#include "commands/extension.h"
#if PG_VERSION_NUM >= 180000
#include "commands/publicationcmds.h"
#endif

#include "executor/spi.h"

#include "funcapi.h"

#include "miscadmin.h"

#include "nodes/bitmapset.h"
#include "nodes/makefuncs.h"

#include "pgtime.h"

#include "parser/parse_coerce.h"
#include "parser/parse_collate.h"
#include "parser/parse_expr.h"
#include "parser/parse_relation.h"

#include "replication/logical.h"
#include "replication/message.h"
#include "replication/origin.h"
#include "replication/reorderbuffer.h"
#include "replication/slot.h"

#include "storage/ipc.h"
#include "storage/latch.h"
#include "storage/lmgr.h"
#include "storage/proc.h"

#include "tcop/tcopprot.h"

#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/catcache.h"
#include "utils/fmgroids.h"
#include "utils/inval.h"
#include "utils/json.h"
#include "utils/jsonb.h"
#include "utils/guc.h"
#if PG_VERSION_NUM >= 160000
#include "utils/guc_hooks.h"
#endif
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/pg_lsn.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"

#include "pgstat.h"

#include "spock_apply.h"
#include "spock_conflict.h"
#if PG_VERSION_NUM >= 180000
#include "spock_conflict_stat.h"
#endif
#include "spock_dependency.h"
#include "spock_executor.h"
#include "spock_monitor.h"
#include "spock_node.h"
#include "spock_output_plugin.h"
#include "spock_queue.h"
#include "spock_relcache.h"
#include "spock_repset.h"
#include "spock_rpc.h"
#include "spock_sync.h"
#include "spock_worker.h"
#include "spock_group.h"
#include "spock_readonly.h"

#include "spock.h"

/* Node management. */
PG_FUNCTION_INFO_V1(spock_create_node);
PG_FUNCTION_INFO_V1(spock_drop_node);
PG_FUNCTION_INFO_V1(spock_alter_node_add_interface);
PG_FUNCTION_INFO_V1(spock_alter_node_drop_interface);
PG_FUNCTION_INFO_V1(spock_node_refresh_info_one);

/* Subscription management. */
PG_FUNCTION_INFO_V1(spock_create_subscription);
PG_FUNCTION_INFO_V1(spock_drop_subscription);

PG_FUNCTION_INFO_V1(spock_alter_subscription_interface);

PG_FUNCTION_INFO_V1(spock_alter_subscription_disable);
PG_FUNCTION_INFO_V1(spock_alter_subscription_enable);

PG_FUNCTION_INFO_V1(spock_alter_subscription_add_replication_set);
PG_FUNCTION_INFO_V1(spock_alter_subscription_remove_replication_set);
PG_FUNCTION_INFO_V1(spock_alter_subscription_skip_lsn);
PG_FUNCTION_INFO_V1(spock_alter_subscription_options);

PG_FUNCTION_INFO_V1(spock_alter_subscription_synchronize);
PG_FUNCTION_INFO_V1(spock_alter_subscription_resynchronize_table);

PG_FUNCTION_INFO_V1(spock_show_subscription_table);
PG_FUNCTION_INFO_V1(spock_show_subscription_status);

PG_FUNCTION_INFO_V1(spock_wait_for_subscription_sync_complete);
PG_FUNCTION_INFO_V1(spock_wait_for_table_sync_complete);

PG_FUNCTION_INFO_V1(spock_create_sync_event);
PG_FUNCTION_INFO_V1(spock_node_info_emit);
PG_FUNCTION_INFO_V1(spock_pause_apply_workers);
PG_FUNCTION_INFO_V1(spock_resume_apply_workers);

/* Replication set manipulation. */
PG_FUNCTION_INFO_V1(spock_create_replication_set);
PG_FUNCTION_INFO_V1(spock_alter_replication_set);
PG_FUNCTION_INFO_V1(spock_drop_replication_set);
PG_FUNCTION_INFO_V1(spock_replication_set_add_table);
PG_FUNCTION_INFO_V1(spock_replication_set_add_all_tables);
PG_FUNCTION_INFO_V1(spock_replication_set_remove_table);
PG_FUNCTION_INFO_V1(spock_replication_set_add_sequence);
PG_FUNCTION_INFO_V1(spock_replication_set_add_all_sequences);
PG_FUNCTION_INFO_V1(spock_replication_set_remove_sequence);
PG_FUNCTION_INFO_V1(spock_replication_set_add_partition);
PG_FUNCTION_INFO_V1(spock_replication_set_remove_partition);

/* Other manipulation function */
PG_FUNCTION_INFO_V1(spock_synchronize_sequence);

/* DDL */
PG_FUNCTION_INFO_V1(spock_replicate_ddl_command);
PG_FUNCTION_INFO_V1(spock_truncate_trigger_add);
PG_FUNCTION_INFO_V1(spock_dependency_check_trigger);

/* Internal utils */
PG_FUNCTION_INFO_V1(spock_gen_slot_name);
PG_FUNCTION_INFO_V1(spock_get_country);
PG_FUNCTION_INFO_V1(spock_node_info);
PG_FUNCTION_INFO_V1(spock_show_repset_table_info);
PG_FUNCTION_INFO_V1(spock_table_data_filtered);

/* Information */
PG_FUNCTION_INFO_V1(spock_version);
PG_FUNCTION_INFO_V1(spock_version_num);
PG_FUNCTION_INFO_V1(spock_min_proto_version);
PG_FUNCTION_INFO_V1(spock_max_proto_version);

PG_FUNCTION_INFO_V1(spock_xact_commit_timestamp_origin);

/* Compatibility for upgrading */
PG_FUNCTION_INFO_V1(spock_show_repset_table_info_by_target);

/* Stats/Counters */
PG_FUNCTION_INFO_V1(prune_conflict_tracking);

/* Generic delta apply functions */
PG_FUNCTION_INFO_V1(delta_apply_int2);
PG_FUNCTION_INFO_V1(delta_apply_int4);
PG_FUNCTION_INFO_V1(delta_apply_int8);
PG_FUNCTION_INFO_V1(delta_apply_float4);
PG_FUNCTION_INFO_V1(delta_apply_float8);
PG_FUNCTION_INFO_V1(delta_apply_numeric);
PG_FUNCTION_INFO_V1(delta_apply_money);

/* Function to control REPAIR mode */
PG_FUNCTION_INFO_V1(spock_repair_mode);

/* Function to get a LSN based on commit timestamp */
PG_FUNCTION_INFO_V1(spock_get_lsn_from_commit_ts);

extern void gen_slot_name(Name slot_name, char *dbname,
						  const char *provider_name,
						  const char *subscriber_name);
static XLogRecPtr skip_wal_records_decoding(bool enable);
static void check_readonly_for_resync(const char *nspname, const char *relname);


bool		in_spock_replicate_ddl_command = false;
bool		in_spock_queue_ddl_command = false;
bool		in_spock_extension_drop = false;

static SpockLocalNode *
check_local_node(bool for_update)
{
	SpockLocalNode *node;

	node = get_local_node(for_update, true);
	if (!node)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("current database is not configured as spock node"),
				 errhint("create spock node first")));

	return node;
}

/*
 * Create new node
 */
Datum
spock_create_node(PG_FUNCTION_ARGS)
{
	char	   *node_name;
	char	   *node_dsn;
	char	   *location = NULL;
	char	   *country = NULL;
	Jsonb	   *info = NULL;
	SpockNode	node;
	SpockInterface nodeif;
	SpockRepSet repset;

	/* node name or dsn cannot be NULL */
	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_NULL();

	node_name = NameStr(*PG_GETARG_NAME(0));
	node_dsn = text_to_cstring(PG_GETARG_TEXT_PP(1));

	if (!PG_ARGISNULL(2))
		location = text_to_cstring(PG_GETARG_TEXT_PP(2));
	if (!PG_ARGISNULL(3))
		country = text_to_cstring(PG_GETARG_TEXT_PP(3));
	if (!PG_ARGISNULL(4))
		info = PG_GETARG_JSONB_P(4);

	node.id = InvalidOid;
	node.name = node_name;
	node.location = location;
	node.country = country;
	node.info = info;
	create_node(&node);

	nodeif.id = InvalidOid;
	nodeif.name = node.name;
	nodeif.nodeid = node.id;
	nodeif.dsn = node_dsn;
	create_node_interface(&nodeif);

	/* Create predefined repsets. */
	repset.id = InvalidOid;
	repset.nodeid = node.id;
	repset.name = DEFAULT_REPSET_NAME;
	repset.replicate_insert = true;
	repset.replicate_update = true;
	repset.replicate_delete = true;
	repset.replicate_truncate = true;
	create_replication_set(&repset);

	repset.id = InvalidOid;
	repset.nodeid = node.id;
	repset.name = DEFAULT_INSONLY_REPSET_NAME;
	repset.replicate_insert = true;
	repset.replicate_update = false;
	repset.replicate_delete = false;
	repset.replicate_truncate = true;
	create_replication_set(&repset);

	repset.id = InvalidOid;
	repset.nodeid = node.id;
	repset.name = DDL_SQL_REPSET_NAME;
	repset.replicate_insert = true;
	repset.replicate_update = false;
	repset.replicate_delete = false;
	repset.replicate_truncate = false;
	create_replication_set(&repset);

	create_local_node(node.id, nodeif.id);

	spock_monitor_record_event(SPOCK_EVENT_NODE_CREATED, InvalidOid,
							   InvalidXLogRecPtr, "node %s", node_name);

	PG_RETURN_OID(node.id);
}

/*
 * Drop the named node.
 *
 * TODO: support cascade (drop subscribers)
 */
Datum
spock_drop_node(PG_FUNCTION_ARGS)
{
	char	   *node_name = NameStr(*PG_GETARG_NAME(0));
	bool		ifexists = PG_GETARG_BOOL(1);
	SpockNode  *node;

	node = get_node_by_name(node_name, ifexists);

	if (node != NULL)
	{
		SpockLocalNode *local_node;
		List	   *osubs;
		List	   *tsubs;

		osubs = get_node_subscriptions(node->id, true);
		tsubs = get_node_subscriptions(node->id, false);
		if (list_length(osubs) != 0 || list_length(tsubs) != 0)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot drop node \"%s\" because it still has subscriptions associated with it", node_name),
					 errhint("drop the subscriptions first")));

		/* If the node is local node, drop the record as well. */
		local_node = get_local_node(true, true);
		if (local_node && local_node->node->id == node->id)
		{
			int			res;

			/*
			 * Also drop all the slots associated with the node.
			 *
			 * We do this via SPI mainly because ReplicationSlotCtl is not
			 * accessible on Windows.
			 */
			SPI_connect();
			PG_TRY();
			{
				res = SPI_execute("SELECT pg_catalog.pg_drop_replication_slot(slot_name)"
								  "  FROM pg_catalog.pg_replication_slots"
								  " WHERE (plugin = 'spock_output' OR plugin = 'spock')"
								  "   AND database = current_database()"
								  "   AND slot_name ~ 'spk_.*'",
								  false, 0);
			}
			PG_CATCH();
			{
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
						 errmsg("cannot drop node \"%s\" because one or more replication slots for the node are still active",
								node_name),
						 errhint("drop the subscriptions connected to the node first")));
			}
			PG_END_TRY();

			if (res != SPI_OK_SELECT)
				elog(ERROR, "SPI query failed: %d", res);

			SPI_finish();

			/* And drop the local node association as well. */
			drop_local_node();
		}

		/* Drop all the interfaces. */
		drop_node_interfaces(node->id);

		/* Drop replication sets associated with the node. */
		drop_node_replication_sets(node->id);

		/* Drop the node itself. */
		drop_node(node->id);

		spock_monitor_record_event(SPOCK_EVENT_NODE_DROPPED, InvalidOid,
								   InvalidXLogRecPtr, "node %s", node_name);
	}

	PG_RETURN_BOOL(node != NULL);
}

/*
 * Add interface to a node.
 */
Datum
spock_alter_node_add_interface(PG_FUNCTION_ARGS)
{
	char	   *node_name = NameStr(*PG_GETARG_NAME(0));
	char	   *if_name = NameStr(*PG_GETARG_NAME(1));
	char	   *if_dsn = text_to_cstring(PG_GETARG_TEXT_PP(2));
	SpockNode  *node;
	SpockInterface *oldif,
				newif;

	node = get_node_by_name(node_name, false);
	if (node == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("node \"%s\" not found", node_name)));

	oldif = get_node_interface_by_name(node->id, if_name, true);
	if (oldif != NULL)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("node \"%s\" already has interface named \"%s\"",
						node_name, if_name)));

	newif.id = InvalidOid;
	newif.name = if_name;
	newif.nodeid = node->id;
	newif.dsn = if_dsn;
	create_node_interface(&newif);

	PG_RETURN_OID(newif.id);
}

/*
 * Drop interface from a node.
 */
Datum
spock_alter_node_drop_interface(PG_FUNCTION_ARGS)
{
	char	   *node_name = NameStr(*PG_GETARG_NAME(0));
	char	   *if_name = NameStr(*PG_GETARG_NAME(1));
	SpockNode  *node;
	SpockInterface *oldif;
	List	   *other_subs;
	ListCell   *lc;

	node = get_node_by_name(node_name, false);
	if (node == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("node \"%s\" not found", node_name)));

	oldif = get_node_interface_by_name(node->id, if_name, true);
	if (oldif == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("interface \"%s\" for node \"%s\" not found",
						if_name, node_name)));

	other_subs = get_node_subscriptions(node->id, true);
	foreach(lc, other_subs)
	{
		SpockSubscription *sub = (SpockSubscription *) lfirst(lc);

		if (oldif->id == sub->origin_if->id)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot drop interface \"%s\" for node \"%s\" because subscription \"%s\" is using it",
							oldif->name, node->name, sub->name),
					 errhint("change the subscription interface first")));
	}

	drop_node_interface(oldif->id);

	PG_RETURN_BOOL(true);
}

/*
 * Fetch a known peer's identity via dsn and return its current
 * location/country/info (including any "tiebreaker" key within info),
 * provided it still answers as node_id/node_name. spock.node_refresh_info()
 * (plpgsql) is the one that actually writes this into spock.node -- a
 * plain UPDATE is simpler there than doing it here in C.
 *
 * This is the one piece of the refresh that has to be C -- opening an
 * arbitrary libpq connection -- so it takes the resolved
 * node_id/node_name/dsn as plain arguments rather than looking anything up
 * itself; spock.node_refresh_info() does the interface-fallback lookup and
 * node enumeration in SQL, where both are simpler, and calls this once per
 * node with its own per-node error handling.
 *
 * spock_connect() cleans up its own connection internally on failure
 * (spock_connect_base(), src/spock.c); the try/catch below instead
 * guards spock_remote_node_info(), which can raise after a successful
 * connect and would otherwise leak that connection. Without it, a bulk
 * (no-argument) refresh with several peers failing at that step leaks one
 * connection per failure in a single call, and spock.node_refresh_info()
 * being called again later (e.g. from a periodic job) adds more on top --
 * a real accumulation, not a single one-off leak.
 */
Datum
spock_node_refresh_info_one(PG_FUNCTION_ARGS)
{
	Oid			node_id = PG_GETARG_OID(0);
	char	   *node_name = NameStr(*PG_GETARG_NAME(1));
	char	   *dsn = text_to_cstring(PG_GETARG_TEXT_PP(2));
	PGconn	   *conn;
	SpockNode  *fresh = NULL;
	TupleDesc	tupdesc;
	Datum		values[3];
	bool		nulls[3];
	HeapTuple	result;

	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");

	conn = spock_connect(dsn, node_name, "refresh");
	PG_TRY();
	{
		fresh = spock_remote_node_info(conn, NULL, NULL, NULL);
	}
	PG_CATCH();
	{
		PQfinish(conn);
		PG_RE_THROW();
	}
	PG_END_TRY();
	PQfinish(conn);

	/*
	 * Defense-in-depth, not the primary safeguard: in the common
	 * single-interface case, a dsn that no longer points at the right node
	 * would already show up as broken replication. This guards the narrower
	 * case of a node with multiple interfaces (e.g. node_add_interface() for
	 * failover) where the caller's chosen interface can go stale while the
	 * active subscription keeps working fine over a different one.
	 *
	 * Check the name too, not just the id: node ids are 16-bit hashes of the
	 * name, so a DSN that has drifted to an entirely different, unrelated
	 * cluster can coincidentally answer with the same id for a different
	 * node. Requiring both to match makes that far less likely to slip
	 * through as a false match.
	 */
	if (fresh->id != node_id || strcmp(fresh->name, node_name) != 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("dsn for node \"%s\" now answers as a different "
						"node (id=%u, name=\"%s\") than the one on record "
						"(id=%u)",
						node_name, fresh->id, fresh->name, node_id)));

	memset(nulls, false, sizeof(nulls));
	if (fresh->location != NULL)
		values[0] = CStringGetTextDatum(fresh->location);
	else
		nulls[0] = true;
	if (fresh->country != NULL)
		values[1] = CStringGetTextDatum(fresh->country);
	else
		nulls[1] = true;
	if (fresh->info != NULL)
		values[2] = JsonbPGetDatum(fresh->info);
	else
		nulls[2] = true;

	result = heap_form_tuple(BlessTupleDesc(tupdesc), values, nulls);
	return HeapTupleGetDatum(result);
}

/*
 * Reject changes that enable forwarding alongside another enabled
 * subscription on this node.
 *
 * A forwarding worker advances matching local subscription origins. If that
 * subscription is enabled, its apply worker owns the origin and a subsequent
 * advance fails with ERRCODE_OBJECT_IN_USE, disabling the forwarder.
 *
 * Check creates, enables, and non-empty forward_origins changes. The target's
 * pending state is passed explicitly because its catalog state may not yet
 * reflect the change. The check covers all subscriptions because forwarding
 * may relay any origin.
 *
 * This catalog check cannot prevent worker races or direct catalog changes.
 * maybe_advance_forwarded_origin() leaves ownership errors uncaught so they
 * remain visible.
 */
static void
enforce_forwarding_exclusivity(Oid target_sub_id, const char *target_sub_name,
							   bool target_enabled, List *target_forward_origins)
{
	SpockLocalNode *localnode = get_local_node(true, false);
	List	   *subs;
	ListCell   *lc;
	bool		target_forwards = target_enabled && list_length(target_forward_origins) > 0;

	if (!target_enabled)
		return;					/* a disabled target can never conflict with
								 * anything */

	subs = get_node_subscriptions(localnode->node->id, false);
	foreach(lc, subs)
	{
		SpockSubscription *sub = (SpockSubscription *) lfirst(lc);
		bool		other_forwards;

		if (sub->id == target_sub_id || !sub->enabled)
			continue;

		other_forwards = list_length(sub->forward_origins) > 0;

		if (!target_forwards && !other_forwards)
			continue;

		if (target_forwards)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot activate forwarding on subscription \"%s\" "
							"while subscription \"%s\" is enabled on this node",
							target_sub_name, sub->name),
					 errhint("clear forward_origins on \"%s\", or disable "
							 "\"%s\" first",
							 target_sub_name, sub->name)));
		else
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot enable subscription \"%s\" while "
							"subscription \"%s\" has forwarding active",
							target_sub_name, sub->name),
					 errhint("clear forward_origins on \"%s\" "
							 "(spock.sub_alter_options) before enabling \"%s\"",
							 sub->name, target_sub_name)));
	}
}

/*
 * Connect two existing nodes.
 */
Datum
spock_create_subscription(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	char	   *provider_dsn = text_to_cstring(PG_GETARG_TEXT_PP(1));
	ArrayType  *rep_set_names = PG_GETARG_ARRAYTYPE_P(2);
	bool		sync_structure = PG_GETARG_BOOL(3);
	bool		sync_data = PG_GETARG_BOOL(4);
	ArrayType  *forward_origin_names = PG_GETARG_ARRAYTYPE_P(5);
	Interval   *apply_delay = PG_GETARG_INTERVAL_P(6);
	bool		force_text_transfer = PG_GETARG_BOOL(7);
	bool		enabled = PG_GETARG_BOOL(8);
	ArrayType  *skip_schema_names = PG_GETARG_ARRAYTYPE_P(9);
	PGconn	   *conn;
	SpockSubscription sub;
	SpockSyncStatus sync;
	SpockNode  *origin;
	SpockNode  *existing_origin;
	SpockInterface originif;
	SpockLocalNode *localnode;
	SpockInterface targetif;
	List	   *replication_sets;
	List	   *other_subs;
	List	   *new_forward_origins;
	ListCell   *lc;
	NameData	slot_name;

	/* Check that this is actually a node. */
	localnode = get_local_node(true, false);

	new_forward_origins = textarray_to_list(forward_origin_names);
	if (enabled)
		enforce_forwarding_exclusivity(InvalidOid, sub_name, true, new_forward_origins);

	/* Now, fetch info about remote node. */
	conn = spock_connect(provider_dsn, sub_name, "create");

	/*
	 * If we will dump the provider's schema, our pg_dump/pg_restore must be
	 * able to read it.  Reject an incompatible major version now, at CREATE
	 * SUBSCRIPTION, rather than failing later in the sync worker.
	 */
	if (sync_structure && !upstream_version_supports_structure_sync(conn))
	{
		const char *v = PQparameterStatus(conn, "server_version");
		char	   *provider_version = pstrdup(v ? v : "unknown");

		PQfinish(conn);
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot synchronize structure from provider running PostgreSQL %s",
						provider_version),
				 errdetail("The subscriber's pg_dump/pg_restore (version %s) cannot dump from a newer major version.",
						   PG_VERSION),
				 errhint("Synchronize the schema separately and create the subscription with synchronize_structure = false, or match the major versions.")));
	}

	origin = spock_remote_node_info(conn, NULL, NULL, NULL);
	PQfinish(conn);

	/* Check that we can connect remotely also in replication mode. */
	conn = spock_connect_replica(provider_dsn, sub_name, "create");
	PQfinish(conn);

	/* Check that local connection works. */
	conn = spock_connect(localnode->node_if->dsn, sub_name, "create");
	PQfinish(conn);

	/*
	 * Check for existing local representation of remote node and interface
	 * and lock it if it already exists.
	 */
	existing_origin = get_node_by_name(origin->name, true);

	/*
	 * If not found, crate local representation of remote node and interface.
	 */
	if (!existing_origin)
	{
		create_node(origin);

		originif.id = InvalidOid;
		originif.name = origin->name;
		originif.nodeid = origin->id;
		originif.dsn = provider_dsn;
		create_node_interface(&originif);
	}
	else
	{
		SpockInterface *existingif;

		existingif = get_node_interface_by_name(origin->id, origin->name, false);
		if (strcmp(existingif->dsn, provider_dsn) != 0)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("dsn \"%s\" points to existing node \"%s\" with different dsn \"%s\"",
							provider_dsn, origin->name, existingif->dsn)));

		memcpy(&originif, existingif, sizeof(SpockInterface));
	}

	/*
	 * Check for overlapping replication sets.
	 *
	 * Note that we can't use exclusion constraints as we use the
	 * subscriptions table in same manner as system catalog.
	 */
	replication_sets = textarray_to_list(rep_set_names);
	other_subs = get_node_subscriptions(originif.nodeid, true);
	foreach(lc, other_subs)
	{
		SpockSubscription *esub = (SpockSubscription *) lfirst(lc);
		ListCell   *esetcell;

		foreach(esetcell, esub->replication_sets)
		{
			char	   *existingset = lfirst(esetcell);
			ListCell   *nsetcell;

			foreach(nsetcell, replication_sets)
			{
				char	   *newset = lfirst(nsetcell);

				if (strcmp(newset, existingset) == 0)
					ereport(WARNING,
							(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
							 errmsg("existing subscription \"%s\" to node "
									"\"%s\" already subscribes to replication "
									"set \"%s\"",
									esub->name, origin->name,
									newset)));
			}
		}
	}

	/*
	 * Create the subscription.
	 *
	 * Note for now we don't care much about the target interface so we fake
	 * it here to be invalid.
	 */
	targetif.id = localnode->node_if->id;
	targetif.nodeid = localnode->node->id;
	sub.id = InvalidOid;
	sub.name = sub_name;
	sub.origin_if = &originif;
	sub.target_if = &targetif;
	sub.replication_sets = replication_sets;
	sub.forward_origins = new_forward_origins;
	sub.enabled = enabled;
	gen_slot_name(&slot_name, get_database_name(MyDatabaseId),
				  origin->name, sub_name);
	sub.slot_name = pstrdup(NameStr(slot_name));
	sub.apply_delay = apply_delay;
	sub.force_text_transfer = force_text_transfer;
	sub.skiplsn = InvalidXLogRecPtr;
	if (PG_ARGISNULL(9))
		sub.skip_schema = NIL;
	else
		sub.skip_schema = textarray_to_list(skip_schema_names);

	create_subscription(&sub);
#if PG_VERSION_NUM >= 180000
	spock_stat_create_subscription(sub.id);
#endif
	spock_monitor_create_subscription(sub.id);

	/*
	 * Create progress entry to track commit ts per local/remote origin.
	 * Ensure-only: this backend is not an apply worker, so it must not count
	 * itself in nattached (readers use it as the number of streams feeding
	 * the entry).
	 */
	spock_group_ensure_entry(MyDatabaseId, localnode->node->id,
							 originif.nodeid);


	/* Create synchronization status for the subscription. */
	memset(&sync, 0, sizeof(SpockSyncStatus));

	if (sync_structure && sync_data)
		sync.kind = SYNC_KIND_FULL;
	else if (sync_structure)
		sync.kind = SYNC_KIND_STRUCTURE;
	else if (sync_data)
		sync.kind = SYNC_KIND_DATA;
	else
		sync.kind = SYNC_KIND_INIT;

	sync.subid = sub.id;

	if (enabled)
	{
		sync.status = SYNC_STATUS_INIT;
	}
	else
	{
		/*
		 * If we create a subscription in disabled state it is meant for
		 * Zero-Downtime-Add-Node. This cannot use any synchronization and we
		 * immediately mark the local sync status as READY.
		 */
		if (sync_structure || sync_data)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("subscription \"%s\" in disabled state is not "
							"allowed to synchronize structure or data",
							sub_name)));
		sync.status = SYNC_STATUS_READY;

		/*
		 * We also create the replication origin entry here because the way we
		 * setup the subscription causes spock_sync.c not to do anything.
		 */
		(void) replorigin_create(slot_name.data);
	}
	create_local_sync_status(&sync);

	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_CREATED, sub.id,
							   InvalidXLogRecPtr,
							   "subscription %s from provider %s, slot %s, %s",
							   sub_name, origin->name, sub.slot_name,
							   enabled ? "enabled" : "disabled");

	PG_RETURN_OID(sub.id);
}

/*
 * Remove subscribption.
 */
Datum
spock_drop_subscription(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	bool		ifexists = PG_GETARG_BOOL(1);
	SpockSubscription *sub;

	sub = get_subscription_by_name(sub_name, ifexists);

	if (sub != NULL)
	{
		SpockWorker *apply;
		List	   *other_subs;
		SpockLocalNode *node;

		node = get_local_node(true, false);

		/* First drop the status. */
		drop_subscription_sync_status(sub->id);

		/* Drop the actual subscription. */
		drop_subscription(sub->id);
#if PG_VERSION_NUM >= 180000
		spock_stat_drop_subscription(sub->id);
#endif
		spock_monitor_drop_subscription(sub->id);
		spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_DROPPED, sub->id,
								   InvalidXLogRecPtr, "subscription %s", sub_name);

		/*
		 * The rest is different depending on if we are doing this on provider
		 * or subscriber.
		 *
		 * For now on provider we just exist (there should be no records of
		 * subscribers on their provider node).
		 */
		if (sub->origin->id == node->node->id)
			PG_RETURN_BOOL(sub != NULL);

		/*
		 * If the provider node record existed only for the dropped,
		 * subscription, it should be dropped as well.
		 */
		other_subs = get_node_subscriptions(sub->origin->id, true);
		if (list_length(other_subs) == 0)
		{
			drop_node_interfaces(sub->origin->id);
			drop_node(sub->origin->id);
		}

		/* Kill the apply to unlock the resources. */
		LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
		apply = spock_apply_find(MyDatabaseId, sub->id);
		spock_worker_kill(apply);
		LWLockRelease(SpockCtx->lock);

		/* Wait for the apply to die. */
		for (;;)
		{
			int			rc;

			LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
			apply = spock_apply_find(MyDatabaseId, sub->id);
			if (!spock_worker_running(apply))
			{
				LWLockRelease(SpockCtx->lock);
				break;
			}
			LWLockRelease(SpockCtx->lock);

			CHECK_FOR_INTERRUPTS();

			rc = WaitLatch(&MyProc->procLatch,
						   WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH, 1000L);

			if (rc & WL_POSTMASTER_DEATH)
				proc_exit(1);

			ResetLatch(&MyProc->procLatch);
		}

		/*
		 * Drop the slot on remote side.
		 *
		 * Note, we can't fail here since we can't assume that the remote node
		 * is still reachable or even alive.
		 */
		PG_TRY();
		{
			PGconn	   *origin_conn = spock_connect(sub->origin_if->dsn,
													sub->name, "cleanup");

			spock_drop_remote_slot(origin_conn, sub->slot_name);
			PQfinish(origin_conn);
		}
		PG_CATCH();
		{
			FlushErrorState();
			elog(WARNING, "could not drop slot \"%s\" on provider, you will probably have to drop it manually",
				 sub->slot_name);
		}
		PG_END_TRY();

		/* Drop the origin tracking locally. */
		replorigin_drop_by_name(sub->slot_name, true, false);
	}

	PG_RETURN_BOOL(sub != NULL);
}

/*
 * Disable subscription.
 */
Datum
spock_alter_subscription_disable(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	bool		immediate = PG_GETARG_BOOL(1);
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);

	/* XXX: Only used for locking purposes. */
	(void) get_local_node(true, false);

	sub->enabled = false;

	alter_subscription(sub);

	if (immediate)
	{
		SpockWorker *apply;

		if ((IsTransactionBlock() || IsSubTransaction()))
			ereport(ERROR,
					(errcode(ERRCODE_ACTIVE_SQL_TRANSACTION),
					 errmsg("alter_subscription_disable with immediate = true "
							"cannot be run inside a transaction block")));

		LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
		apply = spock_apply_find(MyDatabaseId, sub->id);
		spock_worker_kill(apply);
		LWLockRelease(SpockCtx->lock);
	}

	/*
	 * Only now that nothing can still reject the call.  The event ring is not
	 * transactional, so recording before the checks above would leave a
	 * "disabled" event behind for a call whose catalog change then rolled
	 * back.
	 */
	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_DISABLED, sub->id,
							   InvalidXLogRecPtr, "subscription %s disabled%s",
							   sub_name, immediate ? " immediately" : "");

	PG_RETURN_BOOL(true);
}

/*
 * The SQLSTATE the provider sent with a failed result, or the fallback when
 * it sent none, as when the connection broke.  A SQLSTATE is five digits or
 * capitals; anything else is ignored, as in spock_sync.c.
 */
static int
provider_sqlstate(const PGresult *res, int fallback)
{
	const char *state = PQresultErrorField(res, PG_DIAG_SQLSTATE);
	int			i;

	if (state == NULL)
		return fallback;
	for (i = 0; i < 5; i++)
		if (!((state[i] >= '0' && state[i] <= '9') ||
			  (state[i] >= 'A' && state[i] <= 'Z')))
			return fallback;
	if (state[5] != '\0')
		return fallback;
	return MAKE_SQLSTATE(state[0], state[1], state[2], state[3], state[4]);
}

/*
 * Refuse to enable a subscription whose provider slot was never made.
 *
 * sub_create(enabled := false) takes no sync and leaves the slot to the
 * add-node procedure (samples/Z0DAN), which creates it before it enables the
 * subscription.  A user who just enables such a subscription would get an
 * apply worker that fails on the missing slot over and over.  So for a
 * subscription that took no sync and whose origin has never moved, check
 * that the provider has the slot, in the subscription's database and with
 * the spock_output plugin, and fail with the way to create it if not.
 *
 * The slot is not created here.  Whether a slot made now would skip changes
 * this node needs, for example after part of an add-node procedure copied
 * data from the provider, cannot be told reliably from this node, so the
 * user decides.  A subscription whose origin has moved is left alone: its
 * worker reports a lost slot.
 */
static void
check_slot_exists(SpockSubscription *sub)
{
	SpockSyncStatus *sync;
	RepOriginId originid;
	PGconn	   *conn;
	char	   *dbname = NULL;
	bool		exists = false;
	bool		usable = false;

	sync = get_subscription_sync_status(sub->id, true);
	if (sync == NULL || sync->kind != SYNC_KIND_INIT ||
		sync->status != SYNC_STATUS_READY)
		return;

	originid = replorigin_by_name(sub->slot_name, true);
	if (originid == InvalidRepOriginId ||
		replorigin_get_progress(originid, false) != InvalidXLogRecPtr)
		return;

	conn = spock_connect(sub->origin_if->dsn, sub->name, "enable");
	PG_TRY();
	{
		const char *values[1] = {sub->slot_name};
		PGresult   *res;

		dbname = pstrdup(PQdb(conn));

		/* Slot names are cluster-wide; the worker needs one it can use. */
		res = PQexecParams(conn,
						   "SELECT slot_type = 'logical' AND plugin = 'spock_output' "
						   "AND database = current_database() "
						   "FROM pg_catalog.pg_replication_slots "
						   "WHERE slot_name = $1",
						   1, NULL, values, NULL, NULL, 0);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			char	   *msg = pstrdup(res != NULL && *PQresultErrorMessage(res)
									  ? PQresultErrorMessage(res)
									  : PQerrorMessage(conn));
			int			code = provider_sqlstate(res, ERRCODE_CONNECTION_FAILURE);

			PQclear(res);
			ereport(ERROR,
					(errcode(code),
					 errmsg("could not look up replication slot \"%s\" on the provider: %s",
							sub->slot_name, msg)));
		}
		exists = PQntuples(res) > 0;
		usable = exists && strcmp(PQgetvalue(res, 0, 0), "t") == 0;
		PQclear(res);
	}
	PG_FINALLY();
	{
		PQfinish(conn);
	}
	PG_END_TRY();

	if (exists && !usable)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("replication slot \"%s\" on provider \"%s\" cannot be used by subscription \"%s\"",
						sub->slot_name, sub->origin->name, sub->name),
				 errdetail("The slot must be a logical slot of plugin spock_output in database \"%s\".",
						   dbname),
				 errhint("Drop the slot on the provider and create it again in database \"%s\" with pg_create_logical_replication_slot('%s', 'spock_output').",
						 dbname, sub->slot_name)));
	if (!exists)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("replication slot \"%s\" does not exist on provider \"%s\"",
						sub->slot_name, sub->origin->name),
				 errdetail("Subscription \"%s\" was created disabled, and its slot is not created automatically.",
						   sub->name),
				 errhint("Create the slot in database \"%s\" on the provider with pg_create_logical_replication_slot('%s', 'spock_output'), adding failover => true on PostgreSQL 17 and later, and enable the subscription again. Changes made on the provider before the slot is created are not replicated; if this node is being added with an add-node procedure, let that procedure create the slot.",
						 dbname, sub->slot_name)));
}

/*
 * Enable subscription.
 */
Datum
spock_alter_subscription_enable(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	bool		immediate = PG_GETARG_BOOL(1);
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);

	/* XXX: Only used for locking purposes. */
	(void) get_local_node(true, false);

	enforce_forwarding_exclusivity(sub->id, sub->name, true, sub->forward_origins);

	/* Only when disabled: an enabled subscription's worker reports itself. */
	if (!sub->enabled)
		check_slot_exists(sub);

	sub->enabled = true;

	alter_subscription(sub);

	/*
	 * There is nothing more to immediate here than running it outside of
	 * transaction.
	 */
	if (immediate && (IsTransactionBlock() || IsSubTransaction()))
	{
		ereport(ERROR,
				(errcode(ERRCODE_ACTIVE_SQL_TRANSACTION),
				 errmsg("alter_subscription_enable with immediate = true "
						"cannot be run inside a transaction block")));
	}

	/* Recorded last, for the reason given in the disable path above. */
	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ENABLED, sub->id,
							   InvalidXLogRecPtr, "subscription %s enabled",
							   sub_name);

	PG_RETURN_BOOL(true);
}

/*
 * Switch interface the subscription is using.
 */
Datum
spock_alter_subscription_interface(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	char	   *if_name = NameStr(*PG_GETARG_NAME(1));
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);
	SpockInterface *new_if;

	/* XXX: Only used for locking purposes. */
	(void) get_local_node(true, false);

	new_if = get_node_interface_by_name(sub->origin->id, if_name, false);

	if (new_if->id == sub->origin_if->id)
		PG_RETURN_BOOL(false);

	sub->origin_if = new_if;
	alter_subscription(sub);

	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ALTERED, sub->id,
							   InvalidXLogRecPtr,
							   "subscription %s switched to interface %s",
							   sub_name, if_name);

	PG_RETURN_BOOL(true);
}

/*
 * Add replication set to subscription.
 */
Datum
spock_alter_subscription_add_replication_set(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	char	   *repset_name = NameStr(*PG_GETARG_NAME(1));
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);
	ListCell   *lc;

	foreach(lc, sub->replication_sets)
	{
		char	   *rs = (char *) lfirst(lc);

		if (strcmp(rs, repset_name) == 0)
			PG_RETURN_BOOL(false);
	}

	sub->replication_sets = lappend(sub->replication_sets, repset_name);
	alter_subscription(sub);

	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ALTERED, sub->id,
							   InvalidXLogRecPtr,
							   "subscription %s: replication set %s added",
							   sub_name, repset_name);

	PG_RETURN_BOOL(true);
}

/*
 * Remove replication set to subscription.
 */
Datum
spock_alter_subscription_remove_replication_set(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	char	   *repset_name = NameStr(*PG_GETARG_NAME(1));
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);
	ListCell   *lc;

	foreach(lc, sub->replication_sets)
	{
		char	   *rs = (char *) lfirst(lc);

		if (strcmp(rs, repset_name) == 0)
		{
			sub->replication_sets = foreach_delete_current(sub->replication_sets,
														   lc);
			alter_subscription(sub);

			spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ALTERED, sub->id,
									   InvalidXLogRecPtr,
									   "subscription %s: replication set %s removed",
									   sub_name, repset_name);

			PG_RETURN_BOOL(true);
		}
	}

	PG_RETURN_BOOL(false);
}

/*
 * Subscription skip lsn.
 */
Datum
spock_alter_subscription_skip_lsn(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	XLogRecPtr	lsn = PG_GETARG_LSN(1);
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);

	/* XXX: Only used for locking purposes. */
	(void) get_local_node(true, false);

	sub->skiplsn = lsn;
	alter_subscription(sub);

	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ALTERED, sub->id, lsn,
							   "subscription %s: skip_lsn set to %X/%X",
							   sub_name, LSN_FORMAT_ARGS(lsn));

	PG_RETURN_BOOL(true);
}

/*
 * Update multiple subscription options at once mentioned at the input JSONB.
 *
 * Recognised keys: "forward_origins", "apply_delay", and "skip_schema".
 *
 * Any unrecognised key or wrong JSON type raises an ERROR immediately.
 *
 * Note: options that affect the replication stream (forward_origins,
 * apply_delay) take effect only after the apply worker reconnects to the
 * publisher.
 */
Datum
spock_alter_subscription_options(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	Jsonb	   *options = PG_GETARG_JSONB_P(1);
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);
	JsonbIterator *it;
	JsonbIteratorToken r;
	JsonbValue	v;
	bool		changed = false;

	/* XXX: Only used for locking purposes. */
	(void) get_local_node(true, false);

	it = JsonbIteratorInit(&options->root);

	r = JsonbIteratorNext(&it, &v, false);
	if (r != WJB_BEGIN_OBJECT)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("subscription options must be a JSON object")));

	while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_END_OBJECT)
	{
		char	   *key;

		if (r != WJB_KEY)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("unexpected token while parsing subscription options")));

		key = pnstrdup(v.val.string.val, v.val.string.len);

		if (strcmp(key, "forward_origins") == 0 ||
			strcmp(key, "skip_schema") == 0)
		{
			List	   *result = NIL;

			r = JsonbIteratorNext(&it, &v, false);
			if (r != WJB_BEGIN_ARRAY)
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						 errmsg("option \"%s\" must be a JSON array of strings",
								key)));

			while ((r = JsonbIteratorNext(&it, &v, false)) != WJB_END_ARRAY)
			{
				char	   *elem;

				if (r != WJB_ELEM || v.type != jbvString)
					ereport(ERROR,
							(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
							 errmsg("option \"%s\" must contain only strings",
									key)));

				elem = pnstrdup(v.val.string.val, v.val.string.len);

				/* forward_origins only accepts the sentinel value "all" */
				if (strcmp(key, "forward_origins") == 0 &&
					strcmp(elem, "all") != 0)
					ereport(ERROR,
							(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
							 errmsg("invalid value \"%s\" for option \"forward_origins\"",
									elem),
							 errhint("The only supported value is \"all\".")));

				result = lappend(result, elem);
			}

			if (strcmp(key, "forward_origins") == 0)
			{
				enforce_forwarding_exclusivity(sub->id, sub->name, sub->enabled, result);
				sub->forward_origins = result;
			}
			else
				sub->skip_schema = result;
			changed = true;
		}
		else if (strcmp(key, "apply_delay") == 0)
		{
			char	   *delay_str;

			r = JsonbIteratorNext(&it, &v, false);
			if (r != WJB_VALUE || v.type != jbvString)
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						 errmsg("option \"apply_delay\" must be a string")));

			delay_str = pnstrdup(v.val.string.val, v.val.string.len);
			sub->apply_delay = DatumGetIntervalP(
												 DirectFunctionCall3(interval_in,
																	 CStringGetDatum(delay_str),
																	 ObjectIdGetDatum(InvalidOid),
																	 Int32GetDatum(-1)));
			changed = true;
		}
		else
		{
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("unrecognized subscription option \"%s\"", key),
					 errhint("Valid options are: \"forward_origins\", "
							 "\"apply_delay\", \"skip_schema\".")));
		}
	}

	if (changed)
	{
		alter_subscription(sub);
		spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ALTERED, sub->id,
								   InvalidXLogRecPtr,
								   "subscription %s: options changed", sub_name);
	}

	PG_RETURN_BOOL(changed);
}

/*
 * Synchronize all the missing tables.
 */
Datum
spock_alter_subscription_synchronize(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	bool		truncate = PG_GETARG_BOOL(1);
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);
	PGconn	   *conn;
	List	   *remote_tables;
	List	   *local_tables;
	ListCell   *lc;

	/* Read table list from provider. */
	conn = spock_connect(sub->origin_if->dsn, sub_name, "sync");
	remote_tables = spock_get_remote_repset_tables(conn, sub->replication_sets);
	PQfinish(conn);

	local_tables = get_subscription_tables(sub->id);

	/* Compare with sync status on subscription. And add missing ones. */
	foreach(lc, remote_tables)
	{
		SpockRemoteRel *remoterel = lfirst(lc);
		SpockSyncStatus *oldsync = NULL;
		ListCell   *llc;

		foreach(llc, local_tables)
		{
			SpockSyncStatus *tablesync = (SpockSyncStatus *) lfirst(llc);

			if (namestrcmp(&tablesync->nspname, remoterel->nspname) == 0 &&
				namestrcmp(&tablesync->relname, remoterel->relname) == 0)
			{
				oldsync = tablesync;
				local_tables = foreach_delete_current(local_tables, llc);
				break;
			}
		}

		if (!oldsync)
		{
			SpockSyncStatus newsync;

			check_readonly_for_resync(remoterel->nspname, remoterel->relname);

			memset(&newsync, 0, sizeof(SpockSyncStatus));
			newsync.kind = SYNC_KIND_DATA;
			newsync.subid = sub->id;
			namestrcpy(&newsync.nspname, remoterel->nspname);
			namestrcpy(&newsync.relname, remoterel->relname);
			newsync.status = SYNC_STATUS_INIT;
			create_local_sync_status(&newsync);

			if (truncate)
				truncate_table(remoterel->nspname, remoterel->relname);
		}
	}

	/*
	 * Any leftover local tables should not be replicated, remove the status
	 * for them.
	 */
	foreach(lc, local_tables)
	{
		SpockSyncStatus *tablesync = (SpockSyncStatus *) lfirst(lc);

		drop_table_sync_status_for_sub(tablesync->subid,
									   NameStr(tablesync->nspname),
									   NameStr(tablesync->relname));
	}

	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ALTERED, sub->id,
							   InvalidXLogRecPtr,
							   "subscription %s: synchronization of missing tables requested%s",
							   sub_name, truncate ? " with truncate" : "");

	/* Tell apply to re-read sync statuses. */
	spock_subscription_changed(sub->id, false);

	PG_RETURN_BOOL(true);
}

/*
 * Check if the local (subscriber) node is in read-only mode.
 * If so, raise an error to prevent resync failure or data loss.
 *
 * When truncate=true and readonly is set, truncating first then failing on
 * COPY FROM causes permanent data loss. Even without truncate, if readonly
 * is set the sync worker will fail repeatedly in an error loop.
 *
 * Note: We only check subscriber readonly, not origin. The origin uses
 * COPY TO (a read operation) which is allowed even in readonly mode.
 * The subscriber uses COPY FROM (a write operation) which is blocked.
 */
static void
check_readonly_for_resync(const char *nspname, const char *relname)
{
	char		tablename[NAMEDATALEN * 2 + 2];

	if (spock_readonly != READONLY_OFF)
	{
		snprintf(tablename, sizeof(tablename), "%s.%s", nspname, relname);
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot resync table \"%s\": subscriber is in read-only mode",
						tablename),
				 errdetail("spock.readonly is set to \"%s\" on this node.",
						   spock_readonly == READONLY_ALL ? "all" : "user"),
				 errhint("Set spock.readonly to 'off' before resyncing.")));
	}
}

/*
 * NULL-safe string comparison for optional node attributes.
 */
static bool
node_attr_equal(const char *a, const char *b)
{
	if (a == NULL || b == NULL)
		return a == b;
	return strcmp(a, b) == 0;
}

/*
 * Warn if the cached spock.node row of the subscription's provider differs
 * from the provider's own. Node metadata reaches subscribers through logical
 * messages, which a table resynchronization neither replays nor compares, so
 * a cached copy that missed an update stays stale until it is refreshed.
 *
 * This is advisory: an unreachable provider or a failed fetch is reported as
 * a WARNING and does not fail the resynchronization.
 */
static void
warn_if_origin_node_info_differs(SpockSubscription *sub)
{
	SpockNode  *cached = sub->origin;
	SpockNode  *fresh = NULL;
	PGconn	   *volatile conn = NULL;
	MemoryContext oldcontext = CurrentMemoryContext;

	PG_TRY();
	{
		conn = spock_connect(sub->origin_if->dsn, sub->origin->name, "resync");
		fresh = spock_remote_node_info(conn, NULL, NULL, NULL);
	}
	PG_CATCH();
	{
		ErrorData  *edata;

		MemoryContextSwitchTo(oldcontext);
		edata = CopyErrorData();
		FlushErrorState();
		if (conn != NULL)
			PQfinish(conn);
		ereport(WARNING,
				(errmsg("could not compare cached metadata of node \"%s\" with the provider: %s",
						cached->name, edata->message)));
		FreeErrorData(edata);
		return;
	}
	PG_END_TRY();
	PQfinish(conn);

	if (fresh->id != cached->id || strcmp(fresh->name, cached->name) != 0)
		ereport(WARNING,
				(errmsg("provider for subscription \"%s\" answers as node \"%s\" (id=%u), "
						"not the cached node \"%s\" (id=%u)",
						sub->name, fresh->name, fresh->id,
						cached->name, cached->id)));
	else if (!node_attr_equal(fresh->location, cached->location) ||
			 !node_attr_equal(fresh->country, cached->country) ||
			 (fresh->info == NULL) != (cached->info == NULL) ||
			 (fresh->info != NULL &&
			  !DatumGetBool(DirectFunctionCall2(jsonb_eq,
												JsonbPGetDatum(fresh->info),
												JsonbPGetDatum(cached->info)))))
		ereport(WARNING,
				(errmsg("cached metadata of node \"%s\" differs from the provider's",
						cached->name),
				 errhint("Run spock.node_refresh_info('%s') to update it.",
						 cached->name)));
}

/*
 * Resynchronize one existing table.
 */
Datum
spock_alter_subscription_resynchronize_table(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	Oid			reloid = PG_GETARG_OID(1);
	bool		truncate = PG_GETARG_BOOL(2);
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);
	SpockSyncStatus *oldsync;
	Relation	rel;
	char	   *nspname;
	char	   *relname;

	/*
	 * Don't need to replicate any WAL generated here. If any error will
	 * happen in the middle of the process, rollback machinery return the
	 * state of the GUC in the backend as well, as an ABORT operator return
	 * default state in the walsender.
	 */
	skip_wal_records_decoding(true);

	rel = table_open(reloid, AccessShareLock);

	nspname = get_namespace_name(RelationGetNamespace(rel));
	relname = RelationGetRelationName(rel);

	/*
	 * Check that the subscriber is in read-only mode BEFORE modifying sync
	 * status or truncating. If it is readonly, the sync will fail. With
	 * truncate=true this would cause data loss; without truncate it causes an
	 * error loop.
	 */
	check_readonly_for_resync(nspname, relname);

	/* Reset sync status of the table. */
	oldsync = get_table_sync_status(sub->id, nspname, relname, true);
	if (oldsync)
	{
		if (oldsync->status != SYNC_STATUS_READY &&
			oldsync->status != SYNC_STATUS_SYNCDONE &&
			oldsync->status != SYNC_STATUS_NONE &&
			oldsync->status != SYNC_STATUS_FAILED)
			elog(ERROR, "table %s.%s is already being synchronized",
				 nspname, relname);

		set_table_sync_status(sub->id, nspname, relname, SYNC_STATUS_INIT,
							  InvalidXLogRecPtr);
	}
	else
	{
		SpockSyncStatus newsync;

		memset(&newsync, 0, sizeof(SpockSyncStatus));
		newsync.kind = SYNC_KIND_DATA;
		newsync.subid = sub->id;
		namestrcpy(&newsync.nspname, nspname);
		namestrcpy(&newsync.relname, relname);
		newsync.status = SYNC_STATUS_INIT;
		create_local_sync_status(&newsync);
	}

	table_close(rel, NoLock);

	if (truncate)
		truncate_table(nspname, relname);

	spock_monitor_record_event(SPOCK_EVENT_SUBSCRIPTION_ALTERED, sub->id,
							   InvalidXLogRecPtr,
							   "subscription %s: resynchronization of table %s.%s requested%s",
							   sub_name, nspname, relname,
							   truncate ? " with truncate" : "");

	/* Tell apply to re-read sync statuses. */
	spock_subscription_changed(sub->id, false);

	skip_wal_records_decoding(false);

	warn_if_origin_node_info_differs(sub);

	PG_RETURN_BOOL(true);
}

/*
 * Synchronize one sequence.
 */
Datum
spock_synchronize_sequence(PG_FUNCTION_ARGS)
{
	Oid			reloid = PG_GETARG_OID(0);

	/* Check that this is actually a node. */
	(void) get_local_node(true, false);

	synchronize_sequence(reloid);

	PG_RETURN_BOOL(true);
}

static char *
sync_status_to_string(char status)
{
	switch (status)
	{
		case SYNC_STATUS_INIT:
			return "sync_init";
		case SYNC_STATUS_STRUCTURE:
			return "sync_structure";
		case SYNC_STATUS_DATA:
			return "sync_data";
		case SYNC_STATUS_CONSTRAINTS:
			return "sync_constraints";
		case SYNC_STATUS_SYNCWAIT:
			return "sync_waiting";
		case SYNC_STATUS_CATCHUP:
			return "catchup";
		case SYNC_STATUS_SYNCDONE:
			return "synchronized";
		case SYNC_STATUS_READY:
			return "replicating";
		default:
			return "unknown";
	}
}

/*
 * Show info about one table.
 */
Datum
spock_show_subscription_table(PG_FUNCTION_ARGS)
{
	char	   *sub_name = NameStr(*PG_GETARG_NAME(0));
	Oid			reloid = PG_GETARG_OID(1);
	SpockSubscription *sub = get_subscription_by_name(sub_name, false);
	char	   *nspname;
	char	   *relname;
	SpockSyncStatus *sync;
	char	   *sync_status;
	TupleDesc	tupdesc;
	Datum		values[3];
	bool		nulls[3];
	HeapTuple	result_tuple;

	tupdesc = CreateTemplateTupleDesc(3);
	TupleDescInitEntry(tupdesc, (AttrNumber) 1, "nspname", TEXTOID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 2, "relname", TEXTOID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 3, "status", TEXTOID, -1, 0);
#if PG_VERSION_NUM >= 190000
	/* PG19 requires finalising a manually built descriptor before use */
	TupleDescFinalize(tupdesc);
#endif
	tupdesc = BlessTupleDesc(tupdesc);

	nspname = get_namespace_name(get_rel_namespace(reloid));
	relname = get_rel_name(reloid);

	/* Reset sync status of the table. */
	sync = get_table_sync_status(sub->id, nspname, relname, true);
	if (sync)
		sync_status = sync_status_to_string(sync->status);
	else
		sync_status = "unknown";

	memset(values, 0, sizeof(values));
	memset(nulls, 0, sizeof(nulls));

	values[0] = CStringGetTextDatum(nspname);
	values[1] = CStringGetTextDatum(relname);
	values[2] = CStringGetTextDatum(sync_status);

	result_tuple = heap_form_tuple(tupdesc, values, nulls);
	PG_RETURN_DATUM(HeapTupleGetDatum(result_tuple));
}

/*
 * Show info about subscribtion.
 */
Datum
spock_show_subscription_status(PG_FUNCTION_ARGS)
{
	List	   *subscriptions;
	ListCell   *lc;
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	TupleDesc	tupdesc;
	Tuplestorestate *tupstore;
	SpockLocalNode *node;
	MemoryContext per_query_ctx;
	MemoryContext oldcontext;

	/* check to see if caller supports us returning a tuplestore */
	if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("set-valued function called in context that cannot accept a set")));
	if (!(rsinfo->allowedModes & SFRM_Materialize))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("materialize mode required, but it is not "
						"allowed in this context")));

	node = check_local_node(false);

	if (PG_ARGISNULL(0))
	{
		subscriptions = get_node_subscriptions(node->node->id, false);
	}
	else
	{
		SpockSubscription *sub;

		sub = get_subscription_by_name(NameStr(*PG_GETARG_NAME(0)), false);
		subscriptions = list_make1(sub);
	}

	/* Switch into long-lived context to construct returned data structures */
	per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
	oldcontext = MemoryContextSwitchTo(per_query_ctx);

	/* Build a tuple descriptor for our result type */
	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");

	tupstore = tuplestore_begin_heap(true, false, work_mem);
	rsinfo->returnMode = SFRM_Materialize;
	rsinfo->setResult = tupstore;
	rsinfo->setDesc = tupdesc;

	MemoryContextSwitchTo(oldcontext);

	foreach(lc, subscriptions)
	{
		SpockSubscription *sub = lfirst(lc);
		SpockWorker *apply;
		Datum		values[7];
		bool		nulls[7];
		char	   *status;

		memset(values, 0, sizeof(values));
		memset(nulls, 0, sizeof(nulls));

		LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
		apply = spock_apply_find(MyDatabaseId, sub->id);
		if (spock_worker_running(apply))
		{
			SpockSyncStatus *sync;

			sync = get_subscription_sync_status(sub->id, true);

			if (!sync)
				status = "unknown";
			else if (sync->status == SYNC_STATUS_READY)
				status = "replicating";
			else
				status = "initializing";
		}
		else if (!sub->enabled)
			status = "disabled";
		else
			status = "down";
		LWLockRelease(SpockCtx->lock);

		values[0] = CStringGetTextDatum(sub->name);
		values[1] = CStringGetTextDatum(status);
		values[2] = CStringGetTextDatum(sub->origin->name);
		values[3] = CStringGetTextDatum(sub->origin_if->dsn);
		values[4] = CStringGetTextDatum(sub->slot_name);
		if (sub->replication_sets)
			values[5] =
				PointerGetDatum(strlist_to_textarray(sub->replication_sets));
		else
			nulls[5] = true;
		if (sub->forward_origins)
			values[6] =
				PointerGetDatum(strlist_to_textarray(sub->forward_origins));
		else
			nulls[6] = true;

		tuplestore_putvalues(tupstore, tupdesc, values, nulls);
	}

	PG_RETURN_VOID();
}

/*
 * Create new replication set.
 */
Datum
spock_create_replication_set(PG_FUNCTION_ARGS)
{
	SpockRepSet repset;
	SpockLocalNode *node;

	node = check_local_node(true);

	repset.id = InvalidOid;

	repset.nodeid = node->node->id;
	repset.name = NameStr(*PG_GETARG_NAME(0));

	repset.replicate_insert = PG_GETARG_BOOL(1);
	repset.replicate_update = PG_GETARG_BOOL(2);
	repset.replicate_delete = PG_GETARG_BOOL(3);
	repset.replicate_truncate = PG_GETARG_BOOL(4);

	create_replication_set(&repset);

	PG_RETURN_OID(repset.id);
}

/*
 * Alter existing replication set.
 */
Datum
spock_alter_replication_set(PG_FUNCTION_ARGS)
{
	SpockRepSet *repset;
	SpockLocalNode *node;

	if (PG_ARGISNULL(0))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("set_name cannot be NULL")));

	node = check_local_node(true);

	repset = get_replication_set_by_name(node->node->id,
										 NameStr(*PG_GETARG_NAME(0)), false);

	if (!PG_ARGISNULL(1))
		repset->replicate_insert = PG_GETARG_BOOL(1);
	if (!PG_ARGISNULL(2))
		repset->replicate_update = PG_GETARG_BOOL(2);
	if (!PG_ARGISNULL(3))
		repset->replicate_delete = PG_GETARG_BOOL(3);
	if (!PG_ARGISNULL(4))
		repset->replicate_truncate = PG_GETARG_BOOL(4);

	alter_replication_set(repset);

	PG_RETURN_OID(repset->id);
}

/*
 * Drop existing replication set.
 */
Datum
spock_drop_replication_set(PG_FUNCTION_ARGS)
{
	char	   *set_name = NameStr(*PG_GETARG_NAME(0));
	bool		ifexists = PG_GETARG_BOOL(1);
	SpockRepSet *repset;
	SpockLocalNode *node;

	node = check_local_node(true);

	repset = get_replication_set_by_name(node->node->id, set_name, ifexists);

	if (repset != NULL)
		drop_replication_set(repset->id);

	PG_RETURN_BOOL(repset != NULL);
}

/*
 * error context callback for parse failure during spock_replication_set_add_table()
 */
static void
add_table_parser_error_callback(void *arg)
{
	const char *row_filter_str = (const char *) arg;

	errcontext("invalid row_filter expression \"%s\"", row_filter_str);

	/*
	 * Currently we just suppress any syntax error position report, rather
	 * than transforming to an "internal query" error.  It's unlikely that a
	 * type name is complex enough to need positioning.
	 */
	errposition(0);
}

static Node *
parse_row_filter(Relation rel, char *row_filter_str)
{
	Node	   *row_filter = NULL;
	List	   *raw_parsetree_list;
	SelectStmt *stmt;
	ResTarget  *restarget;
	ParseState *pstate;
	char	   *nspname;
	char	   *relname;
	ParseNamespaceItem *nsitem;
	StringInfoData buf;
	ErrorContextCallback myerrcontext;

	nspname = get_namespace_name(RelationGetNamespace(rel));
	relname = RelationGetRelationName(rel);

	/*
	 * Build fake query which includes the expression so that we can pass it
	 * to the parser.
	 */
	initStringInfo(&buf);
	appendStringInfo(&buf, "SELECT %s FROM %s", row_filter_str,
					 quote_qualified_identifier(nspname, relname));

	/* Parse it, providing proper error context. */
	myerrcontext.callback = add_table_parser_error_callback;
	myerrcontext.arg = (void *) row_filter_str;
	myerrcontext.previous = error_context_stack;
	error_context_stack = &myerrcontext;

	raw_parsetree_list = pg_parse_query(buf.data);

	error_context_stack = myerrcontext.previous;

	/* Validate the output from the parser. */
	if (list_length(raw_parsetree_list) != 1)
		goto fail;
	stmt = (SelectStmt *) linitial_node(RawStmt, raw_parsetree_list)->stmt;
	if (stmt == NULL ||
		!IsA(stmt, SelectStmt) ||
		stmt->distinctClause != NIL ||
		stmt->intoClause != NULL ||
		stmt->whereClause != NULL ||
		stmt->groupClause != NIL ||
		stmt->havingClause != NULL ||
		stmt->windowClause != NIL ||
		stmt->valuesLists != NIL ||
		stmt->sortClause != NIL ||
		stmt->limitOffset != NULL ||
		stmt->limitCount != NULL ||
		stmt->lockingClause != NIL ||
		stmt->withClause != NULL ||
		stmt->op != SETOP_NONE)
		goto fail;
	if (list_length(stmt->targetList) != 1)
		goto fail;
	restarget = (ResTarget *) linitial(stmt->targetList);
	if (restarget == NULL ||
		!IsA(restarget, ResTarget) ||
		restarget->name != NULL ||
		restarget->indirection != NIL ||
		restarget->val == NULL)
		goto fail;

	row_filter = restarget->val;

	/*
	 * Create a dummy ParseState and insert the target relation as its sole
	 * rangetable entry.  We need a ParseState for transformExpr.
	 */
	pstate = make_parsestate(NULL);
	nsitem = addRangeTableEntryForRelation(pstate,
										   rel,
										   AccessShareLock,
										   NULL,
										   false,
										   true);
	addNSItemToQuery(pstate, nsitem, true, true, true);

	/*
	 * Transform the expression and check it follows limits of row_filter
	 * which are same as those of CHECK constraint so we can use the builtin
	 * checks for that.
	 *
	 * TODO: make the errors look more informative (currently they will
	 * complain about CHECK constraint. (Possibly add context?)
	 */
	row_filter = transformExpr(pstate, row_filter, EXPR_KIND_CHECK_CONSTRAINT);
	row_filter = coerce_to_boolean(pstate, row_filter, "row_filter");
	assign_expr_collations(pstate, row_filter);

#if PG_VERSION_NUM >= 180000
	/* only allow simple expressions due to 18 strictness */
	check_simple_rowfilter_expr(row_filter, pstate);
#endif
	if (list_length(pstate->p_rtable) != 1)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_COLUMN_REFERENCE),
				 errmsg("only table \"%s\" can be referenced in row_filter",
						relname)));
	pfree(buf.data);

	return row_filter;

fail:
	ereport(ERROR,
			(errcode(ERRCODE_SYNTAX_ERROR),
			 errmsg("invalid row_filter expression \"%s\"", row_filter_str)));
	return NULL;				/* keep compiler quiet */
}

/*
 * Add replication set / table mapping.
 */
Datum
spock_replication_set_add_table(PG_FUNCTION_ARGS)
{
	Name		repset_name;
	Oid			reloid;
	bool		synchronize;
	Node	   *row_filter = NULL;
	List	   *att_list = NIL;
	SpockRepSet *repset;
	Relation	rel;
	TupleDesc	tupDesc;
	SpockLocalNode *node;
	char	   *nspname;
	char	   *relname;
	StringInfoData json;
	bool		inc_partitions;
	List	   *reloids = NIL;
	ListCell   *lc;

	/* Proccess for required parameters. */
	if (PG_ARGISNULL(0))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("set_name cannot be NULL")));
	if (PG_ARGISNULL(1))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("relation cannot be NULL")));
	if (PG_ARGISNULL(2))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("synchronize_data cannot be NULL")));

	repset_name = PG_GETARG_NAME(0);
	reloid = PG_GETARG_OID(1);
	synchronize = PG_GETARG_BOOL(2);
	inc_partitions = PG_GETARG_BOOL(5);

	/* standard check for node. */
	node = check_local_node(true);

	/* Find the replication set. */
	repset = get_replication_set_by_name(node->node->id,
										 NameStr(*repset_name), false);

	/*
	 * Make sure the relation exists (lock mode has to be the same one as in
	 * replication_set_add_relation).
	 */
	rel = table_open(reloid, ShareRowExclusiveLock);
	tupDesc = RelationGetDescr(rel);

	nspname = get_namespace_name(RelationGetNamespace(rel));
	relname = pstrdup(RelationGetRelationName(rel));

	/* Proccess att_list. */
	if (!PG_ARGISNULL(3))
	{
		ArrayType  *att_names = PG_GETARG_ARRAYTYPE_P(3);
		Bitmapset  *idattrs;

		/* fetch bitmap of REPLICATION IDENTITY attributes */
		idattrs = RelationGetIndexAttrBitmap(rel, INDEX_ATTR_BITMAP_IDENTITY_KEY);

		att_list = textarray_to_list(att_names);
		foreach(lc, att_list)
		{
			char	   *attname = (char *) lfirst(lc);
			int			attnum = get_att_num_by_name(tupDesc, attname);

			if (attnum < 0)
				ereport(ERROR,
						(errcode(ERRCODE_SYNTAX_ERROR),
						 errmsg("table %s does not have column %s",
								quote_qualified_identifier(nspname, relname),
								attname)));

			idattrs = bms_del_member(idattrs,
									 attnum - FirstLowInvalidHeapAttributeNumber);
		}

		if (!bms_is_empty(idattrs))
			ereport(ERROR,
					(errcode(ERRCODE_SYNTAX_ERROR),
					 errmsg("REPLICA IDENTITY columns must be replicated")));
	}

	/* Proccess row_filter if any. */
	if (!PG_ARGISNULL(4))
	{
		row_filter = parse_row_filter(rel,
									  text_to_cstring(PG_GETARG_TEXT_PP(4)));
	}

	if (inc_partitions && rel->rd_rel->relkind == RELKIND_PARTITIONED_TABLE)
		reloids = find_all_inheritors(reloid, NoLock, NULL);
	else
		reloids = lappend_oid(reloids, reloid);

	/* Need to close the relation for doing ALTER TABLE */
	table_close(rel, NoLock);

	foreach(lc, reloids)
	{
		Oid			partoid = lfirst_oid(lc);

		replication_set_add_table(repset->id, partoid, att_list, row_filter,
								  false);

		/* In case of partitions, only synchronize the parent table. */
		if (synchronize && (partoid == reloid))
		{
			/* It's easier to construct json manually than via Jsonb API... */
			initStringInfo(&json);
			appendStringInfo(&json, "{\"schema_name\": ");
			escape_json(&json, nspname);
			appendStringInfo(&json, ",\"table_name\": ");
			escape_json(&json, relname);
			appendStringInfo(&json, "}");
			/* Queue the synchronize request for replication. */
			queue_message(list_make1(repset->name), GetUserId(),
						  QUEUE_COMMAND_TYPE_TABLESYNC, json.data);
		}
	}

	PG_RETURN_BOOL(true);
}

/*
 * Add replication set / sequence mapping.
 */
Datum
spock_replication_set_add_sequence(PG_FUNCTION_ARGS)
{
	Name		repset_name = PG_GETARG_NAME(0);
	Oid			reloid = PG_GETARG_OID(1);
	bool		synchronize = PG_GETARG_BOOL(2);
	SpockRepSet *repset;
	Relation	rel;
	SpockLocalNode *node;
	char	   *nspname;
	char	   *relname;
	StringInfoData json;

	node = check_local_node(true);

	/* Find the replication set. */
	repset = get_replication_set_by_name(node->node->id,
										 NameStr(*repset_name), false);

	/*
	 * Make sure the relation exists (lock mode has to be the same one as in
	 * replication_set_add_relation).
	 */
	rel = table_open(reloid, ShareRowExclusiveLock);

	replication_set_add_seq(repset->id, reloid);

	if (synchronize)
	{
		nspname = get_namespace_name(RelationGetNamespace(rel));
		relname = RelationGetRelationName(rel);

		/* It's easier to construct json manually than via Jsonb API... */
		initStringInfo(&json);
		appendStringInfo(&json, "{\"schema_name\": ");
		escape_json(&json, nspname);
		appendStringInfo(&json, ",\"sequence_name\": ");
		escape_json(&json, relname);
		appendStringInfo(&json, ",\"last_value\": \"" INT64_FORMAT "\"",
						 sequence_get_last_value(reloid));
		appendStringInfo(&json, "}");

		/* Add sequence to the queue. */
		queue_message(list_make1(repset->name), GetUserId(),
					  QUEUE_COMMAND_TYPE_SEQUENCE, json.data);
	}

	/* Cleanup. */
	table_close(rel, NoLock);

	PG_RETURN_BOOL(true);
}

/*
 * Common function for adding replication set / relation mapping based on
 * schemas.
 */
static Datum
spock_replication_set_add_all_relations(Name repset_name,
										ArrayType *nsp_names,
										bool synchronize, char relkind)
{
	SpockRepSet *repset;
	Relation	rel;
	SpockLocalNode *node;
	ListCell   *lc;
	List	   *existing_relations = NIL;

	node = check_local_node(true);

	/* Find the replication set. */
	repset = get_replication_set_by_name(node->node->id,
										 NameStr(*repset_name), false);

	existing_relations = replication_set_get_tables(repset->id);
	existing_relations = list_concat_unique_oid(existing_relations,
												replication_set_get_seqs(repset->id));

	rel = table_open(RelationRelationId, RowExclusiveLock);

	foreach(lc, textarray_to_list(nsp_names))
	{
		char	   *nspname = lfirst(lc);
		Oid			nspoid = LookupExplicitNamespace(nspname, false);
		ScanKeyData skey[1];
		SysScanDesc sysscan;
		HeapTuple	tuple;

		/*
		 * A schema no replication set may draw from is reported once and
		 * passed over, rather than once per relation it holds.
		 */
		if (spock_name_is_reserved(RESERVED_KIND_SCHEMA, RESERVED_PURPOSE_REPSET,
								   nspname))
		{
			ereport(WARNING,
					(errmsg("skipping schema %s", nspname),
					 errdetail("Relations of this schema cannot be added to any replication set.")));
			continue;
		}

		ScanKeyInit(&skey[0],
					Anum_pg_class_relnamespace,
					BTEqualStrategyNumber, F_OIDEQ,
					ObjectIdGetDatum(nspoid));

		sysscan = systable_beginscan(rel, ClassNameNspIndexId, true,
									 NULL, 1, skey);

		while (HeapTupleIsValid(tuple = systable_getnext(sysscan)))
		{
			Form_pg_class reltup = (Form_pg_class) GETSTRUCT(tuple);
			Oid			reloid = reltup->oid;

			/*
			 * Only add logged relations which are not system relations
			 * (catalog, toast). A partitioned table counts as a table, never
			 * as a sequence.
			 */
			if ((reltup->relkind != relkind &&
				 !(relkind == RELKIND_RELATION &&
				   reltup->relkind == RELKIND_PARTITIONED_TABLE)) ||
				reltup->relpersistence != RELPERSISTENCE_PERMANENT ||
				IsSystemClass(reloid, reltup))
				continue;

			if (!list_member_oid(existing_relations, reloid))
			{
				bool		ispartition;
				bool		added;
				Relation	targetrel;
				Oid			extoid;
				char	   *extname;

				/*
				 * The same schema may be named twice in nsp_names, and a
				 * second visit would try to insert a duplicate catalog row
				 * and abort the whole call.
				 */
				existing_relations = lappend_oid(existing_relations, reloid);

				/*
				 * Lock the relation and confirm it is still there before we
				 * touch it.  This scan runs on the catalog snapshot, so a
				 * DROP TABLE that committed after it started is not reflected
				 * in the tuple we are holding.
				 */
				targetrel = try_table_open(reloid, AccessShareLock);
				if (targetrel == NULL)
					continue;
				table_close(targetrel, NoLock);

				/*
				 * A relation belonging to an extension no replication set may
				 * draw from is passed over here rather than inside the add
				 * routines, which raise an error: a relation we merely came
				 * across while walking a schema should not cost the caller
				 * the rest of that schema.
				 */
				extoid = getExtensionOfObject(RelationRelationId, reloid);
				extname = OidIsValid(extoid) ? get_extension_name(extoid) : NULL;
				if (extname != NULL &&
					spock_name_is_reserved(RESERVED_KIND_EXTENSION,
										   RESERVED_PURPOSE_REPSET, extname))
				{
					ereport(WARNING,
							(errmsg("skipping relation %s.%s",
									nspname, NameStr(reltup->relname)),
							 errdetail("Relation belongs to extension %s, which is excluded from replication.",
									   extname)));
					UnlockRelationOid(reloid, AccessShareLock);
					continue;
				}

				if (relkind == RELKIND_RELATION || relkind == RELKIND_PARTITIONED_TABLE)
					added = replication_set_add_table(repset->id, reloid, NIL,
													  NULL, true);
				else
				{
					/* FIXME: What happens if the id is a snowflake sequence? */
					replication_set_add_seq(repset->id, reloid);
					added = true;
				}

				/*
				 * A schema full of unreplicatable tables would otherwise fill
				 * the lock table for no benefit, and block DDL on tables we
				 * declined to manage.
				 */
				if (!added)
				{
					UnlockRelationOid(reloid, AccessShareLock);
					continue;
				}

				/* don't synchronize the partitions */
				ispartition = get_rel_relispartition(reloid);
				if (synchronize && !ispartition)
				{
					char	   *relname;
					StringInfoData json;
					char		cmdtype;

					relname = get_rel_name(reloid);

					/*
					 * It's easier to construct json manually than via Jsonb
					 * API...
					 */
					initStringInfo(&json);
					appendStringInfo(&json, "{\"schema_name\": ");
					escape_json(&json, nspname);
					switch (relkind)
					{
						case RELKIND_RELATION:
							appendStringInfo(&json, ",\"table_name\": ");
							escape_json(&json, relname);
							cmdtype = QUEUE_COMMAND_TYPE_TABLESYNC;
							break;
						case RELKIND_SEQUENCE:
							appendStringInfo(&json, ",\"sequence_name\": ");
							escape_json(&json, relname);
							appendStringInfo(&json, ",\"last_value\": \"" INT64_FORMAT "\"",
											 sequence_get_last_value(reloid));
							cmdtype = QUEUE_COMMAND_TYPE_SEQUENCE;
							break;
						default:
							elog(ERROR, "unsupported relkind '%c'", relkind);
					}
					appendStringInfo(&json, "}");

					/* Queue the truncate for replication. */
					queue_message(list_make1(repset->name), GetUserId(), cmdtype,
								  json.data);
				}
			}
		}

		systable_endscan(sysscan);
	}

	table_close(rel, RowExclusiveLock);

	PG_RETURN_BOOL(true);
}

/*
 * Add replication set / table mapping based on schemas.
 */
Datum
spock_replication_set_add_all_tables(PG_FUNCTION_ARGS)
{
	Name		repset_name = PG_GETARG_NAME(0);
	ArrayType  *nsp_names = PG_GETARG_ARRAYTYPE_P(1);
	bool		synchronize = PG_GETARG_BOOL(2);

	return spock_replication_set_add_all_relations(repset_name, nsp_names,
												   synchronize,
												   RELKIND_RELATION);
}

/*
 * Add replication set / sequence mapping based on schemas.
 */
Datum
spock_replication_set_add_all_sequences(PG_FUNCTION_ARGS)
{
	Name		repset_name = PG_GETARG_NAME(0);
	ArrayType  *nsp_names = PG_GETARG_ARRAYTYPE_P(1);
	bool		synchronize = PG_GETARG_BOOL(2);

	return spock_replication_set_add_all_relations(repset_name, nsp_names,
												   synchronize,
												   RELKIND_SEQUENCE);
}

/*
 * Remove replication set / table mapping.
 *
 * Unlike the spock_replication_set_add_table, this function does not care
 * if table is valid or not, as we are just removing the record from repset.
 */
Datum
spock_replication_set_remove_table(PG_FUNCTION_ARGS)
{
	Oid			reloid = PG_GETARG_OID(1);
	SpockRepSet *repset;
	SpockLocalNode *node;
	char		relkind;
	bool		inc_partitions;
	List	   *reloids = NIL;
	ListCell   *lc;

	node = check_local_node(true);

	/* Find the replication set. */
	repset = get_replication_set_by_name(node->node->id,
										 NameStr(*PG_GETARG_NAME(0)), false);

	inc_partitions = PG_GETARG_BOOL(2);
	relkind = get_rel_relkind(reloid);
	if (relkind == RELKIND_PARTITIONED_TABLE && inc_partitions)
		reloids = find_all_inheritors(reloid, NoLock, NULL);
	else
		reloids = lappend_oid(reloids, reloid);

	foreach(lc, reloids)
	{
		Oid			partoid = lfirst_oid(lc);
		bool		ignore_err = false;

		/*
		 * Ignore error reporting for a missing partitions. It's possible that
		 * we have dropped some partitions at one point, and then we try to
		 * drop all partitions.
		 */
		ignore_err = get_rel_relispartition(partoid);
		replication_set_remove_table(repset->id, partoid, ignore_err);
	}

	PG_RETURN_BOOL(true);
}

/*
 * Remove replication set / sequence mapping.
 */
Datum
spock_replication_set_remove_sequence(PG_FUNCTION_ARGS)
{
	Oid			seqoid = PG_GETARG_OID(1);
	SpockRepSet *repset;
	SpockLocalNode *node;

	node = check_local_node(true);

	/* Find the replication set. */
	repset = get_replication_set_by_name(node->node->id,
										 NameStr(*PG_GETARG_NAME(0)), false);

	replication_set_remove_seq(repset->id, seqoid, false);

	PG_RETURN_BOOL(true);
}

Datum
spock_replication_set_add_partition(PG_FUNCTION_ARGS)
{
	Relation	rel;
	Oid			parent_reloid = InvalidOid;
	Oid			partition_rel = InvalidOid;
	SpockLocalNode *local_node;
	List	   *repsets = NIL;
	List	   *reloids = NIL;
	Node	   *row_filter = NULL;
	ListCell   *lc;
	int			nrows = 0;

	if (PG_ARGISNULL(0))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("parent table cannot be NULL")));

	parent_reloid = PG_GETARG_OID(0);
	rel = table_open(parent_reloid, AccessShareLock);

	/* specific partition */
	if (!PG_ARGISNULL(1))
		partition_rel = PG_GETARG_OID(1);

	/* row filter */
	if (!PG_ARGISNULL(2))
	{
		/* Proccess row_filter if any. */
		row_filter = parse_row_filter(rel,
									  text_to_cstring(PG_GETARG_TEXT_PP(2)));
	}

	/* standard check for node. */
	local_node = check_local_node(true);
	repsets = get_table_replication_sets(local_node->node->id, parent_reloid);

	/* relation is not partitioned. nothing to do here. */
	if (rel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
	{
		table_close(rel, NoLock);
		PG_RETURN_INT32(0);
	}

	/* prepare list of tables/partitions to be removed from replication set */
	if (OidIsValid(partition_rel))
		reloids = lappend_oid(reloids, partition_rel);
	else
		reloids = find_all_inheritors(parent_reloid, NoLock, NULL);

	foreach(lc, repsets)
	{
		SpockRepSet *repset = (SpockRepSet *) lfirst(lc);
		List	   *att_list = NIL;
		Node	   *reptbl_row_filter = NULL;
		ListCell   *rlc;

		/* get columns list and row filter for the parent table. */
		get_table_replication_row(repset->id, parent_reloid, &att_list, &reptbl_row_filter);

		/* use parent's row_filter, if not given. */
		if (row_filter == NULL)
			row_filter = reptbl_row_filter;

		foreach(rlc, reloids)
		{
			Oid			partoid = lfirst_oid(rlc);

			/* skip adding parent table, It's already there. */
			if (partoid == parent_reloid)
				continue;

			/* skip, if a partitions already existed. */
			if (get_table_replication_row(repset->id, partoid, NULL, NULL))
				continue;

			replication_set_add_table(repset->id, partoid, att_list, row_filter,
									  false);
			nrows++;
		}

		if (reptbl_row_filter)
			pfree(reptbl_row_filter);
		list_free(att_list);
	}

	table_close(rel, NoLock);
	PG_RETURN_INT32(nrows);
}

Datum
spock_replication_set_remove_partition(PG_FUNCTION_ARGS)
{
	Relation	rel;
	Oid			parent_reloid = InvalidOid;
	Oid			partition_rel = InvalidOid;
	SpockLocalNode *local_node;
	List	   *repsets = NIL;
	List	   *reloids = NIL;
	ListCell   *lc;
	int			nrows = 0;
	bool		ignore_err = false;

	if (PG_ARGISNULL(0))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("parent table cannot be NULL")));

	parent_reloid = PG_GETARG_OID(0);
	rel = table_open(parent_reloid, AccessShareLock);

	/* specific partition */
	if (!PG_ARGISNULL(1))
		partition_rel = PG_GETARG_OID(1);

	/* standard check for node. */
	local_node = check_local_node(true);
	repsets = get_table_replication_sets(local_node->node->id, parent_reloid);

	/* relation is not partitioned. nothing to do here. */
	if (rel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
	{
		table_close(rel, NoLock);
		PG_RETURN_INT32(0);
	}

	/* prepare list of tables/partitions to be removed from replication set */
	if (OidIsValid(partition_rel))
		reloids = lappend_oid(reloids, partition_rel);
	else
		reloids = find_all_inheritors(parent_reloid, NoLock, NULL);

	ignore_err = list_length(reloids) > 1;
	foreach(lc, repsets)
	{
		SpockRepSet *repset = (SpockRepSet *) lfirst(lc);
		ListCell   *rlc;

		foreach(rlc, reloids)
		{
			Oid			partoid = lfirst_oid(rlc);

			/* skip parent table being removed. */
			if (partoid == parent_reloid)
				continue;

			/*
			 * don't report error while removing multiple parttions. some of
			 * them may have been removed.
			 */
			replication_set_remove_table(repset->id, partoid, ignore_err);
			nrows++;
		}
	}

	table_close(rel, NoLock);
	PG_RETURN_INT32(nrows);
}

/*
 * Append a "SET search_path TO ...;" command to buf that reproduces the given
 * search_path GUC value with every schema name properly quoted.
 *
 * The value must be parsed and re-quoted rather than interpolated verbatim:
 * GetConfigOptionByName() does not always return a value that is valid SQL on
 * its own.  In particular set_config('search_path', ' ', false) (as the core
 * "namespace" regression test does) yields a bare space, which interpolated
 * directly would emit the invalid "SET search_path TO  ;".  A value that
 * resolves to no schemas (empty or whitespace-only) yields
 * "SET search_path TO '';", so the command is always valid SQL and the
 * subscriber ends up with the same (empty) effective search path as the
 * publisher.
 */
static void
append_set_search_path(StringInfo buf, const char *search_path)
{
	List	   *path_list = NIL;
	char	   *rawname;
	ListCell   *lc;

	/* SplitIdentifierString scribbles on its argument, so work on a copy. */
	rawname = pstrdup(search_path);

	if (!SplitIdentifierString(rawname, ',', &path_list))
		elog(ERROR, "invalid value for search_path: \"%s\"", search_path);

	if (path_list == NIL)
	{
		appendStringInfoString(buf, "SET search_path TO ''; ");
		pfree(rawname);
		return;
	}

	appendStringInfoString(buf, "SET search_path TO ");
	foreach(lc, path_list)
	{
		if (lc != list_head(path_list))
			appendStringInfo(buf, ", ");
		appendStringInfoString(buf, quote_identifier((char *) lfirst(lc)));
	}
	appendStringInfoString(buf, "; ");

	list_free(path_list);
	pfree(rawname);
}

/*
 * spock_replicate_ddl_command
 *
 * Queues the input SQL for replication.
 */
Datum
spock_replicate_ddl_command(PG_FUNCTION_ARGS)
{
	text	   *command = PG_GETARG_TEXT_PP(0);
	char	   *query = text_to_cstring(command);
	int			save_nestlevel;
	List	   *replication_sets;
	ListCell   *lc;
	SpockLocalNode *node;
	StringInfoData cmd;
	StringInfoData q;
	char	   *search_path;
	char	   *role;

	node = check_local_node(false);

	replication_sets = textarray_to_list(PG_GETARG_ARRAYTYPE_P(1));
	search_path = text_to_cstring(PG_GETARG_TEXT_PP(2));
	role = text_to_cstring(PG_GETARG_TEXT_PP(3));

	/* validate given search path */
	if (!check_search_path(&search_path, NULL, PGC_S_SESSION))
		elog(ERROR, "provided search path is not valid");

	/* Validate replication sets. */
	foreach(lc, replication_sets)
	{
		char	   *setname = lfirst(lc);

		(void) get_replication_set_by_name(node->node->id, setname, false);
	}

	save_nestlevel = NewGUCNestLevel();

	/* Force everything in the query to be fully qualified. */
	(void) set_config_option("search_path", search_path,
							 PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_SAVE, true, 0, false);

	/* Add search path to the query for execution on the target node */
	initStringInfo(&q);
	append_set_search_path(&q, search_path);
	appendStringInfoString(&q, query);

	/* Convert the query to json string. */
	initStringInfo(&cmd);
	escape_json(&cmd, q.data);

	/* Queue the query for replication. */
	queue_message(replication_sets, get_role_oid(role, false),
				  QUEUE_COMMAND_TYPE_SQL, cmd.data);

	/*
	 * Execute the query locally. Use PG_TRY to ensure
	 * in_spock_replicate_ddl_command gets cleaned up
	 */
	in_spock_replicate_ddl_command = true;
	PG_TRY();
	{
		spock_execute_sql_command(query, role, false);
	}
	PG_CATCH();
	{
		in_spock_replicate_ddl_command = false;
		PG_RE_THROW();
	}
	PG_END_TRY();

	in_spock_replicate_ddl_command = false;

	/*
	 * Restore the GUC variables we set above.
	 */
	AtEOXact_GUC(true, save_nestlevel);

	PG_RETURN_BOOL(true);
}

/*
 * query_temp_like_source
 *
 * Auto-DDL ships the raw text of a command to be re-parsed and executed on the
 * subscriber.  A CREATE TABLE may copy the definition of another relation with
 * a LIKE clause; if that source relation is temporary, the shipped command
 * would fail on the subscriber, where the temporary relation does not exist.
 *
 * We cannot inspect the executed parse tree for this: by the time auto-DDL runs
 * (post-execution) transformCreateStmt() has already expanded the LIKE clause
 * out of CreateStmt->tableElts, so the TableLikeClause is gone.  Instead we
 * re-parse the raw command text -- the exact text we are about to ship and the
 * subscriber will re-parse -- which still carries the LIKE clause untouched.
 *
 * The parse tree's relpersistence flag is only meaningful for the object being
 * declared -- referenced RangeVars default to RELPERSISTENCE_PERMANENT
 * regardless of what they actually resolve to -- so we resolve each LIKE source
 * against the catalogue and inspect its real persistence.  Name resolution uses
 * the current search_path (where pg_temp is normally first), matching what the
 * executor did on the origin.
 *
 * Returns the offending RangeVar (for a useful error message) or NULL if no
 * temporary relation is referenced.  Note that this detects only relations
 * named directly in the statement; a temporary relation reached indirectly
 * (e.g. through a function body) is not visible here.
 */
static RangeVar *
query_temp_like_source(const char *query)
{
	ListCell   *rawlc;

	foreach(rawlc, pg_parse_query(query))
	{
		RawStmt    *raw = lfirst_node(RawStmt, rawlc);
		CreateStmt *cstmt;
		ListCell   *cell;

		if (!IsA(raw->stmt, CreateStmt))
			continue;

		cstmt = (CreateStmt *) raw->stmt;
		foreach(cell, cstmt->tableElts)
		{
			TableLikeClause *like;
			Oid			relid;

			if (!IsA(lfirst(cell), TableLikeClause))
				continue;

			like = (TableLikeClause *) lfirst(cell);
			relid = RangeVarGetRelid(like->relation, AccessShareLock, true);

			if (OidIsValid(relid) &&
				get_rel_persistence(relid) == RELPERSISTENCE_TEMP)
				return like->relation;
		}
	}

	return NULL;
}

/* True when nspname is a reserved schema with replicate_ddl = false. */
bool
spock_schema_is_ddl_local(const char *nspname)
{
	return spock_name_is_reserved(RESERVED_KIND_SCHEMA, RESERVED_PURPOSE_DDL,
								  nspname);
}

/*
 * Resolve rv to its schema and test it against purpose.  Runs post-execution,
 * so CREATE/ALTER targets exist and an unqualified name resolves by opening the
 * relation (relation_openrv, not table_openrv: rv may name an index/view).  A
 * dropped relation is classifiable only when schema-qualified.
 *
 * On a match, *matched (when non-NULL) receives the schema name.
 */
static bool
rangevar_schema_matches(RangeVar *rv, ReservedObjectPurpose purpose,
						const char **matched)
{
	Relation	rel;
	char	   *nspname;

	if (rv == NULL)
		return false;

	if (rv->schemaname != NULL)
		nspname = rv->schemaname;
	else
	{
		rel = relation_openrv_extended(rv, AccessShareLock, true);
		if (rel == NULL)
			return false;
		nspname = get_namespace_name(RelationGetNamespace(rel));
		relation_close(rel, AccessShareLock);
	}

	if (!spock_name_is_reserved(RESERVED_KIND_SCHEMA, purpose, nspname))
		return false;

	if (matched != NULL)
		*matched = nspname;
	return true;
}

/* True if `name` (case-sensitive) appears in a List of C strings. */
bool
name_in_list(List *names, const char *name)
{
	ListCell   *lc;

	if (name == NULL)
		return false;
	foreach(lc, names)
		if (strcmp((char *) lfirst(lc), name) == 0)
		return true;
	return false;
}

/*
 * Are this DDL statement's target schemas reserved for purpose?  Only statement
 * types whose target schema is identifiable are classified; for all others this
 * returns false and the statement is handled as before.  Known gap: dropping a
 * relation by an unqualified name cannot be classified (the relation is
 * already gone).
 *
 * match_all selects the quantifier over a multi-object DROP, and the two
 * callers need opposite ones:
 *
 *	match_all = true   suppression.  A DROP is kept local only when EVERY
 *					   object is node-local, because a false positive would
 *					   silently lose DDL.  A statement mixing a node-local
 *					   object with a replicated one is shipped as-is: the raw
 *					   command text cannot be rewritten to strip the node-local
 *					   object, so the subscriber -- where that object never
 *					   existed -- would fail to drop it unless the drop carries
 *					   IF EXISTS.  Mixing the two in one DROP is unsupported.
 *
 *	match_all = false  the guard rail.  ANY matching object trips it, because a
 *					   false negative would let a mistake through.
 *
 * On a match, *matched (when non-NULL) receives the schema name that matched.
 */
static bool
stmt_schema_matches(Node *stmt, ReservedObjectPurpose purpose, bool match_all,
					const char **matched)
{
	switch (nodeTag(stmt))
	{
		case T_CreateSchemaStmt:
			{
				char	   *nspname = ((CreateSchemaStmt *) stmt)->schemaname;

				if (nspname == NULL ||
					!spock_name_is_reserved(RESERVED_KIND_SCHEMA, purpose, nspname))
					return false;
				if (matched != NULL)
					*matched = nspname;
				return true;
			}
		case T_CreateStmt:
			return rangevar_schema_matches(((CreateStmt *) stmt)->relation,
										   purpose, matched);
		case T_CreateTableAsStmt:
			return rangevar_schema_matches(((CreateTableAsStmt *) stmt)->into->rel,
										   purpose, matched);
		case T_AlterTableStmt:
			return rangevar_schema_matches(((AlterTableStmt *) stmt)->relation,
										   purpose, matched);
		case T_ViewStmt:
			return rangevar_schema_matches(((ViewStmt *) stmt)->view,
										   purpose, matched);
		case T_CreateSeqStmt:
			return rangevar_schema_matches(((CreateSeqStmt *) stmt)->sequence,
										   purpose, matched);
		case T_IndexStmt:
			return rangevar_schema_matches(((IndexStmt *) stmt)->relation,
										   purpose, matched);
		case T_DropStmt:
			{
				DropStmt   *drop = (DropStmt *) stmt;
				ListCell   *cell;
				List	   *reserved;
				bool		result = match_all;

				if (drop->objects == NIL)
					return false;
				if (drop->removeType != OBJECT_SCHEMA &&
					drop->removeType != OBJECT_TABLE && drop->removeType != OBJECT_INDEX &&
					drop->removeType != OBJECT_SEQUENCE && drop->removeType != OBJECT_VIEW &&
					drop->removeType != OBJECT_MATVIEW && drop->removeType != OBJECT_FOREIGN_TABLE)
					return false;

				/*
				 * One catalog read for the whole (possibly multi-object)
				 * DROP.
				 */
				reserved = spock_reserved_object_names(RESERVED_KIND_SCHEMA,
													   purpose);
				foreach(cell, drop->objects)
				{
					const char *schema = (drop->removeType == OBJECT_SCHEMA)
						? strVal(lfirst(cell))
						: makeRangeVarFromNameList((List *) lfirst(cell))->schemaname;

					if (name_in_list(reserved, schema) != match_all)
					{
						/*
						 * Decided: an unreserved object under ALL, or a
						 * reserved one under ANY.  Either way the answer is
						 * !match_all, and under ANY this object is the one to
						 * name in the error.
						 */
						result = !match_all;
						if (matched != NULL)
							*matched = schema;
						break;
					}
				}
				list_free_deep(reserved);
				return result;
			}
		default:
			return false;
	}
}

/* Does this DDL target ONLY node-local (replicate_ddl = false) schemas? */
static bool
stmt_targets_only_ddl_local(Node *stmt)
{
	return stmt_schema_matches(stmt, RESERVED_PURPOSE_DDL, true, NULL);
}

/*
 * The extensions an extension statement (CREATE, ALTER, ALTER ... SET SCHEMA,
 * DROP, COMMENT ON, SECURITY LABEL ON) names, or NIL for any other statement.
 * The names point into stmt.
 */
static List *
stmt_extension_names(Node *stmt)
{
	switch (nodeTag(stmt))
	{
		case T_CreateExtensionStmt:
			return list_make1(((CreateExtensionStmt *) stmt)->extname);
		case T_AlterExtensionStmt:
			return list_make1(((AlterExtensionStmt *) stmt)->extname);
		case T_AlterExtensionContentsStmt:
			return list_make1(((AlterExtensionContentsStmt *) stmt)->extname);
		case T_AlterObjectSchemaStmt:
			{
				AlterObjectSchemaStmt *alter = (AlterObjectSchemaStmt *) stmt;

				if (alter->objectType != OBJECT_EXTENSION)
					return NIL;
				return list_make1(strVal(alter->object));
			}
		case T_CommentStmt:
			{
				CommentStmt *comment = (CommentStmt *) stmt;

				if (comment->objtype != OBJECT_EXTENSION)
					return NIL;
				return list_make1(strVal(comment->object));
			}
		case T_SecLabelStmt:
			{
				SecLabelStmt *label = (SecLabelStmt *) stmt;

				if (label->objtype != OBJECT_EXTENSION)
					return NIL;
				return list_make1(strVal(label->object));
			}
		case T_DropStmt:
			{
				DropStmt   *drop = (DropStmt *) stmt;
				List	   *names = NIL;
				ListCell   *cell;

				if (drop->removeType != OBJECT_EXTENSION)
					return NIL;
				foreach(cell, drop->objects)
					names = lappend(names, strVal(lfirst(cell)));
				return names;
			}
		default:
			return NIL;
	}
}

/*
 * The first node-local extension (replicate_ddl = false) that the extension
 * with OID extoid requires, directly or through other extensions, or NULL.
 * CREATE EXTENSION records a normal dependency on each required extension.
 */
static char *
required_ddl_local_extension(Oid extoid, List **visited)
{
	Relation	depRel;
	ScanKeyData key[2];
	SysScanDesc scan;
	HeapTuple	tup;
	List	   *required = NIL;
	ListCell   *cell;
	char	   *result = NULL;

	*visited = lappend_oid(*visited, extoid);

	depRel = table_open(DependRelationId, AccessShareLock);
	ScanKeyInit(&key[0], Anum_pg_depend_classid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(ExtensionRelationId));
	ScanKeyInit(&key[1], Anum_pg_depend_objid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(extoid));
	scan = systable_beginscan(depRel, DependDependerIndexId, true, NULL, 2, key);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_depend dep = (Form_pg_depend) GETSTRUCT(tup);

		if (dep->refclassid == ExtensionRelationId &&
			dep->deptype == DEPENDENCY_NORMAL &&
			!list_member_oid(*visited, dep->refobjid))
			required = lappend_oid(required, dep->refobjid);
	}
	systable_endscan(scan);
	table_close(depRel, AccessShareLock);

	foreach(cell, required)
	{
		Oid			reqoid = lfirst_oid(cell);
		char	   *reqname;

		if (list_member_oid(*visited, reqoid))
			continue;
		reqname = get_extension_name(reqoid);
		if (reqname != NULL &&
			spock_name_is_reserved(RESERVED_KIND_EXTENSION,
								   RESERVED_PURPOSE_DDL, reqname))
		{
			result = reqname;
			break;
		}
		result = required_ddl_local_extension(reqoid, visited);
		if (result != NULL)
			break;
	}
	list_free(required);
	return result;
}

/*
 * Does this extension statement name only node-local extensions
 * (replicate_ddl = false)?  On true, *extname receives the first one.
 *
 * A DROP EXTENSION that names both a node-local extension and a replicated
 * one is refused.  Shipping it would make every subscriber try to drop the
 * node-local extension from its apply worker, which such an extension may
 * refuse (lolor does), and the whole drop would then be discarded there;
 * keeping it local would leave the other extensions installed everywhere
 * else.  Either way the nodes would silently disagree.
 *
 * CREATE EXTENSION ... CASCADE of a replicated extension that requires a
 * node-local one is refused for the same reason: on a subscriber that does
 * not have the node-local extension yet, CASCADE would try to create it from
 * the apply worker.
 *
 * This runs after the statement has executed, so an ERROR rolls it back.
 */
static bool
stmt_targets_ddl_local_extension(Node *stmt, const char **extname)
{
	List	   *names = stmt_extension_names(stmt);
	ListCell   *cell;
	const char *local_name = NULL;
	const char *other_name = NULL;

	if (names == NIL)
		return false;

	foreach(cell, names)
	{
		const char *name = (const char *) lfirst(cell);

		if (spock_name_is_reserved(RESERVED_KIND_EXTENSION,
								   RESERVED_PURPOSE_DDL, name))
		{
			if (local_name == NULL)
				local_name = name;
		}
		else if (other_name == NULL)
			other_name = name;
	}
	list_free(names);

	if (local_name == NULL)
	{
		if (IsA(stmt, CreateExtensionStmt))
		{
			CreateExtensionStmt *create = (CreateExtensionStmt *) stmt;
			bool		cascade = false;

			foreach(cell, create->options)
			{
				DefElem    *opt = (DefElem *) lfirst(cell);

				if (strcmp(opt->defname, "cascade") == 0)
					cascade = defGetBoolean(opt);
			}

			if (cascade)
			{
				Oid			extoid = get_extension_oid(create->extname, true);
				List	   *visited = NIL;
				char	   *required = NULL;

				if (OidIsValid(extoid))
					required = required_ddl_local_extension(extoid, &visited);
				list_free(visited);

				if (required != NULL)
					ereport(ERROR,
							(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
							 errmsg("cannot create extension \"%s\" with CASCADE",
									create->extname),
							 errdetail("It requires node-local extension \"%s\", which an apply worker cannot create.",
									   required),
							 errhint("Create extension \"%s\" on each node first, then create \"%s\" without CASCADE.",
									 required, create->extname)));
			}
		}
		return false;
	}

	if (other_name != NULL)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot drop node-local extension \"%s\" together with extension \"%s\"",
						local_name, other_name),
				 errdetail("Dropping \"%s\" is not replicated, but dropping \"%s\" would be.",
						   local_name, other_name),
				 errhint("Drop them in separate statements.")));

	*extname = local_name;
	return true;
}

/*
 * Refuse a statement given to spock.replicate_ddl() that targets a node-local
 * extension (replicate_ddl = false).  The statement is queued before it runs,
 * and a peer's apply worker would then have to run it, which such an
 * extension may refuse (lolor does).  Called after each statement has run
 * locally, so the ERROR rolls back both the statement and the queued copy.
 */
void
spock_refuse_ddl_local_extension(Node *stmt)
{
	const char *extname;

	if (stmt_targets_ddl_local_extension(stmt, &extname))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("spock.replicate_ddl() cannot replicate DDL for node-local extension \"%s\"",
						extname),
				 errdetail("The extension is node-local (replicate_ddl = false in spock.reserved_object)."),
				 errhint("Run the statement on each node without spock.replicate_ddl().")));
}

/*
 * spock_guard_extension_owned_ddl
 *
 * Refuse direct DDL against a built-in extension-owned schema (spock,
 * snowflake) while DDL replication is on.
 *
 * Nothing legitimate issues runtime DDL in these schemas -- their objects come
 * from extension scripts, where AutoDDL is already suppressed via
 * creating_extension -- so such a statement is almost certainly a user
 * mistake.  Without this it would half-apply: the command text would replicate
 * to peers while the relation was quietly kept out of every replication set.
 *
 * The caller runs this only when spock.enable_ddl_replication is on and the
 * statement did not arrive from the apply queue, so clearing the GUC for the
 * session (and repair mode) remains the escape hatch for deliberate
 * node-local surgery.
 */
void
spock_guard_extension_owned_ddl(Node *stmt)
{
	const char *nspname = NULL;

	if (!stmt_schema_matches(stmt, RESERVED_PURPOSE_EXTENSION_OWNED, false,
							 &nspname))
		return;

	ereport(ERROR,
			(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			 errmsg("cannot run DDL against schema %s while DDL replication is enabled",
					nspname),
			 errdetail("The schema is managed by an extension and its objects are not replicated."),
			 errhint("For a deliberate node-local change, run the statement with spock.enable_ddl_replication = off.")));
}

/*
 * Does this CLUSTER or REPACK commit, or wait, on its own as it runs?
 *
 * With no table it reorganizes every table it can find, committing after
 * each one, and a partitioned table takes that same path one partition at
 * a time.  On PostgreSQL 19, REPACK (ANALYZE) commits between the rewrite
 * and the analyze even for a single table, and REPACK (CONCURRENTLY) sets
 * up logical decoding that waits for the running transaction to end.
 *
 * None of these can run inside the apply worker's transaction: the commits
 * leave the worker with a finished transaction under its feet and it
 * crashes, and the wait is on the worker itself, so it never returns.  Such
 * a statement is run locally and left out of the queue.
 */
static bool
cluster_commits_on_its_own(Node *stmt)
{
	RangeVar   *rv;
	Oid			relid;
#if PG_VERSION_NUM >= 190000
	RepackStmt *repack = castNode(RepackStmt, stmt);
	ListCell   *lc;
	bool		analyze = false;
	bool		concurrently = false;

	if (repack->relation == NULL)
		return true;

	/*
	 * Read the options the way ExecRepack() does: each one assigns, so where
	 * an option is given more than once the last value is the effective one.
	 * Deciding on the first occurrence would leave "REPACK (ANALYZE, ANALYZE
	 * FALSE) t" out of the queue, though it runs without the analyze and is
	 * replicable.  Any other option name, and any malformed value, is for
	 * REPACK itself to reject; it has already run by the time AutoDDL looks.
	 */
	foreach(lc, repack->params)
	{
		DefElem    *opt = lfirst_node(DefElem, lc);

		if (strcmp(opt->defname, "analyze") == 0 ||
			strcmp(opt->defname, "analyse") == 0)
			analyze = defGetBoolean(opt);
		else if (strcmp(opt->defname, "concurrently") == 0)
			concurrently = defGetBoolean(opt);
	}

	if (analyze || concurrently)
		return true;

	rv = repack->relation->relation;
#else
	ClusterStmt *cluster = castNode(ClusterStmt, stmt);

	if (cluster->relation == NULL)
		return true;

	rv = cluster->relation;
#endif

	/*
	 * Look the table up the way this hook always did: locked, and an error if
	 * it is gone.  ExecRepack() may have committed and released its locks
	 * before the hook runs, so the table can have been dropped or renamed by
	 * now, and an unresolved name must not pass as safe to replicate.
	 */
	relid = RangeVarGetRelid(rv, AccessShareLock, false);

	return get_rel_relkind(relid) == RELKIND_PARTITIONED_TABLE;
}

/*
 * spock_auto_replicate_ddl
 *
 * Add the DDL statement to the spock.queue table so it can
 * be replicated to connected nodes. It also sends the current
 * search_path along with the query.
 *
 * Returns true if the statement was queued for replication, or false if it was
 * skipped (e.g. a purely local command, or one that references a temporary
 * relation that does not exist on other nodes).  The caller uses this to decide
 * whether the affected relation should be added to the replication set: a table
 * whose creation was not replicated must not be tracked, or its later DML would
 * fail to apply on the subscriber.
 */
bool
spock_auto_replicate_ddl(const char *query, List *replication_sets,
						 Oid roleoid, Node *stmt)
{
	ListCell   *lc;
	SpockLocalNode *node;
	StringInfoData cmd;
	StringInfoData q;
	char	   *search_path;
	bool		add_search_path = true;
	bool		warn = false;

	node = check_local_node(false);

	/* Validate replication sets. */
	foreach(lc, replication_sets)
	{
		char	   *setname = lfirst(lc);

		(void) get_replication_set_by_name(node->node->id, setname, false);
	}

	/*
	 * DDL targeting only node-local schemas (replicate_ddl=false) is not
	 * shipped: skipping here also keeps the affected tables out of repsets
	 * (the caller adds them only when we return true).
	 */
	if (stmt_targets_only_ddl_local(stmt))
		goto skip_ddl;

	/*
	 * Likewise for a node-local extension (replicate_ddl = false), such as
	 * lolor, which cannot be created or dropped by an apply worker.  Say
	 * which extension and what to do instead of the generic skip message.
	 */
	{
		const char *extname;

		if (stmt_targets_ddl_local_extension(stmt, &extname))
		{
			ereport(spock_enable_quiet_mode ? LOG : WARNING,
					(errmsg("DDL for extension \"%s\" is not replicated", extname),
					 errdetail("The extension is node-local (replicate_ddl = false in spock.reserved_object)."),
					 errhint("Run the statement on each node.")));
			return false;
		}
	}

	/*
	 * Filter local commands and decide on search path setting.
	 *
	 * We label command as 'local' sometimes to state the fact that the
	 * protocol does not support its replication.
	 */
	switch (nodeTag(stmt))
	{
			/* Purely local commands */
		case T_FetchStmt:
		case T_NotifyStmt:
		case T_ListenStmt:
		case T_UnlistenStmt:
			goto skip_ddl;
			break;

			/*
			 * We don't want to replicate statements that run outside of
			 * transactions
			 */
		case T_CreateTableSpaceStmt:
		case T_DropTableSpaceStmt:
		case T_VacuumStmt:
			goto skip_ddl;
			break;

		case T_CreatedbStmt:	/* DATABASE */
		case T_DropdbStmt:
		case T_AlterDatabaseStmt:
		case T_AlterDatabaseRefreshCollStmt:
		case T_AlterDatabaseSetStmt:
		case T_AlterSystemStmt: /* ALTER SYSTEM */
		case T_CreateSubscriptionStmt:	/* SUBSCRIPTION */
		case T_DropSubscriptionStmt:
		case T_AlterSubscriptionStmt:
			add_search_path = false;
			goto skip_ddl;
			break;
		case T_AlterOwnerStmt:
			if (castNode(AlterOwnerStmt, stmt)->objectType == OBJECT_DATABASE ||
				castNode(AlterOwnerStmt, stmt)->objectType == OBJECT_SUBSCRIPTION)
				goto skip_ddl;
			if (castNode(AlterOwnerStmt, stmt)->objectType == OBJECT_TABLESPACE)
				add_search_path = false;
			break;

		case T_RenameStmt:
			if (castNode(RenameStmt, stmt)->renameType == OBJECT_DATABASE ||
				castNode(RenameStmt, stmt)->renameType == OBJECT_SUBSCRIPTION)
				goto skip_ddl;
			if (castNode(RenameStmt, stmt)->renameType == OBJECT_TABLESPACE)
				add_search_path = false;
			break;

		case T_CreateTableAsStmt:
			{
				CreateTableAsStmt *ctas = castNode(CreateTableAsStmt, stmt);

				if (ctas->into->rel->relpersistence == RELPERSISTENCE_TEMP)
					goto skip_ddl;
				if (castNode(Query, ctas->query)->commandType == CMD_UTILITY &&
					IsA(castNode(Query, ctas->query)->utilityStmt, ExecuteStmt))
					goto skip_ddl;

				/*
				 * The defining query is re-executed verbatim on the
				 * subscriber. If it reads a temporary relation -- at any
				 * nesting level -- it would fail there, so let the local
				 * command stand but skip replication and say why.
				 * isQueryUsingTempRelation() walks the whole analysed query
				 * tree.
				 */
				if (isQueryUsingTempRelation(castNode(Query, ctas->query)))
				{
					ereport(spock_enable_quiet_mode ? LOG : WARNING,
							(errmsg("CREATE TABLE AS reads a temporary relation"),
							 errdetail("Temporary relations are session-private and do not exist on other nodes.")));
					goto skip_ddl;
				}
				warn = true;
			}
			break;

		case T_CreateStmt:
			{
				CreateStmt *cstmt = castNode(CreateStmt, stmt);
				RangeVar   *tmpsrc;

				if (cstmt->relation->relpersistence == RELPERSISTENCE_TEMP)
					goto skip_ddl;

				/*
				 * A permanent table whose definition is copied from a
				 * temporary one via LIKE cannot be replicated: the shipped
				 * command text would fail on the subscriber, where the
				 * temporary source relation does not exist.  Let the local
				 * command stand, but skip replication and say why.
				 */
				tmpsrc = query_temp_like_source(query);
				if (tmpsrc != NULL)
				{
					ereport(spock_enable_quiet_mode ? LOG : WARNING,
							(errmsg("CREATE TABLE copies the definition of temporary relation \"%s\"",
									tmpsrc->relname),
							 errdetail("Temporary relations are session-private and do not exist on other nodes.")));
					goto skip_ddl;
				}
			}
			break;

		case T_CreateSeqStmt:
			if (castNode(CreateSeqStmt, stmt)->sequence->relpersistence == RELPERSISTENCE_TEMP)
				goto skip_ddl;
			break;

		case T_ViewStmt:
			if (castNode(ViewStmt, stmt)->view->relpersistence == RELPERSISTENCE_TEMP)
				goto skip_ddl;
			break;

#if PG_VERSION_NUM >= 190000
		case T_RepackStmt:		/* CLUSTER, REPACK */
#else
		case T_ClusterStmt:		/* CLUSTER */
#endif
			if (cluster_commits_on_its_own(stmt))
				goto skip_ddl;
			add_search_path = false;
			break;

		case T_AlterTableSpaceOptionsStmt:
			add_search_path = false;
			break;

		case T_AlterTableStmt:
			{
				ListCell   *cell;
				AlterTableStmt *atstmt = (AlterTableStmt *) stmt;

				foreach(cell, atstmt->cmds)
				{
					AlterTableCmd *cmd = (AlterTableCmd *) lfirst(cell);

					if (cmd->subtype == AT_DetachPartition &&
						((PartitionCmd *) cmd->def)->concurrent)
						goto skip_ddl;
				}
			}
			break;

		case T_IndexStmt:
			if (castNode(IndexStmt, stmt)->concurrent)
				goto skip_ddl;
			break;
		case T_ReindexStmt:
			{
				ReindexStmt *rstmt = (ReindexStmt *) stmt;
				bool		concurrently = false;

				foreach(lc, rstmt->params)
				{
					DefElem    *opt = (DefElem *) lfirst(lc);

					if (strcmp(opt->defname, "concurrently") != 0)
						continue;
					concurrently = defGetBoolean(opt);
				}

				if (concurrently)
					goto skip_ddl;
			}
			break;

		case T_DropStmt:
			if (castNode(DropStmt, stmt)->removeType == OBJECT_INDEX &&
				castNode(DropStmt, stmt)->concurrent)
				goto skip_ddl;
			break;

		case T_ExplainStmt:		/* for EXPLAIN ANALYZE only */
			{
				ListCell   *cell;
				ExplainStmt *estmt = (ExplainStmt *) stmt;
				bool		analyze = false;

				/* Look through an EXPLAIN ANALYZE to the contained stmt */
				foreach(cell, estmt->options)
				{
					DefElem    *opt = (DefElem *) lfirst(cell);

					if (strcmp(opt->defname, "analyze") == 0)
						analyze = defGetBoolean(opt);
					/* don't "break", as explain.c will use the last value */
				}

				if (analyze &&
					castNode(Query, estmt->query)->commandType == CMD_UTILITY)
					return spock_auto_replicate_ddl(query, replication_sets,
													roleoid,
													castNode(Query, estmt->query)->utilityStmt);

				return false;	/* EXPLAIN without ANALYZE: nothing
								 * replicated. */
			}
			break;

		default:
			add_search_path = true;
			break;
	}

	/*
	 * Report replication status. In quiet mode, downgrade INFO/WARNING to LOG
	 * level to reduce output verbosity.
	 */
	if (warn)
		elog(spock_enable_quiet_mode ? LOG : WARNING,
			 "DDL statement replicated, but could be unsafe.");
	else
		elog(spock_enable_quiet_mode ? LOG : INFO, "DDL statement replicated.");

	initStringInfo(&q);
	if (add_search_path)
	{
		/* Add search path to the query for execution on the target node */
		search_path = GetConfigOptionByName("search_path", NULL, false);
		append_set_search_path(&q, search_path);
	}
	/* add query to buffer */
	appendStringInfoString(&q, query);

	/* Convert the query to json string. */
	initStringInfo(&cmd);
	escape_json(&cmd, q.data);

	/* Queue the query for replication. */
	queue_message(replication_sets, roleoid, QUEUE_COMMAND_TYPE_DDL, cmd.data);

	return true;

skip_ddl:
	elog(spock_enable_quiet_mode ? LOG : WARNING, "This DDL statement will not be replicated.");
	return false;
}


/*
 * spock_dependency_check_trigger
 *
 * No longer used, present for smoother upgrades.
 */
Datum
spock_dependency_check_trigger(PG_FUNCTION_ARGS)
{
	PG_RETURN_VOID();
}

Datum
spock_get_country(PG_FUNCTION_ARGS)
{
	const char *country = GetConfigOptionByName("spock.country", NULL, false);

	if (strcmp(country, "??") == 0)
	{
		SpockLocalNode *local = get_local_node(false, true);

		if (local && local->node->country && local->node->country[0])
			country = local->node->country;
	}

	PG_RETURN_TEXT_P(cstring_to_text(country));
}

Datum
spock_node_info(PG_FUNCTION_ARGS)
{
	TupleDesc	tupdesc;
	Datum		values[8];
	bool		nulls[8];
	HeapTuple	htup;
	char		sysid[32];
	List	   *repsets;
	SpockLocalNode *node;

	/* Build a tuple descriptor for our result type */
	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");
	tupdesc = BlessTupleDesc(tupdesc);

	node = get_local_node(false, false);

	snprintf(sysid, sizeof(sysid), UINT64_FORMAT,
			 GetSystemIdentifier());
	repsets = get_node_replication_sets(node->node->id);

	memset(nulls, 0, sizeof(nulls));
	values[0] = ObjectIdGetDatum(node->node->id);
	values[1] = CStringGetTextDatum(node->node->name);
	values[2] = CStringGetTextDatum(sysid);
	values[3] = CStringGetTextDatum(get_database_name(MyDatabaseId));
	values[4] = CStringGetTextDatum(repsetslist_to_identifierstr(repsets));

	if (node->node->location)
		values[5] = CStringGetTextDatum(node->node->location);
	else
		nulls[5] = true;

	if (node->node->country)
		values[6] = CStringGetTextDatum(node->node->country);
	else
		nulls[6] = true;

	if (node->node->info)
		values[7] = JsonbPGetDatum(node->node->info);
	else
		nulls[7] = true;

	htup = heap_form_tuple(tupdesc, values, nulls);

	PG_RETURN_DATUM(HeapTupleGetDatum(htup));
}

/*
 * Get replication info about table.
 *
 * This is called by downstream sync worker on the upstream to obtain
 * info needed to do initial synchronization correctly. Be careful
 * about changing it, as it must be upward- and downward-compatible.
 */
Datum
spock_show_repset_table_info(PG_FUNCTION_ARGS)
{
	Oid			reloid = PG_GETARG_OID(0);
	ArrayType  *rep_set_names = PG_GETARG_ARRAYTYPE_P(1);
	Relation	rel;
	List	   *replication_sets;
	TupleDesc	reldesc;
	TupleDesc	rettupdesc;
	int			i;
	List	   *att_list = NIL;
	Datum		values[7];
	bool		nulls[7];
	char	   *nspname;
	char	   *relname;
	HeapTuple	htup;
	SpockLocalNode *node;
	SpockTableRepInfo *tableinfo;

	node = get_local_node(false, false);

	/* Build a tuple descriptor for our result type */
	if (get_call_result_type(fcinfo, NULL, &rettupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");
	rettupdesc = BlessTupleDesc(rettupdesc);

	rel = table_open(reloid, AccessShareLock);
	reldesc = RelationGetDescr(rel);
	replication_sets = textarray_to_list(rep_set_names);
	replication_sets = get_replication_sets(node->node->id,
											replication_sets,
											false);

	nspname = get_namespace_name(RelationGetNamespace(rel));
	relname = RelationGetRelationName(rel);

	/* Build the replication info for the table. */
	tableinfo = get_table_replication_info(node->node->id, rel,
										   replication_sets);

	/* Build the column list. */
	for (i = 0; i < reldesc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(reldesc, i);

		/* Skip dropped and generated columns. */
		if (att->attisdropped || att->attgenerated)
			continue;

		/* Skip filtered columns if any. */
		if (tableinfo->att_list &&
			!bms_is_member(att->attnum - FirstLowInvalidHeapAttributeNumber,
						   tableinfo->att_list))
			continue;

		att_list = lappend(att_list, NameStr(att->attname));
	}

	/* And now build the result. */
	memset(nulls, false, sizeof(nulls));
	values[0] = ObjectIdGetDatum(RelationGetRelid(rel));
	values[1] = CStringGetTextDatum(nspname);
	values[2] = CStringGetTextDatum(relname);
	values[3] = PointerGetDatum(strlist_to_textarray(att_list));
	values[4] = BoolGetDatum(list_length(tableinfo->row_filter) > 0);
	values[5] = CharGetDatum(rel->rd_rel->relkind);
	values[6] = BoolGetDatum(rel->rd_rel->relispartition);

	htup = heap_form_tuple(rettupdesc, values, nulls);

	table_close(rel, NoLock);

	PG_RETURN_DATUM(HeapTupleGetDatum(htup));
}

/*
 * Dummy function to allow upgrading through all intermediate versions
 */
Datum
spock_show_repset_table_info_by_target(PG_FUNCTION_ARGS)
{
	abort();
}

/*
 * Do sequential table scan and return all rows that pass the row filter(s)
 * defined in speficied replication set(s) for a table.
 *
 * This is called by downstream sync worker on the upstream to obtain
 * filtered data for initial COPY.
 */
Datum
spock_table_data_filtered(PG_FUNCTION_ARGS)
{
	Oid			argtype = get_fn_expr_argtype(fcinfo->flinfo, 0);
	Oid			reloid;
	ArrayType  *rep_set_names;
	ReturnSetInfo *rsi;
	Relation	rel;
	List	   *replication_sets;
	ListCell   *lc;
	TupleDesc	tupdesc;
	TupleDesc	reltupdesc;
	EState	   *estate;
	ExprContext *econtext;
	Tuplestorestate *tupstore;
	SpockLocalNode *node;
	SpockTableRepInfo *tableinfo;
	MemoryContext per_query_ctx;
	MemoryContext oldcontext;
	StringInfoData query;
	int			i = 0;
	int			rc;

	node = get_local_node(false, false);

	/* Validate parameter. */
	if (PG_ARGISNULL(1))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("relation cannot be NULL")));
	if (PG_ARGISNULL(2))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("repsets cannot be NULL")));

	reloid = PG_GETARG_OID(1);
	rep_set_names = PG_GETARG_ARRAYTYPE_P(2);

	if (!type_is_rowtype(argtype))
		ereport(ERROR,
				(errcode(ERRCODE_DATATYPE_MISMATCH),
				 errmsg("first argument of %s must be a row type",
						"spock_table_data_filtered")));

	rsi = (ReturnSetInfo *) fcinfo->resultinfo;

	if (!rsi || !IsA(rsi, ReturnSetInfo) ||
		(rsi->allowedModes & SFRM_Materialize) == 0 ||
		rsi->expectedDesc == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("set-valued function called in context that "
						"cannot accept a set")));

	/* Switch into long-lived context to construct returned data structures */
	per_query_ctx = rsi->econtext->ecxt_per_query_memory;
	oldcontext = MemoryContextSwitchTo(per_query_ctx);

	/*
	 * get the tupdesc from the result set info - it must be a record type
	 * because we already checked that arg1 is a record type, or we're in a
	 * to_record function which returns a setof record.
	 */
	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("function returning record called in context "
						"that cannot accept type record")));
	tupdesc = BlessTupleDesc(tupdesc);

	/* Prepare output tuple store. */
	tupstore = tuplestore_begin_heap(false, false, work_mem);
	rsi->returnMode = SFRM_Materialize;
	rsi->setResult = tupstore;
	rsi->setDesc = tupdesc;

	MemoryContextSwitchTo(oldcontext);

	/* Check output type and table row type are the same. */
	rel = table_open(reloid, AccessShareLock);
	reltupdesc = RelationGetDescr(rel);
	if (!equalTupleDescs(tupdesc, reltupdesc))
		ereport(ERROR,
				(errcode(ERRCODE_DATATYPE_MISMATCH),
				 errmsg("return type of %s must be same as row type of the relation",
						"spock_table_data_filtered")));

	/* Build the replication info for the table. */
	replication_sets = textarray_to_list(rep_set_names);
	replication_sets = get_replication_sets(node->node->id,
											replication_sets,
											false);
	tableinfo = get_table_replication_info(node->node->id, rel,
										   replication_sets);

	/* Prepare executor. */
	estate = create_estate_for_relation(rel, false);
	econtext = prepare_per_tuple_econtext(estate, reltupdesc);

	/* Prepare query with row filter expression. */
	initStringInfo(&query);
	appendStringInfo(&query, "SELECT * FROM %s.%s",
					 quote_identifier(get_namespace_name(RelationGetNamespace(rel))),
					 quote_identifier(RelationGetRelationName(rel)));

	if (list_length(tableinfo->row_filter) > 0)
		appendStringInfoString(&query, " WHERE ");

	foreach(lc, tableinfo->row_filter)
	{
		Node	   *row_filter = (Node *) lfirst(lc);
		Datum		row_filter_d;
		Datum		resqual;

		row_filter_d = CStringGetTextDatum(nodeToString(row_filter));
		resqual = DirectFunctionCall2(pg_get_expr, row_filter_d,
									  ObjectIdGetDatum(reloid));
		if (i > 0)
			appendStringInfo(&query, " OR ");

		appendStringInfo(&query, " %s",
						 text_to_cstring(DatumGetTextP(resqual)));
		i++;
		pfree(DatumGetTextP(resqual));
		pfree(DatumGetTextPP(row_filter_d));
	}

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPOCK: SPI_connect() failed");

	rc = SPI_execute(query.data, true, 0);
	if (rc != SPI_OK_SELECT)
		elog(ERROR, "SPOCK: SPI_execute() failed");

	/*
	 * "SELECT *" leaves out dropped columns, so the result tuples produced by
	 * SPI carry only the live attributes. Storing them directly against the
	 * relation descriptor (which still counts the dropped attributes) makes
	 * every attribute after a dropped one read at the wrong offset, yielding
	 * corrupt rows or a crash when a misaligned varlena is detoasted. Remap
	 * each tuple to the relation descriptor, which fills NULLs at the dropped
	 * positions, when the two descriptors differ.
	 */
	if (SPI_processed > 0)
	{
		TupleConversionMap *map;

		map = convert_tuples_by_position(SPI_tuptable->tupdesc, tupdesc,
										 "SPOCK: filtered row type does not "
										 "match relation");

		for (i = 0; i < SPI_processed; i++)
		{
			HeapTuple	tup = SPI_tuptable->vals[i];
			HeapTuple	remapped = NULL;

			if (map != NULL)
				tup = remapped = execute_attr_map_tuple(tup, map);

			tuplestore_puttuple(tupstore, tup);

			/*
			 * execute_attr_map_tuple() allocates a fresh tuple for every row.
			 * tuplestore_puttuple() copies it, so free the remapped tuple to
			 * avoid accumulating them for the whole result set. The original
			 * SPI tuple is owned by SPI and must not be freed here.
			 */
			if (remapped != NULL)
				heap_freetuple(remapped);
		}

		if (map != NULL)
			free_conversion_map(map);
	}

	/* Cleanup. */
	ExecDropSingleTupleTableSlot(econtext->ecxt_scantuple);
	FreeExecutorState(estate);

	SPI_freetuptable(SPI_tuptable);
	SPI_finish();
	table_close(rel, NoLock);

	PG_RETURN_NULL();
}

/*
 * Wait for subscription and initial sync to complete, or, if relation info is
 * given, for sync to complete for a specific table.
 *
 * We have to play games with snapshots to achieve this, since we're looking at
 * spock tables in the future as far as our snapshot is concerned.
 */
static void
spock_wait_for_sync_complete(char *subscription_name, char *relnamespace, char *relname)
{
	SpockSubscription *sub;

	/*
	 * If we wait in SERIALIZABLE, then the next snapshot after we return
	 * won't reflect the new state.
	 */
	if (IsolationUsesXactSnapshot())
		elog(ERROR, "cannot wait for sync in REPEATABLE READ or SERIALIZABLE isolation");

	sub = get_subscription_by_name(subscription_name, false);

	do
	{
		SpockSyncStatus *subsync;
		List	   *tables;
		bool		isdone = false;
		int			rc;

		/* We need to see the latest rows */
		PushActiveSnapshot(GetLatestSnapshot());

		subsync = get_subscription_sync_status(sub->id, true);

		/*
		 * No status row means the subscription was dropped under us, or
		 * dropped and created again.  Look it up afresh: a wait on a row that
		 * is never coming back, or on a subscription id that no longer
		 * exists, would never end.
		 *
		 * The same id with no status row should not happen, since both rows
		 * are created and dropped in one transaction.  Don't wait forever if
		 * the catalog is damaged.
		 */
		if (subsync == NULL)
		{
			Oid			subid = sub->id;

			sub = get_subscription_by_name(subscription_name, true);
			if (sub == NULL)
				ereport(ERROR,
						(errcode(ERRCODE_UNDEFINED_OBJECT),
						 errmsg("subscription \"%s\" does not exist",
								subscription_name)));
			if (sub->id == subid)
				ereport(ERROR,
						(errcode(ERRCODE_INTERNAL_ERROR),
						 errmsg("subscription \"%s\" has no synchronization status",
								subscription_name)));
		}

		isdone = subsync && subsync->status == SYNC_STATUS_READY;
		free_sync_status(subsync);

		if (isdone)
		{
			/*
			 * Subscription itself is synced, but what about separately synced
			 * tables?
			 */
			if (relname != NULL)
			{
				SpockSyncStatus *table = get_table_sync_status(sub->id, relnamespace, relname, false);

				/*
				 * XXX: It would be better to return a boolean instead, but
				 * for the sake of a stable UI we raise an ERROR here.
				 */
				if (table && table->stop_on_error &&
					table->status == SYNC_STATUS_FAILED)
				{
					ereport(ERROR,
							(errmsg("synchronization of table %s.%s failed on subscription %s",
									NameStr(table->nspname),
									NameStr(table->relname), sub->name),
							 errhint("Check the server log for details, resolve the issue, and retry.")));
				}

				isdone = table && table->status == SYNC_STATUS_READY;
				free_sync_status(table);
			}
			else
			{
				/*
				 * XXX This is plenty inefficient and we should probably just
				 * do a direct catalog scan, but meh, it hardly has to be
				 * fast.
				 */
				ListCell   *lc;

				tables = get_unsynced_tables(sub->id);
				isdone = tables == NIL;
				foreach(lc, tables)
				{
					SpockSyncStatus *table = lfirst(lc);

					if (table && table->stop_on_error &&
						table->status == SYNC_STATUS_FAILED)
					{
						ereport(ERROR,
								(errmsg("synchronization of table %s.%s failed on subscription %s",
										NameStr(table->nspname), NameStr(table->relname), sub->name),
								 errhint("Check the server log for details, resolve the issue, and retry.")));
					}

					free_sync_status(table);
				}
				list_free(tables);
			}
		}

		PopActiveSnapshot();

		if (isdone)
			break;

		CHECK_FOR_INTERRUPTS();

		/* some kind of backoff could be useful here */
		rc = WaitLatch(&MyProc->procLatch,
					   WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH, 200L);

		if (rc & WL_POSTMASTER_DEATH)
			proc_exit(1);

		ResetLatch(&MyProc->procLatch);
	} while (1);
}

Datum
spock_wait_for_subscription_sync_complete(PG_FUNCTION_ARGS)
{
	char	   *subscription_name = NameStr(*PG_GETARG_NAME(0));

	spock_wait_for_sync_complete(subscription_name, NULL, NULL);

	PG_RETURN_VOID();
}

Datum
spock_wait_for_table_sync_complete(PG_FUNCTION_ARGS)
{
	char	   *subscription_name = NameStr(*PG_GETARG_NAME(0));
	Oid			relid = PG_GETARG_OID(1);
	char	   *relname,
			   *relnamespace;

	relname = get_rel_name(relid);
	relnamespace = get_namespace_name(get_rel_namespace(relid));

	spock_wait_for_sync_complete(subscription_name, relnamespace, relname);

	PG_RETURN_VOID();
}

/*
 * Like pg_xact_commit_timestamp but extended for replorigin
 * too.
 */
Datum
spock_xact_commit_timestamp_origin(PG_FUNCTION_ARGS)
{
	TransactionId xid = PG_GETARG_UINT32(0);
	TimestampTz ts;
	RepOriginId origin;
	bool		found;
	TupleDesc	tupdesc;
	Datum		values[2];
	bool		nulls[2] = {false, false};
	HeapTuple	tup;

	/*
	 * Construct a tuple descriptor for the result row. Must match the
	 * function declaration.
	 */
	tupdesc = CreateTemplateTupleDesc(2);
	TupleDescInitEntry(tupdesc, (AttrNumber) 1, "timestamp",
					   TIMESTAMPTZOID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 2, "roident",
					   OIDOID, -1, 0);
#if PG_VERSION_NUM >= 190000
	/* PG19 requires finalising a manually built descriptor before use */
	TupleDescFinalize(tupdesc);
#endif
	tupdesc = BlessTupleDesc(tupdesc);

	found = TransactionIdGetCommitTsData(xid, &ts, &origin);

	if (found)
	{
		values[0] = TimestampTzGetDatum(ts);
		values[1] = ObjectIdGetDatum(origin);
	}
	else
	{
		values[0] = (Datum) 0;
		nulls[0] = true;
		values[1] = (Datum) 0;
		nulls[1] = true;
	}

	tup = heap_form_tuple(tupdesc, values, nulls);
	PG_RETURN_DATUM(HeapTupleGetDatum(tup));
}

Datum
spock_gen_slot_name(PG_FUNCTION_ARGS)
{
	char	   *dbname = NameStr(*PG_GETARG_NAME(0));
	char	   *provider_node_name = NameStr(*PG_GETARG_NAME(1));
	char	   *subscription_name = NameStr(*PG_GETARG_NAME(2));
	Name		slot_name;

	slot_name = (Name) palloc0(NAMEDATALEN);

	gen_slot_name(slot_name, dbname, provider_node_name,
				  subscription_name);

	PG_RETURN_NAME(slot_name);
}

/*
 * Generate slot name (used also for origin identifier)
 *
 * The current format is:
 * spk_<subscriber database name>_<provider node name>_<subscription name>
 *
 * Note that we want to leave enough free space for 8 bytes of suffix
 * which in practice means 9 bytes including the underscore.
 */
void
gen_slot_name(Name slot_name, char *dbname, const char *provider_node,
			  const char *subscription_name)
{
	char	   *cp;

	memset(NameStr(*slot_name), 0, NAMEDATALEN);
	snprintf(NameStr(*slot_name), NAMEDATALEN,
			 "spk_%s_%s_%s",
			 shorten_hash(dbname, 16),
			 shorten_hash(provider_node, 16),
			 shorten_hash(subscription_name, 16));
	NameStr(*slot_name)[NAMEDATALEN - 1] = '\0';

	/* Replace all the invalid characters in slot name with underscore. */
	for (cp = NameStr(*slot_name); *cp; cp++)
	{
		if (!((*cp >= 'a' && *cp <= 'z') || (*cp >= '0' && *cp <= '9') || (*cp == '_')))
		{
			*cp = '_';
		}
	}
}

Datum
spock_version(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(SPOCK_VERSION));
}

Datum
spock_version_num(PG_FUNCTION_ARGS)
{
	PG_RETURN_INT32(SPOCK_VERSION_NUM);
}

Datum
spock_max_proto_version(PG_FUNCTION_ARGS)
{
	PG_RETURN_INT32(SPOCK_PROTO_VERSION_NUM);
}

Datum
spock_min_proto_version(PG_FUNCTION_ARGS)
{
	PG_RETURN_INT32(SPOCK_PROTO_MIN_VERSION_NUM);
}

/* Dummy functions for backward comptibility. */
Datum
spock_truncate_trigger_add(PG_FUNCTION_ARGS)
{
	PG_RETURN_VOID();
}

PGDLLEXPORT extern Datum spock_hooks_setup(PG_FUNCTION_ARGS);

PG_FUNCTION_INFO_V1(spock_hooks_setup);
Datum
spock_hooks_setup(PG_FUNCTION_ARGS)
{
	PG_RETURN_VOID();
}

/* Generic delta apply functions */
Datum
delta_apply_int2(PG_FUNCTION_ARGS)
{
	Datum		old_value = PG_GETARG_DATUM(0);
	Datum		new_value = PG_GETARG_DATUM(1);
	Datum		local_val = PG_GETARG_DATUM(2);
	Datum		delta;

	delta = DirectFunctionCall2(int2mi, new_value, old_value);
	PG_RETURN_DATUM(DirectFunctionCall2(int2pl, local_val, delta));
}

Datum
delta_apply_int4(PG_FUNCTION_ARGS)
{
	Datum		old_value = PG_GETARG_DATUM(0);
	Datum		new_value = PG_GETARG_DATUM(1);
	Datum		local_val = PG_GETARG_DATUM(2);
	Datum		delta;

	delta = DirectFunctionCall2(int4mi, new_value, old_value);
	PG_RETURN_DATUM(DirectFunctionCall2(int4pl, local_val, delta));
}

Datum
delta_apply_int8(PG_FUNCTION_ARGS)
{
	Datum		old_value = PG_GETARG_DATUM(0);
	Datum		new_value = PG_GETARG_DATUM(1);
	Datum		local_val = PG_GETARG_DATUM(2);
	Datum		delta;

	delta = DirectFunctionCall2(int8mi, new_value, old_value);
	PG_RETURN_DATUM(DirectFunctionCall2(int8pl, local_val, delta));
}

Datum
delta_apply_float4(PG_FUNCTION_ARGS)
{
	Datum		old_value = PG_GETARG_DATUM(0);
	Datum		new_value = PG_GETARG_DATUM(1);
	Datum		local_val = PG_GETARG_DATUM(2);
	Datum		delta;

	delta = DirectFunctionCall2(float4mi, new_value, old_value);
	PG_RETURN_DATUM(DirectFunctionCall2(float4pl, local_val, delta));
}

Datum
delta_apply_float8(PG_FUNCTION_ARGS)
{
	Datum		old_value = PG_GETARG_DATUM(0);
	Datum		new_value = PG_GETARG_DATUM(1);
	Datum		local_val = PG_GETARG_DATUM(2);
	Datum		delta;

	delta = DirectFunctionCall2(float8mi, new_value, old_value);
	PG_RETURN_DATUM(DirectFunctionCall2(float8pl, local_val, delta));
}

Datum
delta_apply_numeric(PG_FUNCTION_ARGS)
{
	Datum		old_value = PG_GETARG_DATUM(0);
	Datum		new_value = PG_GETARG_DATUM(1);
	Datum		local_val = PG_GETARG_DATUM(2);
	Datum		delta;

	delta = DirectFunctionCall2(numeric_sub, new_value, old_value);
	PG_RETURN_DATUM(DirectFunctionCall2(numeric_add, local_val, delta));
}

Datum
delta_apply_money(PG_FUNCTION_ARGS)
{
	Datum		old_value = PG_GETARG_DATUM(0);
	Datum		new_value = PG_GETARG_DATUM(1);
	Datum		local_val = PG_GETARG_DATUM(2);
	Datum		delta;

	delta = DirectFunctionCall2(cash_mi, new_value, old_value);
	PG_RETURN_DATUM(DirectFunctionCall2(cash_pl, local_val, delta));
}

/*
 * Stop decoding messages till the end of the transaction.
 *
 * It is a general tool to perform operations, local for current spock node.
 */
static XLogRecPtr
skip_wal_records_decoding(bool enable)
{
	SpockWalMessageSimple message;
	XLogRecPtr	lsn;

	message.mtype = (enable) ? SPOCK_REPAIR_MODE_ON : SPOCK_REPAIR_MODE_OFF;
	lsn = LogLogicalMessage(SPOCK_MESSAGE_PREFIX, (char *) &message,
							sizeof(message), true);

	/*
	 * Set the flag of repair mode till the end of the transaction or another
	 * call of this function. Do so to let the backend part of the Spock
	 * remember the repair state as well as the walsender. Enables avoiding
	 * sending DDL commands to the queue and adding tables to the replica set.
	 * XXX: It doesn't seem to guarantee synchronisation between the backend
	 * and walsender, does it?
	 */
	(void) set_config_option("spock.replication_repair_mode",
							 (enable) ? "on" : "off", PGC_INTERNAL,
							 PGC_S_SESSION, GUC_ACTION_LOCAL, true, 0, false);
	return lsn;
}

/*
 * Function to control REPAIR mode
 *
 * The Spock output plugin with suppress all DML messages after decoding
 * the SPOCK_REPAIR_MODE_ON message. Normal operation will resume after
 * receiving the SPOCK_REPAIR_MODE_OFF message or on transaction end.
 *
 * This is equivalent to session_replication_role=local.
 */
Datum
spock_repair_mode(PG_FUNCTION_ARGS)
{
	XLogRecPtr	lsn;
	bool		enabled = PG_GETARG_BOOL(0);

	lsn = skip_wal_records_decoding(enabled);

	spock_monitor_record_event(enabled ? SPOCK_EVENT_REPAIR_MODE_ENABLED
							   : SPOCK_EVENT_REPAIR_MODE_DISABLED,
							   InvalidOid, lsn, "repair mode switched %s",
							   enabled ? "on" : "off");

	PG_RETURN_LSN(lsn);
}

/*
 * spock_create_sync_event
 *
 * Emit a SPOCK_SYNC_EVENT_MSG marker into the WAL via LogLogicalMessage and
 * return the LSN of the message record. The LSN is intended for use with
 * spock.wait_for_sync_event() on the subscriber side, which blocks until the
 * marker has been decoded and applied.
 *
 * The single boolean argument selects the transactional mode of the marker:
 *
 *   transactional = false (default)
 *       The message is written non-transactionally with an explicit WAL
 *       flush, so the walsender wakes immediately and the apply worker on
 *       the subscriber explicitly advances pg_replication_origin_status to
 *       the marker's LSN as soon as it is applied. The marker is durable
 *       regardless of the calling transaction's outcome - waiters cannot
 *       hang because of a caller-side rollback. This is the right choice
 *       when the LSN is used as a polling target (e.g. zodan add_node Phase
 *       3 catchup wait against spock.progress.remote_commit_lsn).
 *
 *   transactional = true
 *       The message is buffered with the surrounding transaction and
 *       emitted at commit time, preserving order with the caller's DML.
 *       wait_for_sync_event therefore implies that all DML committed
 *       before the marker has also been applied. The trade-off: if the
 *       calling transaction rolls back, the marker is discarded and any
 *       waiter will hang until its own timeout fires.
 *
 * In both modes, an explicit WAL flush is performed so the walsender does
 * not stall waiting for unrelated traffic.
 */
Datum
spock_create_sync_event(PG_FUNCTION_ARGS)
{
	SpockLocalNode *node;
	SpockSyncEventMessage message;
	XLogRecPtr	lsn;
	bool		transactional = PG_GETARG_BOOL(0);

	node = check_local_node(true);
	message.mtype = SPOCK_SYNC_EVENT_MSG;
	message.eorigin = node->node->id;
	memset(NameStr(message.ename), 0, NAMEDATALEN);

	/*
	 * PG17+ has a 5th flush parameter on LogLogicalMessage; on PG15/16 we
	 * call XLogFlush manually. Parentheses around the function name bypass
	 * the 4-arg compat macro on PG17/18 so we can pass the 5th parameter
	 * directly.
	 */
#if PG_VERSION_NUM >= 170000
	lsn = (LogLogicalMessage) (SPOCK_MESSAGE_PREFIX, (char *) &message,
							   sizeof(message), transactional, true);
#else
	lsn = LogLogicalMessage(SPOCK_MESSAGE_PREFIX, (char *) &message,
							sizeof(message), transactional);
	XLogFlush(lsn);
#endif

	elog(DEBUG1, "SPOCK sync_event: emitted %s message at %X/%X",
		 transactional ? "transactional" : "non-transactional",
		 LSN_FORMAT_ARGS(lsn));

	PG_RETURN_LSN(lsn);
}

/*
 * Emit a transactional node-metadata snapshot. Receivers do not re-emit the
 * message, so propagation is limited to direct subscribers.
 */
Datum
spock_node_info_emit(PG_FUNCTION_ARGS)
{
	Name		node_name;
	text	   *location = PG_ARGISNULL(1) ? NULL : PG_GETARG_TEXT_PP(1);
	text	   *country = PG_ARGISNULL(2) ? NULL : PG_GETARG_TEXT_PP(2);
	Jsonb	   *info = PG_ARGISNULL(3) ? NULL : PG_GETARG_JSONB_P(3);
	StringInfoData json;
	StringInfoData msg;
	int32		mtype = SPOCK_NODE_INFO_MSG;
	XLogRecPtr	lsn;

	if (PG_ARGISNULL(0))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("node_name must not be null")));
	node_name = PG_GETARG_NAME(0);

	initStringInfo(&json);
	appendStringInfoChar(&json, '{');

	appendStringInfoString(&json, "\"node_name\": ");
	escape_json(&json, NameStr(*node_name));

	appendStringInfoString(&json, ", \"location\": ");
	if (location != NULL)
		escape_json(&json, text_to_cstring(location));
	else
		appendStringInfoString(&json, "null");

	appendStringInfoString(&json, ", \"country\": ");
	if (country != NULL)
		escape_json(&json, text_to_cstring(country));
	else
		appendStringInfoString(&json, "null");

	appendStringInfoString(&json, ", \"info\": ");
	if (info != NULL)
		appendStringInfoString(&json, JsonbToCString(NULL, &info->root, VARSIZE(info)));
	else
		appendStringInfoString(&json, "null");

	appendStringInfoChar(&json, '}');

	initStringInfo(&msg);
	appendBinaryStringInfo(&msg, (char *) &mtype, sizeof(int32));
	appendBinaryStringInfo(&msg, json.data, json.len);

	lsn = LogLogicalMessage(SPOCK_MESSAGE_PREFIX, msg.data, msg.len, true /* transactional */ );

	pfree(msg.data);
	pfree(json.data);

	PG_RETURN_LSN(lsn);
}

/*
 * End the given pause of the apply workers and wake all workers that sleep on
 * it.
 */
static void
end_apply_pause(uint32 pause)
{
	spock_end_apply_pause(pause);
	ConditionVariableBroadcast(&SpockCtx->pause_cv);
}

static void
end_apply_pause_cb(int code, Datum arg)
{
	end_apply_pause(DatumGetUInt32(arg));
}

/*
 * spock_pause_apply_workers
 *
 * Temporarily pause all apply workers in this database during slot creation
 * for add_node.  Sets a shared memory flag that workers check between
 * transactions; workers sleep on a ConditionVariable until resumed.
 *
 * After this function returns, no apply worker is applying a transaction or
 * will start one, so for every subscription whose initial sync is done,
 * pg_replication_origin_status reflects only committed state that is visible
 * in any new snapshot.
 *
 * A worker that has not started to apply is not waited for: it is starting,
 * running its initial sync, or connecting to its provider.  It checks the
 * flag before it applies anything.  Waiting for it would make two nodes that
 * sync from each other at the same time wait for each other until the
 * timeout.  Its sync goes on during the pause and moves its replication
 * origin before the copied rows are committed, so a caller must not use the
 * origin status of a subscription that is not ready in its snapshot; see
 * spock_create_slot_and_read_progress().
 *
 * A worker counts as paused only once it has set its flag.  One without a
 * transaction id is not taken as idle: it can have received BEGIN and commit
 * later.  So a worker that does not reach a pause point makes this wait run
 * for spock.pause_timeout and fail: one sleeping on apply_delay or waiting
 * for a table resync.  That is deliberate.  The sync then goes on without the
 * pause and refuses the progress it read if a worker committed past the slot.
 */
Datum
spock_pause_apply_workers(PG_FUNCTION_ARGS)
{
	int			i;
	int			max_wait_ms = spock_pause_timeout * 1000;
	TimestampTz start = GetCurrentTimestamp();
	uint32		pause;
	long		waited_ms;

	/*
	 * Signal apply workers to pause at their next between-transaction point.
	 * The barrier pairs with the one in spock_apply_main().
	 */
	pause = spock_start_apply_pause();
	pg_memory_barrier();

	/*
	 * Wake idle workers so they see the flag now, not at their next timeout.
	 * Read proc once: a worker that exits meanwhile clears it under
	 * SpockCtx->lock, which is not held here.
	 */
	for (i = 0; i < SpockCtx->total_workers; i++)
	{
		SpockWorker *w = &SpockCtx->workers[i];
		PGPROC	   *proc = w->proc;

		if (w->worker_type == SPOCK_WORKER_APPLY && w->dboid == MyDatabaseId &&
			proc != NULL)
			SetLatch(&proc->procLatch);
	}

	/*
	 * If this fails or is interrupted, the caller does not resume the
	 * workers, so end the pause here.
	 */
	PG_ENSURE_ERROR_CLEANUP(end_apply_pause_cb, UInt32GetDatum(pause));
	{
		/*
		 * Wait until every worker that applies in this database has set its
		 * paused flag.  A worker only does that between transactions, so one
		 * inside a remote transaction, whether or not it has an xid yet, is
		 * waited for until it commits.
		 */
		for (;;)
		{
			bool		all_paused = true;

			for (i = 0; i < SpockCtx->total_workers; i++)
			{
				SpockWorker *w = &SpockCtx->workers[i];

				if (w->worker_type != SPOCK_WORKER_APPLY)
					continue;
				if (w->dboid != MyDatabaseId)
					continue;
				if (w->proc == NULL)
					continue;

				/* Not applying yet; it checks the flag before it does. */
				if (!w->worker.apply.applying)
					continue;

				if (w->worker.apply.paused)
					continue;

				/* Not at its pause point yet. */
				all_paused = false;
				break;
			}

			/*
			 * The pause is shared, so another call or a worker whose own
			 * pause ran out can have ended it, and a new one can have started
			 * since.  Check that after the workers: one that is on its way
			 * out can still look paused.
			 */
			pg_memory_barrier();
			if (pg_atomic_read_u32(&SpockCtx->pause_apply) != pause)
				ereport(ERROR,
						(errcode(ERRCODE_LOCK_NOT_AVAILABLE),
						 errmsg("the pause ended before all apply workers had paused"),
						 errdetail("Another sync resumed the apply workers, or the pause of one of them timed out."),
						 errhint("Increase spock.pause_timeout if apply workers have long-running transactions.")));

			if (all_paused)
				break;

			CHECK_FOR_INTERRUPTS();

			if (TimestampDifferenceExceeds(start, GetCurrentTimestamp(),
										   max_wait_ms))
				ereport(ERROR,
						(errcode(ERRCODE_LOCK_NOT_AVAILABLE),
						 errmsg("timed out waiting for apply workers to pause after %d seconds",
								spock_pause_timeout),
						 errhint("Increase spock.pause_timeout if apply workers have long-running transactions.")));

			pg_usleep(1000);	/* 1ms */
		}
	}
	PG_END_ENSURE_ERROR_CLEANUP(end_apply_pause_cb, UInt32GetDatum(pause));

	waited_ms = TimestampDifferenceMilliseconds(start, GetCurrentTimestamp());
	elog(DEBUG1, "SPOCK pause_apply_workers: all workers paused after %ld ms",
		 waited_ms);

	spock_monitor_record_event(SPOCK_EVENT_APPLY_PAUSED, InvalidOid,
							   InvalidXLogRecPtr,
							   "apply workers paused after %ld ms", waited_ms);

	PG_RETURN_VOID();
}

/*
 * spock_resume_apply_workers
 *
 * Resume apply workers by clearing the flag and broadcasting on the
 * ConditionVariable to wake all sleeping workers.
 */
Datum
spock_resume_apply_workers(PG_FUNCTION_ARGS)
{
	uint32		pause = pg_atomic_read_u32(&SpockCtx->pause_apply);

	/* Nothing to do if no pause is active. */
	if (pause & 1)
		end_apply_pause(pause);

	elog(DEBUG1, "SPOCK resume_apply_workers: workers resumed");

	spock_monitor_record_event(SPOCK_EVENT_APPLY_RESUMED, InvalidOid,
							   InvalidXLogRecPtr, "apply workers resumed");

	PG_RETURN_VOID();
}

/*
 * Helper function for finding the endptr for a particular commit timestamp
 *
 * Scans WAL from the acquired slot's restart_lsn and returns the end position
 * of the last local commit that is not newer than committs.
 *
 * A no-match must stay distinguishable: report it through *found rather than
 * falling back to restart_lsn, which is a valid-looking position later than
 * the answer and would make the caller advance a slot past changes it has not
 * replicated.
 *
 * Note "last" is in WAL order, not timestamp order: a transaction takes its
 * commit timestamp before inserting the record, so under concurrency a commit
 * with a slightly older timestamp can sit after the record that ends the scan.
 * The result is therefore never too late, but can be a few records early.
 */
static XLogRecPtr
spock_logical_replication_slot_scan(TimestampTz committs, bool *found)
{
	LogicalDecodingContext *ctx;
	ResourceOwner old_resowner = CurrentResourceOwner;
	XLogRecPtr	retlsn = InvalidXLogRecPtr;
	XLogRecPtr	start_lsn = MyReplicationSlot->data.restart_lsn;
	XLogRecPtr	end_of_wal;

	Assert(!XLogRecPtrIsInvalid(start_lsn));	/* checked by the caller */

	*found = false;

	/*
	 * Fix the upper bound of the scan before reading anything.
	 *
	 * The page_read callback used below waits for WAL rather than reporting
	 * its end: once the reader catches up with the flush position it sleeps
	 * in pg_usleep() until somebody appends more, which on an idle node is
	 * never.
	 */
	end_of_wal = GetFlushRecPtr(NULL);

	PG_TRY();
	{
		/*
		 * Create our decoding context in fast_forward mode, passing start_lsn
		 * as InvalidXLogRecPtr, so that we start processing from my slot's
		 * confirmed_flush.
		 */
		ctx = CreateDecodingContext(InvalidXLogRecPtr,
									NIL,
									true,	/* fast_forward */
									XL_ROUTINE(.page_read = read_local_xlog_page,
											   .segment_open = wal_segment_open,
											   .segment_close = wal_segment_close),
									NULL, NULL, NULL);

		/*
		 * Start reading at the slot's restart_lsn, which we know to point to
		 * a valid record.
		 */
		XLogBeginRead(ctx->reader, start_lsn);

		/* invalidate non-timetravel entries */
		InvalidateSystemCaches();

		while (ctx->reader->EndRecPtr < end_of_wal)
		{
			char	   *errm = NULL;
			XLogRecord *record;
			xl_xact_commit *xlrec;
			uint8		info;

			/* Keep this ahead of the continue's below, or they skip it */
			CHECK_FOR_INTERRUPTS();

			record = XLogReadRecord(ctx->reader, &errm);
			if (errm)
				elog(ERROR, "could not find record while advancing replication slot: %s",
					 errm);

			/*
			 * A NULL record with no message means the reader gave up short of
			 * end_of_wal - it does that on a historic timeline, say after the
			 * upstream of a cascading standby was promoted mid-scan.  The
			 * scan result is then truncated rather than wrong: too early,
			 * never too late.
			 */
			if (record == NULL)
				break;

			if (record->xl_rmid != RM_XACT_ID)
				continue;

			/*
			 * Only the commit opcodes carry a commit timestamp; aborts,
			 * prepares and XLOG_XACT_ASSIGNMENT do not.  COMMIT PREPARED has
			 * to be included even though Spock never produces one: WAL is
			 * cluster-wide, so another application on this instance can, and
			 * ignoring its commit lets the scan run past it and return an LSN
			 * that is too late.
			 */
			info = XLogRecGetInfo(ctx->reader) & XLOG_XACT_OPMASK;
			if (info != XLOG_XACT_COMMIT && info != XLOG_XACT_COMMIT_PREPARED)
				continue;

			/*
			 * This origin test is what confines the scan to local commits,
			 * and nothing below can stand in for it: xact_time is the local
			 * commit time even on a replicated transaction, so without this a
			 * commit from another node is indistinguishable from one of ours.
			 */
			if (XLogRecGetOrigin(ctx->reader) != InvalidRepOriginId)
				continue;

			/*
			 * xl_xact_commit leads the record and xact_time is its first
			 * field for both commit opcodes, so the timestamp needs no
			 * parsing.
			 *
			 * Do not reach for pg_commit_ts instead.  Once it has been
			 * truncated past an xid it reports ts = 0, which reads here as a
			 * commit older than anything the caller can ask about; it errors
			 * out entirely when track_commit_timestamp is off; and it costs
			 * CommitTsLock plus an SLRU lookup on every commit record
			 * scanned.
			 */
			Assert(XLogRecGetDataLen(ctx->reader) >= MinSizeOfXactCommit);
			xlrec = (xl_xact_commit *) XLogRecGetData(ctx->reader);

			if (xlrec->xact_time > committs)
				break;

			retlsn = ctx->reader->EndRecPtr;
			*found = true;
		}

		/*
		 * Logical decoding could have clobbered CurrentResourceOwner during
		 * transaction management, so restore the executor's value.  (This is
		 * a kluge, but it's not worth cleaning up right now.)
		 */
		CurrentResourceOwner = old_resowner;

		/* free context, call shutdown callback */
		FreeDecodingContext(ctx);

		InvalidateSystemCaches();
	}
	PG_CATCH();
	{
		/* clear all timetravel entries */
		InvalidateSystemCaches();

		PG_RE_THROW();
	}
	PG_END_TRY();

	return retlsn;
}

/*
 * SQL function for finding the WAL position of a commit timestamp.
 *
 * Returns NULL when no commit matched, which means "cannot answer" rather than
 * "no such commit exists" - the scan cannot look behind the slot's restart_lsn.
 * Callers must check for it and abandon whatever they meant to do with the
 * result; any LSN we could invent here would be one they would act on.
 */
Datum
spock_get_lsn_from_commit_ts(PG_FUNCTION_ARGS)
{
	Name		slotname = PG_GETARG_NAME(0);
	TimestampTz targettz = PG_GETARG_TIMESTAMPTZ(1);
	XLogRecPtr	start_lsn;
	XLogRecPtr	endlsn;
	bool		found;

	Assert(!MyReplicationSlot);

	CheckSlotPermissions();

	if (RecoveryInProgress())
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("recovery is in progress"),
				 errhint("%s cannot be executed during recovery.",
						 "spock.get_lsn_from_commit_ts()")));

	/* Acquire the slot so we "own" it */
#if PG_VERSION_NUM >= 180000
	ReplicationSlotAcquire(NameStr(*slotname), true, true);
#else
	ReplicationSlotAcquire(NameStr(*slotname), true);
#endif

	/* A slot whose restart_lsn has never been reserved cannot be advanced */
	if (XLogRecPtrIsInvalid(MyReplicationSlot->data.restart_lsn))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("replication slot \"%s\" cannot be advanced",
						NameStr(*slotname)),
				 errdetail("This slot has never previously reserved WAL, or it has been invalidated.")));

	/*
	 * Keep a copy of restart_lsn for the log line below: it is emitted after
	 * the slot has been released, and MyReplicationSlot must not be read
	 * then.
	 */
	start_lsn = MyReplicationSlot->data.restart_lsn;

	/* Do the actual slot scanning */
	if (OidIsValid(MyReplicationSlot->data.database))
		endlsn = spock_logical_replication_slot_scan(targettz, &found);
	else
		elog(ERROR, "not a logical replication slot");

	ReplicationSlotRelease();

	if (!found)
	{
		elog(DEBUG1, "SPOCK get_lsn_from_commit_ts: no commit at or before %s in WAL from %X/%X for slot \"%s\"",
			 DatumGetCString(DirectFunctionCall1(timestamptz_out,
												 TimestampTzGetDatum(targettz))),
			 LSN_FORMAT_ARGS(start_lsn), NameStr(*slotname));

		PG_RETURN_NULL();
	}

	PG_RETURN_LSN(endlsn);
}

PG_FUNCTION_INFO_V1(get_apply_worker_status);
/*
 * Symbol of the 5.x C function spock.get_apply_worker_status().
 *
 * From 6.0.0 the function is SQL, over spock.get_worker_status().  But
 * pg_upgrade from 5.x recreates the old C binding before any extension
 * update runs, and CREATE FUNCTION for a C function fails unless the symbol
 * exists in the library.  ALTER EXTENSION spock UPDATE replaces the binding
 * with the SQL version; until then, calling it raises an error.
 */
Datum
get_apply_worker_status(PG_FUNCTION_ARGS)
{
	ereport(ERROR,
			(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			 errmsg("spock.get_apply_worker_status() needs the extension update"),
			 errhint("Run ALTER EXTENSION spock UPDATE.")));
}
