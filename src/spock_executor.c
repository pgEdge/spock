/*-------------------------------------------------------------------------
 *
 * spock_executor.c
 * 		spock executor related functions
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
#include "access/table.h"
#include "access/xact.h"
#include "access/xlog.h"

#include "catalog/dependency.h"
#include "catalog/index.h"
#include "catalog/namespace.h"
#include "catalog/objectaccess.h"
#include "catalog/pg_authid_d.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_type.h"

#include "commands/defrem.h"
#include "commands/extension.h"

#include "executor/executor.h"

#include "nodes/nodeFuncs.h"

#include "optimizer/optimizer.h"

#include "parser/analyze.h"
#include "parser/parse_coerce.h"
#include "parser/parse_relation.h"

#include "tcop/utility.h"

#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/json.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"

#include "spock_autoddl.h"
#include "spock_common.h"
#include "spock_node.h"
#include "spock_output_plugin.h"	/* To check the output plugin state */
#include "spock_executor.h"
#include "spock_repset.h"
#include "spock_queue.h"
#include "spock_dependency.h"
#include "spock.h"


/*
 * What the statement being run asked for, RESTRICT or CASCADE, for a drop
 * that takes a table which stays out of a replication set.  See
 * stmt_drop_behavior().  ALTER TABLE is kept as a whole, as each of its
 * DROP COLUMN commands has its own.
 */
static DropBehavior spock_stmt_drop_behavior = DROP_RESTRICT;
static AlterTableStmt *spock_alter_table_stmt = NULL;
static bool dropping_spock_obj = false;
static object_access_hook_type next_object_access_hook = NULL;

static ProcessUtility_hook_type next_ProcessUtility_hook = NULL;

static post_parse_analyze_hook_type prev_post_parse_analyze_hook;
static ExecutorStart_hook_type prev_executor_start_hook;

#if PG_VERSION_NUM >= 190000
void		spock_post_parse_analyze(ParseState *pstate, Query *query, const JumbleState *jstate);
#else
void		spock_post_parse_analyze(ParseState *pstate, Query *query, JumbleState *jstate);
#endif
void		spock_ExecutorStart(QueryDesc *queryDesc, int eflags);

EState *
create_estate_for_relation(Relation rel, bool forwrite)
{
	EState	   *estate;
	RangeTblEntry *rte;
	List	   *perminfos = NIL;

	/* Dummy range table entry needed by executor. */
	rte = makeNode(RangeTblEntry);
	rte->rtekind = RTE_RELATION;
	rte->relid = RelationGetRelid(rel);
	rte->relkind = rel->rd_rel->relkind;

	/* Initialize executor state. */
	estate = CreateExecutorState();

	addRTEPermissionInfo(&perminfos, rte);
	ExecInitRangeTable(estate, list_make1(rte), perminfos);

	estate->es_output_cid = GetCurrentCommandId(forwrite);

	return estate;
}

ExprContext *
prepare_per_tuple_econtext(EState *estate, TupleDesc tupdesc)
{
	ExprContext *econtext;
	MemoryContext oldContext;

	econtext = GetPerTupleExprContext(estate);

	oldContext = MemoryContextSwitchTo(estate->es_query_cxt);
	econtext->ecxt_scantuple = ExecInitExtraTupleSlot(estate, NULL,
													  &TTSOpsHeapTuple);
	MemoryContextSwitchTo(oldContext);

	ExecSetSlotDescriptor(econtext->ecxt_scantuple, tupdesc);

	return econtext;
}

ExprState *
spock_prepare_row_filter(Node *row_filter)
{
	ExprState  *exprstate;
	Expr	   *expr;
	Oid			exprtype;

	exprtype = exprType(row_filter);
	expr = (Expr *) coerce_to_target_type(NULL, /* no UNKNOWN params here */
										  row_filter, exprtype,
										  BOOLOID, -1,
										  COERCION_ASSIGNMENT,
										  COERCE_IMPLICIT_CAST,
										  -1);

	/* This should never happen but just to be sure. */
	if (expr == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_DATATYPE_MISMATCH),
				 errmsg("cannot cast the row_filter to boolean"),
				 errhint("You will need to rewrite the row_filter.")));

	expr = expression_planner(expr);
	exprstate = ExecInitExpr(expr, NULL);

	return exprstate;
}

