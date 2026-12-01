/*-------------------------------------------------------------------------
 *
 * spock_monitor_persist.c
 *		on-disk copy of the event history and the counters
 *
 * The event ring, the subscription counters and the channel counters of
 * spock_monitor.c live in shared memory, which a restart or a crash
 * empties.  The supervisor copies them to PGDATA/spock/ every
 * spock.monitor_flush_interval, and sooner when a warning or an error is
 * recorded, and spock_monitor_shmem_startup() reads them back when shared
 * memory is initialized, so that a restart shows the history and the
 * counts of the previous run.
 *
 *   events.log      the events in id order, appended at every flush; a
 *                   record is a SpockMonitorEvent and its CRC, so a tail
 *                   torn by a crash is cut off when it is read
 *   events.log.old  the previous events.log, kept after a rotation
 *   events.log.unusable  an events.log of another server or format
 *                   version that was found and moved out of the way
 *   stats.dat       a snapshot of the counters, rewritten through a
 *                   temporary file when they changed
 *
 * spock.reset_events() leaves a marker in the ring that is written to
 * the log like an event.  The restore and spock.event_log() forget the
 * events of that database before it.
 *
 * Event ids are handed out in shared memory before the events are on
 * disk.  So that a crash never leads to an id being used twice, the
 * header of the log reserves a block of ids ahead of use, and the run
 * after a crash starts behind the block; see spock_monitor_flush_events()
 * and spock_monitor_restore().
 *
 * All files carry the system identifier, so a copy of the data directory
 * on another cluster is ignored.  A standby has the same identifier and
 * restores the history of the primary after a promotion.
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include <sys/stat.h>
#include <unistd.h>

#include "funcapi.h"
#include "miscadmin.h"
#include "access/xlog.h"
#include "port/pg_crc32c.h"
#include "storage/fd.h"
#include "storage/ipc.h"
#include "storage/latch.h"
#include "storage/lwlock.h"
#include "storage/proc.h"
#include "storage/spin.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "utils/timestamp.h"

#include "pgstat.h"

#include "spock_group.h"
#include "spock_monitor.h"
#include "spock_worker.h"
#include "spock.h"
#if PG_VERSION_NUM >= 180000
#include "spock_channel_stat.h"
#include "spock_conflict_stat.h"
#include "spock_pgstat.h"
#endif

#include "spock_compat.h"

PG_FUNCTION_INFO_V1(spock_flush_monitor);
PG_FUNCTION_INFO_V1(spock_get_event_log);

#define SPOCK_EVENT_LOG_FILE		"events.log"
#define SPOCK_EVENT_LOG_OLD			"events.log.old"
#define SPOCK_EVENT_LOG_UNUSABLE	"events.log.unusable"
#define SPOCK_STATS_FILE			"stats.dat"
#define SPOCK_STATS_TMPFILE			"stats.dat.tmp"

#define SPOCK_EVENT_LOG_MAGIC		0x53504b45	/* "SPKE" */
#define SPOCK_STATS_MAGIC			0x53504b53	/* "SPKS" */
#define SPOCK_MONITOR_FILE_VERSION	1

/* Flags of the event log header. */
#define SPOCK_EVENT_LOG_CLEAN_SHUTDOWN	0x0001

/* How long spock.monitor_flush() waits for the supervisor. */
#define SPOCK_MONITOR_FLUSH_WAIT_MS		60000

/* Records read from the log at a time. */
#define SPOCK_EVENT_LOG_BATCH		128

typedef struct SpockEventLogHeader
{
	uint32		magic;
	uint32		version;
	uint64		system_identifier;
	uint32		record_size;	/* sizeof(SpockEventLogRecord) */
	uint32		flags;
	TimestampTz last_flush_time;
	uint64		next_event_id;	/* of the ring at the last flush */
	uint64		id_reserved;	/* no id from here on was handed out */
	pg_crc32c	crc;			/* of the fields before it */
} SpockEventLogHeader;

typedef struct SpockEventLogRecord
{
	SpockMonitorEvent event;
	pg_crc32c	crc;			/* of the event */
} SpockEventLogRecord;

/*
 * The counters.  The last two sections hold what the cumulative statistics
 * system keeps on PostgreSQL 18 and later, and are empty before that.
 */
typedef struct SpockStatsFileHeader
{
	uint32		magic;
	uint32		version;
	uint64		system_identifier;
	uint32		nsubscriptions; /* SpockStatsSubRecord entries */
	uint32		nchannels;		/* SpockStatsChannelRecord entries */
	uint32		nchannel_stats; /* SpockStatsChannelStatRecord entries */
	uint32		nconflict_stats;	/* SpockStatsConflictStatRecord entries */
	pg_crc32c	crc;			/* of everything after the header */
} SpockStatsFileHeader;

/* The fields of a SpockMonitorStatsEntry that mean something after a restart. */
typedef struct SpockStatsSubRecord
{
	SpockMonitorStatsKey key;
	int64		counter[SPOCK_MONITOR_NUM_COUNTERS];
	TimestampTz counter_time[SPOCK_MONITOR_NUM_COUNTERS];
	XLogRecPtr	last_error_lsn;
	int			last_error_sqlerrcode;
	int			last_error_pid;
	TimestampTz stats_reset;
	char		last_error_message[SPOCK_MONITOR_MESSAGE_LEN];
} SpockStatsSubRecord;

typedef struct SpockStatsChannelRecord
{
	spockStatsKey key;
	int64		counter[SPOCK_STATS_NUM_COUNTERS];
} SpockStatsChannelRecord;

#if PG_VERSION_NUM >= 180000
typedef struct SpockStatsChannelStatRecord
{
	Oid			dboid;
	Oid			subid;
	Oid			relid;
	Spock_Stat_ChannelEntry stats;
} SpockStatsChannelStatRecord;

typedef struct SpockStatsConflictStatRecord
{
	Oid			dboid;
	Oid			subid;
	Spock_Stat_StatSubEntry stats;
} SpockStatsConflictStatRecord;
#endif

/* A section of the counter file being built. */
typedef struct SpockStatsSection
{
	char	   *data;
	Size		record_size;
	uint32		count;
	uint32		room;
} SpockStatsSection;

int			spock_monitor_flush_interval = 5000;	/* ms */
int			spock_event_log_max_size = 65536;	/* kB */

/* State of the flusher, which is the supervisor. */
static MemoryContext flush_context = NULL;
static TimestampTz last_flush_at = 0;
static bool clean_flag_cleared = false;
static bool pgstat_reseeded = false;
static bool log_tail_checked = false;
static bool ids_checked = false;
static uint64 log_max_id = 0;	/* highest id found by the tail check */
static char *last_stats_image = NULL;
static Size last_stats_len = 0;
static int	flush_fd = -1;

typedef bool (*SpockEventLogCallback) (const SpockMonitorEvent *event,
									   void *arg);

static void spock_monitor_path(char *buf, const char *name);
static void spock_monitor_write_all(int fd, const void *buf, Size len,
									off_t offset, const char *path);
static void spock_monitor_read_all(int fd, void *buf, Size len,
								   off_t offset, const char *path);
static void spock_monitor_fsync_dir(void);
static void spock_monitor_rename(const char *from, const char *to);
static int	spock_monitor_open_event_log(off_t *size, bool create,
										 SpockEventLogHeader *old_hdr);
static void spock_monitor_write_log_header(int fd, uint32 flags,
										   TimestampTz now,
										   uint64 next_event_id,
										   uint64 id_reserved);
static bool spock_monitor_lift_ids(uint64 floor);
static void spock_monitor_flush_events(bool shutdown, bool copy,
									   TimestampTz now);
static char *spock_monitor_stats_image(Size *len);
static void spock_monitor_flush_stats(void);
static char *spock_monitor_read_stats(Size *len);
static void spock_monitor_reseed_pgstat(void);
static int	spock_monitor_open_log(const char *name,
								   SpockEventLogHeader *header);
static void spock_monitor_scan_fd(int fd, const char *name,
								  SpockEventLogCallback cb, void *arg);
static bool spock_monitor_scan_log(SpockEventLogCallback cb, void *arg,
								   SpockEventLogHeader *header);
static void spock_monitor_stamp_log(bool create, TimestampTz last_flush,
									uint64 next_event_id);
static int	spock_monitor_restore_stats(void);
static void spock_monitor_record_start(int nevents, int nstats,
									   bool found, bool clean,
									   TimestampTz last_flush);


/*
 * Define the GUCs.  Called from spock_monitor_init().
 */
void
spock_monitor_persist_init(void)
{
	DefineCustomIntVariable("spock.monitor_flush_interval",
							"How often the event history and the counters are written to disk.",
							"The supervisor writes the events and the counters "
							"of spock.events and spock.subscription_stats to "
							"files under the data directory at this interval, "
							"and reads them back after a restart or a crash. "
							"Zero keeps them in shared memory only.",
							&spock_monitor_flush_interval,
							5000,
							0,
							3600000,
							PGC_SIGHUP,
							GUC_UNIT_MS,
							NULL,
							NULL,
							NULL);

	DefineCustomIntVariable("spock.event_log_max_size",
							"Size at which the on-disk event log is rotated.",
							"When events.log grows past this size it is renamed "
							"to events.log.old and a new one is started, so "
							"between one and two times this size is kept.",
							&spock_event_log_max_size,
							65536,
							1024,
							INT_MAX / 1024,
							PGC_SIGHUP,
							GUC_UNIT_KB,
							NULL,
							NULL,
							NULL);
}

