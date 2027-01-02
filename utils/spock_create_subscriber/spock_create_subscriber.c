/* -------------------------------------------------------------------------
 *
 * spock_create_subscriber.c
 *		Initialize a new spock subscriber from a physical base backup
 *
 * Copyright (c) 2022-2024, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 * -------------------------------------------------------------------------
 */

/* dirent.h on port/win32_msvc expects MAX_PATH to be defined */
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <locale.h>
#include <pwd.h>
#include <signal.h>
#include <time.h>
#include <sys/types.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <stdlib.h>

/* Note the order is important for debian here. */
#if !defined(pg_attribute_printf)

/* GCC and XLC support format attributes */
#if defined(__GNUC__) || defined(__IBMC__)
#define pg_attribute_format_arg(a) __attribute__((format_arg(a)))
#define pg_attribute_printf(f,a) __attribute__((format(PG_PRINTF_ATTRIBUTE, f, a)))
#else
#define pg_attribute_format_arg(a)
#define pg_attribute_printf(f,a)
#endif

#endif

#include "libpq-fe.h"
#include "postgres_fe.h"
#include "pqexpbuffer.h"

#include "getopt_long.h"

#include "miscadmin.h"

#include "access/timeline.h"
#include "access/xlog_internal.h"
#include "catalog/pg_control.h"
#include "common/controldata_utils.h"
#include "common/file_utils.h"
#include "common/jsonapi.h"
#include "common/logging.h"
#include "mb/pg_wchar.h"
#include "port.h"

#include "spock_create_subscriber.h"

#include "spock_fe.h"

#define MAX_APPLY_DELAY 86400

/*
 * main()'s working state, threaded by pointer through each lifecycle
 * phase function below (parse_options() through
 * restart_with_spock_and_activate()) in the same order those phases run.
 * Holds every option and every piece of state one phase sets that a
 * later phase reads; pure loop/scratch locals (loop counters, one-shot
 * PQExpBuffers, pg_ctl_ret) stay local to whichever phase uses them.
 */
typedef struct SubscriberCreateContext
{
	/* Parsed options */
	char	   *subscriber_name;
	char	   *base_sub_connstr;
	char	   *base_prov_connstr;
	char	   *replication_sets;
	char	   *databases;
	char	   *postgresql_conf;
	char	   *postgresql_auto_conf;
	char	   *pg_hba_conf;
	char	   *recovery_conf;
	int			apply_delay;
	bool		force_text_transfer;
	bool		skip_disk_space_check;
	bool		stop;
	bool		drop_slot_if_exists;
	char	   *extra_basebackup_args;
	BidirectionalState bidir;
	char		bidir_manifest_path[MAXPGPATH];
	char		bidir_pending_path[MAXPGPATH];

	/* Resolved database targets */
	char	  **database_list;
	int			n_databases;

	/* State set by one phase and consumed by a later one */
	char	  **slot_names;
	char	   *sub_connstr;
	char	   *prov_connstr;
	bool		use_existing_data_dir;
	RemoteInfo *remote_info;
	char	   *remote_lsn;
	CatalogCapture capture;
} SubscriberCreateContext;

static char *argv0 = NULL;
static const char *progname;
static char *data_dir = NULL;
static char pid_file[MAXPGPATH];
static time_t start_time;

/* defined as static so that die() can close them */
static PGconn *subscriber_conn = NULL;
static PGconn *provider_conn = NULL;

/* set by sigexit_handler(); acted on by die_if_time_to_stop() */
static volatile sig_atomic_t time_to_stop = false;

/*
 * Set while a command that can block on other sessions' transactions runs, so
 * that sigexit_handler() can cancel it, as the PostgreSQL client tools do
 * (src/fe_utils/cancel.c).  See exec_cancellable().
 */
static PGcancel *volatile active_cancel = NULL;

/*
 * How long to wait for a postmaster that is shutting down, and whether we
 * gave up waiting for one that still is: die() must not send another stop to
 * it then.
 */
static int	shutdown_wait_limit = 60;
static bool postmaster_still_stopping = false;

/*
 * Set when we refuse a data directory because a postmaster we did not start
 * is running from it: die() must leave that server alone.
 */
static bool foreign_postmaster = false;

/*
 * Die unless the replication slot slot_name on conn exists and still holds
 * the WAL it needs.  A slot that max_slot_wal_keep_size invalidated is still
 * listed, with wal_status "lost" (or no restart_lsn), and START_REPLICATION on
 * it fails for ever; saying so here beats a stall report that points at
 * --stall-timeout.  what describes the node in the messages.
 */
static void
check_slot_usable(PGconn *conn, const char *slot_name, const char *what)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;

	printfPQExpBuffer(query,
					  "SELECT wal_status FROM pg_catalog.pg_replication_slots"
					  " WHERE slot_name = %s",
					  PQescapeLiteral(conn, slot_name, strlen(slot_name)));
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not check replication slot \"%s\" on %s: %s\n"),
			slot_name, what, PQerrorMessage(conn));
	}
	if (PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("replication slot \"%s\" is missing on %s; cannot start "
			  "replication from it\n"), slot_name, what);
	}
	if (PQgetisnull(res, 0, 0) || strcmp(PQgetvalue(res, 0, 0), "lost") == 0)
	{
		PQclear(res);
		die(_("replication slot \"%s\" on %s was invalidated (wal_status is "
			  "\"lost\"): the WAL it needs has been removed, probably because "
			  "max_slot_wal_keep_size is smaller than the WAL written since the "
			  "slot was created; raise it and start over with a fresh base "
			  "backup\n"), slot_name, what);
	}
	PQclear(res);
	destroyPQExpBuffer(query);
}

/*
 * Provider slots created by the plain (non-bidirectional) path that no
 * subscription uses yet.  die() drops them; a bidirectional join records its
 * slots in the manifest instead.
 */
typedef struct PendingSlot
{
	char	   *dsn;
	char	   *name;
	struct PendingSlot *next;
} PendingSlot;

static PendingSlot *pending_slots = NULL;

static void register_pending_slot(const char *dsn, const char *name);
static void release_pending_slot(const char *name);
static void drop_pending_slots(void);
static void sigexit_handler(int sig);
static void usage(void);

static int	run_pg_ctl(const char *arg);
static int	run_interruptible(const char *cmd);
static void run_basebackup(const char *provider_connstr, const char *data_dir,
						   const char *extra_basebackup_args);
static char *reset_subscriber_sysid(const char *data_dir);
static void run_pg_resetwal(const char *data_dir);
static void wait_postmaster_connection(const char *connstr);
static void wait_primary_connection(const char *connstr, int stall_timeout, int max_wait);
static void wait_postmaster_shutdown(void);


static void remove_unwanted_data(PGconn *conn);
static void drop_inherited_logical_slots(PGconn *conn);
static void check_no_spock_dependents(PGconn *conn);
static char *create_restore_point(PGconn *conn, char *restore_point_name);
static PGresult *exec_cancellable(PGconn *conn, const char *query, int max_wait,
								  bool *interrupted, bool *timed_out);
static char *create_logical_slot(PGconn *conn, const char *slot_name,
								 bool drop_if_exists, const char *already_exists_hint,
								 int max_wait);
static char *initialize_replication_slot(PGconn *conn, char *dbname,
										 char *provider_node_name, char *subscription_name,
										 bool drop_slot_if_exists, int max_wait);
static char *create_peer_slot(PGconn *peer_conn, const char *peer_slot_name,
							  int max_wait);
static char *sub_name_for(const char *local_node_name, const char *provider_node_name);
static char *get_origin_name_for_node(PGconn *conn, const char *upstream_node_name,
									  const char *conn_label, char **sub_name_out);
static void spock_subscribe(PGconn *conn, char *subscriber_name,
							char *subscriber_dsn,
							char *provider_connstr,
							char *replication_sets,
							int apply_delay,
							bool force_text_transfer,
							char *origin_name, char *remote_lsn);

static RemoteInfo *get_remote_info(PGconn *conn);

static bool extension_exists(PGconn *conn, const char *extname);
static void install_extension(PGconn *conn, const char *extname);

static void rollback_prepared_xacts(PGconn *conn);
static void CopyConfFile(char *fromfile, char *tofile, bool append);
static void WriteRecoveryConf(PQExpBuffer contents);
static void ensure_output_plugin_libraries_has_spock(const char *data_dir);
static char *read_postgres_guc(const char *data_dir, const char *name);
static void check_subscriber_config(const char *data_dir, bool bidirectional);
static void initialize_data_dir(char *data_dir, char *connstr,
								char *postgresql_conf, char *postgresql_auto_conf,
								char *pg_hba_conf, char *extra_basebackup_args);
static bool check_data_dir(char *data_dir, RemoteInfo *remoteinfo);
static void check_reused_data_dir_is_safe(const char *data_dir, RemoteInfo *remoteinfo,
										  bool bidirectional);
static void check_reused_standby(SubscriberCreateContext *ctx,
								 const char *data_dir, PGconn *provider_conn);

static char *read_sysid(const char *data_dir);



static void check_sidecar_dir_writable(const char *sidecar_path);
static void reset_catchup_recovery_settings(const char *connstr);
static char *find_other_exec_or_die(const char *argv0, const char *target);
static bool postmaster_is_alive(pid_t pid);
static long get_pgpid(void);
static void check_connected_to_local_postmaster(PGconn *conn);

static int	discover_peer_nodes(PGconn *source_conn, const char *source_node_name,
								const char *subscriber_name, const char *dbname,
								PeerNodeInfo **peers_out);
static void check_preconditions(PGconn *source_conn, const char *source_node_name,
								const char *subscriber_name,
								PeerNodeInfo *peers, int num_peers,
								int num_dbs,
								int source_slots_needed,
								int source_senders_needed,
								char **planned_slots);
static void check_backup_disk_space(PGconn *source_conn);
static void check_new_node_config(PGconn *source_conn, SubscriberCreateContext *ctx);
static void check_replication_set_equivalence(PGconn *source_conn,
											  PeerNodeInfo *peers, int num_peers);
static bool cleanup_partial_state(BidirectionalState *state, const char *subscriber_name,
								  const char *source_dsn);
static void stop_postgres_in_data_dir(void);
static bool check_sysid_matches(PGconn *conn, const char *expected_sysid);
static void maybe_test_pause_before(const char *step_name);

static void capture_catalog_state(PGconn *conn, Oid source_nodeid,
								  CatalogCapture *capture);
static void remove_unwanted_data_bidir(PGconn *conn, CatalogCapture *capture);
static void restore_replication_sets(PGconn *conn, CatalogCapture *capture);
static void verify_replication_sets_restored(PGconn *conn, CatalogCapture *capture);
static void create_catchup_subscription(PGconn *subscriber_conn, const char *source_sub_name,
										const char *source_dsn, const char *replication_sets,
										const char *source_slot_name, const char *source_restore_lsn);
static void create_disabled_peer_subscriptions(PGconn *subscriber_conn, PeerNodeInfo *peers,
											   int num_peers, const char *replication_sets);
static char *get_sync_event_lsn(PGconn *conn, const char *node_label);
static char *get_catchup_target_lsn(const char *source_dsn);
static bool apply_worker_is_busy(PGconn *conn, const char *sub_name);
static void wait_for_origin_progress(PGconn *conn, const char *origin_name,
									 const char *target_lsn, const char *watch_sub_name,
									 const char *context_label, int stall_timeout, int max_wait);
static void wait_for_catchup(PGconn *subscriber_conn, const char *source_sub_name,
							 const char *source_slot_name, const char *target_lsn,
							 int stall_timeout, int max_wait);
static void establish_peer_coverage_barrier(BidirectionalState *state, BidirDbState *db, PGconn *n3_conn,
											const char *prov_connstr, const char *source_node_name,
											const char *source_sub_name, const char *source_slot_name,
											const char *subscriber_name, const char *dbname,
											const char *base_prov_connstr,
											const char *captured_replication_sets,
											int stall_timeout, int max_wait);
static void clear_forwarding(PGconn *n3_conn, const char *source_dsn,
							 const char *source_sub_name, const char *source_slot_name,
							 int stall_timeout, int max_wait);
static void wait_for_sub_replicating(PGconn *conn, const char *sub_name,
									 int stall_timeout, int max_wait);
static void enable_peer_subs(PGconn *n3_conn, PeerNodeInfo *peers, int num_peers,
							 int stall_timeout, int max_wait);
static void create_subscription_on_conn(PGconn *conn, const char *sub_name,
										const char *provider_dsn, const char *repsets,
										const char *conn_label);
static void create_reverse_subscriptions(BidirectionalState *state, BidirDbState *db,
										 const char *subscriber_name,
										 const char *n3_dsn, const char *replication_sets,
										 const char *source_dsn, const char *source_node_name,
										 const char *dbname, const char *base_prov_connstr);
static void wait_for_reverse_subs_ready(BidirDbState *db, PGconn *n3_conn,
										const char *source_dsn, const char *source_node_name,
										const char *subscriber_name, int stall_timeout, int max_wait);
static void verify_dataflow_from_n3(PGconn *remote_conn, const char *remote_node_name,
									const char *subscriber_name, const char *n3_marker,
									int stall_timeout, int max_wait);
static void verify_dataflow_to_n3(PGconn *n3_conn, const char *remote_node_name,
								  const char *remote_marker, const char *slot_name,
								  const char *sub_name, int stall_timeout, int max_wait);
static void verify_bidirectional_dataflow(BidirDbState *db, PGconn *n3_conn,
										  const char *source_dsn, const char *source_node_name,
										  const char *source_sub_name, const char *subscriber_name,
										  int stall_timeout, int max_wait);
static void set_spock_readonly(PGconn *conn, const char *value);
static void force_sub_disable_during_catchup(SubscriberCreateContext *ctx);
static bool restore_exception_behaviour(PGconn *conn, BidirectionalState *state,
										bool fatal);
static Oid	get_local_node_id(PGconn *conn);

/*
 * When SIGINT/SIGTERM/SIGHUP are caught, tell the main flow to exit at the next
 * possible moment (die() is not async-signal-safe), and cancel the command
 * that is blocking it, if there is one.
 */
static void
sigexit_handler(int sig)
{
	int			save_errno = errno;
	PGcancel   *cancel = active_cancel;

	time_to_stop = true;

	/* PQcancel() is the one libpq call that is safe in a signal handler. */
	if (cancel != NULL)
	{
		char		errbuf[256];

		(void) PQcancel(cancel, errbuf, sizeof(errbuf));
	}
	errno = save_errno;
}

/*
 * Cancel the run if a signal arrived.  Called at the waiting points.
 */
void
die_if_time_to_stop(void)
{
	if (time_to_stop)
		die(_("\nCanceling...\n"));
}

/*
 * Query the source for all peer nodes in the multi-master cluster.
 * Returns the peer count; *peers_out is set to a pg_malloc0'd array.  For
 * each peer, sub_name is derived as "sub_<subscriber_name>_<peer_name>"
 * and slot_name is obtained via spock.spock_gen_slot_name() on the source.
 */
static int
discover_peer_nodes(PGconn *source_conn, const char *source_node_name,
					const char *subscriber_name, const char *dbname,
					PeerNodeInfo **peers_out)
{
	static const char *discover_sql =
		"SELECT DISTINCT n.node_name, ni.if_dsn"
		" FROM spock.subscription s"
		" JOIN spock.node n ON s.sub_origin = n.node_id"
		" JOIN spock.node_interface ni ON ni.if_id = s.sub_origin_if"
		" WHERE n.node_name != $1"
		" ORDER BY n.node_name";
	const char *paramValues[3];
	PGresult   *res;
	PGresult   *slot_res;
	int			npeers;
	PeerNodeInfo *peers;
	int			i;

	paramValues[0] = source_node_name;
	print_msg(VERBOSITY_DEBUG, _("  > %s [$1=%s]\n"), discover_sql, source_node_name);
	res = PQexecParams(source_conn, discover_sql,
					   1, NULL, paramValues, NULL, NULL, 0);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not discover peer nodes: %s"),
			PQerrorMessage(source_conn));

	npeers = PQntuples(res);
	if (npeers == 0)
	{
		PQclear(res);
		die(_("no peer nodes found; source does not appear to be part of a "
			  "multi-master cluster"));
	}

	peers = pg_malloc0(npeers * sizeof(PeerNodeInfo));

	for (i = 0; i < npeers; i++)
	{
		peers[i].node_name = pg_strdup(PQgetvalue(res, i, 0));
		peers[i].dsn = pg_strdup(PQgetvalue(res, i, 1));
		peers[i].sub_name = sub_name_for(subscriber_name, peers[i].node_name);

		paramValues[0] = dbname;
		paramValues[1] = peers[i].node_name;
		paramValues[2] = peers[i].sub_name;
		print_msg(VERBOSITY_DEBUG,
				  _("  > SELECT spock.spock_gen_slot_name($1::name, $2::name, "
					"$3::name) [$1=%s, $2=%s, $3=%s]\n"),
				  dbname, peers[i].node_name, peers[i].sub_name);
		slot_res = PQexecParams(source_conn,
								"SELECT spock.spock_gen_slot_name"
								"($1::name, $2::name, $3::name)",
								3, NULL, paramValues, NULL, NULL, 0);
		if (PQresultStatus(slot_res) != PGRES_TUPLES_OK)
			die(_("could not generate slot name for peer \"%s\": %s"),
				peers[i].node_name, PQerrorMessage(source_conn));

		peers[i].slot_name = pg_strdup(PQgetvalue(slot_res, 0, 0));
		PQclear(slot_res);

		print_msg(VERBOSITY_VERBOSE,
				  _("  discovered peer: %s (slot: %s)\n"),
				  peers[i].node_name, peers[i].slot_name);
	}

	PQclear(res);
	*peers_out = peers;
	return npeers;
}

/*
 * The forwarding path (peer -> source -> n3) and the future direct path
 * (peer -> n3) must select exactly the same changes, or a change omitted
 * on one path is lost once the direct subscription takes over.  Compare
 * every selected replication set's fingerprint between the source and
 * each peer; reject any mismatch or missing/extra set on either side.
 */
static void
check_replication_set_equivalence(PGconn *source_conn, PeerNodeInfo *peers, int num_peers)
{
	Oid			source_nodeid = get_local_node_id(source_conn);
	char	   *selected_filter = build_selected_set_name_filter(source_conn);
	RepsetFingerprintEntry *source_fps;
	int			num_source_fps;
	int			i;

	compute_repset_fingerprints(source_conn, source_nodeid, selected_filter,
								&source_fps, &num_source_fps);

	for (i = 0; i < num_peers; i++)
	{
		PGconn	   *peer_conn;
		Oid			peer_nodeid;
		RepsetFingerprintEntry *peer_fps;
		int			num_peer_fps;
		int			j;

		peer_conn = PQconnectdb(peers[i].dsn);
		if (PQstatus(peer_conn) != CONNECTION_OK)
			die(_("cannot connect to peer \"%s\": %s"),
				peers[i].node_name, PQerrorMessage(peer_conn));

		peer_nodeid = get_local_node_id(peer_conn);
		compute_repset_fingerprints(peer_conn, peer_nodeid, selected_filter,
									&peer_fps, &num_peer_fps);

		/*
		 * die() exits immediately, so none of the branches below free
		 * source_fps/peer_fps before calling it -- freeing first and then
		 * still reading source_fps[j]/peer_fps[j] in the same die() call's
		 * arguments would be a use-after-free (the process is about to exit
		 * anyway; nothing else in this file frees before die() either).
		 */
		for (j = 0; j < num_source_fps; j++)
		{
			int			k;
			bool		found = false;

			for (k = 0; k < num_peer_fps; k++)
			{
				if (strcmp(source_fps[j].set_name, peer_fps[k].set_name) != 0)
					continue;
				found = true;
				if (strcmp(source_fps[j].fingerprint, peer_fps[k].fingerprint) != 0)
					die(_("replication set \"%s\" differs between the source "
						  "and peer \"%s\" (membership, flags, columns, row "
						  "filter, or schema) -- the forwarding path and a "
						  "future direct peer subscription would not select "
						  "the same changes, risking permanently lost data "
						  "on cutover. Reconcile the definitions before "
						  "retrying.\n"),
						source_fps[j].set_name, peers[i].node_name);
				break;
			}
			if (!found)
				die(_("replication set \"%s\" exists on the source but not "
					  "on peer \"%s\"\n"), source_fps[j].set_name, peers[i].node_name);
		}
		for (j = 0; j < num_peer_fps; j++)
		{
			int			k;
			bool		found = false;

			for (k = 0; k < num_source_fps; k++)
				if (strcmp(peer_fps[j].set_name, source_fps[k].set_name) == 0)
				{
					found = true;
					break;
				}
			if (!found)
				die(_("replication set \"%s\" exists on peer \"%s\" but not "
					  "on the source\n"), peer_fps[j].set_name, peers[i].node_name);
		}

		free_repset_fingerprints(peer_fps, num_peer_fps);
		PQfinish(peer_conn);
	}

	free_repset_fingerprints(source_fps, num_source_fps);
	pg_free(selected_filter);
}

/*
 * An early warning, before the base backup is started, that the new node may
 * not have room for it.  The estimate is the total size of the source's
 * databases plus 10% for the WAL streamed while the copy runs and for growth,
 * compared with the free space on the filesystem holding --pgdata.  It is only
 * an estimate: it assumes an uncompressed copy that lands entirely on that
 * filesystem, so --skip-disk-space-check lets the join proceed regardless.
 * A check that cannot be made is reported at normal verbosity, never skipped
 * silently.  SPOCK_CREATE_SUBSCRIBER_TEST_FREE_BYTES replaces the measured
 * free space, so tests can reach every branch on any platform; it has no
 * effect unless set.
 */
static void
check_backup_disk_space(PGconn *source_conn)
{
	PGresult   *res;
	uint64		total;
	uint64		needed;
	uint64		available;
	const char *forced = getenv("SPOCK_CREATE_SUBSCRIBER_TEST_FREE_BYTES");

	res = debug_exec(source_conn,
					 "SELECT coalesce(sum(pg_database_size(oid)), 0)::bigint"
					 " FROM pg_database");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("WARNING: not checking free disk space: could not "
					"determine the size of the source's databases: %s"),
				  PQerrorMessage(source_conn));
		PQclear(res);
		return;
	}
	total = strtoull(PQgetvalue(res, 0, 0), NULL, 10);
	PQclear(res);

	if (!free_bytes_at_path(data_dir, &available))
		return;
	if (forced)
		available = strtoull(forced, NULL, 10);

	needed = total + total / 10;
	if (available < needed)
		die(_("not enough free disk space for the base backup in \"%s\": "
			  "%llu MB available, about %llu MB needed\n"
			  "Free up space or choose another --pgdata; if the backup is "
			  "compressed, or tablespaces go to other filesystems, check the "
			  "space yourself and use --skip-disk-space-check to proceed.\n"),
			data_dir,
			(unsigned long long) (available / (1024 * 1024)),
			(unsigned long long) (needed / (1024 * 1024)));
}

/*
 * The last value of a setting in the configuration files a supplied data
 * directory will start with, or NULL if they do not set it.  The files are
 * the directory's own, changed the way initialize_data_dir() changes them:
 * --postgresql-conf replaces postgresql.conf, and --postgresql-auto-conf is
 * appended to postgresql.auto.conf, which is read after postgresql.conf and
 * wins.  Only these files are read: include, include_dir and
 * include_if_exists are not followed.
 */
static char *
data_dir_setting(SubscriberCreateContext *ctx, const char *dir, const char *name)
{
	char		path[MAXPGPATH];
	char	   *val = NULL;

	if (ctx->postgresql_auto_conf)
		val = conf_file_last_value(ctx->postgresql_auto_conf, name);
	if (val == NULL)
	{
		snprintf(path, MAXPGPATH, "%s/postgresql.auto.conf", dir);
		val = conf_file_last_value(path, name);
	}
	if (val == NULL)
	{
		if (ctx->postgresql_conf)
			snprintf(path, MAXPGPATH, "%s", ctx->postgresql_conf);
		else
			snprintf(path, MAXPGPATH, "%s/postgresql.conf", dir);
		val = conf_file_last_value(path, name);
	}
	return val;
}

/*
 * The value a setting will have on the new node.  A data directory the user
 * supplied starts with its own configuration files (see data_dir_setting());
 * a setting they do not set has its built-in default.  Otherwise the new node
 * starts as a copy of the source's configuration, then --postgresql-conf
 * replaces postgresql.conf and
 * --postgresql-auto-conf is appended to postgresql.auto.conf (which beats
 * postgresql.conf).  An ALTER SYSTEM value on the source stays in effect
 * unless the auto-conf override sets it again.  A value the source took from
 * its own postgresql.conf is gone if --postgresql-conf does not set it, and
 * the built-in default applies.
 */
static char *
new_node_setting(PGconn *conn, SubscriberCreateContext *ctx, const char *name)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *val = NULL;
	char	   *source_val;
	char	   *boot_val;
	bool		from_auto;
	bool		from_conf_file;
	bool		from_process_args;

	printfPQExpBuffer(query,
					  "SELECT setting, coalesce(sourcefile, ''),"
					  " coalesce(boot_val, setting), source"
					  " FROM pg_settings WHERE name = '%s'", name);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		die(_("could not read the setting \"%s\" from the source: %s"),
			name, PQerrorMessage(conn));
	source_val = pg_strdup(PQgetvalue(res, 0, 0));
	boot_val = pg_strdup(PQgetvalue(res, 0, 2));
	if (ctx->use_existing_data_dir)
	{
		/*
		 * The directory brings its own configuration, which is not the
		 * source's: a standby on another port, say.  Nothing here is read
		 * from the source but the built-in default.
		 */
		val = data_dir_setting(ctx, data_dir, name);
		PQclear(res);
		destroyPQExpBuffer(query);
		pg_free(source_val);
		if (val == NULL)
			return boot_val;
		pg_free(boot_val);
		return val;
	}
	{
		const char *file = PQgetvalue(res, 0, 1);
		size_t		len = strlen(file);
		const char *auto_name = "postgresql.auto.conf";

		const char *source = PQgetvalue(res, 0, 3);

		from_auto = len >= strlen(auto_name) &&
			strcmp(file + len - strlen(auto_name), auto_name) == 0;
		from_conf_file = len > 0 && !from_auto;

		/*
		 * A value the source took from its own command line or environment is
		 * not part of the copied configuration: the new node is started
		 * without it.
		 */
		from_process_args = strcmp(source, "command line") == 0 ||
			strcmp(source, "environment variable") == 0;
	}
	PQclear(res);
	destroyPQExpBuffer(query);

	if (ctx->postgresql_auto_conf)
		val = conf_file_last_value(ctx->postgresql_auto_conf, name);
	if (val == NULL && !from_auto && ctx->postgresql_conf)
		val = conf_file_last_value(ctx->postgresql_conf, name);
	if (val == NULL && (from_process_args ||
						(from_conf_file && ctx->postgresql_conf)))
	{
		/*
		 * The source set this on its own command line, or in its own
		 * postgresql.conf, which --postgresql-conf replaces; nothing in the
		 * new node's configuration mentions it, so it runs with the built-in
		 * default.
		 */
		pg_free(source_val);
		return boot_val;
	}
	pg_free(boot_val);
	if (val == NULL)
		return source_val;
	pg_free(source_val);
	return val;
}

/*
 * The new node starts from the source's configuration, so what it will be
 * allowed to do is known before it exists.  After the join it has one
 * logical slot and one WAL sender for each of the source and every peer (their
 * reverse subscriptions), and it must listen where --subscriber-dsn says.
 * Neither can be fixed once the backup is promoted without starting over.
 */
static void
check_new_node_config(PGconn *source_conn, SubscriberCreateContext *ctx)
{
	int			needed = 0;
	int			extra;
	int			d;
	char	   *val;
	int			port;
	char	   *sub_dsn;
	PQconninfoOption *opts;
	char	   *errmsg = NULL;
	const char *dsn_port = DEF_PGPORT_STR;
	PQconninfoOption *o;

	/* each database has its own reverse subscriptions, so its own slots */
	for (d = 0; d < ctx->bidir.num_dbs; d++)
		needed += ctx->bidir.dbs[d].num_peers + 1;

	val = new_node_setting(source_conn, ctx, "max_replication_slots");
	if (atoi(val) < needed)
		die(_("the new node would get max_replication_slots = %s but needs "
			  "%d (one per existing node); raise it on the source or set it "
			  "with --postgresql-conf/--postgresql-auto-conf"), val, needed);
	pg_free(val);

	val = new_node_setting(source_conn, ctx, "max_wal_senders");
	if (atoi(val) < needed)
		die(_("the new node would get max_wal_senders = %s but needs %d "
			  "(one per existing node); raise it on the source or set it "
			  "with --postgresql-conf/--postgresql-auto-conf"), val, needed);
	pg_free(val);

	/*
	 * Background workers of the new node: an apply worker for each
	 * subscription (one per existing node in every database), a manager for
	 * each database, Spock's supervisor and the logical replication launcher,
	 * plus the failover slot worker, which PostgreSQL 17 and earlier run.
	 */
	extra = (PQserverVersion(source_conn) < 180000) ? 3 : 2;
	val = new_node_setting(source_conn, ctx, "max_worker_processes");
	if (atoi(val) < needed + ctx->bidir.num_dbs + extra)
		die(_("the new node would get max_worker_processes = %s but needs %d "
			  "(an apply worker per subscription, a manager per database, "
			  "the supervisor, the launcher and, before PostgreSQL 18, the "
			  "failover slot worker); raise it on the source or "
			  "set it with --postgresql-conf/--postgresql-auto-conf"),
			val, needed + ctx->bidir.num_dbs + extra);
	pg_free(val);

	val = new_node_setting(source_conn, ctx, "port");
	port = atoi(val);
	pg_free(val);

	sub_dsn = get_connstr(ctx->base_sub_connstr, ctx->database_list[0]);
	opts = PQconninfoParse(sub_dsn, &errmsg);
	if (opts == NULL)
		die(_("--subscriber-dsn (\"%s\") is not a usable connection string: %s\n"),
			redacted_connstr(sub_dsn), errmsg ? errmsg : "out of memory");
	for (o = opts; o->keyword; o++)
		if (strcmp(o->keyword, "port") == 0 && o->val != NULL && o->val[0])
			dsn_port = o->val;
	if (atoi(dsn_port) != port)
		die(_("--subscriber-dsn uses port %s but the new node would listen "
			  "on port %d, inherited from the source; set port with "
			  "--postgresql-auto-conf"), dsn_port, port);
	PQconninfoFree(opts);
	pg_free(sub_dsn);
}

/*
 * The name of the slot the join creates on the source, as spock names it.
 */
static char *
source_slot_name_for(PGconn *conn, const char *dbname, const char *provider_node,
					 const char *subscription_name)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *name;
	char	   *l1 = PQescapeLiteral(conn, dbname, strlen(dbname));
	char	   *l2 = PQescapeLiteral(conn, provider_node, strlen(provider_node));
	char	   *l3 = PQescapeLiteral(conn, subscription_name, strlen(subscription_name));

	if (l1 == NULL || l2 == NULL || l3 == NULL)
		die(_("out of memory"));
	printfPQExpBuffer(query, "SELECT spock.spock_gen_slot_name(%s, %s, %s)",
					  l1, l2, l3);
	PQfreemem(l1);
	PQfreemem(l2);
	PQfreemem(l3);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		die(_("could not generate the source slot name: %s"),
			PQerrorMessage(conn));
	name = pg_strdup(PQgetvalue(res, 0, 0));
	PQclear(res);
	destroyPQExpBuffer(query);
	return name;
}

/*
 * The peers of two databases of the source, as a message to put in front of
 * the user.
 */
static char *
peer_names_for_message(const BidirDbState *db)
{
	PQExpBuffer buf = createPQExpBuffer();
	char	   *result;
	int			i;

	for (i = 0; i < db->num_peers; i++)
		appendPQExpBuffer(buf, "%s\"%s\"", i ? ", " : "", db->peers[i].node_name);
	if (db->num_peers == 0)
		appendPQExpBufferStr(buf, "none");
	result = pg_strdup(buf->data);
	destroyPQExpBuffer(buf);
	return result;
}

/*
 * Refuse a join whose databases do not have the same peers.  Peers come from
 * each database's own subscriptions, and the join gives the new node a slot
 * and a WAL sender on every peer for every database, so one database with
 * another set of peers would make those counts, and the join itself, depend
 * on which database is looked at.
 */
static void
check_same_peers(const BidirDbState *first, const BidirDbState *other)
{
	int			i;
	int			j;
	bool		same = (first->num_peers == other->num_peers);

	for (i = 0; same && i < other->num_peers; i++)
	{
		for (j = 0; j < first->num_peers; j++)
			if (strcmp(other->peers[i].node_name, first->peers[j].node_name) == 0)
				break;
		if (j == first->num_peers)
			same = false;
	}
	if (!same)
	{
		char	   *a = peer_names_for_message(first);
		char	   *b = peer_names_for_message(other);

		die(_("database \"%s\" has the peers %s but database \"%s\" has the "
			  "peers %s; --bidirectional needs the same peers in every "
			  "database\n"), first->dbname, a, other->dbname, b);
	}
}

/*
 * The database a peer is reached at.  A DSN that names none connects to the
 * default database, so ask the peer which that is.
 */
static char *
peer_database_name(const PeerNodeInfo *peer)
{
	char	   *name = get_connstr_dbname(peer->dsn);
	PGconn	   *conn;
	PGresult   *res;

	if (name != NULL)
		return name;

	conn = connectdb(peer->dsn);
	res = debug_exec(conn, "SELECT current_database()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		die(_("could not find the database of peer \"%s\": %s"),
			peer->node_name, PQerrorMessage(conn));
	name = pg_strdup(PQgetvalue(res, 0, 0));
	PQclear(res);
	PQfinish(conn);
	return name;
}

