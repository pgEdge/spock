/*-------------------------------------------------------------------------
 *
 * spock_toast_detect.c
 *		Detection of TOAST column divergence
 *
 * PostgreSQL does not WAL-log a TOAST value an UPDATE left unchanged, so
 * the replicated message carries a marker instead and the apply worker
 * keeps whatever the local row holds.  When the UPDATE won a conflict on a
 * row another origin wrote, or its version stamps show the column differs,
 * the local value may differ from the winner's, and nothing else records
 * that.  spock_toast_suspect_record() writes such rows to
 * spock.toast_suspect.
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/commit_ts.h"
#include "access/detoast.h"
#include "access/xact.h"
#include "catalog/namespace.h"
#include "executor/spi.h"
#include "utils/guc.h"
#include "utils/builtins.h"
#include "utils/json.h"
#include "utils/lsyscache.h"
#if PG_VERSION_NUM >= 160000
#include "varatt.h"
#endif

#include "spock.h"
#include "spock_common.h"
#include "spock_conflict.h"
#include "spock_toast_divergence.h"
#include "spock_toast_internal.h"
#include "spock_toast_stamp.h"
#include "spock_worker.h"

/* Last: it redefines core macros such as WaitLatch() on some majors. */
#include "spock_compat.h"

/*
 * At most one cap warning, and one warning that recording failed, per apply
 * worker per hour.  The second counts the failures it did not log.
 */
#define WARNING_INTERVAL_USEC	(60L * 60L * USECS_PER_SEC)
static TimestampTz last_cap_warning = 0;
static TimestampTz last_record_warning = 0;
static long long record_failures_unlogged = 0;

/* Cache suspect_table_at_cap()'s answer for this long per apply worker. */
#define CAP_PROBE_INTERVAL_USEC	(10L * USECS_PER_SEC)
static TimestampTz last_cap_probe = 0;
static bool last_at_cap = false;

/* Plans for the detection hook, prepared once per backend and kept. */
static SPIPlanPtr cap_probe_plan = NULL;
static SPIPlanPtr record_plan = NULL;
static SPIPlanPtr refresh_plan = NULL;

/* Input for suspect_record_cb(), run through run_in_subxact_catch_cancel(). */
typedef struct SuspectRecordArg
{
	Oid			relid;
	Relation	rel;			/* the key is rendered from rel and slot */
	TupleTableSlot *slot;
	/* set by suspect_record_cb(): {"attname": "value", ...} */
	char	   *pkey;
	const char *attnums;		/* int2[] literal */
	const char *toast_ptrs;		/* text[] literal, parallel to attnums */
	const char *winner_stamps;	/* text[] literal, parallel to attnums */
	const char *reason;			/* stamp_mismatch, no_local_stamp, no_stamp */
	RepOriginId local_origin;
	TimestampTz local_ts;
} SuspectRecordArg;

/*
 * The SET list a repeat detection applies, shared by the insert's
 * ON CONFLICT clause and the refresh at the cap in suspect_record_cb().
 */
#define SUSPECT_REFRESH_SET \
	"attnums = $3::int2[], toast_ptrs = $10::text[], " \
	"winner_stamps = $11::text[], reason = $12, state = 'suspect', " \
	"winner_subid = $4, winner_origin = $5, winner_ts = $6, " \
	"first_winner_ts = LEAST(coalesce(spock.toast_suspect.first_winner_ts, spock.toast_suspect.winner_ts), $6), " \
	"local_origin = $7, local_ts = $8, " \
	"detect_count = spock.toast_suspect.detect_count + 1, " \
	"detected_at = now(), verified_at = NULL, differing = NULL, last_error = $9"

/*
 * Whether one unchanged column may hold a different version from the
 * sender's, and how sure that is, weakest first so a row takes the
 * strongest of its columns.  Every uncertain case is a suspect: a wrong
 * "same version" would hide a divergence.
 */