static void
spock_monitor_path(char *buf, const char *name)
{
	snprintf(buf, MAXPGPATH, "%s/%s/%s", DataDir, SPOCK_RES_DIRNAME, name);
}

/*
 * Write len bytes at offset, retrying short writes.  Raises on failure.
 */
static void
spock_monitor_write_all(int fd, const void *buf, Size len, off_t offset,
						const char *path)
{
	const char *p = buf;

	while (len > 0)
	{
		ssize_t		n;

		errno = 0;
		n = pg_pwrite(fd, p, len, offset);
		if (n < 0)
		{
			if (errno == EINTR)
				continue;
			ereport(ERROR,
					(errcode_for_file_access(),
					 errmsg("could not write to file \"%s\": %m", path)));
		}
		if (n == 0)
		{
			/* A zero return means the disk is full. */
			errno = ENOSPC;
			ereport(ERROR,
					(errcode_for_file_access(),
					 errmsg("could not write to file \"%s\": %m", path)));
		}
		p += n;
		len -= n;
		offset += n;
	}
}

/*
 * Read exactly len bytes at offset.  Raises on an I/O error or a short
 * read; the callers check the file size first.
 */
static void
spock_monitor_read_all(int fd, void *buf, Size len, off_t offset,
					   const char *path)
{
	char	   *p = buf;

	while (len > 0)
	{
		ssize_t		n;

		errno = 0;
		n = pg_pread(fd, p, len, offset);
		if (n < 0)
		{
			if (errno == EINTR)
				continue;
			ereport(ERROR,
					(errcode_for_file_access(),
					 errmsg("could not read file \"%s\": %m", path)));
		}
		if (n == 0)
			ereport(ERROR,
					(errcode(ERRCODE_DATA_CORRUPTED),
					 errmsg("could not read file \"%s\": unexpected end of file",
							path)));
		p += n;
		len -= n;
		offset += n;
	}
}


/* ----------------------------------------------------------------------
 * Writing, in the supervisor
 * ----------------------------------------------------------------------
 */

/*
 * The time the supervisor may wait before it has to flush, given the
 * timeout it would wait otherwise.
 */
long
spock_monitor_flush_timeout(long timeout)
{
	if (SpockMonitorShm == NULL || spock_monitor_flush_interval == 0)
		return timeout;
	return Min(timeout, (long) spock_monitor_flush_interval);
}

/*
 * Write the ring and the counters to disk when the interval has passed or
 * a flush was requested.  Called by the supervisor at every wakeup, and
 * with shutdown set from its exit callback, where everything is written
 * and the log is marked as cleanly closed.
 *
 * With the copy turned off only the header of an existing log is kept
 * current, at shutdown and when the event ids come near the reserved
 * ones, so that a later run with the copy on continues the ids.
 *
 * An I/O error is logged and the flush is tried again at the next
 * wakeup; it must not take the supervisor down.  The copies out of
 * shared memory are made under the locks and the files are written
 * without them.  Nothing is allocated under a lock either, but the
 * supervisor is not in a transaction, so no abort would release a lock
 * an error did leave behind; the catch block does.
 */
void
spock_monitor_flush(bool shutdown)
{
	TimestampTz now;
	MemoryContext oldcxt;
	bool		copy = spock_monitor_flush_interval > 0;

	if (SpockMonitorShm == NULL)
		return;

	if (flush_context == NULL)
		flush_context = AllocSetContextCreate(TopMemoryContext,
											  "spock monitor flush",
											  ALLOCSET_DEFAULT_SIZES);

	/*
	 * Before anything else of this run, put back into the statistics system
	 * what a crash took out of it.  This comes before the workers are started
	 * and does not depend on the copy being on or on a file being writable.
	 */
	if (!pgstat_reseeded)
	{
		pgstat_reseeded = true;
		oldcxt = MemoryContextSwitchTo(flush_context);
		spock_monitor_reseed_pgstat();
		MemoryContextSwitchTo(oldcxt);
		MemoryContextReset(flush_context);
	}

	now = GetCurrentTimestamp();
	if (!copy)
	{
		if (!shutdown && !SpockMonitorShm->flush_requested)
			return;
	}
	else if (!shutdown && clean_flag_cleared &&
			 !SpockMonitorShm->flush_requested &&
			 !TimestampDifferenceExceeds(last_flush_at, now,
										 spock_monitor_flush_interval))
		return;

	oldcxt = MemoryContextSwitchTo(flush_context);

	/* A request made while we write is served by the next flush. */
	SpockMonitorShm->flush_requested = false;

	PG_TRY();
	{
#if PG_VERSION_NUM >= 180000
		spock_pgstat_release_dropped();
#endif
		spock_monitor_flush_events(shutdown, copy, now);

		if (copy)
		{
			spock_monitor_flush_stats();

			LWLockAcquire(SpockMonitorShm->lock, LW_EXCLUSIVE);
			SpockMonitorShm->last_flush_time = now;
			SpockMonitorShm->flush_generation++;
			LWLockRelease(SpockMonitorShm->lock);
		}
	}
	PG_CATCH();
	{
		LWLockReleaseAll();
		if (flush_fd >= 0)
		{
			int			fd = flush_fd;

			flush_fd = -1;
			CloseTransientFile(fd);
		}
		EmitErrorReport();
		FlushErrorState();
	}
	PG_END_TRY();

	last_flush_at = now;
	MemoryContextSwitchTo(oldcxt);
	MemoryContextReset(flush_context);
}

static void
spock_monitor_write_log_header(int fd, uint32 flags, TimestampTz now,
							   uint64 next_event_id, uint64 id_reserved)
{
	SpockEventLogHeader hdr;
	char		path[MAXPGPATH];

	spock_monitor_path(path, SPOCK_EVENT_LOG_FILE);

	memset(&hdr, 0, sizeof(hdr));
	hdr.magic = SPOCK_EVENT_LOG_MAGIC;
	hdr.version = SPOCK_MONITOR_FILE_VERSION;
	hdr.system_identifier = GetSystemIdentifier();
	hdr.record_size = sizeof(SpockEventLogRecord);
	hdr.flags = flags;
	hdr.last_flush_time = now;
	hdr.next_event_id = next_event_id;
	hdr.id_reserved = id_reserved;
	INIT_CRC32C(hdr.crc);
	COMP_CRC32C(hdr.crc, &hdr, offsetof(SpockEventLogHeader, crc));
	FIN_CRC32C(hdr.crc);

	spock_monitor_write_all(fd, &hdr, sizeof(hdr), 0, path);
}

/* Is this a header of a log this server can append to? */
static bool
spock_monitor_log_header_ok(const SpockEventLogHeader *hdr)
{
	return hdr->magic == SPOCK_EVENT_LOG_MAGIC &&
		hdr->version == SPOCK_MONITOR_FILE_VERSION &&
		hdr->system_identifier == GetSystemIdentifier() &&
		hdr->record_size == sizeof(SpockEventLogRecord);
}

/*
 * Are the fields of the header that change at every flush what was
 * written?  The header is rewritten in place, so a crash can tear it; the
 * records after it are still good then, and only these fields are not
 * used.
 */
static bool
spock_monitor_log_header_whole(const SpockEventLogHeader *hdr)
{
	pg_crc32c	crc;

	INIT_CRC32C(crc);
	COMP_CRC32C(crc, hdr, offsetof(SpockEventLogHeader, crc));
	FIN_CRC32C(crc);
	return EQ_CRC32C(crc, hdr->crc);
}

/*
 * Make a file created in, or renamed within, the directory of the files
 * durable.  A failure is logged only: these files are a copy of what is
 * in memory, and nothing here may raise the PANIC that core uses for a
 * failed fsync of its own data.
 */
static void
spock_monitor_fsync_dir(void)
{
	char		dir[MAXPGPATH];
	int			fd;

	snprintf(dir, sizeof(dir), "%s/%s", DataDir, SPOCK_RES_DIRNAME);
	fd = OpenTransientFile(dir, O_RDONLY | PG_BINARY);
	if (fd < 0)
	{
		ereport(LOG,
				(errcode_for_file_access(),
				 errmsg("could not open directory \"%s\": %m", dir)));
		return;
	}
	if (pg_fsync(fd) != 0)
		ereport(LOG,
				(errcode_for_file_access(),
				 errmsg("could not fsync directory \"%s\": %m", dir)));
	CloseTransientFile(fd);
}

/* Rename a file that was already fsynced, and make the rename durable. */
static void
spock_monitor_rename(const char *from, const char *to)
{
	if (rename(from, to) != 0)
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not rename file \"%s\" to \"%s\": %m",
						from, to)));
	spock_monitor_fsync_dir();
}

