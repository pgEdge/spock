/*-------------------------------------------------------------------------
 *
 * spock.c
 * 		spock initialization and common functionality
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "miscadmin.h"

#include "access/hash.h"
#include "access/htup_details.h"
#include "access/xact.h"
#include "access/xlog.h"

#include "catalog/pg_extension.h"
#include "catalog/indexing.h"
#include "catalog/namespace.h"
#include "catalog/pg_database.h"
#include "catalog/pg_type.h"

#include "commands/extension.h"

#include "executor/executor.h"

#include "mb/pg_wchar.h"

#include "nodes/nodeFuncs.h"

#include "optimizer/planner.h"

#include "parser/parse_coerce.h"

#include "replication/origin.h"
#include "replication/reorderbuffer.h"

#include "storage/ipc.h"
#include "storage/proc.h"
#include "tcop/tcopprot.h"		/* debug_query_string */

#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/syscache.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"

#include "pgstat.h"

#include "spock_apply.h"
#if PG_VERSION_NUM >= 180000
#include "spock_conflict_stat.h"
#endif
#include "spock_executor.h"
#include "spock_group.h"
#include "spock_monitor.h"
#include "spock_node.h"
#include "spock_conflict.h"
#include "spock_rmgr.h"
#include "spock_worker.h"
#include "spock_output_config.h"
#include "spock_output_plugin.h"
#include "spock_exception_handler.h"
#include "spock_readonly.h"
#include "spock_shmem.h"
#include "spock.h"

#include "spock_compat.h"

#if PG_VERSION_NUM >= 180000
PG_MODULE_MAGIC_EXT(
					.name = "spock",
					.version = SPOCK_VERSION
);
#else
PG_MODULE_MAGIC;
#endif

static const struct config_enum_entry SpockConflictResolvers[] = {
	/*
	 * Disabled until we can clearly define their desired behavior. Jan Wieck
	 * 2024-08-12
	 *
	 * {"error", SPOCK_RESOLVE_ERROR, false}, {"apply_remote",
	 * SPOCK_RESOLVE_APPLY_REMOTE, false}, {"keep_local",
	 * SPOCK_RESOLVE_KEEP_LOCAL, false}, {"first_update_wins",
	 * SPOCK_RESOLVE_FIRST_UPDATE_WINS, false},
	 */
	{"last_update_wins", SPOCK_RESOLVE_LAST_UPDATE_WINS, false},
	{NULL, 0, false}
};

static const struct config_enum_entry SpockOriginConflicts[] = {
	{"none", SPOCK_ORIGIN_NONE, false},
	{"remote_only_differs", SPOCK_ORIGIN_REMOTE_ONLY_DIFFERS, false},
	{"since_sub_creation", SPOCK_ORIGIN_DIFFERS_SINCE_SUB, false},
	{NULL, 0, false}
};

/*
 * copied fom guc.c
 *
 * PostgreSQL 19 exports server_message_level_options from utils/guc.h, so a
 * local copy would clash with the core declaration; use core's there.
 */
#if PG_VERSION_NUM < 190000
static const struct config_enum_entry server_message_level_options[] = {
	{"debug", DEBUG2, true},
	{"debug5", DEBUG5, false},
	{"debug4", DEBUG4, false},
	{"debug3", DEBUG3, false},
	{"debug2", DEBUG2, false},
	{"debug1", DEBUG1, false},
	{"info", INFO, false},
	{"notice", NOTICE, false},
	{"warning", WARNING, false},
	{"error", ERROR, false},
	{"log", LOG, false},
	{"fatal", FATAL, false},
	{"panic", PANIC, false},
	{NULL, 0, false}
};
#endif

static const struct config_enum_entry exception_behaviour_options[] = {
	{"discard", DISCARD, false},
	{"transdiscard", TRANSDISCARD, false},
	{"sub_disable", SUB_DISABLE, false},
	{NULL, 0, false}
};

static const struct config_enum_entry exception_logging_options[] = {
	{"none", LOG_NONE, false},
	{"discard", LOG_DISCARD, false},
	{"all", LOG_ALL, false},
	{NULL, 0, false}
};

static const struct config_enum_entry readonly_options[] = {
	{"off", READONLY_OFF, false},
	{"local", READONLY_LOCAL, false},
	{"user", READONLY_LOCAL, true}, /* backward-compatible alias */
	{"all", READONLY_ALL, false},
	{NULL, 0, false}
};

static const struct config_enum_entry log_verbosity_options[] = {
	{"normal", SPOCK_LOG_VERBOSITY_NORMAL, false},
	{"debug1", SPOCK_LOG_VERBOSITY_DEBUG1, false},
	{"debug2", SPOCK_LOG_VERBOSITY_DEBUG2, false},
	{NULL, 0, false}
};

static const struct config_enum_entry apply_change_logging_options[] = {
	{"none", SPOCK_APPLY_CHANGE_LOG_NONE, false},
	{"key_only", SPOCK_APPLY_CHANGE_LOG_KEY_ONLY, false},
	{"verbose", SPOCK_APPLY_CHANGE_LOG_VERBOSE, false},
	{NULL, 0, false}
};

bool		spock_synchronous_commit = false;
char	   *spock_temp_directory = "";
static char *spock_temp_directory_config;
bool		spock_ch_stats = true;
static char *spock_country_code;
bool		spock_deny_ddl = false;
bool		spock_enable_ddl_replication = false;
bool		spock_include_ddl_repset = false;
bool		spock_toast_divergence_detection = false;
int			spock_toast_divergence_max_suspects = 100000;
bool		spock_toast_divergence_stamps = true;
bool		spock_toast_divergence_repair = false;
int			spock_toast_divergence_interval = 300;
int			spock_toast_divergence_retry_interval = 1;
int			spock_toast_divergence_conn_lifetime = 300;
int			spock_toast_divergence_lock_timeout = 5000;
int			spock_toast_divergence_batch = 100;
int			spock_toast_divergence_fetch_bytes = 32 * 1024 * 1024;
bool		allow_ddl_from_functions = false;
int			restart_delay_default;
int			restart_delay_on_exception;
int			spock_replay_queue_size;
int			spock_pause_timeout = 10;	/* seconds to wait for apply workers
										 * to pause */
int			spock_sync_timeout = 0; /* seconds per sync wait; 0 = routine's
									 * own default */
int			spock_read_retry_count = 5; /* heap update/delete: retries when
										 * local tuple is missing */
bool		check_all_uc_indexes = false;
bool		non_conflicting_inserts = false;
bool		spock_enable_quiet_mode = false;
int			log_origin_change = SPOCK_ORIGIN_NONE;
int			spock_apply_idle_timeout = 300;
int			spock_log_verbosity = SPOCK_LOG_VERBOSITY_NORMAL;
int			spock_apply_change_logging = SPOCK_APPLY_CHANGE_LOG_NONE;