typedef enum SuspectReason
{
	REASON_NONE,				/* the same version, not a suspect */
	REASON_NO_STAMP,			/* the sender sent no stamp */
	REASON_NO_LOCAL_STAMP,		/* the local stamp cannot be read or compared */
	REASON_STAMP_MISMATCH		/* the stamps or sizes differ */
} SuspectReason;

static const char *const reason_names[] = {
	NULL, "no_stamp", "no_local_stamp", "stamp_mismatch"
};

/*
 * The array literals of one suspect row, one element per suspect column,
 * built side by side so they stay aligned: the attnums (int2[]), the TOAST
 * pointers of the local values (text[]) and the sender's version stamps
 * (text[]).
 */
typedef struct SuspectColumns
{
	int			n;				/* columns added */
	StringInfoData attnums;
	StringInfoData ptrs;
	StringInfoData stamps;
} SuspectColumns;

/*
 * Pin the text-output settings that spock.toast_divergence_verify() and the
 * repair worker use, for the rest of the current GUC nest level.  Returns the
 * level for AtEOXact_GUC().  An error before that call is fine: the
 * (sub)transaction abort unwinds the level.
 */
static int
pin_text_output(void)
{
	int			nestlevel = NewGUCNestLevel();
	int			i;

	for (i = 0; toast_pinned_output[i][0] != NULL; i++)
		(void) set_config_option(toast_pinned_output[i][0],
								 toast_pinned_output[i][1],
								 PGC_USERSET, PGC_S_SESSION,
								 GUC_ACTION_SAVE, true, 0, false);

	return nestlevel;
}

/*
 * {"attname": "value", ...} for the columns of the replica identity index:
 * the primary key, or the index REPLICA IDENTITY USING INDEX names.  Values
 * are in the type's text output form so they can be put back into SQL.
 *
 * The output functions run as the table's owner, as the apply worker's own
 * writes to the table do.  An error in one aborts the caller's
 * subtransaction, which restores the user.
 */
static char *
build_pkey_json(Relation rel, TupleTableSlot *slot)
{
	TupleDesc	desc = RelationGetDescr(rel);
	Bitmapset  *idattrs;
	StringInfoData s;
	int			attno = -1;
	bool		first = true;

	idattrs = RelationGetIndexAttrBitmap(rel, INDEX_ATTR_BITMAP_IDENTITY_KEY);
	if (bms_is_empty(idattrs))
	{
		bms_free(idattrs);
		return NULL;
	}

	initStringInfo(&s);
	appendStringInfoChar(&s, '{');
	while ((attno = bms_next_member(idattrs, attno)) >= 0)
	{
		AttrNumber	attnum = attno + FirstLowInvalidHeapAttributeNumber;
		Form_pg_attribute att = TupleDescAttr(desc, attnum - 1);
		bool		isnull;
		Datum		val;

		val = slot_getattr(slot, attnum, &isnull);

		if (!first)
			appendStringInfoChar(&s, ',');
		first = false;

		escape_json(&s, NameStr(att->attname));
		appendStringInfoChar(&s, ':');
		if (isnull)
			appendStringInfoString(&s, "null");
		else
		{
			Oid			outfunc;
			bool		isvarlena;
			char	   *valstr;
			UserContext ucxt;

			getTypeOutputInfo(att->atttypid, &outfunc, &isvarlena);
			SwitchToUntrustedUser(rel->rd_rel->relowner, &ucxt);
			valstr = OidOutputFunctionCall(outfunc, val);
			RestoreUserContext(&ucxt);
			escape_json(&s, valstr);
			pfree(valstr);
		}
	}
	appendStringInfoChar(&s, '}');
	bms_free(idattrs);

	return s.data;
}

/*
 * Prepare sql and keep the plan for the rest of the backend's life.  what
 * names the statement in an error.
 */
static SPIPlanPtr
prepare_kept_plan(const char *sql, int nargs, Oid *argtypes, const char *what)
{
	SPIPlanPtr	plan = SPI_prepare(sql, nargs, argtypes);

	if (plan == NULL)
		elog(ERROR, "SPI_prepare failed for %s: %d", what, SPI_result);
	if (SPI_keepplan(plan) != 0)
		elog(ERROR, "SPI_keepplan failed for %s", what);
	return plan;
}