/*
 * Refuse databases that would get the same replication slot name.  Spock
 * builds the name from the database name with every character outside
 * [a-z0-9_] turned into an underscore (and cuts it short), so "app-prod" and
 * "app_prod" collide; the second slot would then fail to be created, or with
 * --drop-slot-if-exists replace the first one.
 */
static void
check_distinct_slot_names(const char *first_db, const char *first_slot,
						  const char *other_db, const char *other_slot,
						  const char *where)
{
	if (strcmp(first_slot, other_slot) == 0)
		die(_("databases \"%s\" and \"%s\" would use the same replication "
			  "slot name \"%s\" on %s; --bidirectional needs a distinct "
			  "name for each database\n"),
			first_db, other_db, first_slot, where);
}

/*
 * Verify that the source cluster and all peers meet the requirements for
 * a bidirectional join: Spock >= 6.0.0 on every node, track_commit_timestamp
 * on, no pending DDL, an actual full-mesh subscription graph (not just a
 * count), replication-set/schema equivalence across the source and every
 * peer, peer connectivity, a subscriber name that does not collide with a
 * node, and that the source and each peer can host their part of the join
 * (see check_node_ready_for_join()).
 */
static void
check_preconditions(PGconn *source_conn, const char *source_node_name,
					const char *subscriber_name,
					PeerNodeInfo *peers, int num_peers,
					int num_dbs,
					int source_slots_needed, int source_senders_needed,
					char **planned_slots)
{
	PGresult   *res;
	int			i;
	int			total_nodes = num_peers + 1;
	char	  **all_names = pg_malloc(total_nodes * sizeof(char *));

	all_names[0] = pg_strdup(source_node_name);
	for (i = 0; i < num_peers; i++)
		all_names[i + 1] = pg_strdup(peers[i].node_name);

	check_spock_version_at_least_6(source_conn, "source");

	/* The new node's name must not collide with a member of the mesh. */
	for (i = 0; i < total_nodes; i++)
		if (strcmp(all_names[i], subscriber_name) == 0)
			die(_("the subscriber name \"%s\" is already used by a node of the "
				  "cluster being joined; choose another --subscriber-name"),
				subscriber_name);

	/*
	 * Source: the base backup holds two WAL senders (-X s) and, unless the
	 * caller turned it off, a temporary physical slot; each database's
	 * logical source slot needs one more unless it replaces a stale one. Once
	 * the backup is over, each database's catchup subscription keeps a WAL
	 * sender.  The caller works out both counts.
	 */
	{
		char	   *rev = sub_name_for(source_node_name, subscriber_name);

		check_node_ready_for_join(source_conn, "source", source_slots_needed,
								  source_senders_needed, num_dbs,
								  subscriber_name, rev, NULL);
		pg_free(rev);
	}

	/* track_commit_timestamp must be on at the source */
	res = debug_exec(source_conn, "SHOW track_commit_timestamp");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not check track_commit_timestamp: %s"),
			PQerrorMessage(source_conn));
	if (strcmp(PQgetvalue(res, 0, 0), "on") != 0)
		die(_("track_commit_timestamp must be on for bidirectional join (source)"));
	PQclear(res);

	/*
	 * Everything committed on the source so far must have reached its
	 * existing peers, i.e. nothing (DDL or data) is still in flight to them.
	 * spock.queue's row count is not a usable signal here: queue_message()
	 * (spock_queue.c) only ever inserts into it, so its count is
	 * monotonically non-decreasing and is never zero on any node that has
	 * replicated so much as a single DDL statement.
	 */
	wait_for_outbound_drain(source_conn, planned_slots, num_dbs);

	/* Full-mesh directed-graph check, from the source's own perspective. */
	check_mesh_edges(source_conn, source_node_name, all_names, total_nodes);

	/*
	 * Per-peer: connectivity, Spock version, track_commit_timestamp, and the
	 * full-mesh directed-graph check from each peer's own perspective (a mesh
	 * that's only complete as seen from the source is not a mesh).
	 */
	for (i = 0; i < num_peers; i++)
	{
		PGconn	   *peer_conn;

		print_msg(VERBOSITY_VERBOSE,
				  _("  checking peer %s ...\n"), peers[i].node_name);

		peer_conn = PQconnectdb(peers[i].dsn);
		if (PQstatus(peer_conn) != CONNECTION_OK)
			die(_("cannot connect to peer \"%s\": %s"),
				peers[i].node_name, PQerrorMessage(peer_conn));

		check_peer_identity(peer_conn, peers[i].node_name);
		check_spock_version_at_least_6(peer_conn, peers[i].node_name);

		/*
		 * the peer's slot for n3 and its reverse subscription come later; the
		 * peer gets a slot and a WAL sender for each database, as every
		 * database has the same peers
		 */
		{
			char	   *rev = sub_name_for(peers[i].node_name, subscriber_name);

			check_node_ready_for_join(peer_conn, peers[i].node_name,
									  num_dbs, num_dbs, num_dbs,
									  subscriber_name, rev, peers[i].slot_name);
			pg_free(rev);
		}

		res = debug_exec(peer_conn, "SHOW track_commit_timestamp");
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			/*
			 * die() exits immediately -- PQerrorMessage() needs peer_conn
			 * still open, so PQfinish() must not run first (that would be a
			 * use-after-free when die()'s own formatting reads it).
			 */
			PQclear(res);
			die(_("could not check track_commit_timestamp on peer \"%s\": %s"),
				peers[i].node_name, PQerrorMessage(peer_conn));
		}
		if (strcmp(PQgetvalue(res, 0, 0), "on") != 0)
		{
			PQclear(res);
			PQfinish(peer_conn);
			die(_("track_commit_timestamp must be on for bidirectional join "
				  "(peer \"%s\")"), peers[i].node_name);
		}
		PQclear(res);

		check_mesh_edges(peer_conn, peers[i].node_name, all_names, total_nodes);

		PQfinish(peer_conn);
	}

	/* Replication-set & schema equivalence: run once the mesh is sound. */
	check_replication_set_equivalence(source_conn, peers, num_peers);

	for (i = 0; i < total_nodes; i++)
		pg_free(all_names[i]);
	pg_free(all_names);

	print_msg(VERBOSITY_NORMAL, _("Preconditions verified.\n"));
}

/* How long to wait for a started postmaster to show up in its pid file. */
#define POSTMASTER_START_WAIT_SECS	60

/*
 * If data_dir holds a running postmaster, stop it (fast mode) and wait
 * for shutdown.  No-op if data_dir is unset, doesn't exist, or has no
 * postmaster.pid.
 */
static void
stop_postgres_in_data_dir(void)
{
	struct stat st;

	if (data_dir == NULL || !data_dir[0] || !file_exists(data_dir))
		return;

	snprintf(pid_file, MAXPGPATH, "%s/postmaster.pid", data_dir);
	if (stat(pid_file, &st) == 0)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("  stopping postgres in %s ...\n"), data_dir);
		run_pg_ctl("stop -m fast");
		wait_postmaster_shutdown();
	}
}

/*
 * Check whether conn's system_identifier (from pg_control_system())
 * matches expected_sysid.  Any failure to confirm -- query error, no
 * row, or an outright mismatch -- returns false.
 */
static bool
check_sysid_matches(PGconn *conn, const char *expected_sysid)
{
	PGresult   *res;
	bool		matches;

	res = debug_exec(conn, "SELECT system_identifier FROM pg_control_system()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		PQclear(res);
		return false;
	}
	matches = strcmp(PQgetvalue(res, 0, 0), expected_sysid) == 0;
	PQclear(res);
	return matches;
}

/*
 * Outcome of an idempotent drop-if-exists cleanup operation.  A plain bool
 * can't tell "nothing to do" apart from "confirmed gone", which callers
 * that gate further action (or --cleanup's own retry decision) on actual
 * removal need to distinguish from a query failure.
 */
typedef enum
{
	CLEANUP_DROP_FAILED,		/* query failed; removal not confirmed */
	CLEANUP_DROP_ABSENT,		/* query succeeded; resource did not exist */
	CLEANUP_DROP_REMOVED		/* query succeeded; resource was dropped */
} CleanupDropOutcome;

/*
 * Drop the replication slot named slot_name on conn if it exists.
 * node_label identifies the node in progress/warning messages.
 */
static CleanupDropOutcome
drop_logical_slot_if_exists(PGconn *conn, const char *slot_name, const char *node_label)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	CleanupDropOutcome outcome;
	char	   *quoted = PQescapeLiteral(conn, slot_name, strlen(slot_name));

	if (quoted == NULL)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("warning: could not drop slot %s on %s: %s\n"),
				  slot_name, node_label, PQerrorMessage(conn));
		destroyPQExpBuffer(query);
		return CLEANUP_DROP_FAILED;
	}
	printfPQExpBuffer(query,
					  "SELECT pg_drop_replication_slot(slot_name)"
					  " FROM pg_replication_slots"
					  " WHERE slot_name = %s",
					  quoted);
	PQfreemem(quoted);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("warning: could not drop slot %s on %s: %s\n"),
				  slot_name, node_label, PQerrorMessage(conn));
		outcome = CLEANUP_DROP_FAILED;
	}
	else if (PQntuples(res) > 0)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("  dropped slot %s on %s\n"), slot_name, node_label);
		outcome = CLEANUP_DROP_REMOVED;
	}
	else
		outcome = CLEANUP_DROP_ABSENT;
	PQclear(res);

	destroyPQExpBuffer(query);
	return outcome;
}

/*
 * Drop the reverse subscription named "sub_<node_name>_<subscriber_name>"
 * on conn, via spock.sub_drop(..., ifexists := true) -- an absent
 * subscription is not an error.  node_label identifies the node in
 * progress/warning messages.  spock.sub_drop() itself returns whether it
 * found and dropped a subscription, which is read back here to distinguish
 * CLEANUP_DROP_ABSENT from CLEANUP_DROP_REMOVED; CLEANUP_DROP_FAILED (and a
 * warning) is returned only on an actual query failure.  spock.sub_drop()
 * is declared RETURNS oid in the catalog (sql/spock--6.0.0.sql) even
 * though its C implementation (spock_drop_subscription) returns a bool
 * Datum, so the wire text is "0"/"1", not "f"/"t" -- compare against "0"
 * rather than checking for boolean-formatted text.
 */
static CleanupDropOutcome
drop_reverse_sub(PGconn *conn, const char *node_name, const char *subscriber_name,
				 const char *node_label)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *reverse_sub = sub_name_for(node_name, subscriber_name);
	CleanupDropOutcome outcome;

	printfPQExpBuffer(query, "SELECT spock.sub_drop(%s, true)",
					  PQescapeLiteral(conn, reverse_sub, strlen(reverse_sub)));
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("warning: could not drop reverse subscription %s on %s: %s\n"),
				  reverse_sub, node_label, PQerrorMessage(conn));
		outcome = CLEANUP_DROP_FAILED;
	}
	else if (strcmp(PQgetvalue(res, 0, 0), "0") != 0)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("  dropped reverse subscription %s on %s\n"),
				  reverse_sub, node_label);
		outcome = CLEANUP_DROP_REMOVED;
	}
	else
		outcome = CLEANUP_DROP_ABSENT;
	PQclear(res);

	pg_free(reverse_sub);
	destroyPQExpBuffer(query);
	return outcome;
}

/*
 * True if sub_name is n3's subscription from a peer whose slot this run did
 * not record as created, yet a slot of that name exists on the peer.  Such a
 * slot belongs to something else; spock.sub_drop() would drop it along with
 * the subscription.  Returns false when that cannot be established, e.g. the
 * peer is unreachable.
 */
static bool
peer_slot_not_ours(BidirDbState *db, const char *sub_name)
{
	int			i;

	for (i = 0; i < db->num_peers; i++)
	{
		PeerNodeInfo *peer = &db->peers[i];
		PQExpBuffer query;
		PGconn	   *conn;
		PGresult   *res;
		bool		exists = false;

		if (!peer->sub_name || strcmp(peer->sub_name, sub_name) != 0)
			continue;
		if (peer->slot_creation_lsn && peer->slot_creation_lsn[0])
			return false;
		if (!peer->dsn || !peer->dsn[0] || !peer->slot_name || !peer->slot_name[0])
			return false;

		conn = PQconnectdb(peer->dsn);
		if (PQstatus(conn) == CONNECTION_OK)
		{
			query = createPQExpBuffer();
			printfPQExpBuffer(query,
							  "SELECT 1 FROM pg_catalog.pg_replication_slots WHERE slot_name = %s",
							  PQescapeLiteral(conn, peer->slot_name, strlen(peer->slot_name)));
			res = PQexec(conn, query->data);
			exists = PQresultStatus(res) == PGRES_TUPLES_OK && PQntuples(res) > 0;
			PQclear(res);
			destroyPQExpBuffer(query);
		}
		PQfinish(conn);
		return exists;
	}
	return false;
}

/*
 * Drop every subscription this run may have created on n3 itself: the
 * catchup subscription to the source and any disabled peer subscriptions.
 * A freshly-provisioned n3 has no other legitimate spock.subscription
 * rows, so it's safe to drop everything found -- but only once node_sysid
 * confirms node_dsn still reaches that same n3, since a manifest can
 * outlive the node it describes (DNS change, load balancer, reused port).
 * node_dsn is only set once node_create() has run, so its absence just
 * means there's nothing on n3 yet, and this returns true without doing
 * anything.  spock.sub_drop() on n3 kills that subscription's local apply
 * worker and drops the matching remote slot on its origin itself, so n3
 * never needs to be stopped just to release a slot it holds open
 * elsewhere.
 */
static bool
cleanup_verified_subscriber_node(BidirectionalState *state, BidirDbState *db,
								 const char *subscriber_name)
{
	PGconn	   *n3_conn;
	PGresult   *res;
	PQExpBuffer query;
	int			i;
	bool		fully_cleaned = true;

	if (!db->node_dsn || !db->node_dsn[0])
		return true;

	n3_conn = PQconnectdb(db->node_dsn);
	if (PQstatus(n3_conn) != CONNECTION_OK)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("warning: cannot connect to subscriber \"%s\"; its "
					"subscription(s) may still exist: %s\n"),
				  subscriber_name, PQerrorMessage(n3_conn));
		PQfinish(n3_conn);
		return false;
	}

	if (!state->node_sysid || !state->node_sysid[0] ||
		!check_sysid_matches(n3_conn, state->node_sysid))
	{
		print_msg(VERBOSITY_NORMAL,
				  _("warning: node_dsn for subscriber \"%s\" cannot be "
					"confirmed to still identify the node this run "
					"created (missing or mismatched system identifier); "
					"refusing to drop subscriptions there. Investigate "
					"manually.\n"), subscriber_name);
		PQfinish(n3_conn);
		return false;
	}

	query = createPQExpBuffer();
	res = debug_exec(n3_conn, "SELECT sub_name FROM spock.subscription");
	if (PQresultStatus(res) == PGRES_TUPLES_OK)
	{
		for (i = 0; i < PQntuples(res); i++)
		{
			char	   *sub_name = PQgetvalue(res, i, 0);
			PGresult   *drop_res;

			if (peer_slot_not_ours(db, sub_name))
			{
				print_msg(VERBOSITY_NORMAL,
						  _("warning: left subscriber subscription %s in place: its "
							"slot on the peer was not created by this run; remove "
							"or rename that slot, then run --cleanup again\n"),
						  sub_name);
				fully_cleaned = false;
				continue;
			}

			printfPQExpBuffer(query, "SELECT spock.sub_drop(%s, true)",
							  PQescapeLiteral(n3_conn, sub_name, strlen(sub_name)));
			drop_res = debug_exec(n3_conn, query->data);
			if (PQresultStatus(drop_res) == PGRES_TUPLES_OK)
				print_msg(VERBOSITY_NORMAL,
						  _("  dropped subscriber subscription %s\n"),
						  sub_name);
			else
			{
				print_msg(VERBOSITY_NORMAL,
						  _("warning: could not drop subscriber "
							"subscription %s: %s\n"),
						  sub_name, PQerrorMessage(n3_conn));
				fully_cleaned = false;
			}
			PQclear(drop_res);
		}
	}
	else
	{
		print_msg(VERBOSITY_NORMAL,
				  _("warning: could not list subscriptions on "
					"subscriber \"%s\": %s\n"),
				  subscriber_name, PQerrorMessage(n3_conn));
		fully_cleaned = false;
	}
	PQclear(res);
	destroyPQExpBuffer(query);

	PQfinish(n3_conn);

	return fully_cleaned;
}

/*
 * A join that died while n3 ran under sub_disable left that in n3's
 * postgresql.auto.conf; put the configured value back.  This runs once, after
 * every database's subscriptions are dropped: the setting is per instance, and
 * restoring it earlier would let a catchup subscription of a database not yet
 * cleaned up run under the cluster's own policy.  Best effort -- a failure is
 * a warning, with the value to put back, and must not keep the rest of the
 * cleanup from finishing.  As for the drops, the node must still be the one
 * this run created.
 */
static void
restore_exception_behaviour_for_cleanup(BidirectionalState *state,
										const char *subscriber_name)
{
	PGconn	   *n3_conn;
	char	   *orig;
	int			d;
	const char *dsn = NULL;

	if (state->exception_behaviour_orig == NULL)
		return;

	for (d = 0; d < state->num_dbs && dsn == NULL; d++)
		if (state->dbs[d].node_dsn && state->dbs[d].node_dsn[0])
			dsn = state->dbs[d].node_dsn;
	if (dsn == NULL)
		return;

	orig = pg_strdup(state->exception_behaviour_orig);
	n3_conn = PQconnectdb(dsn);
	if (PQstatus(n3_conn) != CONNECTION_OK ||
		!state->node_sysid || !state->node_sysid[0] ||
		!check_sysid_matches(n3_conn, state->node_sysid) ||
		!restore_exception_behaviour(n3_conn, state, false))
		print_msg(VERBOSITY_NORMAL,
				  _("warning: spock.exception_behaviour on subscriber "
					"\"%s\" may still be 'sub_disable'; its configured "
					"value was '%s'.  Put it back with ALTER SYSTEM when "
					"the node is used.\n"),
				  subscriber_name, orig);
	PQfinish(n3_conn);
	pg_free(orig);
}

/*
 * Drop resources this run may have created on the source and each peer:
 * the source's replication slot and reverse subscription (if recorded as
 * created), and each peer's replication slot and reverse subscription.
 * Unlike n3 (a freshly-provisioned node with no unrelated subscriptions,
 * see cleanup_verified_subscriber_node()), the source and peers have their
 * own pre-existing state that must not be touched -- so every drop here is
 * gated by a flag or an LSN this run itself recorded, and reverse
 * subscriptions are targeted by name via drop_reverse_sub() rather than
 * dropping everything found.
 */
static bool
cleanup_upstream_node_resources(BidirDbState *db, const char *subscriber_name,
								const char *source_dsn)
{
	PGconn	   *source_conn;
	PGresult   *res;
	int			i;
	bool		fully_cleaned = true;

	source_conn = PQconnectdb(source_dsn);
	if (PQstatus(source_conn) != CONNECTION_OK)
	{
		if (db->source_slot_name && db->source_slot_name[0])
		{
			print_msg(VERBOSITY_NORMAL,
					  _("warning: cannot connect to source node; slot %s "
						"may still exist: %s\n"),
					  db->source_slot_name, PQerrorMessage(source_conn));
			fully_cleaned = false;
		}
		PQfinish(source_conn);
		source_conn = NULL;
	}

	/* Drop source replication slot if it was created */
	if (source_conn && db->source_slot_name && db->source_slot_name[0])
	{
		if (drop_logical_slot_if_exists(source_conn, db->source_slot_name,
										"the source") == CLEANUP_DROP_FAILED)
			fully_cleaned = false;
	}

	/*
	 * Drop the reverse subscription on the source if this run recorded having
	 * created it.  Unlike n3 (whose block drops every subscription it finds,
	 * since a fresh n3 has no other legitimate ones), the source has its own
	 * pre-existing, unrelated subscriptions that must not be touched -- so
	 * this is gated by the flag and targets the specific reverse subscription
	 * by name.
	 */
	if (source_conn && db->source_reverse_sub_created)
	{
		res = debug_exec(source_conn, "SELECT node_name FROM spock.node_info()");
		if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		{
			PQclear(res);
			print_msg(VERBOSITY_NORMAL,
					  _("warning: could not determine the source's node name; "
						"its reverse subscription may still exist: %s\n"),
					  PQerrorMessage(source_conn));
			fully_cleaned = false;
		}
		else
		{
			char	   *source_node_name = pg_strdup(PQgetvalue(res, 0, 0));

			PQclear(res);
			if (drop_reverse_sub(source_conn, source_node_name, subscriber_name,
								 "the source") == CLEANUP_DROP_FAILED)
				fully_cleaned = false;
			pg_free(source_node_name);
		}
	}

	/* Per-peer: drop slot and any reverse subscription */
	for (i = 0; i < db->num_peers; i++)
	{
		PeerNodeInfo *peer = &db->peers[i];
		PGconn	   *peer_conn;

		bool		recorded;

		/*
		 * Only attempt to drop -- and only require connectivity for --
		 * resources this run actually recorded as created.  Slot/sub names
		 * are deterministic, not per-run unique, so --cleanup must not touch
		 * a same-named resource from an unrelated join, nor report
		 * "incomplete" over a peer that was never touched.
		 */
		recorded = (peer->slot_creation_lsn && peer->slot_creation_lsn[0]) ||
			peer->reverse_sub_created;
		if (!recorded)
			continue;

		/* a record without an address cannot be cleaned up; do not claim to */
		if (!peer->dsn || !peer->dsn[0])
		{
			print_msg(VERBOSITY_NORMAL,
					  _("warning: the record for peer \"%s\" lists resources but "
						"no address; remove them by hand\n"),
					  peer->node_name ? peer->node_name : "?");
			fully_cleaned = false;
			continue;
		}

		peer_conn = PQconnectdb(peer->dsn);
		if (PQstatus(peer_conn) != CONNECTION_OK)
		{
			print_msg(VERBOSITY_NORMAL,
					  _("warning: cannot connect to peer \"%s\"; its slot/"
						"subscription may still exist: %s\n"),
					  peer->node_name, PQerrorMessage(peer_conn));
			fully_cleaned = false;
			PQfinish(peer_conn);
			continue;
		}

		if (peer->slot_creation_lsn && peer->slot_creation_lsn[0] &&
			peer->slot_name && peer->slot_name[0])
		{
			if (drop_logical_slot_if_exists(peer_conn, peer->slot_name,
											peer->node_name) == CLEANUP_DROP_FAILED)
				fully_cleaned = false;
		}

		/*
		 * Drop the reverse subscription (peer -> new subscriber) only if this
		 * run recorded having created it.  The sub_drop second argument is
		 * ifexists=true, so an absent subscription is not an error -- only an
		 * actual query failure counts against fully_cleaned.
		 */
		if (peer->reverse_sub_created)
		{
			if (drop_reverse_sub(peer_conn, peer->node_name, subscriber_name,
								 peer->node_name) == CLEANUP_DROP_FAILED)
				fully_cleaned = false;
		}

		PQfinish(peer_conn);
		print_msg(VERBOSITY_NORMAL,
				  _("  cleaned up peer %s\n"), peer->node_name);
	}

	if (source_conn)
		PQfinish(source_conn);

	return fully_cleaned;
}

/*
 * Start the subscriber's postmaster from data_dir if node_dsn is not
 * reachable, so the drops on n3 can run.  A failed join stops n3, and an
 * earlier --cleanup stops it again after running.  No-op when there is no
 * node_dsn, no initialized data_dir, or n3 already answers.
 */
static void
ensure_subscriber_running_for_cleanup(BidirDbState *db)
{
	PGconn	   *conn;
	char		version_file[MAXPGPATH];

	if (!db->node_dsn || !db->node_dsn[0] ||
		data_dir == NULL || !data_dir[0])
		return;

	conn = PQconnectdb(db->node_dsn);
	if (PQstatus(conn) == CONNECTION_OK)
	{
		PQfinish(conn);
		return;
	}
	PQfinish(conn);

	snprintf(version_file, MAXPGPATH, "%s/PG_VERSION", data_dir);
	if (!file_exists(version_file))
		return;

	print_msg(VERBOSITY_NORMAL,
			  _("  starting postgres in %s to clean up the subscriber ...\n"),
			  data_dir);
	if (run_pg_ctl("start -l \"spock_create_subscriber_postgres.log\"") != 0)
		print_msg(VERBOSITY_NORMAL,
				  _("warning: could not start postgres in %s\n"), data_dir);
}

/*
 * Idempotently remove bidirectional join state from all reachable nodes:
 * n3 itself, the source, and each peer, via
 * cleanup_verified_subscriber_node() and cleanup_upstream_node_resources().
 * Connectivity and drop failures are logged as warnings, not fatal, so
 * cleanup attempts every remaining resource -- but each failure is
 * tracked, and the function returns true only if every recorded resource
 * was confirmed gone.  The manifest/sidecar record (the only way to
 * retry) is removed only on a true return; an incomplete cleanup keeps
 * it and the caller exits non-zero.
 */
static bool
cleanup_partial_state(BidirectionalState *state, const char *subscriber_name,
					  const char *source_dsn)
{
	bool		fully_cleaned = true;
	int			d;

	print_msg(VERBOSITY_NORMAL,
			  _("Cleaning up partial bidirectional join state ...\n"));

	/* One postmaster serves every database; any database's DSN reaches it. */
	ensure_subscriber_running_for_cleanup(&state->dbs[0]);

	/*
	 * Every database is cleaned up even when an earlier one could not be, so
	 * one unreachable peer does not leave the other databases' slots behind.
	 */
	for (d = 0; d < state->num_dbs; d++)
	{
		BidirDbState *db = &state->dbs[d];
		char	   *db_source_dsn = get_connstr(pg_strdup(source_dsn), db->dbname);

		if (state->num_dbs > 1)
			print_msg(VERBOSITY_NORMAL,
					  _("  cleaning up database \"%s\" (the join had reached "
						"stage %s) ...\n"),
					  db->dbname, bidir_stage_name(db->stage));
		if (!cleanup_verified_subscriber_node(state, db, subscriber_name))
			fully_cleaned = false;

		if (!cleanup_upstream_node_resources(db, subscriber_name, db_source_dsn))
			fully_cleaned = false;
		pg_free(db_source_dsn);
	}

	restore_exception_behaviour_for_cleanup(state, subscriber_name);

	/*
	 * Stop n3's postmaster.  check_data_dir() and
	 * check_reused_data_dir_is_safe() explicitly support running a join into
	 * this same data_dir after a failed attempt, and that path (main(), the
	 * "start -l ..." pg_ctl call before catchup) assumes postgres is not
	 * already running here; leaving it up after `--cleanup` would make the
	 * very next retry fail outright.  The data directory itself is never
	 * removed: that is left to the operator.  Every drop above already ran
	 * while n3 was still reachable -- including the source's and each peer's
	 * reverse subscription, whose provider is n3, so dropping them needs a
	 * live connection back to it -- so this is just shutdown, not a
	 * substitute for them.
	 */
	stop_postgres_in_data_dir();

	if (!fully_cleaned)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("Cleanup incomplete: some resource(s) above could not be "
					"confirmed removed. Keeping the manifest/sidecar record "
					"so --cleanup can be retried.\n"));
		return false;
	}

	/*
	 * Every remote/local resource above was confirmed gone; now remove the
	 * retry record(s) themselves.  An unexpected removal failure here
	 * (anything but ENOENT, i.e. already gone) must also flip fully_cleaned
	 * -- otherwise the caller reports success and exits 0 while a stale
	 * record that still references now-removed resources lingers on disk,
	 * which a later --cleanup could misread as current.
	 */
	if (state->manifest_path && state->manifest_path[0])
	{
		if (unlink(state->manifest_path) == 0)
			print_msg(VERBOSITY_NORMAL,
					  _("  removed manifest %s\n"), state->manifest_path);
		else if (errno != ENOENT)
		{
			print_msg(VERBOSITY_NORMAL,
					  _("warning: could not remove manifest %s: %s\n"),
					  state->manifest_path, strerror(errno));
			fully_cleaned = false;
		}
	}

	/*
	 * Also remove any pending-cleanup sidecar, even if it wasn't the file
	 * that drove this cleanup: a stale one left behind by an earlier run
	 * whose own sidecar-unlink failed could otherwise be misread as current
	 * by a later --cleanup once the manifest above is gone, reporting
	 * resources as still-pending that were, in fact, already confirmed
	 * removed here.
	 */
	if (data_dir != NULL && data_dir[0])
	{
		char		sidecar_path[MAXPGPATH];

		snprintf(sidecar_path, MAXPGPATH, "%s.spock_bidir_pending.json", data_dir);
		if (unlink(sidecar_path) == 0)
			print_msg(VERBOSITY_NORMAL,
					  _("  removed pending sidecar %s\n"), sidecar_path);
		else if (errno != ENOENT)
		{
			print_msg(VERBOSITY_NORMAL,
					  _("warning: could not remove pending sidecar %s: %s\n"),
					  sidecar_path, strerror(errno));
			fully_cleaned = false;
		}
	}

	if (!fully_cleaned)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("Cleanup incomplete: the manifest or sidecar record could "
					"not be removed even though every resource it tracked "
					"was confirmed gone. Retry --cleanup to remove the "
					"stale record.\n"));
		return false;
	}

	print_msg(VERBOSITY_NORMAL, _("Cleanup complete.\n"));
	return true;
}


/*
 * Phase 1: parse command-line options into ctx, then validate them and
 * derive the bidirectional manifest/sidecar paths.  Handles --help
 * directly (exits).  Self-contained -- no phase runs before this one.
 */
static void
parse_options(int argc, char **argv, SubscriberCreateContext *ctx)
{
	int			i;
	int			c;
	int			optindex;

	static struct option long_options[] = {
		{"subscriber-name", required_argument, NULL, 'n'},
		{"pgdata", required_argument, NULL, 'D'},
		{"provider-dsn", required_argument, NULL, 1},
		{"subscriber-dsn", required_argument, NULL, 2},
		{"replication-sets", required_argument, NULL, 3},
		{"postgresql-conf", required_argument, NULL, 4},
		{"hba-conf", required_argument, NULL, 5},
		{"recovery-conf", required_argument, NULL, 6},
		{"stop", no_argument, NULL, 's'},
		{"drop-slot-if-exists", no_argument, NULL, 7},
		{"apply-delay", required_argument, NULL, 8},
		{"databases", required_argument, NULL, 9},
		{"extra-basebackup-args", required_argument, NULL, 10},
		{"text-types", no_argument, NULL, 11},
		{"bidirectional", no_argument, NULL, 12},
		{"stall-timeout", required_argument, NULL, 13},
		{"max-wait", required_argument, NULL, 14},
		{"cleanup", no_argument, NULL, 15},
		{"postgresql-auto-conf", required_argument, NULL, 17},
		{"skip-disk-space-check", no_argument, NULL, 18},
		{NULL, 0, NULL, 0}
	};

	/* check for --help */
	if (argc > 1)
	{
		for (i = 1; i < argc; i++)
		{
			if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-?") == 0)
			{
				usage();
				exit(0);
			}
		}
	}

	/* Option parsing and validation */
	while ((c = getopt_long(argc, argv, "D:n:sv", long_options, &optindex)) != -1)
	{
		switch (c)
		{
			case 'D':
				data_dir = expand_tilde(pg_strdup(optarg));

				/*
				 * Paths derived from data_dir (the pending sidecar) must land
				 * next to it, not inside it, so drop a trailing slash.
				 */
				canonicalize_path(data_dir);
				break;
			case 'n':
				ctx->subscriber_name = pg_strdup(optarg);
				break;
			case 1:
				ctx->base_prov_connstr = pg_strdup(optarg);
				break;
			case 2:
				ctx->base_sub_connstr = pg_strdup(optarg);
				break;
			case 3:
				ctx->replication_sets = validate_replication_set_input(pg_strdup(optarg));
				break;
			case 4:
				ctx->postgresql_conf = validated_existing_path(optarg, "postgresql.conf");
				break;
			case 5:
				ctx->pg_hba_conf = validated_existing_path(optarg, "pg_hba.conf");
				break;
			case 6:
				ctx->recovery_conf = validated_existing_path(optarg, "recovery configuration");
				break;
			case 'v':
				verbosity++;
				break;
			case 's':
				ctx->stop = true;
				break;
			case 7:
				ctx->drop_slot_if_exists = true;
				break;
			case 8:
				ctx->apply_delay = parse_checked_int(optarg, "apply-delay");
				break;
			case 9:
				ctx->databases = pg_strdup(optarg);
				break;
			case 10:
				ctx->extra_basebackup_args = pg_strdup(optarg);
				validate_extra_basebackup_args(ctx->extra_basebackup_args);
				break;
			case 11:
				ctx->force_text_transfer = true;
				break;
			case 12:
				ctx->bidir.enabled = true;
				break;
			case 13:
				ctx->bidir.stall_timeout = parse_checked_int(optarg, "stall-timeout");
				if (ctx->bidir.stall_timeout <= 0)
					die(_("--stall-timeout must be a positive integer"));
				break;
			case 14:
				ctx->bidir.max_wait = parse_checked_int(optarg, "max-wait");
				if (ctx->bidir.max_wait < 0)
					die(_("--max-wait must be a non-negative integer"));
				break;
			case 15:
				ctx->bidir.cleanup_mode = true;
				break;
			case 17:
				ctx->postgresql_auto_conf = validated_existing_path(optarg, "postgresql.auto.conf");
				break;
			case 18:
				ctx->skip_disk_space_check = true;
				break;
			default:
				fprintf(stderr, _("Unknown option\n"));
				fprintf(stderr, _("Try \"%s --help\" for more information.\n"), progname);
				exit(1);
		}
	}

	/*
	 * Sanity checks
	 */

	if (data_dir == NULL)
	{
		fprintf(stderr, _("No data directory specified\n"));
		fprintf(stderr, _("Try \"%s --help\" for more information.\n"), progname);
		exit(1);
	}
	else if (ctx->subscriber_name == NULL && !ctx->bidir.cleanup_mode)
	{
		fprintf(stderr, _("No subscriber name specified\n"));
		fprintf(stderr, _("Try \"%s --help\" for more information.\n"), progname);
		exit(1);
	}

	if (ctx->bidir.cleanup_mode && !ctx->bidir.enabled)
		die(_("--cleanup requires --bidirectional.\n"));

	if (!ctx->bidir.cleanup_mode && (!ctx->base_prov_connstr || !strlen(ctx->base_prov_connstr)))
		die(_("Provider connection string must be specified.\n"));
	if (!ctx->bidir.cleanup_mode &&
		(!ctx->base_sub_connstr || !strlen(ctx->base_sub_connstr)))
		die(_("Subscriber connection string must be specified: --subscriber-dsn "
			  "is used both for the tool's own connection to the newly "
			  "created node and, with --bidirectional, as the externally-"
			  "reachable address registered via spock.node_create() for "
			  "peers to connect back to it.\n"));

	if (ctx->apply_delay < 0)
		die(_("Apply delay cannot be negative.\n"));

	if (ctx->apply_delay > MAX_APPLY_DELAY)
		die(_("Apply delay cannot be more than %d.\n"), MAX_APPLY_DELAY);

	if (ctx->bidir.enabled)
	{
		/*
		 * n3 is joining an existing mesh, so its subscriptions must select
		 * exactly what the mesh already replicates; replication_sets is
		 * derived from the source's own subscriptions below instead.
		 */
		if (ctx->replication_sets != NULL)
			die(_("--replication-sets cannot be combined with --bidirectional; "
				  "the joining node's replication sets are detected "
				  "automatically from the cluster it is joining.\n"));

		/* The bidirectional subscriptions are created without these. */
		if (ctx->apply_delay != 0)
			die(_("--apply-delay cannot be combined with --bidirectional.\n"));
		if (ctx->force_text_transfer)
			die(_("--text-types cannot be combined with --bidirectional.\n"));
	}
	else if (!ctx->replication_sets || !strlen(ctx->replication_sets))
		ctx->replication_sets = "default,default_insert_only,ddl_sql";

	/* Build the manifest path from --pgdata */
	if (ctx->bidir.enabled || ctx->bidir.cleanup_mode)
	{
		snprintf(ctx->bidir_manifest_path, MAXPGPATH,
				 "%s/" BIDIR_MANIFEST_NAME, data_dir);
		ctx->bidir.manifest_path = ctx->bidir_manifest_path;

		/*
		 * Sidecar path for the source slot orphan-protection record (see the
		 * write near source-slot creation below) -- lives next to, not
		 * inside, data_dir, since data_dir must still be empty when this is
		 * first written (pg_basebackup requires an empty target directory).
		 */
		snprintf(ctx->bidir_pending_path, MAXPGPATH,
				 "%s.spock_bidir_pending.json", data_dir);
		if (ctx->bidir.stall_timeout == 0)
			ctx->bidir.stall_timeout = 1800;

		/*
		 * The shutdown checkpoint of a large clone can take longer than a
		 * minute; wait as long as the other waits do.
		 */
		shutdown_wait_limit = Max(shutdown_wait_limit, ctx->bidir.stall_timeout);
	}
}

