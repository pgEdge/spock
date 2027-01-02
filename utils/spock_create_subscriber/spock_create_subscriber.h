/*-------------------------------------------------------------------------
 *
 * spock_create_subscriber.h
 *		Types and functions shared by spock_create_subscriber.c, common.c
 *		and manifest.c.
 *
 * Include after postgres_fe.h.
 *
 *-------------------------------------------------------------------------
 */
#ifndef SPOCK_CREATE_SUBSCRIBER_H
#define SPOCK_CREATE_SUBSCRIBER_H

#include "access/xlogdefs.h"
#include "libpq-fe.h"
#include "pqexpbuffer.h"

#if !defined(pg_attribute_printf)
#define pg_attribute_printf(f,a)
#endif

/* Name of the join manifest inside the data directory. */
#define BIDIR_MANIFEST_NAME		"spock_bidirectional_manifest.json"

typedef struct PeerNodeInfo
{
	char	   *node_name;
	char	   *dsn;
	char	   *slot_name;		/* from spock.spock_gen_slot_name() */
	char	   *sub_name;		/* "sub_<subscriber>_<peer>" */
	bool		reverse_sub_created;

	/*
	 * slot_creation_lsn doubles as the "peer slot created" flag: a non-empty
	 * value means the slot exists, so no separate boolean is kept.  It is
	 * persisted to the manifest for --cleanup; peer_marker_lsn below it is
	 * in-memory only -- it doesn't gate a --cleanup decision, and cutover has
	 * no cross-invocation resume in v1 (see check_reused_data_dir_is_safe()).
	 */
	char	   *slot_creation_lsn;	/* peer's replication slot creation LSN */
	char	   *peer_marker_lsn;	/* this peer's marker once seen on the
									 * source */
} PeerNodeInfo;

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
 * Replication-set / table-membership / sequence state captured from the
 * source's catalog before DROP EXTENSION spock removes it.  Utility-side
 * memory only; never written to the manifest.
 */
typedef struct RepsetCapture
{
	char	   *set_name;
	bool		replicate_insert;
	bool		replicate_update;
	bool		replicate_delete;
	bool		replicate_truncate;
} RepsetCapture;

typedef struct RepsetTableCapture
{
	char	   *set_name;
	char	   *qualified_table;	/* rts.set_reloid::regclass */
	char	   *columns;		/* rts.set_att_list, NULL if all columns */
	char	   *row_filter;		/* pg_get_expr(...), NULL if none */
} RepsetTableCapture;

typedef struct SequenceCapture
{
	char	   *set_name;
	char	   *qualified_seq;
	int64		last_value;
	bool		is_called;
} SequenceCapture;

typedef struct CatalogCapture
{
	RepsetCapture *repsets;
	int			num_repsets;
	RepsetTableCapture *tables;
	int			num_tables;
	SequenceCapture *sequences;
	int			num_sequences;
} CatalogCapture;

/*
 * How far the join of one database has got; recorded in the manifest so a
 * later version can resume the databases that did not finish.
 */
typedef enum BidirStage
{
	BIDIR_STAGE_NONE = 0,
	BIDIR_STAGE_SLOT_CREATED,	/* source slot exists */
	BIDIR_STAGE_CATCHUP_DONE,	/* caught up to the restore point */
	BIDIR_STAGE_PEERS_ENABLED,	/* peer subscriptions enabled */
	BIDIR_STAGE_REVERSE_DONE,	/* reverse subscriptions replicating */
	BIDIR_STAGE_VERIFIED		/* data flow verified both ways */
} BidirStage;

/* Join state that belongs to one database. */
typedef struct BidirDbState
{
	char	   *dbname;
	int			num_peers;
	PeerNodeInfo *peers;
	char	   *source_slot_name;
	char	   *node_dsn;		/* DSN registered via spock.node_create(); the
								 * address peers use to connect back to this
								 * node.  Derived from --subscriber-dsn. */
	bool		source_reverse_sub_created; /* sub_<source>_<n3> created on
											 * the source -- must be
											 * persisted, unlike the peer
											 * progress bits, since it is the
											 * only way --cleanup knows to
											 * drop this specific subscription
											 * on a node that also has other,
											 * unrelated, legitimate
											 * subscriptions */
	BidirStage	stage;

	/* Found by bidir_preflight() and used by the later phases. */
	RemoteInfo *remote_info;
	char	   *replication_sets;
	CatalogCapture capture;		/* taken before the catalog strip */
} BidirDbState;