/*
 * Is spock.toast_suspect already holding as many rows as the cap allows?
 *
 * The probe looks for the cap-th row (OFFSET cap - 1 LIMIT 1): that row
 * exists once the table holds at least cap rows, which is when one more
 * INSERT would push it past the cap.  It reads min(rowcount, cap) rows,
 * which is too much to run on every detection: detections happen on
 * routine cross-origin UPDATEs, not rare events, and this runs in the
 * apply hot path.  So the answer is cached for CAP_PROBE_INTERVAL_USEC.
 * The table drains through the repair worker and
 * spock.toast_divergence_verify(), so the answer changes slowly, and the
 * cap is already approximate; caching it just adds one more way it can
 * be overshot, by however many detections land inside one interval.
 */
static bool
suspect_table_at_cap(void)
{
	Datum		offset;
	int			ret;
	TimestampTz now;

	if (spock_toast_divergence_max_suspects <= 0)
		return false;

	now = GetCurrentTimestamp();
	if (last_cap_probe != 0 && now - last_cap_probe < CAP_PROBE_INTERVAL_USEC)
		return last_at_cap;

	if (cap_probe_plan == NULL)
	{
		Oid			argtypes[1] = {INT4OID};

		cap_probe_plan = prepare_kept_plan("SELECT 1 FROM spock.toast_suspect OFFSET $1 LIMIT 1",
										   1, argtypes, "the spock.toast_suspect cap probe");
	}
	offset = Int32GetDatum(spock_toast_divergence_max_suspects - 1);
	ret = SPI_execute_plan(cap_probe_plan, &offset, NULL, true, 1);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "SPI_execute failed probing spock.toast_suspect: %d", ret);

	last_at_cap = (SPI_processed > 0);
	last_cap_probe = now;

	return last_at_cap;
}

/* Render the row key under the settings verify() and repair parse it with. */
static char *
pinned_pkey_json(Relation rel, TupleTableSlot *slot)
{
	int			nestlevel = pin_text_output();
	char	   *pkey = build_pkey_json(rel, slot);

	AtEOXact_GUC(true, nestlevel);
	return pkey;
}

/* The apply worker's subscription name, for messages. */
static const char *
apply_sub_name(void)
{
	return MySubscription && MySubscription->name ? MySubscription->name : "apply";
}

/*
 * Whether spock.toast_suspect exists.  The manager updates the extension
 * before it starts apply workers, so it is missing only if that update
 * failed or the table was dropped; then nothing is recorded, with one
 * warning per apply worker instead of a failed subtransaction and a warning
 * for every row.
 */
static bool
suspect_table_exists(void)
{
	static bool warned = false;
	Oid			nsp = get_namespace_oid("spock", true);

	if (OidIsValid(nsp) && OidIsValid(get_relname_relid("toast_suspect", nsp)))
		return true;
	if (!warned)
	{
		ereport(WARNING,
				(errmsg("SPOCK %s: spock.toast_suspect does not exist; TOAST divergence is not recorded",
						apply_sub_name()),
				 errhint("The spock manager updates the extension when it starts; check the log for a failed update.")));
		warned = true;
	}
	return false;
}

/*
 * Rendering the key, the cap probe and the upsert: the parts of the
 * detection hook that run user-defined code (key output functions) or touch
 * the database.
 */