/*
 * Rename events.log to events.log.old.
 */
static void
spock_monitor_rotate_event_log(void)
{
	char		path[MAXPGPATH];
	char		oldpath[MAXPGPATH];

	spock_monitor_path(path, SPOCK_EVENT_LOG_FILE);
	spock_monitor_path(oldpath, SPOCK_EVENT_LOG_OLD);
	spock_monitor_rename(path, oldpath);
}

/*
 * Open the event log for appending and return its size, or -1 when there
 * is none and create is false.  A missing or empty file gets a header.  A
 * file of another server, version or record layout is moved aside rather
 * than appended to, and a tail left by a write that was cut short, a
 * partial record or whole records that never made it to disk, is
 * truncated once per run, so that the records written now follow a
 * readable one.  old_hdr gets the header found, zeroed where it cannot be
 * trusted.
 */
static int
spock_monitor_open_event_log(off_t *size, bool create,
							 SpockEventLogHeader *old_hdr)
{
	char		dir[MAXPGPATH];
	char		path[MAXPGPATH];
	int			fd;
	off_t		len;
	bool		moved = false;

	memset(old_hdr, 0, sizeof(SpockEventLogHeader));

	snprintf(dir, sizeof(dir), "%s/%s", DataDir, SPOCK_RES_DIRNAME);
	if (create)
		(void) pg_mkdir_p(dir, S_IRWXU);
	spock_monitor_path(path, SPOCK_EVENT_LOG_FILE);

retry:
	fd = OpenTransientFile(path,
						   O_RDWR | (create ? O_CREAT : 0) | PG_BINARY);
	if (fd < 0)
	{
		if (!create && errno == ENOENT)
			return -1;
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not open file \"%s\": %m", path)));
	}
	flush_fd = fd;

	len = lseek(fd, 0, SEEK_END);
	if (len < 0)
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not seek to end of file \"%s\": %m", path)));

	if (len >= (off_t) sizeof(SpockEventLogHeader))
	{
		SpockEventLogHeader hdr;
		off_t		records;
		off_t		whole;

		spock_monitor_read_all(fd, &hdr, sizeof(hdr), 0, path);
		if (!spock_monitor_log_header_ok(&hdr))
		{
			char		badpath[MAXPGPATH];

			flush_fd = -1;
			CloseTransientFile(fd);
			if (!create)
				return -1;
			if (moved)
				ereport(ERROR,
						(errmsg("spock event log \"%s\" is not usable after it was moved aside",
								path)));

			/* Not over events.log.old, which may be a good one of ours. */
			spock_monitor_path(badpath, SPOCK_EVENT_LOG_UNUSABLE);
			ereport(LOG,
					(errmsg("spock event log \"%s\" belongs to another server or version, moved to \"%s\"",
							path, badpath)));
			spock_monitor_rename(path, badpath);
			moved = true;
			goto retry;
		}
		if (spock_monitor_log_header_whole(&hdr))
			*old_hdr = hdr;

		records = len - sizeof(SpockEventLogHeader);
		whole = records - records % sizeof(SpockEventLogRecord);
		if (whole != records)
		{
			len = sizeof(SpockEventLogHeader) + whole;
			if (ftruncate(fd, len) != 0)
				ereport(ERROR,
						(errcode_for_file_access(),
						 errmsg("could not truncate file \"%s\": %m", path)));
			ereport(LOG,
					(errmsg("spock event log \"%s\" ended in a partial record, truncated",
							path)));
		}

		/*
		 * A crash can also leave whole-sized records that were never written,
		 * as a file whose size grew before its data was out.  A scan stops at
		 * the first record with a bad CRC, so anything appended after one
		 * would never be read again.  Records written by this run are known
		 * to be whole, so the check is done once, at the first flush of the
		 * run.  It also finds the highest event id in the file, for
		 * spock_monitor_lift_ids().
		 */
		if (!log_tail_checked)
		{
			SpockEventLogRecord *batch;
			off_t		offset = sizeof(SpockEventLogHeader);
			bool		readable = true;

			log_max_id = 0;
			batch = palloc(SPOCK_EVENT_LOG_BATCH * sizeof(SpockEventLogRecord));
			while (readable && offset < len)
			{
				int			n = (int) Min((len - offset) / sizeof(SpockEventLogRecord),
										  SPOCK_EVENT_LOG_BATCH);
				int			i;

				spock_monitor_read_all(fd, batch,
									   n * sizeof(SpockEventLogRecord),
									   offset, path);
				for (i = 0; i < n; i++)
				{
					pg_crc32c	crc;

					INIT_CRC32C(crc);
					COMP_CRC32C(crc, &batch[i].event,
								sizeof(SpockMonitorEvent));
					FIN_CRC32C(crc);
					if (!EQ_CRC32C(crc, batch[i].crc))
					{
						readable = false;
						break;
					}
					if (batch[i].event.event_type != SPOCK_EVENT_RESET_MARKER &&
						batch[i].event.event_id > log_max_id)
						log_max_id = batch[i].event.event_id;
					offset += sizeof(SpockEventLogRecord);
				}
			}
			pfree(batch);

			if (offset < len)
			{
				if (ftruncate(fd, offset) != 0)
					ereport(ERROR,
							(errcode_for_file_access(),
							 errmsg("could not truncate file \"%s\": %m",
									path)));
				ereport(LOG,
						(errmsg("spock event log \"%s\" ended in %lld unreadable bytes, truncated",
								path, (long long) (len - offset))));
				len = offset;
			}
		}
	}
	else
	{
		/* New, or too short to hold a header: start over. */
		if (len > 0 && ftruncate(fd, 0) != 0)
			ereport(ERROR,
					(errcode_for_file_access(),
					 errmsg("could not truncate file \"%s\": %m", path)));
		len = 0;
	}

	log_tail_checked = true;
	*size = len;
	return fd;
}

/*
 * Make sure the ring entries not yet on disk have ids above everything
 * the log has or has reserved.
 *
 * The restore at startup continues the ids of the log, so this finds
 * nothing to do.  It is for a start that could not read the log: the ids
 * then began at 1 again, and records appended with them would be hidden
 * behind the higher ones written before, from spock.event_log() and from
 * the next restore.  The entries not yet written, and the next id, are
 * moved up.  Returns whether an entry of the ring changed, in which case
 * the caller's copy of the ring is stale.
 */
static bool
spock_monitor_lift_ids(uint64 floor)
{
	uint64		oldest;
	uint64		lowest = 0;
	uint64		delta = 0;
	bool		changed = false;
	int			i;

	LWLockAcquire(SpockMonitorShm->lock, LW_EXCLUSIVE);
	oldest = SpockMonitorShm->ring_seq - SpockMonitorShm->event_count;
	for (i = 0; i < SpockMonitorShm->event_count; i++)
	{
		int			idx = (SpockMonitorShm->event_head + i) %
			SpockMonitorShm->event_capacity;
		SpockMonitorEvent *event = &SpockMonitorShm->events[idx];

		if (oldest + i < SpockMonitorShm->flushed_seq ||
			event->event_type == SPOCK_EVENT_RESET_MARKER)
			continue;
		if (lowest == 0)
		{
			lowest = event->event_id;
			if (lowest >= floor)
				break;
			delta = floor - lowest;
		}
		event->event_id += delta;
		changed = true;
	}
	if (changed)
		SpockMonitorShm->next_event_id += delta;
	else if (lowest == 0 && SpockMonitorShm->next_event_id < floor)
		SpockMonitorShm->next_event_id = floor;
	LWLockRelease(SpockMonitorShm->lock);

	if (changed)
		ereport(LOG,
				(errmsg("spock monitor: event ids moved up by " UINT64_FORMAT " to continue those of the event log",
						delta)));
	return changed;
}

/*
 * Append the ring entries not yet on disk, and keep the header's flags,
 * flush time and ids current.  Without copy only the header of an
 * existing log is rewritten.
 */