/*
 * Phase 2: if --cleanup was requested, read the manifest (or, failing
 * that, the pending-cleanup sidecar), remove partial join state, and
 * exit -- this phase never returns when ctx->bidir.cleanup_mode is set.
 * A no-op otherwise.
 */
static void
run_cleanup_mode_if_requested(SubscriberCreateContext *ctx)
{
	char	   *sub_name = NULL;
	char	   *src_dsn = NULL;

	if (!ctx->bidir.cleanup_mode)
		return;

	/*
	 * A backup that failed part-way may have left the source's own manifest
	 * in the data directory, next to this run's pending record.  They name
	 * different nodes then; do not guess which one to act on.
	 */
	if (file_exists(ctx->bidir.manifest_path) &&
		file_exists(ctx->bidir_pending_path))
	{
		BidirectionalState scratch_m;
		BidirectionalState scratch_p;
		char	   *m_name = NULL;
		char	   *p_name = NULL;
		char	   *ignored_dsn = NULL;

		memset(&scratch_m, 0, sizeof(scratch_m));
		memset(&scratch_p, 0, sizeof(scratch_p));
		if (read_manifest(ctx->bidir.manifest_path, &scratch_m, &m_name,
						  &ignored_dsn) &&
			read_manifest(ctx->bidir_pending_path, &scratch_p, &p_name,
						  &ignored_dsn) &&
			strcmp(m_name, p_name) != 0)
			die(_("manifest %s belongs to node \"%s\" but the pending record "
				  "%s belongs to \"%s\"; the manifest was probably copied "
				  "from the source by an interrupted backup. Remove it and "
				  "run --cleanup again.\n"),
				ctx->bidir.manifest_path, m_name,
				ctx->bidir_pending_path, p_name);
	}

	if (read_manifest(ctx->bidir.manifest_path, &ctx->bidir, &sub_name, &src_dsn))
	{
		if (ctx->subscriber_name != NULL &&
			strcmp(ctx->subscriber_name, sub_name) != 0)
			die(_("manifest %s belongs to node \"%s\", not \"%s\"; refusing "
				  "to clean up another node's state.\n"),
				ctx->bidir.manifest_path, sub_name, ctx->subscriber_name);

		/*
		 * A completed join is a live cluster member.  --cleanup is for what a
		 * failed or interrupted join left behind; it never takes a healthy
		 * node out of the cluster.
		 */
		if (ctx->bidir.join_complete)
		{
			fprintf(stderr,
					_("Manifest %s records a completed join: node \"%s\" is a live "
					  "cluster member, and --cleanup does not remove one.\n"
					  "To remove it by hand: drop its subscriptions with "
					  "spock.sub_drop(), the reverse subscriptions on the other "
					  "nodes the same way, and the node with spock.node_drop(); "
					  "then stop it and remove its data directory.\n"
					  "If you are sure the manifest is stale, delete it and "
					  "run --cleanup again.\n"),
					ctx->bidir.manifest_path, sub_name);
			exit(1);
		}
		exit(cleanup_partial_state(&ctx->bidir, sub_name, src_dsn) ? 0 : 1);
	}

	/*
	 * No full manifest -- basebackup may never have completed.  Fall back to
	 * the pending-cleanup sidecar written right after source slot creation,
	 * so a slot orphaned by a failed/interrupted backup is still reachable by
	 * --cleanup.
	 */
	if (read_manifest(ctx->bidir_pending_path, &ctx->bidir, &sub_name, &src_dsn))
	{
		if (ctx->subscriber_name != NULL &&
			strcmp(ctx->subscriber_name, sub_name) != 0)
			die(_("pending record %s belongs to node \"%s\", not \"%s\"; "
				  "refusing to clean up another node's state.\n"),
				ctx->bidir_pending_path, sub_name, ctx->subscriber_name);

		/* cleanup_partial_state() removes the sidecar itself on success. */
		exit(cleanup_partial_state(&ctx->bidir, sub_name, src_dsn) ? 0 : 1);
	}

	/*
	 * Neither record exists -- there's no slot/subscription bookkeeping to
	 * act on, e.g. because the run died before the pending sidecar was even
	 * written.
	 */
	fprintf(stderr, _("No manifest found at %s or %s; nothing to clean up.\n"),
			ctx->bidir.manifest_path, ctx->bidir_pending_path);
	exit(0);
}

/*
 * Phase 3: resolve --databases/--provider-dsn into ctx->database_list and,
 * for --bidirectional, one join state per database.
 */
static void
resolve_database_targets(SubscriberCreateContext *ctx)
{
	/* Init random numbers used for slot suffixes, etc */
	srand(time(NULL));

	/* Parse database list or connection string. */
	if (ctx->databases != NULL)
	{
		ctx->database_list = get_database_list(ctx->databases, &ctx->n_databases);
	}
	else
	{
		char	   *dbname = get_connstr_dbname(ctx->base_prov_connstr);

		if (!dbname)
			die(_("Either provider connection string must contain database "
				  "name or --databases option must be specified.\n"));

		ctx->n_databases = 1;
		ctx->database_list = palloc(ctx->n_databases * sizeof(char *));
		ctx->database_list[0] = dbname;
	}

	if (ctx->bidir.enabled)
	{
		int			i;

		ctx->bidir.num_dbs = ctx->n_databases;
		ctx->bidir.dbs = pg_malloc0(ctx->n_databases * sizeof(BidirDbState));
		for (i = 0; i < ctx->n_databases; i++)
			ctx->bidir.dbs[i].dbname = pg_strdup(ctx->database_list[i]);
	}

	ctx->slot_names = palloc(ctx->n_databases * sizeof(char *));
}

/*
 * Phase 4: validate every resolved database's connection strings before
 * doing anything expensive.  ctx->prov_connstr/ctx->sub_connstr here are
 * just scratch -- the values used by later phases are recomputed there.
 */
static void
validate_connection_strings(SubscriberCreateContext *ctx)
{
	int			dbnum;

	for (dbnum = 0; dbnum < ctx->n_databases; dbnum++)
	{
		char	   *db = ctx->database_list[dbnum];

		ctx->prov_connstr = get_connstr(ctx->base_prov_connstr, db);
		if (!ctx->prov_connstr || !strlen(ctx->prov_connstr))
			die(_("Provider connection string is not valid.\n"));

		if (!ctx->bidir.enabled)
		{
			ctx->sub_connstr = get_connstr(ctx->base_sub_connstr, db);
			if (!ctx->sub_connstr || !strlen(ctx->sub_connstr))
				die(_("Subscriber connection string is not valid.\n"));
		}
	}
}

/*
 * Die unless the directory holding the pending-cleanup sidecar is writable:
 * it is the only record of the source slot created right after.
 */
static void
check_sidecar_dir_writable(const char *sidecar_path)
{
	char	   *dir = pg_strdup(sidecar_path);

	get_parent_directory(dir);
	if (access(dir[0] ? dir : ".", W_OK | X_OK) != 0)
		die(_("cannot write the pending-cleanup record \"%s\": %s\n"),
			sidecar_path, strerror(errno));
	pg_free(dir);
}

/*
 * Phase 4b (--bidirectional only): every check that can be made without
 * changing anything, run before the first replication slot is created, the
 * base backup is taken, or the data directory is touched.  The backup can be
 * huge and stops being reusable once the copy is promoted, so a problem that
 * can be found here must not first cost a backup.  Leaves ctx->remote_info,
 * ctx->replication_sets, bdb->peers and ctx->use_existing_data_dir set
 * for the phases that follow.
 *
 * What cannot be checked here is whether the existing nodes can connect back
 * to the new node: that needs the new node to exist.
 */
static void
bidir_preflight(SubscriberCreateContext *ctx)
{
	int			d;
	int			slots_needed;
	bool		backup_taken;
	char	  **planned_slots;
	const char *xargs = ctx->extra_basebackup_args;

	if (!ctx->bidir.enabled)
		return;

	refuse_leftover_join_records(ctx->bidir_manifest_path, ctx->bidir_pending_path);

	print_msg(VERBOSITY_NORMAL, _("Checking the join can proceed ...\n"));

	for (d = 0; d < ctx->bidir.num_dbs; d++)
	{
		int			e;

		for (e = d + 1; e < ctx->bidir.num_dbs; e++)
			if (strcmp(ctx->bidir.dbs[d].dbname, ctx->bidir.dbs[e].dbname) == 0)
				die(_("database \"%s\" is named more than once\n"),
					ctx->bidir.dbs[d].dbname);
	}

	/*
	 * The temporary physical slot pg_basebackup -X s creates (unless
	 * --extra-basebackup-args turns it off or names its own, or the directory
	 * is reused and no backup is taken), once for the whole backup.
	 */
	slots_needed = 0;
	backup_taken = (pg_check_dir(data_dir) < 2);
	planned_slots = pg_malloc0(ctx->bidir.num_dbs * sizeof(char *));
	if (backup_taken &&
		(xargs == NULL ||
		 (strstr(xargs, "--no-slot") == NULL &&
		  strstr(xargs, "--slot") == NULL &&
		  strstr(xargs, "-S") == NULL)))
		slots_needed++;

	/*
	 * First look at every database: what its cluster looks like, which
	 * replication sets it uses, who its peers are, and whether a slot of ours
	 * is already there.  The slots every database needs on the source are
	 * counted before any of them is checked for room.
	 */
	for (d = 0; d < ctx->bidir.num_dbs; d++)
	{
		BidirDbState *bdb = &ctx->bidir.dbs[d];
		char	   *db = bdb->dbname;
		char	   *sub;
		char	   *slot;
		bool		stale;

		if (ctx->bidir.num_dbs > 1)
			print_msg(VERBOSITY_NORMAL, _("Checking database %s ...\n"), db);

		ctx->prov_connstr = get_connstr(ctx->base_prov_connstr, db);
		provider_conn = connectdb(ctx->prov_connstr);
		bdb->remote_info = get_remote_info(provider_conn);

		/*
		 * Inherit the replication sets already in use by the cluster being
		 * joined, rather than accept a separately specified list -- see the
		 * die() in parse_options() that rejects --replication-sets together
		 * with --bidirectional.
		 */
		bdb->replication_sets = get_source_mesh_replication_sets(provider_conn);
		print_msg(VERBOSITY_VERBOSE,
				  _("Replication sets inherited from the existing "
					"cluster: %s\n"), bdb->replication_sets);

		bdb->num_peers = discover_peer_nodes(provider_conn,
											 bdb->remote_info->node_name,
											 ctx->subscriber_name, db,
											 &bdb->peers);
		{
			int			pi;

			for (pi = 0; pi < bdb->num_peers; pi++)
			{
				char	   *peer_db = peer_database_name(&bdb->peers[pi]);

				print_msg(VERBOSITY_DEBUG,
						  _("Discovered peer \"%s\" (dsn \"%s\", slot \"%s\")\n"),
						  bdb->peers[pi].node_name,
						  redacted_connstr(bdb->peers[pi].dsn),
						  bdb->peers[pi].slot_name);

				/*
				 * The names the join derives for the peer's slot use the
				 * source's database name, and the new node takes the source's
				 * names, so a peer must call the database the same.
				 */
				if (strcmp(peer_db, db) != 0)
					die(_("peer \"%s\" is reached at database \"%s\", not \"%s\" "
						  "as on the source; --bidirectional needs the same "
						  "database name on every node\n"),
						bdb->peers[pi].node_name, peer_db, db);
				pg_free(peer_db);
			}
		}

		/*
		 * A subscriber name taken by a node of the mesh also generates the
		 * name of a slot that mesh already uses, so report the collision
		 * itself before anything about slots.  check_preconditions() repeats
		 * the test.
		 */
		{
			int			ni;

			if (strcmp(bdb->remote_info->node_name, ctx->subscriber_name) == 0)
				ni = -1;
			else
				for (ni = 0; ni < bdb->num_peers; ni++)
					if (strcmp(bdb->peers[ni].node_name,
							   ctx->subscriber_name) == 0)
						break;
			if (ni < bdb->num_peers)
				die(_("the subscriber name \"%s\" is already used by a node of "
					  "the cluster being joined; choose another "
					  "--subscriber-name"), ctx->subscriber_name);
		}

		sub = sub_name_for(ctx->subscriber_name, bdb->remote_info->node_name);
		slot = source_slot_name_for(provider_conn, bdb->remote_info->dbname,
									bdb->remote_info->node_name, sub);
		{
			int			e;

			for (e = 0; e < d; e++)
				check_distinct_slot_names(ctx->bidir.dbs[e].dbname, planned_slots[e],
										  db, slot, "the source");
		}
		planned_slots[d] = pg_strdup(slot);
		stale = replication_slot_exists(provider_conn, slot);
		if (stale && !ctx->drop_slot_if_exists)
			die(_("replication slot \"%s\" already exists on the source; "
				  "drop it or use --drop-slot-if-exists to drop it "
				  "automatically"), slot);

		/* The logical source slot, unless it replaces a stale one. */
		if (!stale)
			slots_needed++;
		pg_free(sub);
		pg_free(slot);

		PQfinish(provider_conn);
		provider_conn = NULL;
	}

	/*
	 * Every database must have the same peers: the capacity needed on each
	 * node, and the order in which the databases are joined, rest on it.
	 */
	for (d = 1; d < ctx->bidir.num_dbs; d++)
		check_same_peers(&ctx->bidir.dbs[0], &ctx->bidir.dbs[d]);
	for (d = 1; d < ctx->bidir.num_dbs; d++)
	{
		int			e;

		for (e = 0; e < d; e++)
		{
			BidirDbState *a = &ctx->bidir.dbs[e];
			BidirDbState *b = &ctx->bidir.dbs[d];
			int			i;
			int			j;

			for (i = 0; i < a->num_peers; i++)
				for (j = 0; j < b->num_peers; j++)
					if (strcmp(a->peers[i].node_name, b->peers[j].node_name) == 0)
						check_distinct_slot_names(a->dbname, a->peers[i].slot_name,
												  b->dbname, b->peers[j].slot_name,
												  a->peers[i].node_name);
		}
	}

	/* Then check each database, and the things that are checked once. */
	for (d = 0; d < ctx->bidir.num_dbs; d++)
	{
		BidirDbState *bdb = &ctx->bidir.dbs[d];
		char	   *db = bdb->dbname;

		ctx->prov_connstr = get_connstr(ctx->base_prov_connstr, db);
		provider_conn = connectdb(ctx->prov_connstr);

		/*
		 * A base backup holds two WAL senders; each database's catchup
		 * subscription then keeps one.  A reused directory takes no backup.
		 */
		check_preconditions(provider_conn, bdb->remote_info->node_name,
							ctx->subscriber_name,
							bdb->peers, bdb->num_peers, ctx->bidir.num_dbs,
							slots_needed,
							backup_taken ? Max(2, ctx->bidir.num_dbs) : ctx->bidir.num_dbs,
							planned_slots);

		if (d == 0)
		{
			/*
			 * The programs used after the backup (the catalog strip runs
			 * pg_resetwal on the promoted copy) must exist and match this
			 * version.
			 */
			pg_free(find_other_exec_or_die(argv0, "pg_basebackup"));
			pg_free(find_other_exec_or_die(argv0, "pg_ctl"));
			pg_free(find_other_exec_or_die(argv0, "postgres"));
			pg_free(find_other_exec_or_die(argv0, "pg_resetwal"));
			check_spock_databases_listed(provider_conn, ctx->base_prov_connstr,
										 ctx->database_list, ctx->n_databases);
			check_no_native_subscriptions(provider_conn);
		}

		/*
		 * DROP EXTENSION spock CASCADE runs on the promoted copy, long after
		 * the backup; the source's catalogs are identical now, so find
		 * collateral dependents here instead.
		 */
		check_no_spock_dependents(provider_conn);

		if (d == 0)
		{
			ctx->use_existing_data_dir = check_data_dir(data_dir, bdb->remote_info);
			if (ctx->use_existing_data_dir)
			{
				check_reused_data_dir_is_safe(data_dir, bdb->remote_info, true);
				check_reused_standby(ctx, data_dir, provider_conn);
			}
			else if (!ctx->skip_disk_space_check)
				check_backup_disk_space(provider_conn);

			{
				char	   *sub_dsn = get_connstr(ctx->base_sub_connstr, db);

				check_subscriber_dsn_unused(sub_dsn);
				pg_free(sub_dsn);
			}

			check_sidecar_dir_writable(ctx->bidir_pending_path);
			check_new_node_config(provider_conn, ctx);
		}

		PQfinish(provider_conn);
		provider_conn = NULL;
	}
}

/*
 * Phase 5: create the postgres startup log file, then, for each
 * resolved database, connect to the provider and create a replication
 * slot.  --bidirectional additionally discovers peers, checks join
 * preconditions, and persists a pending-cleanup sidecar before the base
 * backup even starts, for every database in turn.  Sets ctx->remote_info (the
 * last database processed) and ctx->slot_names.
 */
static void
create_replication_slots(SubscriberCreateContext *ctx)
{
	BidirDbState *bdb = NULL;
	int			dbnum;
	int			logfd;

	/*
	 * Create log file where new postgres instance will log to while being
	 * initialized.
	 */
	logfd = open("spock_create_subscriber_postgres.log", O_CREAT | O_RDWR,
				 S_IRUSR | S_IWUSR);
	if (logfd == -1)
	{
		die(_("Creating spock_create_subscriber_postgres.log failed: %s"),
			strerror(errno));
	}
	/* Safe to close() unchecked, we didn't write */
	(void) close(logfd);

	/* Let's start the real work... */
	print_msg(VERBOSITY_NORMAL, _("%s: starting ...\n"), progname);

	for (dbnum = 0; dbnum < ctx->n_databases; dbnum++)
	{
		char	   *db = ctx->database_list[dbnum];

		ctx->prov_connstr = get_connstr(ctx->base_prov_connstr, db);
		if (!ctx->prov_connstr || !strlen(ctx->prov_connstr))
			die(_("Provider connection string is not valid.\n"));

		/* Read the remote server indetification. */
		print_msg(VERBOSITY_NORMAL,
				  _("Getting information for database %s ...\n"), db);
		provider_conn = connectdb(ctx->prov_connstr);
		ctx->remote_info = get_remote_info(provider_conn);

		/*
		 * The ordinary path clones the same physical backup, so the clone
		 * carries the provider's native subscriptions too; once promoted they
		 * would compete with the provider for its upstream slots.
		 * pg_subscription is shared, so one check covers the instance.
		 * (--bidirectional made this check in bidir_preflight().)
		 */
		if (!ctx->bidir.enabled && dbnum == 0)
			check_no_native_subscriptions(provider_conn);

		/*
		 * --bidirectional: discover peers, verify preconditions, then
		 * continue into the physical-backup pipeline below using the
		 * "sub_<subscriber>_<source>" slot naming convention.  Manifest write
		 * is deferred until after the basebackup; see the comment there.
		 */
		if (ctx->bidir.enabled)
		{
			char	   *source_sub_name;

			bdb = &ctx->bidir.dbs[dbnum];
			bdb->remote_info = ctx->remote_info;

			/*
			 * Peers, replication sets and every read-only check were settled
			 * by bidir_preflight(); nothing here may fail for a reason that
			 * could have been found before the first slot was created.
			 */
			source_sub_name = sub_name_for(ctx->subscriber_name, ctx->remote_info->node_name);

			print_msg(VERBOSITY_NORMAL,
					  _("Creating source replication slot in database %s ...\n"), db);
			print_msg(VERBOSITY_DEBUG,
					  _("Creating replication slot on source \"%s\" for future "
						"subscription \"%s\"\n"), ctx->remote_info->node_name, source_sub_name);

			/*
			 * Persist a pending-cleanup record before the slot exists, and
			 * again once it does.  A failed or interrupted backup would
			 * otherwise orphan the slot with nothing for --cleanup to find
			 * (the real manifest can't be written yet -- data_dir must stay
			 * empty for pg_basebackup), and so would a death between creating
			 * the slot and writing the record, such as a full disk.  The
			 * record is superseded and removed once the real manifest is
			 * written below.
			 *
			 * --cleanup drops the slot only if it exists, so a record of a
			 * slot that was never created does no harm.  A slot of this name
			 * that is not ours to replace is refused first, so that --cleanup
			 * never drops one this run did not create.
			 */
			bdb->source_slot_name = source_slot_name_for(provider_conn,
														 ctx->remote_info->dbname,
														 ctx->remote_info->node_name,
														 source_sub_name);
			if (replication_slot_exists(provider_conn, bdb->source_slot_name) &&
				!ctx->drop_slot_if_exists)
				die(_("replication slot \"%s\" already exists on the source; "
					  "drop it or use --drop-slot-if-exists to drop it "
					  "automatically"), bdb->source_slot_name);
			ctx->bidir.manifest_path = ctx->bidir_pending_path;
			write_manifest(&ctx->bidir, ctx->subscriber_name, ctx->base_prov_connstr);
			ctx->bidir.manifest_path = ctx->bidir_manifest_path;
			maybe_test_fail_after("source_slot_recorded");

			pg_free(bdb->source_slot_name);
			bdb->source_slot_name = initialize_replication_slot(provider_conn,
																ctx->remote_info->dbname,
																ctx->remote_info->node_name,
																source_sub_name,
																ctx->drop_slot_if_exists,
																ctx->bidir.max_wait);
			print_msg(VERBOSITY_DEBUG, _("Source replication slot created: \"%s\"\n"),
					  bdb->source_slot_name);
			bdb->stage = BIDIR_STAGE_SLOT_CREATED;
			pg_free(source_sub_name);

			ctx->bidir.manifest_path = ctx->bidir_pending_path;
			write_manifest(&ctx->bidir, ctx->subscriber_name, ctx->base_prov_connstr);
			ctx->bidir.manifest_path = ctx->bidir_manifest_path;

			if (dbnum == 0)
				maybe_test_fail_after("first_source_slot");

			PQfinish(provider_conn);
			provider_conn = NULL;
			continue;			/* the rest is for the plain mode */
		}

		/* only need to do this piece once */

		if (dbnum == 0)
		{
			ctx->use_existing_data_dir = check_data_dir(data_dir, ctx->remote_info);

			if (ctx->use_existing_data_dir)
			{
				check_reused_data_dir_is_safe(data_dir, ctx->remote_info, false);
				check_reused_standby(ctx, data_dir, provider_conn);
			}
		}

		/*
		 * Create replication slots on remote node.
		 */
		print_msg(VERBOSITY_NORMAL,
				  _("Creating replication slot in database %s ...\n"), db);
		ctx->slot_names[dbnum] = initialize_replication_slot(provider_conn,
															 ctx->remote_info->dbname,
															 ctx->remote_info->node_name,
															 ctx->subscriber_name,
															 ctx->drop_slot_if_exists,
															 ctx->bidir.enabled ? ctx->bidir.max_wait : 0);
		register_pending_slot(ctx->prov_connstr, ctx->slot_names[dbnum]);
		PQfinish(provider_conn);
		provider_conn = NULL;
	}
}

/*
 * Phase 6: take (or reuse) the physical base backup into data_dir, then
 * write the real manifest -- deferred until here because pg_basebackup
 * requires an empty target directory, and a manifest file in data_dir
 * earlier would make it look non-empty.  The pending-cleanup sidecar
 * written in create_replication_slots() covers the gap between then and
 * now; it's superseded and removed here.
 */
static void
run_basebackup_and_write_manifest(SubscriberCreateContext *ctx)
{
	ctx->prov_connstr = get_connstr(ctx->base_prov_connstr, ctx->database_list[0]);
	ctx->sub_connstr = get_connstr(ctx->base_sub_connstr, ctx->database_list[0]);

	if (!ctx->use_existing_data_dir)
		print_msg(VERBOSITY_DEBUG,
				  _("Taking a physical base backup from \"%s\" into \"%s\"\n"),
				  redacted_connstr(ctx->prov_connstr), data_dir);
	else
		print_msg(VERBOSITY_DEBUG,
				  _("Reusing existing data directory \"%s\" (already a basebackup "
					"of this source)\n"), data_dir);
	initialize_data_dir(data_dir,
						ctx->use_existing_data_dir ? NULL : ctx->prov_connstr,
						ctx->postgresql_conf, ctx->postgresql_auto_conf, ctx->pg_hba_conf,
						ctx->extra_basebackup_args);
	snprintf(pid_file, MAXPGPATH, "%s/postmaster.pid", data_dir);
	check_subscriber_config(data_dir, ctx->bidir.enabled);

	if (ctx->bidir.enabled)
	{
		write_manifest(&ctx->bidir, ctx->subscriber_name, ctx->base_prov_connstr);
		if (unlink(ctx->bidir_pending_path) != 0 && errno != ENOENT)
			print_msg(VERBOSITY_NORMAL,
					  _("warning: could not remove superseded pending sidecar "
						"%s: %s\n"), ctx->bidir_pending_path, strerror(errno));
		print_msg(VERBOSITY_NORMAL,
				  _("Bidirectional plumbing complete: %d database(s), source "
					"slot(s) created, manifest written to %s.\n"),
				  ctx->bidir.num_dbs, ctx->bidir.manifest_path);
	}
}

/*
 * Phase 7: create a restore point on the provider, bring the subscriber
 * up to it via physical recovery, and wait for it to start accepting
 * connections -- proof it has caught up.  Sets ctx->remote_lsn.
 */
static void
catchup_to_restore_point(SubscriberCreateContext *ctx)
{
	PQExpBuffer recoveryconfcontents = createPQExpBuffer();
	char	   *restore_point_name;
	int			pg_ctl_ret;

	restore_point_name = generate_restore_point_name();

	maybe_test_pause_before("restore_point");

	print_msg(VERBOSITY_NORMAL, _("Creating restore point \"%s\" on remote node ...\n"),
			  restore_point_name);
	provider_conn = connectdb(ctx->prov_connstr);

	/*
	 * The first check was made before the backup, which can take long; a
	 * native subscription enabled meanwhile would be in the clone.  Look
	 * again right before the restore point fixes what the clone contains.
	 */
	check_no_native_subscriptions(provider_conn);
	ctx->remote_lsn = create_restore_point(provider_conn, restore_point_name);
	PQfinish(provider_conn);
	provider_conn = NULL;

	/*
	 * Get subscriber db to consistent state (for lsn after slot creation).
	 */
	print_msg(VERBOSITY_NORMAL,
			  _("Bringing subscriber node to the restore point ...\n"));
	if (ctx->recovery_conf)
	{
		char		auto_conf_path[MAXPGPATH];

		CopyConfFile(ctx->recovery_conf, "postgresql.auto.conf", true);

		/*
		 * The recovery target lines are appended next; a last line without a
		 * newline would swallow the first of them (or comment it out).
		 */
		snprintf(auto_conf_path, sizeof(auto_conf_path),
				 "%s/postgresql.auto.conf", data_dir);
		ensure_trailing_newline(auto_conf_path);
	}
	else
	{
		appendPQExpBuffer(recoveryconfcontents, "primary_conninfo = '%s'\n",
						  escape_single_quotes_ascii(ctx->prov_connstr));
	}
	appendPQExpBuffer(recoveryconfcontents, "recovery_target_name = '%s'\n", restore_point_name);
	appendPQExpBuffer(recoveryconfcontents, "recovery_target_inclusive = true\n");
	appendPQExpBuffer(recoveryconfcontents, "recovery_target_action = promote\n");
	WriteRecoveryConf(recoveryconfcontents);

	free(restore_point_name);
	restore_point_name = NULL;

	/*
	 * Start subscriber node with spock disabled, and wait until it starts
	 * accepting connections which means it has caught up to the restore
	 * point.
	 *
	 * TODO: for --bidirectional this node should be network-quarantined
	 * (private socket/listen address, or a restrictive pg_hba.conf) from this
	 * first startup through the end of the join -- spock.readonly = 'local'
	 * (set later) blocks writes but not reads or peer probes.  Not
	 * implemented: --subscriber-dsn must be directly reachable, and the
	 * tool's own connections use that same DSN throughout, so restricting
	 * listen_addresses here would also lock the tool itself out.
	 */

	/*
	 * Don't let pg_ctl wait: it gives up after 60 seconds, and this start
	 * only becomes ready once the WAL of the whole base backup is replayed,
	 * which on a busy provider can take much longer -- the run would die on a
	 * server that is recovering fine and the backup would be thrown away.
	 * wait_primary_connection() below waits with the real limits and can be
	 * cancelled.
	 *
	 * Spock must not run here, because the directory still holds the source's
	 * spock catalog, but its resource manager has to be registered: the
	 * replayed WAL can contain records of it (written at a table sync, at
	 * ADD_NODE and at shutdown of the provider), and redo stops with
	 * "resource manager with ID ... not registered" at the first one, on
	 * every retry.  Loading spock in binary-upgrade mode (-b) does exactly
	 * that: spock's _PG_init() registers the resource manager and returns
	 * before it starts any worker or sets up shared memory, and the resource
	 * manager's redo only logs.  The other effects of -b (no autovacuum,
	 * superuser-only connections, no relation creation by DDL) are harmless
	 * for what runs against this server: the recovery, then the tool's
	 * superuser connections, which only drop things.
	 */
	pg_ctl_ret = run_pg_ctl("start -W -l \"spock_create_subscriber_postgres.log\" -o \"-b -c shared_preload_libraries=spock\"");
	if (pg_ctl_ret != 0)
		die(_("Postgres startup for restore point catchup failed with %d. See spock_create_subscriber_postgres.log."), pg_ctl_ret);

	wait_primary_connection(ctx->sub_connstr,
							ctx->bidir.enabled ? ctx->bidir.stall_timeout : 0,
							ctx->bidir.enabled ? ctx->bidir.max_wait : 0);
}

/*
 * Remove the recovery settings catchup_to_restore_point() wrote to
 * postgresql.auto.conf, so the source's connection string (password
 * included) is not kept in the promoted node's configuration.
 */
static void
reset_catchup_recovery_settings(const char *connstr)
{
	static const char *const stmts[] = {
		"ALTER SYSTEM RESET primary_conninfo",
		"ALTER SYSTEM RESET recovery_target_name",
		"ALTER SYSTEM RESET recovery_target_inclusive",
		"ALTER SYSTEM RESET recovery_target_action"
	};
	PGconn	   *conn = connectdb(connstr);

	for (int i = 0; i < lengthof(stmts); i++)
	{
		PGresult   *res = debug_exec(conn, stmts[i]);

		if (PQresultStatus(res) != PGRES_COMMAND_OK)
			die(_("%s failed: %s\n"), stmts[i], PQerrorMessage(conn));
		PQclear(res);
	}

	PQfinish(conn);
}