static void
suspect_record_cb(void *arg)
{
	SuspectRecordArg *a = (SuspectRecordArg *) arg;
	Oid			argtypes[12] = {
		OIDOID, TEXTOID, TEXTOID, OIDOID, OIDOID,
		TIMESTAMPTZOID, OIDOID, TIMESTAMPTZOID, TEXTOID, TEXTOID, TEXTOID,
		TEXTOID
	};
	Datum		values[12];
	char		nulls[12];
	Oid			winner_subid = MyApplyWorker->subid;
	char	   *forward_note = NULL;
	int			nestlevel;
	int			ret;

	/*
	 * The key is parsed back later under pinned settings, by verify() and the
	 * repair worker, so render it under the same ones.  Otherwise a date key
	 * written as '03/11/2026' under a DMY datestyle would name another row.
	 */
	a->pkey = pinned_pkey_json(a->rel, a->slot);
	if (a->pkey == NULL)
		elog(ERROR, "could not build the replica identity key of the row");

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed in spock_toast_suspect_record");

	/*
	 * The apply worker keeps the search_path of the last replicated DDL it
	 * ran, so names in the statements below could resolve to objects another
	 * user created.  The kept plans are parsed again when the path changes,
	 * so pin it for every run, not only the first.
	 */
	nestlevel = NewGUCNestLevel();
	(void) set_config_option("search_path", TOAST_SEARCH_PATH,
							 PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_SAVE, true, 0, false);

	/*
	 * A change that reached us through another node names that node's
	 * subscription, but the forwarder applied the same unchanged column and
	 * may hold a stale value itself, so it cannot be the reference.  Spock
	 * does not allow a direct subscription to the originating node while
	 * forwarding is active, so there is no better node to check against:
	 * record the entry with no winner subscription, so it is reported and
	 * never checked against the forwarder.
	 */
	if (MySubscription != NULL &&
		(Oid) replorigin_session_origin != MySubscription->origin->id)
	{
		winner_subid = InvalidOid;
		forward_note = psprintf("change from node %u was forwarded by subscription %s; "
								"compare the row with the originating node, not the forwarder",
								(Oid) replorigin_session_origin,
								MySubscription->name);
	}

	values[0] = ObjectIdGetDatum(a->relid);
	values[1] = CStringGetTextDatum(a->pkey);
	values[2] = CStringGetTextDatum(a->attnums);
	values[3] = ObjectIdGetDatum(winner_subid);
	values[4] = ObjectIdGetDatum((Oid) replorigin_session_origin);
	values[5] = TimestampTzGetDatum(replorigin_session_origin_timestamp);
	values[6] = ObjectIdGetDatum((Oid) a->local_origin);
	values[7] = TimestampTzGetDatum(a->local_ts);
	values[8] = forward_note ? CStringGetTextDatum(forward_note) : (Datum) 0;
	values[9] = CStringGetTextDatum(a->toast_ptrs);
	values[10] = CStringGetTextDatum(a->winner_stamps);
	values[11] = CStringGetTextDatum(a->reason);
	memset(nulls, ' ', sizeof(nulls));
	if (forward_note == NULL)
		nulls[8] = 'n';

	/*
	 * One row per (relation, key).  A repeat detection replaces the winner
	 * and puts the entry back in 'suspect', whatever state it was in.  This
	 * runs in the apply path, so the statements are planned once per backend
	 * and kept.
	 *
	 * At the cap no row is added, but an entry the row already has is still
	 * refreshed: left naming an older winner, the repair worker would copy
	 * that winner's value, which has since lost, and delete the entry.
	 *
	 * first_winner_ts keeps the oldest winner timestamp the entry has had
	 * since it was created.  The winner's pending-entry check compares it,
	 * not winner_ts: a newer detection on this node does not make the older
	 * divergence any less pending, and the other node must still wait.
	 */

	if (suspect_table_at_cap())
	{
		TimestampTz now = GetCurrentTimestamp();

		if (refresh_plan == NULL)
			refresh_plan = prepare_kept_plan("UPDATE spock.toast_suspect SET " SUSPECT_REFRESH_SET
											 " WHERE relid = $1 AND pkey = $2::jsonb",
											 12, argtypes, "refreshing a TOAST suspect");
		ret = SPI_execute_plan(refresh_plan, values, nulls, false, 0);
		if (ret != SPI_OK_UPDATE)
			elog(ERROR, "SPI_execute_plan failed refreshing a TOAST suspect: %d", ret);

		if (SPI_processed == 0 &&
			(last_cap_warning == 0 ||
			 now - last_cap_warning > WARNING_INTERVAL_USEC))
		{
			ereport(WARNING,
					(errmsg("spock.toast_suspect has reached the cap of %d rows; not recording more suspects",
							spock_toast_divergence_max_suspects),
					 errhint("Run spock.toast_divergence_verify() to clear entries that did not diverge, or raise spock.toast_divergence_max_suspects.")));
			last_cap_warning = now;
		}
		AtEOXact_GUC(true, nestlevel);
		SPI_finish();
		return;
	}

	if (record_plan == NULL)
		record_plan = prepare_kept_plan("INSERT INTO spock.toast_suspect "
										"  (relid, pkey, attnums, state, winner_subid, winner_origin, winner_ts, "
										"   first_winner_ts, local_origin, local_ts, detected_at, last_error, "
										"   toast_ptrs, winner_stamps, reason) "
										"VALUES ($1, $2::jsonb, $3::int2[], 'suspect', $4, $5, $6, $6, $7, $8, now(), "
										"        $9, $10::text[], $11::text[], $12) "
										"ON CONFLICT (relid, pkey) DO UPDATE SET " SUSPECT_REFRESH_SET,
										12, argtypes, "recording a TOAST suspect");
	ret = SPI_execute_plan(record_plan, values, nulls, false, 0);
	if (ret != SPI_OK_INSERT)
		elog(ERROR, "SPI_execute_plan failed recording a TOAST suspect: %d", ret);

	AtEOXact_GUC(true, nestlevel);
	SPI_finish();
}