/*
 * Run the rest of the ProcessUtility chain.  Factored out so the DROP
 * EXTENSION path below can wrap it without duplicating the call.
 */
static void
spock_next_process_utility(PlannedStmt *pstmt, const char *queryString,
						   bool readOnlyTree, ProcessUtilityContext context,
						   ParamListInfo params, QueryEnvironment *queryEnv,
						   DestReceiver *dest, QueryCompletion *qc)
{
	if (next_ProcessUtility_hook)
		next_ProcessUtility_hook(pstmt, queryString, readOnlyTree, context,
								 params, queryEnv, dest, qc);
	else
		standard_ProcessUtility(pstmt, queryString, readOnlyTree, context,
								params, queryEnv, dest, qc);
}

/*
 * The RESTRICT or CASCADE of the statement that is running, for the object
 * access hook, which does not get it from PostgreSQL.  RESTRICT for a
 * statement that has none.
 */
static DropBehavior
stmt_drop_behavior(Node *parsetree)
{
	ListCell   *lc;

	switch (nodeTag(parsetree))
	{
		case T_DropStmt:
			return ((DropStmt *) parsetree)->behavior;

		case T_DropOwnedStmt:
			return ((DropOwnedStmt *) parsetree)->behavior;

		case T_AlterTableStmt:

			/*
			 * For what no command names, and goes because something else in
			 * the statement was dropped with CASCADE.
			 */
			foreach(lc, ((AlterTableStmt *) parsetree)->cmds)
			{
				AlterTableCmd *cmd = (AlterTableCmd *) lfirst(lc);

				if (IsA(cmd, AlterTableCmd) && cmd->behavior == DROP_CASCADE)
					return DROP_CASCADE;
			}
			break;

		default:
			break;
	}

	return DROP_RESTRICT;
}

/*
 * The RESTRICT or CASCADE that applies to the drop of one column.
 *
 * In ALTER TABLE it is that of the DROP COLUMN command which names the
 * column, so a CASCADE on another command of the statement does not count.
 * That holds for the table of the statement and its children, where the
 * column has the same name and goes with the same command.  A column of any
 * other table goes by cascade and takes the behavior of the statement.
 */
static DropBehavior
column_drop_behavior(Oid relid, AttrNumber attnum)
{
	AlterTableStmt *stmt = spock_alter_table_stmt;
	Oid			target;
	char	   *attname;
	ListCell   *lc;

	if (stmt == NULL || stmt->relation == NULL)
		return spock_stmt_drop_behavior;

	target = RangeVarGetRelid(stmt->relation, NoLock, true);
	if (!OidIsValid(target))
		return spock_stmt_drop_behavior;

	if (relid != target &&
		!list_member_oid(find_all_inheritors(target, NoLock, NULL), relid))
		return spock_stmt_drop_behavior;

	attname = get_attname(relid, attnum, true);
	if (attname == NULL)
		return spock_stmt_drop_behavior;

	foreach(lc, stmt->cmds)
	{
		AlterTableCmd *cmd = (AlterTableCmd *) lfirst(lc);

		if (IsA(cmd, AlterTableCmd) && cmd->subtype == AT_DropColumn &&
			cmd->name != NULL && strcmp(cmd->name, attname) == 0)
			return cmd->behavior;
	}

	return spock_stmt_drop_behavior;
}

/*
 * The RESTRICT or CASCADE that applies to the drop of a relation.
 *
 * It is that of the statement, except for the sequence of a serial or
 * identity column, which goes with its column and takes what applies to
 * that.  The column is dropped after the sequence, so it can still be
 * looked up.
 */
static DropBehavior
relation_drop_behavior(Oid relid)
{
	Oid			tableId;
	int32		colId;

	if (spock_alter_table_stmt != NULL &&
		get_rel_relkind(relid) == RELKIND_SEQUENCE &&
		(sequenceIsOwned(relid, DEPENDENCY_AUTO, &tableId, &colId) ||
		 sequenceIsOwned(relid, DEPENDENCY_INTERNAL, &tableId, &colId)))
		return column_drop_behavior(tableId, (AttrNumber) colId);

	return spock_stmt_drop_behavior;
}

