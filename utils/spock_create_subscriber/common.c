/*-------------------------------------------------------------------------
 *
 * common.c
 *		Helpers shared by spock_create_subscriber.c and manifest.c: output,
 *		connection strings, files and paths.  Nothing here depends on the
 *		state of a join.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres_fe.h"

#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <pwd.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <unistd.h>

#include "common/file_utils.h"
#include "libpq-fe.h"
#include "port.h"
#include "pqexpbuffer.h"

#include "spock_create_subscriber.h"

VerbosityLevelEnum verbosity = VERBOSITY_NORMAL;

static char *PQconninfoParamsToConnstr(const char *const *keywords, const char *const *values);
static void appendPQExpBufferConnstrValue(PQExpBuffer buf, const char *str);

/*
 * Print message to stdout and flush
 */
void
print_msg(VerbosityLevelEnum level, const char *fmt,...)
{
	if (verbosity >= level)
	{
		va_list		argptr;

		va_start(argptr, fmt);
		vfprintf(stdout, fmt, argptr);
		va_end(argptr);
		fflush(stdout);
	}
}

/*
 * PQexec() wrapper that logs the query text at VERBOSITY_DEBUG (-v -v)
 * before running it, and the resulting status/row count after -- a
 * drop-in replacement so every query this tool issues is traceable
 * without a separate print_msg() call at each site.  Callers still do
 * their own PQresultStatus()/die() handling on the result exactly as
 * with a plain PQexec() call.
 */
PGresult *
debug_exec(PGconn *conn, const char *query)
{
	PGresult   *res;

	print_msg(VERBOSITY_DEBUG, _("  > %s\n"), query);
	res = PQexec(conn, query);
	if (verbosity >= VERBOSITY_DEBUG)
	{
		if (PQresultStatus(res) == PGRES_TUPLES_OK)
			print_msg(VERBOSITY_DEBUG, _("  < %s (%d row(s))\n"),
					  PQresStatus(PQresultStatus(res)), PQntuples(res));
		else
			print_msg(VERBOSITY_DEBUG, _("  < %s\n"),
					  PQresStatus(PQresultStatus(res)));
	}

	return res;
}

/*
 * Like debug_exec(), for a statement that carries a connection string and so
 * possibly a password: the debug trace names the statement but does not show
 * it.
 */
PGresult *
debug_exec_sensitive(PGconn *conn, const char *query, const char *what)
{
	PGresult   *res;

	print_msg(VERBOSITY_DEBUG, _("  > %s (statement not shown: it contains a "
								 "connection string)\n"), what);
	res = PQexec(conn, query);
	if (verbosity >= VERBOSITY_DEBUG)
		print_msg(VERBOSITY_DEBUG, _("  < %s\n"),
				  PQresStatus(PQresultStatus(res)));
	return res;
}

/*
 * Append str to buf as one shell word, so that a path or connection string
 * reaches the child process unchanged whatever characters it holds.  (libpq
 * escaping of a connection string is not shell escaping.)
 */
void
append_shell_arg(PQExpBuffer buf, const char *str)
{
#ifndef WIN32
	const char *p;

	appendPQExpBufferChar(buf, '\'');
	for (p = str; *p; p++)
	{
		if (*p == '\'')
			appendPQExpBufferStr(buf, "'\\''");
		else
			appendPQExpBufferChar(buf, *p);
	}
	appendPQExpBufferChar(buf, '\'');
#else
	if (strchr(str, '"') != NULL)
		die(_("a path or connection string containing a double quote cannot "
			  "be passed to a child process on this platform\n"));
	appendPQExpBuffer(buf, "\"%s\"", str);
#endif
}

/*
 * Parse optarg as a base-10 integer, dying with a message naming
 * opt_name if any part of it isn't numeric or the value doesn't fit in
 * an int -- shared by every --<option> that takes a bare integer
 * argument (--apply-delay, --stall-timeout, --max-wait).  Checking
 * errno for ERANGE alone isn't enough on platforms where long is wider
 * than int (strtol() only sets it when the value overflows long
 * itself): a value like 4294967296 fits in a 64-bit long without
 * ERANGE, but silently wraps to 0 when cast to int, e.g. turning
 * --max-wait=4294967296 into an accepted, effectively-unbounded wait.
 * Range constraints beyond "fits in an int" are the caller's own
 * concern.
 */