static void
spock_monitor_flush_events(bool shutdown, bool copy, TimestampTz now)
{
	SpockEventLogRecord *recs = NULL;
	SpockEventLogHeader old_hdr;
	uint64		first;
	uint64		last;
	uint64		oldest;
	uint64		lost = 0;
	uint64		next_event_id;
	uint64		id_reserved;
	int			nrecs = 0;
	int			i;
	int			fd;
	off_t		size;
	char		path[MAXPGPATH];

	spock_monitor_path(path, SPOCK_EVENT_LOG_FILE);

	fd = spock_monitor_open_event_log(&size, copy, &old_hdr);
	if (fd < 0)
		return;

	if (!ids_checked)
	{
		uint64		floor = log_max_id + 1;

		/*
		 * What the log reserved counts unless this run wrote it, which is
		 * what the restore does when it can read the log.
		 */
		if (SpockMonitorShm->id_reserved == 0 && floor < old_hdr.id_reserved)
			floor = old_hdr.id_reserved;
		(void) spock_monitor_lift_ids(floor);
		ids_checked = true;
	}

	LWLockAcquire(SpockMonitorShm->lock, LW_SHARED);
	oldest = SpockMonitorShm->ring_seq - SpockMonitorShm->event_count;
	first = SpockMonitorShm->flushed_seq;
	last = SpockMonitorShm->ring_seq;
	next_event_id = SpockMonitorShm->next_event_id;
	LWLockRelease(SpockMonitorShm->lock);

	if (copy)
	{
		if (first < oldest)
		{
			lost = oldest - first;
			first = oldest;
		}
		nrecs = (int) (last - first);

		/* Allocated outside the lock: palloc may raise. */
		if (nrecs > 0)
			recs = palloc(nrecs * sizeof(SpockEventLogRecord));

		LWLockAcquire(SpockMonitorShm->lock, LW_SHARED);

		/*
		 * The ring may have moved on since the sizes were read: entries added
		 * after "last" wait for the next flush, entries before "first" that
		 * were overwritten meanwhile are gone, and a reset may have packed
		 * the ring and moved flushed_seq up.  Only fewer entries than planned
		 * can result, so the buffer is large enough.
		 */
		oldest = SpockMonitorShm->ring_seq - SpockMonitorShm->event_count;
		if (first < SpockMonitorShm->flushed_seq)
			first = SpockMonitorShm->flushed_seq;
		if (first < oldest)
		{
			lost += oldest - first;
			first = oldest;
		}
		nrecs = first < last ? (int) (last - first) : 0;
		for (i = 0; i < nrecs; i++)
		{
			int			idx = (SpockMonitorShm->event_head +
							   (int) (first - oldest) + i) %
				SpockMonitorShm->event_capacity;

			recs[i].event = SpockMonitorShm->events[idx];
		}
		next_event_id = SpockMonitorShm->next_event_id;
		LWLockRelease(SpockMonitorShm->lock);

		for (i = 0; i < nrecs; i++)
		{
			INIT_CRC32C(recs[i].crc);
			COMP_CRC32C(recs[i].crc, &recs[i].event, sizeof(SpockMonitorEvent));
			FIN_CRC32C(recs[i].crc);
		}

		if (lost > 0)
			ereport(LOG,
					(errmsg("spock monitor: " UINT64_FORMAT " events were overwritten before they were written to the event log",
							lost)));
	}

	if (size == 0)
		size = sizeof(SpockEventLogHeader);
	if (nrecs > 0)
	{
		spock_monitor_write_all(fd, recs, nrecs * sizeof(SpockEventLogRecord),
								size, path);
		size += nrecs * sizeof(SpockEventLogRecord);
	}

	/*
	 * The header says whether the log was closed by a shutdown, which only
	 * the shutdown flush sets, and which ids may have been handed out.  A run
	 * that ends in a crash loses the ids it gave to events it had not written
	 * yet, so a block of them is reserved here ahead of use, and the next run
	 * starts after the block.  A request to flush comes when half of it is
	 * used.
	 */
	id_reserved = shutdown ? next_event_id :
		next_event_id + SPOCK_EVENT_ID_BLOCK;
	spock_monitor_write_log_header(fd,
								   shutdown ? SPOCK_EVENT_LOG_CLEAN_SHUTDOWN : 0,
								   copy ? now : old_hdr.last_flush_time,
								   next_event_id, id_reserved);
	clean_flag_cleared = true;

	/*
	 * Not data_sync_elevel(): a PANIC is for files the server cannot run
	 * without.  The records stay in the ring and are written again by the
	 * next flush, and a reader drops a record it has seen by its id.
	 */
	if (pg_fsync(fd) != 0)
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not fsync file \"%s\": %m", path)));
	flush_fd = -1;
	if (CloseTransientFile(fd) != 0)
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not close file \"%s\": %m", path)));
	if (old_hdr.magic == 0)
		spock_monitor_fsync_dir();

	LWLockAcquire(SpockMonitorShm->lock, LW_EXCLUSIVE);
	if (copy && SpockMonitorShm->flushed_seq < last)
		SpockMonitorShm->flushed_seq = last;
	SpockMonitorShm->id_reserved = id_reserved;
	LWLockRelease(SpockMonitorShm->lock);

	if (recs != NULL)
		pfree(recs);

	if (size > (off_t) spock_event_log_max_size * 1024 && !shutdown)
		spock_monitor_rotate_event_log();
}

/*
 * The counters as one block of bytes: header, subscription records,
 * channel records.
 */
#if PG_VERSION_NUM >= 180000
/*
 * The next free record of a section, or NULL when it is full.  The
 * sections are sized before the statistics hash is scanned, because the
 * scan holds a partition lock of that hash and an allocation must not
 * fail under it; an entry that does not fit waits for the next flush.
 */
static void *
spock_monitor_section_add(SpockStatsSection *section)
{
	if (section->count == section->room)
		return NULL;
	return section->data + section->count++ * section->record_size;
}

static void
spock_monitor_section_size(SpockStatsSection *section, Size record_size,
						   long room)
{
	section->record_size = record_size;
	section->room = room;
	section->count = 0;
	section->data = palloc0(room * record_size);
}

/* Collect one entry of the statistics system into its section. */
static void
spock_monitor_channel_stat_cb(const PgStat_HashKey *key, const void *data,
							  void *arg)
{
	SpockStatsChannelStatRecord *rec = spock_monitor_section_add(arg);

	if (rec == NULL)
		return;
	rec->dboid = key->dboid;
	rec->subid = SPOCK_CHANNEL_SUBID(key->objid);
	rec->relid = SPOCK_CHANNEL_RELID(key->objid);
	memcpy(&rec->stats, data, sizeof(rec->stats));	/* nosemgrep */
}

static void
spock_monitor_conflict_stat_cb(const PgStat_HashKey *key, const void *data,
							   void *arg)
{
	SpockStatsConflictStatRecord *rec = spock_monitor_section_add(arg);

	if (rec == NULL)
		return;
	rec->dboid = key->dboid;
	rec->subid = (Oid) key->objid;
	memcpy(&rec->stats, data, sizeof(rec->stats));	/* nosemgrep */
}
#endif

/*
 * The counters as one block of bytes: header, subscription records,
 * channel records, and on PostgreSQL 18 and later the channel and
 * conflict entries of the statistics system.
 */
static char *
spock_monitor_stats_image(Size *len)
{
	SpockStatsFileHeader *hdr;
	SpockStatsSection subs = {NULL, sizeof(SpockStatsSubRecord), 0, 0};
	SpockStatsSection chans = {NULL, sizeof(SpockStatsChannelRecord), 0, 0};
	SpockStatsSection chan_stats = {NULL, 1, 0, 0};
	SpockStatsSection confl_stats = {NULL, 1, 0, 0};
	HASH_SEQ_STATUS seq;
	SpockMonitorStatsEntry *sentry;
	spockStatsEntry *centry;
	long		nsubs_room;
	long		nchans_room;
	char	   *image;
	char	   *p;
	Size		size;
	pg_crc32c	crc;

	/*
	 * Size the shared memory sections outside the locks, with room for
	 * entries added in between; any beyond that wait for the next flush. The
	 * sections are not grown under a lock, since palloc may raise.
	 */
	LWLockAcquire(SpockMonitorShm->lock, LW_SHARED);
	nsubs_room = hash_get_num_entries(SpockMonitorStatsHash) + 16;
	LWLockRelease(SpockMonitorShm->lock);
	LWLockAcquire(SpockCtx->lock, LW_SHARED);
	nchans_room = hash_get_num_entries(SpockHash) + 64;
	LWLockRelease(SpockCtx->lock);

	subs.room = nsubs_room;
	subs.data = palloc0(subs.room * subs.record_size);
	chans.room = nchans_room;
	chans.data = palloc0(chans.room * chans.record_size);

	LWLockAcquire(SpockMonitorShm->lock, LW_SHARED);
	hash_seq_init(&seq, SpockMonitorStatsHash);
	while ((sentry = hash_seq_search(&seq)) != NULL)
	{
		SpockStatsSubRecord *rec;

		if (sentry->dropped)
			continue;
		if (subs.count >= subs.room)
		{
			hash_seq_term(&seq);
			break;
		}
		rec = (SpockStatsSubRecord *) subs.data + subs.count++;

		rec->key = sentry->key;
		SpinLockAcquire(&sentry->mutex);
		memcpy(rec->counter, sentry->counter, sizeof(rec->counter));	/* nosemgrep */
		memcpy(rec->counter_time, sentry->counter_time, /* nosemgrep */
			   sizeof(rec->counter_time));
		rec->last_error_lsn = sentry->last_error_lsn;
		rec->last_error_sqlerrcode = sentry->last_error_sqlerrcode;
		rec->last_error_pid = sentry->last_error_pid;
		rec->stats_reset = sentry->stats_reset;
		memcpy(rec->last_error_message, sentry->last_error_message, /* nosemgrep */
			   sizeof(rec->last_error_message));
		SpinLockRelease(&sentry->mutex);
	}
	LWLockRelease(SpockMonitorShm->lock);

	LWLockAcquire(SpockCtx->lock, LW_SHARED);
	hash_seq_init(&seq, SpockHash);
	while ((centry = hash_seq_search(&seq)) != NULL)
	{
		SpockStatsChannelRecord *rec;

		if (chans.count >= chans.room)
		{
			hash_seq_term(&seq);
			break;
		}
		rec = (SpockStatsChannelRecord *) chans.data + chans.count++;

		rec->key = centry->key;
		SpinLockAcquire(&centry->mutex);
		memcpy(rec->counter, centry->counter, sizeof(rec->counter));	/* nosemgrep */
		SpinLockRelease(&centry->mutex);
	}
	LWLockRelease(SpockCtx->lock);

#if PG_VERSION_NUM >= 180000
	spock_monitor_section_size(&chan_stats,
							   sizeof(SpockStatsChannelStatRecord),
							   spock_stat_channel_entries(InvalidOid) + 64);
	spock_stat_channel_foreach(spock_monitor_channel_stat_cb, &chan_stats);
	spock_monitor_section_size(&confl_stats,
							   sizeof(SpockStatsConflictStatRecord),
							   spock_stat_conflict_entries() + 16);
	spock_stat_conflict_foreach(spock_monitor_conflict_stat_cb, &confl_stats);
#endif

	size = sizeof(SpockStatsFileHeader) +
		subs.count * subs.record_size +
		chans.count * chans.record_size +
		chan_stats.count * chan_stats.record_size +
		confl_stats.count * confl_stats.record_size;
	image = palloc0(size);
	hdr = (SpockStatsFileHeader *) image;
	p = image + sizeof(SpockStatsFileHeader);
	memcpy(p, subs.data, subs.count * subs.record_size);	/* nosemgrep */
	p += subs.count * subs.record_size;
	memcpy(p, chans.data, chans.count * chans.record_size); /* nosemgrep */
	p += chans.count * chans.record_size;
	if (chan_stats.count > 0)
		memcpy(p, chan_stats.data, chan_stats.count * chan_stats.record_size);	/* nosemgrep */
	p += chan_stats.count * chan_stats.record_size;
	if (confl_stats.count > 0)
		memcpy(p, confl_stats.data, /* nosemgrep */
			   confl_stats.count * confl_stats.record_size);

	hdr->magic = SPOCK_STATS_MAGIC;
	hdr->version = SPOCK_MONITOR_FILE_VERSION;
	hdr->system_identifier = GetSystemIdentifier();
	hdr->nsubscriptions = subs.count;
	hdr->nchannels = chans.count;
	hdr->nchannel_stats = chan_stats.count;
	hdr->nconflict_stats = confl_stats.count;

	INIT_CRC32C(crc);
	COMP_CRC32C(crc, image + sizeof(SpockStatsFileHeader),
				size - sizeof(SpockStatsFileHeader));
	FIN_CRC32C(crc);
	hdr->crc = crc;

	*len = size;
	return image;
}

