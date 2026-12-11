/*-------------------------------------------------------------------------
 *
 * manifest.c
 *		The bidirectional join's state manifest: what spock_create_subscriber
 *		wrote to the other nodes, kept on disk so --cleanup can remove it.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres_fe.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include "common/file_utils.h"
#include "common/jsonapi.h"
#include "mb/pg_wchar.h"
#include "pqexpbuffer.h"

#include "spock_create_subscriber.h"

static const char *const bidir_stage_names[] = {
	"none", "slot_created", "catchup_done", "peers_enabled",
	"reverse_done", "verified"
};

/* The name a stage goes by in the manifest and in messages. */
const char *
bidir_stage_name(BidirStage stage)
{
	return bidir_stage_names[stage];
}

/*
 * Append str to buf with JSON string escaping applied, without the
 * surrounding quotes (the caller supplies those).  Control characters
 * below 0x20 are emitted as \uXXXX.  jsonapi.h provides a JSON parser but
 * no encoder, so this is a small local encoder in the same style as
 * src/bin/pg_combinebackup/write_manifest.c.
 */
static void
append_json_string(PQExpBuffer buf, const char *str)
{
	const char *p;

	for (p = str; *p; p++)
	{
		switch (*p)
		{
			case '\b':
				appendPQExpBufferStr(buf, "\\b");
				break;
			case '\f':
				appendPQExpBufferStr(buf, "\\f");
				break;
			case '\n':
				appendPQExpBufferStr(buf, "\\n");
				break;
			case '\r':
				appendPQExpBufferStr(buf, "\\r");
				break;
			case '\t':
				appendPQExpBufferStr(buf, "\\t");
				break;
			case '"':
				appendPQExpBufferStr(buf, "\\\"");
				break;
			case '\\':
				appendPQExpBufferStr(buf, "\\\\");
				break;
			default:
				if ((unsigned char) *p < 0x20)
					appendPQExpBuffer(buf, "\\u%04x", (unsigned char) *p);
				else
					appendPQExpBufferChar(buf, *p);
				break;
		}
	}
}

/*
 * Manifest field names, shared between serialize_manifest() and the
 * manifest_* parser callbacks below, so a typo in one becomes a
 * compile error instead of a silent read/write mismatch.
 */
#define MF_VERSION						"version"
#define MF_STATUS						"status"
#define MF_STATUS_IN_PROGRESS			"in_progress"
#define MF_STATUS_COMPLETE				"complete"
#define MF_VERSION_CURRENT				3
#define MF_SUBSCRIBER_NAME				"subscriber_name"
#define MF_DBNAME						"dbname"
#define MF_SOURCE_DSN					"source_dsn"
#define MF_SOURCE_SLOT_NAME				"source_slot_name"
#define MF_SOURCE_RESTORE_LSN			"source_restore_lsn"
#define MF_NODE_DSN						"node_dsn"
#define MF_NODE_SYSID					"node_sysid"
#define MF_SOURCE_REVERSE_SUB_CREATED	"source_reverse_sub_created"
#define MF_EXCEPTION_BEHAVIOUR_ORIG		"exception_behaviour_orig"
#define MF_EXCEPTION_BEHAVIOUR_ORIG_IN_AUTO_CONF "exception_behaviour_orig_in_auto_conf"
#define MF_DATABASES					"databases"
#define MF_STAGE						"stage"
#define MF_PEERS						"peers"
#define MF_NODE_NAME					"node_name"
#define MF_PEER_DSN						"peer_dsn"
#define MF_SUB_NAME_ON_N3				"sub_name_on_n3"
#define MF_PEER_SLOT_NAME				"peer_slot_name"
#define MF_SLOT_CREATION_LSN			"slot_creation_lsn"
#define MF_REVERSE_SUB_CREATED			"reverse_sub_created"