static emit_log_hook_type prev_emit_log_hook = NULL;

void		_PG_init(void);
PGDLLEXPORT void spock_supervisor_main(Datum main_arg);
char	   *spock_extra_connection_options;

static PGconn *spock_connect_base(const char *connstr,
								  const char *appname,
								  const char *suffix,
								  bool replication);
static char *spock_get_conninfo_option(const char *connstr,
									   const char *keyword);

/*
 * Ensure string is not longer than maxlen.
 *
 * The way we do this is we if the string is longer we return prefix from that
 * string and hash of the string which will together be exatly maxlen.
 *
 * Maxlen can't be less than 8 because hash produces uint32 which in hex form
 * can have up to 8 characters.
 */
char *
shorten_hash(const char *str, int maxlen)
{
	char	   *ret;
	int			len = strlen(str);

	Assert(maxlen >= 8);

	if (len <= maxlen)
		return pstrdup(str);

	ret = (char *) palloc(maxlen + 1);
	snprintf(ret, maxlen, "%.*s%08x", maxlen - 8,
			 str, DatumGetUInt32(hash_any((unsigned char *) str, len)));
	ret[maxlen] = '\0';

	return ret;
}

/*
 * Convert text array to list of strings.
 *
 * Note: the resulting list points to the memory of the input array.
 */
List *
textarray_to_list(ArrayType *textarray)
{
	Datum	   *elems;
	int			nelems,
				i;
	List	   *res = NIL;

	deconstruct_array(textarray,
					  TEXTOID, -1, false, 'i',
					  &elems, NULL, &nelems);

	if (nelems == 0)
		return NIL;

	for (i = 0; i < nelems; i++)
		res = lappend(res, TextDatumGetCString(elems[i]));

	return res;
}

/*
 * Deconstruct the text representation of a 1-dimensional Postgres array
 * into individual items.
 *
 * On success, returns true and sets *itemarray and *nitems to describe
 * an array of individual strings.  On parse failure, returns false;
 * *itemarray may exist or be NULL.
 *
 * NOTE: free'ing itemarray is sufficient to deallocate the working storage.
 */
bool
parsePGArray(const char *atext, char ***itemarray, int *nitems)
{
	int			inputlen;
	char	  **items;
	char	   *strings;
	int			curitem;

	/*
	 * We expect input in the form of "{item,item,item}" where any item is
	 * either raw data, or surrounded by double quotes (in which case embedded
	 * characters including backslashes and quotes are backslashed).
	 *
	 * We build the result as an array of pointers followed by the actual
	 * string data, all in one malloc block for convenience of deallocation.
	 * The worst-case storage need is not more than one pointer and one
	 * character for each input character (consider "{,,,,,,,,,,}").
	 */
	*itemarray = NULL;
	*nitems = 0;
	inputlen = strlen(atext);
	if (inputlen < 2 || atext[0] != '{' || atext[inputlen - 1] != '}')
		return false;			/* bad input */
	items = (char **) malloc(inputlen * (sizeof(char *) + sizeof(char)));
	if (items == NULL)
		return false;			/* out of memory */
	*itemarray = items;
	strings = (char *) (items + inputlen);

	atext++;					/* advance over initial '{' */
	curitem = 0;
	while (*atext != '}')
	{
		if (*atext == '\0')
			return false;		/* premature end of string */
		items[curitem] = strings;
		while (*atext != '}' && *atext != ',')
		{
			if (*atext == '\0')
				return false;	/* premature end of string */
			if (*atext != '"')
				*strings++ = *atext++;	/* copy unquoted data */
			else
			{
				/* process quoted substring */
				atext++;
				while (*atext != '"')
				{
					if (*atext == '\0')
						return false;	/* premature end of string */
					if (*atext == '\\')
					{
						atext++;
						if (*atext == '\0')
							return false;	/* premature end of string */
					}
					*strings++ = *atext++;	/* copy quoted data */
				}
				atext++;
			}
		}
		*strings++ = '\0';
		if (*atext == ',')
			atext++;
		curitem++;
	}
	if (atext[1] != '\0')
		return false;			/* bogus syntax (embedded '}') */
	*nitems = curitem;
	return true;
}

/*
 * Get oid of our queue table.
 */
inline Oid
get_spock_table_oid(const char *table)
{
	Oid			nspoid;
	Oid			reloid;

	nspoid = get_namespace_oid(EXTENSION_NAME, false);

	reloid = get_relname_relid(table, nspoid);

	if (reloid == InvalidOid)
		elog(ERROR, "cache lookup failed for relation %s.%s",
			 EXTENSION_NAME, table);

	return reloid;
}

/*
 * One more than the number of parameters we pass, to leave room for the NULL
 * terminator.  In passing, bumped from 10 when "options" was added; the array
 * was previously an exact fit, which left no margin for the next parameter.
 */
#define CONN_PARAM_ARRAY_SIZE 11