/*
 * Rewrite stats.dat when the counters changed since the last write.
 */
static void
spock_monitor_flush_stats(void)
{
	char	   *image;
	Size		len;
	char		tmppath[MAXPGPATH];
	char		path[MAXPGPATH];
	int			fd;

	image = spock_monitor_stats_image(&len);

	if (last_stats_image != NULL && last_stats_len == len &&
		memcmp(last_stats_image, image, len) == 0)
		return;

	spock_monitor_path(tmppath, SPOCK_STATS_TMPFILE);
	spock_monitor_path(path, SPOCK_STATS_FILE);

	fd = OpenTransientFile(tmppath, O_WRONLY | O_CREAT | O_TRUNC | PG_BINARY);
	if (fd < 0)
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not create file \"%s\": %m", tmppath)));
	flush_fd = fd;

	spock_monitor_write_all(fd, image, len, 0, tmppath);

	/* Not data_sync_elevel(), see spock_monitor_flush_events(). */
	if (pg_fsync(fd) != 0)
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not fsync file \"%s\": %m", tmppath)));
	flush_fd = -1;
	if (CloseTransientFile(fd) != 0)
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not close file \"%s\": %m", tmppath)));

	spock_monitor_rename(tmppath, path);

	if (last_stats_image != NULL)
	{
		pfree(last_stats_image);
		last_stats_image = NULL;
		last_stats_len = 0;
	}
	last_stats_image = MemoryContextAlloc(TopMemoryContext, len);
	memcpy(last_stats_image, image, len);	/* nosemgrep */
	last_stats_len = len;
}


/* ----------------------------------------------------------------------
 * Reading
 * ----------------------------------------------------------------------
 */

/*
 * Open a log file for reading.  Returns -1 when there is none or it is
 * not one of this server.  header gets its header, zeroed where a torn
 * write left it unusable; the records are read all the same.
 */
static int
spock_monitor_open_log(const char *name, SpockEventLogHeader *header)
{
	char		path[MAXPGPATH];
	int			fd;
	off_t		len;
	SpockEventLogHeader hdr;
	bool		ok = false;

	memset(header, 0, sizeof(SpockEventLogHeader));
	spock_monitor_path(path, name);

	fd = OpenTransientFile(path, O_RDONLY | PG_BINARY);
	if (fd < 0)
	{
		if (errno == ENOENT)
			return -1;
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not open file \"%s\": %m", path)));
	}

	PG_TRY();
	{
		len = lseek(fd, 0, SEEK_END);
		if (len >= (off_t) sizeof(SpockEventLogHeader))
		{
			spock_monitor_read_all(fd, &hdr, sizeof(hdr), 0, path);
			if (spock_monitor_log_header_ok(&hdr))
			{
				ok = true;
				if (spock_monitor_log_header_whole(&hdr))
					*header = hdr;
			}
			else
				ereport(LOG,
						(errmsg("spock event log \"%s\" belongs to another server or version, ignored",
								path)));
		}
	}
	PG_CATCH();
	{
		CloseTransientFile(fd);
		PG_RE_THROW();
	}
	PG_END_TRY();

	if (!ok)
	{
		CloseTransientFile(fd);
		return -1;
	}
	return fd;
}

/*
 * Call cb for every readable record of an open log file, oldest first,
 * until it returns false.  A record with a bad CRC ends the scan:
 * everything after it was written after a crash cut it short.  So does
 * the end of the file when it comes before the size measured, since the
 * supervisor may have cut an unreadable tail off meanwhile.
 */
static void
spock_monitor_scan_fd(int fd, const char *name, SpockEventLogCallback cb,
					  void *arg)
{
	char		path[MAXPGPATH];
	off_t		len;
	off_t		offset;
	SpockEventLogRecord *batch;
	bool		keep_going = true;

	spock_monitor_path(path, name);

	len = lseek(fd, 0, SEEK_END);
	batch = palloc(SPOCK_EVENT_LOG_BATCH * sizeof(SpockEventLogRecord));
	offset = sizeof(SpockEventLogHeader);
	while (keep_going && offset + (off_t) sizeof(SpockEventLogRecord) <= len)
	{
		int			n = (int) Min((len - offset) / sizeof(SpockEventLogRecord),
								  SPOCK_EVENT_LOG_BATCH);
		Size		want = n * sizeof(SpockEventLogRecord);
		Size		got = 0;
		int			i;

		while (got < want)
		{
			ssize_t		r;

			r = pg_pread(fd, (char *) batch + got, want - got, offset + got);
			if (r < 0)
			{
				if (errno == EINTR)
					continue;
				ereport(ERROR,
						(errcode_for_file_access(),
						 errmsg("could not read file \"%s\": %m", path)));
			}
			if (r == 0)
				break;
			got += r;
		}
		if (got < want)
		{
			n = got / sizeof(SpockEventLogRecord);
			keep_going = false;
		}

		for (i = 0; i < n; i++)
		{
			pg_crc32c	crc;

			INIT_CRC32C(crc);
			COMP_CRC32C(crc, &batch[i].event, sizeof(SpockMonitorEvent));
			FIN_CRC32C(crc);
			if (!EQ_CRC32C(crc, batch[i].crc))
			{
				ereport(LOG,
						(errmsg("spock event log \"%s\" has a damaged record at offset %lld, the rest is ignored",
								path,
								(long long) (offset + i * sizeof(SpockEventLogRecord)))));
				keep_going = false;
				break;
			}

			/* The detail must be a string whatever is on disk. */
			batch[i].event.detail[SPOCK_MONITOR_MESSAGE_LEN - 1] = '\0';

			if (!cb(&batch[i].event, arg))
			{
				keep_going = false;
				break;
			}
		}
		offset += want;
	}

	pfree(batch);
}

/*
 * Scan the rotated log, then the current one, whose header is returned.
 * Returns whether either exists.  Without a current log, as after a crash
 * between a rotation and the next flush, the rotated one's header stands
 * in: it was rewritten by the flush that rotated it.  Only for the
 * restore, which is alone with the files.
 */