int
parse_checked_int(const char *arg, const char *opt_name)
{
	char	   *endptr;
	long		val;

	errno = 0;
	val = strtol(arg, &endptr, 10);
	if (*endptr != '\0' || endptr == arg)
		die(_("--%s requires an integer value\n"), opt_name);
	if (errno == ERANGE || val < INT_MIN || val > INT_MAX)
		die(_("--%s value is out of range\n"), opt_name);

	return (int) val;
}

/*
 * Expand ~ in arg and verify the resulting path exists, dying with a
 * message naming file_label if it doesn't -- shared by every
 * --<option> that takes an existing config-file path
 * (--postgresql-conf, --hba-conf, --recovery-conf,
 * --postgresql-auto-conf).
 */
char *
validated_existing_path(const char *arg, const char *file_label)
{
	char	   *path = expand_tilde(pg_strdup(arg));

	if (path != NULL && !file_exists(path))
		die(_("The specified %s file does not exist."), file_label);

	return path;
}

/*
 * Ensure path ends with a newline, appending one if it doesn't.  Used
 * after copying in a user-supplied config-file fragment that gets more
 * content appended after it later (postgresql.auto.conf, where
 * primary_conninfo is appended once recovery is configured) -- without
 * this, a fragment file missing its own trailing newline would merge
 * with whatever comes after it into one malformed setting.
 */
void
ensure_trailing_newline(const char *path)
{
	int			fd;
	off_t		size;
	char		last = '\0';

	fd = open(path, O_RDWR | PG_BINARY);
	if (fd < 0)
		die(_("could not open \"%s\": %s\n"), path, strerror(errno));

	size = lseek(fd, 0, SEEK_END);
	if (size < 0)
		die(_("could not seek in \"%s\": %s\n"), path, strerror(errno));

	if (size > 0)
	{
		if (lseek(fd, -1, SEEK_CUR) < 0 || read(fd, &last, 1) != 1)
			die(_("could not read \"%s\": %s\n"), path, strerror(errno));

		if (last != '\n' && write(fd, "\n", 1) != 1)
			die(_("could not write to \"%s\": %s\n"), path, strerror(errno));
	}

	close(fd);
}

/*
 * Free space, in bytes, available to us on the filesystem holding path, which
 * may not exist yet: the nearest existing ancestor of the absolute path is
 * measured.  Returns false, after saying so, if that cannot be done.
 */
bool
free_bytes_at_path(const char *path_in, uint64 *avail)
{
	char	   *path;
	struct statvfs sv;

	if (is_absolute_path(path_in))
		path = pg_strdup(path_in);
	else
	{
		char		cwd[MAXPGPATH];

		if (getcwd(cwd, sizeof(cwd)) == NULL)
		{
			print_msg(VERBOSITY_NORMAL,
					  _("WARNING: not checking free disk space for \"%s\": "
						"could not get the current directory: %s\n"),
					  path_in, strerror(errno));
			return false;
		}
		path = psprintf("%s/%s", cwd, path_in);
	}

	while (statvfs(path, &sv) != 0)
	{
		if (errno != ENOENT || strlen(path) <= 1)
		{
			print_msg(VERBOSITY_NORMAL,
					  _("WARNING: not checking free disk space for \"%s\": "
						"could not stat \"%s\": %s\n"),
					  path_in, path, strerror(errno));
			pg_free(path);
			return false;
		}
		get_parent_directory(path);
	}
	pg_free(path);
	*avail = (uint64) sv.f_bavail * (uint64) sv.f_frsize;
	return true;
}

/*
 * Value of the last "key = value" line for key in a postgresql.conf-style
 * file, or NULL if there is none.  Handles optional '=', single quotes and
 * trailing comments; it is enough for the plain integer settings read here.
 */