/*
 * Append one "<indent>"<field_name>": "<value>"" field to buf, with a
 * trailing comma unless trailing_comma is false (the last field in an
 * object).  A NULL value serializes as an empty string, matching
 * append_json_string()'s existing null-becomes-empty convention here.
 */
static void
append_json_str_field(PQExpBuffer buf, const char *indent, const char *field_name,
					  const char *value, bool trailing_comma)
{
	appendPQExpBuffer(buf, "%s\"%s\": \"", indent, field_name);
	if (value)
		append_json_string(buf, value);
	appendPQExpBufferStr(buf, trailing_comma ? "\",\n" : "\"\n");
}

/*
 * Append one "<indent>"<field_name>": true|false" field to buf, with a
 * trailing comma unless trailing_comma is false (the last field in an
 * object).
 */
static void
append_json_bool_field(PQExpBuffer buf, const char *indent, const char *field_name,
					   bool value, bool trailing_comma)
{
	appendPQExpBuffer(buf, "%s\"%s\": %s%s\n", indent, field_name,
					  value ? "true" : "false", trailing_comma ? "," : "");
}

/*
 * Hand-serialize the bidirectional state manifest schema into buf, as
 * JSON, with string values escaped by append_json_string().
 */
static void
serialize_manifest(BidirectionalState *state, const char *subscriber_name,
				   const char *source_dsn, PQExpBuffer buf)
{
	int			d;
	int			i;

	appendPQExpBufferStr(buf, "{\n");
	appendPQExpBuffer(buf, "    \"" MF_VERSION "\": %d,\n", MF_VERSION_CURRENT);
	append_json_str_field(buf, "    ", MF_STATUS,
						  state->join_complete ? MF_STATUS_COMPLETE : MF_STATUS_IN_PROGRESS,
						  true);

	append_json_str_field(buf, "    ", MF_SUBSCRIBER_NAME, subscriber_name, true);
	append_json_str_field(buf, "    ", MF_SOURCE_DSN, source_dsn, true);
	append_json_str_field(buf, "    ", MF_SOURCE_RESTORE_LSN, state->source_restore_lsn, true);
	append_json_str_field(buf, "    ", MF_NODE_SYSID, state->node_sysid, true);
	if (state->exception_behaviour_orig)
	{
		append_json_str_field(buf, "    ", MF_EXCEPTION_BEHAVIOUR_ORIG,
							  state->exception_behaviour_orig, true);
		append_json_bool_field(buf, "    ",
							   MF_EXCEPTION_BEHAVIOUR_ORIG_IN_AUTO_CONF,
							   state->exception_behaviour_orig_in_auto_conf,
							   true);
	}

	appendPQExpBuffer(buf, "    \"%s\": [\n", MF_DATABASES);
	for (d = 0; d < state->num_dbs; d++)
	{
		BidirDbState *db = &state->dbs[d];

		appendPQExpBufferStr(buf, "        {\n");
		append_json_str_field(buf, "            ", MF_DBNAME, db->dbname, true);
		append_json_str_field(buf, "            ", MF_NODE_DSN, db->node_dsn, true);
		append_json_str_field(buf, "            ", MF_SOURCE_SLOT_NAME, db->source_slot_name, true);
		append_json_bool_field(buf, "            ", MF_SOURCE_REVERSE_SUB_CREATED,
							   db->source_reverse_sub_created, true);
		append_json_str_field(buf, "            ", MF_STAGE, bidir_stage_names[db->stage], true);

		appendPQExpBuffer(buf, "            \"%s\": [\n", MF_PEERS);
		for (i = 0; i < db->num_peers; i++)
		{
			PeerNodeInfo *p = &db->peers[i];
			bool		last = (i == db->num_peers - 1);

			appendPQExpBufferStr(buf, "                {\n");
			append_json_str_field(buf, "                    ", MF_NODE_NAME, p->node_name, true);
			append_json_str_field(buf, "                    ", MF_PEER_DSN, p->dsn, true);
			append_json_str_field(buf, "                    ", MF_SUB_NAME_ON_N3, p->sub_name, true);
			append_json_str_field(buf, "                    ", MF_PEER_SLOT_NAME, p->slot_name, true);
			append_json_str_field(buf, "                    ", MF_SLOT_CREATION_LSN, p->slot_creation_lsn, true);
			append_json_bool_field(buf, "                    ", MF_REVERSE_SUB_CREATED,
								   p->reverse_sub_created, false);
			appendPQExpBufferStr(buf, last ? "                }\n" : "                },\n");
		}
		appendPQExpBufferStr(buf, "            ]\n");
		appendPQExpBufferStr(buf, d == state->num_dbs - 1 ? "        }\n" : "        },\n");
	}
	appendPQExpBufferStr(buf, "    ]\n");
	appendPQExpBufferStr(buf, "}\n");
}