/* Join state that is shared by every database. */
typedef struct BidirectionalState
{
	bool		enabled;
	int			stall_timeout;	/* default 1800s */
	int			max_wait;		/* default 0 = unbounded */
	char	   *source_restore_lsn; /* recovery target LSN; consumed by the
									 * disabled-first catchup sub_create.
									 * Written to the manifest as a diagnostic
									 * record of what was used, but never read
									 * back on a --cleanup reload -- nothing
									 * needs it restored into memory there */
	char	   *node_sysid;		/* n3's system_identifier; lets --cleanup
								 * confirm node_dsn still reaches this node
								 * before dropping subscriptions there. */
	char	   *exception_behaviour_orig;	/* spock.exception_behaviour of
											 * the new node before the join
											 * set it to sub_disable; NULL
											 * when nothing was changed.
											 * Persisted: --cleanup puts it
											 * back if the join died before it
											 * did. */
	bool		exception_behaviour_orig_in_auto_conf;	/* it came from
														 * postgresql.auto.conf
														 * (restore with SET,
														 * not RESET) */
	bool		join_complete;	/* manifest status "complete": the join
								 * finished and the node is a live cluster
								 * member */
	bool		cleanup_mode;
	char	   *manifest_path;
	int			num_dbs;
	BidirDbState *dbs;
} BidirectionalState;

/* spock_create_subscriber.c */
extern void die(const char *fmt,...)
			pg_attribute_printf(1, 2);
extern void die_if_time_to_stop(void);
extern bool replication_slot_exists(PGconn *conn, const char *slot_name);

typedef enum
{
	VERBOSITY_NORMAL,
	VERBOSITY_VERBOSE,
	VERBOSITY_DEBUG
} VerbosityLevelEnum;

/* A replication set and its fingerprint, see compute_repset_fingerprints(). */
typedef struct RepsetFingerprintEntry
{
	char	   *set_name;
	char	   *fingerprint;
} RepsetFingerprintEntry;

/* common.c */
extern VerbosityLevelEnum verbosity;

extern void print_msg(VerbosityLevelEnum level, const char *fmt,...)
			pg_attribute_printf(2, 3);
extern PGresult *debug_exec(PGconn *conn, const char *query);
extern PGresult *debug_exec_sensitive(PGconn *conn, const char *query, const char *what);
extern void append_shell_arg(PQExpBuffer buf, const char *str);
extern int	parse_checked_int(const char *arg, const char *opt_name);
extern char *validated_existing_path(const char *arg, const char *file_label);
extern void ensure_trailing_newline(const char *path);
extern bool free_bytes_at_path(const char *path_in, uint64 *avail);
extern char *conf_file_last_value(const char *path, const char *key);
extern char *get_connstr_dbname(char *connstr);
extern char *filter_connstr(const char *connstr, bool drop_secrets, char **password_out, bool *other_secret);
extern char *redacted_connstr(const char *connstr);
extern bool file_exists(const char *path);
extern char *expand_tilde(char *path);
extern bool is_pg_dir(const char *path);
extern bool same_file(const char *a, const char *b);
extern void copy_file(char *fromfile, char *tofile, bool append);
extern char *get_connstr(char *connstr, char *dbname);
extern void validate_extra_basebackup_args(const char *args);
extern char *validate_replication_set_input(char *replication_sets);
extern char **get_database_list(char *databases, int *n_databases);
extern char *generate_restore_point_name(void);
extern PGconn *connectdb(const char *connstr);
extern void maybe_test_fail_after(const char *step_name);

/* manifest.c */
extern void write_manifest(BidirectionalState *state, const char *subscriber_name,
						   const char *source_dsn);
extern bool read_manifest(const char *manifest_path, BidirectionalState *state,
						  char **subscriber_name_out, char **source_dsn_out);
extern const char *bidir_stage_name(BidirStage stage);
extern void discard_inherited_manifest(const char *dir);
extern void refuse_leftover_join_records(const char *manifest_path,
										 const char *pending_path);

/* preflight.c */
extern void compute_repset_fingerprints(PGconn *conn, Oid node_id, const char *selected_filter, RepsetFingerprintEntry **out, int *nout);
extern void free_repset_fingerprints(RepsetFingerprintEntry *entries, int n);
extern char *get_source_mesh_replication_sets(PGconn *conn);
extern char *build_selected_set_name_filter(PGconn *conn);
extern void check_mesh_edges(PGconn *conn, const char *this_node_name, char **all_names, int total_nodes);
extern void check_node_superuser(PGconn *conn, const char *node_label);
extern void check_peer_identity(PGconn *peer_conn, const char *expected_name);
extern void check_node_ready_for_join(PGconn *conn, const char *node_label, int slots_needed, int senders_needed, int workers_needed, const char *subscriber_name, const char *reverse_sub_name, const char *peer_slot_name);
extern void check_no_native_subscriptions(PGconn *conn);
extern void check_subscriber_dsn_unused(const char *sub_connstr);
extern void check_spock_databases_listed(PGconn *conn,
										 const char *base_prov_connstr,
										 char **listed, int num_listed);
extern void check_spock_version_at_least_6(PGconn *conn, const char *node_label);
extern void wait_for_outbound_drain(PGconn *conn, char **ignore_slots, int num_ignore);

#endif							/* SPOCK_CREATE_SUBSCRIBER_H */