char *
conf_file_last_value(const char *path, const char *key)
{
	FILE	   *f = fopen(path, "r");
	char		line[1024];
	char	   *val = NULL;
	size_t		klen = strlen(key);

	if (f == NULL)
		return NULL;
	while (fgets(line, sizeof(line), f) != NULL)
	{
		char	   *p = line;
		char	   *end;

		while (isspace((unsigned char) *p))
			p++;
		if (pg_strncasecmp(p, key, klen) != 0)
			continue;
		p += klen;
		if (!isspace((unsigned char) *p) && *p != '=')
			continue;
		while (isspace((unsigned char) *p))
			p++;
		if (*p == '=')
			p++;
		while (isspace((unsigned char) *p))
			p++;
		if (*p == '\'')
		{
			p++;
			end = strchr(p, '\'');
			if (end == NULL)
				continue;
			*end = '\0';
		}
		else
		{
			end = strchr(p, '#');
			if (end != NULL)
				*end = '\0';
			end = p + strlen(p);
			while (end > p && isspace((unsigned char) end[-1]))
				*--end = '\0';
		}
		pg_free(val);
		val = pg_strdup(p);
	}
	fclose(f);
	return val;
}

char *
get_connstr_dbname(char *connstr)
{
	PQconninfoOption *conn_opts = NULL;
	PQconninfoOption *conn_opt;
	char	   *err_msg = NULL;
	char	   *ret = NULL;

	conn_opts = PQconninfoParse(connstr, &err_msg);
	if (conn_opts == NULL)
	{
		die(_("Invalid connection string: %s\n"), err_msg);
	}

	for (conn_opt = conn_opts; conn_opt->keyword != NULL; conn_opt++)
	{
		if (strcmp(conn_opt->keyword, "dbname") == 0)
		{
			if (conn_opt->val != NULL && conn_opt->val[0] != '\0')
				ret = pstrdup(conn_opt->val);
			break;
		}
	}

	PQconninfoFree(conn_opts);

	return ret;
}

/*
 * Return connstr with secrets removed, or NULL if it cannot be parsed.
 *
 * The password is always removed and returned in *password_out (NULL if
 * none).  Other options libpq marks secret (dispchar '*', e.g. sslpassword)
 * or debug-only ('D') are removed only if drop_secrets is set; otherwise
 * *other_secret reports whether a '*' option is still present.
 */
char *
filter_connstr(const char *connstr, bool drop_secrets, char **password_out,
			   bool *other_secret)
{
	PQconninfoOption *opts = PQconninfoParse(connstr, NULL);
	PQconninfoOption *opt;
	const char **keywords;
	const char **values;
	char	   *ret;
	int			n = 0;

	*password_out = NULL;
	if (other_secret)
		*other_secret = false;
	if (opts == NULL)
		return NULL;

	for (opt = opts; opt->keyword != NULL; opt++)
		n++;
	keywords = pg_malloc0((n + 1) * sizeof(*keywords));
	values = pg_malloc0((n + 1) * sizeof(*values));

	n = 0;
	for (opt = opts; opt->keyword != NULL; opt++)
	{
		bool		secret = opt->dispchar != NULL && strchr(opt->dispchar, '*');
		bool		debug = opt->dispchar != NULL && strchr(opt->dispchar, 'D');

		if (opt->val == NULL || opt->val[0] == '\0')
			continue;
		if (strcmp(opt->keyword, "password") == 0)
		{
			*password_out = pg_strdup(opt->val);
			continue;
		}
		if (secret && other_secret)
			*other_secret = true;
		if (drop_secrets && (secret || debug))
			continue;
		keywords[n] = opt->keyword;
		values[n] = opt->val;
		n++;
	}

	ret = PQconninfoParamsToConnstr(keywords, values);
	pg_free(keywords);
	pg_free(values);
	PQconninfoFree(opts);
	return ret;
}

/*
 * connstr without secrets, for messages.  Never returns NULL.
 */
char *
redacted_connstr(const char *connstr)
{
	char	   *password;
	char	   *ret = filter_connstr(connstr, true, &password, NULL);

	pg_free(password);
	return ret ? ret : pg_strdup("(unparseable connection string)");
}

/*
 * Build connection string from individual parameter.
 *
 * dbname can be specified in connstr parameter
 */
