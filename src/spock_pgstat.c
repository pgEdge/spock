/*-------------------------------------------------------------------------
 *
 * spock_pgstat.c
 *		helpers over the custom cumulative statistics kinds of spock
 *
 * The cumulative statistics system keeps variable-numbered entries in a
 * shared hash that it only exposes one entry at a time.  The monitoring
 * views list every entry of a kind, the reset functions drop them, and
 * the on-disk copy recreates them after a crash, so this is where the
 * hash is walked for the kinds spock registers.
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#if PG_VERSION_NUM >= 180000

#include "lib/dshash.h"
#include "utils/dsa.h"
#include "utils/memutils.h"

#include "spock_pgstat.h"

/*
 * The marker entry: kind SPOCK_PGSTAT_KIND_MARKER, no database, object 0.
 * It is created once the counts of the on-disk copy were put back, and it
 * lives and dies with the other entries of the statistics system: there
 * after a clean restart, gone after a crash.  That is how the supervisor
 * tells whether the statistics system kept its counts.  The scans and the
 * drops below leave it out.
 */
#define SPOCK_PGSTAT_IS_MARKER(key) \
	((key).kind == SPOCK_PGSTAT_KIND_MARKER && !OidIsValid((key).dboid))

/*
 * Call cb for every entry of a kind, with a copy of its data taken under
 * the entry lock.  A partition of the shared hash stays locked for the
 * scan, so cb only collects what it is given, into memory it has already.
 */
void
spock_pgstat_foreach(PgStat_Kind kind, SpockPgstatCallback cb, void *arg)
{
	dshash_seq_status hstat;
	PgStatShared_HashEntry *p;
	Size		len = pgstat_get_kind_info(kind)->shared_data_len;
	char	   *buf = palloc(len);

	dshash_seq_init(&hstat, pgStatLocal.shared_hash, false);
	while ((p = dshash_seq_next(&hstat)) != NULL)
	{
		PgStatShared_Common *header;

		if (p->key.kind != kind || p->dropped ||
			SPOCK_PGSTAT_IS_MARKER(p->key))
			continue;

		header = dsa_get_address(pgStatLocal.dsa, p->body);
		LWLockAcquire(&header->lock, LW_SHARED);
		/* nosemgrep */
		memcpy(buf, pgstat_get_entry_data(kind, header), len);
		LWLockRelease(&header->lock);

		cb(&p->key, buf, arg);
	}
	dshash_seq_term(&hstat);

	pfree(buf);
}

/* The number of entries of a kind, in one database or in all for InvalidOid. */
long
spock_pgstat_count(PgStat_Kind kind, Oid dboid)
{
	dshash_seq_status hstat;
	PgStatShared_HashEntry *p;
	long		count = 0;

	dshash_seq_init(&hstat, pgStatLocal.shared_hash, false);
	while ((p = dshash_seq_next(&hstat)) != NULL)
	{
		if (p->key.kind != kind || p->dropped ||
			SPOCK_PGSTAT_IS_MARKER(p->key))
			continue;
		if (!OidIsValid(dboid) || p->key.dboid == dboid)
			count++;
	}
	dshash_seq_term(&hstat);

	return count;
}

/*
 * Put the counts the on-disk copy has for an entry back after a crash,
 * when the statistics system starts empty.  The entry is created with
 * them, or, when a process has counted into it already in this run, its
 * first ncounters counters are added to.  Called only when the marker is
 * missing, so never on top of counts the statistics system kept.
 */
void
spock_pgstat_seed(PgStat_Kind kind, Oid dboid, uint64 objid,
				  const void *data, Size len, int ncounters)
{
	PgStat_EntryRef *ref;
	bool		created = false;

	Assert(len == pgstat_get_kind_info(kind)->shared_data_len);
	Assert((Size) ncounters * sizeof(PgStat_Counter) <= len);

	ref = pgstat_get_entry_ref(kind, dboid, objid, true, &created);
	if (ref == NULL)
		return;

	(void) pgstat_lock_entry(ref, false);
	if (created)
	{
		/* nosemgrep */
		memcpy(pgstat_get_entry_data(kind, ref->shared_stats), data, len);
	}
	else
	{
		PgStat_Counter *dst = pgstat_get_entry_data(kind, ref->shared_stats);
		const PgStat_Counter *src = data;
		int			i;

		for (i = 0; i < ncounters; i++)
			dst[i] += src[i];
	}
	pgstat_unlock_entry(ref);
}

/* Is the marker entry there? */
bool
spock_pgstat_marker_exists(void)
{
	PgStat_EntryRef *ref;

	ref = pgstat_get_entry_ref(SPOCK_PGSTAT_KIND_MARKER, InvalidOid, 0,
							   false, NULL);
	return ref != NULL && !ref->shared_entry->dropped;
}

void
spock_pgstat_marker_create(void)
{
	(void) pgstat_get_entry_ref(SPOCK_PGSTAT_KIND_MARKER, InvalidOid, 0,
								true, NULL);
}

/*
 * Let go of the references this process holds to entries that were
 * dropped.  The statistics system does this in a process that looks an
 * entry up; one that only scans, as the supervisor does, would keep a
 * dropped entry's memory until it exits.
 */
void
spock_pgstat_release_dropped(void)
{
	(void) pgstat_get_entry_ref(SPOCK_PGSTAT_KIND_MARKER, InvalidOid, 0,
								false, NULL);
}

static bool
spock_pgstat_drop_match(PgStatShared_HashEntry *entry, Datum arg)
{
	PgStat_Kind kind = (PgStat_Kind) DatumGetInt32(arg);

	return entry->key.kind == kind && !SPOCK_PGSTAT_IS_MARKER(entry->key);
}

/*
 * Drop every entry of a kind, in all databases.  One scan with the hash
 * locked exclusively, so an entry another session drops at the same time
 * is seen as dropped and skipped; entries other backends still reference
 * go once they let go.
 */
void
spock_pgstat_drop_all(PgStat_Kind kind)
{
	pgstat_drop_matching_entries(spock_pgstat_drop_match,
								 Int32GetDatum((int32) kind));
}

#endif							/* PG_VERSION_NUM >= 180000 */