static SuspectReason
column_suspect_reason(TupleTableSlot *newslot, SpockTupleData *newtup,
					  int attid, ToastStampReader *reader,
					  uint32 same_origin_id)
{
	SpockToastStamp *remote;
	SpockToastStamp local;
	Datum		value;

	if (!SPOCK_TUPLE_STAMPED(newtup, attid))
		return REASON_NO_STAMP;
	remote = &newtup->stamps[attid];

	/* The sender has an out-of-line value; a NULL here is another version. */
	if (newslot->tts_isnull[attid])
		return REASON_STAMP_MISMATCH;
	/* The provider marks only varlenas unchanged; do not trust that. */
	if (TupleDescAttr(newslot->tts_tupleDescriptor, attid)->attlen != -1)
		return REASON_NO_LOCAL_STAMP;

	value = newslot->tts_values[attid];

	/*
	 * The row was last written by the sender (same_origin_id), and the
	 * sender's value is its own write: compare only the size, which the local
	 * TOAST pointer gives without reading the chunks.  Had this node lost one
	 * of the sender's writes in a conflict, its row was then last written by
	 * another node, and the first later update from the sender to win here
	 * compared the full stamps.  A sender's write this node threw away after
	 * an apply error (spock.exception_behaviour discard or transdiscard)
	 * leaves the row the sender's; the size catches that when the write
	 * changed it.  The node and time are not compared: a VACUUM FULL,
	 * CLUSTER, rewriting ALTER TABLE or pg_repack on the sender gives every
	 * value there a new stamp naming the sender, with the same size, and
	 * comparing them would put every later update of the table in the queue.
	 * That includes a value the sender took from a third node, so after such
	 * a rewrite a divergence of equal size is missed.
	 */
	if (same_origin_id != 0 && remote->nodeid == same_origin_id)
		return (int32) toast_raw_datum_size(value) == remote->rawsize ?
			REASON_NONE : REASON_STAMP_MISMATCH;

	if (VARATT_IS_EXTERNAL_ONDISK(DatumGetPointer(value)))
	{
		if (!toast_stamp_read_with(reader, value, cached_local_nodeid(), &local))
			return REASON_NO_LOCAL_STAMP;

		/*
		 * Equal stamps name the same version, also for a value a repair
		 * wrote: it carries the winner's own stamp for that value
		 * (write_with_value_stamps()).
		 */
		return toast_stamp_equal(&local, remote) ? REASON_NONE : REASON_STAMP_MISMATCH;
	}

	/*
	 * Stored inline here, out of line on the sender.  Values of different
	 * sizes differ; equal sizes cannot be told apart.
	 */
	if ((int32) toast_raw_datum_size(value) != remote->rawsize)
		return REASON_STAMP_MISMATCH;
	return REASON_NO_LOCAL_STAMP;
}

