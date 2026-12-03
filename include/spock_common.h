/*-------------------------------------------------------------------------
 *
 * spock_common.h
 * 		Common code for Spock.
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2021, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, The Regents of the University of California
 *
 *-------------------------------------------------------------------------
 */

#ifndef SPOCK_COMMON_H
#define SPOCK_COMMON_H

#include "libpq-fe.h"

#include "access/amapi.h"
#include "commands/trigger.h"
#include "lib/stringinfo.h"

extern void AfterTriggerBeginQuery(void);

#if PG_VERSION_NUM >= 160000
#include "utils/usercontext.h"

#else							/* The following only required for versions
								 * prior to PG16 */
/*
 * When temporarily changing to run as a different user, this structure
 * holds the details needed to restore the original state.
 */
typedef struct UserContext
{
	Oid			save_userid;
	int			save_sec_context;
	int			save_nestlevel;
} UserContext;
#endif

/* Function prototypes. */
extern void SPKSwitchToUntrustedUser(Oid userid, UserContext *context);
extern void SPKRestoreUserContext(UserContext *context);

extern bool SPKExecBRDeleteTriggers(EState *estate,
									EPQState *epqstate,
									ResultRelInfo *relinfo,
									ItemPointer tupleid,
									HeapTuple fdw_trigtuple);
extern void SPKExecARDeleteTriggers(EState *estate,
									ResultRelInfo *relinfo,
									ItemPointer tupleid,
									HeapTuple fdw_trigtuple);

extern bool SPKExecBRUpdateTriggers(EState *estate,
									EPQState *epqstate,
									ResultRelInfo *relinfo,
									ItemPointer tupleid,
									HeapTuple fdw_trigtuple,
									TupleTableSlot *slot);
extern void SPKExecARUpdateTriggers(EState *estate,
									ResultRelInfo *relinfo,
									ItemPointer tupleid,
									HeapTuple fdw_trigtuple,
									TupleTableSlot *slot,
									List *recheckIndexes);

extern bool SPKExecBRInsertTriggers(EState *estate,
									ResultRelInfo *relinfo,
									TupleTableSlot *slot);
extern void SPKExecARInsertTriggers(EState *estate,
									ResultRelInfo *relinfo,
									TupleTableSlot *slot,
									List *recheckIndexes);

extern bool IsIndexUsableForInsertConflict(Relation idxrel);
extern List *SpockBuildInsertArbiterIndexes(Relation rel);
extern bool SpockRelationFindReplTupleByIndex(EState *estate,
											  Relation rel,
											  Relation idxrel,
											  LockTupleMode lockmode,
											  TupleTableSlot *searchslot,
											  TupleTableSlot *outslot);

#if PG_VERSION_NUM < 160000
extern bool spock_walsender_slot_is_logical(pid_t pid);
#endif
extern bool spock_physical_sync_standby_configured(void);
extern XLogRecPtr spock_physical_sync_flush_lsn(void);
extern void read_buf(int fd, void *buf, size_t nbytes, const char *filename);
extern void write_buf(int fd, const void *buf, size_t nbytes, const char *filename);
extern TimestampTz str_to_timestamptz(const char *s);
extern XLogRecPtr str_to_lsn(const char *s);
extern void spock_raise_pqresult_error(PGresult *res, const char *what);
extern void append_escaped_identifier(StringInfo buf, PGconn *conn,
									  const char *ident);
extern void append_escaped_literal(StringInfo buf, PGconn *conn,
								   const char *str);
extern void append_escaped_qualified_name(StringInfo buf, PGconn *conn,
										  const char *nspname,
										  const char *relname);

#endif							/* SPOCK_COMMON_H */