static PGconn *
spock_connect_base(const char *connstr, const char *appname,
				   const char *suffix, bool replication)
{
	int			i = 0;
	PGconn	   *conn;
	const char *keys[CONN_PARAM_ARRAY_SIZE];
	const char *vals[CONN_PARAM_ARRAY_SIZE];
	char		appname_buf[NAMEDATALEN];
	char	   *user_options;
	char	   *options_val;
	StringInfoData s;

	initStringInfo(&s);
	appendStringInfoString(&s, spock_extra_connection_options);
	appendStringInfoChar(&s, ' ');
	appendStringInfoString(&s, connstr);

	keys[i] = "dbname";
	vals[i] = connstr;
	i++;
	keys[i] = "application_name";
	if (suffix)
	{
		snprintf(appname_buf, NAMEDATALEN,
				 "%s_%s",
				 shorten_hash(appname, NAMEDATALEN - strlen(suffix) - 2),
				 suffix);
		vals[i] = appname_buf;
	}
	else
		vals[i] = appname;
	i++;
	keys[i] = "connect_timeout";
	vals[i] = "30";
	i++;
	keys[i] = "keepalives";
	vals[i] = "1";
	i++;
	keys[i] = "keepalives_idle";
	vals[i] = "10";
	i++;
	keys[i] = "keepalives_interval";
	vals[i] = "5";
	i++;
	keys[i] = "keepalives_count";
	vals[i] = "3";
	i++;
	keys[i] = "replication";
	vals[i] = replication ? "database" : NULL;
	i++;

	/*
	 * Force assorted GUC parameters to settings that ensure that the peer
	 * will output data values in a form that is unambiguous to us when the
	 * transfer happens in text mode.  (We don't touch our own settings; that
	 * would surprise user-defined code running here, such as triggers.)  ISO
	 * is the only DateStyle that always emits an unambiguous date and an
	 * explicit numeric UTC offset, which is also why TimeZone needs no
	 * forcing.
	 *
	 * Subscription sync reads spock.progress from a peer over a regular
	 * connection, so this is applied to those as well, not only to
	 * replication ones.
	 *
	 * Caution: an explicit array entry overrides any "options" carried by the
	 * expanded dbname string, so the user's must be prepended rather than
	 * replaced.  Ours win by coming last, as the backend applies -c in order.
	 */
	user_options = spock_get_conninfo_option(connstr, "options");
	options_val = psprintf("%s -c datestyle=ISO -c intervalstyle=postgres -c extra_float_digits=3",
						   (user_options == NULL) ? "" : user_options);
	if (user_options != NULL)
		pfree(user_options);

	keys[i] = "options";
	vals[i] = options_val;
	i++;

	keys[i] = NULL;
	vals[i] = NULL;

	Assert(i < CONN_PARAM_ARRAY_SIZE);

	/*
	 * We use the expand_dbname parameter to process the connection string (or
	 * URI), and pass some extra options.
	 */
	conn = PQconnectdbParams(keys, vals, /* expand_dbname = */ true);

	if (PQstatus(conn) != CONNECTION_OK)
	{
		char	   *conn_errmsg = pstrdup(PQerrorMessage(conn));

		PQfinish(conn);
		ereport(ERROR,
				(errcode(ERRCODE_CONNECTION_FAILURE),
				 errmsg("could not connect to the postgresql server%s: %s",
						replication ? " in replication mode" : "",
						conn_errmsg),
				 errdetail("dsn was: %s", s.data)));
	}

	/*
	 * Released only once nothing can read vals[] again.  libpq copied what it
	 * needed during the call above, so freeing earlier would work, but it
	 * would leave a dangling entry in vals[] across the error path -- and
	 * that path already formats connection details for the report.
	 */
	pfree(options_val);

	resetStringInfo(&s);

	return conn;
}

/*
 * spock_get_conninfo_option
 *		Return the value of a single option from a connection string, or NULL
 *		if it is absent or empty.
 *
 *		Result is palloc'd in CurrentMemoryContext.  If the option appears more
 *		than once the last occurrence wins, matching libpq's own precedence.
 *
 *		Modelled on libpqrcv_get_option_from_conninfo() in
 *		src/backend/replication/libpqwalreceiver/libpqwalreceiver.c, but
 *		deliberately does not raise an error on an unparseable string; see below.
 */
static char *
spock_get_conninfo_option(const char *connstr, const char *keyword)
{
	PQconninfoOption *opts;
	PQconninfoOption *opt;
	char	   *option = NULL;
	char	   *err = NULL;

	Assert(connstr != NULL);
	Assert(keyword != NULL);

	opts = PQconninfoParse(connstr, &err);
	if (opts == NULL)
	{
		/*
		 * Deliberately not an error.  PQconnectdbParams() takes a dbname with
		 * neither '=' nor a URI prefix literally, so a DSN of plain "mydb"
		 * connects today while PQconninfoParse() rejects it; raising an error
		 * here would break such configurations.  Report no options instead,
		 * and let PQconnectdbParams() complain if the string really is
		 * malformed.
		 *
		 * The error string is malloc'd, so we must free it explicitly.
		 */
		PQfreemem(err);
		return NULL;
	}

	for (opt = opts; opt->keyword != NULL; opt++)
	{
		if (strcmp(opt->keyword, keyword) == 0 && opt->val && opt->val[0] != '\0')
		{
			if (option != NULL)
				pfree(option);
			option = pstrdup(opt->val);
		}
	}

	PQconninfoFree(opts);

	return option;
}


/*
 * Make standard postgres connection, ERROR on failure.
 */
PGconn *
spock_connect(const char *connstring, const char *connname,
			  const char *suffix)
{
	return spock_connect_base(connstring, connname, suffix, false);
}

/*
 * Make replication connection, ERROR on failure.
 */
PGconn *
spock_connect_replica(const char *connstring, const char *connname,
					  const char *suffix)
{
	return spock_connect_base(connstring, connname, suffix, true);
}

/*
 * Make sure the extension is up to date.
 *
 * Called by db manager.
 */
void
spock_manage_extension(void)
{
	Relation	extrel;
	SysScanDesc scandesc;
	HeapTuple	tuple;
	ScanKeyData key[1];

	if (RecoveryInProgress())
		return;

	PushActiveSnapshot(GetTransactionSnapshot());

	/* make sure we're operating without other spock workers interfering */
	extrel = table_open(ExtensionRelationId, ShareUpdateExclusiveLock);

	ScanKeyInit(&key[0],
				Anum_pg_extension_extname,
				BTEqualStrategyNumber, F_NAMEEQ,
				CStringGetDatum(EXTENSION_NAME));

	scandesc = systable_beginscan(extrel, ExtensionNameIndexId, true,
								  NULL, 1, key);

	tuple = systable_getnext(scandesc);

	/* No extension, nothing to update. */
	if (HeapTupleIsValid(tuple))
	{
		Datum		datum;
		bool		isnull;
		char	   *extversion;

		/* Determine extension version. */
		datum = heap_getattr(tuple, Anum_pg_extension_extversion,
							 RelationGetDescr(extrel), &isnull);
		if (isnull)
			elog(ERROR, "extversion is null");
		extversion = text_to_cstring(DatumGetTextPP(datum));

		/* Only run the alter if the versions don't match. */
		if (strcmp(extversion, SPOCK_VERSION) != 0)
		{
			AlterExtensionStmt alter_stmt;

			alter_stmt.options = NIL;
			alter_stmt.extname = EXTENSION_NAME;
			ExecAlterExtensionStmt(&alter_stmt);

			spock_monitor_record_event(SPOCK_EVENT_EXTENSION_UPGRADED,
									   InvalidOid, InvalidXLogRecPtr,
									   "extension updated from %s to %s",
									   extversion, SPOCK_VERSION);
		}
	}

	systable_endscan(scandesc);
	table_close(extrel, NoLock);

	PopActiveSnapshot();
}

/*
 * Call IDENTIFY_SYSTEM on the connection and report its results.
 */
