/*-------------------------------------------------------------------------
 *
 * spock_create_subscriber.h
 *		Functions shared by spock_create_subscriber.c and common.c.
 *
 * Include after postgres_fe.h.
 *
 *-------------------------------------------------------------------------
 */
#ifndef SPOCK_CREATE_SUBSCRIBER_H
#define SPOCK_CREATE_SUBSCRIBER_H

#include "libpq-fe.h"
#include "pqexpbuffer.h"

#if !defined(pg_attribute_printf)
#define pg_attribute_printf(f,a)
#endif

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

/* preflight.c */
extern void check_no_native_subscriptions(PGconn *conn);

#endif							/* SPOCK_CREATE_SUBSCRIBER_H */