/*
 * Atomically replace path's contents with the len bytes at data: write
 * to a "<path>.tmp" sibling with mode 0600 up front (never a post-hoc
 * chmod, since the caller's data can embed a password), fsync, rename
 * over path, then fsync the containing directory -- a crash right
 * after this returns must not lose the write (e.g. the only cleanup
 * record for a resource created just before it).  O_EXCL|O_NOFOLLOW
 * refuses to write through a pre-existing file or planted symlink,
 * except a leftover .tmp from a previous crashed run.
 */
static void
durably_replace_manifest(const char *path, const char *data, size_t len)
{
	char		tmp_path[MAXPGPATH];
	int			fd;
	ssize_t		written;

	snprintf(tmp_path, MAXPGPATH, "%s.tmp", path);

	fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
	if (fd < 0 && errno == EEXIST)
	{
		if (unlink(tmp_path) != 0)
			die(_("could not remove stale manifest temp file \"%s\": %s"),
				tmp_path, strerror(errno));
		fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
	}
	if (fd < 0)
		die(_("could not create manifest file \"%s\": %s"),
			tmp_path, strerror(errno));

	written = write(fd, data, len);
	if (written < 0 || (size_t) written != len)
	{
		close(fd);
		unlink(tmp_path);
		die(_("could not write manifest file \"%s\": %s"),
			tmp_path, strerror(errno));
	}

	if (fsync(fd) != 0)
	{
		close(fd);
		unlink(tmp_path);
		die(_("could not fsync manifest file \"%s\": %s"),
			tmp_path, strerror(errno));
	}
	if (close(fd) != 0)
	{
		unlink(tmp_path);
		die(_("could not close manifest file \"%s\": %s"),
			tmp_path, strerror(errno));
	}
	if (rename(tmp_path, path) != 0)
		die(_("could not rename manifest to \"%s\": %s"),
			path, strerror(errno));

	/*
	 * fsync_parent_path() already treats "filesystem doesn't support
	 * directory fsync" as success internally, so a nonzero return here is a
	 * genuine failure that can orphan the resource(s) this manifest is the
	 * only record of, after a crash.  Fatal, like the durability steps above.
	 */
	if (fsync_parent_path(path) != 0)
		die(_("could not fsync directory containing \"%s\": %s\n"),
			path, strerror(errno));
}

/*
 * Write the bidirectional state manifest to state->manifest_path.
 */
void
write_manifest(BidirectionalState *state, const char *subscriber_name,
			   const char *source_dsn)
{
	PQExpBuffer buf = createPQExpBuffer();

	serialize_manifest(state, subscriber_name, source_dsn, buf);
	durably_replace_manifest(state->manifest_path, buf->data, buf->len);

	destroyPQExpBuffer(buf);
}

/*
 * PG16 and earlier declare the JsonSemAction callbacks as returning void;
 * PG16 was actually already JsonParseErrorType-returning for the callbacks
 * we use here, but PG15 is not, so this is the one boundary that matters
 * for the manifest_* functions below.
 */