static bool
spock_monitor_scan_log(SpockEventLogCallback cb, void *arg,
					   SpockEventLogHeader *header)
{
	SpockEventLogHeader old_hdr;
	SpockEventLogHeader hdr;
	volatile int old_fd = -1;
	volatile int fd = -1;

	PG_TRY();
	{
		old_fd = spock_monitor_open_log(SPOCK_EVENT_LOG_OLD, &old_hdr);
		fd = spock_monitor_open_log(SPOCK_EVENT_LOG_FILE, &hdr);
		if (old_fd >= 0 && cb != NULL)
			spock_monitor_scan_fd(old_fd, SPOCK_EVENT_LOG_OLD, cb, arg);
		if (fd >= 0 && cb != NULL)
			spock_monitor_scan_fd(fd, SPOCK_EVENT_LOG_FILE, cb, arg);
	}
	PG_FINALLY();
	{
		if (old_fd >= 0)
			CloseTransientFile(old_fd);
		if (fd >= 0)
			CloseTransientFile(fd);
	}
	PG_END_TRY();

	*header = fd >= 0 ? hdr : old_hdr;
	return fd >= 0 || old_fd >= 0;
}


/* ----------------------------------------------------------------------
 * Restore at startup
 * ----------------------------------------------------------------------
 */

typedef struct SpockRestoreState
{
	uint64		max_id;			/* highest event id seen */
	int			nevents;		/* events put into the ring */
	int			nskipped;		/* duplicates and events reset away */

	/* the last reset marker applied, to skip one written twice */
	TimestampTz last_marker_time;
	Oid			last_marker_dboid;
	int			last_marker_pid;
} SpockRestoreState;

/*
 * Drop the ring entries a reset marker of dboid refers to: those of that
 * database and those recorded outside any database, as
 * spock.reset_events() does.  Compacts in place, in ring order, which is
 * safe because an entry is only ever moved towards the head.
 */
static void
spock_monitor_ring_forget(Oid dboid)
{
	int			kept = 0;
	int			i;

	for (i = 0; i < SpockMonitorShm->event_count; i++)
	{
		int			src = (SpockMonitorShm->event_head + i) %
			SpockMonitorShm->event_capacity;
		SpockMonitorEvent *event = &SpockMonitorShm->events[src];

		if (event->dboid == dboid || !OidIsValid(event->dboid))
			continue;
		if (kept != i)
		{
			int			dst = (SpockMonitorShm->event_head + kept) %
				SpockMonitorShm->event_capacity;

			SpockMonitorShm->events[dst] = *event;
		}
		kept++;
	}
	SpockMonitorShm->event_count = kept;
}

/* Put one record of the log into the ring. */
static bool
spock_monitor_restore_cb(const SpockMonitorEvent *event, void *arg)
{
	SpockRestoreState *state = arg;

	if (event->event_type == SPOCK_EVENT_RESET_MARKER)
	{
		int			before = SpockMonitorShm->event_count;

		/*
		 * A flush that failed between writing and noting what it wrote is
		 * retried whole, so a marker can be in the log twice.  Events are
		 * skipped by their ids; the same marker applied again would wrongly
		 * drop the events restored since.
		 */
		if (event->event_time == state->last_marker_time &&
			event->dboid == state->last_marker_dboid &&
			event->pid == state->last_marker_pid)
		{
			state->nskipped++;
			return true;
		}
		state->last_marker_time = event->event_time;
		state->last_marker_dboid = event->dboid;
		state->last_marker_pid = event->pid;

		spock_monitor_ring_forget(event->dboid);
		state->nskipped += before - SpockMonitorShm->event_count;
		state->nevents -= before - SpockMonitorShm->event_count;
		return true;
	}

	/* Unknown to this version, or written twice after a failed flush. */
	if (event->event_type < 0 || event->event_type >= SPOCK_EVENT_NUM_TYPES ||
		event->event_id <= state->max_id)
	{
		state->nskipped++;
		return true;
	}

	state->max_id = event->event_id;
	if (SpockMonitorShm->event_count == SpockMonitorShm->event_capacity)
		state->nevents--;
	spock_monitor_ring_put(event);
	state->nevents++;
	return true;
}

/*
 * Read and check stats.dat.  Returns the file in memory, or NULL when
 * there is none or it is not usable, which is logged.
 */
static char *
spock_monitor_read_stats(Size *len)
{
	char		path[MAXPGPATH];
	int			fd;
	off_t		size;
	char	   *image;
	SpockStatsFileHeader *hdr;
	Size		expected;
	pg_crc32c	crc;

	spock_monitor_path(path, SPOCK_STATS_FILE);

	fd = OpenTransientFile(path, O_RDONLY | PG_BINARY);
	if (fd < 0)
	{
		if (errno == ENOENT)
			return NULL;
		ereport(ERROR,
				(errcode_for_file_access(),
				 errmsg("could not open file \"%s\": %m", path)));
	}

	size = lseek(fd, 0, SEEK_END);
	if (size < (off_t) sizeof(SpockStatsFileHeader) || size > MaxAllocSize)
	{
		CloseTransientFile(fd);
		ereport(LOG,
				(errmsg("spock counter file \"%s\" has an invalid size, ignored",
						path)));
		return NULL;
	}

	image = palloc(size);
	PG_TRY();
	{
		spock_monitor_read_all(fd, image, size, 0, path);
	}
	PG_FINALLY();
	{
		CloseTransientFile(fd);
	}
	PG_END_TRY();

	hdr = (SpockStatsFileHeader *) image;
	if (hdr->magic != SPOCK_STATS_MAGIC ||
		hdr->version != SPOCK_MONITOR_FILE_VERSION ||
		hdr->system_identifier != GetSystemIdentifier())
	{
		pfree(image);
		ereport(LOG,
				(errmsg("spock counter file \"%s\" belongs to another server or version, ignored",
						path)));
		return NULL;
	}

	expected = sizeof(SpockStatsFileHeader) +
		(Size) hdr->nsubscriptions * sizeof(SpockStatsSubRecord) +
		(Size) hdr->nchannels * sizeof(SpockStatsChannelRecord);
#if PG_VERSION_NUM >= 180000
	expected += (Size) hdr->nchannel_stats * sizeof(SpockStatsChannelStatRecord) +
		(Size) hdr->nconflict_stats * sizeof(SpockStatsConflictStatRecord);
#else
	/* Written by a server with the statistics system sections. */
	if (hdr->nchannel_stats != 0 || hdr->nconflict_stats != 0)
		expected = 0;
#endif
	INIT_CRC32C(crc);
	if ((Size) size == expected)
	{
		COMP_CRC32C(crc, image + sizeof(SpockStatsFileHeader),
					size - sizeof(SpockStatsFileHeader));
	}
	FIN_CRC32C(crc);
	if ((Size) size != expected || !EQ_CRC32C(crc, hdr->crc))
	{
		pfree(image);
		ereport(LOG,
				(errmsg("spock counter file \"%s\" is damaged, ignored", path)));
		return NULL;
	}

	*len = size;
	return image;
}

/*
 * Read stats.dat into the two hash tables.  Returns the number of entries
 * restored, or -1 when there is no usable file.
 */
static int
spock_monitor_restore_stats(void)
{
	char	   *image;
	Size		len;
	SpockStatsFileHeader *hdr;
	SpockStatsSubRecord *subs;
	SpockStatsChannelRecord *chans;
	int			restored = 0;
	uint32		i;

	image = spock_monitor_read_stats(&len);
	if (image == NULL)
		return -1;

	hdr = (SpockStatsFileHeader *) image;
	subs = (SpockStatsSubRecord *) (image + sizeof(SpockStatsFileHeader));
	chans = (SpockStatsChannelRecord *) (subs + hdr->nsubscriptions);

	for (i = 0; i < hdr->nsubscriptions; i++)
	{
		SpockStatsSubRecord *rec = &subs[i];
		SpockMonitorStatsEntry *entry;
		bool		found;

		entry = hash_search(SpockMonitorStatsHash, &rec->key,
							HASH_ENTER_NULL, &found);
		if (entry == NULL)
		{
			ereport(LOG,
					(errmsg("spock monitor statistics table is full, %u subscription counter entries not restored",
							hdr->nsubscriptions - i)));
			break;
		}
		if (found)
			continue;

		SpinLockInit(&entry->mutex);
		memcpy(entry->counter, rec->counter, sizeof(entry->counter));	/* nosemgrep */
		memcpy(entry->counter_time, rec->counter_time,	/* nosemgrep */
			   sizeof(entry->counter_time));
		entry->last_error_lsn = rec->last_error_lsn;
		entry->last_error_sqlerrcode = rec->last_error_sqlerrcode;
		entry->last_error_pid = rec->last_error_pid;
		memcpy(entry->last_error_message, rec->last_error_message,	/* nosemgrep */
			   SPOCK_MONITOR_MESSAGE_LEN);
		entry->last_error_message[SPOCK_MONITOR_MESSAGE_LEN - 1] = '\0';
		entry->stats_reset = rec->stats_reset;
		entry->nattached = 0;
		entry->dropped = false;
		restored++;
	}

	for (i = 0; i < hdr->nchannels; i++)
	{
		SpockStatsChannelRecord *rec = &chans[i];
		spockStatsEntry *entry;
		bool		found;

		if (hash_get_num_entries(SpockHash) >= spock_stats_max_entries)
		{
			ereport(LOG,
					(errmsg("spock channel counter table is full, %u entries not restored",
							hdr->nchannels - i)));
			break;
		}
		entry = hash_search(SpockHash, &rec->key, HASH_ENTER_NULL, &found);
		if (entry == NULL)
			break;
		if (found)
			continue;

		SpinLockInit(&entry->mutex);
		memcpy(entry->counter, rec->counter, sizeof(entry->counter));	/* nosemgrep */
		restored++;
	}

	/*
	 * The statistics system sections are counted as restored here, so that
	 * the node_started event names them; the supervisor puts them back at its
	 * first flush, once the statistics system is up.
	 */
	restored += hdr->nchannel_stats + hdr->nconflict_stats;

	pfree(image);
	return restored;
}