static void
spock_ProcessUtility(PlannedStmt *pstmt, const char *queryString,
					 bool readOnlyTree, ProcessUtilityContext context,
					 ParamListInfo params, QueryEnvironment *queryEnv,
					 DestReceiver *dest, QueryCompletion *qc)
{
	Node	   *parsetree = pstmt->utilityStmt;
	NodeTag		toplevel_stmt = nodeTag(parsetree);
	bool		is_ddl = (GetCommandLogLevel(parsetree) == LOGSTMT_DDL);
	bool		is_extension_drop;
	bool		save_in_extension_drop = in_spock_extension_drop;
	DropBehavior save_stmt_drop_behavior = spock_stmt_drop_behavior;
	AlterTableStmt *save_alter_table_stmt = spock_alter_table_stmt;

	dropping_spock_obj = false;

	if (spock_deny_ddl && is_ddl)
	{
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("cannot execute %s within spock cluster",
						CreateCommandName(parsetree))));
	}

	/* There's no reason we should be in a long lived context here */
	Assert(CurrentMemoryContext != TopMemoryContext
		   && CurrentMemoryContext != CacheMemoryContext);

	/*
	 * An extension's cleanup path runs while the DROP EXTENSION executes -- a
	 * ddl_command_start event trigger, typically, which is free to run DDL of
	 * its own through SPI.  That DDL is an implementation detail of dropping
	 * the extension, not something to ship: the subscriber runs its own copy
	 * when it applies the replicated DROP, so replicating it would execute
	 * the cleanup twice there.  Core exposes creating_extension for the
	 * CREATE side but has no counterpart for DROP, so flag it here and let
	 * autoddl_can_proceed() skip anything nested inside.
	 *
	 * Restored before spock_autoddl_process() below, so the DROP EXTENSION
	 * itself still replicates.
	 */
	is_extension_drop = (nodeTag(parsetree) == T_DropStmt &&
						 ((DropStmt *) parsetree)->removeType == OBJECT_EXTENSION);

	/*
	 * These are set while this statement runs and put back after it, also on
	 * an error, so they are never left over for a later statement.
	 */
	if (is_extension_drop)
		in_spock_extension_drop = true;
	spock_stmt_drop_behavior = stmt_drop_behavior(parsetree);
	spock_alter_table_stmt = IsA(parsetree, AlterTableStmt) ?
		(AlterTableStmt *) parsetree : NULL;
	PG_TRY();
	{
		spock_next_process_utility(pstmt, queryString, readOnlyTree,
								   context, params, queryEnv, dest, qc);
	}
	PG_FINALLY();
	{
		in_spock_extension_drop = save_in_extension_drop;
		spock_stmt_drop_behavior = save_stmt_drop_behavior;
		spock_alter_table_stmt = save_alter_table_stmt;
	}
	PG_END_TRY();

	/*
	 * Check for AutoDDL.
	 *
	 * Only for DDL: for other statements pstmt may be freed by now.  A CALL
	 * or DO that runs COMMIT or ROLLBACK inside, or a ROLLBACK, can release
	 * the portal's cached plan, which owns pstmt (see the comment on
	 * portal->stmts in PortalRunMulti()); if the plan was invalidated in the
	 * meantime, it is freed.  None of those is DDL.  DDL that commits
	 * internally, such as CREATE INDEX CONCURRENTLY, does not release the
	 * plan: PreCommit_Portals() leaves an active portal alone.
	 */
	if (is_ddl)
		spock_autoddl_process(pstmt, queryString, context, toplevel_stmt);
}

/*
 * Handle object drop.
 *
 * Calls to dependency tracking code.
 */