/*
 * Phase 8: strip the spock configuration pg_basebackup copied over from
 * the provider -- for --bidirectional, this also gives n3 its own
 * system identifier, verifies --subscriber-dsn actually reaches it, and
 * captures repset/table/sequence state before the catalog strip (sets
 * ctx->bidir.node_sysid, ctx->capture); for the plain path, just clears
 * each database's spock configuration.  Ends by stopping postgres so it
 * can be restarted with spock loaded.
 */
static void
strip_subscriber_catalog(SubscriberCreateContext *ctx)
{
	int			pg_ctl_ret;
	int			d;

	/*
	 * Clean any per-node data that were copied by pg_basebackup.
	 */
	print_msg(VERBOSITY_VERBOSE,
			  _("Removing old spock configuration ...\n"));

	if (ctx->bidir.enabled)
	{
		Oid			source_nodeid;
		char	   *expected_sysid;

		/*
		 * Give n3 its own permanent identity now, right after promotion and
		 * before any catalog mutation: a physical backup preserves the
		 * source's system identifier, which risks stray WAL from one cluster
		 * being mistaken for the other's, and until reset makes
		 * system_identifier useless for proving a connection actually reaches
		 * n3 rather than the source.
		 */
		print_msg(VERBOSITY_NORMAL,
				  _("Assigning a new system identifier to the subscriber node...\n"));
		pg_ctl_ret = run_pg_ctl("stop");
		if (pg_ctl_ret != 0)
			die(_("Postgres stop before resetting system identifier failed with %d."), pg_ctl_ret);
		wait_postmaster_shutdown();

		{
			sigset_t	block_set,
						old_set;

			/*
			 * Neither step below is safe to interrupt -- both write
			 * pg_control/WAL directly.  A signal landing mid-write could
			 * corrupt pg_control with no repair short of --cleanup and a
			 * fresh base backup. Block these signals across this pair of
			 * calls; any that arrives is deferred until right after.
			 */
			sigemptyset(&block_set);
			sigaddset(&block_set, SIGINT);
			sigaddset(&block_set, SIGTERM);
			sigaddset(&block_set, SIGHUP);
			sigprocmask(SIG_BLOCK, &block_set, &old_set);

			expected_sysid = reset_subscriber_sysid(data_dir);
			run_pg_resetwal(data_dir);

			sigprocmask(SIG_SETMASK, &old_set, NULL);
		}

		pg_ctl_ret = run_pg_ctl("start -l \"spock_create_subscriber_postgres.log\" -o \"-c shared_preload_libraries=''\"");
		if (pg_ctl_ret != 0)
			die(_("Postgres startup after resetting system identifier failed with %d."), pg_ctl_ret);
		wait_postmaster_connection(ctx->sub_connstr);

		subscriber_conn = connectdb(ctx->sub_connstr);

		/*
		 * --subscriber-dsn is expected to point directly at this node; verify
		 * that cheaply before running anything destructive, rather than
		 * trusting it silently.  Now that n3 has just been given its own
		 * system identifier above, a straightforward comparison is a valid
		 * proof the connection reaches n3 and not the source or any other
		 * server -- unlike before the reset, nothing else could share it.
		 */
		{
			PGresult   *sysid_res = debug_exec(subscriber_conn, "SELECT system_identifier FROM pg_control_system()");
			bool		mismatch;

			if (PQresultStatus(sysid_res) != PGRES_TUPLES_OK || PQntuples(sysid_res) != 1)
			{
				PQclear(sysid_res);
				die(_("could not verify --subscriber-dsn connects to this node: %s\n"),
					PQerrorMessage(subscriber_conn));
			}
			mismatch = strcmp(PQgetvalue(sysid_res, 0, 0), expected_sysid) != 0;
			PQclear(sysid_res);
			if (mismatch)
				die(_("--subscriber-dsn does not connect to the node at \"%s\": "
					  "system identifier mismatch. This can happen if the DSN "
					  "routes to the source node or another server; refusing "
					  "to run catalog operations against it.\n"), data_dir);
		}

		/*
		 * Persist n3's own system identifier so --cleanup can re-verify
		 * node_dsn still reaches this same node later, rather than trusting a
		 * possibly stale manifest to still point at the right server.
		 */
		ctx->bidir.node_sysid = expected_sysid;

		PQfinish(subscriber_conn);
		subscriber_conn = NULL;

		/*
		 * Everything above is once per node.  What follows is per database:
		 * the spock catalogs are per database, so each one is captured and
		 * stripped on its own connection.  (The replication origins dropped
		 * with the first are shared by all, so later passes find none.)
		 */
		for (d = 0; d < ctx->bidir.num_dbs; d++)
		{
			BidirDbState *bdb = &ctx->bidir.dbs[d];

			ctx->sub_connstr = get_connstr(ctx->base_sub_connstr, bdb->dbname);
			subscriber_conn = connectdb(ctx->sub_connstr);

			/* Capture repset/table/sequence state before the catalog strip. */
			source_nodeid = get_local_node_id(subscriber_conn);
			print_msg(VERBOSITY_DEBUG,
					  _("Capturing replication-set/table/sequence membership for "
						"local node id %u in database %s before dropping the "
						"spock extension\n"), source_nodeid, bdb->dbname);
			capture_catalog_state(subscriber_conn, source_nodeid, &bdb->capture);
			print_msg(VERBOSITY_DEBUG,
					  _("Captured %d replication set(s), %d table membership(s), "
						"%d sequence(s)\n"),
					  bdb->capture.num_repsets, bdb->capture.num_tables,
					  bdb->capture.num_sequences);

			/* Drop all origins, then guarded DROP EXTENSION. */
			print_msg(VERBOSITY_DEBUG,
					  _("Dropping replication origins and the spock extension "
						"(checking pg_depend first for non-spock objects CASCADE "
						"would collaterally drop)\n"));
			remove_unwanted_data_bidir(subscriber_conn, &bdb->capture);

			PQfinish(subscriber_conn);
			subscriber_conn = NULL;
		}
	}
	else
	{
		int			dbnum;

		for (dbnum = 0; dbnum < ctx->n_databases; dbnum++)
		{
			char	   *db = ctx->database_list[dbnum];

			ctx->sub_connstr = get_connstr(ctx->base_sub_connstr, db);

			if (!ctx->sub_connstr || !strlen(ctx->sub_connstr))
				die(_("Subscriber connection string is not valid.\n"));

			subscriber_conn = connectdb(ctx->sub_connstr);
			check_connected_to_local_postmaster(subscriber_conn);
			remove_unwanted_data(subscriber_conn);
			PQfinish(subscriber_conn);
			subscriber_conn = NULL;
		}
	}

	reset_catchup_recovery_settings(ctx->sub_connstr);

	/*
	 * Stop Postgres so we can start it again with spock
	 * (shared_preload_libraries) loaded.
	 */
	pg_ctl_ret = run_pg_ctl("stop");
	if (pg_ctl_ret != 0)
		die(_("Postgres stop after restore point catchup failed with %d. See spock_create_subscriber_postgres.log."), pg_ctl_ret);
	wait_postmaster_shutdown();
}

/*
 * Make the per-database values the phase functions read from ctx -- the
 * connection strings, what the source told us, the captured catalog state --
 * those of one database.
 */
static void
bidir_select_db(SubscriberCreateContext *ctx, BidirDbState *bdb)
{
	ctx->prov_connstr = get_connstr(ctx->base_prov_connstr, bdb->dbname);
	ctx->sub_connstr = get_connstr(ctx->base_sub_connstr, bdb->dbname);
	ctx->remote_info = bdb->remote_info;
	ctx->replication_sets = bdb->replication_sets;
}

/* Record how far one database's join has got. */
static void
bidir_set_stage(SubscriberCreateContext *ctx, BidirDbState *bdb, BidirStage stage)
{
	bdb->stage = stage;
	write_manifest(&ctx->bidir, ctx->subscriber_name, ctx->base_prov_connstr);
}

/*
 * Pass A of the bidirectional activation: everything that only makes n3 catch
 * up with the cluster.  The catchup subscription, the disabled peer
 * subscriptions, the coverage barrier and the forwarding clear all run here;
 * so do the waits that can stall on a slow or lagging peer.
 * Besides the slots and sync events the barrier creates on the source and the
 * peers, the existing cluster is untouched: no existing node subscribes to n3
 * until bidir_publish_phase().
 */
static void
bidir_catchup_phase(SubscriberCreateContext *ctx, BidirDbState *bdb,
					bool first_db, bool last_db)
{
	const char *db = bdb->dbname;
	char	   *source_sub_name;
	char	   *target_lsn;

	source_sub_name = sub_name_for(ctx->subscriber_name, ctx->remote_info->node_name);

	/*
	 * The setting is for the whole instance, so it is set once, before the
	 * first database, and put back once, after the last database has cleared
	 * its forwarding.  Nothing that is already replicating runs under it
	 * meanwhile: the peer subscriptions stay disabled until
	 * bidir_enable_peers_phase().
	 */
	if (first_db)
		force_sub_disable_during_catchup(ctx);

	print_msg(VERBOSITY_NORMAL, _("Creating catchup subscription to the source...\n"));
	print_msg(VERBOSITY_DEBUG,
			  _("Creating subscription \"%s\" to source \"%s\" using slot "
				"\"%s\", forward_origins={all}, enabled=false\n"),
			  source_sub_name, redacted_connstr(ctx->prov_connstr),
			  bdb->source_slot_name);
	create_catchup_subscription(subscriber_conn, source_sub_name, ctx->prov_connstr,
								ctx->replication_sets, bdb->source_slot_name,
								ctx->bidir.source_restore_lsn);
	print_msg(VERBOSITY_DEBUG,
			  _("Subscription \"%s\" created, origin advanced to %s, and "
				"enabled\n"), source_sub_name, ctx->bidir.source_restore_lsn);

	print_msg(VERBOSITY_NORMAL, _("Creating disabled peer subscriptions...\n"));
	create_disabled_peer_subscriptions(subscriber_conn, bdb->peers,
									   bdb->num_peers, ctx->replication_sets);

	print_msg(VERBOSITY_NORMAL, _("Getting catchup target from the source...\n"));
	target_lsn = get_catchup_target_lsn(ctx->prov_connstr);
	print_msg(VERBOSITY_DEBUG, _("Catchup target LSN: %s\n"), target_lsn);

	print_msg(VERBOSITY_NORMAL, _("Waiting for catchup to the source...\n"));
	print_msg(VERBOSITY_DEBUG,
			  _("Waiting for subscription \"%s\" (origin \"%s\") to reach "
				"LSN %s\n"), source_sub_name, bdb->source_slot_name, target_lsn);
	wait_for_catchup(subscriber_conn, source_sub_name, bdb->source_slot_name,
					 target_lsn, ctx->bidir.stall_timeout, ctx->bidir.max_wait);
	pg_free(target_lsn);
	bidir_set_stage(ctx, bdb, BIDIR_STAGE_CATCHUP_DONE);

	maybe_test_pause_before("coverage_barrier");

	print_msg(VERBOSITY_NORMAL, _("Establishing peer coverage barrier...\n"));
	establish_peer_coverage_barrier(&ctx->bidir, bdb, subscriber_conn, ctx->prov_connstr,
									ctx->remote_info->node_name, source_sub_name,
									bdb->source_slot_name, ctx->subscriber_name, db,
									ctx->base_prov_connstr, ctx->replication_sets,
									ctx->bidir.stall_timeout, ctx->bidir.max_wait);
	maybe_test_fail_after("coverage_barrier");

	print_msg(VERBOSITY_NORMAL, _("Clearing forwarding on the catchup subscription...\n"));
	clear_forwarding(subscriber_conn, ctx->prov_connstr, source_sub_name,
					 bdb->source_slot_name, ctx->bidir.stall_timeout, ctx->bidir.max_wait);
	maybe_test_fail_after("clear_forwarding");

	if (last_db)
	{
		restore_exception_behaviour(subscriber_conn, &ctx->bidir, true);
		write_manifest(&ctx->bidir, ctx->subscriber_name, ctx->base_prov_connstr);
	}

	pg_free(source_sub_name);
}

/*
 * Pass A, second part: enable the direct peer subscriptions of one database,
 * once every database has caught up and spock.exception_behaviour is back to
 * its configured value, so that they follow the cluster's own policy.  The
 * peers' slots keep what the subscriptions have not read yet.
 */
static void
bidir_enable_peers_phase(SubscriberCreateContext *ctx, BidirDbState *bdb)
{
	maybe_test_pause_before("enable_peer_subs");

	print_msg(VERBOSITY_NORMAL, _("Enabling direct peer subscriptions...\n"));
	enable_peer_subs(subscriber_conn, bdb->peers, bdb->num_peers,
					 ctx->bidir.stall_timeout, ctx->bidir.max_wait);
	maybe_test_fail_after("enable_peer_subs");
	bidir_set_stage(ctx, bdb, BIDIR_STAGE_PEERS_ENABLED);
}

/*
 * Pass B: make the join visible to the rest of the cluster.  The reverse
 * subscriptions on the source and every peer are the first change that makes
 * an existing node start replicating to n3, so they come only after pass A
 * has succeeded.
 */
static void
bidir_publish_phase(SubscriberCreateContext *ctx, BidirDbState *bdb)
{
	const char *db = bdb->dbname;
	char	   *source_sub_name;

	source_sub_name = sub_name_for(ctx->subscriber_name, ctx->remote_info->node_name);

	print_msg(VERBOSITY_NORMAL, _("Creating reverse subscriptions...\n"));
	create_reverse_subscriptions(&ctx->bidir, bdb, ctx->subscriber_name, ctx->sub_connstr,
								 ctx->replication_sets, ctx->prov_connstr,
								 ctx->remote_info->node_name, db, ctx->base_prov_connstr);
	maybe_test_fail_after("reverse_subs");

	print_msg(VERBOSITY_NORMAL, _("Waiting for reverse subscriptions to be ready...\n"));
	wait_for_reverse_subs_ready(bdb, subscriber_conn, ctx->prov_connstr,
								ctx->remote_info->node_name, ctx->subscriber_name,
								ctx->bidir.stall_timeout, ctx->bidir.max_wait);
	maybe_test_fail_after("reverse_subs_ready");
	bidir_set_stage(ctx, bdb, BIDIR_STAGE_REVERSE_DONE);

	print_msg(VERBOSITY_NORMAL, _("Verifying bidirectional replication...\n"));
	verify_bidirectional_dataflow(bdb, subscriber_conn, ctx->prov_connstr,
								  ctx->remote_info->node_name, source_sub_name,
								  ctx->subscriber_name, ctx->bidir.stall_timeout, ctx->bidir.max_wait);
	maybe_test_fail_after("verify");
	bidir_set_stage(ctx, bdb, BIDIR_STAGE_VERIFIED);

	pg_free(source_sub_name);
}

/*
 * Record the join as complete, then lift the read-only mode.  Only after every
 * subscription is verified replicating both ways.
 *
 * The record comes first: while the node is still read-only a failed write is
 * safe to treat as fatal (nothing has been written to the node, and --cleanup
 * of an in_progress manifest is the right answer).  Written after the lift, a
 * failure would leave a live, writable cluster member under a manifest that
 * lets --cleanup remove it.
 */
static void
bidir_finish_join(SubscriberCreateContext *ctx)
{
	ctx->bidir.join_complete = true;
	write_manifest(&ctx->bidir, ctx->subscriber_name, ctx->base_prov_connstr);

	print_msg(VERBOSITY_NORMAL, _("Lifting read-only mode...\n"));
	set_spock_readonly(subscriber_conn, "off");
}

/*
 * Phase 9: restart postgres with spock loaded, then bring the node
 * live -- for --bidirectional, the full go-live pipeline (local node
 * creation, readonly, replication-set restore, catchup subscription,
 * coverage barrier, forwarding clear, direct/reverse subscriptions,
 * dataflow verification, readonly lift); for the plain path, the
 * ordinary extension/origin/subscription creation per database.
 */
static void
restart_with_spock_and_activate(SubscriberCreateContext *ctx)
{
	int			pg_ctl_ret;

	/*
	 * Start the node again, now with spock active so that we can start the
	 * logical replication.  This is final start, so don't log to to special
	 * log file anymore.
	 */
	print_msg(VERBOSITY_NORMAL,
			  _("Initializing spock on the subscriber node:\n"));

	pg_ctl_ret = run_pg_ctl("start");
	if (pg_ctl_ret != 0)
		die(_("Postgres restart with spock enabled failed with %d."), pg_ctl_ret);
	wait_postmaster_connection(ctx->bidir.enabled ? ctx->sub_connstr : ctx->base_sub_connstr);

	if (ctx->bidir.enabled)
	{
		int			d;

		ctx->bidir.source_restore_lsn = pg_strdup(ctx->remote_lsn);

		/*
		 * Pass A for every database before pass B for any: nothing outside
		 * the new node changes until every database has caught up, so a
		 * failure in any of them leaves the existing nodes untouched, with
		 * only the slots recorded in the manifest to remove.  spock.readonly
		 * stays on from the first database until the last one is verified.
		 */
		for (d = 0; d < ctx->bidir.num_dbs; d++)
		{
			BidirDbState *bdb = &ctx->bidir.dbs[d];
			char	   *db = bdb->dbname;

			bidir_select_db(ctx, bdb);
			if (ctx->bidir.num_dbs > 1)
				print_msg(VERBOSITY_NORMAL, _("Database %s:\n"), db);

			subscriber_conn = connectdb(ctx->sub_connstr);

			print_msg(VERBOSITY_VERBOSE,
					  _("Creating spock extension for database %s...\n"), db);
			install_extension(subscriber_conn, "spock");

			/*
			 * Create the local node, then immediately go read-only -- no
			 * window where n3 is reachable/writable before that lands.  No
			 * origin creation here; the catchup subscription creates it
			 * later.
			 *
			 * dsn is --subscriber-dsn (sub_connstr) -- the
			 * externally-reachable address other nodes use to connect back,
			 * not a separate --node-dsn option.
			 */
			print_msg(VERBOSITY_NORMAL, _("Creating local Spock node \"%s\"...\n"),
					  ctx->subscriber_name);
			print_msg(VERBOSITY_DEBUG, _("Registering node \"%s\" with dsn \"%s\"\n"),
					  ctx->subscriber_name, redacted_connstr(ctx->sub_connstr));
			{
				PQExpBuffer nodequery = createPQExpBuffer();
				PGresult   *res;

				printfPQExpBuffer(nodequery,
								  "SELECT spock.node_create(node_name := %s, dsn := %s)",
								  PQescapeLiteral(subscriber_conn, ctx->subscriber_name,
												  strlen(ctx->subscriber_name)),
								  PQescapeLiteral(subscriber_conn, ctx->sub_connstr,
												  strlen(ctx->sub_connstr)));
				res = debug_exec_sensitive(subscriber_conn, nodequery->data, "spock.node_create");
				if (PQresultStatus(res) != PGRES_TUPLES_OK)
				{
					PQclear(res);
					die(_("could not create local node: %s\n"),
						PQerrorMessage(subscriber_conn));
				}
				PQclear(res);
				destroyPQExpBuffer(nodequery);
			}

			print_msg(VERBOSITY_NORMAL, _("Setting spock.readonly = 'local'...\n"));
			set_spock_readonly(subscriber_conn, "local");

			/* Restore what was captured before the catalog strip. */
			print_msg(VERBOSITY_NORMAL, _("Restoring replication set state...\n"));
			print_msg(VERBOSITY_DEBUG,
					  _("Restoring %d replication set(s), %d table membership(s), "
						"%d sequence(s) onto node \"%s\"\n"),
					  bdb->capture.num_repsets, bdb->capture.num_tables, bdb->capture.num_sequences,
					  ctx->subscriber_name);
			restore_replication_sets(subscriber_conn, &bdb->capture);

			bdb->node_dsn = ctx->sub_connstr;
			write_manifest(&ctx->bidir, ctx->subscriber_name, ctx->base_prov_connstr);

			bidir_catchup_phase(ctx, bdb, d == 0, d == ctx->bidir.num_dbs - 1);

			PQfinish(subscriber_conn);
			subscriber_conn = NULL;
		}

		for (d = 0; d < ctx->bidir.num_dbs; d++)
		{
			BidirDbState *bdb = &ctx->bidir.dbs[d];

			bidir_select_db(ctx, bdb);
			subscriber_conn = connectdb(ctx->sub_connstr);
			bidir_enable_peers_phase(ctx, bdb);
			PQfinish(subscriber_conn);
			subscriber_conn = NULL;
		}

		for (d = 0; d < ctx->bidir.num_dbs; d++)
		{
			BidirDbState *bdb = &ctx->bidir.dbs[d];

			bidir_select_db(ctx, bdb);
			subscriber_conn = connectdb(ctx->sub_connstr);
			bidir_publish_phase(ctx, bdb);
			PQfinish(subscriber_conn);
			subscriber_conn = NULL;
		}

		bidir_select_db(ctx, &ctx->bidir.dbs[0]);
		subscriber_conn = connectdb(ctx->sub_connstr);
		bidir_finish_join(ctx);
		PQfinish(subscriber_conn);
		subscriber_conn = NULL;

		print_msg(VERBOSITY_NORMAL,
				  _("Bidirectional join complete: node \"%s\" is a live, verified "
					"bidirectional member of the cluster.\n"),
				  ctx->subscriber_name);
	}
	else
	{
		int			dbnum;

		for (dbnum = 0; dbnum < ctx->n_databases; dbnum++)
		{
			char	   *db = ctx->database_list[dbnum];

			ctx->sub_connstr = get_connstr(ctx->base_sub_connstr, db);
			ctx->prov_connstr = get_connstr(ctx->base_prov_connstr, db);

			subscriber_conn = connectdb(ctx->sub_connstr);

			/* Create the extension. */
			print_msg(VERBOSITY_VERBOSE,
					  _("Creating spock extension for database %s...\n"), db);
			install_extension(subscriber_conn, "spock");

			/*
			 * Add the node to the cluster.  The subscription's replication
			 * origin is positioned at the point we already caught up to using
			 * physical replication.
			 */
			print_msg(VERBOSITY_NORMAL, _("Creating subscriber %s for database %s...\n"),
					  ctx->subscriber_name, db);
			print_msg(VERBOSITY_VERBOSE, _("Replication sets: %s\n"), ctx->replication_sets);

			spock_subscribe(subscriber_conn, ctx->subscriber_name, ctx->sub_connstr,
							ctx->prov_connstr, ctx->replication_sets, ctx->apply_delay,
							ctx->force_text_transfer, ctx->slot_names[dbnum],
							ctx->remote_lsn);
			release_pending_slot(ctx->slot_names[dbnum]);

			PQfinish(subscriber_conn);
			subscriber_conn = NULL;
		}
	}
}

int
main(int argc, char **argv)
{
	SubscriberCreateContext ctx = {0};

	argv0 = argv[0];
	progname = get_progname(argv[0]);
	pg_logging_init(argv[0]);
	start_time = time(NULL);
	signal(SIGINT, sigexit_handler);
	signal(SIGTERM, sigexit_handler);

	/*
	 * A run takes hours and is usually started over ssh: a dropped session
	 * must cancel it like SIGTERM, with the slot dropped and the clone
	 * stopped, unless the user shielded the run with nohup.  A closed pipe
	 * must make a write fail, not kill the tool without die().
	 */
#ifndef WIN32
	if (signal(SIGHUP, sigexit_handler) == SIG_IGN)
		signal(SIGHUP, SIG_IGN);
	signal(SIGPIPE, SIG_IGN);
#endif

	parse_options(argc, argv, &ctx);
	run_cleanup_mode_if_requested(&ctx);	/* exits if --cleanup was given */

	resolve_database_targets(&ctx);
	validate_connection_strings(&ctx);
	bidir_preflight(&ctx);
	create_replication_slots(&ctx);
	run_basebackup_and_write_manifest(&ctx);
	catchup_to_restore_point(&ctx);
	strip_subscriber_catalog(&ctx);
	restart_with_spock_and_activate(&ctx);

	/* If user does not want the node to be running at the end, stop it. */
	if (ctx.stop)
	{
		int			pg_ctl_ret;

		print_msg(VERBOSITY_NORMAL, _("Stopping the subscriber node ...\n"));
		pg_ctl_ret = run_pg_ctl("stop");
		if (pg_ctl_ret != 0)
			die(_("Stopping postgres after successful subscribtion failed with %d."), pg_ctl_ret);
		wait_postmaster_shutdown();
	}

	print_msg(VERBOSITY_NORMAL, _("All done\n"));

	return 0;
}


/*
 * Print help.
 */
static void
usage(void)
{
	printf(_("%s creates a new Spock subscriber from a base backup or a physical\n"
			 "standby of the provider.\n\n"), progname);
	printf(_("Usage:\n"));
	printf(_("  %s [OPTION]...\n"), progname);
	printf(_("\nGeneral options:\n"));
	printf(_("  -D, --pgdata=DIRECTORY      data directory to be used for new node,\n"));
	printf(_("                              can be an empty/non-existing directory\n"));
	printf(_("                              (pg_basebackup is run to fill it), a\n"));
	printf(_("                              cleanly stopped standby of the provider,\n"));
	printf(_("                              or a directory populated using\n"));
	printf(_("                              pg_basebackup -X stream command\n"));
	printf(_("  --databases                 optional list of databases to replicate\n"));
	printf(_("  -n, --subscriber-name=NAME  name of the newly created subscriber\n"));
	printf(_("  --subscriber-dsn=CONNSTR    connection string to the newly created subscriber;\n"));
	printf(_("                              with --bidirectional, also the externally-\n"));
	printf(_("                              reachable address peers use to connect back\n"));
	printf(_("                              to this node once joined (required)\n"));
	printf(_("  --provider-dsn=CONNSTR      connection string to the provider\n"));
	printf(_("  --replication-sets=SETS     comma separated list of replication set names\n"));
	printf(_("  --apply-delay=DELAY         apply delay in seconds (by default 0)\n"));
	printf(_("  --drop-slot-if-exists       drop replication slot of conflicting name\n"));
	printf(_("  -s, --stop                  stop the server once the initialization is done\n"));
	printf(_("  -v                          increase logging verbosity; repeatable --\n"));
	printf(_("                              -v -v also traces every query this tool\n"));
	printf(_("                              runs, with its result status\n"));
	printf(_("  --extra-basebackup-args     additional arguments to pass to pg_basebackup.\n"));
	printf(_("                              Safe options: -T, -c, --xlogdir/--waldir\n"));
	printf(_("  --text-types               transfer column values as text rather than binary\n"));
	printf(_("                              (use when provider and subscriber differ in type\n"));
	printf(_("                              representation or endianness)\n"));
	printf(_("\nConfiguration files override:\n"));
	printf(_("  --hba-conf              path to the new pg_hba.conf\n"));
	printf(_("  --postgresql-conf       path to the new postgresql.conf\n"));
	printf(_("  --postgresql-auto-conf  settings to override in postgresql.auto.conf\n"));
	printf(_("  --recovery-conf         path to the template recovery configuration\n"));
	printf(_("\nBidirectional join (joins an existing multi-master cluster):\n"));
	printf(_("  --bidirectional         enable bidirectional join plumbing\n"));
	printf(_("  --stall-timeout=SECS    once PostgreSQL accepts connections, seconds of no\n"));
	printf(_("                          replay progress before giving up (default 1800); does\n"));
	printf(_("                          not bound PostgreSQL's own startup\n"));
	printf(_("  --max-wait=SECS         hard ceiling on post-connection catchup wait, seconds\n"));
	printf(_("                          (default: unbounded); does not bound PostgreSQL's own\n"));
	printf(_("                          startup\n"));
	printf(_("  --cleanup               idempotently remove partial join state and exit;\n"));
	printf(_("                          stops postgres if it is running in --pgdata, keeps\n"));
	printf(_("                          the data directory; a completed join is refused\n"));
	printf(_("  --skip-disk-space-check do not compare the free space in --pgdata's filesystem\n"));
	printf(_("                          with the size of the source before the base backup\n"));
	printf(_("\nDuring the join, this node must be network-quarantined (private address /\n"));
	printf(_("restrictive pg_hba.conf) by the operator -- via --hba-conf/--postgresql-conf --\n"));
	printf(_("until the join completes; the tool does not manage this for you.\n"));
}

/*
 * Remember a provider slot created by this run until a subscription owns it.
 */
static void
register_pending_slot(const char *dsn, const char *name)
{
	PendingSlot *ps = pg_malloc(sizeof(PendingSlot));

	ps->dsn = pg_strdup(dsn);
	ps->name = pg_strdup(name);
	ps->next = pending_slots;
	pending_slots = ps;
}

/*
 * Forget a slot registered by register_pending_slot(); a subscription now
 * owns it.
 */
static void
release_pending_slot(const char *name)
{
	PendingSlot **pp;

	for (pp = &pending_slots; *pp != NULL; pp = &(*pp)->next)
	{
		if (strcmp((*pp)->name, name) == 0)
		{
			PendingSlot *ps = *pp;

			*pp = ps->next;
			pg_free(ps->dsn);
			pg_free(ps->name);
			pg_free(ps);
			return;
		}
	}
}

/*
 * Drop the slots still registered, so a failed run does not leave them
 * pinning WAL on the provider.  Failures are reported, not fatal: this runs
 * from die().
 */
static void
drop_pending_slots(void)
{
	PendingSlot *ps = pending_slots;

	pending_slots = NULL;		/* die() may be re-entered */

	for (; ps != NULL; ps = ps->next)
	{
		PGconn	   *conn = PQconnectdb(ps->dsn);
		PQExpBuffer query = createPQExpBuffer();
		PGresult   *res;

		if (PQstatus(conn) == CONNECTION_OK)
		{
			printfPQExpBuffer(query, "SELECT pg_drop_replication_slot(%s)",
							  PQescapeLiteral(conn, ps->name, strlen(ps->name)));
			res = PQexec(conn, query->data);
			if (PQresultStatus(res) != PGRES_TUPLES_OK)
				fprintf(stderr, _("WARNING: could not drop replication slot \"%s\": %s"),
						ps->name, PQerrorMessage(conn));
			PQclear(res);
		}
		else
			fprintf(stderr, _("WARNING: could not connect to drop replication slot \"%s\": %s"),
					ps->name, PQerrorMessage(conn));
		destroyPQExpBuffer(query);
		PQfinish(conn);
	}
}

/*
 * Print error and exit.
 */
void
die(const char *fmt,...)
{
	va_list		argptr;

	va_start(argptr, fmt);
	vfprintf(stderr, fmt, argptr);
	va_end(argptr);

	if (subscriber_conn)
		PQfinish(subscriber_conn);
	if (provider_conn)
		PQfinish(provider_conn);

	drop_pending_slots();

	if (!postmaster_still_stopping && !foreign_postmaster && get_pgpid())
	{
		if (run_pg_ctl("stop -s") != 0)
		{
			fprintf(stderr, _("WARNING: postgres seems to be running, but could not be stopped\n"));
		}
	}

	exit(1);
}

/*
 * Test-only hook: block right before a named Phase 3 step until the caller
 * removes the rendezvous, if asked for it via
 * SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE.
 *
 * Writes a "<pgdata>.spock_bidir_test_paused" marker file the moment this
 * step is about to start, then blocks until "<pgdata>.spock_bidir_test_resume"
 * appears. This gives a TAP test a deterministic rendezvous with a specific
 * point in the join -- e.g. pausing right before establish_peer_coverage_
 * barrier() guarantees forward_origins is still active and nothing has been
 * torn down yet, so a write landed on a peer during the pause is certain to
 * require forwarding through the source to reach the subscriber, instead of
 * racing an external log-line poll against how fast the cutover sequence
 * happens to run on a given machine. Has no effect unless that environment
 * variable is set, so it is inert in production use.
 *
 * Step names: restore_point, catchup_enable, subscribe_enable,
 * coverage_barrier, enable_peer_subs.
 */
static void
maybe_test_pause_before(const char *step_name)
{
	const char *pause_before = getenv("SPOCK_CREATE_SUBSCRIBER_TEST_PAUSE_BEFORE");
	char		marker_path[MAXPGPATH];
	char		resume_path[MAXPGPATH];
	FILE	   *f;

	if (pause_before == NULL || strcmp(pause_before, step_name) != 0)
		return;

	snprintf(marker_path, MAXPGPATH, "%s.spock_bidir_test_paused", data_dir);
	snprintf(resume_path, MAXPGPATH, "%s.spock_bidir_test_resume", data_dir);

	f = fopen(marker_path, "w");
	if (f != NULL)
		fclose(f);

	while (!file_exists(resume_path))
	{
		pg_usleep(100000L);		/* 100ms */
		die_if_time_to_stop();
	}

	unlink(marker_path);
	unlink(resume_path);
}


/*
 * Start pg_ctl with given argument(s) - used to start/stop postgres
 *
 * Returns the exit code reported by pg_ctl.  If pg_ctl exits due to a
 * signal this call will die and not return.
 */
static int
run_pg_ctl(const char *arg)
{
	int			ret;
	PQExpBuffer cmd = createPQExpBuffer();
	char	   *exec_path = find_other_exec_or_die(argv0, "pg_ctl");

	append_shell_arg(cmd, exec_path);
	appendPQExpBuffer(cmd, " %s -D ", arg);
	append_shell_arg(cmd, data_dir);

	/* Run pg_ctl in silent mode unless we run in debug mode. */
	if (verbosity < VERBOSITY_DEBUG)
		appendPQExpBuffer(cmd, " -s");

	print_msg(VERBOSITY_DEBUG, _("Running pg_ctl: %s.\n"), cmd->data);
	ret = system(cmd->data);

	destroyPQExpBuffer(cmd);

	if (WIFEXITED(ret))
		return WEXITSTATUS(ret);
	else if (WIFSIGNALED(ret))
		die(_("pg_ctl exited with signal %d"), WTERMSIG(ret));
	else
		die(_("pg_ctl exited for an unknown reason (system() returned %d)"), ret);

	return -1;
}