#if PG_VERSION_NUM >= 160000
#define JSON_CALLBACK_RESULT	JsonParseErrorType
#define JSON_CALLBACK_RETURN	return JSON_SUCCESS
#else
#define JSON_CALLBACK_RESULT	void
#define JSON_CALLBACK_RETURN	return
#endif

/*
 * Where the parser is in the document.  The manifest has exactly this shape:
 * the top-level object holds the "databases" array, each database object
 * holds a "peers" array, and each peer is an object.
 */
typedef enum ManifestLevel
{
	ML_TOP,						/* in the top-level object */
	ML_DBS,						/* in the "databases" array */
	ML_DB,						/* in one database object */
	ML_PEERS,					/* in that database's "peers" array */
	ML_PEER						/* in one peer object */
} ManifestLevel;

/*
 * Semantic-action state for read_manifest().  Passed as void *semstate to all
 * pg_parse_json callbacks.
 */
typedef struct ManifestParseState
{
	/* outputs written by scalar callback */
	char	  **subscriber_name_out;
	char	  **source_dsn_out;
	BidirectionalState *bidir;
	int			version;		/* "version", 0 if absent */
	bool		have_status;	/* "status" was present */
	bool		bad_status;		/* "status" had an unknown value */
	bool		bad_stage;		/* a "stage" had an unknown value */
	bool		bad_structure;	/* an object or array where none belongs */

	/* parser context */
	ManifestLevel level;
	bool		root_seen;		/* the top-level object has started */
	char	   *cur_field;		/* current object field name (owned by us) */

	/* per-database accumulator, flushed on each object_end inside databases */
	BidirDbState db;
	int			peer_capacity;

	/* per-peer accumulator, flushed on each object_end inside peers */
	char	   *peer_node_name;
	char	   *peer_dsn;
	char	   *peer_sub_name;
	char	   *peer_slot_name;
	char	   *peer_slot_creation_lsn;
	bool		peer_reverse_sub_created;
} ManifestParseState;

static JSON_CALLBACK_RESULT
manifest_object_start(void *st)
{
	ManifestParseState *s = (ManifestParseState *) st;

	if (s->level == ML_TOP && !s->root_seen)
		s->root_seen = true;
	else if (s->level == ML_DBS)
		s->level = ML_DB;
	else if (s->level == ML_PEERS)
		s->level = ML_PEER;
	else
		s->bad_structure = true;
	JSON_CALLBACK_RETURN;
}

static JSON_CALLBACK_RESULT
manifest_object_end(void *st)
{
	ManifestParseState *s = (ManifestParseState *) st;

	if (s->level == ML_PEER)
	{
		int			i = s->db.num_peers;

		if (i >= s->peer_capacity)
		{
			s->peer_capacity = Max(4, (i + 1) * 2);
			s->db.peers = pg_realloc(s->db.peers,
									 s->peer_capacity * sizeof(PeerNodeInfo));
		}
		memset(&s->db.peers[i], 0, sizeof(PeerNodeInfo));
		s->db.peers[i].node_name = s->peer_node_name;
		s->db.peers[i].dsn = s->peer_dsn;
		s->db.peers[i].sub_name = s->peer_sub_name;
		s->db.peers[i].slot_name = s->peer_slot_name;
		s->db.peers[i].slot_creation_lsn = s->peer_slot_creation_lsn;
		s->db.peers[i].reverse_sub_created = s->peer_reverse_sub_created;
		s->db.num_peers++;
		s->peer_node_name = s->peer_dsn = s->peer_sub_name = s->peer_slot_name = NULL;
		s->peer_slot_creation_lsn = NULL;
		s->peer_reverse_sub_created = false;
		s->level = ML_PEERS;
	}
	else if (s->level == ML_DB)
	{
		BidirectionalState *b = s->bidir;

		b->dbs = pg_realloc(b->dbs, (b->num_dbs + 1) * sizeof(BidirDbState));
		b->dbs[b->num_dbs++] = s->db;
		memset(&s->db, 0, sizeof(s->db));
		s->peer_capacity = 0;
		s->level = ML_DBS;
	}
	JSON_CALLBACK_RETURN;
}