char *
get_connstr(char *connstr, char *dbname)
{
	char	   *ret;
	int			argcount = 4;	/* dbname, host, user, port */
	int			i;
	const char **keywords;
	const char **values;
	PQconninfoOption *conn_opts = NULL;
	PQconninfoOption *conn_opt;
	char	   *err_msg = NULL;

	/*
	 * Merge the connection info inputs given in form of connection string and
	 * options
	 */
	i = 0;
	if (connstr &&
		(strncmp(connstr, "postgresql://", 13) == 0 ||
		 strncmp(connstr, "postgres://", 11) == 0 ||
		 strchr(connstr, '=') != NULL))
	{
		conn_opts = PQconninfoParse(connstr, &err_msg);
		if (conn_opts == NULL)
		{
			die(_("Invalid connection string: %s\n"), err_msg);
		}

		for (conn_opt = conn_opts; conn_opt->keyword != NULL; conn_opt++)
		{
			if (conn_opt->val != NULL && conn_opt->val[0] != '\0')
				argcount++;
		}

		keywords = pg_malloc0((argcount + 1) * sizeof(*keywords));
		values = pg_malloc0((argcount + 1) * sizeof(*values));

		for (conn_opt = conn_opts; conn_opt->keyword != NULL; conn_opt++)
		{
			/* If db* parameters were provided, we'll fill them later. */
			if (dbname && strcmp(conn_opt->keyword, "dbname") == 0)
				continue;

			if (conn_opt->val != NULL && conn_opt->val[0] != '\0')
			{
				keywords[i] = conn_opt->keyword;
				values[i] = conn_opt->val;
				i++;
			}
		}
	}
	else
	{
		keywords = pg_malloc0((argcount + 1) * sizeof(*keywords));
		values = pg_malloc0((argcount + 1) * sizeof(*values));

		/*
		 * If connstr was provided but it's not in connection string format
		 * and the dbname wasn't provided then connstr is actually dbname.
		 */
		if (connstr && !dbname)
			dbname = connstr;
	}

	if (dbname)
	{
		keywords[i] = "dbname";
		values[i] = dbname;
		i++;
	}

	ret = PQconninfoParamsToConnstr(keywords, values);

	/* Connection ok! */
	pg_free(values);
	pg_free(keywords);
	if (conn_opts)
		PQconninfoFree(conn_opts);

	return ret;
}

/*
 * Convert PQconninfoOption array into conninfo string
 */
static char *
PQconninfoParamsToConnstr(const char *const *keywords, const char *const *values)
{
	PQExpBuffer retbuf = createPQExpBuffer();
	char	   *ret;
	int			i = 0;

	for (i = 0; keywords[i] != NULL; i++)
	{
		if (i > 0)
			appendPQExpBufferChar(retbuf, ' ');
		appendPQExpBuffer(retbuf, "%s=", keywords[i]);
		appendPQExpBufferConnstrValue(retbuf, values[i]);
	}

	ret = pg_strdup(retbuf->data);
	destroyPQExpBuffer(retbuf);

	return ret;
}

/*
 * Escape connection info value
 */