static void
spock_object_access(ObjectAccessType access,
					Oid classId,
					Oid objectId,
					int subId,
					void *arg)
{
	Oid			save_userid = 0;
	int			save_sec_context = 0;

	if (next_object_access_hook)
		(*next_object_access_hook) (access, classId, objectId, subId, arg);

	if (access == OAT_DROP)
	{
		ObjectAccessDrop *drop_arg = (ObjectAccessDrop *) arg;
		ObjectAddress object;
		DropBehavior behavior;

		/* No need to check for internal deletions. */
		if ((drop_arg->dropflags & PERFORM_DELETION_INTERNAL) != 0)
			return;

		/* Dropping spock itself? */
		if (classId == ExtensionRelationId &&
			objectId == get_extension_oid(EXTENSION_NAME, true) &&
			objectId != InvalidOid /* Should not happen but check anyway */ )
			dropping_spock_obj = true;

		/* Dropping relation within spock? */
		if (classId == RelationRelationId)
		{
			Oid			relnspoid;
			Oid			spknspoid;

			spknspoid = get_namespace_oid(EXTENSION_NAME, true);
			relnspoid = get_rel_namespace(objectId);

			if (spknspoid == relnspoid)
				dropping_spock_obj = true;
		}

		/*
		 * Don't do extra dependency checks for internal objects, those should
		 * be handled by Postgres.
		 */
		if (dropping_spock_obj)
			return;

		/*
		 * Check that we have a local node. We need to elevate access because
		 * this is called as an executor DROP hook under the session user, who
		 * not necessarily has access permission to Spock extension objects.
		 */
		GetUserIdAndSecContext(&save_userid, &save_sec_context);
		SetUserIdAndSecContext(BOOTSTRAP_SUPERUSERID,
							   save_sec_context | SECURITY_LOCAL_USERID_CHANGE);
		if (!get_local_node(false, true))
		{
			SetUserIdAndSecContext(save_userid, save_sec_context);
			return;
		}

		ObjectAddressSubSet(object, classId, objectId, subId);

		/*
		 * The membership of a table or sequence in a replication set goes
		 * with the relation, whatever statement drops it and with or without
		 * CASCADE, as a table's entry in a publication does.  It is Spock's
		 * own record, not an object of the user.  spock_checkDependency()
		 * sees to that.
		 *
		 * The row filter of another table can also use the relation, or one
		 * of its columns.  Then the drop takes that other table out of its
		 * replication set while the table stays, which needs the CASCADE of
		 * the statement.  The hook sees one object at a time, so that is also
		 * asked for when the same statement drops the other table later.  An
		 * apply worker is the exception: it must not fail on what the origin
		 * already did.
		 */
		if (SessionReplicationRole == SESSION_REPLICATION_ROLE_REPLICA)
			behavior = DROP_CASCADE;
		else if (subId == 0)
			behavior = relation_drop_behavior(objectId);
		else
			behavior = column_drop_behavior(objectId, subId);

		spock_checkDependency(&object, behavior);

		/* Restore previous session privileges */
		SetUserIdAndSecContext(save_userid, save_sec_context);
	}
}

void
spock_executor_init(void)
{
	next_ProcessUtility_hook = ProcessUtility_hook;
	ProcessUtility_hook = spock_ProcessUtility;

	/* Object access hook */
	next_object_access_hook = object_access_hook;
	object_access_hook = spock_object_access;

	prev_post_parse_analyze_hook = post_parse_analyze_hook;
	post_parse_analyze_hook = spock_post_parse_analyze;

	prev_executor_start_hook = ExecutorStart_hook;
	ExecutorStart_hook = spock_ExecutorStart;
}

void
spock_ExecutorStart(QueryDesc *queryDesc, int eflags)
{
	spock_roExecutorStart(queryDesc, eflags);

	if (prev_executor_start_hook)
		prev_executor_start_hook(queryDesc, eflags);
	else
		standard_ExecutorStart(queryDesc, eflags);
}

void
#if PG_VERSION_NUM >= 190000
spock_post_parse_analyze(ParseState *pstate, Query *query, const JumbleState *jstate)
#else
spock_post_parse_analyze(ParseState *pstate, Query *query, JumbleState *jstate)
#endif
{
	spock_ropost_parse_analyze(pstate, query, jstate);

	if (prev_post_parse_analyze_hook)
		prev_post_parse_analyze_hook(pstate, query, jstate);
}