static JSON_CALLBACK_RESULT
manifest_array_start(void *st)
{
	ManifestParseState *s = (ManifestParseState *) st;

	if (s->level == ML_TOP && s->cur_field != NULL &&
		strcmp(s->cur_field, MF_DATABASES) == 0)
		s->level = ML_DBS;
	else if (s->level == ML_DB && s->cur_field != NULL &&
			 strcmp(s->cur_field, MF_PEERS) == 0)
		s->level = ML_PEERS;
	else
		s->bad_structure = true;
	JSON_CALLBACK_RETURN;
}

static JSON_CALLBACK_RESULT
manifest_array_end(void *st)
{
	ManifestParseState *s = (ManifestParseState *) st;

	if (s->level == ML_PEERS)
		s->level = ML_DB;
	else if (s->level == ML_DBS)
		s->level = ML_TOP;
	JSON_CALLBACK_RETURN;
}

static JSON_CALLBACK_RESULT
manifest_ofield_start(void *st, char *fname, bool isnull)
{
	ManifestParseState *s = (ManifestParseState *) st;

	(void) isnull;
	pg_free(s->cur_field);
	s->cur_field = pg_strdup(fname);
	pg_free(fname);				/* callback owns the token */
	JSON_CALLBACK_RETURN;
}

static JSON_CALLBACK_RESULT
manifest_scalar(void *st, char *token, JsonTokenType tokentype)
{
	ManifestParseState *s = (ManifestParseState *) st;

	/* a bare value in an array, or one with no field name, means nothing */
	if (s->cur_field == NULL || s->level == ML_DBS || s->level == ML_PEERS)
	{
		pg_free(token);
		JSON_CALLBACK_RETURN;
	}

	/*
	 * Creation-state flags are JSON booleans, not strings -- handle them
	 * before the string-only fields below (which free and ignore anything
	 * that isn't JSON_TOKEN_STRING).
	 */
	if (tokentype != JSON_TOKEN_STRING)
	{
		bool		value = (tokentype == JSON_TOKEN_TRUE);

		if (s->level == ML_PEER)
		{
			if (strcmp(s->cur_field, MF_REVERSE_SUB_CREATED) == 0)
				s->peer_reverse_sub_created = value;
		}
		else if (s->level == ML_DB)
		{
			if (strcmp(s->cur_field, MF_SOURCE_REVERSE_SUB_CREATED) == 0)
				s->db.source_reverse_sub_created = value;
		}
		else if (tokentype == JSON_TOKEN_NUMBER &&
				 strcmp(s->cur_field, MF_VERSION) == 0)
			s->version = atoi(token);
		else if (strcmp(s->cur_field, MF_EXCEPTION_BEHAVIOUR_ORIG_IN_AUTO_CONF) == 0)
			s->bidir->exception_behaviour_orig_in_auto_conf = value;
		pg_free(token);
		JSON_CALLBACK_RETURN;
	}

	switch (s->level)
	{
		case ML_PEER:
			if (strcmp(s->cur_field, MF_NODE_NAME) == 0)
				s->peer_node_name = token;
			else if (strcmp(s->cur_field, MF_PEER_DSN) == 0)
				s->peer_dsn = token;
			else if (strcmp(s->cur_field, MF_SUB_NAME_ON_N3) == 0)
				s->peer_sub_name = token;
			else if (strcmp(s->cur_field, MF_PEER_SLOT_NAME) == 0)
				s->peer_slot_name = token;
			else if (strcmp(s->cur_field, MF_SLOT_CREATION_LSN) == 0)
				s->peer_slot_creation_lsn = token;
			else
				pg_free(token);
			break;

		case ML_DB:
			if (strcmp(s->cur_field, MF_DBNAME) == 0)
				s->db.dbname = token;
			else if (strcmp(s->cur_field, MF_NODE_DSN) == 0)
				s->db.node_dsn = token;
			else if (strcmp(s->cur_field, MF_SOURCE_SLOT_NAME) == 0)
				s->db.source_slot_name = token;
			else if (strcmp(s->cur_field, MF_STAGE) == 0)
			{
				int			i;

				for (i = 0; i < (int) lengthof(bidir_stage_names); i++)
					if (strcmp(token, bidir_stage_names[i]) == 0)
						break;
				if (i < (int) lengthof(bidir_stage_names))
					s->db.stage = (BidirStage) i;
				else
					s->bad_stage = true;
				pg_free(token);
			}
			else
				pg_free(token);
			break;

		default:				/* ML_TOP */
			if (strcmp(s->cur_field, MF_SUBSCRIBER_NAME) == 0)
				*s->subscriber_name_out = token;
			else if (strcmp(s->cur_field, MF_SOURCE_DSN) == 0)
				*s->source_dsn_out = token;
			else if (strcmp(s->cur_field, MF_NODE_SYSID) == 0)
				s->bidir->node_sysid = token;
			else if (strcmp(s->cur_field, MF_EXCEPTION_BEHAVIOUR_ORIG) == 0)
				s->bidir->exception_behaviour_orig = token;
			else if (strcmp(s->cur_field, MF_STATUS) == 0)
			{
				s->have_status = true;
				s->bidir->join_complete = (strcmp(token, MF_STATUS_COMPLETE) == 0);
				if (!s->bidir->join_complete &&
					strcmp(token, MF_STATUS_IN_PROGRESS) != 0)
					s->bad_status = true;
				pg_free(token);
			}
			else
				pg_free(token);
			break;
	}
	JSON_CALLBACK_RETURN;
}