static void
appendPQExpBufferConnstrValue(PQExpBuffer buf, const char *str)
{
	const char *s;
	bool		needquotes;

	/*
	 * If the string is one or more plain ASCII characters, no need to quote
	 * it.  An empty string must default to needing quotes -- an unquoted
	 * empty value doesn't parse as empty, it swallows the entire next
	 * "keyword=value" token.
	 */
	needquotes = true;
	for (s = str; *s; s++)
	{
		if (!((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z') ||
			  (*s >= '0' && *s <= '9') || *s == '_' || *s == '.'))
		{
			needquotes = true;
			break;
		}
		needquotes = false;
	}

	if (needquotes)
	{
		appendPQExpBufferChar(buf, '\'');
		while (*str)
		{
			/* ' and \ must be escaped by to \' and \\ */
			if (*str == '\'' || *str == '\\')
				appendPQExpBufferChar(buf, '\\');

			appendPQExpBufferChar(buf, *str);
			str++;
		}
		appendPQExpBufferChar(buf, '\'');
	}
	else
		appendPQExpBufferStr(buf, str);
}

bool
file_exists(const char *path)
{
	struct stat statbuf;

	if (stat(path, &statbuf) != 0)
		return false;

	return true;
}

/*
 * Replace a leading "~" or "~username" with that user's home directory,
 * in place.  Shell tilde expansion never happens for a quoted argument,
 * so a path like "~/n3.auto.conf" otherwise reaches file_exists()
 * literally and fails.  get_home_path() (port.h, already linked)
 * resolves "~"/"~/..." for the current user; getpwnam() handles
 * "~user"/"~user/...".
 */
char *
expand_tilde(char *path)
{
	char	   *slash;
	char		home[MAXPGPATH];
	char	   *result;

	if (path == NULL || path[0] != '~')
		return path;

	slash = strchr(path, '/');

	if (slash == path + 1 || path[1] == '\0')
	{
		if (!get_home_path(home))
			return path;
	}
	else
	{
		char		username[MAXPGPATH];
		struct passwd *pw;
		size_t		len = slash ? (size_t) (slash - (path + 1)) : strlen(path + 1);

		if (len >= sizeof(username))
			return path;
		memcpy(username, path + 1, len);
		username[len] = '\0';

		pw = getpwnam(username);
		if (pw == NULL)
			return path;
		strlcpy(home, pw->pw_dir, sizeof(home));
	}

	result = psprintf("%s%s", home, slash ? slash : "");
	pg_free(path);
	return result;
}

bool
is_pg_dir(const char *path)
{
	struct stat statbuf;
	char		version_file[MAXPGPATH];

	if (stat(path, &statbuf) != 0)
		return false;

	snprintf(version_file, MAXPGPATH, "%s/PG_VERSION", path);
	if (stat(version_file, &statbuf) != 0 && errno == ENOENT)
	{
		return false;
	}

	return true;
}

/*
 * Whether two paths name the same existing file.  False if either does not
 * exist.
 */
bool
same_file(const char *a, const char *b)
{
	struct stat sa;
	struct stat sb;

	if (stat(a, &sa) != 0 || stat(b, &sb) != 0)
		return false;
	return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino;
}

/*
 * copy one file
 */
void
copy_file(char *fromfile, char *tofile, bool append)
{
	char	   *buffer;
	int			srcfd;
	int			dstfd;
	int			nbytes;

#define COPY_BUF_SIZE (8 * BLCKSZ)

	buffer = pg_malloc(COPY_BUF_SIZE);

	/*
	 * Opening the destination truncates it, or in append mode makes the copy
	 * read what it appends, so refuse to copy a file onto itself first.
	 */
	if (same_file(fromfile, tofile))
		die(_("cannot copy \"%s\" onto itself"), fromfile);

	/*
	 * Open the files
	 */
	srcfd = open(fromfile, O_RDONLY | PG_BINARY, 0);
	if (srcfd < 0)
		die(_("could not open file \"%s\""), fromfile);

	dstfd = open(tofile, O_RDWR | O_CREAT | (append ? O_APPEND : O_TRUNC) | PG_BINARY,
				 S_IRUSR | S_IWUSR);
	if (dstfd < 0)
		die(_("could not create file \"%s\""), tofile);

	/*
	 * Do the data copying.
	 */
	for (;;)
	{
		nbytes = read(srcfd, buffer, COPY_BUF_SIZE);
		if (nbytes < 0)
			die(_("could not read file \"%s\""), fromfile);
		if (nbytes == 0)
			break;
		errno = 0;
		if ((int) write(dstfd, buffer, nbytes) != nbytes)
		{
			/* if write didn't set errno, assume problem is no disk space */
			if (errno == 0)
				errno = ENOSPC;
			die(_("could not write to file \"%s\""), tofile);
		}
	}

	if (close(dstfd))
		die(_("could not close file \"%s\""), tofile);

	/* we don't care about errors here */
	close(srcfd);

	pg_free(buffer);
}

/*
 * Reject --extra-basebackup-args values containing shell control
 * characters. The args are appended to a system() command string, so
 * semicolons, pipes, backticks, and similar metacharacters would allow
 * arbitrary command injection.
 */
void
validate_extra_basebackup_args(const char *args)
{
	const char *p;

	for (p = args; *p; p++)
	{
		if (*p == ';' || *p == '|' || *p == '&' || *p == '`' ||
			*p == '$' || *p == '(' || *p == ')' ||
			*p == '<' || *p == '>' || *p == '{' || *p == '}' ||
			*p == '\n' || *p == '\r')
			die(_("--extra-basebackup-args contains unsafe shell characters\n"));
	}
}

/*
 * Validates input of the replication sets and returns normalized data.
 */
char *
validate_replication_set_input(char *replication_sets)
{
	char	   *name;
	PQExpBuffer retbuf = createPQExpBuffer();
	char	   *ret;
	bool		first = true;

	if (!replication_sets)
		return NULL;

	name = strtok(replication_sets, " ,");
	while (name != NULL)
	{
		const char *cp;

		if (strlen(name) == 0)
			die(_("Replication set name \"%s\" is too short\n"), name);

		if (strlen(name) >= NAMEDATALEN)
			die(_("Replication set name \"%s\" is too long\n"), name);

		for (cp = name; *cp; cp++)
		{
			if (!((*cp >= 'a' && *cp <= 'z')
				  || (*cp >= '0' && *cp <= '9')
				  || (*cp == '_')
				  || (*cp == '-')))
			{
				die(_("Replication set name \"%s\" contains invalid character\n"),
					name);
			}
		}

		if (first)
			first = false;
		else
			appendPQExpBufferStr(retbuf, ", ");
		appendPQExpBufferStr(retbuf, name);

		name = strtok(NULL, " ,");
	}

	ret = pg_strdup(retbuf->data);
	destroyPQExpBuffer(retbuf);

	return ret;
}

char	  **
get_database_list(char *databases, int *n_databases)
{
	const char *c;
	char	  **result;
	char	   *copy;
	char	   *tok;
	char	   *next;
	int			num = 1;

	for (c = databases; *c; c++)
		if (*c == ',')
			num++;
	result = palloc0(num * sizeof(char *));

	/* work on a copy so the argument is left intact */
	copy = pstrdup(databases);
	num = 0;
	for (tok = copy;; tok = next)
	{
		next = strchr(tok, ',');
		if (next)
			*next++ = '\0';

		/* "a," or "a,,b" would otherwise leave entries unset */
		if (tok[0] == '\0')
			die(_("--databases contains an empty database name: \"%s\"\n"),
				databases);
		result[num++] = pstrdup(tok);

		if (next == NULL)
			break;
	}
	pfree(copy);
	*n_databases = num;
	return result;
}

char *
generate_restore_point_name(void)
{
	char	   *rpn = malloc(NAMEDATALEN);
	struct timeval tv;

	if (rpn == NULL)
		die(_("out of memory\n"));

	/*
	 * The name must differ between runs: recovery stops at the first restore
	 * point with a matching name, so a repeated name from a reused data
	 * directory would stop it early.  random() alone repeats across runs on
	 * platforms where it is unseeded or seeded with the same second.
	 */
	gettimeofday(&tv, NULL);
	snprintf(rpn, NAMEDATALEN, "spock_create_subscriber_%x%05x_%x_%lx",
			 (unsigned int) tv.tv_sec, (unsigned int) tv.tv_usec,
			 (unsigned int) getpid(), (unsigned long) random());
	return rpn;
}

PGconn *
connectdb(const char *connstr)
{
	PGconn	   *conn;

	/*
	 * Have TCP notice a peer that has vanished, so a poll in flight ends with
	 * a connection error instead of blocking for the kernel's default of
	 * hours.  The connection string comes last and wins, so anything the user
	 * set explicitly is kept.
	 */
	const char *keywords[] = {"keepalives", "keepalives_idle",
		"keepalives_interval", "keepalives_count", "tcp_user_timeout",
	"dbname", NULL};
	const char *values[] = {"1", "30", "10", "3", "60000", connstr, NULL};

	conn = PQconnectdbParams(keywords, values, 1);
	if (PQstatus(conn) != CONNECTION_OK)
		die(_("Connection to database failed: %s, connection string was: %s\n"),
			PQerrorMessage(conn), redacted_connstr(connstr));

	return conn;
}

/*
 * Test-only hook: abort the join right after a named Phase 3 step, if the
 * caller asked for it via SPOCK_CREATE_SUBSCRIBER_TEST_FAIL_AFTER.
 *
 * This exists so TAP tests can exercise --cleanup recovery at each of the
 * post-catchup cutover steps (coverage barrier, forwarding teardown, peer
 * sub enable, reverse subscriptions, and the final verification) without
 * relying on racy external SIGKILL timing. It has no effect unless that
 * environment variable is set, so it is inert in production use.
 */
void
maybe_test_fail_after(const char *step_name)
{
	const char *fail_after = getenv("SPOCK_CREATE_SUBSCRIBER_TEST_FAIL_AFTER");

	if (fail_after != NULL && strcmp(fail_after, step_name) == 0)
		die(_("test-injected failure after step \"%s\"\n"), step_name);
}