/*
 * Run a shell command like system(), but stay responsive to SIGINT/SIGTERM:
 * system() blocks until the command ends, which for pg_basebackup on a large
 * provider can be hours.  The command runs in its own process group; when a
 * stop is requested the whole group is terminated and reaped, and the caller
 * finds out through die_if_time_to_stop().  Returns the wait status.
 */
static int
run_interruptible(const char *cmd)
{
#ifdef WIN32
	return system(cmd);
#else
	pid_t		pid;
	int			status;

	pid = fork();
	if (pid < 0)
		die(_("could not fork: %s\n"), strerror(errno));
	if (pid == 0)
	{
		setpgid(0, 0);
		execl("/bin/sh", "sh", "-c", cmd, (char *) NULL);
		_exit(127);
	}
	setpgid(pid, pid);			/* also from this side, to win the race */

	for (;;)
	{
		pid_t		w = waitpid(pid, &status, WNOHANG);

		if (w == pid)
			return status;
		if (w < 0 && errno != EINTR)
			die(_("could not wait for \"%s\": %s\n"), cmd, strerror(errno));

		if (time_to_stop)
		{
			kill(-pid, SIGTERM);
			kill(-pid, SIGCONT);	/* a stopped child gets SIGTERM only now */
			while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
				;
			return status;
		}
		pg_usleep(200000L);		/* 200ms */
	}
#endif
}

/*
 * Run pg_basebackup to create the copy of the origin node.
 */
static void
run_basebackup(const char *provider_connstr, const char *data_dir,
			   const char *extra_basebackup_args)
{
	int			ret;
	PQExpBuffer cmd = createPQExpBuffer();
	char	   *exec_path = find_other_exec_or_die(argv0, "pg_basebackup");
	char	   *safe_connstr;
	char	   *password;
	char	   *saved_password = NULL;
	bool		other_secret;

	/*
	 * -c fast forces an immediate checkpoint.  Without it, pg_basebackup
	 * requests the default "spread" checkpoint, which paces itself against
	 * checkpoint_timeout (5 minutes by default) regardless of how little data
	 * needs flushing -- an unpredictable, unnecessary stall for a tool whose
	 * entire job is this one backup.
	 */

	/*
	 * Keep the password off the command line, where other local users can
	 * read it: pass it to pg_basebackup through PGPASSWORD instead.
	 */
	safe_connstr = filter_connstr(provider_connstr, false, &password, &other_secret);
	if (other_secret)
		fprintf(stderr,
				_("WARNING: the provider connection string has a secret option "
				  "other than the password (e.g. sslpassword); it is visible "
				  "to other local users in the pg_basebackup command line\n"));
	append_shell_arg(cmd, exec_path);
	appendPQExpBufferStr(cmd, " -D ");
	append_shell_arg(cmd, data_dir);
	appendPQExpBufferStr(cmd, " -d ");
	append_shell_arg(cmd, safe_connstr ? safe_connstr : provider_connstr);
	appendPQExpBufferStr(cmd, " -X s -c fast -P --no-password");

	/* Run pg_basebackup in verbose mode if we are running in verbose mode. */
	if (verbosity >= VERBOSITY_VERBOSE)
		appendPQExpBuffer(cmd, " -v");

	if (extra_basebackup_args != NULL)
		appendPQExpBuffer(cmd, " %s", extra_basebackup_args);

	/*
	 * Show the command, but not cmd->data: its connection string may still
	 * hold an sslpassword.
	 */
	{
		PQExpBuffer shown = createPQExpBuffer();

		appendPQExpBuffer(shown, "%s -D %s -d %s -X s -c fast -P --no-password%s%s%s",
						  exec_path, data_dir, redacted_connstr(provider_connstr),
						  verbosity >= VERBOSITY_VERBOSE ? " -v" : "",
						  extra_basebackup_args ? " " : "",
						  extra_basebackup_args ? extra_basebackup_args : "");
		print_msg(VERBOSITY_DEBUG, _("Running pg_basebackup: %s.\n"), shown->data);
		destroyPQExpBuffer(shown);
	}
	if (password != NULL)
	{
		if (getenv("PGPASSWORD") != NULL)
			saved_password = pg_strdup(getenv("PGPASSWORD"));
		setenv("PGPASSWORD", password, 1);
	}
	ret = run_interruptible(cmd->data);
	die_if_time_to_stop();
	if (password != NULL)
	{
		if (saved_password != NULL)
			setenv("PGPASSWORD", saved_password, 1);
		else
			unsetenv("PGPASSWORD");
	}
	pg_free(password);
	pg_free(saved_password);
	pg_free(safe_connstr);

	destroyPQExpBuffer(cmd);

	if (WIFEXITED(ret) && WEXITSTATUS(ret) == 0)
		return;
	if (WIFEXITED(ret))
		die(_("pg_basebackup failed with exit status %d, cannot continue.\n"), WEXITSTATUS(ret));
	else if (WIFSIGNALED(ret))
		die(_("pg_basebackup exited with signal %d, cannot continue"), WTERMSIG(ret));
	else
		die(_("pg_basebackup exited for an unknown reason (system() returned %d)"), ret);
}

/*
 * Ensure output_plugin_libraries -- the PG18+ security GUC restricting
 * which logical decoding plugins a REPLICATION user may request (fix
 * 2a29b607dbb) -- allows spock_output for data_dir, regardless of what
 * postgresql.conf/postgresql.auto.conf ended up there above.
 *
 * A caller-supplied --postgresql-conf replaces the physically-backed-up
 * postgresql.conf wholesale (see the CopyConfFile() call in
 * initialize_data_dir()), and it is easy to hand-write one that omits a
 * GUC this new.  On an affected server that falls back to the compiled-in
 * default ('pgoutput, test_decoding'), which excludes spock_output, so
 * CREATE_REPLICATION_SLOT fails for every subscription this tool creates
 * on the node and the apply worker for each spins forever retrying it.
 *
 * "postgres -C output_plugin_libraries -D data_dir" reads the value that
 * would actually be in effect for this data directory, without starting
 * the server.  A server predating the fix doesn't recognize the parameter
 * and exits nonzero; since appending an unrecognized parameter would keep
 * such a postmaster from starting at all, ANY failure here -- unrecognized
 * parameter or otherwise -- is treated the same way, by leaving the config
 * alone.  A value must actually come back before anything is touched.
 */
static void
ensure_output_plugin_libraries_has_spock(const char *data_dir)
{
	char	   *exec_path = find_other_exec_or_die(argv0, "postgres");
	PQExpBuffer cmd = createPQExpBuffer();
	FILE	   *fp;
	char		value[1024];
	bool		got_value = false;
	char	   *tok;
	char	   *saveptr;
	char	   *members;
	char		auto_conf_path[MAXPGPATH];
	FILE	   *f;
	char	   *escaped;

	append_shell_arg(cmd, exec_path);
	appendPQExpBufferStr(cmd, " -C output_plugin_libraries -D ");
	append_shell_arg(cmd, data_dir);
	fp = popen(cmd->data, "r");
	if (fp == NULL)
		die(_("could not run \"%s\": %s\n"), cmd->data, strerror(errno));
	if (fgets(value, sizeof(value), fp) != NULL)
	{
		size_t		len = strlen(value);

		if (len > 0 && value[len - 1] == '\n')
			value[len - 1] = '\0';
		got_value = true;
	}
	destroyPQExpBuffer(cmd);
	if (pclose(fp) != 0 || !got_value)
		return;					/* GUC unknown on this server, or query failed */

	/*
	 * Already covers spock_output? Nothing to do. Tokenize a copy; value
	 * itself is still needed below if not.
	 */
	members = pg_strdup(value);
	for (tok = strtok_r(members, ",", &saveptr); tok != NULL;
		 tok = strtok_r(NULL, ",", &saveptr))
	{
		size_t		toklen;

		while (*tok == ' ')
			tok++;
		toklen = strlen(tok);
		while (toklen > 0 && tok[toklen - 1] == ' ')
			tok[--toklen] = '\0';
		if (strcmp(tok, "spock_output") == 0)
		{
			pfree(members);
			return;
		}
	}
	pfree(members);

	/*
	 * Missing -- append a corrective postgresql.auto.conf line.  It is always
	 * loaded last and wins, so this is safe regardless of what
	 * postgresql.conf/postgresql.auto.conf initialize_data_dir() applied
	 * above.  value came back from "postgres -C", which prints the GUC's
	 * decoded string value, not its config-file token -- if it contains a
	 * literal single quote (from a doubled '' in whatever set it),
	 * re-embedding it verbatim would produce a malformed assignment.
	 */
	escaped = escape_single_quotes_ascii(value);
	if (escaped == NULL)
		die(_("out of memory\n"));

	snprintf(auto_conf_path, sizeof(auto_conf_path), "%s/postgresql.auto.conf", data_dir);
	f = fopen(auto_conf_path, "a");
	if (f == NULL)
		die(_("could not open \"%s\": %s\n"), auto_conf_path, strerror(errno));
	fprintf(f, "# --- appended by spock_create_subscriber to keep spock_output "
			"usable as an output plugin (security fix 2a29b607dbb) ---\n");
	fprintf(f, "output_plugin_libraries = '%s, spock_output'\n", escaped);
	fclose(f);
	free(escaped);

	ensure_trailing_newline(auto_conf_path);
}

/*
 * Return the value "postgres -C" reports for GUC "name" in data_dir's
 * configuration, without starting the server; dies if it cannot be read.
 */
static char *
read_postgres_guc(const char *data_dir, const char *name)
{
	char	   *exec_path = find_other_exec_or_die(argv0, "postgres");
	PQExpBuffer cmd = createPQExpBuffer();
	FILE	   *fp;
	char		value[1024];
	size_t		len;

	append_shell_arg(cmd, exec_path);
	appendPQExpBuffer(cmd, " -C %s -D ", name);
	append_shell_arg(cmd, data_dir);
	fp = popen(cmd->data, "r");
	if (fp == NULL)
		die(_("could not run \"%s\": %s\n"), cmd->data, strerror(errno));
	if (fgets(value, sizeof(value), fp) == NULL)
		value[0] = '\0';
	if (pclose(fp) != 0)
		die(_("could not read %s from the configuration of \"%s\"\n"),
			name, data_dir);
	destroyPQExpBuffer(cmd);

	len = strlen(value);
	if (len > 0 && value[len - 1] == '\n')
		value[len - 1] = '\0';
	return pg_strdup(value);
}

/*
 * Check that the configuration the new node will run with, once the
 * overrides are applied, can host spock replication.  Checked here instead of
 * letting the node fail after the catchup, or join without commit
 * timestamps.
 */
static void
check_subscriber_config(const char *data_dir, bool bidirectional)
{
	char	   *value;
	char	   *tok;
	char	   *saveptr;
	bool		found = false;

	value = read_postgres_guc(data_dir, "wal_level");
	if (strcmp(value, "logical") != 0)
		die(_("wal_level is \"%s\" in the configuration of \"%s\"; it must be \"logical\"\n"),
			value, data_dir);
	pg_free(value);

	value = read_postgres_guc(data_dir, "shared_preload_libraries");
	for (tok = strtok_r(value, ",", &saveptr); tok != NULL;
		 tok = strtok_r(NULL, ",", &saveptr))
	{
		size_t		toklen;
		const char *base;

		while (*tok == ' ' || *tok == '"')
			tok++;
		toklen = strlen(tok);
		while (toklen > 0 && (tok[toklen - 1] == ' ' || tok[toklen - 1] == '"'))
			tok[--toklen] = '\0';

		/* An entry may be "$libdir/spock" or a full path: compare the name. */
		base = strrchr(tok, '/');
		base = base ? base + 1 : tok;
		if (strcmp(base, "spock") == 0 || strcmp(base, "spock.so") == 0)
			found = true;
	}
	if (!found)
		die(_("shared_preload_libraries in the configuration of \"%s\" does not include \"spock\"\n"),
			data_dir);
	pg_free(value);

	if (bidirectional)
	{
		value = read_postgres_guc(data_dir, "track_commit_timestamp");
		if (strcmp(value, "on") != 0)
			die(_("track_commit_timestamp is \"%s\" in the configuration of \"%s\"; "
				  "it must be \"on\" for bidirectional join\n"),
				value, data_dir);
		pg_free(value);
	}
}

/*
 * Init the datadir
 *
 * This function can either ensure provided datadir is a postgres datadir,
 * or create it using pg_basebackup.
 *
 * In any case, new postresql.conf and pg_hba.conf will be copied to the
 * datadir if they are provided.
 */
static void
initialize_data_dir(char *data_dir, char *connstr,
					char *postgresql_conf, char *postgresql_auto_conf,
					char *pg_hba_conf, char *extra_basebackup_args)
{
	if (connstr)
	{
		print_msg(VERBOSITY_NORMAL,
				  _("Creating base backup of the remote node...\n"));
		run_basebackup(connstr, data_dir, extra_basebackup_args);

		/*
		 * If the provider was itself joined with this tool, the backup
		 * carries the provider's own manifest.  --cleanup trusts a manifest
		 * in the data directory, so a run that died before writing its own
		 * would otherwise tear down the provider's subscriptions and slots.
		 */
		discard_inherited_manifest(data_dir);
	}

	if (postgresql_conf)
		CopyConfFile(postgresql_conf, "postgresql.conf", false);
	if (postgresql_auto_conf)
	{
		char		auto_conf_path[MAXPGPATH];
		FILE	   *f;

		/*
		 * postgresql.auto.conf is copied verbatim from the source by
		 * pg_basebackup, and is loaded after postgresql.conf and wins on
		 * conflicts -- most of it (tuning, spock GUCs) is exactly what should
		 * carry over to this node, but a setting like port or
		 * listen_addresses may need to differ. Append rather than replace, so
		 * this node's overrides win (same-file, later setting wins) while
		 * everything else inherited stays in effect. A marker line makes any
		 * resulting duplicate settings obvious to whoever next reads the
		 * file.
		 */
		snprintf(auto_conf_path, sizeof(auto_conf_path), "%s/postgresql.auto.conf", data_dir);
		if (same_file(postgresql_auto_conf, auto_conf_path))
			die(_("--postgresql-auto-conf names the new node's own "
				  "postgresql.auto.conf; pass a separate file\n"));
		f = fopen(auto_conf_path, "a");
		if (f == NULL)
			die(_("could not open \"%s\": %s\n"), auto_conf_path, strerror(errno));
		fprintf(f, "# --- appended by spock_create_subscriber (--postgresql-auto-conf); "
				"later settings override the inherited ones above ---\n");
		fclose(f);

		CopyConfFile(postgresql_auto_conf, "postgresql.auto.conf", true);

		/*
		 * primary_conninfo is appended to this same file later, in
		 * WriteRecoveryConf(); if the override's last line lacks a trailing
		 * newline, that append would merge onto it instead of landing on its
		 * own line.
		 */
		ensure_trailing_newline(auto_conf_path);
	}
	if (pg_hba_conf)
		CopyConfFile(pg_hba_conf, "pg_hba.conf", false);

	ensure_output_plugin_libraries_has_spock(data_dir);
}

/*
 * This function checks if provided datadir is clone of the remote node
 * described by the remote info, or if it's emtpy directory that can be used
 * as new datadir.
 */
static bool
check_data_dir(char *data_dir, RemoteInfo *remoteinfo)
{
	/* Run basebackup as needed. */
	switch (pg_check_dir(data_dir))
	{
		case 0:					/* Does not exist */
		case 1:					/* Exists, empty */
			return false;
		case 2:
		case 3:					/* Exists, not empty */
		case 4:
			{
				if (!is_pg_dir(data_dir))
					die(_("Directory \"%s\" exists but is not valid postgres data directory.\n"),
						data_dir);
				return true;
			}
		case -1:				/* Access problem */
			die(_("Could not access directory \"%s\": %s.\n"),
				data_dir, strerror(errno));
	}

	/* Unreachable */
	die(_("Unexpected result from pg_check_dir() call"));
	return false;
}

/*
 * A physical standby of the source is a valid --pgdata: it is replayed to the
 * restore point and promoted like a fresh base backup.  Say so, and look at
 * the physical replication slot the standby is configured to stream through.
 * A slot the source cannot use for that is an error, found before anything
 * is created: the replay to the restore point connects to the source with
 * that slot name, so the configured slot must be a physical slot that exists
 * on the source, still has its WAL and is not in use.  A usable slot is only
 * warned about.  The new node never uses it once promoted, and nothing here
 * drops it: it stays on the source, inactive, and can keep retaining WAL
 * until its owner drops it, which is for the operator to decide.
 *
 * The slot name is read from the files the new node will start with, see
 * data_dir_setting().  A setting an include directive pulls in is not seen.
 * An empty value clears a slot name set earlier.
 */
static void
check_reused_standby(SubscriberCreateContext *ctx, const char *dir,
					 PGconn *provider_conn)
{
	char		path[MAXPGPATH];
	char	   *slot;
	PQExpBuffer query;
	PGresult   *res;

	snprintf(path, MAXPGPATH, "%s/standby.signal", dir);
	if (access(path, F_OK) == 0)
		print_msg(VERBOSITY_NORMAL,
				  _("Data directory \"%s\" is a physical standby; it will be "
					"replayed up to the restore point on the source and then "
					"promoted.\n"), dir);

	slot = data_dir_setting(ctx, dir, "primary_slot_name");
	if (slot == NULL || slot[0] == '\0')
	{
		pg_free(slot);
		return;
	}

	query = createPQExpBuffer();
	printfPQExpBuffer(query,
					  "SELECT slot_type, coalesce(wal_status, ''), active"
					  " FROM pg_catalog.pg_replication_slots"
					  " WHERE slot_name = %s",
					  PQescapeLiteral(provider_conn, slot, strlen(slot)));
	res = debug_exec(provider_conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not check replication slot \"%s\" on the source: %s\n"),
			slot, PQerrorMessage(provider_conn));

	if (PQntuples(res) == 0)
		die(_("physical replication slot \"%s\", specified by "
			  "primary_slot_name, does not exist on the source; verify "
			  "--provider-dsn and the slot configuration before retrying\n"),
			slot);
	if (strcmp(PQgetvalue(res, 0, 0), "physical") != 0)
		die(_("replication slot \"%s\", specified by primary_slot_name, is "
			  "not a physical slot on the source\n"), slot);
	if (strcmp(PQgetvalue(res, 0, 1), "lost") == 0)
		die(_("physical replication slot \"%s\", specified by "
			  "primary_slot_name, has lost the WAL it needs on the source\n"),
			slot);
	if (PQgetvalue(res, 0, 2)[0] == 't')
		die(_("physical replication slot \"%s\", specified by "
			  "primary_slot_name, is in use by another connection on the "
			  "source\n"), slot);

	print_msg(VERBOSITY_NORMAL,
			  _("WARNING: the data directory is configured to stream through "
				"physical replication slot \"%s\", which exists on the "
				"source.  The new node does not use it and this tool does "
				"not drop it: it can keep retaining WAL on the source until "
				"you run pg_drop_replication_slot('%s') there, once the join "
				"has finished and the standby is no longer needed.\n"),
			  slot, slot);
	PQclear(res);
	destroyPQExpBuffer(query);
	pg_free(slot);
}

/*
 * Called whenever check_data_dir() approves reusing an existing
 * data_dir.  The sysid check alone doesn't catch every unsafe reuse: if
 * an earlier attempt already reached promotion (recovery_target_action =
 * promote) before failing or being interrupted, but before
 * reset_subscriber_sysid() ran, the sysid still matches, yet this
 * data_dir's own timeline has advanced past whatever the source has.
 * Re-entering recovery against the source at that point can never
 * succeed: the source has no way to supply WAL for a timeline it never
 * had, so streaming fails permanently with "highest timeline N of the
 * primary is behind recovery timeline M" and this tool would otherwise
 * wait forever for WAL that will never arrive.  Refuse reuse instead.
 */
static void
check_reused_data_dir_is_safe(const char *data_dir, RemoteInfo *remoteinfo,
							  bool bidirectional)
{
	char	   *local_sysid = read_sysid(data_dir);
	bool		mismatch = strcmp(remoteinfo->sysid, local_sysid) != 0;
	ControlFileData *cf;
	bool		crc_ok;
	char		pidpath[MAXPGPATH];
	FILE	   *pidf;
	long		pmpid;

	/*
	 * A live postmaster in this directory is not ours -- this run has not
	 * started one -- typically a standby of the source.  Going on would
	 * rewrite its configuration and add a promote target, and die() would
	 * stop it.  Refuse before anything is written, and leave it running.
	 */
	snprintf(pidpath, MAXPGPATH, "%s/postmaster.pid", data_dir);
	pidf = fopen(pidpath, "r");
	if (pidf != NULL)
	{
		bool		alive = fscanf(pidf, "%ld", &pmpid) == 1 && pmpid > 0 &&
			postmaster_is_alive((pid_t) pmpid);

		fclose(pidf);
		if (alive)
		{
			foreign_postmaster = true;
			die(_("a postmaster (pid %ld) is running from data directory "
				  "\"%s\"; stop it first, or point --pgdata at a base backup "
				  "that no server is using\n"), pmpid, data_dir);
		}
	}

	free(local_sysid);
	if (mismatch)
		die(_("Subscriber data directory is not basebackup of remote node.\n"));

	cf = get_controlfile(data_dir, &crc_ok);
	if (!crc_ok)
		die(_("control file of \"%s\" appears to be corrupt\n"), data_dir);
	if (cf->checkPointCopy.ThisTimeLineID > remoteinfo->timeline_id)
		die(_("data directory \"%s\" is already on timeline %u, past the "
			  "source's current timeline %u -- it was already promoted by "
			  "an earlier, incomplete attempt and can never resume "
			  "recovery from this source again; %s and retry with a fresh "
			  "base backup\n"),
			data_dir, cf->checkPointCopy.ThisTimeLineID, remoteinfo->timeline_id,
			bidirectional ? _("run --cleanup, then remove the data directory") : _("remove the data directory"));
	pg_free(cf);
}

/*
 * Return true if a replication slot named slot_name exists on conn.
 */
bool
replication_slot_exists(PGconn *conn, const char *slot_name)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	bool		exists;

	printfPQExpBuffer(query,
					  "SELECT 1 FROM pg_catalog.pg_replication_slots WHERE slot_name = %s",
					  PQescapeLiteral(conn, slot_name, strlen(slot_name)));
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not check for existing replication slot \"%s\": %s\n"),
			slot_name, PQerrorMessage(conn));
	}
	exists = PQntuples(res) > 0;
	PQclear(res);
	destroyPQExpBuffer(query);
	return exists;
}

/*
 * Run a command that can block on other sessions' transactions:
 * pg_create_logical_replication_slot() waits for every write transaction that
 * was running when it started, so a long batch job on the node blocks a plain
 * PQexec() for as long as it runs.
 *
 * The signal handler cancels the command (active_cancel).  max_wait > 0
 * (--max-wait) becomes a statement_timeout, and client_connection_check_interval
 * makes the backend give up if this process is killed.  Both are sent in the
 * same PQexec() as the command, as SET LOCALs ahead of it: the string runs as
 * one implicit transaction, so they apply to the command (each statement of a
 * multi-statement string gets its own fresh timeouts) and end with it, with
 * nothing to reset and nothing left in the session after an error.
 *
 * Returns the result, or NULL when the command was cancelled, with
 * *interrupted (a signal) or *timed_out (--max-wait) set; the connection is
 * then idle again.
 */
static PGresult *
exec_cancellable(PGconn *conn, const char *query, int max_wait,
				 bool *interrupted, bool *timed_out)
{
	bool		check_connection = true;
	PGcancel   *cancel;
	PGresult   *res;
	const char *sqlstate;

	*interrupted = false;
	*timed_out = false;

	cancel = PQgetCancel(conn);

	for (;;)
	{
		PQExpBuffer cmd = createPQExpBuffer();

		if (max_wait > 0)
			appendPQExpBuffer(cmd, "SET LOCAL statement_timeout = '%ds'; ",
							  Min(max_wait, 2000000));
		if (check_connection)
			appendPQExpBufferStr(cmd,
								 "SET LOCAL client_connection_check_interval"
								 " = '5s'; ");
		appendPQExpBufferStr(cmd, query);

		active_cancel = cancel;
		res = time_to_stop ? NULL : debug_exec(conn, cmd->data);
		active_cancel = NULL;
		destroyPQExpBuffer(cmd);

		/*
		 * Not every platform can do the connection check; the server then
		 * rejects the setting (invalid_parameter_value), and the whole string
		 * with it.  Try again without it, once.
		 */
		if (res != NULL && check_connection &&
			PQresultStatus(res) == PGRES_FATAL_ERROR &&
			(sqlstate = PQresultErrorField(res, PG_DIAG_SQLSTATE)) != NULL &&
			strcmp(sqlstate, "22023") == 0 &&
			strstr(PQerrorMessage(conn), "client_connection_check_interval") != NULL)
		{
			PQclear(res);
			check_connection = false;
			continue;
		}
		break;
	}
	PQfreeCancel(cancel);

	if (res == NULL)
	{
		*interrupted = true;	/* a signal came before the command was sent */
		return NULL;
	}

	/* A cancel and a statement timeout both end in 57014. */
	sqlstate = PQresultErrorField(res, PG_DIAG_SQLSTATE);
	if (PQresultStatus(res) == PGRES_FATAL_ERROR && sqlstate != NULL &&
		strcmp(sqlstate, "57014") == 0 && (time_to_stop || max_wait > 0))
	{
		PQclear(res);
		*interrupted = time_to_stop;
		*timed_out = !time_to_stop;
		return NULL;
	}
	return res;
}

/*
 * Create a logical replication slot named slot_name for the spock_output
 * plugin and return its creation LSN (caller must free).  If a slot of
 * that name already exists: drop and recreate it when drop_if_exists is
 * set, otherwise die with already_exists_hint appended to the message.
 */
static char *
create_logical_slot(PGconn *conn, const char *slot_name, bool drop_if_exists,
					const char *already_exists_hint, int max_wait)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *slot_lsn;
	bool		interrupted;
	bool		timed_out;

	if (replication_slot_exists(conn, slot_name))
	{
		if (!drop_if_exists)
			die(_("replication slot \"%s\" already exists; %s\n"),
				slot_name, already_exists_hint);

		print_msg(VERBOSITY_VERBOSE,
				  _("dropping existing replication slot \"%s\"...\n"), slot_name);

		printfPQExpBuffer(query,
						  "SELECT pg_catalog.pg_drop_replication_slot(%s)",
						  PQescapeLiteral(conn, slot_name, strlen(slot_name)));
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not drop existing replication slot \"%s\": %s\n"),
				slot_name, PQerrorMessage(conn));
		}
		PQclear(res);
	}

	printfPQExpBuffer(query,
					  "SELECT slot_name, lsn::text"
					  " FROM pg_create_logical_replication_slot(%s, 'spock_output')",
					  PQescapeLiteral(conn, slot_name, strlen(slot_name)));
	res = exec_cancellable(conn, query->data, max_wait, &interrupted,
						   &timed_out);
	if (res == NULL)
	{
		/*
		 * Cancelled while waiting for the running transactions.  The backend
		 * rolls the slot back, but if it had just finished creating it,
		 * nothing else knows about it yet: drop it here.
		 */
		(void) drop_logical_slot_if_exists(conn, slot_name, _("the node"));
		if (interrupted)
			die_if_time_to_stop();
		die(_("timed out after %d second(s) waiting to create replication "
			  "slot \"%s\" (--max-wait); it waits for the write transactions "
			  "that were running when it started\n"),
			max_wait, slot_name);
	}
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("could not create replication slot \"%s\": %s\n"),
			slot_name, PQerrorMessage(conn));
	}
	slot_lsn = pg_strdup(PQgetvalue(res, 0, 1));
	PQclear(res);

	destroyPQExpBuffer(query);
	return slot_lsn;
}

/*
 * Initialize replication slots
 */
static char *
initialize_replication_slot(PGconn *conn, char *dbname,
							char *provider_node_name, char *subscription_name,
							bool drop_slot_if_exists, int max_wait)
{
	PQExpBufferData query;
	char	   *slot_name;
	PGresult   *res;

	/* Generate the slot name. */
	initPQExpBuffer(&query);
	printfPQExpBuffer(&query,
					  "SELECT spock.spock_gen_slot_name(%s, %s, %s)",
					  PQescapeLiteral(conn, dbname, strlen(dbname)),
					  PQescapeLiteral(conn, provider_node_name,
									  strlen(provider_node_name)),
					  PQescapeLiteral(conn, subscription_name,
									  strlen(subscription_name)));

	res = debug_exec(conn, query.data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("Could generate slot name: %s"), PQerrorMessage(conn));

	slot_name = pstrdup(PQgetvalue(res, 0, 0));

	PQclear(res);
	termPQExpBuffer(&query);

	pg_free(create_logical_slot(conn, slot_name, drop_slot_if_exists,
								"drop it or use --drop-slot-if-exists to drop "
								"it automatically", max_wait));

	return slot_name;
}

/*
 * Create the remote logical replication slot for peer P using its
 * pre-generated slot name.  Unlike initialize_replication_slot(), a
 * pre-existing slot of this name is refused outright rather than
 * silently reused or dropped-and-recreated -- at this point in the join
 * it can only be a leftover from a botched earlier attempt, and its
 * confirmed_flush_lsn cannot be trusted as the WAL-retention floor the
 * direct subscription will rely on.  Returns the slot's creation LSN as
 * text (caller must free).
 */
static char *
create_peer_slot(PGconn *peer_conn, const char *peer_slot_name, int max_wait)
{
	return create_logical_slot(peer_conn, peer_slot_name, false,
							   "this is unexpected at this stage of the "
							   "join -- run --cleanup and retry", max_wait);
}

/*
 * Resolve the origin/slot name for conn's own subscription FROM
 * upstream_node_name -- e.g. on the source, the name of its
 * subscription to peer P, used to poll the source's own replication
 * progress for P (the barrier's Hop 1); or, generalized, a peer's
 * subscription to n3 after the reverse subscriptions are created
 * (post-cutover dataflow verification).  Spock names a subscription's
 * replication origin identically to its slot name, so this one value
 * serves both the origin lookup and the WHERE external_id = ... poll;
 * it is NOT the subscription name, which sub_show_status() needs
 * separately, so it is returned too via the nullable sub_name_out
 * (caller frees both).  Caller must free the return value.
 */
static char *
get_origin_name_for_node(PGconn *conn, const char *upstream_node_name,
						 const char *conn_label, char **sub_name_out)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *slot_name;

	printfPQExpBuffer(query,
					  "SELECT s.sub_slot_name, s.sub_name FROM spock.subscription s"
					  " JOIN spock.node n ON s.sub_origin = n.node_id"
					  " WHERE n.node_name = %s",
					  PQescapeLiteral(conn, upstream_node_name, strlen(upstream_node_name)));
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not resolve %s's subscription to \"%s\": %s\n"),
			conn_label, upstream_node_name, PQerrorMessage(conn));
	}
	if (PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("expected exactly one subscription from \"%s\" on %s, found %d\n"),
			upstream_node_name, conn_label, PQntuples(res));
	}
	slot_name = pg_strdup(PQgetvalue(res, 0, 0));
	if (sub_name_out != NULL)
		*sub_name_out = pg_strdup(PQgetvalue(res, 0, 1));
	PQclear(res);

	destroyPQExpBuffer(query);
	return slot_name;
}

/*
 * Read replication info about remote connection
 *
 * TODO: unify with spock_remote_node_info in spock_rpc
 */
static RemoteInfo *
get_remote_info(PGconn *conn)
{
	RemoteInfo *ri = (RemoteInfo *) pg_malloc0(sizeof(RemoteInfo));
	PGresult   *res;
	int			remote_major = PQserverVersion(conn) / 10000;

	/*
	 * The new node is a physical copy of the source, started with this
	 * utility's own PostgreSQL binaries.  A copy of another major version
	 * would only be refused once the whole base backup is done, when the
	 * server is first started on it, so refuse it before anything is created.
	 */
	if (remote_major != PG_VERSION_NUM / 10000)
		die(_("the provider runs PostgreSQL %d, but %s is built for PostgreSQL %d; "
			  "the new node is a physical copy of the provider and must run "
			  "the same major version\n"),
			remote_major, progname, PG_VERSION_NUM / 10000);

	if (!extension_exists(conn, "spock"))
		die(_("The remote node is not configured as a spock provider.\n"));

	res = debug_exec(conn, "SELECT node_id, node_name, sysid, dbname, replication_sets FROM spock.node_info()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not fetch remote node info: %s\n"), PQerrorMessage(conn));

	/* No nodes found? */
	if (PQntuples(res) == 0)
		die(_("The remote database is not configured as a spock node.\n"));

	if (PQntuples(res) > 1)
		die(_("The remote database has multiple nodes configured. That is not supported with current version of spock.\n"));

#define atooid(x)  ((Oid) strtoul((x), NULL, 10))

	ri->nodeid = atooid(PQgetvalue(res, 0, 0));
	ri->node_name = pstrdup(PQgetvalue(res, 0, 1));
	ri->sysid = pstrdup(PQgetvalue(res, 0, 2));
	ri->dbname = pstrdup(PQgetvalue(res, 0, 3));
	ri->replication_sets = pstrdup(PQgetvalue(res, 0, 4));

	PQclear(res);

	res = debug_exec(conn, "SELECT timeline_id FROM pg_control_checkpoint()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("could not fetch remote node's current timeline: %s\n"), PQerrorMessage(conn));
	ri->timeline_id = (TimeLineID) strtoul(PQgetvalue(res, 0, 0), NULL, 10);
	PQclear(res);

	return ri;
}