/*
 * Read the bidirectional manifest from manifest_path.  Returns false if
 * the file does not exist (nothing to clean up); dies if it exists but
 * cannot be read or is malformed.  On success, sets *subscriber_name_out and
 * *source_dsn_out, and populates state->dbs[], each with its peers[].
 *
 * Uses pg_parse_json (common/jsonapi.h) for JSON lexing, so string
 * quoting, escape sequences, and nesting are handled correctly.
 */
bool
read_manifest(const char *manifest_path, BidirectionalState *state,
			  char **subscriber_name_out, char **source_dsn_out)
{
	struct stat st;
	char	   *content;
	FILE	   *f;
	JsonLexContext *lex;
	JsonSemAction sem;
	ManifestParseState pstate;
	JsonParseErrorType result;
	int			i;

	if (stat(manifest_path, &st) != 0)
	{
		if (errno == ENOENT)
			return false;
		die(_("could not access manifest file \"%s\": %s"),
			manifest_path, strerror(errno));
	}

	content = pg_malloc(st.st_size + 1);
	f = fopen(manifest_path, "r");
	if (f == NULL)
		die(_("could not open manifest file \"%s\": %s"),
			manifest_path, strerror(errno));

	if ((size_t) fread(content, 1, st.st_size, f) != (size_t) st.st_size)
	{
		fclose(f);
		die(_("could not read manifest file \"%s\": %s"),
			manifest_path, strerror(errno));
	}
	content[st.st_size] = '\0';
	fclose(f);

	memset(&pstate, 0, sizeof(pstate));
	pstate.subscriber_name_out = subscriber_name_out;
	pstate.source_dsn_out = source_dsn_out;
	pstate.bidir = state;

	memset(&sem, 0, sizeof(sem));
	sem.semstate = &pstate;
	sem.object_start = manifest_object_start;
	sem.object_end = manifest_object_end;
	sem.array_start = manifest_array_start;
	sem.array_end = manifest_array_end;
	sem.object_field_start = manifest_ofield_start;
	sem.scalar = manifest_scalar;

	/*
	 * PG17 added a reusable JsonLexContext (leading lex argument) plus
	 * freeJsonLexContext() to release it; older majors allocate and manage
	 * the context internally and have no free function to call.
	 */
#if PG_VERSION_NUM >= 170000
	lex = makeJsonLexContextCstringLen(NULL, content, st.st_size,
									   PG_UTF8, true);
#else
	lex = makeJsonLexContextCstringLen(content, st.st_size, PG_UTF8, true);
#endif
	result = pg_parse_json(lex, &sem);
	pg_free(pstate.cur_field);

	if (result != JSON_SUCCESS)
	{
		/*
		 * json_errdetail() is FRONTEND-safe only from PG17 on; PG15/16
		 * restrict it to the backend, so older majors get a plainer message
		 * naming the JsonParseErrorType instead.
		 */
#if PG_VERSION_NUM >= 170000
		/*
		 * The detail string can point into the lexer's own state and into the
		 * manifest text, so report it before either is freed (die() does not
		 * return).
		 */
		die(_("manifest file \"%s\" is malformed: %s"), manifest_path,
			json_errdetail(result, lex));
#else
		die(_("manifest file \"%s\" is malformed (JSON parse error %d)"),
			manifest_path, (int) result);
#endif
	}
#if PG_VERSION_NUM >= 170000
	freeJsonLexContext(lex);
#endif
	pg_free(content);

	if (!*subscriber_name_out || !*source_dsn_out || state->num_dbs < 1)
		die(_("manifest file \"%s\" is malformed or missing required fields"),
			manifest_path);
	for (i = 0; i < state->num_dbs; i++)
		if (!state->dbs[i].dbname)
			die(_("manifest file \"%s\" is malformed or missing required fields"),
				manifest_path);

	if (pstate.version != MF_VERSION_CURRENT || pstate.bad_status ||
		pstate.bad_stage || pstate.bad_structure || !pstate.have_status)
		die(_("manifest file \"%s\" has an unsupported version, status or stage, or an unexpected layout"),
			manifest_path);

	return true;
}