/*
 * Put the statistics system entries of the previous run back when a
 * crash emptied the statistics system.  Runs in the supervisor, once per
 * run of the server.
 *
 * Whether the statistics system kept its entries is told by the marker
 * entry, which is created here and shares their fate.  When it is there,
 * nothing is done: that is a clean restart, or a restart of the
 * supervisor alone.  When it is missing after a run that did not shut
 * down cleanly, the saved counts are added: an entry gets them as it is
 * created, and one that a walsender or a worker was quicker to create has
 * them added to its few new counts.  The file is only used when the
 * restore read it at this start, since one left by an earlier run with
 * the copy on would be out of date.
 */
static void
spock_monitor_reseed_pgstat(void)
{
#if PG_VERSION_NUM >= 180000
	PG_TRY();
	{
		if (!spock_pgstat_marker_exists())
		{
			char	   *image = NULL;
			Size		len;

			if (SpockMonitorShm->restore_loaded &&
				SpockMonitorShm->restored &&
				!SpockMonitorShm->prior_shutdown_clean)
				image = spock_monitor_read_stats(&len);

			if (image != NULL)
			{
				SpockStatsFileHeader *hdr = (SpockStatsFileHeader *) image;
				char	   *p;
				uint32		i;

				p = image + sizeof(SpockStatsFileHeader) +
					hdr->nsubscriptions * sizeof(SpockStatsSubRecord) +
					hdr->nchannels * sizeof(SpockStatsChannelRecord);

				for (i = 0; i < hdr->nchannel_stats; i++)
				{
					SpockStatsChannelStatRecord *rec = (SpockStatsChannelStatRecord *) p;

					spock_stat_channel_seed(rec->dboid, rec->subid, rec->relid,
											&rec->stats);
					p += sizeof(SpockStatsChannelStatRecord);
				}
				for (i = 0; i < hdr->nconflict_stats; i++)
				{
					SpockStatsConflictStatRecord *rec = (SpockStatsConflictStatRecord *) p;

					spock_stat_conflict_seed(rec->dboid, rec->subid, &rec->stats);
					p += sizeof(SpockStatsConflictStatRecord);
				}

				if (hdr->nchannel_stats + hdr->nconflict_stats > 0)
					ereport(LOG,
							(errmsg("spock monitor: put back %u statistics entries that the crash of the previous run had removed",
									hdr->nchannel_stats + hdr->nconflict_stats)));
				pfree(image);
			}

			spock_pgstat_marker_create();
		}
	}
	PG_CATCH();
	{
		LWLockReleaseAll();
		EmitErrorReport();
		FlushErrorState();
	}
	PG_END_TRY();
#endif
}

/*
 * Record the start of this run as an event, saying what was found.
 */
static void
spock_monitor_record_start(int nevents, int nstats, bool found, bool clean,
						   TimestampTz last_flush)
{
	SpockMonitorEvent event;

	memset(&event, 0, sizeof(event));
	event.event_time = GetCurrentTimestamp();
	event.event_type = SPOCK_EVENT_NODE_STARTED;
	event.dboid = InvalidOid;
	event.subid = InvalidOid;
	event.pid = MyProcPid;

	if (!found)
		snprintf(event.detail, sizeof(event.detail),
				 "no event history or counters on disk");
	else if (clean)
		snprintf(event.detail, sizeof(event.detail),
				 "restored %d events and %d counter entries, "
				 "the previous run shut down cleanly at %s",
				 nevents, nstats,
				 last_flush != 0 ? timestamptz_to_str(last_flush) : "an unknown time");
	else
		snprintf(event.detail, sizeof(event.detail),
				 "restored %d events and %d counter entries, "
				 "the previous run did not shut down cleanly and what "
				 "it recorded after %s was not saved",
				 nevents, nstats,
				 last_flush != 0 ? timestamptz_to_str(last_flush) : "its last write");

	spock_monitor_ring_put(&event);
}

/* Callback of a scan that only looks for the highest event id. */
static bool
spock_monitor_max_id_cb(const SpockMonitorEvent *event, void *arg)
{
	SpockRestoreState *state = arg;

	if (event->event_type != SPOCK_EVENT_RESET_MARKER &&
		event->event_id > state->max_id)
		state->max_id = event->event_id;
	return true;
}

/*
 * Write the header of the event log at startup: the log is open again,
 * so not cleanly closed, and a new block of ids is reserved from where
 * this run starts.  With that on disk before the first id is handed out,
 * a run that crashes before its first flush does not give its ids away a
 * second time either.  A file that is not ours is left to the flusher.
 */
static void
spock_monitor_stamp_log(bool create, TimestampTz last_flush,
						uint64 next_event_id)
{
	char		dir[MAXPGPATH];
	char		path[MAXPGPATH];
	volatile int fd = -1;
	uint64		id_reserved = next_event_id + SPOCK_EVENT_ID_BLOCK;

	snprintf(dir, sizeof(dir), "%s/%s", DataDir, SPOCK_RES_DIRNAME);
	spock_monitor_path(path, SPOCK_EVENT_LOG_FILE);

	PG_TRY();
	{
		off_t		len;
		bool		usable = true;

		if (create)
			(void) pg_mkdir_p(dir, S_IRWXU);
		fd = OpenTransientFile(path,
							   O_RDWR | (create ? O_CREAT : 0) | PG_BINARY);
		if (fd < 0 && !(errno == ENOENT && !create))
			ereport(ERROR,
					(errcode_for_file_access(),
					 errmsg("could not open file \"%s\": %m", path)));

		if (fd >= 0)
		{
			len = lseek(fd, 0, SEEK_END);
			if (len >= (off_t) sizeof(SpockEventLogHeader))
			{
				SpockEventLogHeader hdr;

				spock_monitor_read_all(fd, &hdr, sizeof(hdr), 0, path);
				usable = spock_monitor_log_header_ok(&hdr);
			}
			else if (len != 0 && ftruncate(fd, 0) != 0)
				ereport(ERROR,
						(errcode_for_file_access(),
						 errmsg("could not truncate file \"%s\": %m", path)));

			if (usable)
			{
				spock_monitor_write_log_header(fd, 0, last_flush,
											   next_event_id, id_reserved);
				if (pg_fsync(fd) != 0)
					ereport(ERROR,
							(errcode_for_file_access(),
							 errmsg("could not fsync file \"%s\": %m", path)));
				if (len == 0)
					spock_monitor_fsync_dir();
				SpockMonitorShm->id_reserved = id_reserved;
			}
		}
	}
	PG_CATCH();
	{
		EmitErrorReport();
		FlushErrorState();
	}
	PG_END_TRY();

	if (fd >= 0)
		CloseTransientFile(fd);
}

/*
 * Read the files of the previous run into the fresh shared memory
 * structures.  Called from spock_monitor_shmem_startup() when the
 * structures were just created, with AddinShmemInitLock held, so no
 * other process can see them yet.  Nothing here may stop the server from
 * starting: a problem with a file is logged and the file ignored.
 *
 * With the copy turned off nothing is loaded, but the event ids still
 * continue those of a log that exists, so that turning the copy on later
 * appends ids in order.
 */