/*
 * Check if extension exists.
 */
static bool
extension_exists(PGconn *conn, const char *extname)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	bool		ret;

	printfPQExpBuffer(query, "SELECT 1 FROM pg_catalog.pg_extension WHERE extname = %s;",
					  PQescapeLiteral(conn, extname, strlen(extname)));
	res = debug_exec(conn, query->data);

	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("Could not read extension info: %s\n"), PQerrorMessage(conn));
	}

	ret = PQntuples(res) == 1;

	PQclear(res);
	destroyPQExpBuffer(query);

	return ret;
}

/*
 * Create extension.
 */
static void
install_extension(PGconn *conn, const char *extname)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;

	printfPQExpBuffer(query, "CREATE EXTENSION IF NOT EXISTS %s;",
					  PQescapeIdentifier(conn, extname, strlen(extname)));
	res = debug_exec(conn, query->data);

	if (PQresultStatus(res) != PGRES_COMMAND_OK)
	{
		PQclear(res);
		die(_("Could not install %s extension: %s\n"), extname, PQerrorMessage(conn));
	}

	PQclear(res);
	destroyPQExpBuffer(query);
}

/*
 * A transaction the source had prepared at the restore point is still
 * prepared on the clone, and none of its changes are visible there.  When
 * the source commits it, the transaction reaches this node through logical
 * replication from the slot (which was created before the restore point),
 * and the apply worker would block behind the stale prepared copy and its
 * locks.  Roll the copies back; only this database's are touched, since
 * ROLLBACK PREPARED must run in the database that prepared them and other
 * databases are not replicated by this join.
 */
static void
rollback_prepared_xacts(PGconn *conn)
{
	PGresult   *res;
	int			i;

	res = debug_exec(conn,
					 "SELECT gid FROM pg_prepared_xacts"
					 " WHERE database = current_database()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not list prepared transactions on the new node: %s\n"),
			PQerrorMessage(conn));
	}

	for (i = 0; i < PQntuples(res); i++)
	{
		char	   *gid = PQescapeLiteral(conn, PQgetvalue(res, i, 0),
										  strlen(PQgetvalue(res, i, 0)));
		PQExpBuffer cmd = createPQExpBuffer();
		PGresult   *rb;

		if (gid == NULL)
			die(_("could not quote a prepared transaction identifier: %s\n"),
				PQerrorMessage(conn));
		print_msg(VERBOSITY_NORMAL,
				  _("Rolling back prepared transaction %s carried in the backup; "
					"it reaches this node by replication once committed on the "
					"source.\n"), gid);
		appendPQExpBuffer(cmd, "ROLLBACK PREPARED %s", gid);
		rb = debug_exec(conn, cmd->data);
		if (PQresultStatus(rb) != PGRES_COMMAND_OK)
			die(_("could not roll back a prepared transaction on the new "
				  "node: %s\n"), PQerrorMessage(conn));
		PQclear(rb);
		destroyPQExpBuffer(cmd);
		PQfreemem(gid);
	}
	PQclear(res);
}

/*
 * A physical standby used as --pgdata can hold copies of the source's logical
 * slots (spock's failover slots worker, sync_replication_slots).  Nothing will
 * ever read them on the new node, and they hold back WAL and catalog_xmin, so
 * drop them.  A base backup has no logical slots, so every one is such a copy.
 */
static void
drop_inherited_logical_slots(PGconn *conn)
{
	PGresult   *res;
	int			i;

	res = debug_exec(conn,
					 "SELECT slot_name, pg_drop_replication_slot(slot_name)"
					 " FROM pg_replication_slots"
					 " WHERE slot_type = 'logical' AND NOT active");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
		die(_("Could not drop inherited logical replication slots: %s\n"),
			PQerrorMessage(conn));
	for (i = 0; i < PQntuples(res); i++)
		print_msg(VERBOSITY_VERBOSE,
				  _("Dropped logical replication slot \"%s\" inherited from the "
					"standby.\n"), PQgetvalue(res, i, 0));
	PQclear(res);
}

/*
 * Clean all the data that was copied from remote node but we don't
 * want it here (currently shared security labels and replication identifiers).
 */
static void
remove_unwanted_data(PGconn *conn)
{
	PGresult   *res;

	check_no_spock_dependents(conn);
	rollback_prepared_xacts(conn);
	drop_inherited_logical_slots(conn);

	/*
	 * Remove replication identifiers (9.4 will get them removed by dropping
	 * the extension later as we emulate them there).
	 */
	res = debug_exec(conn, "SELECT pg_replication_origin_drop(external_id) FROM pg_replication_origin_status;");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("Could not remove existing replication origins: %s\n"), PQerrorMessage(conn));
	}
	PQclear(res);

	res = debug_exec(conn, "DROP EXTENSION spock CASCADE;");
	if (PQresultStatus(res) != PGRES_COMMAND_OK)
	{
		die(_("Could not clean the spock extension, status %s: %s\n"),
			PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
	}
	PQclear(res);
}

/*
 * Return the connected node's own local node id, from spock.local_node --
 * a plain catalog table, so it works even with spock's shared memory not
 * loaded (e.g. before DROP EXTENSION, while spock is disabled).
 */
static Oid
get_local_node_id(PGconn *conn)
{
	PGresult   *res;
	Oid			nodeid;

	res = debug_exec(conn, "SELECT node_id FROM spock.local_node");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("could not determine source local node id: %s\n"),
			PQerrorMessage(conn));
	}
	nodeid = (Oid) strtoul(PQgetvalue(res, 0, 0), NULL, 10);
	PQclear(res);
	return nodeid;
}

/* Capture replication set definitions owned by the source node. */
static void
capture_repsets(PGconn *conn, Oid source_nodeid, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	printfPQExpBuffer(query,
					  "SELECT set_name, replicate_insert, replicate_update,"
					  " replicate_delete, replicate_truncate"
					  " FROM spock.replication_set"
					  " WHERE set_nodeid = %u",
					  source_nodeid);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not capture replication set definitions: %s\n"),
			PQerrorMessage(conn));
	}

	capture->num_repsets = PQntuples(res);
	capture->repsets = pg_malloc0(capture->num_repsets * sizeof(RepsetCapture));
	for (i = 0; i < capture->num_repsets; i++)
	{
		capture->repsets[i].set_name = pg_strdup(PQgetvalue(res, i, 0));
		capture->repsets[i].replicate_insert = (PQgetvalue(res, i, 1)[0] == 't');
		capture->repsets[i].replicate_update = (PQgetvalue(res, i, 2)[0] == 't');
		capture->repsets[i].replicate_delete = (PQgetvalue(res, i, 3)[0] == 't');
		capture->repsets[i].replicate_truncate = (PQgetvalue(res, i, 4)[0] == 't');
	}
	PQclear(res);

	destroyPQExpBuffer(query);
}

/* Capture table memberships across all of the source's replication sets. */
static void
capture_repset_tables(PGconn *conn, Oid source_nodeid, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	printfPQExpBuffer(query,
					  "SELECT rs.set_name, rts.set_reloid::regclass AS qualified_table,"
					  " rts.set_att_list AS columns,"
					  " pg_get_expr(rts.set_row_filter, rts.set_reloid) AS row_filter"
					  " FROM spock.replication_set_table rts"
					  " JOIN spock.replication_set rs ON rts.set_id = rs.set_id"
					  " WHERE rs.set_nodeid = %u",
					  source_nodeid);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not capture replication set table memberships: %s\n"),
			PQerrorMessage(conn));
	}

	capture->num_tables = PQntuples(res);
	capture->tables = pg_malloc0(capture->num_tables * sizeof(RepsetTableCapture));
	for (i = 0; i < capture->num_tables; i++)
	{
		capture->tables[i].set_name = pg_strdup(PQgetvalue(res, i, 0));
		capture->tables[i].qualified_table = pg_strdup(PQgetvalue(res, i, 1));
		capture->tables[i].columns = PQgetisnull(res, i, 2) ? NULL :
			pg_strdup(PQgetvalue(res, i, 2));
		capture->tables[i].row_filter = PQgetisnull(res, i, 3) ? NULL :
			pg_strdup(PQgetvalue(res, i, 3));
	}
	PQclear(res);

	destroyPQExpBuffer(query);
}

/*
 * Capture sequences and the sets they belong to (a sequence can be in more
 * than one set, so this is captured per-membership like table rows, not
 * deduplicated by sequence), plus each sequence's current value.
 */
static void
capture_repset_sequences(PGconn *conn, Oid source_nodeid, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	printfPQExpBuffer(query,
					  "SELECT rs.set_name, rss.set_seqoid::regclass"
					  " FROM spock.replication_set_seq rss"
					  " JOIN spock.replication_set rs ON rss.set_id = rs.set_id"
					  " WHERE rs.set_nodeid = %u",
					  source_nodeid);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not capture replicated sequence list: %s\n"),
			PQerrorMessage(conn));
	}

	capture->num_sequences = PQntuples(res);
	capture->sequences = pg_malloc0(capture->num_sequences * sizeof(SequenceCapture));
	for (i = 0; i < capture->num_sequences; i++)
	{
		PQExpBuffer seq_query = createPQExpBuffer();
		PGresult   *seq_res;

		capture->sequences[i].set_name = pg_strdup(PQgetvalue(res, i, 0));
		capture->sequences[i].qualified_seq = pg_strdup(PQgetvalue(res, i, 1));

		/*
		 * Read last_value/is_called directly off the sequence relation
		 * (standard technique) rather than pg_sequence_last_value(), which
		 * conflates "never called" with is_called=false and loses the
		 * distinction setval()'s third argument needs to restore exactly.
		 */
		printfPQExpBuffer(seq_query, "SELECT last_value, is_called FROM %s",
						  capture->sequences[i].qualified_seq);
		seq_res = debug_exec(conn, seq_query->data);
		if (PQresultStatus(seq_res) != PGRES_TUPLES_OK)
		{
			PQclear(seq_res);
			destroyPQExpBuffer(seq_query);
			die(_("could not read sequence state for \"%s\": %s\n"),
				capture->sequences[i].qualified_seq, PQerrorMessage(conn));
		}

		capture->sequences[i].last_value = strtoll(PQgetvalue(seq_res, 0, 0), NULL, 10);
		capture->sequences[i].is_called = (PQgetvalue(seq_res, 0, 1)[0] == 't');

		PQclear(seq_res);
		destroyPQExpBuffer(seq_query);
	}
	PQclear(res);

	destroyPQExpBuffer(query);
}

/*
 * Capture replication-set definitions, table memberships, and sequence
 * state from the local catalog before DROP EXTENSION removes it -- this
 * reflects what was replicated at backup time, unlike querying the live
 * source afterward.  Utility-side memory only; never written to the
 * manifest.
 */
static void
capture_catalog_state(PGconn *conn, Oid source_nodeid, CatalogCapture *capture)
{
	memset(capture, 0, sizeof(*capture));

	capture_repsets(conn, source_nodeid, capture);
	capture_repset_tables(conn, source_nodeid, capture);
	capture_repset_sequences(conn, source_nodeid, capture);

	print_msg(VERBOSITY_VERBOSE,
			  _("Captured %d replication set(s), %d table membership(s), "
				"%d sequence(s) before catalog strip.\n"),
			  capture->num_repsets, capture->num_tables, capture->num_sequences);
}

/*
 * Die if any object outside the spock extension depends on a spock member:
 * DROP EXTENSION ... CASCADE would silently drop it too.  Run before
 * anything is changed.
 */
static void
check_no_spock_dependents(PGconn *conn)
{
	PGresult   *res;

	/* Guard against CASCADE collaterally dropping user objects. */
	res = debug_exec(conn,
					 "WITH spock_ext AS ("
					 "  SELECT oid FROM pg_extension WHERE extname = 'spock'"
					 "), ext_members AS ("
					 "  SELECT classid, objid FROM pg_depend, spock_ext"
					 "  WHERE refclassid = 'pg_extension'::regclass"
					 "    AND refobjid = spock_ext.oid"
					 "    AND deptype = 'e'"
					 "), spock_members AS ("

	/*
	 * Extension members proper (tables, views, functions, ...) plus anything
	 * with an INTERNAL ('i') or AUTO ('a') dependency on one of them -- a
	 * view's own rules use 'i', while a table's own constraints (CHECK, FK,
	 * ...) use 'a'; both are linked to their owning relation this way, not
	 * directly to the extension, but are just as much spock's own objects.
	 */
					 "  SELECT classid, objid FROM ext_members"
					 "  UNION"
					 "  SELECT d.classid, d.objid FROM pg_depend d"
					 "  JOIN ext_members m ON d.refclassid = m.classid AND d.refobjid = m.objid"
					 "  WHERE d.deptype IN ('i', 'a')"
					 ")"
					 "SELECT DISTINCT pg_describe_object(d.classid, d.objid, d.objsubid)"
					 " FROM pg_depend d"
					 " JOIN spock_members m ON d.refclassid = m.classid AND d.refobjid = m.objid"
					 " WHERE d.deptype = 'n'"
					 "   AND NOT EXISTS ("
					 "     SELECT 1 FROM spock_members m2"
					 "     WHERE m2.classid = d.classid AND m2.objid = d.objid)");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not inventory spock extension dependents: %s\n"),
			PQerrorMessage(conn));
	}
	if (PQntuples(res) > 0)
	{
		PQExpBuffer list = createPQExpBuffer();
		int			i;

		for (i = 0; i < PQntuples(res); i++)
			appendPQExpBuffer(list, "\n  - %s", PQgetvalue(res, i, 0));

		PQclear(res);
		die(_("cannot drop the spock extension: the following object(s) "
			  "depend on it and would be collaterally dropped by CASCADE:%s\n"
			  "Resolve these dependencies manually before retrying; v1 does "
			  "not attempt to recreate them.\n"),
			list->data);
	}
	PQclear(res);
}

/*
 * Bidirectional-mode catalog strip: drop ALL replication origins (not
 * just ones with a status row, unlike remove_unwanted_data()), then
 * guard DROP EXTENSION ... CASCADE with a one-hop pg_depend inventory --
 * any non-spock object depending on a spock member would otherwise be
 * silently collaterally dropped.
 */
static void
remove_unwanted_data_bidir(PGconn *conn, CatalogCapture *capture)
{
	PGresult   *res;

	(void) capture;				/* must already be populated before this runs */

	rollback_prepared_xacts(conn);
	drop_inherited_logical_slots(conn);

	/*
	 * Drop all replication origins copied by the basebackup.
	 * pg_replication_origin is a cluster-wide (not per-database) catalog, so
	 * this is scoped to spock's own "spk_..." naming convention
	 * (gen_slot_name(), shared with slot names) rather than dropping every
	 * row -- an unrelated database on the same instance with its own
	 * (non-spock) logical replication would otherwise lose its origins too.
	 */
	res = debug_exec(conn,
					 "SELECT pg_replication_origin_drop(roname)"
					 " FROM pg_replication_origin"
					 " WHERE roname LIKE 'spk\\_%' ESCAPE '\\'");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not remove existing replication origins: %s\n"),
			PQerrorMessage(conn));
	}
	PQclear(res);

	check_no_spock_dependents(conn);

	res = debug_exec(conn, "DROP EXTENSION spock CASCADE;");
	if (PQresultStatus(res) != PGRES_COMMAND_OK)
	{
		die(_("Could not clean the spock extension, status %s: %s\n"),
			PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
	}
	PQclear(res);
}

/*
 * Set spock.readonly to value ("local" or "off") and reload the
 * configuration so it takes effect immediately.  Used both immediately
 * after node_create(), to lock n3 down to non-superuser clients (value =
 * "local" -- there must be no window where n3 is reachable/writable
 * before this lands), and, at the very end of the join, to lift it
 * (value = "off", called only after every subscription -- catchup,
 * direct peer, and reverse -- is verified replicating and bidirectional
 * dataflow has actually been proven; lifting any earlier risks an
 * end-user write landing on n3 before it is a fully verified cluster
 * member).
 */
static void
set_spock_readonly(PGconn *conn, const char *value)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	printfPQExpBuffer(query, "ALTER SYSTEM SET spock.readonly = '%s'", value);
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_COMMAND_OK)
	{
		die(_("could not set spock.readonly to '%s': status %s: %s\n"),
			value, PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
	}
	PQclear(res);
	destroyPQExpBuffer(query);

	res = debug_exec(conn, "SELECT pg_reload_conf()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK ||
		strcmp(PQgetvalue(res, 0, 0), "t") != 0)
	{
		die(_("could not reload configuration after setting spock.readonly: %s\n"),
			PQerrorMessage(conn));
	}
	PQclear(res);

	/* The reload is a signal; wait until the setting is in force. */
	for (i = 0; i < 15; i++)
	{
		bool		in_force;

		res = debug_exec(conn, "SHOW spock.readonly");
		in_force = (PQresultStatus(res) == PGRES_TUPLES_OK &&
					strcmp(PQgetvalue(res, 0, 0), value) == 0);
		PQclear(res);
		if (in_force)
			return;
		pg_usleep(1000000);		/* 1 sec */
	}
	die(_("spock.readonly did not become '%s' after the configuration reload\n"),
		value);
}

static bool
exception_behaviour_failed(bool fatal, const char *what, PGconn *conn)
{
	if (fatal)
		die(_("could not %s: %s\n"), what, PQerrorMessage(conn));
	print_msg(VERBOSITY_NORMAL, _("warning: could not %s: %s\n"),
			  what, PQerrorMessage(conn));
	return false;
}

static bool
valid_exception_behaviour(const char *value)
{
	return strcmp(value, "discard") == 0 ||
		strcmp(value, "transdiscard") == 0 ||
		strcmp(value, "sub_disable") == 0;
}

/*
 * Run an ALTER SYSTEM statement for spock.exception_behaviour on conn, reload
 * and wait until the session sees expected: the apply workers started after
 * this must run with it.  With fatal false a failure is a warning and false is
 * returned (--cleanup must go on).
 */
static bool
alter_exception_behaviour(PGconn *conn, const char *alter_sql,
						  const char *expected, bool fatal)
{
	PGresult   *res;
	int			i;

	res = debug_exec(conn, alter_sql);
	if (PQresultStatus(res) != PGRES_COMMAND_OK)
	{
		PQclear(res);
		return exception_behaviour_failed(fatal,
										  "change spock.exception_behaviour", conn);
	}
	PQclear(res);

	res = debug_exec(conn, "SELECT pg_reload_conf()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		return exception_behaviour_failed(fatal,
										  "reload the configuration after changing "
										  "spock.exception_behaviour", conn);
	}
	PQclear(res);

	for (i = 0; i < 15; i++)
	{
		bool		seen;

		res = debug_exec(conn, "SHOW spock.exception_behaviour");
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			return exception_behaviour_failed(fatal,
											  "read spock.exception_behaviour", conn);
		}
		seen = strcmp(PQgetvalue(res, 0, 0), expected) == 0;
		PQclear(res);
		if (seen)
			return true;
		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
	}
	if (fatal)
		die(_("spock.exception_behaviour did not become \"%s\" within 15 "
			  "seconds of the reload\n"), expected);
	print_msg(VERBOSITY_NORMAL,
			  _("warning: spock.exception_behaviour did not become \"%s\" "
				"within 15 seconds of the reload\n"), expected);
	return false;
}

/*
 * Until the forwarding is cleared the new node applies exactly what the
 * source committed, on a copy of the source: an apply failure there means it
 * is not a faithful copy.  Under discard and transdiscard the failed
 * transaction would be dropped and the origin would move on, and the waits,
 * which only look for a disabled subscription, would report a verified
 * member with rows missing.  So run with sub_disable until clear_forwarding()
 * is done; restore_exception_behaviour() then puts the configured value back,
 * and from the direct peer subscriptions on the node follows the cluster's
 * own policy.
 *
 * The configured value is recorded in the manifest before it is changed, so a
 * join that dies in between leaves --cleanup the means to put it back.  A
 * value already recorded is kept: a value read from a node that still carries
 * an earlier run's override must never be taken for the configured one.
 */
static void
force_sub_disable_during_catchup(SubscriberCreateContext *ctx)
{
	PGconn	   *conn = subscriber_conn;
	BidirectionalState *state = &ctx->bidir;

	if (state->exception_behaviour_orig == NULL)
	{
		PGresult   *res;
		const char *file;
		const char *value;

		res = debug_exec(conn,
						 "SELECT setting, sourcefile FROM pg_settings"
						 " WHERE name = 'spock.exception_behaviour'");
		if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
			die(_("could not read spock.exception_behaviour: %s\n"),
				PQerrorMessage(conn));
		value = PQgetvalue(res, 0, 0);
		if (!valid_exception_behaviour(value))
			die(_("unexpected value \"%s\" of spock.exception_behaviour\n"),
				value);
		if (strcmp(value, "sub_disable") == 0)
		{
			PQclear(res);
			return;
		}
		file = PQgetisnull(res, 0, 1) ? NULL : PQgetvalue(res, 0, 1);
		state->exception_behaviour_orig = pg_strdup(value);
		state->exception_behaviour_orig_in_auto_conf = file != NULL &&
			strlen(file) >= strlen("postgresql.auto.conf") &&
			strcmp(file + strlen(file) - strlen("postgresql.auto.conf"),
				   "postgresql.auto.conf") == 0;
		PQclear(res);
	}

	write_manifest(state, ctx->subscriber_name, ctx->base_prov_connstr);

	print_msg(VERBOSITY_NORMAL,
			  _("Setting spock.exception_behaviour = 'sub_disable' until "
				"forwarding is cleared (configured: '%s')...\n"),
			  state->exception_behaviour_orig);
	alter_exception_behaviour(conn,
							  "ALTER SYSTEM SET spock.exception_behaviour = 'sub_disable'",
							  "sub_disable", true);
}

/*
 * Put back the spock.exception_behaviour recorded in state, if any, on conn.
 * Returns true when there was nothing to do or it is done; the recorded value
 * is then cleared.  With fatal false (--cleanup) a failure is a warning.
 */
static bool
restore_exception_behaviour(PGconn *conn, BidirectionalState *state, bool fatal)
{
	PQExpBuffer query;
	bool		ok;

	if (state->exception_behaviour_orig == NULL)
		return true;

	if (!valid_exception_behaviour(state->exception_behaviour_orig))
	{
		if (fatal)
			die(_("the recorded spock.exception_behaviour \"%s\" is not a "
				  "valid value\n"), state->exception_behaviour_orig);
		print_msg(VERBOSITY_NORMAL,
				  _("warning: the recorded spock.exception_behaviour \"%s\" "
					"is not a valid value; not restoring it\n"),
				  state->exception_behaviour_orig);
		return false;
	}

	print_msg(VERBOSITY_NORMAL,
			  _("Restoring spock.exception_behaviour = '%s'...\n"),
			  state->exception_behaviour_orig);
	query = createPQExpBuffer();
	if (state->exception_behaviour_orig_in_auto_conf)
		printfPQExpBuffer(query,
						  "ALTER SYSTEM SET spock.exception_behaviour = '%s'",
						  state->exception_behaviour_orig);
	else
		printfPQExpBuffer(query, "ALTER SYSTEM RESET spock.exception_behaviour");
	ok = alter_exception_behaviour(conn, query->data,
								   state->exception_behaviour_orig, fatal);
	destroyPQExpBuffer(query);
	if (ok)
	{
		pg_free(state->exception_behaviour_orig);
		state->exception_behaviour_orig = NULL;
		state->exception_behaviour_orig_in_auto_conf = false;
	}
	return ok;
}

/*
 * Restore the replication-set definitions, table memberships, and
 * sequence state captured before the catalog strip, now that
 * node_create() has given this node an identity again.  Without this,
 * n3 would accept incoming changes but send nothing back once peers
 * create reverse subscriptions later.
 */
static void
restore_repsets(PGconn *conn, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	for (i = 0; i < capture->num_repsets; i++)
	{
		RepsetCapture *s = &capture->repsets[i];
		bool		builtin = (strcmp(s->set_name, "default") == 0 ||
							   strcmp(s->set_name, "default_insert_only") == 0 ||
							   strcmp(s->set_name, "ddl_sql") == 0);

		printfPQExpBuffer(query,
						  "SELECT spock.%s("
						  "set_name := %s, "
						  "replicate_insert := %s, "
						  "replicate_update := %s, "
						  "replicate_delete := %s, "
						  "replicate_truncate := %s)",
						  builtin ? "repset_alter" : "repset_create",
						  PQescapeLiteral(conn, s->set_name, strlen(s->set_name)),
						  s->replicate_insert ? "true" : "false",
						  s->replicate_update ? "true" : "false",
						  s->replicate_delete ? "true" : "false",
						  s->replicate_truncate ? "true" : "false");
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not %s replication set \"%s\": %s\n"),
				builtin ? "alter" : "recreate", s->set_name, PQerrorMessage(conn));
		}
		PQclear(res);
	}

	destroyPQExpBuffer(query);
}

/*
 * Restore table memberships for all sets.  Named arguments are required:
 * repset_add_table's 3rd positional argument is synchronize_data, not the
 * column list, so a positional call would misfire.
 *
 * include_partitions := false: the capture already has a separate row per
 * partition.  Restoring the parent with include_partitions := true would
 * re-add every child, violating the (set_id, set_reloid) primary key
 * against the child's own captured row.
 */
static void
restore_repset_tables(PGconn *conn, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	for (i = 0; i < capture->num_tables; i++)
	{
		RepsetTableCapture *t = &capture->tables[i];

		printfPQExpBuffer(query,
						  "SELECT spock.repset_add_table("
						  "set_name := %s, "
						  "relation := %s, "
						  "synchronize_data := false, "
						  "columns := %s, "
						  "row_filter := %s, "
						  "include_partitions := false)",
						  PQescapeLiteral(conn, t->set_name, strlen(t->set_name)),
						  PQescapeLiteral(conn, t->qualified_table, strlen(t->qualified_table)),
						  t->columns ? PQescapeLiteral(conn, t->columns, strlen(t->columns)) : "NULL",
						  t->row_filter ? PQescapeLiteral(conn, t->row_filter, strlen(t->row_filter)) : "NULL");
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not add table \"%s\" to replication set \"%s\": %s\n"),
				t->qualified_table, t->set_name, PQerrorMessage(conn));
		}
		PQclear(res);
	}

	destroyPQExpBuffer(query);
}

/*
 * Restore each sequence's replication-set membership, then its value, so
 * n3 both publishes it and resumes it exactly.
 */
static void
restore_repset_sequences(PGconn *conn, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	for (i = 0; i < capture->num_sequences; i++)
	{
		SequenceCapture *sq = &capture->sequences[i];

		printfPQExpBuffer(query,
						  "SELECT spock.repset_add_seq("
						  "set_name := %s, relation := %s, "
						  "synchronize_data := false)",
						  PQescapeLiteral(conn, sq->set_name, strlen(sq->set_name)),
						  PQescapeLiteral(conn, sq->qualified_seq, strlen(sq->qualified_seq)));
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not add sequence \"%s\" to replication set \"%s\": %s\n"),
				sq->qualified_seq, sq->set_name, PQerrorMessage(conn));
		}
		PQclear(res);

		printfPQExpBuffer(query, "SELECT setval(%s, " INT64_FORMAT ", %s)",
						  PQescapeLiteral(conn, sq->qualified_seq, strlen(sq->qualified_seq)),
						  sq->last_value,
						  sq->is_called ? "true" : "false");
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not restore sequence state for \"%s\": %s\n"),
				sq->qualified_seq, PQerrorMessage(conn));
		}
		PQclear(res);
	}

	destroyPQExpBuffer(query);
}

static void
restore_replication_sets(PGconn *conn, CatalogCapture *capture)
{
	/*
	 * 1.  Recreate custom sets.  The three built-in sets already exist from
	 * node_create(), so apply the captured flags to them via repset_alter()
	 * instead, since the source may have altered them.
	 */
	restore_repsets(conn, capture);

	/* 2.  Restore table memberships for all sets. */
	restore_repset_tables(conn, capture);

	/* 3.  Restore each sequence's replication-set membership and value. */
	restore_repset_sequences(conn, capture);

	print_msg(VERBOSITY_VERBOSE,
			  _("Restored %d replication set(s), %d table membership(s), "
				"%d sequence(s).\n"),
			  capture->num_repsets, capture->num_tables, capture->num_sequences);

	verify_replication_sets_restored(conn, capture);
}

/*
 * Verify the four replication-set flags landed correctly -- a bug in
 * restore_repsets()'s argument binding would otherwise pass verification
 * with wrong flags on the clone.
 */
static void
verify_repsets_restored(PGconn *conn, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;

	for (i = 0; i < capture->num_repsets; i++)
	{
		RepsetCapture *s = &capture->repsets[i];

		printfPQExpBuffer(query,
						  "SELECT replicate_insert, replicate_update,"
						  " replicate_delete, replicate_truncate"
						  " FROM spock.replication_set WHERE set_name = %s",
						  PQescapeLiteral(conn, s->set_name, strlen(s->set_name)));
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		{
			PQclear(res);
			die(_("replication set restore verification failed: set \"%s\" "
				  "not found after restore\n"), s->set_name);
		}

		if (strcmp(PQgetvalue(res, 0, 0), s->replicate_insert ? "t" : "f") != 0 ||
			strcmp(PQgetvalue(res, 0, 1), s->replicate_update ? "t" : "f") != 0 ||
			strcmp(PQgetvalue(res, 0, 2), s->replicate_delete ? "t" : "f") != 0 ||
			strcmp(PQgetvalue(res, 0, 3), s->replicate_truncate ? "t" : "f") != 0)
		{
			char	   *got_insert = pg_strdup(PQgetvalue(res, 0, 0));
			char	   *got_update = pg_strdup(PQgetvalue(res, 0, 1));
			char	   *got_delete = pg_strdup(PQgetvalue(res, 0, 2));
			char	   *got_truncate = pg_strdup(PQgetvalue(res, 0, 3));

			PQclear(res);
			die(_("replication set restore verification failed: flags for set "
				  "\"%s\" do not match capture (expected i=%s/u=%s/d=%s/t=%s, "
				  "got i=%s/u=%s/d=%s/t=%s)\n"),
				s->set_name,
				s->replicate_insert ? "t" : "f", s->replicate_update ? "t" : "f",
				s->replicate_delete ? "t" : "f", s->replicate_truncate ? "t" : "f",
				got_insert, got_update, got_delete, got_truncate);
		}
		PQclear(res);
	}

	destroyPQExpBuffer(query);
}

/*
 * Verify table memberships: per-row column-list/row_filter round-trip,
 * plus an aggregate COUNT(*) to catch an accidental double-add.  n3 is
 * brand-new here, so an unqualified COUNT(*) is safe.
 */
static void
verify_repset_tables_restored(PGconn *conn, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;
	int			count;

	for (i = 0; i < capture->num_tables; i++)
	{
		RepsetTableCapture *t = &capture->tables[i];
		char	   *columns;
		char	   *row_filter;

		printfPQExpBuffer(query,
						  "SELECT rts.set_att_list,"
						  " pg_get_expr(rts.set_row_filter, rts.set_reloid)"
						  " FROM spock.replication_set_table rts"
						  " JOIN spock.replication_set rs ON rts.set_id = rs.set_id"
						  " WHERE rs.set_name = %s AND rts.set_reloid::regclass::text = %s",
						  PQescapeLiteral(conn, t->set_name, strlen(t->set_name)),
						  PQescapeLiteral(conn, t->qualified_table, strlen(t->qualified_table)));
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		{
			PQclear(res);
			die(_("replication set restore verification failed: table \"%s\" "
				  "not found in set \"%s\" after restore\n"),
				t->qualified_table, t->set_name);
		}

		columns = PQgetisnull(res, 0, 0) ? NULL : pg_strdup(PQgetvalue(res, 0, 0));
		row_filter = PQgetisnull(res, 0, 1) ? NULL : pg_strdup(PQgetvalue(res, 0, 1));
		PQclear(res);

		if ((columns == NULL) != (t->columns == NULL) ||
			(columns && strcmp(columns, t->columns) != 0))
			die(_("replication set restore verification failed: column list for "
				  "table \"%s\" in set \"%s\" does not match capture "
				  "(expected %s, got %s)\n"),
				t->qualified_table, t->set_name,
				t->columns ? t->columns : "NULL", columns ? columns : "NULL");

		if ((row_filter == NULL) != (t->row_filter == NULL) ||
			(row_filter && strcmp(row_filter, t->row_filter) != 0))
			die(_("replication set restore verification failed: row_filter for "
				  "table \"%s\" in set \"%s\" does not re-parse identically "
				  "(expected %s, got %s)\n"),
				t->qualified_table, t->set_name,
				t->row_filter ? t->row_filter : "NULL",
				row_filter ? row_filter : "NULL");
	}

	printfPQExpBuffer(query,
					  "SELECT COUNT(*) FROM spock.replication_set_table");
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not verify table membership count: %s\n"), PQerrorMessage(conn));
	}
	count = atoi(PQgetvalue(res, 0, 0));
	PQclear(res);
	if (count != capture->num_tables)
		die(_("replication set restore verification failed: expected %d table "
			  "membership(s), found %d\n"), capture->num_tables, count);

	destroyPQExpBuffer(query);
}

/*
 * Verify sequence memberships: per-sequence membership, plus an aggregate
 * COUNT(*) to catch an accidental double-add.
 */