void
spock_identify_system(PGconn *streamConn, uint64 *sysid,
					  TimeLineID *timeline, XLogRecPtr *xlogpos,
					  Name *dbname)
{
	PGresult   *res;

	res = PQexec(streamConn, "IDENTIFY_SYSTEM");
	if (PQresultStatus(res) != PGRES_TUPLES_OK)
	{
		elog(ERROR, "could not send replication command \"%s\": %s",
			 "IDENTIFY_SYSTEM", PQerrorMessage(streamConn));
	}
	if (PQntuples(res) != 1 || PQnfields(res) < 4)
	{
		elog(ERROR, "could not identify system: got %d rows and %d fields, expected %d rows and at least %d fields\n",
			 PQntuples(res), PQnfields(res), 1, 4);
	}

	if (PQnfields(res) > 4)
	{
		elog(DEBUG2, "ignoring extra fields in IDENTIFY_SYSTEM response; expected 4, got %d",
			 PQnfields(res));
	}

	if (sysid != NULL)
	{
		const char *remote_sysid = PQgetvalue(res, 0, 0);

		if (sscanf(remote_sysid, UINT64_FORMAT, sysid) != 1)
			elog(ERROR, "could not parse remote sysid %s", remote_sysid);
	}

	if (timeline != NULL)
	{
		const char *remote_tlid = PQgetvalue(res, 0, 1);

		if (sscanf(remote_tlid, "%u", timeline) != 1)
			elog(ERROR, "could not parse remote tlid %s", remote_tlid);
	}

	if (xlogpos != NULL)
	{
		const char *remote_xlogpos = PQgetvalue(res, 0, 2);
		uint32		xlogpos_low,
					xlogpos_high;

		if (sscanf(remote_xlogpos, "%X/%X", &xlogpos_high, &xlogpos_low) != 2)
			elog(ERROR, "could not parse remote xlogpos %s", remote_xlogpos);
		*xlogpos = (((XLogRecPtr) xlogpos_high) << 32) + xlogpos_low;
	}

	if (dbname != NULL)
	{
		char	   *remote_dbname = PQgetvalue(res, 0, 3);

		snprintf(NameStr(**dbname), NAMEDATALEN, "%s", remote_dbname);
	}

	PQclear(res);
}

void
spock_start_replication(PGconn *streamConn, const char *slot_name,
						XLogRecPtr start_pos, const char *forward_origins,
						const char *replication_sets,
						const char *replicate_only_table,
						bool force_text_transfer)
{
	StringInfoData command;
	PGresult   *res;
	char	   *sqlstate;
	const char *want_binary = (force_text_transfer ? "0" : "1");

	initStringInfo(&command);
	appendStringInfo(&command, "START_REPLICATION SLOT \"%s\" LOGICAL %X/%X (",
					 slot_name,
					 (uint32) (start_pos >> 32),
					 (uint32) start_pos);

	/* Basic protocol info. */
	appendStringInfo(&command, "expected_encoding '%s'",
					 GetDatabaseEncodingName());
	appendStringInfo(&command, ", min_proto_version '%d'", SPOCK_PROTO_MIN_VERSION_NUM);
	appendStringInfo(&command, ", max_proto_version '%d'", SPOCK_PROTO_VERSION_NUM);
	appendStringInfo(&command, ", startup_params_format '1'");

	/* Binary protocol compatibility. */
	appendStringInfo(&command, ", \"binary.want_internal_basetypes\" '%s'", want_binary);
	appendStringInfo(&command, ", \"binary.want_binary_basetypes\" '%s'", want_binary);
	appendStringInfo(&command, ", \"binary.basetypes_major_version\" '%u'",
					 PG_VERSION_NUM / 100);
	appendStringInfo(&command, ", \"binary.sizeof_datum\" '%zu'",
					 sizeof(Datum));
	appendStringInfo(&command, ", \"binary.sizeof_int\" '%zu'", sizeof(int));
	appendStringInfo(&command, ", \"binary.sizeof_long\" '%zu'", sizeof(long));
	appendStringInfo(&command, ", \"binary.bigendian\" '%d'",
#ifdef WORDS_BIGENDIAN
					 true
#else
					 false
#endif
		);
	appendStringInfo(&command, ", \"binary.float4_byval\" '%d'",
					 server_float4_byval());
	appendStringInfo(&command, ", \"binary.float8_byval\" '%d'",
					 server_float8_byval());
	appendStringInfo(&command, ", \"binary.integer_datetimes\" '%d'",
#ifdef USE_INTEGER_DATETIMES
					 true
#else
					 false
#endif
		);

	/* We don't care about this anymore but spock 1.x expects this. */
	appendStringInfoString(&command,
						   ", \"hooks.setup_function\" 'spock.spock_hooks_setup'");

	if (forward_origins)
		appendStringInfo(&command, ", \"spock.forward_origins\" %s",
						 quote_literal_cstr(forward_origins));

	if (replicate_only_table)
	{
		/* Send the table name we want to the upstream */
		appendStringInfoString(&command, ", \"spock.replicate_only_table\" ");
		appendStringInfoString(&command, quote_literal_cstr(replicate_only_table));
	}

	if (replication_sets)
	{
		/* Send the replication set names we want to the upstream */
		appendStringInfoString(&command, ", \"spock.replication_set_names\" ");
		appendStringInfoString(&command, quote_literal_cstr(replication_sets));
	}

	/* general info about the downstream */
	appendStringInfo(&command, ", pg_version '%u'", PG_VERSION_NUM);
	appendStringInfo(&command, ", spock_version '%s'", SPOCK_VERSION);
	appendStringInfo(&command, ", spock_version_num '%d'", SPOCK_VERSION_NUM);

	appendStringInfoChar(&command, ')');

	res = PQexec(streamConn, command.data);
	sqlstate = PQresultErrorField(res, PG_DIAG_SQLSTATE);
	if (PQresultStatus(res) != PGRES_COPY_BOTH)
		elog(FATAL, "could not send replication command \"%s\": %s\n, sqlstate: %s",
			 command.data, PQresultErrorMessage(res), sqlstate);
	PQclear(res);

	elog(LOG, "SPOCK %s: connected", MySubscription->name);

	spock_monitor_provider_connected(slot_name, start_pos);
}

/*
 * Start the manager workers for every db which has a spock node.
 *
 * Note that we start workers that are not necessary here. We do this because
 * we need to check every individual database to check if there is spock
 * node setup and it's not possible to switch connections to different
 * databases within one background worker. The workers that won't find any
 * spock node setup will exit immediately during startup.
 * This behavior can cause issue where we consume all the allowed workers and
 * eventually error out even though the max_worker_processes is set high enough
 * to satisfy the actual needed worker count.
 *
 * Must be run inside a transaction.
 */