/*
 * Whether the sender is older than 6.1.0.  Such a sender has no
 * spock.toast_suspect: it records nothing of its own, and its value may
 * itself be one that lost an earlier conflict, with nothing to say so.  The
 * repair worker could not tell, so repairing from it could spread a losing
 * value, and entries waiting for it to be upgraded could fill the queue
 * during a long rolling upgrade.  Nothing is recorded for it; ACE covers
 * these rows once every node is upgraded.  Said once per apply worker.
 */
static bool
sender_too_old(void)
{
	static bool warned = false;
	int			v = spock_apply_get_remote_version_num();

	if (v >= SPOCK_TOAST_MIN_SENDER_VERSION_NUM)
		return false;
	if (!warned)
	{
		if (v > 0)
			ereport(WARNING,
					(errmsg("SPOCK %s: provider runs spock %d.%d.%d, older than 6.1.0; TOAST divergence on its changes is not recorded",
							apply_sub_name(), v / 10000, (v / 100) % 100, v % 100),
					 errhint("Compare the replicated tables with ACE once every node runs spock 6.1.0 or later.")));
		else
			ereport(WARNING,
					(errmsg("SPOCK %s: provider did not report its spock version; TOAST divergence on its changes is not recorded",
							apply_sub_name()),
					 errhint("Compare the replicated tables with ACE once every node runs spock 6.1.0 or later.")));
		warned = true;
	}
	return true;
}

static void
suspect_columns_init(SuspectColumns *sc)
{
	sc->n = 0;
	initStringInfo(&sc->attnums);
	initStringInfo(&sc->ptrs);
	initStringInfo(&sc->stamps);
	appendStringInfoChar(&sc->attnums, '{');
	appendStringInfoChar(&sc->ptrs, '{');
	appendStringInfoChar(&sc->stamps, '{');
}

/* Add one column; a NULL ptr or stamp is a NULL element. */
static void
suspect_columns_add(SuspectColumns *sc, int attnum, const char *ptr,
					const char *stamp)
{
	const char *sep = sc->n > 0 ? "," : "";

	appendStringInfo(&sc->attnums, "%s%d", sep, attnum);
	appendStringInfo(&sc->ptrs, "%s%s", sep, ptr ? ptr : "NULL");
	appendStringInfo(&sc->stamps, "%s%s", sep, stamp ? stamp : "NULL");
	sc->n++;
}

static void
suspect_columns_close(SuspectColumns *sc)
{
	appendStringInfoChar(&sc->attnums, '}');
	appendStringInfoChar(&sc->ptrs, '}');
	appendStringInfoChar(&sc->stamps, '}');
}

static void
suspect_columns_free(SuspectColumns *sc)
{
	pfree(sc->attnums.data);
	pfree(sc->ptrs.data);
	pfree(sc->stamps.data);
}

/*
 * Called from the remote-wins branch of spock_handle_conflict_and_apply(),
 * after slot_modify_data() has built the row that is about to be written.
 *
 * Records the row when every one of these holds:
 *   1. the table is not REPLICA IDENTITY FULL (a FULL table's old tuple
 *      carries every value, so nothing is kept blindly), and it has a
 *      replica identity key here to name the row by.  A table whose copy on
 *      the sender is FULL can have no such key on this node, and its rows
 *      are matched by a full scan; they are not recorded;
 *   2. (the caller found the row: this function runs only then);
 *   3. at least one column arrived unchanged, i.e. an out-of-line TOAST
 *      value the UPDATE did not touch; 'u' or 'U' on the wire is emitted
 *      only for such a datum, so !changed[] needs no column-type test;
 *   4. (the remote tuple won: the caller is in that branch);
 *   5. the local row's last writer is not the sending origin, or a version
 *      stamp proves a column differs.  A row last written by the same origin
 *      usually agrees with it on every column, but not always: in a mesh the
 *      sender may have taken the column from a third node whose change has
 *      not reached this node yet, and that change then loses here to the
 *      sender's newer one.  Stamps catch that case; without them it is not
 *      recorded;
 *   6. the local row's commit timestamp can still be read, and it was last
 *      written after the subscription was created (see below).
 *
 * Nothing is recorded with track_commit_timestamp off.
 *
 * The entry is written inside the apply transaction on purpose: an UPDATE
 * that does not commit created no divergence and its suspect must go too.
 */