static void
verify_repset_sequences_restored(PGconn *conn, CatalogCapture *capture)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	int			i;
	int			count;

	for (i = 0; i < capture->num_sequences; i++)
	{
		SequenceCapture *sq = &capture->sequences[i];

		printfPQExpBuffer(query,
						  "SELECT COUNT(*) FROM spock.replication_set_seq rss"
						  " JOIN spock.replication_set rs ON rss.set_id = rs.set_id"
						  " WHERE rs.set_name = %s AND rss.set_seqoid::regclass::text = %s",
						  PQescapeLiteral(conn, sq->set_name, strlen(sq->set_name)),
						  PQescapeLiteral(conn, sq->qualified_seq, strlen(sq->qualified_seq)));
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not verify sequence membership for \"%s\": %s\n"),
				sq->qualified_seq, PQerrorMessage(conn));
		}
		count = atoi(PQgetvalue(res, 0, 0));
		PQclear(res);
		if (count != 1)
			die(_("replication set restore verification failed: sequence \"%s\" "
				  "not a member of set \"%s\" after restore\n"),
				sq->qualified_seq, sq->set_name);
	}

	printfPQExpBuffer(query, "SELECT COUNT(*) FROM spock.replication_set_seq");
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not verify sequence membership count: %s\n"), PQerrorMessage(conn));
	}
	count = atoi(PQgetvalue(res, 0, 0));
	PQclear(res);
	if (count != capture->num_sequences)
		die(_("replication set restore verification failed: expected %d sequence "
			  "membership(s), found %d\n"), capture->num_sequences, count);

	destroyPQExpBuffer(query);
}

/*
 * Round-trip check: compare what actually landed against the capture,
 * rather than trusting that each individual repset_add_table()/
 * repset_add_seq() call succeeding means the final state matches.
 * Catches per-row drift (a column list or row_filter that didn't
 * re-parse identically) and aggregate drift (an accidental double-add).
 */
static void
verify_replication_sets_restored(PGconn *conn, CatalogCapture *capture)
{
	verify_repsets_restored(conn, capture);
	verify_repset_tables_restored(conn, capture);
	verify_repset_sequences_restored(conn, capture);

	print_msg(VERBOSITY_VERBOSE,
			  _("Verified replication set restore matches capture exactly.\n"));
}

/*
 * Create n3's subscription to the source disabled-first (enabled :=
 * false) -- sub_create() sets SYNC_STATUS_READY and creates the local
 * replication origin atomically, with no apply worker and no INIT
 * window, before this advances that origin to source_restore_lsn and
 * enables it.
 */
static void
create_catchup_subscription(PGconn *subscriber_conn, const char *source_sub_name,
							const char *source_dsn, const char *replication_sets,
							const char *source_slot_name, const char *source_restore_lsn)
{
	PQExpBuffer query = createPQExpBuffer();
	PQExpBuffer repsets = createPQExpBuffer();
	PGresult   *res;
	PGconn	   *source_conn;

	/* Re-confirm the source slot is still usable before relying on it. */
	source_conn = connectdb(source_dsn);
	check_slot_usable(source_conn, source_slot_name, "the source");
	PQfinish(source_conn);

	printfPQExpBuffer(repsets, "{%s}", replication_sets);
	printfPQExpBuffer(query,
					  "SELECT spock.sub_create("
					  "subscription_name := %s, provider_dsn := %s, "
					  "replication_sets := %s, "
					  "synchronize_structure := false, "
					  "synchronize_data := false, "
					  "forward_origins := '{all}', "
					  "enabled := false)",
					  PQescapeLiteral(subscriber_conn, source_sub_name, strlen(source_sub_name)),
					  PQescapeLiteral(subscriber_conn, source_dsn, strlen(source_dsn)),
					  PQescapeLiteral(subscriber_conn, repsets->data, repsets->len));
	res = debug_exec_sensitive(subscriber_conn, query->data, "spock.sub_create");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not create catchup subscription \"%s\": %s\n"),
			source_sub_name, PQerrorMessage(subscriber_conn));
	}
	PQclear(res);

	printfPQExpBuffer(query, "SELECT pg_replication_origin_advance(%s, %s)",
					  PQescapeLiteral(subscriber_conn, source_slot_name, strlen(source_slot_name)),
					  PQescapeLiteral(subscriber_conn, source_restore_lsn, strlen(source_restore_lsn)));
	res = debug_exec(subscriber_conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not advance catchup origin to the recovery point: %s\n"),
			PQerrorMessage(subscriber_conn));
	}
	PQclear(res);

	/*
	 * Confirm forward_origins landed as '{all}' -- otherwise forwarded peer
	 * changes are silently dropped during catchup instead of reaching n3.
	 */
	printfPQExpBuffer(query, "SELECT forward_origins FROM spock.sub_show_status(%s)",
					  PQescapeLiteral(subscriber_conn, source_sub_name, strlen(source_sub_name)));
	res = debug_exec(subscriber_conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("could not verify forward_origins on \"%s\": %s\n"),
			source_sub_name, PQerrorMessage(subscriber_conn));
	}
	if (strcmp(PQgetvalue(res, 0, 0), "{all}") != 0)
	{
		char	   *got = pg_strdup(PQgetvalue(res, 0, 0));

		PQclear(res);
		die(_("catchup subscription \"%s\" has forward_origins = %s, expected "
			  "{all}; forwarded peer changes would be silently dropped\n"),
			source_sub_name, got);
	}
	PQclear(res);

	maybe_test_pause_before("catchup_enable");

	printfPQExpBuffer(query, "SELECT spock.sub_enable(%s)",
					  PQescapeLiteral(subscriber_conn, source_sub_name, strlen(source_sub_name)));
	res = debug_exec(subscriber_conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not enable catchup subscription \"%s\": %s\n"),
			source_sub_name, PQerrorMessage(subscriber_conn));
	}
	PQclear(res);

	destroyPQExpBuffer(query);
	destroyPQExpBuffer(repsets);
}

/*
 * Pre-create a disabled subscription to every peer on n3, giving each a
 * local named origin (sub_create(enabled := false), same mechanism as
 * the catchup subscription) without creating anything on the peer
 * itself -- no remote slot, no apply worker.  Forwarding through the
 * catchup subscription is what advances these origins; the direct peer
 * subscriptions stay disabled until a later phase.
 */
static void
create_disabled_peer_subscriptions(PGconn *subscriber_conn, PeerNodeInfo *peers,
								   int num_peers, const char *replication_sets)
{
	PQExpBuffer query = createPQExpBuffer();
	PQExpBuffer repsets = createPQExpBuffer();
	int			i;

	printfPQExpBuffer(repsets, "{%s}", replication_sets);

	for (i = 0; i < num_peers; i++)
	{
		PeerNodeInfo *peer = &peers[i];
		PGresult   *res;

		print_msg(VERBOSITY_DEBUG,
				  _("Creating disabled subscription \"%s\" to peer \"%s\" (dsn "
					"\"%s\"); its origin will be \"%s\"\n"),
				  peer->sub_name, peer->node_name, redacted_connstr(peer->dsn),
				  peer->slot_name);
		printfPQExpBuffer(query,
						  "SELECT spock.sub_create("
						  "subscription_name := %s, provider_dsn := %s, "
						  "replication_sets := %s, "
						  "synchronize_structure := false, "
						  "synchronize_data := false, "
						  "enabled := false)",
						  PQescapeLiteral(subscriber_conn, peer->sub_name, strlen(peer->sub_name)),
						  PQescapeLiteral(subscriber_conn, peer->dsn, strlen(peer->dsn)),
						  PQescapeLiteral(subscriber_conn, repsets->data, repsets->len));
		res = debug_exec_sensitive(subscriber_conn, query->data, "spock.sub_create");
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not create disabled subscription \"%s\" to peer \"%s\": %s\n"),
				peer->sub_name, peer->node_name, PQerrorMessage(subscriber_conn));
		}
		PQclear(res);

		printfPQExpBuffer(query, "SELECT 1 FROM pg_replication_origin WHERE roname = %s",
						  PQescapeLiteral(subscriber_conn, peer->slot_name, strlen(peer->slot_name)));
		res = debug_exec(subscriber_conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not verify replication origin for peer \"%s\": %s\n"),
				peer->node_name, PQerrorMessage(subscriber_conn));
		}
		if (PQntuples(res) != 1)
		{
			PQclear(res);
			die(_("expected replication origin \"%s\" for peer \"%s\" was not "
				  "created\n"), peer->slot_name, peer->node_name);
		}
		PQclear(res);
	}

	destroyPQExpBuffer(query);
	destroyPQExpBuffer(repsets);
}

/*
 * Emit spock.sync_event() on conn and return the resulting LSN as text.
 * sync_event() flushes durably before returning, so the LSN is
 * guaranteed to arrive at any subscriber via the replication stream --
 * used for the catchup target, both hops of the peer coverage barrier,
 * and the post-cutover dataflow verification.  Caller must free the
 * result.
 */
static char *
get_sync_event_lsn(PGconn *conn, const char *node_label)
{
	PGresult   *res;
	char	   *lsn;

	res = debug_exec(conn, "SELECT spock.sync_event()");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("could not emit sync_event on %s: %s\n"), node_label, PQerrorMessage(conn));
	}
	lsn = pg_strdup(PQgetvalue(res, 0, 0));
	PQclear(res);

	return lsn;
}

/*
 * A single spock.sync_event() on the source is the catchup target -- it
 * flushes durably before returning, so the LSN is guaranteed to arrive
 * at n3 via the replication stream with no per-peer flush needed.
 * Caller must free the result.
 */
static char *
get_catchup_target_lsn(const char *source_dsn)
{
	PGconn	   *source_conn;
	char	   *target_lsn;

	source_conn = connectdb(source_dsn);
	target_lsn = get_sync_event_lsn(source_conn, "source");
	PQfinish(source_conn);

	return target_lsn;
}

/*
 * Shared elapsed-time bookkeeping for the bidirectional-join polling loops
 * below (wait_for_origin_progress(), clear_forwarding(),
 * wait_for_sub_replicating()) -- each is a progress watchdog, not a flat
 * wall-clock timeout, tracking both "time since start" (--max-wait) and
 * "time since progress was last observed" (--stall-timeout) separately.
 * Each loop still forms and dies with its own message, since what counts
 * as "progress" and how to describe it differs per wait; only the time
 * math is shared.
 */
typedef struct WaitTracker
{
	time_t		start_time;
	time_t		last_progress_time;
} WaitTracker;

static void
wait_tracker_init(WaitTracker *wt)
{
	wt->start_time = time(NULL);
	wt->last_progress_time = wt->start_time;
}

static void
wait_tracker_reset_progress(WaitTracker *wt)
{
	wt->last_progress_time = time(NULL);
}

static bool
wait_tracker_stalled(const WaitTracker *wt, int stall_timeout)
{
	return stall_timeout > 0 &&
		(time(NULL) - wt->last_progress_time) >= stall_timeout;
}

static bool
wait_tracker_timed_out(const WaitTracker *wt, int max_wait)
{
	return max_wait > 0 && (time(NULL) - wt->start_time) >= max_wait;
}

/*
 * Liveness signal for the big-transaction-safe stall watchdog (design doc
 * section 11): the Spock output plugin registers no streaming (in-progress-
 * transaction) callbacks, so a large transaction is decoded and sent only
 * at its COMMIT -- every LSN signal freezes while it is in flight even
 * though the apply worker is healthy and busy. A frozen LSN therefore
 * does not by itself mean a stall.
 *
 * conn's own pg_stat_activity already has what's needed, no new
 * connection required: the apply worker for sub_name always runs on the
 * same side as conn, since conn is always the consuming/subscribing side
 * in every wait_for_origin_progress() call site (the origin being polled
 * is always conn's own). Spock names each apply worker's application_name
 * "spock apply <dboid>:<subid>" (spock_worker.c) and feeds it straight to
 * SetConfigOption("application_name", ...), so it is directly matchable
 * against spock.subscription.sub_id without any new plumbing.
 *
 * Returns false (do not treat as busy) both when the worker genuinely
 * isn't there and when the probe itself fails -- either way the wait's
 * own LSN/disabled-subscription checks remain the authority, this is
 * only ever consulted to avoid declaring a stall it would otherwise miss.
 */
static bool
apply_worker_is_busy(PGconn *conn, const char *sub_name)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	bool		busy;

	printfPQExpBuffer(query,
					  "SELECT EXISTS ("
					  "  SELECT 1 FROM pg_stat_activity a"
					  "  JOIN spock.subscription s ON a.application_name ="
					  "    'spock apply ' || (SELECT oid FROM pg_database"
					  "      WHERE datname = current_database())::text"
					  "    || ':' || s.sub_id::text"
					  "  WHERE s.sub_name = %s AND a.state = 'active'"
					  ")",
					  PQescapeLiteral(conn, sub_name, strlen(sub_name)));
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		destroyPQExpBuffer(query);
		return false;
	}
	busy = PQntuples(res) == 1 && !PQgetisnull(res, 0, 0) &&
		PQgetvalue(res, 0, 0)[0] == 't';
	PQclear(res);
	destroyPQExpBuffer(query);
	return busy;
}

/*
 * Wait for the replication origin named origin_name, on conn, to reach
 * target_lsn.  Progress watchdog, not a flat wall-clock timeout --
 * reset the stall clock whenever remote_lsn advances at all, since a
 * legitimately large wait (a TB-scale catchup, or a laggy peer) can take
 * hours (same shape as wait_primary_connection(), which does this for
 * WAL replay).  If watch_sub_name is non-NULL, also aborts immediately,
 * without waiting out the timeout, if that subscription's own status
 * reports 'disabled' -- the signal an unresolvable apply exception
 * leaves behind under spock.exception_behaviour = 'sub_disable'; a wait
 * must not be allowed to silently stall forever behind a stopped apply
 * worker.  context_label identifies the wait in progress/stall/timeout
 * messages (e.g. "catchup", "peer marker (n2 -> n1)"), so a stall is
 * attributed to a specific hop rather than reported as generic "waiting".
 */
static void
wait_for_origin_progress(PGconn *conn, const char *origin_name, const char *target_lsn,
						 const char *watch_sub_name, const char *context_label,
						 int stall_timeout, int max_wait)
{
	PQExpBuffer query = createPQExpBuffer();
	WaitTracker wt;
	char	   *last_lsn = NULL;

	wait_tracker_init(&wt);
	print_msg(VERBOSITY_VERBOSE, _("Waiting for %s to reach %s..."), context_label, target_lsn);

	for (;;)
	{
		PGresult   *res;
		bool		reached;

		printfPQExpBuffer(query,
						  "SELECT (remote_lsn >= %s::pg_lsn), remote_lsn::text"
						  " FROM pg_replication_origin_status WHERE external_id = %s",
						  PQescapeLiteral(conn, target_lsn, strlen(target_lsn)),
						  PQescapeLiteral(conn, origin_name, strlen(origin_name)));
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not check %s progress: %s\n"), context_label, PQerrorMessage(conn));
		}

		reached = PQntuples(res) == 1 && !PQgetisnull(res, 0, 0) &&
			PQgetvalue(res, 0, 0)[0] == 't';
		if (reached)
		{
			PQclear(res);
			break;
		}

		if (PQntuples(res) == 1 && !PQgetisnull(res, 0, 1))
		{
			char	   *cur_lsn = PQgetvalue(res, 0, 1);

			if (!last_lsn || strcmp(cur_lsn, last_lsn) != 0)
			{
				pg_free(last_lsn);
				last_lsn = pg_strdup(cur_lsn);
				wait_tracker_reset_progress(&wt);
			}
		}
		PQclear(res);

		/*
		 * spock.sub_show_status() is the same primitive check_mesh_edges()
		 * relies on for subscription health; 'disabled' here means the apply
		 * worker hit an unresolvable exception and spock.exception_behaviour
		 * disabled it -- this wait cannot recover from that on its own, so
		 * abort now rather than waiting out stall_timeout/max_wait behind a
		 * subscription that will never move again.  Skipped when the caller
		 * has no single subscription to attribute the wait to (watch_sub_name
		 * == NULL).
		 */
		if (watch_sub_name != NULL)
		{
			printfPQExpBuffer(query, "SELECT status FROM spock.sub_show_status(%s)",
							  PQescapeLiteral(conn, watch_sub_name, strlen(watch_sub_name)));
			res = debug_exec(conn, query->data);
			if (PQresultStatus(res) != PGRES_TUPLES_OK)
			{
				PQclear(res);
				die(_("could not check subscription \"%s\" status: %s\n"),
					watch_sub_name, PQerrorMessage(conn));
			}
			if (PQntuples(res) == 1 && strcmp(PQgetvalue(res, 0, 0), "disabled") == 0)
			{
				PQclear(res);
				die(_("subscription \"%s\" was disabled during %s, likely by "
					  "an unresolvable apply exception; this is a hard join "
					  "failure -- run --cleanup and retry\n"),
					watch_sub_name, context_label);
			}
			PQclear(res);
		}

		if (wait_tracker_stalled(&wt, stall_timeout))
		{
			/*
			 * Big-transaction-safe (design doc section 11): a frozen LSN
			 * alone does not mean a stall -- it is also what one large
			 * transaction still being decoded/applied looks like, since the
			 * output plugin sends it only at COMMIT. Only declare a stall
			 * when the apply worker is confirmed not busy too; skipped (falls
			 * straight through to the old LSN-only behavior) when the caller
			 * has no single subscription to check liveness against
			 * (watch_sub_name == NULL).
			 */
			if (watch_sub_name == NULL || !apply_worker_is_busy(conn, watch_sub_name))
				die(_("%s appears stalled: no origin progress for %d second(s) "
					  "and the apply worker is not active; a single large "
					  "transaction still being decoded on the provider looks "
					  "the same; if so, rerun with a larger --stall-timeout\n"),
					context_label, stall_timeout);

			print_msg(VERBOSITY_VERBOSE,
					  _("\n%s: no LSN movement for %d second(s), but the apply "
						"worker is active (likely a large transaction still "
						"being applied) -- continuing to wait\n"),
					  context_label, stall_timeout);
			wait_tracker_reset_progress(&wt);
		}

		if (wait_tracker_timed_out(&wt, max_wait))
			die(_("timed out after %d second(s) waiting for %s to "
				  "complete (--max-wait)\n"), max_wait, context_label);

		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
		print_msg(VERBOSITY_VERBOSE, ".");
	}

	pg_free(last_lsn);
	destroyPQExpBuffer(query);
	print_msg(VERBOSITY_VERBOSE, "\n");
}

/*
 * Thin wrapper for the catchup wait: the origin polled is sub_n3_n1's,
 * named identically to source_slot_name.
 */
static void
wait_for_catchup(PGconn *subscriber_conn, const char *source_sub_name,
				 const char *source_slot_name, const char *target_lsn,
				 int stall_timeout, int max_wait)
{
	wait_for_origin_progress(subscriber_conn, source_slot_name, target_lsn,
							 source_sub_name, "catchup", stall_timeout, max_wait);
}

/*
 * Establish forward-coverage for every peer via a two-hop sync_event()
 * barrier, then hand off to Hop 2 once every peer's Hop 1 has landed on
 * the source.  Direct peer subscriptions stay disabled throughout; only
 * forwarding through source_sub_name advances each peer's origin during
 * this wait.
 *
 * Phase A (slot creation) and Hop 1 run interleaved, one peer at a
 * time, rather than batching every slot creation first: an unconsumed
 * peer slot pins WAL and catalog_xmin on its peer, so minimizing the
 * time between a slot's creation and its own Hop 1 landing keeps that
 * exposure as short as possible.
 *
 * Re-verifies replication-set/schema equivalence (P0.5) immediately
 * beforehand via the existing check_replication_set_equivalence(),
 * since the original precheck ran before the (possibly long) catchup
 * wait and topology/schema could have drifted since.
 */
static void
establish_peer_coverage_barrier(BidirectionalState *state, BidirDbState *db, PGconn *n3_conn,
								const char *prov_connstr, const char *source_node_name,
								const char *source_sub_name, const char *source_slot_name,
								const char *subscriber_name, const char *dbname,
								const char *base_prov_connstr,
								const char *captured_replication_sets,
								int stall_timeout, int max_wait)
{
	PGconn	   *source_conn = connectdb(prov_connstr);
	char	   *source_cutover_marker;
	char	   *current_sets;
	int			i;

	/*
	 * The new node's subscriptions select the sets captured before the
	 * backup.  If the source's own subscriptions select others now, the
	 * equivalence check below would compare the new selection while the new
	 * node still filters by the old one, and a change published only by an
	 * added set would reach the source but never the new node.  Catchup has
	 * already skipped data by now, so do not adjust: abort.
	 */
	current_sets = get_source_mesh_replication_sets(source_conn);
	if (strcmp(current_sets, captured_replication_sets) != 0)
		die(_("the replication sets selected by the source's subscriptions "
			  "changed during the join (was {%s}, now {%s}); run --cleanup "
			  "and start over\n"),
			captured_replication_sets, current_sets);
	pg_free(current_sets);

	print_msg(VERBOSITY_NORMAL,
			  _("Re-verifying replication-set and schema equivalence before "
				"the coverage barrier...\n"));
	check_replication_set_equivalence(source_conn, db->peers, db->num_peers);

	for (i = 0; i < db->num_peers; i++)
	{
		PeerNodeInfo *peer = &db->peers[i];
		PGconn	   *peer_conn;
		char	   *source_slot_for_peer;
		char	   *source_sub_for_peer;
		char		context_label[NAMEDATALEN * 2 + 32];

		print_msg(VERBOSITY_NORMAL,
				  _("Creating replication slot for peer \"%s\"...\n"), peer->node_name);
		peer_conn = connectdb(peer->dsn);

		/*
		 * A slot of this name already on the peer was not created by this
		 * run; refuse before recording anything, so --cleanup never drops it.
		 */
		if (replication_slot_exists(peer_conn, peer->slot_name))
			die(_("replication slot \"%s\" already exists on peer \"%s\"; "
				  "this is unexpected at this stage of the join\n"),
				peer->slot_name, peer->node_name);

		/*
		 * Record the slot before creating it, so a death in between leaves
		 * --cleanup knowing to drop it.  "pending" is replaced by the
		 * creation LSN below.
		 */
		peer->slot_creation_lsn = pg_strdup("pending");
		write_manifest(state, subscriber_name, base_prov_connstr);

		pg_free(peer->slot_creation_lsn);
		peer->slot_creation_lsn = create_peer_slot(peer_conn, peer->slot_name,
												   max_wait);
		maybe_test_fail_after("peer_slot_created");
		write_manifest(state, subscriber_name, base_prov_connstr);
		print_msg(VERBOSITY_DEBUG,
				  _("Peer \"%s\" slot \"%s\" created at LSN %s\n"),
				  peer->node_name, peer->slot_name, peer->slot_creation_lsn);

		peer->peer_marker_lsn = get_sync_event_lsn(peer_conn, peer->node_name);
		PQfinish(peer_conn);

		/*
		 * Hop 1 (P -> source): poll the source's own pre-existing
		 * subscription to this peer, never n3 -- a peer's own sync_event
		 * marker is not forwarded through the source (only DML is), so
		 * polling n3 for it would stall forever on an idle peer.
		 */
		source_slot_for_peer = get_origin_name_for_node(source_conn, peer->node_name,
														"source", &source_sub_for_peer);
		print_msg(VERBOSITY_NORMAL,
				  _("Waiting for the source to catch up to peer \"%s\"...\n"),
				  peer->node_name);
		snprintf(context_label, sizeof(context_label),
				 "peer marker (%s -> %s)", peer->node_name, source_node_name);
		wait_for_origin_progress(source_conn, source_slot_for_peer, peer->peer_marker_lsn,
								 source_sub_for_peer, context_label, stall_timeout, max_wait);
		pg_free(source_slot_for_peer);
		pg_free(source_sub_for_peer);
	}

	/*
	 * Hop 2 (source -> n3), once, after every peer's Hop 1 has landed: a
	 * source-local marker forwards to n3 normally, so reaching it on n3
	 * proves n3 has consumed all source WAL ordered before it -- including
	 * every peer transaction the source had applied by Hop 1.
	 */
	print_msg(VERBOSITY_NORMAL,
			  _("Waiting for n3 to reach forward-coverage of all peers...\n"));
	source_cutover_marker = get_sync_event_lsn(source_conn, source_node_name);
	wait_for_origin_progress(n3_conn, source_slot_name, source_cutover_marker,
							 source_sub_name, "cutover coverage", stall_timeout, max_wait);
	pg_free(source_cutover_marker);

	PQfinish(source_conn);
}

/*
 * Clear forward_origins on the catchup subscription so no peer
 * transaction can ever reach n3 by both paths at once -- forwarded via
 * the source AND directly via the peer -- once the direct subs are
 * enabled.  Spock has no origin-based dedup on the apply path, so an
 * overlap would double-count delta-apply (conflict-free, additive)
 * columns silently; no conflict resolver protects against it.
 *
 * sub_alter_options() commits the empty forward_origins to the catalog
 * immediately and kills the apply worker so it restarts and reconnects
 * -- but spock.sub_show_status()'s forward_origins column reads the
 * catalog fresh on every call, so it reports the new value the instant
 * the ALTER commits, regardless of whether the old, still-forwarding
 * worker has actually been replaced yet.  That column alone is not
 * proof forwarding has stopped.  Confirm both: sub_show_status() reports
 * 'replicating' with forward_origins = {}, AND the source has accepted
 * a *new* walsender connection for this slot (backend_start later than
 * one captured before the ALTER) -- since forward_origins is only read
 * at connect time (spock_apply.c, spock_connect_replica()), a new
 * connection guarantees the empty value is the one actually in effect.
 */
static void
clear_forwarding(PGconn *n3_conn, const char *source_dsn, const char *source_sub_name,
				 const char *source_slot_name, int stall_timeout, int max_wait)
{
	PGconn	   *source_conn = connectdb(source_dsn);
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *baseline_backend_start = NULL;
	WaitTracker wt;
	bool		prev_worker_ready = false;
	bool		prev_reconnected = false;

	wait_tracker_init(&wt);

	printfPQExpBuffer(query,
					  "SELECT backend_start::text FROM pg_stat_replication"
					  " WHERE application_name = %s",
					  PQescapeLiteral(source_conn, source_slot_name, strlen(source_slot_name)));
	res = debug_exec(source_conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not check existing walsender for \"%s\": %s\n"),
			source_slot_name, PQerrorMessage(source_conn));
	}
	if (PQntuples(res) == 1 && !PQgetisnull(res, 0, 0))
		baseline_backend_start = pg_strdup(PQgetvalue(res, 0, 0));
	PQclear(res);

	print_msg(VERBOSITY_NORMAL, _("Clearing forwarding on \"%s\"...\n"), source_sub_name);
	printfPQExpBuffer(query,
					  "SELECT spock.sub_alter_options(%s, '{\"forward_origins\": []}'::jsonb)",
					  PQescapeLiteral(n3_conn, source_sub_name, strlen(source_sub_name)));
	res = debug_exec(n3_conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not clear forward_origins on \"%s\": %s\n"),
			source_sub_name, PQerrorMessage(n3_conn));
	}
	PQclear(res);

	print_msg(VERBOSITY_VERBOSE,
			  _("Waiting for \"%s\" to reconnect without forwarding..."), source_sub_name);
	for (;;)
	{
		bool		worker_ready = false;
		bool		reconnected = false;

		printfPQExpBuffer(query,
						  "SELECT status, COALESCE(forward_origins::text, '{}')"
						  " FROM spock.sub_show_status(%s)",
						  PQescapeLiteral(n3_conn, source_sub_name, strlen(source_sub_name)));
		res = debug_exec(n3_conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not check subscription \"%s\" status: %s\n"),
				source_sub_name, PQerrorMessage(n3_conn));
		}
		if (PQntuples(res) == 1 && strcmp(PQgetvalue(res, 0, 0), "disabled") == 0)
		{
			PQclear(res);
			die(_("subscription \"%s\" was disabled while clearing forwarding, "
				  "likely by an unresolvable apply exception; this is a hard "
				  "join failure -- run --cleanup and retry\n"), source_sub_name);
		}
		if (PQntuples(res) == 1 &&
			strcmp(PQgetvalue(res, 0, 0), "replicating") == 0 &&
			strcmp(PQgetvalue(res, 0, 1), "{}") == 0)
			worker_ready = true;
		PQclear(res);

		if (worker_ready)
		{
			printfPQExpBuffer(query,
							  "SELECT backend_start::text FROM pg_stat_replication"
							  " WHERE application_name = %s",
							  PQescapeLiteral(source_conn, source_slot_name, strlen(source_slot_name)));
			res = debug_exec(source_conn, query->data);
			if (PQresultStatus(res) != PGRES_TUPLES_OK)
			{
				PQclear(res);
				die(_("could not check walsender for \"%s\": %s\n"),
					source_slot_name, PQerrorMessage(source_conn));
			}
			if (PQntuples(res) == 1 && !PQgetisnull(res, 0, 0))
			{
				char	   *cur_backend_start = PQgetvalue(res, 0, 0);

				/*
				 * Known limitation: without a baseline (the source did not
				 * show exactly one walsender for the slot before the ALTER)
				 * the first walsender seen counts as the new connection, even
				 * if it is the old one still going away.  The window is
				 * narrow; a join interrupted at this step is retried from
				 * scratch after --cleanup (see the documentation).
				 */
				reconnected = (baseline_backend_start == NULL ||
							   strcmp(cur_backend_start, baseline_backend_start) != 0);
			}
			PQclear(res);
		}

		if (worker_ready && reconnected)
			break;

		/*
		 * Reset the stall clock only on an actual transition to true, not on
		 * every poll where a flag is merely still true -- otherwise a
		 * worker_ready that becomes (and stays) true while reconnected never
		 * does would reset the clock forever, defeating --stall-timeout
		 * entirely.
		 */
		if ((worker_ready && !prev_worker_ready) ||
			(reconnected && !prev_reconnected))
			wait_tracker_reset_progress(&wt);
		prev_worker_ready = worker_ready;
		prev_reconnected = reconnected;

		if (wait_tracker_stalled(&wt, stall_timeout))
			die(_("clearing forwarding on \"%s\" appears stalled: the apply "
				  "worker has not reconnected without forwarding after %d "
				  "second(s) (--stall-timeout)\n"), source_sub_name, stall_timeout);

		if (wait_tracker_timed_out(&wt, max_wait))
			die(_("timed out after %d second(s) waiting for forwarding to "
				  "clear on \"%s\" (--max-wait)\n"), max_wait, source_sub_name);

		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
		print_msg(VERBOSITY_VERBOSE, ".");
	}

	pg_free(baseline_backend_start);
	destroyPQExpBuffer(query);
	PQfinish(source_conn);
	print_msg(VERBOSITY_VERBOSE, "\n");
}

/*
 * Wait for subscription_name on conn to reach status 'replicating'.
 * Used after enabling a subscription via the ordinary (non-catchup)
 * path, where there is no target LSN to poll against -- just
 * confirmation that the apply worker is up.  Progress is tracked as
 * "the status string changed" rather than an LSN, since there is
 * nothing incremental to observe; dies immediately if the subscription
 * reports 'disabled' instead.
 */
static void
wait_for_sub_replicating(PGconn *conn, const char *sub_name, int stall_timeout, int max_wait)
{
	PQExpBuffer query = createPQExpBuffer();
	WaitTracker wt;
	char	   *last_status = NULL;

	wait_tracker_init(&wt);
	print_msg(VERBOSITY_VERBOSE, _("Waiting for \"%s\" to start replicating..."), sub_name);

	for (;;)
	{
		PGresult   *res;
		char	   *status;

		printfPQExpBuffer(query, "SELECT status FROM spock.sub_show_status(%s)",
						  PQescapeLiteral(conn, sub_name, strlen(sub_name)));
		res = debug_exec(conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
		{
			PQclear(res);
			die(_("could not check subscription \"%s\" status: %s\n"),
				sub_name, PQerrorMessage(conn));
		}
		status = pg_strdup(PQgetvalue(res, 0, 0));
		PQclear(res);

		if (strcmp(status, "replicating") == 0)
		{
			pg_free(status);
			break;
		}
		if (strcmp(status, "disabled") == 0)
		{
			pg_free(status);
			die(_("subscription \"%s\" was disabled instead of starting to "
				  "replicate, likely by an unresolvable apply exception; "
				  "this is a hard join failure -- run --cleanup and retry\n"),
				sub_name);
		}

		if (!last_status || strcmp(status, last_status) != 0)
		{
			pg_free(last_status);
			last_status = status;
			wait_tracker_reset_progress(&wt);
		}
		else
			pg_free(status);

		if (wait_tracker_stalled(&wt, stall_timeout))
			die(_("\"%s\" appears stalled: status has not changed for %d "
				  "second(s) (--stall-timeout)\n"), sub_name, stall_timeout);

		if (wait_tracker_timed_out(&wt, max_wait))
			die(_("timed out after %d second(s) waiting for \"%s\" to start "
				  "replicating (--max-wait)\n"), max_wait, sub_name);

		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
		print_msg(VERBOSITY_VERBOSE, ".");
	}

	pg_free(last_status);
	destroyPQExpBuffer(query);
	print_msg(VERBOSITY_VERBOSE, "\n");
}

/*
 * Enable each peer's direct subscription, now that forwarding has been
 * cleared.  Each subscription's origin is already
 * durable and at the highest applied peer LSN (advanced in place during
 * catchup), so sub_enable() on an already-READY subscription starts the
 * apply worker directly with no INIT/sync path; the server clamps to
 * the peer slot's floor if the origin is behind it.  Enabling only
 * after forwarding is cleared is what prevents delivering the same
 * peer transaction twice (see clear_forwarding()).
 */
static void
enable_peer_subs(PGconn *n3_conn, PeerNodeInfo *peers, int num_peers,
				 int stall_timeout, int max_wait)
{
	PQExpBuffer query = createPQExpBuffer();
	int			i;

	for (i = 0; i < num_peers; i++)
	{
		PeerNodeInfo *peer = &peers[i];
		PGresult   *res;

		print_msg(VERBOSITY_NORMAL,
				  _("Enabling direct subscription to peer \"%s\"...\n"), peer->node_name);
		printfPQExpBuffer(query, "SELECT spock.sub_enable(%s)",
						  PQescapeLiteral(n3_conn, peer->sub_name, strlen(peer->sub_name)));
		res = debug_exec(n3_conn, query->data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			PQclear(res);
			die(_("could not enable subscription \"%s\" to peer \"%s\": %s\n"),
				peer->sub_name, peer->node_name, PQerrorMessage(n3_conn));
		}
		PQclear(res);

		wait_for_sub_replicating(n3_conn, peer->sub_name, stall_timeout, max_wait);
	}

	destroyPQExpBuffer(query);
}

/*
 * Create an ordinary enabled subscription named sub_name on conn,
 * pointing at provider_dsn, over replication sets repsets (already a
 * literal "{...}" array).  Used for every reverse subscription -- n3
 * as provider -- created on a peer or on the source.  synchronize_data
 * := false since the far side already has the data via the physical
 * backup and catchup: the INIT/cswp sync path this would otherwise
 * take only pauses apply workers on n3, the just-joined node, never on
 * an existing live cluster member, so skipping it does not reintroduce
 * the pause this design otherwise avoids throughout the forward
 * catchup and cutover.
 */
static void
create_subscription_on_conn(PGconn *conn, const char *sub_name,
							const char *provider_dsn, const char *repsets,
							const char *conn_label)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;

	printfPQExpBuffer(query,
					  "SELECT spock.sub_create("
					  "subscription_name := %s, provider_dsn := %s, "
					  "replication_sets := %s, "
					  "synchronize_structure := false, "
					  "synchronize_data := false)",
					  PQescapeLiteral(conn, sub_name, strlen(sub_name)),
					  PQescapeLiteral(conn, provider_dsn, strlen(provider_dsn)),
					  PQescapeLiteral(conn, repsets, strlen(repsets)));
	res = debug_exec_sensitive(conn, query->data, "spock.sub_create");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not create subscription \"%s\" on %s: %s\n"),
			sub_name, conn_label, PQerrorMessage(conn));
	}
	PQclear(res);

	destroyPQExpBuffer(query);
}