void
spock_monitor_restore(void)
{
	MemoryContext restore_context;
	MemoryContext oldcxt;
	SpockRestoreState state = {0};
	SpockEventLogHeader hdr;
	int			nstats = 0;
	bool		load = spock_monitor_flush_interval > 0;
	bool		clean = false;
	TimestampTz last_flush = 0;
	uint64		next_event_id = 0;
	bool		found = false;
	bool		have_log = false;
	bool		ids_known = false;

	Assert(LWLockHeldByMe(AddinShmemInitLock));
	Assert(SpockMonitorShm != NULL && SpockMonitorStatsHash != NULL);
	Assert(SpockHash != NULL);

	memset(&hdr, 0, sizeof(hdr));
	restore_context = AllocSetContextCreate(CurrentMemoryContext,
											"spock monitor restore",
											ALLOCSET_DEFAULT_SIZES);
	oldcxt = MemoryContextSwitchTo(restore_context);

	PG_TRY();
	{
		if (load)
		{
			nstats = spock_monitor_restore_stats();
			if (nstats >= 0)
				found = true;
			else
				nstats = 0;
		}

		have_log = spock_monitor_scan_log(load ? spock_monitor_restore_cb : NULL,
										  &state, &hdr);

		/* Without a whole header the ids have to come from the records. */
		if (have_log && !load && hdr.magic == 0)
			(void) spock_monitor_scan_log(spock_monitor_max_id_cb, &state,
										  &hdr);
		ids_known = true;
	}
	PG_CATCH();
	{
		EmitErrorReport();
		FlushErrorState();
		nstats = 0;
	}
	PG_END_TRY();

	MemoryContextSwitchTo(oldcxt);
	MemoryContextDelete(restore_context);

	if (have_log && ids_known)
	{
		found = found || load;
		clean = (hdr.flags & SPOCK_EVENT_LOG_CLEAN_SHUTDOWN) != 0;
		last_flush = hdr.last_flush_time;

		/*
		 * Ids continue after the highest one handed out.  A run that shut
		 * down cleanly wrote its next id.  One that did not had reserved a
		 * block of ids on disk before it used them, and this run starts after
		 * the block.  Without a whole header neither is known, and a block is
		 * left out after the highest id found.
		 */
		if (clean)
			next_event_id = hdr.next_event_id;
		else if (hdr.id_reserved != 0)
			next_event_id = hdr.id_reserved;
		else
			next_event_id = state.max_id + 1 + SPOCK_EVENT_ID_BLOCK;
	}
	if (next_event_id < state.max_id + 1)
		next_event_id = state.max_id + 1;
	if (SpockMonitorShm->next_event_id < next_event_id)
		SpockMonitorShm->next_event_id = next_event_id;

	/* Everything in the ring so far is on disk already. */
	SpockMonitorShm->flushed_seq = SpockMonitorShm->ring_seq;

	/*
	 * When the log could not be read the ids are not known, and the header is
	 * left as it is: the first flush moves the ids up from what it finds
	 * there, see spock_monitor_lift_ids().
	 */
	if (ids_known && (load || have_log))
		spock_monitor_stamp_log(load, last_flush,
								SpockMonitorShm->next_event_id);

	if (!load)
		return;

	SpockMonitorShm->restore_loaded = ids_known;
	SpockMonitorShm->restored = found;
	SpockMonitorShm->prior_shutdown_clean = clean;
	SpockMonitorShm->restored_events = state.nevents;
	SpockMonitorShm->restored_stats = nstats;
	SpockMonitorShm->restored_flush_time = last_flush;

	spock_monitor_record_start(state.nevents, nstats, found, clean,
							   last_flush);
}


/* ----------------------------------------------------------------------
 * SQL functions
 * ----------------------------------------------------------------------
 */

/*
 * spock.monitor_flush()
 *
 * Have the supervisor write the history and the counters now, and wait
 * until it has.  Returns false when the on-disk copy is turned off.
 */
Datum
spock_flush_monitor(PG_FUNCTION_ARGS)
{
	uint64		target;
	uint64		generation;
	PGPROC	   *supervisor;
	TimestampTz start;

	if (SpockCtx == NULL || SpockMonitorShm == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("spock must be loaded via shared_preload_libraries")));

	if (spock_monitor_flush_interval == 0)
		PG_RETURN_BOOL(false);

	LWLockAcquire(SpockCtx->lock, LW_SHARED);
	supervisor = SpockCtx->supervisor;
	LWLockRelease(SpockCtx->lock);
	if (supervisor == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("the spock supervisor is not running")));

	LWLockAcquire(SpockMonitorShm->lock, LW_EXCLUSIVE);
	target = SpockMonitorShm->ring_seq;
	generation = SpockMonitorShm->flush_generation;
	SpockMonitorShm->flush_requested = true;
	LWLockRelease(SpockMonitorShm->lock);

	SetLatch(&supervisor->procLatch);

	start = GetCurrentTimestamp();
	for (;;)
	{
		bool		done;
		int			rc;

		LWLockAcquire(SpockMonitorShm->lock, LW_SHARED);
		done = SpockMonitorShm->flushed_seq >= target &&
			SpockMonitorShm->flush_generation > generation;
		LWLockRelease(SpockMonitorShm->lock);
		if (done)
			break;

		if (TimestampDifferenceExceeds(start, GetCurrentTimestamp(),
									   SPOCK_MONITOR_FLUSH_WAIT_MS))
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("the spock supervisor did not write the event history within %d seconds",
							SPOCK_MONITOR_FLUSH_WAIT_MS / 1000),
					 errhint("Check the server log for an I/O error.")));

		rc = WaitLatch(&MyProc->procLatch,
					   WL_LATCH_SET | WL_TIMEOUT | WL_POSTMASTER_DEATH,
					   100);
		ResetLatch(&MyProc->procLatch);
		if (rc & WL_POSTMASTER_DEATH)
			proc_exit(1);
		CHECK_FOR_INTERRUPTS();
	}

	PG_RETURN_BOOL(true);
}

/*
 * spock.event_log(since_id, max_rows)
 *
 * The events of the current database in the on-disk log, oldest first,
 * which reach further back than the ring.  Events before the last
 * spock.reset_events() of this database are left out, as they are from
 * spock.events.
 */
typedef struct SpockEventLogScan
{
	int64		pos;			/* records seen so far */
	int64		reset_pos;		/* position of the last reset marker */
	int64		since_id;
	int			max_rows;
	int			nrows;
	uint64		max_id;
	ReturnSetInfo *rsinfo;
} SpockEventLogScan;

/* First pass: find the last reset marker of this database. */
static bool
spock_monitor_find_reset_cb(const SpockMonitorEvent *event, void *arg)
{
	SpockEventLogScan *scan = arg;

	if (event->event_type == SPOCK_EVENT_RESET_MARKER &&
		event->dboid == MyDatabaseId)
		scan->reset_pos = scan->pos;
	scan->pos++;
	return true;
}

/* Second pass: return the rows. */
static bool
spock_monitor_event_log_cb(const SpockMonitorEvent *event, void *arg)
{
	SpockEventLogScan *scan = arg;
	int64		pos = scan->pos++;

	if (pos <= scan->reset_pos)
		return true;
	if (event->event_type == SPOCK_EVENT_RESET_MARKER)
		return true;
	if (event->event_type < 0 || event->event_type >= SPOCK_EVENT_NUM_TYPES)
		return true;
	if (event->dboid != MyDatabaseId && OidIsValid(event->dboid))
		return true;
	if (event->event_id < (uint64) scan->since_id ||
		event->event_id <= scan->max_id)
		return true;

	scan->max_id = event->event_id;
	spock_monitor_event_row_put(event, scan->rsinfo);
	scan->nrows++;
	return scan->nrows < scan->max_rows;
}

Datum
spock_get_event_log(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	SpockEventLogScan scan;
	SpockEventLogHeader hdr;
	volatile int fd = -1;
	volatile int old_fd = -1;

	if (SpockMonitorShm == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("spock must be loaded via shared_preload_libraries")));

	InitMaterializedSRF(fcinfo, 0);

	memset(&scan, 0, sizeof(scan));
	scan.since_id = PG_ARGISNULL(0) ? 0 : PG_GETARG_INT64(0);
	scan.max_rows = PG_ARGISNULL(1) ? 1000 : PG_GETARG_INT32(1);
	scan.reset_pos = -1;
	scan.rsinfo = rsinfo;

	/* No id is below 1, so a negative start means everything. */
	if (scan.since_id < 0)
		scan.since_id = 0;

	if (scan.max_rows <= 0)
		PG_RETURN_VOID();

	/*
	 * Both files are opened once and read twice through the same descriptors,
	 * so that a rotation by the supervisor in between changes neither the
	 * records seen nor their positions.  The current log is opened first: if
	 * it is rotated before the other open, that open gets the same file,
	 * whose records are dropped by their ids the second time.
	 */
	PG_TRY();
	{
		fd = spock_monitor_open_log(SPOCK_EVENT_LOG_FILE, &hdr);
		old_fd = spock_monitor_open_log(SPOCK_EVENT_LOG_OLD, &hdr);

		if (old_fd >= 0)
			spock_monitor_scan_fd(old_fd, SPOCK_EVENT_LOG_OLD,
								  spock_monitor_find_reset_cb, &scan);
		if (fd >= 0)
			spock_monitor_scan_fd(fd, SPOCK_EVENT_LOG_FILE,
								  spock_monitor_find_reset_cb, &scan);
		scan.pos = 0;
		if (old_fd >= 0)
			spock_monitor_scan_fd(old_fd, SPOCK_EVENT_LOG_OLD,
								  spock_monitor_event_log_cb, &scan);
		if (fd >= 0 && scan.nrows < scan.max_rows)
			spock_monitor_scan_fd(fd, SPOCK_EVENT_LOG_FILE,
								  spock_monitor_event_log_cb, &scan);
	}
	PG_FINALLY();
	{
		if (old_fd >= 0)
			CloseTransientFile(old_fd);
		if (fd >= 0)
			CloseTransientFile(fd);
	}
	PG_END_TRY();

	PG_RETURN_VOID();
}