void
spock_toast_suspect_record(SpockRelation *rel, TupleTableSlot *newslot,
						   SpockTupleData *newtup, bool local_origin_found,
						   RepOriginId local_origin, TimestampTz local_ts)
{
	SuspectColumns cols;
	ToastStampReader reader;
	int			i;
	SuspectReason reason = REASON_NONE;
	SuspectRecordArg arg;
	char	   *record_err;
	bool		same_origin;

	if (!spock_toast_divergence_detection)
		return;

	/*
	 * Without commit timestamps condition 5 cannot be decided, and the row
	 * cannot be compared with the winner later, so there is nothing useful to
	 * record.
	 */
	if (!track_commit_timestamp)
		return;

	/*
	 * In the transdiscard and sub_disable retry, the apply transaction is
	 * read-only and is thrown away, so nothing it does can diverge.
	 */
	if (XactReadOnly)
		return;

	/*
	 * 1.  A FULL table has no replica identity index either, so the second
	 * test covers it too; the first says why such a table is left out.
	 */
	if (rel->rel->rd_rel->relreplident == REPLICA_IDENTITY_FULL)
		return;
	if (!OidIsValid(RelationGetReplicaIndex(rel->rel)))
		return;

	/* 5: with no stamps there is nothing to prove a same-origin row differs */
	same_origin = local_origin_found && local_origin == replorigin_session_origin;
	if (same_origin && newtup->stamps == NULL)
		return;

	/*
	 * 6, first: the local row's commit timestamp cannot be read.  Its last
	 * write is older than pg_commit_ts keeps, or predates a pg_upgrade, which
	 * does not carry commit timestamps over, or ran while
	 * track_commit_timestamp was off.  Like an old row below, it is not a
	 * recent local write racing this update, and recording it would put every
	 * old row's next such update in the queue, enough to fill it after an
	 * upgrade.  Missed, and documented: a write made here just before a
	 * pg_upgrade, or before track_commit_timestamp was turned on, that the
	 * sender had not applied yet.
	 */
	if (!local_origin_found)
		return;

	/*
	 * 6: the local row was last written before this subscription existed.
	 * Rows copied by the initial table sync carry an epoch commit timestamp,
	 * and data restored before replication was set up predates it too.  The
	 * divergence detected here comes from a local write racing an incoming
	 * update, and that local write is usually newer than the subscription; an
	 * older row usually differs only because of a difference that predates
	 * replication, which detection never covered (it is forward-only).  The
	 * exception, which is missed and documented: a write made here before the
	 * subscription that the sender had not yet applied when it was created,
	 * because it was still catching up. Without this, every copied row's
	 * first such update on a new node would be recorded, enough to fill the
	 * queue after joining a large table.  The same test
	 * spock.log_origin_change = since_sub_creation applies.  A subscription
	 * with no recorded creation time is not filtered.
	 */
	if (local_ts != 0 &&
		MySubscription != NULL && MySubscription->created_at != 0 &&
		local_ts < MySubscription->created_at)
		return;

	/* Only a sender that keeps its own queue (see sender_too_old()). */
	if (sender_too_old())
		return;

	/*
	 * 3: collect the unchanged columns that may differ as an int2[] literal.
	 * A column that arrived with a version stamp ('U') is compared with the
	 * local value's stamp and left out when they are equal: both nodes hold
	 * the same version.  Anything that cannot be told is kept, never assumed
	 * equal (column_suspect_reason()).
	 *
	 * Next to each column go the TOAST pointer of the local value the row
	 * keeps, and the sender's stamp.  The repair worker compares the pointer
	 * with the current one: if they still match, the column was not written
	 * here since, so it still holds the value that lost and must take the
	 * winner's even when the row has a newer local update.  The value came
	 * from the local heap tuple (slot_modify_data() copies unchanged columns
	 * from it), so it is still the on-disk pointer.  One open of the TOAST
	 * relation serves all of the row's columns.
	 */
	suspect_columns_init(&cols);
	toast_stamp_reader_init(&reader);
	for (i = 0; i < rel->natts; i++)
	{
		int			attid = rel->attmap[i];
		char	   *ptr = NULL;
		SuspectReason col_reason;

		if (newtup->changed[attid])
			continue;
		col_reason = column_suspect_reason(newslot, newtup, attid, &reader,
										   same_origin ? (uint32) replorigin_session_origin : 0);
		if (col_reason == REASON_NONE)
			continue;
		/* 5: a same-origin row is recorded only on proof */
		if (same_origin && col_reason != REASON_STAMP_MISMATCH)
			continue;
		reason = Max(reason, col_reason);
		if (!newslot->tts_isnull[attid] &&
			TupleDescAttr(newslot->tts_tupleDescriptor, attid)->attlen == -1)
			ptr = toast_pointer_text(newslot->tts_values[attid]);
		suspect_columns_add(&cols, attid + 1, ptr,
							SPOCK_TUPLE_STAMPED(newtup, attid) ?
							toast_stamp_to_text(&newtup->stamps[attid]) : NULL);
		if (ptr != NULL)
			pfree(ptr);
	}
	toast_stamp_reader_close(&reader);
	suspect_columns_close(&cols);

	if (cols.n == 0 || !suspect_table_exists())
	{
		suspect_columns_free(&cols);
		return;
	}

	arg.relid = RelationGetRelid(rel->rel);
	arg.rel = rel->rel;
	arg.slot = newslot;
	arg.pkey = NULL;
	arg.attnums = cols.attnums.data;
	arg.toast_ptrs = cols.ptrs.data;
	arg.winner_stamps = cols.stamps.data;
	arg.reason = reason_names[reason];
	arg.local_origin = local_origin;
	arg.local_ts = local_ts;

	/*
	 * Recording runs in a subtransaction, and a failure is only warned about.
	 * The stamp reads above do not: they take only conditional locks and fail
	 * only on an I/O error reading the TOAST index or heap or pg_commit_ts,
	 * or on pg_commit_ts truncated under the read (spock_toast_stamp.c), and
	 * such an error is treated like any other error applying the change.
	 * Damage that fails every time is a reason to turn detection off here.
	 *
	 * This hook runs in the middle of applying a replicated transaction, and
	 * with spock.exception_behaviour set to transdiscard, the default, an
	 * error escaping it would discard that whole transaction: a full disk, or
	 * a key too large for the index, must not cost the user the data being
	 * applied.  That includes a query cancel, unlike verify(): see
	 * run_in_subxact_catch_cancel().  The subtransaction commits inside the
	 * apply transaction, so the entry still disappears if the apply
	 * transaction later aborts.
	 */
	if (!run_in_subxact_catch_cancel(suspect_record_cb, &arg, &record_err))
	{
		TimestampTz now = GetCurrentTimestamp();

		/*
		 * A failure that does not go away, such as a key too large for the
		 * index, fails on every update of the row, so warn at most once an
		 * hour.
		 */
		if (last_record_warning == 0 ||
			now - last_record_warning > WARNING_INTERVAL_USEC)
		{
			if (record_failures_unlogged > 0)
				ereport(WARNING,
						(errmsg("could not record TOAST suspect for relation %u: %s",
								arg.relid, record_err),
						 errdetail("%lld earlier failures to record a TOAST suspect were not logged.",
								   record_failures_unlogged)));
			else
				ereport(WARNING,
						(errmsg("could not record TOAST suspect for relation %u: %s",
								arg.relid, record_err)));
			last_record_warning = now;
			record_failures_unlogged = 0;
		}
		else
			record_failures_unlogged++;
	}

	suspect_columns_free(&cols);
	if (arg.pkey)
		pfree(arg.pkey);
}