static void
start_manager_workers(void)
{
	Relation	rel;
	TableScanDesc scan;
	HeapTuple	tup;

	/* Run manager worker for every connectable database. */
	rel = table_open(DatabaseRelationId, AccessShareLock);
	scan = table_beginscan_catalog(rel, 0, NULL);

	while (HeapTupleIsValid(tup = heap_getnext(scan, ForwardScanDirection)))
	{
		Form_pg_database pgdatabase = (Form_pg_database) GETSTRUCT(tup);
		Oid			dboid = pgdatabase->oid;
		SpockWorker worker;
		HeapTuple	rev;
		bool		connectable = false;

		CHECK_FOR_INTERRUPTS();

		/* Can't run workers on databases which don't allow connection. */
		if (!pgdatabase->datallowconn)
			continue;

		/* Worker already attached, nothing to do. */
		LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
		if (spock_worker_running(spock_manager_find(dboid)))
		{
			LWLockRelease(SpockCtx->lock);
			continue;
		}
		LWLockRelease(SpockCtx->lock);

		/*
		 * Revalidate the dboid is still connectable.  The seq-scan tuple
		 * above can have become stale: another backend may have DROPped the
		 * database or set datconnlimit = -2 (invalid-database marker) while
		 * we walk pg_database.  Without this check the manager worker FATALs
		 * during attach with "cannot connect to invalid database" or
		 * "database <oid> does not exist", which sustains a
		 * supervisor-respawn loop under heavy tenant-DB churn (SUP-137).
		 */
		rev = SearchSysCache1(DATABASEOID, ObjectIdGetDatum(dboid));
		if (HeapTupleIsValid(rev))
		{
			Form_pg_database d = (Form_pg_database) GETSTRUCT(rev);

			connectable = d->datallowconn && d->datconnlimit != -2;
			ReleaseSysCache(rev);
		}
		if (!connectable)
			continue;

		/* No record found, try running new worker. */
		elog(DEBUG1, "registering spock manager process for database %s",
			 NameStr(pgdatabase->datname));

		memset(&worker, 0, sizeof(SpockWorker));
		worker.worker_type = SPOCK_WORKER_MANAGER;
		worker.dboid = dboid;

		spock_worker_register(&worker);
	}

	table_endscan(scan);
	table_close(rel, AccessShareLock);
}

/*
 * Drain interval and timeout for the supervisor's shutdown wait loop.
 *
 * On SIGTERM, postmaster signals all bgworkers in parallel; the supervisor
 * waits for sibling APPLY/SYNC workers to clear their PGPROC slots so the
 * SHUTDOWN forensic dump reflects each worker's last update to
 * SpockGroupHash. 100 ms × 50 = 5 s ceiling — long enough to cover normal
 * apply-side cleanup, short enough to avoid blocking postmaster shutdown
 * on a stuck worker.
 */
#define SPOCK_SHUTDOWN_DRAIN_INTERVAL_US	100000
#define SPOCK_SHUTDOWN_DRAIN_MAX_RETRIES	50

/*
 * Supervisor before_shmem_exit cleanup. Runs in the supervisor process on
 * clean shutdown, with WAL insertion still permitted.
 *
 * We poll-wait for in-flight apply/sync workers to detach so the resource.dat
 * file dump and the SPOCK_DUMP_SHUTDOWN forensic WAL records reflect each
 * worker's final SpockGroupHash state.
 */
static void
spock_supervisor_on_exit(int code, Datum arg)
{
	int			retries = SPOCK_SHUTDOWN_DRAIN_MAX_RETRIES;

	if (code != 0)
		return;

	while (retries-- > 0 && spock_any_apply_worker_running())
	{
		CHECK_FOR_INTERRUPTS();
		pg_usleep(SPOCK_SHUTDOWN_DRAIN_INTERVAL_US);
	}

	if (spock_any_apply_worker_running())
		elog(LOG, "spock supervisor: shutdown drain timed out, "
			 "SHUTDOWN forensic snapshot may be incomplete");

	spock_group_resource_dump();
	spock_rmgr_log_resource_dump(SPOCK_DUMP_SHUTDOWN, NULL);
}

/*
 * Static bgworker used for initialization and management (our main process).
 */
void
spock_supervisor_main(Datum main_arg)
{
	/* Establish signal handlers. */
	pqsignal(SIGTERM, handle_sigterm);
	BackgroundWorkerUnblockSignals();

	before_shmem_exit(spock_supervisor_on_exit, (Datum) 0);

	/*
	 * Initialize supervisor info in shared memory.  Strictly speaking we
	 * don't need a lock here, because no other process could possibly be
	 * looking at this shared struct since they're all started by the
	 * supervisor, but let's be safe.
	 */
	LWLockAcquire(SpockCtx->lock, LW_EXCLUSIVE);
	SpockCtx->supervisor = MyProc;
	SpockCtx->subscriptions_changed = true;
	LWLockRelease(SpockCtx->lock);

	/* Make it easy to identify our processes. */
	SetConfigOption("application_name", MyBgworkerEntry->bgw_name,
					PGC_USERSET, PGC_S_OVERRIDE);

	elog(LOG, "starting spock supervisor");

	VALGRIND_PRINTF("SPOCK: supervisor\n");

	/* Setup connection to pinned catalogs (we only ever read pg_database). */
	BackgroundWorkerInitializeConnection(NULL, NULL, 0);

	/* Main wait loop. */
	while (!got_SIGTERM)
	{
		int			rc;

		CHECK_FOR_INTERRUPTS();

		if (SpockCtx->subscriptions_changed)
		{
			/*
			 * No need to lock here, since we'll take account of all sub
			 * changes up to this point, even if new ones were added between
			 * the test above and flag clear. We're just being woken up.
			 */
			SpockCtx->subscriptions_changed = false;
			StartTransactionCommand();
			start_manager_workers();
			CommitTransactionCommand();
		}

		rc = WaitLatch(&MyProc->procLatch,
					   WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH,
					   180000L);

		ResetLatch(&MyProc->procLatch);

		/* emergency bailout if postmaster has died */
		if (rc & WL_POSTMASTER_DEATH)
			proc_exit(1);
	}

	VALGRIND_PRINTF("SPOCK: supervisor exit\n");
	proc_exit(0);
}

static void
spock_temp_directory_assing_hook(const char *newval, void *extra)
{
	if (strlen(newval))
	{
		spock_temp_directory = strdup(newval);
	}
	else
	{
		const char *tmpdir = getenv("TMPDIR");

		if (!tmpdir)
			tmpdir = "/tmp";

		spock_temp_directory = strdup(tmpdir);
	}

	if (spock_temp_directory == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_OUT_OF_MEMORY),
				 errmsg("out of memory")));
}

/*
 * Case insensitive substring search.
 * NOTE: No memory allocations is allowed here.
 */
char *
pg_strcasestr(const char *str, const char *substr)
{
	size_t		nlen;

	if (str == NULL)
		return NULL;

	nlen = strlen(substr);

	if (nlen == 0)
		return (char *) str;

	for (const char *p = str; *p; p++)
	{
		if (pg_strncasecmp(p, substr, nlen) == 0)
			return (char *) p;
	}
	return NULL;
}

/* Replace each following symbol with 'X' until the EOL */
static void
replace_symbols(char *strpos)
{
	if (strpos == NULL)
		return;

	while (*strpos != '\0')
	{
		*strpos = 'X';
		strpos++;
	}
}