/*
 * A node -- peer or source -- in the reverse-subscription phase after
 * cutover: create a reverse subscription, wait for it, verify
 * dataflow in both directions.  The source is handled identically to
 * a peer in all three, so one list lets each function loop once
 * instead of a peer loop plus a near-identical source-only block.
 * Fields borrow from existing storage (a PeerNodeInfo entry, or the
 * source_dsn/source_node_name/state arguments); only the array itself
 * is owned by the caller.
 */
typedef struct ReverseSubTarget
{
	const char *node_name;
	const char *dsn;			/* connection string for this node */
	const char *slot_name;		/* this node's inbound slot on n3 */
	const char *sub_name;		/* n3's subscription from this node, or NULL */
	bool	   *reverse_sub_created;	/* where to persist
										 * reverse_sub_created */
} ReverseSubTarget;

/*
 * Build the list above: every peer, in discovery order, then the
 * source.  *num_targets_out is set to state->num_peers + 1.
 * source_sub_name is the source's own subscription name -- the
 * catchup subscription, still carrying source -> n3 dataflow after
 * cutover -- or NULL if unused (only verify_bidirectional_dataflow()'s
 * inbound leg watches it for 'disabled').  Caller must pg_free() the
 * returned array.
 */
static ReverseSubTarget *
build_reverse_sub_targets(BidirDbState *db, const char *source_dsn,
						  const char *source_node_name, const char *source_sub_name,
						  int *num_targets_out)
{
	int			num_targets = db->num_peers + 1;
	ReverseSubTarget *targets = pg_malloc(num_targets * sizeof(ReverseSubTarget));
	int			i;

	for (i = 0; i < db->num_peers; i++)
	{
		PeerNodeInfo *peer = &db->peers[i];

		targets[i].node_name = peer->node_name;
		targets[i].dsn = peer->dsn;
		targets[i].slot_name = peer->slot_name;
		targets[i].sub_name = peer->sub_name;
		targets[i].reverse_sub_created = &peer->reverse_sub_created;
	}

	targets[db->num_peers].node_name = source_node_name;
	targets[db->num_peers].dsn = source_dsn;
	targets[db->num_peers].slot_name = db->source_slot_name;
	targets[db->num_peers].sub_name = source_sub_name;
	targets[db->num_peers].reverse_sub_created = &db->source_reverse_sub_created;

	*num_targets_out = num_targets;
	return targets;
}

/*
 * "sub_<local_node_name>_<provider_node_name>": Spock's subscription
 * naming convention, used both for a peer's or the source's reverse
 * subscription to n3 (local = that node, provider = n3) and for n3's
 * own subscription to a peer or the source (local = n3, provider =
 * that node) -- not a free choice: cleanup_partial_state() hard-codes
 * this exact pattern when dropping a reverse subscription, so getting
 * the direction backwards would make cleanup silently no-op instead
 * of dropping it.  Caller must pg_free() the result.
 */
static char *
sub_name_for(const char *local_node_name, const char *provider_node_name)
{
	PQExpBuffer buf = createPQExpBuffer();
	char	   *name;

	printfPQExpBuffer(buf, "sub_%s_%s", local_node_name, provider_node_name);
	name = pg_strdup(buf->data);
	destroyPQExpBuffer(buf);

	return name;
}

/*
 * Create reverse subscriptions -- n3 as provider -- on every peer and
 * on the source, so replication becomes bidirectional.  reverse_sub_created
 * is persisted before each subscription is created, so a crash partway
 * through this loop cannot leave --cleanup reading a manifest that shows an
 * already-created reverse subscription as not-yet-created.
 */
static void
create_reverse_subscriptions(BidirectionalState *state, BidirDbState *db,
							 const char *subscriber_name,
							 const char *n3_dsn, const char *replication_sets,
							 const char *source_dsn, const char *source_node_name,
							 const char *dbname, const char *base_prov_connstr)
{
	PQExpBuffer repsets = createPQExpBuffer();
	ReverseSubTarget *targets;
	int			num_targets;
	int			i;

	printfPQExpBuffer(repsets, "{%s}", replication_sets);
	targets = build_reverse_sub_targets(db, source_dsn, source_node_name, NULL, &num_targets);

	for (i = 0; i < num_targets; i++)
	{
		PGconn	   *conn;
		char	   *reverse_sub_name = sub_name_for(targets[i].node_name, subscriber_name);

		print_msg(VERBOSITY_NORMAL,
				  _("Creating reverse subscription \"%s\" on \"%s\"...\n"),
				  reverse_sub_name, targets[i].node_name);

		/*
		 * Record the subscription before creating it, so a death in between
		 * leaves --cleanup knowing to drop it (sub_drop tolerates a
		 * subscription that was never created).
		 */
		*targets[i].reverse_sub_created = true;
		write_manifest(state, subscriber_name, base_prov_connstr);

		conn = connectdb(targets[i].dsn);
		create_subscription_on_conn(conn, reverse_sub_name, n3_dsn,
									repsets->data, targets[i].node_name);
		PQfinish(conn);

		maybe_test_fail_after("reverse_sub_created");
		pg_free(reverse_sub_name);
	}

	pg_free(targets);
	destroyPQExpBuffer(repsets);
}

/*
 * Wait for every reverse subscription just created to reach
 * 'replicating' -- polled on the node that owns it (a peer or the
 * source), not on n3.  Also sanity-checks n3's own inbound slot count
 * as a belt-and-suspenders cross-check: one inbound slot per peer plus
 * the source, matching the reverse subscriptions just created.
 */
static void
wait_for_reverse_subs_ready(BidirDbState *db, PGconn *n3_conn,
							const char *source_dsn, const char *source_node_name,
							const char *subscriber_name, int stall_timeout, int max_wait)
{
	ReverseSubTarget *targets;
	PGresult   *res;
	int			num_targets;
	int			slot_count;
	int			i;

	targets = build_reverse_sub_targets(db, source_dsn, source_node_name, NULL, &num_targets);

	for (i = 0; i < num_targets; i++)
	{
		PGconn	   *conn;
		char	   *reverse_sub_name = sub_name_for(targets[i].node_name, subscriber_name);

		print_msg(VERBOSITY_NORMAL,
				  _("Waiting for reverse subscription \"%s\" on \"%s\"...\n"),
				  reverse_sub_name, targets[i].node_name);
		conn = connectdb(targets[i].dsn);
		wait_for_sub_replicating(conn, reverse_sub_name, stall_timeout, max_wait);
		PQfinish(conn);
		pg_free(reverse_sub_name);
	}

	res = debug_exec(n3_conn,
					 "SELECT COUNT(*) FROM pg_replication_slots"
					 " WHERE slot_type = 'logical' AND plugin = 'spock_output'");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		PQclear(res);
		die(_("could not count inbound replication slots on n3: %s\n"),
			PQerrorMessage(n3_conn));
	}
	slot_count = atoi(PQgetvalue(res, 0, 0));
	PQclear(res);
	if (slot_count < num_targets)
		die(_("expected at least %d inbound replication slot(s) on n3 "
			  "(one per peer plus the source), found %d\n"),
			num_targets, slot_count);

	pg_free(targets);
}

/*
 * Confirm n3's marker n3_marker has reached remote_conn's own
 * subscription from n3 -- i.e. that the reverse subscription actually
 * delivers n3's changes outward, not just that sub_create() returned
 * success.  Used for both a peer and the source below.
 */
static void
verify_dataflow_from_n3(PGconn *remote_conn, const char *remote_node_name,
						const char *subscriber_name, const char *n3_marker,
						int stall_timeout, int max_wait)
{
	char	   *remote_origin_for_n3;
	char	   *remote_sub_for_n3;
	char		context_label[NAMEDATALEN * 2 + 32];

	remote_origin_for_n3 = get_origin_name_for_node(remote_conn, subscriber_name,
													remote_node_name, &remote_sub_for_n3);
	snprintf(context_label, sizeof(context_label),
			 "post-cutover dataflow (n3 -> %s)", remote_node_name);
	wait_for_origin_progress(remote_conn, remote_origin_for_n3, n3_marker,
							 remote_sub_for_n3, context_label, stall_timeout, max_wait);
	pg_free(remote_origin_for_n3);
	pg_free(remote_sub_for_n3);
}

/*
 * Confirm remote_marker, emitted on a peer or the source, has reached
 * n3 via slot_name/sub_name -- i.e. that the direct peer subscription
 * or the catchup subscription still delivers inbound changes after
 * cutover, not just that it reached 'replicating' once and then
 * stalled.
 */
static void
verify_dataflow_to_n3(PGconn *n3_conn, const char *remote_node_name,
					  const char *remote_marker, const char *slot_name,
					  const char *sub_name, int stall_timeout, int max_wait)
{
	char		context_label[NAMEDATALEN * 2 + 32];

	snprintf(context_label, sizeof(context_label),
			 "post-cutover dataflow (%s -> n3)", remote_node_name);
	wait_for_origin_progress(n3_conn, slot_name, remote_marker, sub_name,
							 context_label, stall_timeout, max_wait);
}

/*
 * Prove bidirectional dataflow actually works, not just that every
 * sub_create()/sub_enable() call so far returned success.  Reuses the
 * exact two-hop-barrier mechanism -- a fresh sync_event() marker plus
 * wait_for_origin_progress() -- in both directions, rather than any
 * new SQL surface or a canary DML row the utility would have to pick
 * a safe table for:
 *
 * n3 -> peers/source proves the reverse subscriptions actually deliver
 * n3's own changes outward; peers/source -> n3 proves the direct peer
 * subscriptions and the catchup subscription still deliver inbound
 * changes after cutover, not just that they reached 'replicating'
 * once and then stalled.
 */
static void
verify_bidirectional_dataflow(BidirDbState *db, PGconn *n3_conn,
							  const char *source_dsn, const char *source_node_name,
							  const char *source_sub_name, const char *subscriber_name,
							  int stall_timeout, int max_wait)
{
	ReverseSubTarget *targets;
	char	   *n3_marker;
	int			num_targets;
	int			i;

	targets = build_reverse_sub_targets(db, source_dsn, source_node_name,
										source_sub_name, &num_targets);

	print_msg(VERBOSITY_NORMAL,
			  _("Verifying n3's changes reach every peer and the source...\n"));
	n3_marker = get_sync_event_lsn(n3_conn, "n3");

	for (i = 0; i < num_targets; i++)
	{
		PGconn	   *conn = connectdb(targets[i].dsn);

		verify_dataflow_from_n3(conn, targets[i].node_name, subscriber_name,
								n3_marker, stall_timeout, max_wait);
		PQfinish(conn);
	}
	pg_free(n3_marker);

	print_msg(VERBOSITY_NORMAL,
			  _("Verifying every peer's and the source's changes still reach "
				"n3...\n"));
	for (i = 0; i < num_targets; i++)
	{
		PGconn	   *conn = connectdb(targets[i].dsn);
		char	   *remote_marker = get_sync_event_lsn(conn, targets[i].node_name);

		PQfinish(conn);
		verify_dataflow_to_n3(n3_conn, targets[i].node_name, remote_marker,
							  targets[i].slot_name, targets[i].sub_name,
							  stall_timeout, max_wait);
		pg_free(remote_marker);
	}

	pg_free(targets);
}

/*
 * Create remote restore point which will be used to get into synchronized
 * state through physical replay.
 */
static char *
create_restore_point(PGconn *conn, char *restore_point_name)
{
	PQExpBuffer query = createPQExpBuffer();
	PGresult   *res;
	char	   *remote_lsn = NULL;

	printfPQExpBuffer(query, "SELECT pg_create_restore_point(%s)",
					  PQescapeLiteral(conn, restore_point_name, strlen(restore_point_name)));
	res = debug_exec(conn, query->data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		die(_("Could not create restore point, status %s: %s\n"),
			PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
	}
	remote_lsn = pstrdup(PQgetvalue(res, 0, 0));

	PQclear(res);
	destroyPQExpBuffer(query);

	return remote_lsn;
}

static void
spock_subscribe(PGconn *conn, char *subscriber_name, char *subscriber_dsn,
				char *provider_dsn, char *replication_sets,
				int apply_delay, bool force_text_transfer,
				char *origin_name, char *remote_lsn)
{
	PQExpBufferData query;
	PQExpBufferData repsets;
	PGresult   *res;

	initPQExpBuffer(&query);
	printfPQExpBuffer(&query,
					  "SELECT spock.node_create(node_name := %s, dsn := %s);",
					  PQescapeLiteral(conn, subscriber_name, strlen(subscriber_name)),
					  PQescapeLiteral(conn, subscriber_dsn, strlen(subscriber_dsn)));

	res = debug_exec_sensitive(conn, query.data, "spock.node_create");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		die(_("Could not create local node, status %s: %s\n"),
			PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
	}
	PQclear(res);

	resetPQExpBuffer(&query);
	initPQExpBuffer(&repsets);

	printfPQExpBuffer(&repsets, "{%s}", replication_sets);
	printfPQExpBuffer(&query,
					  "SELECT spock.sub_create("
					  "subscription_name := %s, provider_dsn := %s, "
					  "replication_sets := %s, "
					  "apply_delay := '%d seconds'::interval, "
					  "synchronize_structure := false, "
					  "synchronize_data := false, "
					  "force_text_transfer := '%s', "
					  "enabled := false);",
					  PQescapeLiteral(conn, subscriber_name, strlen(subscriber_name)),
					  PQescapeLiteral(conn, provider_dsn, strlen(provider_dsn)),
					  PQescapeLiteral(conn, repsets.data, repsets.len),
					  apply_delay, (force_text_transfer ? "t" : "f"));

	res = debug_exec_sensitive(conn, query.data, "spock.sub_create");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		die(_("Could not create subscription, status %s: %s\n"),
			PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
	}
	PQclear(res);

	/*
	 * A disabled subscription starts with local sync status READY and a
	 * replication origin named after its slot, so no sync worker can touch
	 * the slot or the origin.  Position the origin at the physical backup's
	 * restore point before the apply worker is allowed to start.
	 */
	if (remote_lsn)
	{
		resetPQExpBuffer(&query);
		printfPQExpBuffer(&query,
						  "SELECT pg_replication_origin_advance(%s, %s)",
						  PQescapeLiteral(conn, origin_name, strlen(origin_name)),
						  PQescapeLiteral(conn, remote_lsn, strlen(remote_lsn)));
		res = debug_exec(conn, query.data);
		if (PQresultStatus(res) != PGRES_TUPLES_OK)
		{
			die(_("Could not advance replication origin \"%s\": status %s: %s\n"),
				origin_name,
				PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
		}
		PQclear(res);
	}

	maybe_test_pause_before("subscribe_enable");

	/*
	 * The provider slot has to keep the WAL from before the base backup until
	 * now.  An invalidated slot is still listed, the apply worker would fail
	 * in START_REPLICATION for ever, and the run would still end with "All
	 * done".
	 */
	if (remote_lsn)
	{
		PGconn	   *pconn = connectdb(provider_dsn);

		check_slot_usable(pconn, origin_name, "the provider");
		PQfinish(pconn);
	}

	resetPQExpBuffer(&query);
	printfPQExpBuffer(&query, "SELECT spock.sub_enable(%s);",
					  PQescapeLiteral(conn, subscriber_name, strlen(subscriber_name)));
	res = debug_exec(conn, query.data);
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		die(_("Could not enable subscription, status %s: %s\n"),
			PQresStatus(PQresultStatus(res)), PQresultErrorMessage(res));
	}
	PQclear(res);

	termPQExpBuffer(&repsets);
	termPQExpBuffer(&query);
}




/*
 * Reads the pg_control file of the existing data dir.
 */
static char *
read_sysid(const char *data_dir)
{
	ControlFileData *cf;
	bool		crc_ok;
	char	   *res = (char *) pg_malloc0(33);

	/*
	 * get_controlfile() validates the control file's CRC; a torn or corrupted
	 * control file must be rejected here rather than silently misread, since
	 * this result feeds directly into check_data_dir()'s "is this really a
	 * basebackup of the expected node" safety check.
	 */
	cf = get_controlfile(data_dir, &crc_ok);
	if (!crc_ok)
		die(_("control file of \"%s\" appears to be corrupt\n"), data_dir);

	snprintf(res, 33, UINT64_FORMAT, cf->system_identifier);
	pg_free(cf);
	return res;
}

/*
 * Assign data_dir a fresh system identifier, since a physical clone
 * otherwise keeps the source's -- risking stray WAL from one cluster
 * being mistaken for the other's, and leaving system_identifier useless
 * for proving --subscriber-dsn actually reaches this node.  Called with
 * the subscriber stopped, right after promotion and before any catalog
 * mutation.
 *
 * pg_resetwal alone does NOT do this: it only regenerates
 * system_identifier when it can't read an existing control file at all
 * (verified empirically against a valid, cleanly-shut-down cluster).
 * The identifier is overwritten directly in the control file here;
 * pg_resetwal is run afterward (run_pg_resetwal()) only to relabel the
 * existing WAL segments to match.
 *
 * Returns the new identifier as a string (caller must free()), matching
 * read_sysid()'s convention.
 */
static char *
reset_subscriber_sysid(const char *data_dir)
{
	ControlFileData *cf;
	bool		crc_ok;
	struct timeval tv;
	char	   *result = (char *) pg_malloc0(33);

	cf = get_controlfile(data_dir, &crc_ok);
	if (!crc_ok)
		die(_("control file of \"%s\" appears to be corrupt\n"), data_dir);

	/* Same formula used to assign a system identifier at initdb time. */
	gettimeofday(&tv, NULL);
	cf->system_identifier = ((uint64) tv.tv_sec) << 32;
	cf->system_identifier |= ((uint64) tv.tv_usec) << 12;
	cf->system_identifier |= getpid() & 0xFFF;

	update_controlfile(data_dir, cf, true);

	snprintf(result, 33, UINT64_FORMAT, cf->system_identifier);
	pg_free(cf);

	return result;
}

/*
 * Relabel data_dir's existing WAL segments to match the system
 * identifier reset_subscriber_sysid() just wrote to the control file
 * (see that function's comment for why both steps are needed).  Must
 * run after reset_subscriber_sysid(), with the subscriber stopped.
 */
static void
run_pg_resetwal(const char *data_dir)
{
	int			ret;
	PQExpBuffer cmd = createPQExpBuffer();
	char	   *exec_path = find_other_exec_or_die(argv0, "pg_resetwal");

	append_shell_arg(cmd, exec_path);
	appendPQExpBufferStr(cmd, " -D ");
	append_shell_arg(cmd, data_dir);

	print_msg(VERBOSITY_DEBUG, _("Running pg_resetwal: %s.\n"), cmd->data);
	ret = system(cmd->data);
	die_if_time_to_stop();

	destroyPQExpBuffer(cmd);

	if (WIFEXITED(ret) && WEXITSTATUS(ret) == 0)
		return;
	if (WIFEXITED(ret))
		die(_("pg_resetwal failed with exit status %d, cannot continue.\n"), WEXITSTATUS(ret));
	else if (WIFSIGNALED(ret))
		die(_("pg_resetwal exited with signal %d, cannot continue"), WTERMSIG(ret));
	else
		die(_("pg_resetwal exited for an unknown reason (system() returned %d)"), ret);
}



/*
 * Find the pgport and try a connection
 */
static void
wait_postmaster_connection(const char *connstr)
{
	PGPing		res;
	long		pmpid = 0;

	time_t		deadline = time(NULL) + POSTMASTER_START_WAIT_SECS;

	print_msg(VERBOSITY_VERBOSE, "Waiting for PostgreSQL to accept connections ...");

	/*
	 * First wait for Postmaster to come up.  Callers have already started it,
	 * and it writes its pid file first thing, so a postmaster that is still
	 * absent after a generous grace period has died (this is also reached
	 * when a connection was lost, and --stall-timeout and --max-wait are not
	 * checked here).
	 */
	for (;;)
	{
		if ((pmpid = get_pgpid()) != 0 &&
			postmaster_is_alive((pid_t) pmpid))
			break;

		if (time(NULL) >= deadline)
			die(_("PostgreSQL is not running: no live postmaster for \"%s\" "
				  "after %d seconds; check its log\n"),
				pid_file, POSTMASTER_START_WAIT_SECS);

		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
		print_msg(VERBOSITY_VERBOSE, ".");
	}

	/* Now wait for Postmaster to either accept connections or die. */
	for (;;)
	{
		res = PQping(connstr);
		if (res == PQPING_OK)
			break;
		else if (res == PQPING_NO_ATTEMPT)
			break;

		/*
		 * Check if the process is still alive.  This covers cases where the
		 * postmaster successfully created the pidfile but then crashed
		 * without removing it.
		 */
		if (!postmaster_is_alive((pid_t) pmpid))
			break;

		/* No response; wait */
		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
		print_msg(VERBOSITY_VERBOSE, ".");
	}

	print_msg(VERBOSITY_VERBOSE, "\n");
}


/*
 * Wait for PostgreSQL to leave recovery/standby mode.
 *
 * stall_timeout/max_wait (seconds; 0 = disabled) bound replay catchup,
 * but only once PostgreSQL first accepts connections -- they don't bound
 * server startup itself.  stall_timeout tracks pg_last_wal_replay_lsn()
 * as a progress signal and fires only when replay stalls, not on total
 * elapsed time, so a slow multi-GB catchup can still run.  max_wait is a
 * separate hard ceiling on total post-connection wait time.  The
 * unidirectional path passes 0/0 for unbounded waiting.
 */
static void
wait_primary_connection(const char *connstr, int stall_timeout, int max_wait)
{
	bool		ispri = false;
	PGconn	   *conn = NULL;
	PGresult   *res;
	time_t		start_time = time(NULL);
	time_t		last_progress_time = start_time;
	char	   *last_lsn = NULL;

	wait_postmaster_connection(connstr);

	/* both clocks start once the server accepts connections */
	start_time = time(NULL);
	last_progress_time = start_time;

	print_msg(VERBOSITY_VERBOSE, "Waiting for PostgreSQL to become primary...");

	while (!ispri)
	{
		if (!conn || PQstatus(conn) != CONNECTION_OK)
		{
			if (conn)
				PQfinish(conn);
			wait_postmaster_connection(connstr);
			conn = connectdb(connstr);
		}

		res = debug_exec(conn, "SELECT pg_is_in_recovery()");
		if (PQresultStatus(res) == PGRES_TUPLES_OK && PQntuples(res) == 1 && *PQgetvalue(res, 0, 0) == 'f')
		{
			ispri = true;
			PQclear(res);
			break;
		}
		PQclear(res);

		if (stall_timeout > 0)
		{
			PGresult   *lsn_res = debug_exec(conn, "SELECT pg_last_wal_replay_lsn()");

			if (PQresultStatus(lsn_res) == PGRES_TUPLES_OK && PQntuples(lsn_res) == 1 &&
				!PQgetisnull(lsn_res, 0, 0))
			{
				char	   *cur_lsn = PQgetvalue(lsn_res, 0, 0);

				if (!last_lsn || strcmp(cur_lsn, last_lsn) != 0)
				{
					pg_free(last_lsn);
					last_lsn = pg_strdup(cur_lsn);
					last_progress_time = time(NULL);
				}
			}
			PQclear(lsn_res);

			if ((time(NULL) - last_progress_time) >= stall_timeout)
			{
				PQfinish(conn);
				die(_("recovery appears stalled: no WAL replay progress for "
					  "%d second(s) (--stall-timeout)\n"), stall_timeout);
			}
		}

		if (max_wait > 0 && (time(NULL) - start_time) >= max_wait)
		{
			PQfinish(conn);
			die(_("timed out after %d second(s) waiting for recovery to "
				  "complete (--max-wait)\n"), max_wait);
		}

		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
		print_msg(VERBOSITY_VERBOSE, ".");
	}

	pg_free(last_lsn);
	PQfinish(conn);
	print_msg(VERBOSITY_VERBOSE, "\n");
}

/*
 * Wait for postmaster to die
 */
static void
wait_postmaster_shutdown(void)
{
	long		pid;
	int			waited = 0;
	const int	max_wait_secs = shutdown_wait_limit;

	print_msg(VERBOSITY_VERBOSE, "Waiting for PostgreSQL to shutdown ...");

	for (;;)
	{
		pid = get_pgpid();
		if (pid == 0)
			break;

		/*
		 * A hard-killed postmaster can leave its pidfile behind (it's only
		 * removed on a normal exit) -- without this check a stale pidfile
		 * hangs here forever.  Mirrors the same postmaster_is_alive() check
		 * wait_postmaster_connection() already does on the start side.
		 */
		if (!postmaster_is_alive((pid_t) pid))
			break;

		if (++waited >= max_wait_secs)
		{
			/* It is stopping already; another pg_ctl stop would only wait. */
			postmaster_still_stopping = true;
			die(_("timed out after %d second(s) waiting for PostgreSQL to "
				  "shut down; it is still stopping\n"), max_wait_secs);
		}

		pg_usleep(1000000);		/* 1 sec */
		die_if_time_to_stop();
		print_msg(VERBOSITY_NORMAL, ".");
	}

	print_msg(VERBOSITY_VERBOSE, "\n");
}


static char *
find_other_exec_or_die(const char *argv0, const char *target)
{
	int			ret;
	char	   *found_path;
	uint32		bin_version;

	found_path = pg_malloc(MAXPGPATH);

	ret = find_other_exec_version(argv0, target, &bin_version, found_path);

	if (ret < 0)
	{
		char		full_path[MAXPGPATH];

		if (find_my_exec(argv0, full_path) < 0)
			strlcpy(full_path, progname, sizeof(full_path));

		if (ret == -1)
			die(_("The program \"%s\" is needed by %s "
				  "but was not found in the\n"
				  "same directory as \"%s\".\n"
				  "Check your installation.\n"),
				target, progname, full_path);
		else
			die(_("The program \"%s\" was found by \"%s\"\n"
				  "but was not the same version as %s.\n"
				  "Check your installation.\n"),
				target, full_path, progname);
	}
	else
	{
		char		full_path[MAXPGPATH];

		if (find_my_exec(argv0, full_path) < 0)
			strlcpy(full_path, progname, sizeof(full_path));

		if (bin_version / 100 != PG_VERSION_NUM / 100)
			die(_("The program \"%s\" was found by \"%s\"\n"
				  "but was not the same version as %s.\n"
				  "Check your installation.\n"),
				target, full_path, progname);

	}

	return found_path;
}

static bool
postmaster_is_alive(pid_t pid)
{
	/*
	 * Test to see if the process is still there.  Note that we do not
	 * consider an EPERM failure to mean that the process is still there;
	 * EPERM must mean that the given PID belongs to some other userid, and
	 * considering the permissions on $PGDATA, that means it's not the
	 * postmaster we are after.
	 *
	 * Don't believe that our own PID or parent shell's PID is the postmaster,
	 * either.  (Windows hasn't got getppid(), though.)
	 */
	if (pid == getpid())
		return false;
#ifndef WIN32
	if (pid == getppid())
		return false;
#endif
	if (kill(pid, 0) == 0)
		return true;
	return false;
}

/*
 * Refuse to go on unless conn reaches the postmaster running from our own
 * data directory.  The clone starts with the source's system identifier, so
 * that cannot tell the two servers apart.  The server's data_directory must
 * be ours; the postmaster start time, which the pid file records (line 3) and
 * the server reports, is a second check.  Without this a --subscriber-dsn
 * that points at the source would have its spock catalog dropped.
 */
static void
check_connected_to_local_postmaster(PGconn *conn)
{
	FILE	   *pidf;
	char		line[256];
	long		file_start = -1;
	int			i;
	PGresult   *res;
	long		server_start;
	char	   *server_dir;

	pidf = fopen(pid_file, "r");
	if (pidf == NULL)
		die(_("could not open \"%s\" to verify --subscriber-dsn: %s\n"),
			pid_file, strerror(errno));
	for (i = 1; fgets(line, sizeof(line), pidf) != NULL && i <= 3; i++)
		if (i == 3)
			file_start = atol(line);
	fclose(pidf);

	/*
	 * floor(), not a bare ::bigint, which rounds: the pid file holds whole
	 * seconds, truncated.
	 */
	res = debug_exec(conn, "SELECT floor(extract(epoch FROM pg_postmaster_start_time()))::bigint,"
					 " current_setting('data_directory')");
	if (PQresultStatus(res) != PGRES_TUPLES_OK || PQntuples(res) != 1)
	{
		PQclear(res);
		die(_("could not verify --subscriber-dsn connects to this node: %s\n"),
			PQerrorMessage(conn));
	}
	server_start = atol(PQgetvalue(res, 0, 0));
	server_dir = pg_strdup(PQgetvalue(res, 0, 1));
	PQclear(res);

#ifndef WIN32
	{
		char		want[PATH_MAX];
		char		got[PATH_MAX];

		if (realpath(data_dir, want) == NULL || realpath(server_dir, got) == NULL ||
			strcmp(want, got) != 0)
			die(_("--subscriber-dsn does not connect to the postmaster running "
				  "from \"%s\" (it reports data directory \"%s\"); it may "
				  "route to the source or another server. Refusing to run "
				  "catalog operations against it.\n"), data_dir, server_dir);
	}
#endif
	pg_free(server_dir);

	/*
	 * The pid file's start time and the server's are taken a moment apart in
	 * postmaster startup, so they can straddle a second boundary.  A server
	 * that is not this one started at some other time altogether.
	 */
	if (file_start <= 0 || labs(server_start - file_start) > 1)
		die(_("--subscriber-dsn does not connect to the postmaster running "
			  "from \"%s\"; it may route to the source or another server. "
			  "Refusing to run catalog operations against it.\n"), data_dir);
}

static long
get_pgpid(void)
{
	FILE	   *pidf;
	long		pid;

	pidf = fopen(pid_file, "r");
	if (pidf == NULL)
	{
		return 0;
	}
	if (fscanf(pidf, "%ld", &pid) != 1)
	{
		fclose(pidf);
		return 0;
	}
	fclose(pidf);
	return pid;
}

/*
 * Copy file to data
 */
static void
CopyConfFile(char *fromfile, char *tofile, bool append)
{
	char		filename[MAXPGPATH];

	snprintf(filename, sizeof(filename), "%s/%s", data_dir, tofile);

	print_msg(VERBOSITY_DEBUG, _("Copying \"%s\" to \"%s\".\n"),
			  fromfile, filename);
	copy_file(fromfile, filename, append);
}

/*
 * Write contents of recovery.conf or postgresql.auto.conf
 */
static void
WriteRecoveryConf(PQExpBuffer contents)
{
	char		filename[MAXPGPATH];
	FILE	   *cf;

	snprintf(filename, sizeof(filename), "%s/postgresql.auto.conf", data_dir);

	cf = fopen(filename, "a");
	if (cf == NULL)
	{
		die(_("%s: could not create file \"%s\": %s\n"), progname, filename, strerror(errno));
	}

	if (fwrite(contents->data, contents->len, 1, cf) != 1)
	{
		die(_("%s: could not write to file \"%s\": %s\n"),
			progname, filename, strerror(errno));
	}

	if (fclose(cf) != 0)
		die(_("%s: could not write to file \"%s\": %s\n"),
			progname, filename, strerror(errno));

	{
		snprintf(filename, sizeof(filename), "%s/standby.signal", data_dir);
		cf = fopen(filename, "w");
		if (cf == NULL)
		{
			die(_("%s: could not create file \"%s\": %s\n"), progname, filename, strerror(errno));
		}

		if (fclose(cf) != 0)
			die(_("%s: could not write to file \"%s\": %s\n"),
				progname, filename, strerror(errno));
	}
}
