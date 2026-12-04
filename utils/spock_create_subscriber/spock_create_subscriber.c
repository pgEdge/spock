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
#include "common/logging.h"
#include "mb/pg_wchar.h"
#include "port.h"

#include "spock_create_subscriber.h"

#include "spock_fe.h"

#define MAX_APPLY_DELAY 86400

typedef struct RemoteInfo
{
	Oid			nodeid;
	char	   *node_name;
	char	   *sysid;
	char	   *dbname;
	char	   *replication_sets;
	TimeLineID	timeline_id;	/* current TLI, for detecting a data_dir left
								 * over from an already-promoted earlier
								 * attempt (see check_data_dir()) */
} RemoteInfo;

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
	bool		stop;
	bool		drop_slot_if_exists;
	char	   *extra_basebackup_args;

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
 * Provider slots created by this run that no subscription uses yet.  die()
 * drops them.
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
static void check_subscriber_config(const char *data_dir);
static void initialize_data_dir(char *data_dir, char *connstr,
								char *postgresql_conf, char *postgresql_auto_conf,
								char *pg_hba_conf, char *extra_basebackup_args);
static bool check_data_dir(char *data_dir, RemoteInfo *remoteinfo);
static void check_reused_data_dir_is_safe(const char *data_dir, RemoteInfo *remoteinfo);

static char *read_sysid(const char *data_dir);



static void reset_catchup_recovery_settings(const char *connstr);
static char *find_other_exec_or_die(const char *argv0, const char *target);
static bool postmaster_is_alive(pid_t pid);
static long get_pgpid(void);
static void check_connected_to_local_postmaster(PGconn *conn);

static void maybe_test_pause_before(const char *step_name);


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

/* How long to wait for a started postmaster to show up in its pid file. */
#define POSTMASTER_START_WAIT_SECS	60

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
 * Phase 1: parse command-line options into ctx, then validate them.
 * Handles --help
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
		{"postgresql-auto-conf", required_argument, NULL, 17},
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
			case 17:
				ctx->postgresql_auto_conf = validated_existing_path(optarg, "postgresql.auto.conf");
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
	else if (ctx->subscriber_name == NULL)
	{
		fprintf(stderr, _("No subscriber name specified\n"));
		fprintf(stderr, _("Try \"%s --help\" for more information.\n"), progname);
		exit(1);
	}

	if (!ctx->base_prov_connstr || !strlen(ctx->base_prov_connstr))
		die(_("Provider connection string must be specified.\n"));
	if (!ctx->base_sub_connstr || !strlen(ctx->base_sub_connstr))
		die(_("Subscriber connection string must be specified.\n"));

	if (ctx->apply_delay < 0)
		die(_("Apply delay cannot be negative.\n"));

	if (ctx->apply_delay > MAX_APPLY_DELAY)
		die(_("Apply delay cannot be more than %d.\n"), MAX_APPLY_DELAY);

	if (!ctx->replication_sets || !strlen(ctx->replication_sets))
		ctx->replication_sets = "default,default_insert_only,ddl_sql";
}

/*
 * Phase 3: resolve --databases/--provider-dsn into ctx->database_list.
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

		ctx->sub_connstr = get_connstr(ctx->base_sub_connstr, db);
		if (!ctx->sub_connstr || !strlen(ctx->sub_connstr))
			die(_("Subscriber connection string is not valid.\n"));
	}
}

/*
 * Phase 5: create the postgres startup log file, then, for each
 * resolved database, connect to the provider and create a replication
 * slot.  Sets ctx->remote_info (the last database processed) and
 * ctx->slot_names.
 */
static void
create_replication_slots(SubscriberCreateContext *ctx)
{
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
		 * The clone is a physical copy, so it carries the provider's native
		 * subscriptions too; once promoted they would compete with the
		 * provider for its upstream slots.  pg_subscription is shared, so one
		 * check covers the instance.
		 */
		if (dbnum == 0)
			check_no_native_subscriptions(provider_conn);

		/* only need to do this piece once */

		if (dbnum == 0)
		{
			ctx->use_existing_data_dir = check_data_dir(data_dir, ctx->remote_info);

			if (ctx->use_existing_data_dir)
				check_reused_data_dir_is_safe(data_dir, ctx->remote_info);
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
															 0);
		register_pending_slot(ctx->prov_connstr, ctx->slot_names[dbnum]);
		PQfinish(provider_conn);
		provider_conn = NULL;
	}
}

/*
 * Phase 6: take (or reuse) the physical base backup into data_dir.
 */
static void
take_base_backup(SubscriberCreateContext *ctx)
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
	check_subscriber_config(data_dir);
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

	wait_primary_connection(ctx->sub_connstr, 0, 0);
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
 * the provider, clearing each database's spock configuration.  Ends by
 * stopping postgres so it can be restarted with spock loaded.
 */
static void
strip_subscriber_catalog(SubscriberCreateContext *ctx)
{
	int			pg_ctl_ret;
	int			dbnum;

	/*
	 * Clean any per-node data that were copied by pg_basebackup.
	 */
	print_msg(VERBOSITY_VERBOSE,
			  _("Removing old spock configuration ...\n"));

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
 * Phase 9: restart postgres with spock loaded, then bring the node
 * live: for each database, the extension, the origin and the subscription.
 */
static void
restart_with_spock_and_activate(SubscriberCreateContext *ctx)
{
	int			pg_ctl_ret;
	int			dbnum;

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
	wait_postmaster_connection(ctx->base_sub_connstr);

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
		 * Add the node to the cluster.  The subscription's replication origin
		 * is positioned at the point we already caught up to using physical
		 * replication.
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

	resolve_database_targets(&ctx);
	validate_connection_strings(&ctx);
	create_replication_slots(&ctx);
	take_base_backup(&ctx);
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
	printf(_("%s create new spock subscriber from basebackup of provider.\n\n"), progname);
	printf(_("Usage:\n"));
	printf(_("  %s [OPTION]...\n"), progname);
	printf(_("\nGeneral options:\n"));
	printf(_("  -D, --pgdata=DIRECTORY      data directory to be used for new node,\n"));
	printf(_("                              can be either empty/non-existing directory,\n"));
	printf(_("                              or directory populated using\n"));
	printf(_("                              pg_basebackup -X stream command\n"));
	printf(_("  --databases                 optional list of databases to replicate\n"));
	printf(_("  -n, --subscriber-name=NAME  name of the newly created subscriber\n"));
	printf(_("  --subscriber-dsn=CONNSTR    connection string to the newly created subscriber\n"));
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
check_subscriber_config(const char *data_dir)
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
check_reused_data_dir_is_safe(const char *data_dir, RemoteInfo *remoteinfo)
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
			_("remove the data directory"));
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