/*
 * Replace what follows a "password" keyword in str, if any.  No memory
 * allocations are allowed here; the text is changed in place.
 */
static void
mask_password(const char *str)
{
	char	   *strpos;

	if (str == NULL)
		return;
	strpos = pg_strcasestr(str, SPOCK_PSWD_KEYWORD);
	if (strpos != NULL)
		replace_symbols(strpos + sizeof(SPOCK_PSWD_KEYWORD) - 1);
}

/*
 * Spock-specific filters on log messages.
 *
 * Remember, this function may be called in the case of severe limitations and
 * shouldn't allocate memory.
 *
 * For now, Spock must always be loaded on startup, and it guarantees that this
 * filter will be applied everywhere.
 */
static void
log_message_filter(ErrorData *edata)
{
	if (prev_emit_log_hook)
		prev_emit_log_hook(edata);

	/* Remember errors of spock workers for the monitoring views. */
	spock_monitor_report_error(edata);

	if (!edata->output_to_client && !edata->output_to_server)
		/* Previous hook already done this job. */
		return;

	if (edata->elevel == ERROR)
	{
		/*
		 * Password may bubble up in the error message, in its detail (the
		 * "dsn was:" of a failed connection), in the hint and in the query
		 * string.
		 */
		mask_password(edata->message);
		mask_password(edata->detail);
		mask_password(edata->detail_log);
		mask_password(edata->hint);
		mask_password(debug_query_string);
	}

	/*
	 * Filter messages that previously needed core patch
	 * 'pg18-020-LOG-to-DEBUG1'
	 */
	if (edata->elevel == LOG &&
		edata->sqlerrcode == ERRCODE_T_R_SERIALIZATION_FAILURE)
	{
		bool		lower_output_level = false;

		if (strstr(edata->message,
				   "tuple to be locked was already moved to another partition due to concurrent update, retrying") != NULL)
		{
			edata->elevel = DEBUG1;
			lower_output_level = true;
		}
		else if (strstr(edata->message, "concurrent delete, retrying") != NULL)
		{
			edata->elevel = DEBUG1;
			lower_output_level = true;
		}

		if (lower_output_level)
		{
			/*
			 * Reconsider the decision on exposing the message.  errstart()
			 * made it for the original elevel, which was LOG and therefore
			 * loud enough to pass both thresholds; now that the level is
			 * DEBUG1 the message must be held back wherever DEBUG1 is below
			 * the threshold.  The test is the same one is_log_level_output()
			 * applies for a non-LOG elevel: emit when elevel >= the minimum.
			 */
			if (edata->elevel < SPOCK_LOG_MIN_MESSAGES)
				edata->output_to_server = false;
			if (edata->elevel < client_min_messages)
				edata->output_to_client = false;
		}
	}
}

/*
 * Entry point for this module.
 */