/*
 * Remove the join manifest a base backup copied from the source, if any.
 */
void
discard_inherited_manifest(const char *dir)
{
	char		path[MAXPGPATH];

	snprintf(path, sizeof(path), "%s/" BIDIR_MANIFEST_NAME, dir);
	if (unlink(path) == 0)
		print_msg(VERBOSITY_VERBOSE,
				  _("Removed the source's own join manifest from the backup.\n"));
	else if (errno != ENOENT)
		die(_("could not remove \"%s\" copied from the source: %s\n"),
			path, strerror(errno));
}

/*
 * A join starts from nothing: a manifest or pending record that is already
 * there was not written by this run.  It is either the record of an earlier,
 * interrupted attempt -- whose remote objects only --cleanup knows how to
 * remove, and which a new run would silently overwrite -- or a copy of
 * another node's, which --cleanup would then trust.  Refuse both and say
 * which way to go.  (The backup path removes a manifest inherited from the
 * source's own backup; see discard_inherited_manifest().)
 */
void
refuse_leftover_join_records(const char *manifest_path, const char *pending_path)
{
	const char *paths[2];
	int			i;

	paths[0] = manifest_path;
	paths[1] = pending_path;
	for (i = 0; i < 2; i++)
	{
		BidirectionalState scratch;
		char	   *name = NULL;
		char	   *dsn = NULL;

		if (paths[i] == NULL || access(paths[i], F_OK) != 0)
			continue;

		memset(&scratch, 0, sizeof(scratch));
		if (!read_manifest(paths[i], &scratch, &name, &dsn))
			die(_("\"%s\" is not a readable join record; remove it if you are "
				  "sure it is not needed, then run the join again.\n"),
				paths[i]);
		die(_("\"%s\" is a join record of node \"%s\".  If it belongs to an "
			  "interrupted join into this data directory, run --cleanup "
			  "first.  If it was copied from another node's data directory, "
			  "delete it if you are sure, then run the join again.\n"),
			paths[i], name);
	}
}