void
_PG_init(void)
{
	BackgroundWorker bgw;

	if (!process_shared_preload_libraries_in_progress)
		elog(ERROR, "spock is not in shared_preload_libraries");

	DefineCustomEnumVariable("spock.conflict_resolution",
							 gettext_noop("Sets method used for conflict resolution for resolvable conflicts."),
							 NULL,
							 &spock_conflict_resolver,
							 SPOCK_RESOLVE_LAST_UPDATE_WINS,
							 SpockConflictResolvers,
							 PGC_SUSET, 0,
							 spock_conflict_resolver_check_hook,
							 NULL, NULL);

	DefineCustomEnumVariable("spock.conflict_log_level",
							 gettext_noop("Sets log level used for logging resolved conflicts."),
							 NULL,
							 &spock_conflict_log_level,
							 LOG,
							 server_message_level_options,
							 PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomEnumVariable("spock.exception_behaviour",
							 gettext_noop("Sets the behaviour on exception."),
							 NULL,
							 &exception_behaviour,
							 TRANSDISCARD,
							 exception_behaviour_options,
							 PGC_SIGHUP, 0,
							 NULL, NULL, NULL);

	DefineCustomEnumVariable("spock.exception_logging",
							 gettext_noop("Sets what is logged on exception."),
							 NULL,
							 &exception_logging,
							 LOG_ALL,
							 exception_logging_options,
							 PGC_SIGHUP, 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("spock.stats_max_entries",
							"Maximum entries for statistics",
							"Maximum number of entries that can be "
							"entered into the channel stats.",
							&spock_stats_max_entries_conf,
							-1,
							-1,
							INT_MAX,
							PGC_POSTMASTER,
							0,
							NULL,
							NULL,
							NULL);

	DefineCustomBoolVariable("spock.save_resolutions",
							 "Log conflict resolutions to spock." CATALOG_LOGTABLE " table.",
							 NULL,
							 &spock_save_resolutions,
							 false, PGC_SIGHUP,
							 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("spock.resolutions_retention_days",
							"Number of days to retain rows in spock." CATALOG_LOGTABLE " table. "
							"Rows older than this are deleted periodically by the apply worker. "
							"Set to 0 to disable automatic cleanup.",
							NULL,
							&spock_resolutions_retention_days,
							100, 0, INT_MAX,
							PGC_SIGHUP,
							0,
							NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.enable_quiet_mode",
							 "Reduce message verbosity for cleaner output",
							 "When enabled, downgrades DDL replication INFO/WARNING messages to LOG level "
							 "and suppresses dependent object reporting in DROP CASCADE operations. "
							 "Useful for regression tests and production environments where less verbose "
							 "output is desired.",
							 &spock_enable_quiet_mode,
							 false, PGC_SIGHUP,
							 0,
							 NULL, NULL, NULL);

	DefineCustomEnumVariable("spock.log_verbosity",
							 gettext_noop("Sets the verbosity of spock-specific log output."),
							 gettext_noop("Promotes spock's own debug messages to LOG so they appear in "
										  "standard server logs without changing log_min_messages globally. "
										  "'normal' (default) promotes nothing; 'debug1' promotes spock's "
										  "DEBUG1 messages; 'debug2' promotes both DEBUG1 and DEBUG2."),
							 &spock_log_verbosity,
							 SPOCK_LOG_VERBOSITY_NORMAL,
							 log_verbosity_options,
							 PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomEnumVariable("spock.apply_change_logging",
							 gettext_noop("Controls JSON logging of changes applied by the apply worker."),
							 gettext_noop("'none' (default) disables. 'key_only' logs the action, "
										  "schema-qualified relation, primary-key values, origin and "
										  "commit timestamp for each DML change in JSON. 'verbose' "
										  "additionally logs old/new row data. DDL is logged in both "
										  "'key_only' and 'verbose' modes."),
							 &spock_apply_change_logging,
							 SPOCK_APPLY_CHANGE_LOG_NONE,
							 apply_change_logging_options,
							 PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.synchronous_commit",
							 "spock specific synchronous commit value",
							 NULL,
							 &spock_synchronous_commit,
							 false, PGC_POSTMASTER,
							 0,
							 NULL, NULL, NULL);

	/* May be set only internally */
	DefineCustomBoolVariable("spock.replication_repair_mode",
							 "Switch to the repair mode",
							 NULL,
							 &spock_replication_repair_mode,
							 false, PGC_INTERNAL,
							 0,
							 NULL, NULL, NULL);

	/*
	 * We can't use the temp_tablespace safely for our dumps, because Pg's
	 * crash recovery is very careful to delete only particularly formatted
	 * files. Instead for now just allow user to specify dump storage.
	 */
	DefineCustomStringVariable("spock.temp_directory",
							   "Directory to store dumps for local restore",
							   NULL,
							   &spock_temp_directory_config,
							   "", PGC_SIGHUP,
							   0,
							   NULL,
							   spock_temp_directory_assing_hook,
							   NULL);

	DefineCustomStringVariable("spock.extra_connection_options",
							   "connection options to add to all peer node connections",
							   NULL,
							   &spock_extra_connection_options,
							   "",
							   PGC_SIGHUP,
							   0,
							   NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.channel_counters",
							 "Enable spock statistics information collection",
							 NULL,
							 &spock_ch_stats,
							 true,
							 PGC_BACKEND,
							 0,
							 NULL, NULL, NULL);

	DefineCustomStringVariable("spock.country",
							   "Sets the country code",
							   NULL,
							   &spock_country_code,
							   "??", PGC_SIGHUP,
							   0,
							   NULL,
							   NULL,
							   NULL);

	DefineCustomBoolVariable("spock.deny_all_ddl",
							 "Deny All DDL statements",
							 NULL,
							 &spock_deny_ddl,
							 false,
							 PGC_SUSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.enable_ddl_replication",
							 "Replicate All DDL statements automatically",
							 NULL,
							 &spock_enable_ddl_replication,
							 false,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.include_ddl_repset",
							 "Add tables to the replication set while doing ddl replication",
							 NULL,
							 &spock_include_ddl_repset,
							 false,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.toast_divergence_detection",
							 "Record rows whose TOAST columns may have diverged after a conflict",
							 "When an UPDATE from another node wins a conflict and carries a TOAST "
							 "column it did not change, this node keeps its own value for that "
							 "column, which may differ from the winner's.  Such rows are recorded "
							 "in spock.toast_suspect for spock.toast_divergence_verify().",
							 &spock_toast_divergence_detection,
							 false,
							 PGC_SIGHUP,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.toast_divergence_stamps",
							 "Send the version stamp of each unchanged TOAST value",
							 "With protocol 6 or later, the provider sends with each unchanged "
							 "out-of-line TOAST column the node and commit timestamp of the "
							 "transaction that wrote it, so subscribers record a suspect only "
							 "when their version differs.  Off sends plain unchanged markers.",
							 &spock_toast_divergence_stamps,
							 true,
							 PGC_SIGHUP,
							 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("spock.toast_divergence_max_suspects",
							"Stop recording suspects once spock.toast_suspect holds this many rows",
							"0 means no cap.",
							&spock_toast_divergence_max_suspects,
							100000, 0, INT_MAX,
							PGC_SIGHUP,
							0,
							NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.toast_divergence_repair",
							 "Run the background worker that verifies and repairs TOAST suspects",
							 "When on, one worker per database verifies entries in "
							 "spock.toast_suspect against the node that won and rewrites "
							 "confirmed rows with the winner's values, stamped with the "
							 "winner row's commit timestamp and not replicated.",
							 &spock_toast_divergence_repair,
							 false,
							 PGC_SIGHUP,
							 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("spock.toast_divergence_interval",
							"How long the repair worker sleeps after a pass that found less than a full batch",
							"After a full batch that settled entries, the next pass starts at once.",
							&spock_toast_divergence_interval,
							300, 1, 3600 * 1000,
							PGC_SIGHUP,
							GUC_UNIT_MS,
							NULL, NULL, NULL);

	DefineCustomIntVariable("spock.toast_divergence_retry_interval",
							"How long the repair worker sleeps after a pass that settled nothing",
							"Such a pass found only entries that must wait or that failed, for "
							"example because the winning node is down.",
							&spock_toast_divergence_retry_interval,
							1, 1, 3600,
							PGC_SIGHUP,
							GUC_UNIT_S,
							NULL, NULL, NULL);

	DefineCustomIntVariable("spock.toast_divergence_conn_lifetime",
							"How long the repair worker keeps a connection to a winning node",
							"The worker reuses one connection per winner subscription across "
							"passes and opens a fresh one once it is this old.  0 closes "
							"them at the end of every pass.",
							&spock_toast_divergence_conn_lifetime,
							300, 0, 86400,
							PGC_SIGHUP,
							GUC_UNIT_S,
							NULL, NULL, NULL);

	DefineCustomIntVariable("spock.toast_divergence_lock_timeout",
							"How long the repair worker waits for a lock",
							"The repair worker reads the table and locks the local row.  If "
							"another transaction holds a conflicting lock longer than this, "
							"the worker gives up on the entries involved and retries them on "
							"a later pass.  0 waits as long as it takes.",
							&spock_toast_divergence_lock_timeout,
							5000, 0, INT_MAX,
							PGC_SIGHUP,
							GUC_UNIT_MS,
							NULL, NULL, NULL);

	DefineCustomIntVariable("spock.toast_divergence_batch",
							"Entries the repair worker reads and settles per pass",
							NULL,
							&spock_toast_divergence_batch,
							100, 1, 100000,
							PGC_SIGHUP,
							0,
							NULL, NULL, NULL);

	DefineCustomIntVariable("spock.toast_divergence_fetch_bytes",
							"Payload byte budget for one TOAST repair fetch wave",
							"A wave ends at whichever of this or spock.toast_divergence_batch "
							"is reached first, so a batch of large-column rows does not hold "
							"batch times the column size in the worker.",
							&spock_toast_divergence_fetch_bytes,
							32 * 1024 * 1024, 64 * 1024, INT_MAX,
							PGC_SIGHUP,
							GUC_UNIT_BYTE,
							NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.allow_ddl_from_functions",
							 "Allow replication of DDL statements from within functions",
							 NULL,
							 &allow_ddl_from_functions,
							 false,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("spock.restart_delay_default",
							"Default apply-worker restart delay in ms",
							NULL,
							&restart_delay_default,
							5000,
							SPOCK_RESTART_MIN_DELAY,
							INT_MAX,
							PGC_POSTMASTER,
							GUC_UNIT_MS,
							NULL,
							NULL,
							NULL);

	DefineCustomIntVariable("spock.restart_delay_on_exception",
							"apply-worker restart delay in ms on exception",
							NULL,
							&restart_delay_on_exception,
							0,
							0,
							INT_MAX,
							PGC_POSTMASTER,
							GUC_UNIT_MS,
							NULL,
							NULL,
							NULL);

	DefineCustomIntVariable("spock.pause_timeout",
							"Timeout in seconds for pausing apply workers during slot creation",
							"Controls how long add_node waits for apply "
							"workers to reach a between-transaction pause point. Increase "
							"if add_node fails with a pause timeout under heavy load.",
							&spock_pause_timeout,
							10,
							1,
							INT_MAX / 1000,
							PGC_USERSET,
							GUC_UNIT_S,
							NULL,
							NULL,
							NULL);

	DefineCustomIntVariable("spock.sync_timeout",
							"Timeout in seconds for a single synchronisation wait",
							"Total budget for one logical wait step in the node "
							"management routines: waiting for a sync event to arrive, "
							"for a peer to catch up, or for a subscription to start "
							"replicating. Raise it on large databases, where catchup "
							"legitimately takes longer than those routines assume. "
							"Zero, the default, leaves each routine on its own built-in "
							"limit. This bounds a whole wait, not an individual probe "
							"of a remote node. The add_node waits for the initial "
							"copy and for the catch-up after it use it as the "
							"longest time without progress.",
							&spock_sync_timeout,
							0,
							0,
							INT_MAX,
							PGC_USERSET,
							GUC_UNIT_S,
							NULL,
							NULL,
							NULL);

	DefineCustomIntVariable("spock.read_retry_count",
							"Number of times the apply worker re-reads the local "
							"relation when a row targeted by a remote UPDATE or "
							"DELETE is not yet visible",
							"On each retry the apply worker waits for any "
							"concurrently-applying transaction to finish, then "
							"searches the local relation again. Set to 0 to disable "
							"retries (the row-missing path runs immediately).",
							&spock_read_retry_count,
							5,
							0,
							100,
							PGC_SIGHUP,
							0,
							NULL,
							NULL,
							NULL);

	DefineCustomIntVariable("spock.exception_replay_queue_size",
							"Maximum in-memory size for the apply replay queue",
							"When the replay queue exceeds this size, subsequent "
							"entries are spilled to a temporary file on disk. "
							"Set to 0 to disable spilling (unlimited memory).",
							&spock_replay_queue_size,
							4,
							0,
							MAX_KILOBYTES / 1024,
							PGC_SIGHUP,
							GUC_UNIT_MB,
							NULL,
							NULL,
							NULL);

	DefineCustomEnumVariable("spock.readonly",
							 gettext_noop("Controls cluster read-only mode."),
							 NULL,
							 &spock_readonly,
							 READONLY_OFF,
							 readonly_options,
							 PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.check_all_uc_indexes",
							 gettext_noop("Check all valid unique indexes for conflict resolution on INSERT when primary or replica identity index fails."),
							 NULL,
							 &check_all_uc_indexes,
							 false,
							 PGC_SIGHUP,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("spock.non_conflicting_inserts",
							 gettext_noop("Assert that an applied INSERT never collides with a local row."),
							 gettext_noop("Skips the conflict lookup and the speculative insertion "
										  "the apply worker otherwise performs for every INSERT. "
										  "A collision is then raised as a duplicate key error and "
										  "handled according to spock.exception_behaviour."),
							 &non_conflicting_inserts,
							 false,
							 PGC_POSTMASTER,
							 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("spock.output_delay",
							"For testing conflicts, delay in output plugin in ms",
							"For testing conflicts, delay in output plugin in milliseconds",
							&spock_output_delay,
							0,
							0,
							60000,
							PGC_SIGHUP,
							GUC_UNIT_MS,
							NULL,
							NULL,
							NULL);

	DefineCustomEnumVariable("spock.log_origin_change",
							 gettext_noop("If set, log when the origin of a tuple changes."),
							 NULL,
							 &log_origin_change,
							 SPOCK_ORIGIN_NONE,
							 SpockOriginConflicts,
							 PGC_SUSET, 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("spock.apply_idle_timeout",
							"Maximum idle time in seconds before apply worker reconnects",
							"Safety net for detecting a hung walsender that keeps the "
							"TCP connection alive but stops sending data. The timer "
							"resets on any received message. Set to 0 to disable and "
							"rely solely on TCP keepalive for liveness detection.",
							&spock_apply_idle_timeout,
							300,
							0,
							INT_MAX,
							PGC_SIGHUP,
							GUC_UNIT_S,
							NULL,
							NULL,
							NULL);

	/*
	 * Spock resource manager.
	 *
	 * This must happen even under binary upgrade, and therefore before the
	 * IsBinaryUpgrade early return below. From PG17 on, pg_upgrade proves
	 * every logical slot is drained by calling
	 * binary_upgrade_logical_slot_has_caught_up(), which decodes the WAL from
	 * the slot's confirmed_flush to the end of WAL. Logical decoding looks up
	 * the resource manager of every record it walks past -- whether or not
	 * that rmgr has a decode callback -- so an unregistered SPOCK_RMGR_ID
	 * makes GetRmgr() raise "resource manager with ID 144 not registered" and
	 * pg_upgrade fails at the consistency-check stage.
	 *
	 * RegisterCustomRmgr() only installs redo/desc/identify callbacks; it
	 * starts no worker and touches no shared state, so it does not
	 * reintroduce any of the activity the early return exists to prevent.
	 */
	spock_rmgr_init();

	if (IsBinaryUpgrade)
		return;

	/* GUCs of the monitoring subsystem */
	spock_monitor_init();

	/* Init shared memory for all subsystems needed it */
	spock_shmem_init();

	/* Init executor module */
	spock_executor_init();

	/* Run the supervisor. */
	memset(&bgw, 0, sizeof(bgw));
	bgw.bgw_flags = BGWORKER_SHMEM_ACCESS |
		BGWORKER_BACKEND_DATABASE_CONNECTION;
	bgw.bgw_start_time = BgWorkerStart_RecoveryFinished;
	snprintf(bgw.bgw_library_name, BGW_MAXLEN, "%s",
			 EXTENSION_NAME);
	snprintf(bgw.bgw_function_name, BGW_MAXLEN,
			 "spock_supervisor_main");
	snprintf(bgw.bgw_name, BGW_MAXLEN,
			 "spock supervisor");
	bgw.bgw_restart_time = 5;

	RegisterBackgroundWorker(&bgw);

	spock_init_failover_slot();

	/* General-purpose message filter */
	prev_emit_log_hook = emit_log_hook;
	emit_log_hook = log_message_filter;

#if PG_VERSION_NUM >= 180000
	/* Spock replication conflict statistics */
	spock_stat_register_conflict_stat();
#endif
}
