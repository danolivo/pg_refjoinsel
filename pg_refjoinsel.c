/*-------------------------------------------------------------------------
 *
 * pg_refjoinsel.c
 *	  Refine equi-join selectivity by probing MCV values through an index.
 *
 * When the planner estimates "a.x = b.y" and only one side has a
 * most-common-values list, eqjoinsel() cannot match values of the two
 * sides.  It falls back on 1/max(nd1, nd2), which assumes that every value
 * of the side with fewer distinct values has a partner on the other side.
 * The assumption fails in both directions: frequent values may have no
 * partner at all, or the few partners present may be the heaviest ones.
 *
 * This module replaces the guess by a measurement.  It takes the most
 * frequent values of the side that has an MCV list and looks each of them
 * up in a btree index of the other side.  The number of lookups is limited
 * and the table itself is not scanned.  The result corrects the join
 * selectivity, and the same number is returned for the clause when it is
 * estimated as a parameterized restriction (the inner side of a nested
 * loop), so that both estimates agree.
 *
 * The estimators are attached to an operator with ALTER OPERATOR; see
 * pg_refjoinsel_attach() in the SQL script.  They delegate to eqsel() and
 * eqjoinsel() whenever the refinement does not apply.
 *
 * Copyright (c) 2026, Andrei Lepikhov
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include <math.h>

#include "access/genam.h"
#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/stratnum.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/visibilitymap.h"
#include "access/xact.h"
#include "catalog/pg_am.h"
#include "catalog/pg_class.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_statistic.h"
#include "catalog/pg_statistic_ext.h"
#include "catalog/pg_type.h"
#include "common/hashfn.h"
#include "common/pg_prng.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/ilist.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "nodes/bitmapset.h"
#include "port/pg_bitutils.h"
#include "portability/instr_time.h"
#include "nodes/nodeFuncs.h"
#include "nodes/pathnodes.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/plancat.h"
#include "optimizer/restrictinfo.h"
#include "optimizer/paths.h"
#include "parser/parsetree.h"
#include "statistics/statistics.h"
#include "storage/bufmgr.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/selfuncs.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "rjs_detour.h"

#if PG_VERSION_NUM < 180000
#error "pg_refjoinsel requires PostgreSQL 18 or later"
#endif

PG_MODULE_MAGIC_EXT(.name = "pg_refjoinsel", .version = "1.0");

PG_FUNCTION_INFO_V1(pg_refjoinsel_restrict);
PG_FUNCTION_INFO_V1(pg_refjoinsel_join);
PG_FUNCTION_INFO_V1(pg_refjoinsel_detour_status);

/*
 * Give up probing once this many heap pages have been visited without
 * finding a visible tuple.  Same value and same purpose as
 * VISITED_PAGES_LIMIT in get_actual_variable_endpoint().
 */
#define RJS_VISITED_PAGES_LIMIT 100

/*
 * When counting the rows behind a found value, a random sample of this many
 * of its index entries on heap pages that are not all-visible is checked in
 * the heap; the share of live rows in it stands for all such entries.  Over
 * n such entries about RJS_COUNT_SAMPLE * (1 + ln(n / RJS_COUNT_SAMPLE))
 * heap checks are made.
 */
#define RJS_COUNT_SAMPLE 16

/*
 * All the counts of one estimate together read at most this many times
 * count_limit index entries.  Values found after that are not counted and
 * bring the mean of the counted ones.
 */
#define RJS_COUNT_BUDGET 8

/*
 * The mean count of the counted values is pulled towards P's average as if
 * this many values with the average count had been counted too, so that a
 * handful of counts does not decide alone.
 */
#define RJS_COUNT_PRIOR 1

/*
 * The hit ratio of the probes is applied to the values that were not
 * probed only if at least this many values were probed.  A ratio taken from
 * two or three lookups says nothing about the rest.
 */
#define RJS_MIN_EXTRAPOLATE_PROBES 10

/*
 * Upper limit of the weight that is always left to the MCV side, however
 * few of its values were found (see rjs_compute_selectivity).
 */
#define RJS_MAX_FLOOR 0.1

/*
 * At most this many times max_probes MCV values are tested against the
 * MCV side's own conditions on the join column, when looking for values
 * that pass them.
 */
#define RJS_FILTER_FACTOR 4

/* How to estimate the part of the MCV side that was not probed */
typedef enum RjsTailMode
{
	RJS_TAIL_CONTAINMENT,		/* keep eqjoinsel's containment assumption */
	RJS_TAIL_EXTRAPOLATE,		/* apply the hit ratio of the probes */
} RjsTailMode;

static const struct config_enum_entry rjs_tail_options[] = {
	{"containment", RJS_TAIL_CONTAINMENT, false},
	{"extrapolate", RJS_TAIL_EXTRAPOLATE, false},
	{NULL, 0, false}
};

/*
 * Nonzero while we ask the planner for the selectivity of a binding clause
 * (see rjs_enum_scankey); our join estimator then steps aside.
 */
static int	rjs_divisor_depth = 0;

/* Largest group of join clauses estimated together */
#define RJS_MAX_GROUP 8

/* What to report in the server log, per estimated join (pg_refjoinsel.log) */
typedef enum RjsLogMode
{
	RJS_LOG_OFF,
	RJS_LOG_APPLIED,			/* the joins we estimated */
	RJS_LOG_VERBOSE,			/* ... and the ones we declined, with the reason */
} RjsLogMode;

static const struct config_enum_entry rjs_log_options[] = {
	{"off", RJS_LOG_OFF, false},
	{"applied", RJS_LOG_APPLIED, false},
	{"verbose", RJS_LOG_VERBOSE, false},
	{NULL, 0, false}
};

/* GUC variables */
static bool rjs_enable = true;
static int	rjs_max_probes = 32;
static int	rjs_max_prefix_values = 4;
static int	rjs_scan_max_pages = 4;
static int	rjs_count_limit = 1000;
static bool rjs_scan_permanent = false;
static int	rjs_tail = RJS_TAIL_CONTAINMENT;
static bool rjs_trace = false;
static bool rjs_clauselist = true;
static bool rjs_multicolumn = true;
static bool rjs_read_values = true;
static bool rjs_both_mcv = true;
static int	rjs_log = RJS_LOG_OFF;
static bool rjs_log_timing = true;


/*
 * How one estimate was made, filled in by the estimators while
 * pg_refjoinsel.log is on and reported by rjs_log_estimate().
 */
typedef struct RjsLogRec
{
	bool		have_method;	/* the fields below are set */
	bool		scanned;		/* P was read, not probed through an index */
	bool		readm;			/* M was read and its values probed */
	int			nknown;			/* ... of which in P's MCV list */
	Oid			relM;
	Oid			relP;
	int			k;
	AttrNumber	attnoM[RJS_MAX_GROUP];
	AttrNumber	attnoP[RJS_MAX_GROUP];
	Oid			indexoid;
	Oid			statoid;		/* group path: the statistics of M */
	BlockNumber pages;			/* scan: pages and rows of P, its distinct */
	double		rows;			/* combinations of the join columns */
	int			nentries;
	int			nprobed;		/* values looked up, and found */
	int			nfound;
	bool		counted;		/* rows behind the found values were counted */
	double		meanrows;		/* ... their mean */
	double		minrows;		/* ... the smallest and largest */
	double		maxrows;
	int			ncapped;		/* ... how many hit count_limit */
	int			ncounted;		/* found values counted within the budget */
	int			nsampled;		/* entries checked in the heap, and live */
	int			nlive;
	double		tail_share;		/* share of F from values not looked up */
	double		msec;			/* time the estimate took */
	const char *reason;			/* why the estimate was declined */
} RjsLogRec;

static RjsLogRec rjs_logrec;

/* The detour of clauselist_selectivity_ext() is in place */
static bool rjs_detour_active = false;

/* Nonzero while the detour itself works: nested calls pass straight on */
static int	rjs_detour_depth = 0;

/* Why the detour could not be installed, for pg_refjoinsel_detour_status() */
static const char *rjs_detour_failure = NULL;

/* Counters of this backend, for pg_refjoinsel_detour_status() */
static int64 rjs_detour_calls = 0;		/* calls of the detour */
static int64 rjs_detour_lists = 0;		/* lists in which we estimated something */
static int64 rjs_detour_groups = 0;		/* groups estimated by the multi-column path */
static int64 rjs_detour_pairs = 0;		/* clauses estimated by the per-column path */

/*
 * Cache of probe results.
 *
 * A join clause is estimated many times while one query is planned: once
 * per candidate join relation, and once per index path and parameterization
 * as a restriction.  The result of the probes depends only on the two
 * relations as this query sees them, so it is computed once and kept for
 * the rest of the planning.
 *
 * There is one cache per PlannerGlobal.  Its memory context is a child of
 * the context that holds the PlannerGlobal, so the cache cannot outlive it.
 * The reset callback unlinks the cache when that happens, which is what
 * makes it safe to identify a planner run by the address of its
 * PlannerGlobal.
 */
typedef struct RjsKey
{
	PlannerInfo *root;			/* varnos are local to a PlannerInfo */
	Index		varno1;
	Index		varno2;
	AttrNumber	attno1;
	AttrNumber	attno2;
	Oid			opno;			/* operator with column 1 on the left */
	Oid			collation;
} RjsKey;

typedef struct RjsEntry
{
	RjsKey		key;			/* hash key, must be first */
	bool		applied;		/* false: use the standard estimate */
	Selectivity selec;
} RjsEntry;

typedef struct RjsCache
{
	dlist_node	node;
	PlannerGlobal *glob;
	HTAB	   *htab;			/* RjsKey -> RjsEntry */
	HTAB	   *grouptab;		/* RjsGroupKey -> RjsGroupEntry */
	HTAB	   *counttab;		/* RjsCountKey -> RjsCountEntry */
	MemoryContextCallback callback;
} RjsCache;

/*
 * Cache entry of a group of join clauses between two relations, estimated
 * together (see rjs_group_selectivity).  The clauses are in a canonical
 * order: relation 1 is the one with the lower varno, and the pairs of
 * columns are sorted.
 */
typedef struct RjsGroupKey
{
	PlannerInfo *root;
	Index		varno1;
	Index		varno2;
	int			nclauses;
	AttrNumber	attno1[RJS_MAX_GROUP];
	AttrNumber	attno2[RJS_MAX_GROUP];
	Oid			opno[RJS_MAX_GROUP];	/* column 1 on the left */
	Oid			collation[RJS_MAX_GROUP];
} RjsGroupKey;

typedef struct RjsGroupEntry
{
	RjsGroupKey key;			/* hash key, must be first */
	bool		applied;
	Selectivity selec;
} RjsGroupEntry;

/*
 * Result of looking up one value, kept for the rest of the planner run: the
 * same register is probed with the same keys from every branch of a UNION
 * ALL, and every orientation and path that reaches it.
 */
typedef struct RjsCountKey
{
	uint64		h1;				/* two independent hashes of the index, the */
	uint64		h2;				/* limit and every scan key argument */
} RjsCountKey;

typedef struct RjsCountEntry
{
	RjsCountKey key;			/* hash key, must be first */
	bool		found;
	bool		counted;
	bool		capped;
	int64		nsure;
	int64		nunsure;
	int			nsampled;
	int			nlive;
} RjsCountEntry;

static dlist_head rjs_caches = DLIST_STATIC_INIT(rjs_caches);

/* Result of probing the MCV values of one column in the other's index */
typedef struct RjsProbe
{
	int			nprobed;		/* MCV values looked up */
	int			nfound;			/* ... of which have a partner */
	double		mass_probed;	/* sum of frequencies of the probed values */
	double		mass_found;		/* sum of frequencies of the found values */
	int			nexcluded;		/* MCV values excluded by M's own conditions */

	/*
	 * Rows of P behind each found value, if they were counted (see
	 * rjs_probe_index): index entries for the value in the part of P the
	 * lookups see, at most count_limit of them per value.
	 */
	bool		counted;
	int			ncapped;		/* found values whose count hit the limit */
	double		count_sum;		/* sum of the counts of the found values */
	double		count_weighted; /* sum of frequency times count, likewise */
	double		capped_mass;	/* sum of the frequencies of capped values */
	double		capped_weighted;	/* their share of count_weighted */
	double		capped_sum;		/* their share of count_sum */
	double		count_limit;	/* the limit the counts were taken with */
	int			ncounted;		/* found values that were counted */
	double		mass_counted;	/* ... and their frequencies */
	double		mcv_mass;		/* set by the caller: MCV mass of M that can
								 * reach the join, probed or not */
	double		count_min;		/* smallest and largest count */
	double		count_max;
	int64		nunsure;		/* entries on pages that are not all-visible */
	int			nsampled;		/* ... of which checked in the heap */
	int			nlive;			/* ... and found live */
	bool		gaveup;			/* stopped at the visited-pages limit */
} RjsProbe;

/*
 * What the restriction clauses of the MCV side M say, as far as it matters
 * for the probes.
 *
 * Simple clauses on the join column itself are applied to the MCV values:
 * a value they reject cannot reach the join, so it is neither probed nor
 * counted.  'same_sel' is the planner's selectivity of those clauses.
 *
 * Clauses on other columns are taken to be independent of the join column,
 * as the planner takes them.
 */
typedef struct RjsFilter
{
	bool		have_same;		/* some clause on the join column was applied */
	Selectivity same_sel;
	double		mass_excluded;	/* frequency of the MCV values rejected */
} RjsFilter;

/*
 * A clause on the join column that can be applied to a value of it:
 * "column op const", "const op column", "column op ANY/ALL (const array)"
 * or "column IS [NOT] NULL".
 */
typedef enum RjsTestKind
{
	RJS_TEST_OP,
	RJS_TEST_ARRAY,
	RJS_TEST_NULL,
} RjsTestKind;

typedef struct RjsValueTest
{
	RjsTestKind kind;
	FmgrInfo	proc;
	Oid			collation;
	bool		column_left;	/* RJS_TEST_OP: column is the left operand */
	Datum		constvalue;		/* RJS_TEST_OP */
	int			nelems;			/* RJS_TEST_ARRAY */
	Datum	   *elems;
	bool	   *elemnulls;
	bool		use_or;
	bool		is_not_null;	/* RJS_TEST_NULL */
} RjsValueTest;

/*
 * How to look a value up in an index of the probed relation.
 *
 * A probed value has 'nvals' components; component d goes into scan key
 * valkey[d].  For a single column that is the last scan key.  The keys before it bind the leading
 * index columns: either to a constant of the query, or, for "enumerated"
 * columns, to each of a few values in turn.
 *
 * Bound leading columns mean that the lookup sees only a part of the
 * relation.  'const_sel' and 'enum_sel' are the planner's estimates of the
 * parts selected by the constants and by the enumerated values.
 * 'enum_join_sel' estimates what the planner will apply for the join
 * clauses that bind the enumerated columns.
 */
typedef struct RjsIndexPlan
{
	IndexOptInfo *index;
	int			nkeys;
	ScanKeyData skeys[INDEX_MAX_KEYS];
	int			nvals;			/* number of keys that take a probed value */
	int			valkey[INDEX_MAX_KEYS]; /* their scan key numbers */
	int			nenum;			/* number of enumerated leading columns */
	int			enumkey[INDEX_MAX_KEYS];	/* their scan key numbers */
	int			enumnvalues[INDEX_MAX_KEYS];
	Datum	   *enumvalues[INDEX_MAX_KEYS];
	int			ncombos;		/* product of enumnvalues[], 1 if none */
	Selectivity const_sel;		/* part of P fixed by constants */
	Selectivity enum_sel;		/* part of P having the enumerated values */
	Selectivity enum_join_sel;	/* selectivity of the enumerated join clauses */
} RjsIndexPlan;

#define RjsIndexCollMatches(idxcoll, exprcoll) \
	((idxcoll) == InvalidOid || (idxcoll) == (exprcoll))


/*
 * Memory context callback: the context that holds the PlannerGlobal is
 * being reset or deleted, so forget the cache that lived in it.
 */
static void
rjs_cache_reset_callback(void *arg)
{
	RjsCache   *cache = (RjsCache *) arg;

	dlist_delete(&cache->node);
}

/*
 * Find or create the cache for the planner run that 'root' belongs to.
 */
static RjsCache *
rjs_get_cache(PlannerInfo *root)
{
	dlist_iter	iter;
	MemoryContext cxt;
	RjsCache   *cache;
	HASHCTL		ctl;

	if (root->glob == NULL)
		return NULL;

	dlist_foreach(iter, &rjs_caches)
	{
		cache = dlist_container(RjsCache, node, iter.cur);
		if (cache->glob == root->glob)
			return cache;
	}

	cxt = AllocSetContextCreate(GetMemoryChunkContext(root->glob),
								"pg_refjoinsel cache",
								ALLOCSET_SMALL_SIZES);
	cache = (RjsCache *) MemoryContextAllocZero(cxt, sizeof(RjsCache));
	cache->glob = root->glob;

	ctl.keysize = sizeof(RjsKey);
	ctl.entrysize = sizeof(RjsEntry);
	ctl.hcxt = cxt;
	cache->htab = hash_create("pg_refjoinsel cache", 16, &ctl,
							  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

	ctl.keysize = sizeof(RjsGroupKey);
	ctl.entrysize = sizeof(RjsGroupEntry);
	ctl.hcxt = cxt;
	cache->grouptab = hash_create("pg_refjoinsel group cache", 16, &ctl,
								  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

	ctl.keysize = sizeof(RjsCountKey);
	ctl.entrysize = sizeof(RjsCountEntry);
	ctl.hcxt = cxt;
	cache->counttab = hash_create("pg_refjoinsel count cache", 64, &ctl,
								  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

	cache->callback.func = rjs_cache_reset_callback;
	cache->callback.arg = cache;
	MemoryContextRegisterResetCallback(cxt, &cache->callback);
	dlist_push_head(&rjs_caches, &cache->node);

	return cache;
}

/*
 * If 'node' is a plain column of a table that is a base relation of this
 * query level, possibly under a binary-compatible relabeling, return the
 * Var.
 */
static Var *
rjs_plain_var(PlannerInfo *root, Node *node)
{
	Var		   *var;

	if (node && IsA(node, RelabelType))
		node = (Node *) ((RelabelType *) node)->arg;
	if (node == NULL || !IsA(node, Var))
		return NULL;

	var = (Var *) node;
	if (var->varlevelsup != 0 ||
		IS_SPECIAL_VARNO(var->varno) ||
		var->varattno <= 0)
		return NULL;
	if (find_base_rel_noerr(root, var->varno) == NULL)
		return NULL;
	if (planner_rt_fetch(var->varno, root)->rtekind != RTE_RELATION)
		return NULL;

	return var;
}

/*
 * May the user read every row of this column?
 *
 * The values of one table are looked up in another one, and the outcome
 * shows in the row estimates and in the trace.  Nothing must be revealed
 * that the user could not find out with a query.  examine_variable()'s
 * acl_ok flag is no help: it is not computed when a column has no
 * statistics, which is the normal state of the probed side.
 */
static bool
rjs_column_selectable(PlannerInfo *root, Index varno, AttrNumber attno)
{
	Bitmapset  *attrs;

	attrs = bms_make_singleton(attno - FirstLowInvalidHeapAttributeNumber);
	return all_rows_selectable(root, varno, attrs);
}

/*
 * Can an index of 'rel' answer whether the relation holds a value?  Only
 * an ordinary table read by itself qualifies: an inheritance parent stands
 * for its children too, and its own index does not cover them.  A leaf
 * partition or inheritance child joined on its own (a partitionwise join)
 * is such a table.
 */
static bool
rjs_rel_is_probeable(PlannerInfo *root, RelOptInfo *rel)
{
	RangeTblEntry *rte;

	if (rel == NULL ||
		(rel->reloptkind != RELOPT_BASEREL &&
		 rel->reloptkind != RELOPT_OTHER_MEMBER_REL))
		return false;

	rte = planner_rt_fetch(rel->relid, root);
	if (rte->rtekind != RTE_RELATION || rte->inh)
		return false;
	if (rte->relkind != RELKIND_RELATION && rte->relkind != RELKIND_MATVIEW)
		return false;

	return true;
}

/*
 * Does the column have an MCV list?  Nothing is fetched.
 */
static bool
rjs_has_mcv(VariableStatData *vardata)
{
	AttStatsSlot sslot;

	if (!HeapTupleIsValid(vardata->statsTuple))
		return false;
	if (!get_attstatsslot(&sslot, vardata->statsTuple,
						  STATISTIC_KIND_MCV, InvalidOid, 0))
		return false;
	free_attstatsslot(&sslot);
	return true;
}

/*
 * Translate a column of a partition or inheritance child into the column of
 * its topmost parent.  Returns false if the column has no counterpart.
 */
static bool
rjs_top_parent_column(PlannerInfo *root, Var *var)
{
	while (root->append_rel_array != NULL &&
		   root->append_rel_array[var->varno] != NULL)
	{
		AppendRelInfo *appinfo = root->append_rel_array[var->varno];
		AttrNumber	parent_attno;

		if (var->varattno > appinfo->num_child_cols)
			return false;
		parent_attno = appinfo->parent_colnos[var->varattno - 1];
		if (parent_attno <= 0)
			return false;
		var->varno = appinfo->parent_relid;
		var->varattno = parent_attno;
	}
	return true;
}

/*
 * The two columns may belong to an equivalence class with more members:
 * "m.x = p.y AND p.y = q.z".  The planner then derives a clause for every
 * pair and uses whichever fits the join order.  If m.x could be refined
 * against both p.y and q.z, joining all three would apply "the part of m
 * that has a partner" twice, although the two losses are usually the same
 * rows.  The standard estimate has no such problem, because it assumes
 * that nothing is lost.
 *
 * So we refine a pair only when every other member of its class has an MCV
 * list: clauses between two MCV columns are estimated by eqjoinsel() from
 * the lists themselves.  Return false if some other member has none, or is
 * something we cannot tell.
 */
static bool
rjs_eclass_allows(PlannerInfo *root, Var *var1, Var *var2)
{
	ListCell   *lc;
	Var			top1;
	Var			top2;

	/*
	 * Equivalence classes hold the columns of the parent of a partition or
	 * inheritance child, not of the child itself.
	 */
	top1 = *var1;
	top2 = *var2;
	if (!rjs_top_parent_column(root, &top1) ||
		!rjs_top_parent_column(root, &top2))
		return false;
	var1 = &top1;
	var2 = &top2;

	foreach(lc, root->eq_classes)
	{
		EquivalenceClass *ec = (EquivalenceClass *) lfirst(lc);
		bool		have1 = false;
		bool		have2 = false;
		bool		others_ok = true;
		ListCell   *lc2;

		if (!bms_is_member(var1->varno, ec->ec_relids) ||
			!bms_is_member(var2->varno, ec->ec_relids))
			continue;

		foreach(lc2, ec->ec_members)
		{
			EquivalenceMember *em = (EquivalenceMember *) lfirst(lc2);
			Var		   *var;
			VariableStatData vardata;

			if (em->em_is_const)
				continue;

			var = rjs_plain_var(root, (Node *) em->em_expr);
			if (var == NULL)
			{
				others_ok = false;
				continue;
			}
			if (var->varno == var1->varno && var->varattno == var1->varattno)
			{
				have1 = true;
				continue;
			}
			if (var->varno == var2->varno && var->varattno == var2->varattno)
			{
				have2 = true;
				continue;
			}

			examine_variable(root, (Node *) em->em_expr, 0, &vardata);
			if (!rjs_has_mcv(&vardata))
				others_ok = false;
			ReleaseVariableStats(vardata);
		}

		if (have1 && have2)
			return others_ok;
	}

	/* Not in a common class: the clause stands alone */
	return true;
}

/*
 * Look for "indexcol = Const" among the restriction clauses of the
 * relation.  On success, fill the scan key for that index column and
 * return the selectivity of the clause.
 *
 * This is what lets an index be probed when the join column is not its
 * first column but everything before it is fixed by the query.
 */
static bool
rjs_const_scankey(PlannerInfo *root, RelOptInfo *rel, IndexOptInfo *index,
				  int indexcol, ScanKey skey, Selectivity *selec)
{
	ListCell   *lc;

	/* The constant says something about this column, too */
	if (index->indexkeys[indexcol] <= 0 ||
		!rjs_column_selectable(root, rel->relid, index->indexkeys[indexcol]))
		return false;

	foreach(lc, rel->baserestrictinfo)
	{
		RestrictInfo *rinfo = lfirst_node(RestrictInfo, lc);
		OpExpr	   *op;
		Node	   *leftop;
		Node	   *rightop;
		Const	   *con;
		Oid			opno;
		Oid			lefttype;
		Oid			righttype;

		if (rinfo->pseudoconstant || !IsA(rinfo->clause, OpExpr))
			continue;
		op = (OpExpr *) rinfo->clause;
		if (list_length(op->args) != 2)
			continue;

		leftop = (Node *) linitial(op->args);
		rightop = (Node *) lsecond(op->args);

		if (IsA(rightop, Const) &&
			match_index_to_operand(leftop, indexcol, index))
		{
			con = (Const *) rightop;
			opno = op->opno;
		}
		else if (IsA(leftop, Const) &&
				 match_index_to_operand(rightop, indexcol, index))
		{
			con = (Const *) leftop;
			opno = get_commutator(op->opno);
			if (!OidIsValid(opno))
				continue;
		}
		else
			continue;

		if (con->constisnull)
			continue;
		if (!RjsIndexCollMatches(index->indexcollations[indexcol],
								 op->inputcollid))
			continue;
		if (get_op_opfamily_strategy(opno, index->opfamily[indexcol]) !=
			BTEqualStrategyNumber)
			continue;

		op_input_types(opno, &lefttype, &righttype);
		ScanKeyEntryInitialize(skey,
							   0,
							   indexcol + 1,
							   BTEqualStrategyNumber,
							   righttype,
							   index->indexcollations[indexcol],
							   get_opcode(opno),
							   con->constvalue);
		*selec = clause_selectivity(root, (Node *) rinfo, 0, JOIN_INNER, NULL);
		return true;
	}

	return false;
}

/*
 * Find a column of relation 'partner_relid' that the query equates with
 * the index column 'indexcol' of 'rel': "indexcol = partner.column".
 * Returns the partner expression, our own side of the clause, and the
 * operator in that form.
 *
 * Both places where such a clause can live are searched: the join clauses
 * of the relation (clauses of outer joins stay there) and the equivalence
 * classes (where the clauses of inner joins end up).
 */
static Node *
rjs_find_partner(PlannerInfo *root, RelOptInfo *rel, IndexOptInfo *index,
				 int indexcol, Index partner_relid, Node **mine, Oid *opno)
{
	ListCell   *lc;
	Relids		pair;

	pair = bms_add_member(bms_make_singleton(rel->relid), partner_relid);

	foreach(lc, rel->joininfo)
	{
		RestrictInfo *rinfo = lfirst_node(RestrictInfo, lc);
		Relids		required;
		OpExpr	   *op;
		Node	   *leftop;
		Node	   *rightop;
		Node	   *self;
		Node	   *other;
		Oid			candidate;
		Var		   *var;

		/*
		 * The clause must be enforced where the two relations are joined.  A
		 * clause in the ON condition of an outer join to a third relation
		 * mentions only our two, but it decides only whether the third one
		 * matches; it filters nothing at our join.
		 */
		required = bms_intersect(rinfo->required_relids, root->all_baserels);
		if (!bms_is_subset(required, pair))
			continue;

		if (!IsA(rinfo->clause, OpExpr))
			continue;
		op = (OpExpr *) rinfo->clause;
		if (list_length(op->args) != 2)
			continue;

		leftop = (Node *) linitial(op->args);
		rightop = (Node *) lsecond(op->args);

		if (match_index_to_operand(leftop, indexcol, index))
		{
			self = leftop;
			other = rightop;
			candidate = op->opno;
		}
		else if (match_index_to_operand(rightop, indexcol, index))
		{
			self = rightop;
			other = leftop;
			candidate = get_commutator(op->opno);
			if (!OidIsValid(candidate))
				continue;
		}
		else
			continue;

		var = rjs_plain_var(root, other);
		if (var == NULL || var->varno != partner_relid ||
			var->varnullingrels != NULL)
			continue;
		if (!RjsIndexCollMatches(index->indexcollations[indexcol],
								 op->inputcollid))
			continue;
		if (get_op_opfamily_strategy(candidate, index->opfamily[indexcol]) !=
			BTEqualStrategyNumber)
			continue;

		*mine = self;
		*opno = candidate;
		return other;
	}

	foreach(lc, root->eq_classes)
	{
		EquivalenceClass *ec = (EquivalenceClass *) lfirst(lc);
		EquivalenceMember *self = NULL;
		EquivalenceMember *other = NULL;
		ListCell   *lc2;
		Oid			candidate;

		if (ec->ec_has_volatile ||
			!bms_is_member(rel->relid, ec->ec_relids) ||
			!bms_is_member(partner_relid, ec->ec_relids))
			continue;
		if (!list_member_oid(ec->ec_opfamilies, index->opfamily[indexcol]) ||
			!RjsIndexCollMatches(index->indexcollations[indexcol],
								 ec->ec_collation))
			continue;

		foreach(lc2, ec->ec_members)
		{
			EquivalenceMember *em = (EquivalenceMember *) lfirst(lc2);
			Var		   *var;

			if (em->em_is_const)
				continue;
			if (match_index_to_operand((Node *) em->em_expr, indexcol, index))
			{
				self = em;
				continue;
			}
			var = rjs_plain_var(root, (Node *) em->em_expr);
			if (var != NULL && var->varno == partner_relid &&
				var->varnullingrels == NULL)
				other = em;
		}
		if (self == NULL || other == NULL)
			continue;

		candidate = get_opfamily_member(index->opfamily[indexcol],
										self->em_datatype,
										other->em_datatype,
										BTEqualStrategyNumber);
		if (!OidIsValid(candidate))
			continue;

		*mine = (Node *) self->em_expr;
		*opno = candidate;
		return (Node *) other->em_expr;
	}

	return NULL;
}

/*
 * Try to bind the leading index column 'indexcol' through a join clause
 * with the other relation of the pair.
 *
 * A composite reference is stored in two or more columns, and both tables
 * are joined on all of them.  An index on such a reference cannot be probed
 * for the last column alone.  But if the query says "indexcol =
 * partner.column", and the statistics show that partner.column takes only a
 * few values and list all of them, then a value of the join column has a
 * partner only if it is found in the index under one of those values.  So
 * we enumerate them.
 *
 * On success the scan key is filled, except for its argument; the values
 * are returned in memory of the current context, *selec is the estimated
 * fraction of 'rel' whose index column has one of these values, and
 * *join_selec the estimated selectivity of the binding join clause.
 */
static bool
rjs_enum_scankey(PlannerInfo *root, RelOptInfo *rel, IndexOptInfo *index,
				 int indexcol, Index partner_relid, ScanKey skey,
				 Datum **values, int *nvalues, Selectivity *selec,
				 Selectivity *join_selec)
{
	Node	   *partner;
	Node	   *mine;
	Var		   *partner_var;
	Oid			opno;
	Oid			lefttype;
	Oid			righttype;
	VariableStatData vardata;
	VariableStatData myvardata;
	AttStatsSlot sslot;
	Selectivity sum = 0.0;
	Selectivity join_sel = 1.0;
	SpecialJoinInfo sjinfo;
	bool		ok = false;

	if (rjs_max_prefix_values <= 0)
		return false;

	partner = rjs_find_partner(root, rel, index, indexcol, partner_relid,
							   &mine, &opno);
	if (partner == NULL)
		return false;

	/* Values of both columns are about to be used */
	partner_var = rjs_plain_var(root, partner);
	if (index->indexkeys[indexcol] <= 0 ||
		!rjs_column_selectable(root, rel->relid, index->indexkeys[indexcol]) ||
		!rjs_column_selectable(root, partner_var->varno, partner_var->varattno))
		return false;

	examine_variable(root, partner, 0, &vardata);

	if (HeapTupleIsValid(vardata.statsTuple) &&
		get_attstatsslot(&sslot, vardata.statsTuple,
						 STATISTIC_KIND_MCV, InvalidOid,
						 ATTSTATSSLOT_VALUES))
	{
		Form_pg_statistic stats;

		stats = (Form_pg_statistic) GETSTRUCT(vardata.statsTuple);

		/*
		 * The list must be short and must hold every value of the column:
		 * ANALYZE then reports the number of distinct values as exactly the
		 * length of the list.
		 */
		if (sslot.nvalues > 0 &&
			sslot.nvalues <= rjs_max_prefix_values &&
			stats->stadistinct > 0 &&
			stats->stadistinct <= sslot.nvalues)
		{
			int16		typlen;
			bool		typbyval;
			int			i;

			get_typlenbyval(sslot.valuetype, &typlen, &typbyval);
			*values = (Datum *) palloc(sizeof(Datum) * sslot.nvalues);
			for (i = 0; i < sslot.nvalues; i++)
				(*values)[i] = datumCopy(sslot.values[i], typbyval, typlen);
			*nvalues = sslot.nvalues;
			ok = true;
		}
		free_attstatsslot(&sslot);
	}
	ReleaseVariableStats(vardata);

	if (!ok)
		return false;

	/* The part of our relation that has one of these values */
	examine_variable(root, mine, 0, &myvardata);
	for (int i = 0; i < *nvalues; i++)
		sum += var_eq_const(&myvardata, opno, index->indexcollations[indexcol],
							(*values)[i], false, true, false);
	ReleaseVariableStats(myvardata);
	CLAMP_PROBABILITY(sum);
	*selec = sum;

	/*
	 * The selectivity the planner will apply for the binding clause itself.
	 * Ask the operator's own estimator, as the planner does, so that the
	 * division in rjs_compute_selectivity cancels it exactly.  Our join
	 * estimator steps aside meanwhile, which also rules out recursion.
	 */
	init_dummy_sjinfo(&sjinfo, bms_make_singleton(rel->relid),
					  bms_make_singleton(partner_relid));
	rjs_divisor_depth++;
	PG_TRY();
	{
		join_sel = join_selectivity(root, opno, list_make2(mine, partner),
									index->indexcollations[indexcol],
									JOIN_INNER, &sjinfo);
	}
	PG_FINALLY();
	{
		rjs_divisor_depth--;
	}
	PG_END_TRY();
	CLAMP_PROBABILITY(join_sel);
	*join_selec = join_sel;

	op_input_types(opno, &lefttype, &righttype);
	ScanKeyEntryInitialize(skey,
						   0,
						   indexcol + 1,
						   BTEqualStrategyNumber,
						   righttype,
						   index->indexcollations[indexcol],
						   get_opcode(opno),
						   (Datum) 0);
	return true;
}

/*
 * Choose an index of 'rel' in which values of the column 'node' can be
 * looked up with the operator 'opno' ("column opno value"), and work out
 * the scan keys.
 *
 * The column must be a key column of a btree index, and every index column
 * before it must be bound: to a constant of the query, or else to the few
 * values of the column it is joined to in relation 'partner_relid' (see
 * rjs_enum_scankey).  A lookup is then a single descent of the tree, or a
 * few of them.  We never leave a leading column unbound: that would turn
 * the lookup into a skip scan or a full index scan.
 *
 * Among the usable indexes we prefer the one that needs the fewest
 * descents per value, and then the one with the most leading columns bound:
 * its lookups see just the rows that the query's conditions on those columns
 * select, which is the question being asked.
 */
static bool
rjs_choose_index(PlannerInfo *root, RelOptInfo *rel, Node *node,
				 Oid opno, Oid collation, Index partner_relid,
				 RjsIndexPlan *plan)
{
	bool		have_plan = false;
	ListCell   *lc;

	foreach(lc, rel->indexlist)
	{
		IndexOptInfo *index = (IndexOptInfo *) lfirst(lc);
		RjsIndexPlan cand;
		Oid			lefttype;
		Oid			righttype;
		int			pos;
		int			i;

		if (index->relam != BTREE_AM_OID ||
			index->hypothetical ||
			index->indpred != NIL)
			continue;

		/* Find the column among the key columns */
		for (pos = 0; pos < index->nkeycolumns; pos++)
		{
			if (match_index_to_operand(node, pos, index))
				break;
		}
		if (pos >= index->nkeycolumns)
			continue;

		if (!RjsIndexCollMatches(index->indexcollations[pos], collation))
			continue;
		if (get_op_opfamily_strategy(opno, index->opfamily[pos]) !=
			BTEqualStrategyNumber)
			continue;

		/* Every leading column must be bound */
		cand.index = index;
		cand.nkeys = pos + 1;
		cand.nenum = 0;
		cand.ncombos = 1;
		cand.const_sel = 1.0;
		cand.enum_sel = 1.0;
		cand.enum_join_sel = 1.0;
		for (i = 0; i < pos; i++)
		{
			Selectivity s;
			Selectivity js;

			if (rjs_const_scankey(root, rel, index, i, &cand.skeys[i], &s))
			{
				cand.const_sel *= s;
				continue;
			}

			if (!rjs_enum_scankey(root, rel, index, i, partner_relid,
								  &cand.skeys[i],
								  &cand.enumvalues[cand.nenum],
								  &cand.enumnvalues[cand.nenum],
								  &s, &js))
				break;
			cand.enumkey[cand.nenum] = i;
			cand.ncombos *= cand.enumnvalues[cand.nenum];
			cand.nenum++;
			cand.enum_sel *= s;
			cand.enum_join_sel *= js;
			if (cand.ncombos > rjs_max_prefix_values)
				break;
		}
		if (i < pos)
			continue;

		if (have_plan &&
			(cand.ncombos > plan->ncombos ||
			 (cand.ncombos == plan->ncombos && cand.nkeys <= plan->nkeys)))
			continue;

		op_input_types(opno, &lefttype, &righttype);
		ScanKeyEntryInitialize(&cand.skeys[pos],
							   0,
							   pos + 1,
							   BTEqualStrategyNumber,
							   righttype,
							   index->indexcollations[pos],
							   get_opcode(opno),
							   (Datum) 0);

		plan->index = cand.index;
		plan->nkeys = cand.nkeys;
		memcpy(plan->skeys, cand.skeys, sizeof(ScanKeyData) * cand.nkeys);
		plan->nvals = 1;
		plan->valkey[0] = pos;
		plan->nenum = cand.nenum;
		plan->ncombos = cand.ncombos;
		plan->const_sel = cand.const_sel;
		plan->enum_sel = cand.enum_sel;
		plan->enum_join_sel = cand.enum_join_sel;
		for (i = 0; i < cand.nenum; i++)
		{
			plan->enumkey[i] = cand.enumkey[i];
			plan->enumnvalues[i] = cand.enumnvalues[i];
			plan->enumvalues[i] = cand.enumvalues[i];
		}
		have_plan = true;
	}

	return have_plan;
}

/*
 * Look up the most frequent values of one side in an index of the other
 * relation.
 *
 * 'freqs' are the frequencies of 'nvalues' values, most frequent first.
 * Value i has plan->nvals components, values[i * nvals .. i * nvals + nvals
 * - 1], one per value scan key (several for a multi-column join).  A value
 * is found if the index has a visible entry for it under any combination of
 * the enumerated leading columns.
 *
 * Visibility is checked like get_actual_variable_endpoint() does it: with
 * SnapshotNonVacuumable, which accepts everything that is not known dead,
 * and with a limit on the heap pages visited in vain.  When the limit is
 * hit we stop; the value being looked up then counts as not probed.  The
 * limit applies only until a value is found.
 *
 * With count_limit > 0, a found value's index entries are then counted, in
 * every enumerated combination: the sum assumes that the join column
 * determines the enumerated columns, as for a composite reference, and
 * overcounts by up to the number of combinations otherwise.  Entries on
 * all-visible pages count as rows; of the others a random sample is checked
 * under the planner's snapshot (see RJS_COUNT_SAMPLE).  Entries before the
 * first visible one are not counted.  All counts of one call together stay
 * within RJS_COUNT_BUDGET * count_limit entries.
 */

/*
 * Append the bytes of a scan key argument to a key being built.  Returns
 * false for a value that cannot serve as a key (stored out of line or
 * compressed).
 */
static bool
rjs_key_append(StringInfo buf, Datum value, Oid type)
{
	int16		typlen;
	bool		typbyval;

	get_typlenbyval(type, &typlen, &typbyval);
	if (typbyval)
		appendBinaryStringInfo(buf, (char *) &value, sizeof(Datum));
	else if (typlen > 0)
		appendBinaryStringInfo(buf, DatumGetPointer(value), typlen);
	else if (typlen == -1)
	{
		struct varlena *v = (struct varlena *) DatumGetPointer(value);
		int32		len;

		if (VARATT_IS_EXTERNAL(v) || VARATT_IS_COMPRESSED(v))
			return false;
		len = VARSIZE_ANY_EXHDR(v);
		appendBinaryStringInfo(buf, (char *) &len, sizeof(len));
		appendBinaryStringInfo(buf, VARDATA_ANY(v), len);
	}
	else
		appendStringInfoString(buf, DatumGetCString(value));
	appendStringInfoChar(buf, '\0');
	return true;
}

/* Order TIDs by block, so that each heap page is read once */
static int
rjs_tid_cmp(const void *a, const void *b)
{
	return ItemPointerCompare((ItemPointer) a, (ItemPointer) b);
}

/*
 * Is there a tuple visible to 'snapshot' at 'tid' (following its HOT chain)?
 * For heap tables the page is read and searched directly, so that, unlike
 * an index scan's heap fetch, planning does not prune it.  '*buf' keeps the
 * last page pinned for the next TID; the caller releases it.
 */
static bool
rjs_tid_live(Relation heapRel, ItemPointer tid, Snapshot snapshot,
			 Buffer *buf, IndexFetchTableData *fetch, TupleTableSlot *slot)
{
	BlockNumber block = ItemPointerGetBlockNumber(tid);
	bool		live;

	if (heapRel->rd_rel->relam == HEAP_TABLE_AM_OID)
	{
		HeapTupleData tuple;
		ItemPointerData t = *tid;
		bool		all_dead = false;

		if (*buf == InvalidBuffer || BufferGetBlockNumber(*buf) != block)
		{
			if (*buf != InvalidBuffer)
				ReleaseBuffer(*buf);
			*buf = ReadBuffer(heapRel, block);
		}
		LockBuffer(*buf, BUFFER_LOCK_SHARE);
		live = heap_hot_search_buffer(&t, heapRel, *buf, snapshot, &tuple,
									  &all_dead, true);
		LockBuffer(*buf, BUFFER_LOCK_UNLOCK);
	}
	else
	{
		bool		call_again = false;
		bool		all_dead = false;

		live = table_index_fetch_tuple(fetch, tid, snapshot, slot,
									   &call_again, &all_dead);
		if (live)
			ExecClearTuple(slot);
	}
	return live;
}

/* Add the outcome of one looked-up value to the totals */
static void
rjs_probe_add(RjsProbe *probe, float4 freq, bool found, bool counted,
			  double count, bool capped, int64 nunsure, int nsampled,
			  int nlive)
{
	probe->nprobed++;
	probe->mass_probed += freq;
	if (!found)
		return;
	probe->nfound++;
	probe->mass_found += freq;
	if (!counted)
		return;
	probe->ncounted++;
	probe->mass_counted += freq;
	if (probe->ncounted == 1 || count < probe->count_min)
		probe->count_min = count;
	probe->count_max = Max(probe->count_max, count);
	probe->nunsure += nunsure;
	probe->nsampled += nsampled;
	probe->nlive += nlive;
	probe->count_sum += count;
	probe->count_weighted += freq * count;
	if (capped)
	{
		probe->ncapped++;
		probe->capped_mass += freq;
		probe->capped_weighted += freq * count;
		probe->capped_sum += count;
	}
	probe->counted = true;
}

/* Add the totals of 'src' to 'dst' */
static void
rjs_probe_merge(RjsProbe *dst, const RjsProbe *src)
{
	if (src->ncounted > 0 &&
		(dst->ncounted == 0 || src->count_min < dst->count_min))
		dst->count_min = src->count_min;
	dst->count_max = Max(dst->count_max, src->count_max);
	dst->nprobed += src->nprobed;
	dst->nfound += src->nfound;
	dst->mass_probed += src->mass_probed;
	dst->mass_found += src->mass_found;
	dst->ncounted += src->ncounted;
	dst->mass_counted += src->mass_counted;
	dst->ncapped += src->ncapped;
	dst->count_sum += src->count_sum;
	dst->count_weighted += src->count_weighted;
	dst->capped_mass += src->capped_mass;
	dst->capped_weighted += src->capped_weighted;
	dst->capped_sum += src->capped_sum;
	dst->nunsure += src->nunsure;
	dst->nsampled += src->nsampled;
	dst->nlive += src->nlive;
	dst->counted = dst->ncounted > 0;
	dst->gaveup |= src->gaveup;
}

/*
 * Does the MCV list in 'sslot' hold every value of the column?  ANALYZE
 * then reports the number of distinct values as at most its length.
 */
static bool
rjs_mcv_complete(VariableStatData *vardata, AttStatsSlot *sslot)
{
	Form_pg_statistic stats;

	if (!HeapTupleIsValid(vardata->statsTuple))
		return false;
	stats = (Form_pg_statistic) GETSTRUCT(vardata->statsTuple);
	return stats->stadistinct > 0 && stats->stadistinct <= sslot->nvalues;
}

static void
rjs_probe_index(PlannerInfo *root, Oid heapoid, RjsIndexPlan *plan,
				Datum *values, float4 *freqs, int nvalues,
				int64 *budgetp, RjsProbe *probe)
{
	MemoryContext tmpcontext;
	MemoryContext oldcontext;
	Relation	heapRel;
	Relation	indexRel;
	TupleTableSlot *slot;
	SnapshotData snapshot;
	Snapshot	countsnap;
	IndexScanDesc scan;
	Buffer		vmbuffer = InvalidBuffer;
	Buffer		heapbuf = InvalidBuffer;
	BlockNumber last_heap_block = InvalidBlockNumber;
	int			nvisited = 0;
	bool		giveup = false;
	bool		counting = rjs_count_limit > 0;
	int64		localbudget = (int64) rjs_count_limit * RJS_COUNT_BUDGET;
	int64	   *budget = budgetp ? budgetp : &localbudget;
	ItemPointerData *unsure = NULL;
	RjsCache   *cache = rjs_get_cache(root);
	StringInfoData prefix;
	bool		cacheable = (cache != NULL);
	int			i;

	memset(probe, 0, sizeof(RjsProbe));
	probe->count_limit = rjs_count_limit;

	tmpcontext = AllocSetContextCreate(CurrentMemoryContext,
									   "pg_refjoinsel probe",
									   ALLOCSET_DEFAULT_SIZES);
	oldcontext = MemoryContextSwitchTo(tmpcontext);

	/* The planner already holds locks on both relations */
	heapRel = table_open(heapoid, NoLock);
	indexRel = index_open(plan->index->indexoid, NoLock);

	/* Another session's temporary table cannot be read at all */
	if (RELATION_IS_OTHER_TEMP(heapRel))
		goto done;

	/*
	 * The part of the cache key common to all values: the index, the limit,
	 * and the arguments of the scan keys that do not take the value (the
	 * constants, and every value of the enumerated columns).
	 */
	initStringInfo(&prefix);
	appendBinaryStringInfo(&prefix, (char *) &plan->index->indexoid,
						   sizeof(Oid));
	appendBinaryStringInfo(&prefix, (char *) &rjs_count_limit, sizeof(int));
	for (int j = 0; j < plan->nkeys && cacheable; j++)
	{
		bool		isval = false;
		bool		isenum = false;

		for (int d = 0; d < plan->nvals; d++)
			isval |= (plan->valkey[d] == j);
		appendBinaryStringInfo(&prefix, (char *) &j, sizeof(int));
		if (isval)
			continue;
		for (int e = 0; e < plan->nenum && cacheable; e++)
		{
			if (plan->enumkey[e] != j)
				continue;
			isenum = true;
			for (int v = 0; v < plan->enumnvalues[e] && cacheable; v++)
				cacheable = rjs_key_append(&prefix, plan->enumvalues[e][v],
										   plan->skeys[j].sk_subtype);
		}
		if (!isenum && cacheable)
			cacheable = rjs_key_append(&prefix, plan->skeys[j].sk_argument,
									   plan->skeys[j].sk_subtype);
	}

	slot = table_slot_create(heapRel, NULL);
	InitNonVacuumableSnapshot(snapshot, GlobalVisTestFor(heapRel));
	/* Counted rows are the ones the query will see */
	countsnap = ActiveSnapshotSet() ? GetActiveSnapshot() : &snapshot;
	scan = index_beginscan(heapRel, indexRel, &snapshot, NULL,
						   plan->nkeys, 0);
	if (counting)
		unsure = (ItemPointerData *) palloc(sizeof(ItemPointerData) *
											rjs_count_limit);

	for (i = 0; i < nvalues && !giveup; i++)
	{
		bool		found = false;
		bool		capped = false;
		bool		counting_value = counting && *budget > 0;
		int64		limit = Min((int64) rjs_count_limit, *budget);
		int64		nsure = 0;		/* entries known to be live rows */
		int64		nunsure = 0;	/* entries on pages not all-visible */
		int			nsampled = 0;
		int			nlive = 0;
		double		count;
		int			combo;
		RjsCountKey key;
		RjsCountEntry *centry = NULL;
		bool		cache_value = cacheable;

		for (int d = 0; d < plan->nvals; d++)
			plan->skeys[plan->valkey[d]].sk_argument =
				values[i * plan->nvals + d];

		/* Looked up already in this planner run? */
		if (cache_value)
		{
			StringInfoData kbuf;

			initStringInfo(&kbuf);
			appendBinaryStringInfo(&kbuf, prefix.data, prefix.len);
			for (int d = 0; d < plan->nvals && cache_value; d++)
				cache_value = rjs_key_append(&kbuf,
											 values[i * plan->nvals + d],
											 plan->skeys[plan->valkey[d]].sk_subtype);
			if (cache_value)
			{
				key.h1 = hash_bytes_extended((unsigned char *) kbuf.data,
											 kbuf.len, 0);
				key.h2 = hash_bytes_extended((unsigned char *) kbuf.data,
											 kbuf.len, UINT64CONST(0x5bd1e995));
				centry = (RjsCountEntry *) hash_search(cache->counttab, &key,
													   HASH_FIND, NULL);
			}
			pfree(kbuf.data);
		}
		if (centry != NULL &&
			(!centry->found || !counting_value || centry->counted))
		{
			count = centry->nsure;
			if (centry->nunsure > 0)
				count += (double) centry->nunsure * centry->nlive /
					Max(centry->nsampled, 1);
			rjs_probe_add(probe, freqs[i], centry->found,
						  counting_value && centry->counted, count,
						  centry->capped, centry->nunsure, centry->nsampled,
						  centry->nlive);
			continue;
		}

		for (combo = 0;
			 combo < plan->ncombos && !giveup &&
			 (!found || (counting_value && !capped));
			 combo++)
		{
			ItemPointer tid;
			int			c = combo;
			int			e;

			CHECK_FOR_INTERRUPTS();

			/* Set the enumerated leading columns for this combination */
			for (e = 0; e < plan->nenum; e++)
			{
				int			n = plan->enumnvalues[e];

				plan->skeys[plan->enumkey[e]].sk_argument =
					plan->enumvalues[e][c % n];
				c /= n;
			}

			index_rescan(scan, plan->skeys, plan->nkeys, NULL, 0);

			while ((tid = index_getnext_tid(scan, ForwardScanDirection)) != NULL)
			{
				BlockNumber block = ItemPointerGetBlockNumber(tid);
				bool		visible = false;

				/*
				 * Once the value is known to exist, the remaining entries
				 * are counted.  An entry on an all-visible heap page is a
				 * live row.  The others are kept, and a random sample of
				 * RJS_COUNT_SAMPLE of them is checked after the scan: the
				 * keys a query is processing are often the ones other
				 * sessions are rewriting, so their dead entries are not
				 * negligible.
				 */
				if (found)
				{
					/* An entry beyond the limit: the count is a lower bound */
					if (nsure + nunsure >= limit)
					{
						capped = true;
						break;
					}
					if (((nsure + nunsure) & 4095) == 0)
						CHECK_FOR_INTERRUPTS();
					if (VM_ALL_VISIBLE(heapRel, block, &vmbuffer))
						nsure++;
					else
						unsure[nunsure++] = *tid;
					continue;
				}

				if (VM_ALL_VISIBLE(heapRel, block, &vmbuffer))
					visible = true;
				else if (index_fetch_heap(scan, slot))
				{
					ExecClearTuple(slot);
					visible = true;
				}
				if (visible)
				{
					found = true;
					nsure = 1;
					if (!counting_value)
						break;
					continue;
				}

				/* No visible tuple behind this entry, try the next one */
				if (block != last_heap_block)
				{
					last_heap_block = block;
					if (++nvisited > RJS_VISITED_PAGES_LIMIT)
					{
						giveup = true;
						break;
					}
				}
			}
		}

		if (giveup)
			break;

		/*
		 * Check a random sample of the entries on pages that are not
		 * all-visible, in block order.  The generator is seeded per value, so
		 * a plan does not change from one planning to the next by chance.
		 */
		if (nunsure > 0)
		{
			pg_prng_state prng;

			pg_prng_seed(&prng, UINT64CONST(0x9E3779B97F4A7C15) * (i + 1));
			nsampled = (int) Min(nunsure, (int64) RJS_COUNT_SAMPLE);
			for (int j = 0; j < nsampled; j++)
			{
				int64		r = j + (int64) pg_prng_uint64_range(&prng, 0,
																 nunsure - 1 - j);
				ItemPointerData t = unsure[j];

				unsure[j] = unsure[r];
				unsure[r] = t;
			}
			qsort(unsure, nsampled, sizeof(ItemPointerData), rjs_tid_cmp);
			for (int j = 0; j < nsampled; j++)
				if (rjs_tid_live(heapRel, &unsure[j], countsnap, &heapbuf,
								 scan->xs_heapfetch, slot))
					nlive++;
		}
		count = nsure;
		if (nunsure > 0)
			count += (double) nunsure * nlive / Max(nsampled, 1);

		/*
		 * A count cut short by the budget, not by count_limit, says nothing:
		 * the value is left uncounted like the ones after it.
		 */
		if (found && counting_value && capped && limit < rjs_count_limit)
		{
			*budget = 0;
			counting_value = false;
		}
		if (found && counting_value)
			*budget -= nsure + nunsure;

		rjs_probe_add(probe, freqs[i], found, found && counting_value, count,
					  capped, nunsure, nsampled, nlive);

		/* Remember a value not found, or found and counted */
		if (cache_value && (!found || counting_value))
		{
			centry = (RjsCountEntry *) hash_search(cache->counttab, &key,
												   HASH_ENTER, NULL);
			centry->found = found;
			centry->counted = found && counting_value;
			centry->capped = capped;
			centry->nsure = nsure;
			centry->nunsure = nunsure;
			centry->nsampled = nsampled;
			centry->nlive = nlive;
		}
	}
	probe->counted = probe->ncounted > 0;
	probe->gaveup = giveup;

	if (heapbuf != InvalidBuffer)
		ReleaseBuffer(heapbuf);
	if (vmbuffer != InvalidBuffer)
		ReleaseBuffer(vmbuffer);
	index_endscan(scan);
	ExecDropSingleTupleTableSlot(slot);

done:
	index_close(indexRel, NoLock);
	table_close(heapRel, NoLock);

	MemoryContextSwitchTo(oldcontext);
	MemoryContextDelete(tmpcontext);
}

/* Is 'node' the column 'var', possibly relabeled? */
static bool
rjs_is_column(Node *node, Var *var)
{
	if (node && IsA(node, RelabelType))
		node = (Node *) ((RelabelType *) node)->arg;
	return node != NULL && IsA(node, Var) &&
		((Var *) node)->varlevelsup == 0 &&
		((Var *) node)->varno == var->varno &&
		((Var *) node)->varattno == var->varattno;
}

/*
 * May the operator be called on MCV values while planning?
 *
 * Only if the planner would do so itself: its restriction estimator is one
 * of those that compare the constant with the MCV values through the
 * operator (var_eq_const, mcv_selectivity), and its function is immutable.
 * Anything else may fail on values the query never reaches, return NULL,
 * or have side effects.
 */
static bool
rjs_operator_is_safe(Oid opno, Oid funcid)
{
	switch (get_oprrest(opno))
	{
		case F_EQSEL:
		case F_NEQSEL:
		case F_SCALARLTSEL:
		case F_SCALARLESEL:
		case F_SCALARGTSEL:
		case F_SCALARGESEL:
			break;
		default:
			return false;
	}
	return func_strict(funcid) &&
		func_volatile(funcid) == PROVOLATILE_IMMUTABLE;
}

/*
 * Call a test's function on (a, b).  A NULL result means "does not pass".
 */
static bool
rjs_call_test(RjsValueTest *test, Datum a, Datum b)
{
	LOCAL_FCINFO(fcinfo, 2);
	Datum		result;

	InitFunctionCallInfoData(*fcinfo, &test->proc, 2, test->collation,
							 NULL, NULL);
	fcinfo->args[0].value = a;
	fcinfo->args[0].isnull = false;
	fcinfo->args[1].value = b;
	fcinfo->args[1].isnull = false;
	result = FunctionCallInvoke(fcinfo);
	if (fcinfo->isnull)
		return false;
	return DatumGetBool(result);
}

/*
 * If 'clause' is a simple condition on the column 'var' that can be applied
 * to a value of it, return a test for it; otherwise NULL.
 *
 * Only operators that the planner itself evaluates on MCV values are used
 * (see rjs_operator_is_safe), and they are called just as mcv_selectivity()
 * calls them: with a value of the column and the constant of the clause.
 * Nothing else of the user's expression is evaluated.
 */
static RjsValueTest *
rjs_make_value_test(Node *clause, Var *var)
{
	RjsValueTest *test;

	if (IsA(clause, OpExpr))
	{
		OpExpr	   *op = (OpExpr *) clause;
		Node	   *left;
		Node	   *right;
		bool		column_left;
		Const	   *con;

		if (list_length(op->args) != 2 || op->opresulttype != BOOLOID)
			return NULL;
		left = (Node *) linitial(op->args);
		right = (Node *) lsecond(op->args);
		if (rjs_is_column(left, var) && IsA(right, Const))
		{
			column_left = true;
			con = (Const *) right;
		}
		else if (rjs_is_column(right, var) && IsA(left, Const))
		{
			column_left = false;
			con = (Const *) left;
		}
		else
			return NULL;
		if (con->constisnull)
			return NULL;

		set_opfuncid(op);
		if (!rjs_operator_is_safe(op->opno, op->opfuncid))
			return NULL;

		test = (RjsValueTest *) palloc0(sizeof(RjsValueTest));
		test->kind = RJS_TEST_OP;
		fmgr_info(op->opfuncid, &test->proc);
		test->collation = op->inputcollid;
		test->column_left = column_left;
		test->constvalue = con->constvalue;
		return test;
	}

	if (IsA(clause, ScalarArrayOpExpr))
	{
		ScalarArrayOpExpr *saop = (ScalarArrayOpExpr *) clause;
		Node	   *arrnode;
		Const	   *con;
		ArrayType  *arr;
		int16		elmlen;
		bool		elmbyval;
		char		elmalign;

		if (list_length(saop->args) != 2 ||
			!rjs_is_column((Node *) linitial(saop->args), var))
			return NULL;
		arrnode = (Node *) lsecond(saop->args);
		if (!IsA(arrnode, Const) || ((Const *) arrnode)->constisnull)
			return NULL;
		con = (Const *) arrnode;

		set_sa_opfuncid(saop);
		if (!rjs_operator_is_safe(saop->opno, saop->opfuncid))
			return NULL;

		arr = DatumGetArrayTypeP(con->constvalue);
		get_typlenbyvalalign(ARR_ELEMTYPE(arr), &elmlen, &elmbyval, &elmalign);

		test = (RjsValueTest *) palloc0(sizeof(RjsValueTest));
		test->kind = RJS_TEST_ARRAY;
		fmgr_info(saop->opfuncid, &test->proc);
		test->collation = saop->inputcollid;
		test->use_or = saop->useOr;
		deconstruct_array(arr, ARR_ELEMTYPE(arr), elmlen, elmbyval, elmalign,
						  &test->elems, &test->elemnulls, &test->nelems);
		return test;
	}

	if (IsA(clause, NullTest))
	{
		NullTest   *nt = (NullTest *) clause;

		if (nt->argisrow || !rjs_is_column((Node *) nt->arg, var))
			return NULL;

		test = (RjsValueTest *) palloc0(sizeof(RjsValueTest));
		test->kind = RJS_TEST_NULL;
		test->is_not_null = (nt->nulltesttype == IS_NOT_NULL);
		return test;
	}

	return NULL;
}

/* Does a (non-null) value of the column pass the test? */
static bool
rjs_value_passes(RjsValueTest *test, Datum value)
{
	switch (test->kind)
	{
		case RJS_TEST_OP:
			return test->column_left ?
				rjs_call_test(test, value, test->constvalue) :
				rjs_call_test(test, test->constvalue, value);

		case RJS_TEST_ARRAY:
			{
				bool		sawnull = false;

				for (int i = 0; i < test->nelems; i++)
				{
					bool		match;

					if (test->elemnulls[i])
					{
						sawnull = true;
						continue;
					}
					match = rjs_call_test(test, value, test->elems[i]);
					if (test->use_or && match)
						return true;
					if (!test->use_or && !match)
						return false;
				}
				/* ANY without a match is false or NULL; ALL is NULL if a null was seen */
				return test->use_or ? false : !sawnull;
			}

		case RJS_TEST_NULL:
			return test->is_not_null;
	}
	return true;				/* keep compiler quiet */
}

/* Free a list of RjsValueTest made by rjs_make_value_test */
static void
rjs_free_value_tests(List *tests)
{
	ListCell   *lc;

	foreach(lc, tests)
	{
		RjsValueTest *test = (RjsValueTest *) lfirst(lc);

		if (test->elems)
			pfree(test->elems);
		if (test->elemnulls)
			pfree(test->elemnulls);
	}
	list_free_deep(tests);
}

/*
 * Apply the restriction clauses of the MCV side to its MCV values.
 *
 * Returns in 'outvalues' and 'outfreqs' up to 'limit' MCV values, most
 * frequent first, that pass the simple clauses on the join column (see
 * rjs_make_value_test), and in *nexcluded the number of values seen to fail
 * them.  Fills 'filter'.  Clauses of any other form are ignored here: the
 * planner treats them as independent of the join column, and so do we.
 * If 'keep_tests' is given, the tests are returned there instead of freed.
 */
static int
rjs_apply_filter(PlannerInfo *root, RelOptInfo *relM, Var *varM,
				 AttStatsSlot *sslot, int limit,
				 Datum *outvalues, float4 *outfreqs, int *nexcluded,
				 RjsFilter *filter, List **keep_tests)
{
	List	   *tests = NIL;
	ListCell   *lc;
	int			nout = 0;
	int			ntest;
	int			i;

	filter->have_same = false;
	filter->same_sel = 1.0;
	filter->mass_excluded = 0.0;
	*nexcluded = 0;

	foreach(lc, relM->baserestrictinfo)
	{
		RestrictInfo *rinfo = lfirst_node(RestrictInfo, lc);
		RjsValueTest *test;

		if (rinfo->pseudoconstant)
			continue;
		test = rjs_make_value_test((Node *) rinfo->clause, varM);
		if (test == NULL)
			continue;

		tests = lappend(tests, test);
		filter->same_sel *= clause_selectivity(root, (Node *) rinfo, 0,
											   JOIN_INNER, NULL);
		filter->have_same = true;
	}

	ntest = tests == NIL ? Min(sslot->nvalues, limit) :
		Min(sslot->nvalues, limit * RJS_FILTER_FACTOR);

	for (i = 0; i < ntest && nout < limit; i++)
	{
		bool		pass = true;

		foreach(lc, tests)
		{
			if (!rjs_value_passes((RjsValueTest *) lfirst(lc),
								  sslot->values[i]))
			{
				pass = false;
				break;
			}
		}

		if (pass)
		{
			outvalues[nout] = sslot->values[i];
			outfreqs[nout] = sslot->numbers[i];
			nout++;
		}
		else
		{
			(*nexcluded)++;
			filter->mass_excluded += sslot->numbers[i];
		}
	}

	if (keep_tests != NULL)
		*keep_tests = tests;
	else
		rjs_free_value_tests(tests);

	return nout;
}

/*
 * Turn the probe result into a join selectivity.
 *
 * M is the side with the MCV list, P the probed side.  P has no MCV list,
 * so without counts each of its ndP distinct values is taken to hold
 * (1 - nullP) / ndP of its rows (see below for counts).  The selectivity is
 * the sum over values of freqM(v) * freqP(v).
 * Let F be the fraction of M's rows that have a partner in P:
 *
 *	 - probed values that were found contribute their exact frequency in M;
 *	 - probed values that were not found contribute nothing;
 *	 - the rest of M (MCV values not probed and everything outside the MCV
 *	   list) has total frequency 'rest' spread over ndM - nprobed values, of
 *	   which a fraction 'match' is assumed to have a partner in P.
 *
 * With no information, 'match' is what eqjoinsel() assumes: the smaller set
 * of remaining values is contained in the larger one.  In 'extrapolate'
 * mode, and if enough values were probed, it is further limited by the hit
 * ratio of the probes, with one pseudo-hit added.
 *
 * The statistics of M are as old as its last ANALYZE, while the probes see
 * the table as it is now.  So even if the MCV list covers the whole column
 * and nothing was found, we do not conclude that the join is empty: F is
 * never taken to be less than the frequency of the rarest value of the list
 * (capped at RJS_MAX_FLOOR) times the containment 'match', as if one such
 * value had appeared since and had a partner as likely as any other
 * remaining value.
 *
 * Conditions of M on the join column have already been applied to the MCV
 * values by the caller: 'avail' is the fraction of M that passes them (or
 * 1 - nullM if there are none).  The caller then divides by their
 * selectivity through 'divisor', because the planner applies those
 * conditions to M's row count itself.
 *
 * Conditions of M on other columns are taken to be independent of the
 * join column, as the planner takes them.  If they in fact remove the rows
 * whose values were not found, the missing mass is subtracted twice.
 *
 * Leading index columns bound by constants restrict the probes to a part
 * of P with ndP_const distinct values; the selectivity is then relative to
 * the rows of that part, which is what the planner needs, since it applies
 * the constant conditions to P itself.  A value of M that exists somewhere
 * in P is in that part with probability ndP_const / ndP.
 *
 * Leading index columns bound by enumerated values come from join clauses
 * that the planner estimates separately and multiplies with ours.  For a
 * composite reference the join column determines the enumerated columns,
 * so those clauses filter nothing that ours has not already counted: their
 * selectivity is part of 'divisor' too.  'ndP_enum' is the number
 * of distinct values in the part of P that has the enumerated values; the
 * remaining values of M can only be among those.
 *
 * F is the share of M's rows that have a partner.  How many rows of P each
 * of them finds is taken as P's average, (1 - nullP) / ndP_const of the
 * part, unless the probes counted the rows behind the found values.  Then:
 *
 *	 - a counted value brings its own count (one that hit the limit, at
 *	   least the average);
 *	 - the mean count, pulled towards the average by RJS_COUNT_PRIOR
 *	   values, stands for found values left uncounted by the budget and for
 *	   M's MCV values that were not looked up;
 *	 - M's values outside its MCV list bring what P's rows and values leave
 *	   once the found values are taken out.
 *
 * 'rowsP_const' is the number of rows in the part of P the lookups see, to
 * turn counts into fractions of it.
 *
 * With 'cap_to_m', F is not taken to exceed the planner's estimate of M:
 * no more rows of M can find a partner than there are.
 *
 * With zero probes and no bound columns this is exactly eqjoinsel's
 * 1 / max(ndM, ndP) formula.
 */
static Selectivity
rjs_compute_selectivity(const RjsProbe *probe, double minfreq,
						double ndM, double avail,
						double ndP, double ndP_const, double ndP_enum,
						double nullP, double rowsP_const,
						Selectivity divisor, bool cap_to_m,
						double *tail_share)
{
	double		rest;
	double		ndM_rest;
	double		ndP_rest;
	double		match;
	double		match_containment;
	double		F;
	double		mult;
	double		Fd;
	Selectivity selec;

	ndM = Max(ndM, 1.0);
	ndP = Max(ndP, 1.0);
	ndP_const = Min(Max(ndP_const, 1.0), ndP);
	ndP_enum = Min(Max(ndP_enum, 1.0), ndP_const);

	rest = Max(avail - probe->mass_probed, 0.0);
	ndM_rest = Max(ndM - probe->nprobed - probe->nexcluded, 1.0);
	/*
	 * Compare in whole-P terms: the subset fraction ndP_const / ndP is
	 * applied once, below.  The enumerated values still bound what the
	 * remaining values of M can find.
	 */
	ndP_rest = Max(ndP_enum * (ndP / ndP_const) - probe->nfound, 0.0);

	if (ndM_rest <= ndP_rest)
		match = 1.0;
	else
		match = ndP_rest / ndM_rest;
	match *= ndP_const / ndP;
	match_containment = match;

	if (rjs_tail == RJS_TAIL_EXTRAPOLATE &&
		probe->nprobed >= RJS_MIN_EXTRAPOLATE_PROBES)
	{
		double		hit = (probe->nfound + 1.0) / (probe->nprobed + 1.0);

		match = Min(match, hit);
	}

	F = probe->mass_found + rest * match;

	if (probe->nprobed > 0)
		F = Max(F, Min(minfreq, RJS_MAX_FLOOR) * match_containment);
	F = Min(F, Max(avail, 0.0));

	/* How much of F rests on values that were not looked up */
	if (tail_share)
		*tail_share = F > 0.0 ? Max(F - probe->mass_found, 0.0) / F : 0.0;

	/* Rows of P per partner, as a fraction of the part the lookups see */
	mult = (1.0 - nullP) / ndP_const;

	if (probe->counted && F > 0.0)
	{
		double		rows = Max(rowsP_const, 1.0);
		double		avgrows = mult * rows;
		double		found_rows;
		double		sum_rows;
		double		mean;
		double		share_mcv;
		double		remrows;
		double		tail = Max(F - probe->mass_found, 0.0);

		/*
		 * A value whose count hit the limit has at least that many rows.
		 * Without a better guess it gets the average if that is more.
		 */
		found_rows = probe->count_weighted - probe->capped_weighted +
			Max(probe->capped_weighted, probe->capped_mass * avgrows);
		sum_rows = probe->count_sum - probe->capped_sum +
			Max(probe->capped_sum, probe->ncapped * avgrows);

		/*
		 * The mean count, pulled towards P's average by RJS_COUNT_PRIOR
		 * values with that count.  It stands for the found values that the
		 * budget left uncounted, and for the values of M's MCV list that
		 * were not looked up: they come from the same population as the
		 * counted ones, and the keys a query brings along are seldom an
		 * average sample of P.
		 */
		mean = (sum_rows + RJS_COUNT_PRIOR * avgrows) /
			(probe->ncounted + RJS_COUNT_PRIOR);
		found_rows += (probe->mass_found - probe->mass_counted) * mean;
		sum_rows += (probe->nfound - probe->ncounted) * mean;

		/*
		 * Frequencies that add up to more than F (statistics written by
		 * hand, or F capped at avail) are scaled down to it.
		 */
		if (probe->mass_found > F)
			found_rows *= F / probe->mass_found;

		/*
		 * Values of M outside its MCV list are another population.  They
		 * get what P's average leaves once the found values and their rows
		 * are taken out: the rows not counted, over the values not found.
		 * A partner has at least one row.
		 */
		remrows = Max(rows * (1.0 - nullP) - sum_rows, 0.0) /
			Max(ndP_const - probe->nfound, 1.0);
		remrows = Max(remrows, 1.0);

		/* The part of the tail that is M's MCV values not looked up */
		share_mcv = rest > 0.0 ?
			Min(Max(probe->mcv_mass - probe->mass_probed, 0.0) / rest, 1.0) :
			0.0;

		mult = (found_rows +
				tail * (share_mcv * mean + (1.0 - share_mcv) * remrows)) /
			(F * rows);
	}

	Fd = divisor > 0.0 ? F / divisor : F;
	if (cap_to_m)
		Fd = Min(Fd, 1.0);
	selec = mult * Fd;
	CLAMP_PROBABILITY(selec);

	return selec;
}

/*
 * Number of distinct values expected among a fraction 'frac' of a relation
 * with 'tuples' rows and 'nd' distinct values, each equally frequent.  The
 * same formula as in estimate_num_groups().
 */
static double
rjs_subset_ndistinct(double nd, double tuples, Selectivity frac)
{
	double		result;

	if (frac >= 1.0 || nd <= 1.0 || tuples <= 0.0)
		return nd;

	tuples = Max(tuples, nd);
	result = nd * (1.0 - pow(1.0 - frac, tuples / nd));
	return clamp_row_est(result);
}

static double
rjs_nullfrac(VariableStatData *vardata)
{
	if (!HeapTupleIsValid(vardata->statsTuple))
		return 0.0;
	return ((Form_pg_statistic) GETSTRUCT(vardata->statsTuple))->stanullfrac;
}

/*
 * Reading a small probed table instead of looking values up in its index.
 *
 * A probed relation P that has no usable index can still be measured if it
 * is small: one sequential pass over it collects every combination of its
 * join columns with the number of rows that hold it.  The MCV values of M are
 * then looked up in that set the way a hash join looks up the outer tuples in
 * its hash table: with the hash functions and the equality function of the
 * join operators.  Every MCV value is looked up, not only max_probes of them,
 * and P needs no statistics of its own: the set tells exactly which values P
 * holds and how many rows each.
 *
 * The typical case is a temporary table that an application fills with a few
 * dozen keys and joins to a large table without indexing it.  The planner
 * then has no MCV list for it (every key is unique) and falls back on
 * 1/max(nd1, nd2), which is far off when the keys are the frequent values of
 * the large table.
 *
 * The pass uses the snapshot the planner runs under, so it sees what the
 * query will see, including rows inserted earlier in the same transaction.
 * The simple conditions of the query on P (see rjs_make_value_test) are
 * applied to the rows.
 *
 * Reading a permanent table during planning has side effects that an index
 * probe has only in part: it counts as a sequential scan in the statistics
 * views, takes a predicate lock under SERIALIZABLE, and may prune pages.  So
 * only temporary tables are read unless scan_permanent is on.
 */

/* Give up reading P if it holds more distinct combinations than this */
#define RJS_SCAN_MAX_ENTRIES 100000

typedef struct RjsScanEntry
{
	struct RjsScanEntry *next;
	uint32		hash;
	bool		matched;		/* some MCV value of M equals it */
	double		count;			/* rows of P that hold the combination */
	Datum		values[FLEXIBLE_ARRAY_MEMBER];
} RjsScanEntry;

typedef struct RjsScanSet
{
	int			k;				/* number of join columns */
	AttrNumber	attnos[RJS_MAX_GROUP];	/* P's join columns */
	FmgrInfo	hashP[RJS_MAX_GROUP];	/* hash of a value of P */
	FmgrInfo	hashM[RJS_MAX_GROUP];	/* hash of a value of M */
	FmgrInfo	eq[RJS_MAX_GROUP];	/* "P value op M value" */
	Oid			colls[RJS_MAX_GROUP];
	int16		typlen[RJS_MAX_GROUP];
	bool		typbyval[RJS_MAX_GROUP];
	int			nbuckets;		/* a power of 2 */
	RjsScanEntry **buckets;
	int			nentries;		/* distinct combinations without NULLs */
	double		nrows;			/* rows that pass P's conditions */
	BlockNumber nblocks;
	List	   *applied;		/* RestrictInfos of P applied in the pass */
} RjsScanSet;

/* A simple condition of P on one of its columns */
typedef struct RjsColumnTest
{
	AttrNumber	attno;
	RjsValueTest *test;
	RestrictInfo *rinfo;
} RjsColumnTest;

/*
 * May P be read instead of probed through an index?  It must be an ordinary
 * table, a temporary one of this session unless scan_permanent is on, of at
 * most scan_max_pages pages, and there must be a snapshot to read it with.
 * Nothing is read in parallel mode, where a temporary table cannot be
 * accessed.  The size is the real one: for a table that was never vacuumed
 * or analyzed, relP->pages is the planner's guess of at least 10 pages.
 */
static bool
rjs_scan_allowed(PlannerInfo *root, RelOptInfo *relP)
{
	Relation	rel;
	bool		ok;

	if (rjs_scan_max_pages <= 0 || !ActiveSnapshotSet() ||
		IsInParallelMode() || !rjs_rel_is_probeable(root, relP))
		return false;

	/* The planner already holds a lock on the relation */
	rel = table_open(planner_rt_fetch(relP->relid, root)->relid, NoLock);
	if (rel->rd_rel->relpersistence == RELPERSISTENCE_TEMP)
		ok = !RELATION_IS_OTHER_TEMP(rel);
	else
		ok = rjs_scan_permanent;
	ok = ok &&
		RelationGetNumberOfBlocks(rel) <= (BlockNumber) rjs_scan_max_pages;
	table_close(rel, NoLock);

	return ok;
}

/*
 * Set up the functions to hash and compare the values.  'opsP' are the join
 * operators in "P column op M value" form.  Only operators that can drive a
 * hash join for these types qualify (op_hashjoinable() also checks the
 * element types of arrays and records), and only with immutable functions:
 * we call them on values the query may never compare.  The equality function
 * must be strict; FunctionCall2Coll() raises an error if it still returns
 * NULL for two non-null values.
 */
static bool
rjs_scan_prepare(RjsScanSet *set, Var **varsP, Oid *opsP, Oid *colls, int k)
{
	memset(set, 0, sizeof(RjsScanSet));
	set->k = k;

	for (int i = 0; i < k; i++)
	{
		RegProcedure hashP;
		RegProcedure hashM;
		RegProcedure eqproc = get_opcode(opsP[i]);

		if (!op_hashjoinable(opsP[i], varsP[i]->vartype) ||
			!get_op_hash_functions(opsP[i], &hashP, &hashM) ||
			!OidIsValid(hashP) || !OidIsValid(hashM) ||
			!OidIsValid(eqproc) ||
			!func_strict(eqproc) ||
			func_volatile(eqproc) != PROVOLATILE_IMMUTABLE ||
			func_volatile(hashP) != PROVOLATILE_IMMUTABLE ||
			func_volatile(hashM) != PROVOLATILE_IMMUTABLE)
			return false;

		fmgr_info(hashP, &set->hashP[i]);
		fmgr_info(hashM, &set->hashM[i]);
		fmgr_info(eqproc, &set->eq[i]);
		set->colls[i] = colls[i];
		set->attnos[i] = varsP[i]->varattno;
		get_typlenbyval(varsP[i]->vartype, &set->typlen[i], &set->typbyval[i]);
	}
	return true;
}

static uint32
rjs_scan_hash(RjsScanSet *set, FmgrInfo *hashfns, Datum *values)
{
	uint32		h = 0;

	for (int i = 0; i < set->k; i++)
	{
		uint32		hi = DatumGetUInt32(FunctionCall1Coll(&hashfns[i],
														  set->colls[i],
														  values[i]));

		h = (i == 0) ? hi : hash_combine(h, hi);
	}
	return h;
}

/* The entry holding exactly these bytes of P values, if any */
static RjsScanEntry *
rjs_scan_find_p(RjsScanSet *set, uint32 h, Datum *values)
{
	for (RjsScanEntry *e = set->buckets[h & (set->nbuckets - 1)]; e != NULL;
		 e = e->next)
	{
		bool		same = (e->hash == h);

		for (int i = 0; i < set->k && same; i++)
			same = datumIsEqual(e->values[i], values[i],
								set->typbyval[i], set->typlen[i]);
		if (same)
			return e;
	}
	return NULL;
}

/*
 * Rows of P equal to a combination of M values under the join operators.
 * Values that are equal but stored differently (1.0 and 1.00, -0 and +0) are
 * separate entries, so every entry of the chain is tested; the ones that
 * match are marked.  Returns -1 if none matches.
 */
static double
rjs_scan_match_m(RjsScanSet *set, uint32 h, Datum *values, int *nnew)
{
	double		count = -1.0;

	for (RjsScanEntry *e = set->buckets[h & (set->nbuckets - 1)]; e != NULL;
		 e = e->next)
	{
		bool		same = (e->hash == h);

		for (int i = 0; i < set->k && same; i++)
			same = DatumGetBool(FunctionCall2Coll(&set->eq[i], set->colls[i],
												  e->values[i], values[i]));
		if (same)
		{
			count = Max(count, 0.0) + e->count;
			if (!e->matched)
				(*nnew)++;
			e->matched = true;
		}
	}
	return count;
}

static void
rjs_scan_grow(RjsScanSet *set)
{
	int			newsize = set->nbuckets * 2;
	RjsScanEntry **newb = (RjsScanEntry **) palloc0(sizeof(RjsScanEntry *) * newsize);

	for (int b = 0; b < set->nbuckets; b++)
	{
		RjsScanEntry *e = set->buckets[b];

		while (e != NULL)
		{
			RjsScanEntry *next = e->next;

			e->next = newb[e->hash & (newsize - 1)];
			newb[e->hash & (newsize - 1)] = e;
			e = next;
		}
	}
	pfree(set->buckets);
	set->buckets = newb;
	set->nbuckets = newsize;
}

/*
 * The simple conditions of the query on single columns of P.  A condition on
 * a column the user may not read is skipped, as if it were not simple: it is
 * then taken to be independent of the join columns.
 */
static List *
rjs_scan_tests(PlannerInfo *root, RelOptInfo *relP)
{
	List	   *result = NIL;
	ListCell   *lc;

	foreach(lc, relP->baserestrictinfo)
	{
		RestrictInfo *rinfo = lfirst_node(RestrictInfo, lc);
		List	   *vars;
		Var		   *var;
		RjsValueTest *test;
		RjsColumnTest *ctest;

		if (rinfo->pseudoconstant)
			continue;
		vars = pull_var_clause((Node *) rinfo->clause,
							   PVC_RECURSE_AGGREGATES |
							   PVC_RECURSE_WINDOWFUNCS |
							   PVC_RECURSE_PLACEHOLDERS);
		if (vars == NIL)
			continue;
		var = linitial_node(Var, vars);
		list_free(vars);
		if (var->varno != relP->relid || var->varlevelsup != 0 ||
			var->varattno <= 0)
			continue;

		/* NULL unless the clause is a simple condition on this column alone */
		test = rjs_make_value_test((Node *) rinfo->clause, var);
		if (test == NULL ||
			!rjs_column_selectable(root, relP->relid, var->varattno))
			continue;

		ctest = (RjsColumnTest *) palloc(sizeof(RjsColumnTest));
		ctest->attno = var->varattno;
		ctest->test = test;
		ctest->rinfo = rinfo;
		result = lappend(result, ctest);
	}
	return result;
}

/*
 * Read P and collect its combinations of join column values.  Runs in the
 * caller's memory context, which should be a temporary one; every row is
 * processed in a context of its own that is reset after it.  Returns false,
 * with a reason, if P turns out not to be worth reading.
 */
static bool
rjs_scan_build(PlannerInfo *root, RelOptInfo *relP, RjsScanSet *set,
			   const char **reason)
{
	List	   *tests = rjs_scan_tests(root, relP);
	MemoryContext setcxt = CurrentMemoryContext;
	MemoryContext rowcxt;
	Relation	rel;
	TableScanDesc scan;
	TupleTableSlot *slot;
	ListCell   *lc;
	Datum		values[RJS_MAX_GROUP];
	bool		ok = true;

	foreach(lc, tests)
		set->applied = lappend(set->applied, ((RjsColumnTest *) lfirst(lc))->rinfo);

	set->nbuckets = 64;
	set->buckets = (RjsScanEntry **) palloc0(sizeof(RjsScanEntry *) * set->nbuckets);
	rowcxt = AllocSetContextCreate(setcxt, "pg_refjoinsel scan row",
								   ALLOCSET_SMALL_SIZES);

	rel = table_open(planner_rt_fetch(relP->relid, root)->relid, NoLock);
	set->nblocks = RelationGetNumberOfBlocks(rel);
	slot = table_slot_create(rel, NULL);
	/* No buffer ring and no synchronized scan: P is small */
	scan = table_beginscan_strat(rel, GetActiveSnapshot(), 0, NULL,
								 false, false);

	while (ok && table_scan_getnextslot(scan, ForwardScanDirection, slot))
	{
		bool		pass = true;
		bool		hasnull = false;
		uint32		h;
		RjsScanEntry *e;

		CHECK_FOR_INTERRUPTS();
		MemoryContextReset(rowcxt);
		MemoryContextSwitchTo(rowcxt);

		foreach(lc, tests)
		{
			RjsColumnTest *ctest = (RjsColumnTest *) lfirst(lc);
			bool		isnull;
			Datum		v = slot_getattr(slot, ctest->attno, &isnull);

			if (isnull ? !(ctest->test->kind == RJS_TEST_NULL &&
						   !ctest->test->is_not_null) :
				!rjs_value_passes(ctest->test, v))
			{
				pass = false;
				break;
			}
		}
		if (pass)
			set->nrows += 1.0;

		for (int i = 0; i < set->k && pass && !hasnull; i++)
			values[i] = slot_getattr(slot, set->attnos[i], &hasnull);

		if (pass && !hasnull)
		{
			/*
			 * Plain or short-header inline values are hashed and compared
			 * as they are; the copy is made only for a new entry.
			 */
			for (int i = 0; i < set->k; i++)
			{
				if (set->typlen[i] != -1)
					continue;
				if (VARATT_IS_EXTERNAL(DatumGetPointer(values[i])) ||
					VARATT_IS_COMPRESSED(DatumGetPointer(values[i])))
				{
					/*
					 * Keys stored out of line or compressed are big: not
					 * worth fetching or decompressing while planning.
					 */
					*reason = "the table read instead of an index has keys stored out of line or compressed";
					ok = false;
					break;
				}
			}
		}

		if (!ok || !pass || hasnull)
		{
			MemoryContextSwitchTo(setcxt);
			continue;
		}

		/* Whatever the hash and equality functions allocate goes with the row */
		h = rjs_scan_hash(set, set->hashP, values);
		e = rjs_scan_find_p(set, h, values);
		MemoryContextSwitchTo(setcxt);
		if (e == NULL)
		{
			if (set->nentries >= RJS_SCAN_MAX_ENTRIES)
			{
				*reason = "the table read instead of an index has too many distinct keys";
				ok = false;
				break;
			}
			e = (RjsScanEntry *) palloc(offsetof(RjsScanEntry, values) +
										sizeof(Datum) * set->k);
			e->hash = h;
			e->matched = false;
			e->count = 0.0;
			for (int i = 0; i < set->k; i++)
				e->values[i] = datumCopy(values[i], set->typbyval[i],
										 set->typlen[i]);
			e->next = set->buckets[h & (set->nbuckets - 1)];
			set->buckets[h & (set->nbuckets - 1)] = e;
			if (++set->nentries > set->nbuckets * 2)
				rjs_scan_grow(set);
		}
		e->count += 1.0;
	}

	MemoryContextSwitchTo(setcxt);
	table_endscan(scan);
	ExecDropSingleTupleTableSlot(slot);
	table_close(rel, NoLock);
	MemoryContextDelete(rowcxt);

	return ok;
}

/* What the pass over P found, for the trace */
typedef struct RjsScanResult
{
	double		nrows;			/* rows of P that pass its conditions */
	int			nentries;		/* their distinct combinations */
	BlockNumber nblocks;
	int			nlooked;		/* MCV values looked up */
	int			nfound;			/* ... found in P */
	int			ntail;			/* combinations of P not in the MCV list */
} RjsScanResult;

/*
 * Selectivity of the join from a pass over P.
 *
 * 'mvalues' holds 'nm' MCV values of M (k datums each) that pass M's
 * conditions, with their frequencies 'mfreqs'.  The number of join rows per
 * row of M is the sum over the combinations v of P of
 *
 *	   freqM(v) * count_P(v)
 *
 * where freqM(v) is v's MCV frequency if the list has v, and otherwise
 * 'ftail', the frequency the caller works out for a value outside the list.
 * A combination of P that fails a condition of M on a join column
 * ('mtests[i]', RjsValueTest per column) cannot reach the join; the caller
 * passes NIL for a column whose type differs between the sides, since the
 * tests take M's type, and then folds those conditions into 'ftail'.  At most
 * 'ndtail' combinations of P can match values outside the list; if P has
 * more, their rows count in proportion.
 *
 * The planner multiplies the selectivity by its own estimate of P's rows,
 * which for a table that was never analyzed is a guess from its size on disk.
 * So the sum is divided by that estimate (the planner's tuples times its
 * selectivity of the conditions applied in the pass), not by the rows read:
 * the join size then comes out right whatever the planner thinks of P.  Other
 * conditions of P are taken to be independent of the join columns, as the
 * planner takes them; they are in both its estimate and the join size.
 *
 * 'divisor' cancels the conditions of M on the join columns, which the
 * planner applies to M's row count itself.
 *
 * If the MCV values are distinct under the operators ('mdistinct'), the
 * lookups stop once every combination of P has been found: the remaining
 * values cannot match anything.  That is the usual case of a small table
 * holding frequent keys of a large one.
 */
static bool
rjs_scan_selectivity(PlannerInfo *root, RelOptInfo *relP, Var **varsP,
					 Oid *opsP, Oid *colls, int k,
					 Datum *mvalues, float4 *mfreqs, int nm, bool mdistinct,
					 List **mtests, double ftail, double ndtail,
					 Selectivity divisor,
					 Selectivity *selec, RjsScanResult *res,
					 const char **reason)
{
	RjsScanSet	set;
	MemoryContext tmpcxt;
	MemoryContext oldcxt;
	double		matched = 0.0;
	double		tailrows = 0.0;
	double		rowsP;
	bool		ok = false;

	memset(res, 0, sizeof(RjsScanResult));

	tmpcxt = AllocSetContextCreate(CurrentMemoryContext,
								   "pg_refjoinsel scan",
								   ALLOCSET_DEFAULT_SIZES);
	oldcxt = MemoryContextSwitchTo(tmpcxt);

	if (!rjs_scan_prepare(&set, varsP, opsP, colls, k))
	{
		*reason = "no usable index, and the operator cannot hash";
		goto done;
	}

	if (!rjs_scan_build(root, relP, &set, reason))
		goto done;
	res->nrows = set.nrows;
	res->nentries = set.nentries;
	res->nblocks = set.nblocks;
	if (set.nrows <= 0.0)
	{
		/* Nothing to measure; the table may be filled before execution */
		*reason = "the table read instead of an index has no qualifying rows";
		goto done;
	}

	for (int j = 0, nentries_matched = 0;
		 j < nm && !(mdistinct && nentries_matched >= set.nentries); j++)
	{
		double		count;

		CHECK_FOR_INTERRUPTS();
		res->nlooked++;
		count = rjs_scan_match_m(&set,
								 rjs_scan_hash(&set, set.hashM, &mvalues[j * k]),
								 &mvalues[j * k], &nentries_matched);
		if (count < 0.0)
			continue;
		res->nfound++;
		matched += mfreqs[j] * count;
	}

	for (int b = 0; b < set.nbuckets; b++)
	{
		for (RjsScanEntry *e = set.buckets[b]; e != NULL; e = e->next)
		{
			bool		pass = true;

			if (e->matched)
				continue;
			for (int i = 0; i < k && pass; i++)
			{
				ListCell   *lc;

				foreach(lc, mtests[i])
				{
					if (!rjs_value_passes((RjsValueTest *) lfirst(lc),
										  e->values[i]))
					{
						pass = false;
						break;
					}
				}
			}
			if (!pass)
				continue;
			res->ntail++;
			tailrows += e->count;
		}
	}

	ndtail = Max(ndtail, 1.0);
	if (res->ntail > ndtail)
		tailrows *= ndtail / res->ntail;

	/*
	 * Relative to the rows of P read that pass the conditions applied.  The
	 * planner multiplies with its own estimate of them; dividing by that
	 * estimate instead would correct it for this clause, but once more for
	 * every other clause of P, so the error is left as the core leaves it.
	 */
	rowsP = set.nrows;

	*selec = (matched + Max(ftail, 0.0) * tailrows) / rowsP;
	if (divisor > 0.0)
		*selec /= divisor;
	CLAMP_PROBABILITY(*selec);

	elog(DEBUG1, "pg_refjoinsel: scan inputs: rows %g (read %g) combinations %d looked %d found %d tail %d matched %g tailrows %g ftail %g ndtail %g divisor %g selec %g",
		 set.nrows, rowsP, set.nentries, res->nlooked, res->nfound, res->ntail,
		 matched, tailrows, ftail, ndtail, divisor, *selec);
	ok = true;

done:
	MemoryContextSwitchTo(oldcxt);
	MemoryContextDelete(tmpcxt);
	return ok;
}

/* What reading M and probing its values found, for the log */
typedef struct RjsReadResult
{
	double		nrows;			/* rows of M that pass its conditions */
	int			nentries;		/* their distinct combinations */
	BlockNumber nblocks;
	RjsProbe	probe;			/* the lookups, all strata together */
	int			nknown;			/* combinations found in P's MCV list */
	double		tail_share;		/* share of M not probed, extrapolated */
} RjsReadResult;

/*
 * Estimate a join from the actual values of a small M instead of its MCV
 * list: read M (see rjs_scan_build, which applies M's simple conditions),
 * take its distinct combinations of join values with their numbers of rows,
 * and look up at most max_probes of them, chosen at random if there are
 * more, in the index of P described by 'plan', counting the rows behind
 * each (see rjs_probe_index).
 *
 *	 J = sum(freqM(v) * count_P(v)) over the looked-up v, divided by their
 *		 share of M's rows when only a sample was looked up
 *
 * is the number of rows of P's part (fixed by the constants of the index
 * plan) per row of M.  The planner multiplies the selectivity with its own
 * estimates of the rows of M and P, so
 *
 *	 selec = J * rows_read / est(M's rows under the conditions applied)
 *			 / (tuplesP * const_sel) / enum_join_sel
 *
 * which also corrects the planner's guess for a never-analyzed M.  M's other
 * conditions are taken to be independent of the join, as the planner takes
 * them.  'opsM' compare two values of M: the join operators, which must take
 * the same type on both sides.  'avgrows' is P's average number of rows per
 * value in the part, or 0 if unknown; it only gives way to a count cut by
 * count_limit and pulls the mean of the counts that stand for the found
 * values the budget left uncounted.
 */
/*
 * P's most frequent combinations of the columns 'varsP', as k values each
 * in that order, with their frequencies: the per-column MCV list for one
 * column, the extended MCV statistics of P with the fewest columns that
 * cover them for more (items with a NULL in one of the columns are left
 * out; items that differ only in other columns are kept apart, and their
 * frequencies add up wherever they are matched).  Returns the number of
 * combinations; 0 if there is no such list.
 */
static int
rjs_p_mcv_items(PlannerInfo *root, RelOptInfo *relP, Var **varsP, int k,
				Datum **values, float4 **freqs)
{
	int			n = 0;

	*values = NULL;
	*freqs = NULL;

	if (k == 1)
	{
		VariableStatData vardata;
		AttStatsSlot sslot;

		examine_variable(root, (Node *) varsP[0], 0, &vardata);
		if (HeapTupleIsValid(vardata.statsTuple) &&
			get_attstatsslot(&sslot, vardata.statsTuple, STATISTIC_KIND_MCV,
							 InvalidOid,
							 ATTSTATSSLOT_VALUES | ATTSTATSSLOT_NUMBERS))
		{
			int16		typlen;
			bool		typbyval;

			get_typlenbyval(sslot.valuetype, &typlen, &typbyval);
			*values = (Datum *) palloc(sizeof(Datum) * Max(sslot.nvalues, 1));
			*freqs = (float4 *) palloc(sizeof(float4) * Max(sslot.nvalues, 1));
			for (int i = 0; i < sslot.nvalues && i < sslot.nnumbers; i++)
			{
				(*values)[n] = datumCopy(sslot.values[i], typbyval, typlen);
				(*freqs)[n] = sslot.numbers[i];
				n++;
			}
			free_attstatsslot(&sslot);
		}
		ReleaseVariableStats(vardata);
	}
	else
	{
		StatisticExtInfo *stat = NULL;
		ListCell   *lc;
		MCVList    *mcv;
		int			dimP[RJS_MAX_GROUP];
		int			attno = -1;
		int			ndims = 0;

		foreach(lc, relP->statlist)
		{
			StatisticExtInfo *info = (StatisticExtInfo *) lfirst(lc);
			bool		covers = true;

			if (info->kind != STATS_EXT_MCV || info->inherit)
				continue;
			for (int i = 0; i < k && covers; i++)
				covers = bms_is_member(varsP[i]->varattno, info->keys);
			if (!covers)
				continue;
			if (stat != NULL &&
				bms_num_members(info->keys) >= bms_num_members(stat->keys))
				continue;
			stat = info;
		}
		if (stat == NULL)
			return 0;
		while ((attno = bms_next_member(stat->keys, attno)) >= 0)
		{
			for (int i = 0; i < k; i++)
				if (varsP[i]->varattno == attno)
					dimP[i] = ndims;
			ndims++;
		}
		mcv = statext_mcv_load(stat->statOid, false);
		if (mcv == NULL || mcv->nitems == 0)
			return 0;
		*values = (Datum *) palloc(sizeof(Datum) * mcv->nitems * k);
		*freqs = (float4 *) palloc(sizeof(float4) * mcv->nitems);
		for (int it = 0; it < mcv->nitems; it++)
		{
			MCVItem    *item = &mcv->items[it];
			bool		hasnull = false;

			for (int i = 0; i < k; i++)
				hasnull |= item->isnull[dimP[i]];
			if (hasnull)
				continue;
			for (int i = 0; i < k; i++)
				(*values)[n * k + i] = item->values[dimP[i]];
			(*freqs)[n] = item->frequency;
			n++;
		}
	}
	return n;
}

/*
 * Look 'n' values (combinations of k values) of M up in P's index, except
 * the ones P's MCV list holds: their rows in the part of P the lookups see
 * are P's frequency times 'rowsPc', taking the constant conditions to be
 * independent of them, as the planner does.  Those are the heaviest values
 * of P, which a count stopped at count_limit would only bound from below.
 * 'opsP' compare a value of P with a value of M.
 */
static void
rjs_probe_with_pmcv(PlannerInfo *root, Oid heapoidP, RjsIndexPlan *plan,
					Datum *values, float4 *freqs, int n, int k,
					Oid *opsP, Oid *colls,
					Datum *pvals, float4 *pfreqs, int pn, double rowsPc,
					RjsProbe *probe)
{
	FmgrInfo	eq[RJS_MAX_GROUP];
	Datum	   *lvalues;
	float4	   *lfreqs;
	int			nleft = 0;
	RjsProbe	looked;

	if (pn <= 0)
	{
		rjs_probe_index(root, heapoidP, plan, values, freqs, n, NULL, probe);
		return;
	}

	memset(probe, 0, sizeof(RjsProbe));
	for (int d = 0; d < k; d++)
		fmgr_info(get_opcode(opsP[d]), &eq[d]);
	lvalues = (Datum *) palloc(sizeof(Datum) * n * k);
	lfreqs = (float4 *) palloc(sizeof(float4) * n);

	for (int i = 0; i < n; i++)
	{
		double		pfreq = 0.0;

		CHECK_FOR_INTERRUPTS();
		for (int j = 0; j < pn; j++)
		{
			bool		same = true;

			for (int d = 0; d < k && same; d++)
				same = DatumGetBool(FunctionCall2Coll(&eq[d], colls[d],
													  pvals[j * k + d],
													  values[i * k + d]));
			if (same)
				pfreq += pfreqs[j];
		}
		if (pfreq > 0.0)
			rjs_probe_add(probe, freqs[i], true, true, pfreq * rowsPc, false,
						  0, 0, 0);
		else
		{
			for (int d = 0; d < k; d++)
				lvalues[nleft * k + d] = values[i * k + d];
			lfreqs[nleft] = freqs[i];
			nleft++;
		}
	}

	if (nleft > 0)
	{
		rjs_probe_index(root, heapoidP, plan, lvalues, lfreqs, nleft, NULL,
						&looked);
		rjs_probe_merge(probe, &looked);
	}
	probe->count_limit = rjs_count_limit;
	pfree(lvalues);
	pfree(lfreqs);
}

static int
rjs_entry_count_cmp(const void *a, const void *b)
{
	double		ca = (*(RjsScanEntry *const *) a)->count;
	double		cb = (*(RjsScanEntry *const *) b)->count;

	return (ca < cb) - (ca > cb);	/* descending */
}

/* Rows of P per row of M from one probe, with capped and uncounted values */
static double
rjs_probe_rows(const RjsProbe *probe, double avgrows)
{
	double		found_rows;
	double		sum_rows;
	double		mean;

	found_rows = probe->count_weighted - probe->capped_weighted +
		Max(probe->capped_weighted, probe->capped_mass * avgrows);
	sum_rows = probe->count_sum - probe->capped_sum +
		Max(probe->capped_sum, probe->ncapped * avgrows);
	if (probe->ncounted > 0)
		mean = avgrows > 0.0 ?
			(sum_rows + RJS_COUNT_PRIOR * avgrows) /
			(probe->ncounted + RJS_COUNT_PRIOR) :
			sum_rows / probe->ncounted;
	else
		mean = Max(avgrows, 1.0);
	return found_rows + (probe->mass_found - probe->mass_counted) * mean;
}

static bool
rjs_readm_selectivity(PlannerInfo *root, RelOptInfo *relM, Var **varsM,
					  Oid *opsM, Oid *colls, int k,
					  RelOptInfo *relP, RjsIndexPlan *plan, double avgrows,
					  Datum *pvals, float4 *pfreqs, int pn,
					  Selectivity *selec, RjsReadResult *res,
					  const char **reason)
{
	RjsScanSet	set;
	MemoryContext tmpcxt;
	MemoryContext oldcxt;
	RjsScanEntry **entries;
	Datum	   *values;
	float4	   *freqs;
	int			n = 0;
	int			ntake = 0;
	int			nrest;
	int			nsample;
	double		total = 0.0;
	double		known = 0.0;
	double		rest_mass = 0.0;
	double		J;
	double		rowsP;
	int64		budget = (int64) rjs_count_limit * RJS_COUNT_BUDGET;
	RjsProbe	ptake;
	RjsProbe	psample;
	Oid			heapoidP = planner_rt_fetch(relP->relid, root)->relid;
	bool		ok = false;

	memset(res, 0, sizeof(RjsReadResult));
	memset(&ptake, 0, sizeof(RjsProbe));
	memset(&psample, 0, sizeof(RjsProbe));

	tmpcxt = AllocSetContextCreate(CurrentMemoryContext,
								   "pg_refjoinsel read",
								   ALLOCSET_DEFAULT_SIZES);
	oldcxt = MemoryContextSwitchTo(tmpcxt);

	if (!rjs_scan_prepare(&set, varsM, opsM, colls, k))
	{
		*reason = "the operator cannot hash the values of the table read";
		goto done;
	}
	if (!rjs_scan_build(root, relM, &set, reason))
		goto done;
	res->nrows = set.nrows;
	res->nentries = set.nentries;
	res->nblocks = set.nblocks;
	if (set.nrows <= 0.0 || set.nentries == 0)
	{
		/* Nothing to measure; the table may be filled before execution */
		*reason = "the table read has no rows with join values";
		goto done;
	}
	rowsP = Max(relP->tuples * plan->const_sel, 1.0);

	/*
	 * The values of P's MCV list need no lookup: their rows in the part of P
	 * the lookups see are P's frequency times its rows, taking the constant
	 * conditions to be independent of them.  The values of M equal to them
	 * are marked.
	 */
	for (int j = 0; j < pn; j++)
	{
		int			nnew = 0;
		double		cnt;

		CHECK_FOR_INTERRUPTS();
		cnt = rjs_scan_match_m(&set,
							   rjs_scan_hash(&set, set.hashP, &pvals[j * k]),
							   &pvals[j * k], &nnew);
		if (cnt > 0.0)
		{
			known += cnt / set.nrows * pfreqs[j] * rowsP;
			res->nknown += nnew;
		}
	}

	entries = (RjsScanEntry **) palloc(sizeof(RjsScanEntry *) * set.nentries);
	for (int b = 0; b < set.nbuckets; b++)
		for (RjsScanEntry *e = set.buckets[b]; e != NULL; e = e->next)
		{
			total += e->count;
			if (!e->matched)
				entries[n++] = e;
		}
	total /= set.nrows;			/* M's rows without a NULL in a join column */

	/*
	 * Combinations frequent enough to matter alone are all looked up (at
	 * most half of max_probes, most frequent first); a random sample of the
	 * rest, by a partial Fisher-Yates shuffle seeded by their number, so that
	 * the same contents give the same plan.
	 */
	qsort(entries, n, sizeof(RjsScanEntry *), rjs_entry_count_cmp);
	while (ntake < n && ntake < rjs_max_probes / 2 &&
		   entries[ntake]->count / set.nrows >= 1.0 / rjs_max_probes)
		ntake++;
	nrest = n - ntake;
	for (int i = ntake; i < n; i++)
		rest_mass += entries[i]->count / set.nrows;
	nsample = Min(nrest, rjs_max_probes - ntake);
	if (nsample < nrest)
	{
		pg_prng_state prng;

		pg_prng_seed(&prng, UINT64CONST(0x5DEECE66D) ^ (uint64) nrest);
		for (int i = 0; i < nsample; i++)
		{
			int			j = i + (int) pg_prng_uint64_range(&prng, 0,
														   nrest - 1 - i);
			RjsScanEntry *t = entries[ntake + i];

			entries[ntake + i] = entries[ntake + j];
			entries[ntake + j] = t;
		}
	}

	values = (Datum *) palloc(sizeof(Datum) * (ntake + nsample) * k + 1);
	freqs = (float4 *) palloc(sizeof(float4) * (ntake + nsample) + 1);
	for (int i = 0; i < ntake + nsample; i++)
	{
		for (int d = 0; d < k; d++)
			values[i * k + d] = entries[i]->values[d];
		freqs[i] = entries[i]->count / set.nrows;
	}

	if (ntake > 0)
		rjs_probe_index(root, heapoidP, plan, values, freqs, ntake, &budget,
						&ptake);
	if (nsample > 0)
		rjs_probe_index(root, heapoidP, plan, &values[ntake * k],
						&freqs[ntake], nsample, &budget, &psample);
	if (ptake.gaveup || psample.gaveup)
	{
		/* The values skipped are not random: no extrapolation from them */
		*reason = "too many dead index entries to look the values up";
		goto done;
	}

	J = known + rjs_probe_rows(&ptake, avgrows);
	if (nsample == nrest)
		J += rjs_probe_rows(&psample, avgrows);	/* all of M looked up */
	else if (psample.nfound > 0)
	{
		/* Scale the sample up to the rest of M */
		J += rjs_probe_rows(&psample, avgrows) /
			Max(psample.mass_probed, 1e-10) * rest_mass;
		res->tail_share = (rest_mass - psample.mass_probed) /
			Max(total, 1e-10);
	}
	else
	{
		/*
		 * The sample found nothing, but the rest may hold a partner: allow
		 * one for the share of M that one more looked-up combination would
		 * represent, with P's typical number of rows.
		 */
		J += rest_mass / (psample.nprobed + 2) * Max(avgrows, 1.0);
		res->tail_share = (rest_mass - psample.mass_probed) /
			Max(total, 1e-10);
	}

	res->probe = ptake;
	rjs_probe_merge(&res->probe, &psample);

	/*
	 * J is per row of M that passes the conditions applied, which is what
	 * the planner multiplies with (its estimate of them).  No correction of
	 * that estimate is folded in here: it would be applied once more for
	 * every other clause of M the planner multiplies in.
	 */
	*selec = J / rowsP;
	if (plan->enum_join_sel > 0.0)
		*selec /= plan->enum_join_sel;
	CLAMP_PROBABILITY(*selec);

	elog(DEBUG1, "pg_refjoinsel: read inputs: rows %g combinations %d known %d all-probed %d sampled %d of %d found %d+%d known_rows %g J %g rowsP %g enum_join_sel %g selec %g",
		 set.nrows, set.nentries, res->nknown, ntake, nsample, nrest,
		 ptake.nfound, psample.nfound, known, J, rowsP, plan->enum_join_sel,
		 *selec);
	ok = true;

done:
	MemoryContextSwitchTo(oldcxt);
	MemoryContextDelete(tmpcxt);
	return ok;
}

static void
rjs_trace_skip(PlannerInfo *root, Var *var1, Var *var2, const char *reason)
{
	Oid			relid1 = planner_rt_fetch(var1->varno, root)->relid;
	Oid			relid2 = planner_rt_fetch(var2->varno, root)->relid;

	ereport(NOTICE,
			(errmsg("pg_refjoinsel: %s.%s = %s.%s: not applied (%s)",
					get_rel_name(relid1),
					get_attname(relid1, var1->varattno, false),
					get_rel_name(relid2),
					get_attname(relid2, var2->varattno, false),
					reason)));
}

/*
 * Number of non-constant members of the equivalence class that holds both
 * columns, or 0 if there is none.
 */
static int
rjs_eclass_members(PlannerInfo *root, Var *var1, Var *var2)
{
	ListCell   *lc;
	Var			top1 = *var1;
	Var			top2 = *var2;

	if (!rjs_top_parent_column(root, &top1) ||
		!rjs_top_parent_column(root, &top2))
		return 0;

	foreach(lc, root->eq_classes)
	{
		EquivalenceClass *ec = (EquivalenceClass *) lfirst(lc);
		bool		have1 = false;
		bool		have2 = false;
		int			n = 0;
		ListCell   *lc2;

		if (!bms_is_member(top1.varno, ec->ec_relids) ||
			!bms_is_member(top2.varno, ec->ec_relids))
			continue;
		foreach(lc2, ec->ec_members)
		{
			EquivalenceMember *em = (EquivalenceMember *) lfirst(lc2);
			Var		   *var;

			if (em->em_is_const)
				continue;
			n++;
			var = rjs_plain_var(root, (Node *) em->em_expr);
			if (var == NULL)
				continue;
			have1 |= (var->varno == top1.varno && var->varattno == top1.varattno);
			have2 |= (var->varno == top2.varno && var->varattno == top2.varattno);
		}
		if (have1 && have2)
			return n;
	}
	return 0;
}

/*
 * Can the side 'vardataP' be probed through an index with "nodeP opnoP
 * value", or read instead?
 */
static bool
rjs_partner_reachable(PlannerInfo *root, VariableStatData *vardataP,
					  Node *nodeP, Oid opnoP, Oid collation,
					  Index partner_relid)
{
	RjsIndexPlan plan;

	if (!OidIsValid(opnoP) || !rjs_rel_is_probeable(root, vardataP->rel))
		return false;
	return rjs_choose_index(root, vardataP->rel, nodeP, opnoP, collation,
							partner_relid, &plan) ||
		(op_hashjoinable(opnoP, exprType(nodeP)) &&
		 rjs_scan_allowed(root, vardataP->rel));
}

/*
 * Frequency of the part of a column's MCV list that would be looked up: its
 * first max_probes values.
 */
static double
rjs_mcv_mass(VariableStatData *vardata)
{
	AttStatsSlot sslot;
	double		mass = 0.0;

	if (HeapTupleIsValid(vardata->statsTuple) &&
		get_attstatsslot(&sslot, vardata->statsTuple, STATISTIC_KIND_MCV,
						 InvalidOid, ATTSTATSSLOT_NUMBERS))
	{
		for (int i = 0; i < sslot.nnumbers && i < rjs_max_probes; i++)
			mass += sslot.numbers[i];
		free_attstatsslot(&sslot);
	}
	return mass;
}

/* Copy the probe figures into a log record */
static void
rjs_log_probe(RjsLogRec *r, const RjsProbe *probe)
{
	r->nprobed = probe->nprobed;
	r->nfound = probe->nfound;
	r->counted = probe->counted;
	r->meanrows = probe->counted ? probe->count_sum / probe->ncounted : 0.0;
	r->minrows = probe->count_min;
	r->maxrows = probe->count_max;
	r->ncapped = probe->ncapped;
	r->ncounted = probe->ncounted;
	r->nsampled = probe->nsampled;
	r->nlive = probe->nlive;
}

/*
 * Do the work for one pair of columns: decide whether the refinement
 * applies, probe, and compute the selectivity.
 *
 * 'node1' and 'node2' are the clause arguments, 'var1' and 'var2' the
 * columns inside them, and 'opno' is the operator in "node1 opno node2"
 * form.
 */
static bool
rjs_compute(PlannerInfo *root, Oid opno, Oid collation,
			Node *node1, Var *var1, Node *node2, Var *var2,
			Selectivity *selec)
{
	VariableStatData vardata1;
	VariableStatData vardata2;
	VariableStatData *vardataM;
	VariableStatData *vardataP;
	AttStatsSlot sslot;
	bool		have_slot = false;
	bool		have_mcv1;
	bool		have_mcv2;
	bool		applied = false;
	const char *reason = NULL;
	Var		   *varM;
	Node	   *nodeP;
	Oid			opnoP;
	RjsIndexPlan plan;
	RjsProbe	probe;
	bool		have_index;
	bool		use_scan;
	bool		isdefaultM;
	bool		isdefaultP;
	double		ndM;
	double		ndP;
	RjsFilter	filter;
	Datum	   *pvalues = NULL;
	float4	   *pfreqs = NULL;
	int			npass;
	int			nexcluded;
	double		avail;
	double		tuplesP;
	double		tail_share = 0.0;
	Selectivity divisor;

	/*
	 * Check the privileges before anything else, and before any message
	 * that depends on the data.
	 */
	if (!rjs_column_selectable(root, var1->varno, var1->varattno) ||
		!rjs_column_selectable(root, var2->varno, var2->varattno))
	{
		rjs_logrec.reason = "no privilege to read the columns";
		if (rjs_trace)
			rjs_trace_skip(root, var1, var2, rjs_logrec.reason);
		return false;
	}

	examine_variable(root, node1, 0, &vardata1);
	examine_variable(root, node2, 0, &vardata2);

	/*
	 * Two values that differ may be equal under a non-deterministic
	 * collation.  Counting hits and frequencies per value would then be
	 * wrong.
	 */
	if (OidIsValid(collation) && !get_collation_isdeterministic(collation))
	{
		reason = "non-deterministic collation";
		goto cleanup;
	}

	/*
	 * A small temporary table on either side is read, and its own values are
	 * looked up in the other side's index (see rjs_readm_selectivity): that
	 * needs no MCV list anywhere.  If neither side can be estimated this way,
	 * the MCV list of one side is probed as before.
	 */
	if (rjs_read_values && rjs_count_limit > 0 && rjs_max_probes > 0 &&
		rjs_eclass_allows(root, var1, var2) &&
		rjs_eclass_members(root, var1, var2) <= 2)
	{
		Oid			lefttype;
		Oid			righttype;

		op_input_types(opno, &lefttype, &righttype);
		for (int side = 1; side <= 2 && lefttype == righttype; side++)
		{
			VariableStatData *vdM = side == 1 ? &vardata1 : &vardata2;
			VariableStatData *vdP = side == 1 ? &vardata2 : &vardata1;
			Var		   *vM = side == 1 ? var1 : var2;
			Var		   *vP = side == 1 ? var2 : var1;
			Node	   *nP = side == 1 ? node2 : node1;
			Oid			opP = side == 1 ? get_commutator(opno) : opno;
			Oid			opsM[1] = {opno};
			RjsReadResult rres;
			double		avgrows = 0.0;
			const char *rreason = NULL;

			if (!OidIsValid(opP) ||
				!rjs_rel_is_probeable(root, vdP->rel) ||
				!rjs_scan_allowed(root, vdM->rel) ||
				!rjs_choose_index(root, vdP->rel, nP, opP, collation,
								  vdM->rel->relid, &plan))
				continue;

			ndP = get_variable_numdistinct(vdP, &isdefaultP);
			if (!isdefaultP)
			{
				double		rowsPc = vdP->rel->tuples * plan.const_sel;

				avgrows = (1.0 - rjs_nullfrac(vdP)) /
					Max(rjs_subset_ndistinct(ndP, vdP->rel->tuples,
											 plan.const_sel), 1.0) *
					rowsPc;
			}

			{
				Datum	   *pvals;
				float4	   *pfr;
				int			pn = rjs_p_mcv_items(root, vdP->rel, &vP, 1,
												 &pvals, &pfr);

				if (!rjs_readm_selectivity(root, vdM->rel, &vM, opsM,
										   &collation, 1, vdP->rel,
										   &plan, avgrows, pvals, pfr, pn,
										   selec, &rres, &rreason))
				{
					reason = rreason;
					continue;
				}
			}

			applied = true;
			rjs_logrec.have_method = true;
			rjs_logrec.readm = true;
			rjs_logrec.relM = planner_rt_fetch(vM->varno, root)->relid;
			rjs_logrec.relP = planner_rt_fetch(vP->varno, root)->relid;
			rjs_logrec.k = 1;
			rjs_logrec.attnoM[0] = vM->varattno;
			rjs_logrec.attnoP[0] = vP->varattno;
			rjs_logrec.indexoid = plan.index->indexoid;
			rjs_log_probe(&rjs_logrec, &rres.probe);
			rjs_logrec.pages = rres.nblocks;
			rjs_logrec.rows = rres.nrows;
			rjs_logrec.nentries = rres.nentries;
			rjs_logrec.tail_share = rres.tail_share;
			rjs_logrec.nknown = rres.nknown;
			if (rjs_trace)
				ereport(NOTICE,
						(errmsg("pg_refjoinsel: %s.%s read (%u pages, %.0f rows, %d values), looked up in index %s: probed %d, found %d",
								get_rel_name(rjs_logrec.relM),
								get_attname(rjs_logrec.relM, vM->varattno, false),
								rres.nblocks, rres.nrows, rres.nentries,
								get_rel_name(plan.index->indexoid),
								rres.probe.nprobed, rres.probe.nfound)));
			goto cleanup;
		}
	}

	have_mcv1 = rjs_has_mcv(&vardata1);
	have_mcv2 = rjs_has_mcv(&vardata2);
	if (!have_mcv1 && !have_mcv2)
	{
		/* eqjoinsel() has nothing to use either */
		if (reason == NULL)
			reason = "no MCV list";
		goto cleanup;
	}
	if (have_mcv1 && have_mcv2)
	{
		/*
		 * eqjoinsel() matches the two lists itself.  With counts we no
		 * longer take P to be uniform, so one list can still be probed: the
		 * one on the side whose partner can be looked up or read, and of
		 * two such the list whose looked-up part covers more of its column.
		 */
		bool		ok1;
		bool		ok2;

		if (rjs_count_limit <= 0 || !rjs_both_mcv)
		{
			reason = "MCV list on both sides";
			goto cleanup;
		}

		/*
		 * rjs_eclass_allows() lets a pair through when every other member
		 * of its equivalence class has an MCV list, because such pairs used
		 * to be left to eqjoinsel().  Estimating them here as well would
		 * refine several pairs of one class, of which the planner applies
		 * only some: keep to a class of two.
		 */
		if (rjs_eclass_members(root, var1, var2) > 2)
		{
			reason = "MCV list on both sides, in a larger equivalence class";
			goto cleanup;
		}
		ok1 = rjs_partner_reachable(root, &vardata2, node2,
									get_commutator(opno), collation,
									vardata1.rel->relid);
		ok2 = rjs_partner_reachable(root, &vardata1, node1, opno,
									collation, vardata2.rel->relid);
		if (!ok1 && !ok2)
		{
			reason = "no usable index";
			goto cleanup;
		}
		if (ok1 && ok2)
			ok1 = rjs_mcv_mass(&vardata1) >= rjs_mcv_mass(&vardata2);
		have_mcv1 = ok1;
		have_mcv2 = !ok1;
	}

	if (have_mcv1)
	{
		/* Side 2 is probed: need the operator in "column2 op value" form */
		vardataM = &vardata1;
		vardataP = &vardata2;
		varM = var1;
		nodeP = node2;
		opnoP = get_commutator(opno);
		if (!OidIsValid(opnoP))
		{
			reason = "operator has no commutator";
			goto cleanup;
		}
	}
	else
	{
		vardataM = &vardata2;
		vardataP = &vardata1;
		varM = var2;
		nodeP = node1;
		opnoP = opno;
	}

	if (!rjs_rel_is_probeable(root, vardataP->rel))
	{
		reason = "the side without MCV list is not a plain table";
		goto cleanup;
	}

	if (!rjs_eclass_allows(root, var1, var2))
	{
		reason = "equated to another column without MCV list";
		goto cleanup;
	}

	/* Default numbers of distinct values would only amplify the error */
	ndM = get_variable_numdistinct(vardataM, &isdefaultM);
	ndP = get_variable_numdistinct(vardataP, &isdefaultP);
	if (isdefaultM)
	{
		reason = "number of distinct values is unknown";
		goto cleanup;
	}

	/*
	 * Without a usable index, a small P is read instead (see
	 * rjs_scan_selectivity).  That needs no statistics of P.
	 */
	have_index = rjs_choose_index(root, vardataP->rel, nodeP, opnoP,
								  collation, vardataM->rel->relid, &plan);
	use_scan = !have_index && rjs_scan_allowed(root, vardataP->rel);
	if (isdefaultP && !use_scan)
	{
		reason = "number of distinct values is unknown";
		goto cleanup;
	}
	if (!have_index && !use_scan)
	{
		reason = "no usable index";
		goto cleanup;
	}

	have_slot = get_attstatsslot(&sslot, vardataM->statsTuple,
								 STATISTIC_KIND_MCV, InvalidOid,
								 ATTSTATSSLOT_VALUES | ATTSTATSSLOT_NUMBERS);
	if (!have_slot || sslot.nvalues <= 0 || sslot.nvalues != sslot.nnumbers)
	{
		reason = "no MCV list";
		goto cleanup;
	}

	if (use_scan)
	{
		/* Every MCV value is looked up: there is no per-value cost to limit */
		Var		   *varP = (varM == var1) ? var2 : var1;
		List	   *mtests = NIL;
		RjsScanResult sres;
		double		mass = 0.0;
		double		ftail;
		double		ndtail;

		pvalues = (Datum *) palloc(sizeof(Datum) * sslot.nvalues);
		pfreqs = (float4 *) palloc(sizeof(float4) * sslot.nvalues);
		npass = rjs_apply_filter(root, vardataM->rel, varM, &sslot,
								 sslot.nvalues, pvalues, pfreqs, &nexcluded,
								 &filter, &mtests);
		if (npass == 0)
		{
			reason = "no MCV value passes the conditions on the column";
			goto cleanup;
		}
		for (int i = 0; i < npass; i++)
			mass += pfreqs[i];
		if (varP->vartype != varM->vartype)
		{
			rjs_free_value_tests(mtests);
			mtests = NIL;
		}

		if (mtests != NIL)
		{
			/*
			 * P's values outside the list are tested against M's conditions
			 * themselves, so each one that passes stands for an average
			 * value of the rest of M, conditions or not.
			 */
			double		mcvmass = 0.0;

			for (int i = 0; i < sslot.nvalues; i++)
				mcvmass += sslot.numbers[i];
			ndtail = Max(ndM - sslot.nvalues, 1.0);
			ftail = Max(1.0 - rjs_nullfrac(vardataM) - mcvmass, 0.0) / ndtail;
		}
		else
		{
			/* The rest of M that passes its conditions, spread evenly */
			avail = 1.0 - rjs_nullfrac(vardataM);
			if (filter.have_same)
				avail = Min(filter.same_sel,
							Max(avail - filter.mass_excluded, 0.0));
			ndtail = Max(ndM - npass - nexcluded, 1.0);
			ftail = Max(avail - mass, 0.0) / ndtail;
		}

		applied = rjs_scan_selectivity(root, vardataP->rel, &varP, &opnoP,
									   &collation, 1,
									   pvalues, pfreqs, npass, true,
									   &mtests, ftail, ndtail,
									   filter.have_same ? filter.same_sel : 1.0,
									   selec, &sres, &reason);
		rjs_free_value_tests(mtests);
		if (applied)
		{
			rjs_logrec.have_method = true;
			rjs_logrec.scanned = true;
			rjs_logrec.relM = planner_rt_fetch(varM->varno, root)->relid;
			rjs_logrec.relP = planner_rt_fetch(varP->varno, root)->relid;
			rjs_logrec.k = 1;
			rjs_logrec.attnoM[0] = varM->varattno;
			rjs_logrec.attnoP[0] = varP->varattno;
			rjs_logrec.pages = sres.nblocks;
			rjs_logrec.rows = sres.nrows;
			rjs_logrec.nentries = sres.nentries;
			rjs_logrec.nprobed = sres.nlooked;
			rjs_logrec.nfound = sres.nfound;
		}
		if (applied && rjs_trace)
		{
			Oid			relM = planner_rt_fetch(varM->varno, root)->relid;
			Oid			relP = planner_rt_fetch(varP->varno, root)->relid;

			ereport(NOTICE,
					(errmsg("pg_refjoinsel: %s.%s against a scan of %s (%u pages, %.0f rows, %d values): looked up %d, found %d",
							get_rel_name(relM),
							get_attname(relM, varM->varattno, false),
							get_rel_name(relP), sres.nblocks, sres.nrows,
							sres.nentries, sres.nlooked, sres.nfound)));
		}
		goto cleanup;
	}

	/* Only the values that pass M's own conditions can reach the join */
	pvalues = (Datum *) palloc(sizeof(Datum) * rjs_max_probes);
	pfreqs = (float4 *) palloc(sizeof(float4) * rjs_max_probes);
	npass = rjs_apply_filter(root, vardataM->rel, varM, &sslot, rjs_max_probes,
							 pvalues, pfreqs, &nexcluded, &filter, NULL);
	if (npass == 0)
	{
		reason = "no MCV value passes the conditions on the column";
		goto cleanup;
	}

	/*
	 * If P has an MCV list too, a value of M found in it needs no lookup
	 * (see rjs_probe_with_pmcv).  If both lists hold every value of their
	 * columns, eqjoinsel() is exact.
	 */
	{
		Datum	   *pvals;
		float4	   *pfr;
		Var		   *varP = (varM == var1) ? var2 : var1;
		int			pn = rjs_p_mcv_items(root, vardataP->rel, &varP, 1,
										 &pvals, &pfr);

		if (pn > 0 && HeapTupleIsValid(vardataP->statsTuple) &&
			rjs_mcv_complete(vardataM, &sslot) &&
			((Form_pg_statistic) GETSTRUCT(vardataP->statsTuple))->stadistinct > 0 &&
			((Form_pg_statistic) GETSTRUCT(vardataP->statsTuple))->stadistinct <= pn)
		{
			reason = "MCV lists on both sides hold every value";
			goto cleanup;
		}
		rjs_probe_with_pmcv(root,
							planner_rt_fetch(vardataP->rel->relid, root)->relid,
							&plan, pvalues, pfreqs, npass, 1, &opnoP,
							&collation, pvals, pfr, pn,
							vardataP->rel->tuples * plan.const_sel, &probe);
	}
	if (probe.nprobed == 0)
	{
		reason = "no value could be probed";
		goto cleanup;
	}
	probe.nexcluded = nexcluded;
	{
		double		mcvmass = 0.0;

		for (int i = 0; i < sslot.nvalues; i++)
			mcvmass += sslot.numbers[i];
		probe.mcv_mass = Max(mcvmass - filter.mass_excluded, 0.0);
	}

	/*
	 * The part of M that passes its conditions on the join column: the
	 * planner's estimate, but no more than what the MCV list leaves after
	 * the values those conditions reject.
	 */
	avail = 1.0 - rjs_nullfrac(vardataM);
	if (filter.have_same)
		avail = Min(filter.same_sel, Max(avail - filter.mass_excluded, 0.0));
	divisor = (filter.have_same ? filter.same_sel : 1.0) * plan.enum_join_sel;
	tuplesP = vardataP->rel->tuples;

	*selec = rjs_compute_selectivity(&probe,
									 sslot.numbers[sslot.nvalues - 1],
									 ndM, avail,
									 ndP,
									 rjs_subset_ndistinct(ndP, tuplesP,
														  plan.const_sel),
									 rjs_subset_ndistinct(ndP, tuplesP,
														  plan.const_sel *
														  plan.enum_sel),
									 rjs_nullfrac(vardataP),
									 tuplesP * plan.const_sel,
									 divisor, false, &tail_share);
	applied = true;

	rjs_logrec.have_method = true;
	rjs_logrec.scanned = false;
	rjs_logrec.relM = planner_rt_fetch(varM->varno, root)->relid;
	rjs_logrec.relP = planner_rt_fetch(vardataP->rel->relid, root)->relid;
	rjs_logrec.k = 1;
	rjs_logrec.attnoM[0] = varM->varattno;
	rjs_logrec.attnoP[0] = (varM == var1) ? var2->varattno : var1->varattno;
	rjs_logrec.indexoid = plan.index->indexoid;
	rjs_logrec.nprobed = probe.nprobed;
	rjs_logrec.nfound = probe.nfound;
	rjs_logrec.counted = probe.counted;
	rjs_logrec.meanrows = probe.counted ? probe.count_sum / probe.ncounted : 0.0;
	rjs_logrec.minrows = probe.count_min;
	rjs_logrec.maxrows = probe.count_max;
	rjs_logrec.ncapped = probe.ncapped;
	rjs_logrec.ncounted = probe.ncounted;
	rjs_logrec.nsampled = probe.nsampled;
	rjs_logrec.nlive = probe.nlive;
	rjs_logrec.tail_share = tail_share;

	if (rjs_trace)
	{
		Oid			relM = planner_rt_fetch(varM->varno, root)->relid;

		ereport(NOTICE,
				(errmsg("pg_refjoinsel: %s.%s in index %s: probed %d, found %d",
						get_rel_name(relM),
						get_attname(relM, varM->varattno, false),
						get_rel_name(plan.index->indexoid),
						probe.nprobed, probe.nfound)));
	}

cleanup:
	if (!applied)
		rjs_logrec.reason = reason;
	if (!applied && reason != NULL && rjs_trace)
		rjs_trace_skip(root, var1, var2, reason);

	if (pvalues)
		pfree(pvalues);
	if (pfreqs)
		pfree(pfreqs);
	if (have_slot)
		free_attstatsslot(&sslot);
	ReleaseVariableStats(vardata1);
	ReleaseVariableStats(vardata2);

	return applied;
}

static char *rjs_stat_name(Oid statOid);

/*
 * "relation(column, ...)" for a log line.
 */
static void
rjs_log_side(StringInfo buf, Oid relid, const AttrNumber *attnos, int k)
{
	char	   *relname = get_rel_name(relid);

	appendStringInfo(buf, "%s(", relname ? relname : "?");
	for (int i = 0; i < k; i++)
	{
		char	   *attname = get_attname(relid, attnos[i], true);

		appendStringInfo(buf, "%s%s", i > 0 ? ", " : "",
						 attname ? attname : "?");
	}
	appendStringInfoChar(buf, ')');
}

/*
 * What the operator's own estimator says about "left opno right" as an
 * inner join, for comparison in the log.  Our estimators step aside
 * meanwhile, as in rjs_enum_scankey.
 */
static Selectivity
rjs_standard_selectivity(PlannerInfo *root, Oid opno, Oid collation,
						 Node *left, Node *right)
{
	Var		   *lvar = rjs_plain_var(root, left);
	Var		   *rvar = rjs_plain_var(root, right);
	SpecialJoinInfo sjinfo;
	Selectivity selec = 1.0;

	if (lvar == NULL || rvar == NULL)
		return -1.0;

	init_dummy_sjinfo(&sjinfo, bms_make_singleton(lvar->varno),
					  bms_make_singleton(rvar->varno));
	rjs_divisor_depth++;
	PG_TRY();
	{
		selec = join_selectivity(root, opno, list_make2(left, right),
								 collation, JOIN_INNER, &sjinfo);
	}
	PG_FINALLY();
	{
		rjs_divisor_depth--;
	}
	PG_END_TRY();
	CLAMP_PROBABILITY(selec);
	return selec;
}

/*
 * Report one estimate in the server log (pg_refjoinsel.log), with what
 * rjs_logrec says about how it was made.  'vars1' and 'vars2' are the
 * columns of the clauses, for a declined estimate; 'standard' is the
 * operator's own estimate of the same clauses, or negative if unknown.
 */
static void
rjs_log_estimate(PlannerInfo *root, const char *path, Var **vars1,
				 Var **vars2, int k, bool applied, Selectivity selec,
				 Selectivity standard)
{
	RjsLogRec  *r = &rjs_logrec;
	PlannerInfo *top = root;
	StringInfoData buf;

	if (applied ? !r->have_method :
		(rjs_log != RJS_LOG_VERBOSE || r->reason == NULL))
		return;

	/* The statement's queryId is on the Query of the top level */
	while (top->parent_root != NULL)
		top = top->parent_root;

	initStringInfo(&buf);
	appendStringInfo(&buf, "pg_refjoinsel: queryid %lld: ",
					 (long long) top->parse->queryId);
	if (applied)
	{
		rjs_log_side(&buf, r->relM, r->attnoM, r->k);
		appendStringInfoString(&buf, " -> ");
		rjs_log_side(&buf, r->relP, r->attnoP, r->k);
		appendStringInfo(&buf, ": %s", path);
		if (OidIsValid(r->statoid))
			appendStringInfo(&buf, " (statistics %s)",
							 rjs_stat_name(r->statoid));
		if (r->scanned)
			appendStringInfo(&buf, " via seqscan of %u pages, %.0f rows, %d values: looked up %d, found %d",
							 r->pages, r->rows, r->nentries,
							 r->nprobed, r->nfound);
		else
		{
			char	   *idxname = get_rel_name(r->indexoid);

			if (r->readm)
			{
				char	   *mname = get_rel_name(r->relM);

				appendStringInfo(&buf, " via index %s after reading %s (%u pages, %.0f rows, %d values",
								 idxname ? idxname : "?", mname ? mname : "?",
								 r->pages, r->rows, r->nentries);
				if (r->nknown > 0)
					appendStringInfo(&buf, ", %d in the MCV list of %s",
									 r->nknown, get_rel_name(r->relP));
				appendStringInfo(&buf, "): probed %d, found %d",
								 r->nprobed, r->nfound);
			}
			else
				appendStringInfo(&buf, " via index %s: probed %d, found %d",
								 idxname ? idxname : "?", r->nprobed, r->nfound);
			if (r->counted)
			{
				appendStringInfo(&buf, ", rows per found value %.1f (%.0f..%.0f",
								 r->meanrows, r->minrows, r->maxrows);
				if (r->ncounted < r->nfound)
					appendStringInfo(&buf, ", %d counted", r->ncounted);
				if (r->ncapped > 0)
					appendStringInfo(&buf, ", %d at the limit", r->ncapped);
				if (r->nsampled > 0)
					appendStringInfo(&buf, ", %d of %d checked live",
									 r->nlive, r->nsampled);
				appendStringInfoChar(&buf, ')');
			}
			appendStringInfo(&buf, ", tail %.0f%%", r->tail_share * 100.0);
		}
		appendStringInfo(&buf, ": selectivity %.6g", selec);
		if (standard >= 0.0)
			appendStringInfo(&buf, ", standard %.6g", standard);
		if (rjs_log_timing)
			appendStringInfo(&buf, ", %.3f ms", r->msec);
	}
	else
	{
		AttrNumber	attnos1[RJS_MAX_GROUP];
		AttrNumber	attnos2[RJS_MAX_GROUP];

		for (int i = 0; i < k; i++)
		{
			attnos1[i] = vars1[i]->varattno;
			attnos2[i] = vars2[i]->varattno;
		}
		rjs_log_side(&buf, planner_rt_fetch(vars1[0]->varno, root)->relid,
					 attnos1, k);
		appendStringInfoString(&buf, " = ");
		rjs_log_side(&buf, planner_rt_fetch(vars2[0]->varno, root)->relid,
					 attnos2, k);
		appendStringInfo(&buf, ": %s not applied: %s", path, r->reason);
	}

	ereport(LOG,
			(errmsg_internal("%s", buf.data),
			 errhidestmt(true),
			 errhidecontext(true)));
	pfree(buf.data);
}

/*
 * Refined selectivity of "left opno right", if the refinement applies.
 * This is the common entry point of both estimators; it consults the cache.
 */
static bool
rjs_pair_selectivity(PlannerInfo *root, Oid opno, Oid collation,
					 Node *left, Node *right, Selectivity *selec)
{
	Var		   *lvar = rjs_plain_var(root, left);
	Var		   *rvar = rjs_plain_var(root, right);
	RjsCache   *cache;
	RjsKey		key;
	RjsEntry   *entry;
	RjsLogRec	saved_logrec;
	instr_time	t0;
	instr_time	t1;
	bool		found;
	bool		applied;
	Selectivity result = 0.0;

	if (lvar == NULL || rvar == NULL || lvar->varno == rvar->varno)
		return false;

	/*
	 * Put the pair into a canonical order, so that "a = b" and "b = a" share
	 * one cache entry.
	 */
	if (lvar->varno > rvar->varno)
	{
		Node	   *tmpnode = left;
		Var		   *tmpvar = lvar;

		opno = get_commutator(opno);
		if (!OidIsValid(opno))
		{
			if (rjs_trace)
				rjs_trace_skip(root, rvar, lvar,
							   "operator has no commutator");
			return false;
		}
		left = right;
		right = tmpnode;
		lvar = rvar;
		rvar = tmpvar;
	}

	cache = rjs_get_cache(root);
	if (cache == NULL)
		return false;

	memset(&key, 0, sizeof(key));
	key.root = root;
	key.varno1 = lvar->varno;
	key.attno1 = lvar->varattno;
	key.varno2 = rvar->varno;
	key.attno2 = rvar->varattno;
	key.opno = opno;
	key.collation = collation;

	entry = (RjsEntry *) hash_search(cache->htab, &key, HASH_FIND, NULL);
	if (entry != NULL)
	{
		*selec = entry->selec;
		return entry->applied;
	}

	saved_logrec = rjs_logrec;
	memset(&rjs_logrec, 0, sizeof(rjs_logrec));
	INSTR_TIME_SET_CURRENT(t0);
	applied = rjs_compute(root, opno, collation,
						  left, lvar, right, rvar, &result);
	INSTR_TIME_SET_CURRENT(t1);
	INSTR_TIME_SUBTRACT(t1, t0);
	rjs_logrec.msec = INSTR_TIME_GET_MILLISEC(t1);

	/* Enter the result only now: the computation may throw an error */
	entry = (RjsEntry *) hash_search(cache->htab, &key, HASH_ENTER, &found);
	entry->applied = applied;
	entry->selec = result;

	if (rjs_log != RJS_LOG_OFF)
		rjs_log_estimate(root, "column", &lvar, &rvar, 1, applied, result,
						 applied ?
						 rjs_standard_selectivity(root, opno, collation,
												  left, right) : -1.0);
	rjs_logrec = saved_logrec;

	*selec = result;
	return applied;
}

/*
 * Does the clause connect the inside of a semi or anti join with its
 * outside?  The planner then estimates it for the semi or anti join, and
 * also as an inner join when it works out the semi/anti join factors
 * (compute_semi_anti_join_factors() passes a made-up inner join).
 */
static bool
rjs_crosses_semijoin(PlannerInfo *root, Node *left, Node *right)
{
	Var		   *lvar = rjs_plain_var(root, left);
	Var		   *rvar = rjs_plain_var(root, right);
	ListCell   *lc;

	if (lvar == NULL || rvar == NULL)
		return false;

	foreach(lc, root->join_info_list)
	{
		SpecialJoinInfo *sj = (SpecialJoinInfo *) lfirst(lc);

		if (sj->jointype != JOIN_SEMI && sj->jointype != JOIN_ANTI)
			continue;
		if (bms_is_member(lvar->varno, sj->syn_righthand) !=
			bms_is_member(rvar->varno, sj->syn_righthand))
			return true;
	}
	return false;
}

/*
 * ---------------------------------------------------------------------------
 * Estimation of whole clause lists through the detour of
 * clauselist_selectivity_ext().  See DESIGN-clauselist.md.
 * ---------------------------------------------------------------------------
 */

/* A join clause of the list that we may estimate */
typedef struct RjsCand
{
	int			listidx;		/* position in the clause list */
	Node	   *node1;			/* argument of the relation with lower varno */
	Node	   *node2;
	Var		   *var1;
	Var		   *var2;
	Oid			opno;			/* "node1 opno node2" */
	Oid			collation;
	bool		consumed;		/* estimated here, not by the original */
} RjsCand;

/* A condition of the MCV side, applied to one dimension of the MCV items */
typedef struct RjsItemTest
{
	int			dim;			/* dimension of the statistics object */
	bool		nongroup;		/* the column is not one of the join */
	RjsValueTest *test;
} RjsItemTest;

/*
 * Is 'clause' a join clause of the form "a.x op b.y" that the detour may
 * estimate?  If so, fill 'cand' (in canonical order: the relation with the
 * lower varno first).
 */
static bool
rjs_candidate(PlannerInfo *root, Node *clause, int varRelid, RjsCand *cand)
{
	RestrictInfo *rinfo;
	OpExpr	   *op;
	Node	   *left;
	Node	   *right;
	Var		   *lvar;
	Var		   *rvar;
	Oid			opno;

	if (!IsA(clause, RestrictInfo))
		return false;
	rinfo = (RestrictInfo *) clause;
	/* norm_selec > 1 marks a clause known to be redundant: selectivity 1 */
	if (rinfo->pseudoconstant ||
		rinfo->norm_selec > 1 ||
		bms_num_members(rinfo->clause_relids) != 2 ||
		rinfo->mergeopfamilies == NIL ||
		!IsA(rinfo->clause, OpExpr))
		return false;
	op = (OpExpr *) rinfo->clause;
	if (list_length(op->args) != 2)
		return false;

	left = (Node *) linitial(op->args);
	right = (Node *) lsecond(op->args);
	lvar = rjs_plain_var(root, left);
	rvar = rjs_plain_var(root, right);
	if (lvar == NULL || rvar == NULL || lvar->varno == rvar->varno ||
		lvar->varnullingrels != NULL || rvar->varnullingrels != NULL)
		return false;

	/* For a parameterized scan, one side must be the scanned relation */
	if (varRelid != 0 &&
		((int) lvar->varno == varRelid) == ((int) rvar->varno == varRelid))
		return false;

	/*
	 * A partition (or inheritance child) against a relation that is not one:
	 * the parameterized scan of the child would be refined while the size of
	 * the join with its parent, which is not probeable, is not.  Leave both
	 * to the core.  A partitionwise join pairs children with children.
	 */
	if ((find_base_rel(root, lvar->varno)->reloptkind == RELOPT_OTHER_MEMBER_REL) !=
		(find_base_rel(root, rvar->varno)->reloptkind == RELOPT_OTHER_MEMBER_REL))
		return false;

	/*
	 * Replace only the standard join estimator (or our own): an operator with
	 * an estimator of its own knows something we do not.
	 */
	{
		RegProcedure oprjoin = get_oprjoin(op->opno);

		if (oprjoin != F_EQJOINSEL)
		{
			char	   *fname = OidIsValid(oprjoin) ? get_func_name(oprjoin) : NULL;

			if (fname == NULL || strcmp(fname, "pg_refjoinsel_join") != 0)
				return false;
		}
	}

	if (rjs_crosses_semijoin(root, left, right))
		return false;

	opno = op->opno;
	if (lvar->varno > rvar->varno)
	{
		opno = get_commutator(opno);
		if (!OidIsValid(opno))
			return false;
		cand->node1 = right;
		cand->var1 = rvar;
		cand->node2 = left;
		cand->var2 = lvar;
	}
	else
	{
		cand->node1 = left;
		cand->var1 = lvar;
		cand->node2 = right;
		cand->var2 = rvar;
	}
	cand->opno = opno;
	cand->collation = op->inputcollid;
	cand->consumed = false;
	return true;
}

/* Order candidates by pair of relations, then by pair of columns */
static int
rjs_cand_cmp(const void *a, const void *b)
{
	const RjsCand *ca = (const RjsCand *) a;
	const RjsCand *cb = (const RjsCand *) b;

	if (ca->var1->varno != cb->var1->varno)
		return ca->var1->varno < cb->var1->varno ? -1 : 1;
	if (ca->var2->varno != cb->var2->varno)
		return ca->var2->varno < cb->var2->varno ? -1 : 1;
	if (ca->var1->varattno != cb->var1->varattno)
		return ca->var1->varattno < cb->var1->varattno ? -1 : 1;
	if (ca->var2->varattno != cb->var2->varattno)
		return ca->var2->varattno < cb->var2->varattno ? -1 : 1;
	return ca->listidx - cb->listidx;
}

/* Name of a statistics object, for the trace */
static char *
rjs_stat_name(Oid statOid)
{
	HeapTuple	tup = SearchSysCache1(STATEXTOID, ObjectIdGetDatum(statOid));
	char	   *name;

	if (!HeapTupleIsValid(tup))
		return pstrdup("?");
	name = pstrdup(NameStr(((Form_pg_statistic_ext) GETSTRUCT(tup))->stxname));
	ReleaseSysCache(tup);
	return name;
}

/* "rel(col1, col2, ...)" for the trace */
static char *
rjs_columns_desc(PlannerInfo *root, Var **vars, int k)
{
	StringInfoData buf;
	Oid			relid = planner_rt_fetch(vars[0]->varno, root)->relid;

	initStringInfo(&buf);
	appendStringInfo(&buf, "%s(", get_rel_name(relid));
	for (int i = 0; i < k; i++)
		appendStringInfo(&buf, "%s%s", i > 0 ? ", " : "",
						 get_attname(relid, vars[i]->varattno, false));
	appendStringInfoChar(&buf, ')');
	return buf.data;
}

static void
rjs_trace_group(PlannerInfo *root, Var **varsA, Var **varsB, int k,
				const char *what)
{
	ereport(NOTICE,
			(errmsg("pg_refjoinsel: group %s = %s: %s",
					rjs_columns_desc(root, varsA, k),
					rjs_columns_desc(root, varsB, k),
					what)));
}

/*
 * Number of distinct combinations of the columns 'vars' of 'rel' in the
 * whole table: the number of rows if a unique index covers some of them;
 * else from ndistinct statistics on exactly these columns if there are
 * some; else the product of the per-column numbers, clamped to the number of
 * rows.  Returns false if some per-column number of that product is a
 * default.
 */
/* Set when rjs_joint_ndistinct falls back to the product of the columns */
static bool rjs_nd_from_product = false;

static bool
rjs_joint_ndistinct(PlannerInfo *root, RelOptInfo *rel, bool inh,
					Var **vars, int k, double *result)
{
	Bitmapset  *attrs = NULL;
	ListCell   *lc;
	double		nd = 1.0;

	for (int i = 0; i < k; i++)
		attrs = bms_add_member(attrs, vars[i]->varattno);

	/* A unique index on some of the columns makes every combination unique */
	if (!inh && rel->tuples > 0)
	{
		foreach(lc, rel->indexlist)
		{
			IndexOptInfo *index = (IndexOptInfo *) lfirst(lc);
			bool		inside = index->unique && index->indpred == NIL &&
				index->nkeycolumns > 0;

			for (int j = 0; j < index->nkeycolumns && inside; j++)
				inside = index->indexkeys[j] > 0 &&
					bms_is_member(index->indexkeys[j], attrs);
			if (inside)
			{
				/* Rows with a NULL key are not one of the distinct values */
				double		notnull = 1.0;

				for (int j = 0; j < index->nkeycolumns; j++)
				{
					Var		   *keyvar = NULL;
					VariableStatData vardata;

					for (int i = 0; i < k; i++)
					{
						if (vars[i]->varattno == index->indexkeys[j])
							keyvar = vars[i];
					}
					examine_variable(root, (Node *) keyvar, 0, &vardata);
					notnull *= 1.0 - rjs_nullfrac(&vardata);
					ReleaseVariableStats(vardata);
				}
				*result = Max(rel->tuples * notnull, 1.0);
				return true;
			}
		}
	}

	if (k >= 2)
	{
		foreach(lc, rel->statlist)
		{
			StatisticExtInfo *info = (StatisticExtInfo *) lfirst(lc);
			MVNDistinct *mvnd;

			if (info->kind != STATS_EXT_NDISTINCT || info->inherit != inh ||
				!bms_is_subset(attrs, info->keys))
				continue;

			mvnd = statext_ndistinct_load(info->statOid, inh);
			for (uint32 i = 0; i < mvnd->nitems; i++)
			{
				MVNDistinctItem *item = &mvnd->items[i];
				Bitmapset  *iattrs = NULL;

				if (item->nattributes != k)
					continue;
				for (int j = 0; j < item->nattributes; j++)
					iattrs = bms_add_member(iattrs,
											item->attributes[j] > 0 ?
											item->attributes[j] : 0);
				if (bms_equal(iattrs, attrs))
				{
					*result = Max(item->ndistinct, 1.0);
					return true;
				}
			}
		}
	}

	for (int i = 0; i < k; i++)
	{
		VariableStatData vardata;
		bool		isdefault;

		examine_variable(root, (Node *) vars[i], 0, &vardata);
		nd *= get_variable_numdistinct(&vardata, &isdefault);
		ReleaseVariableStats(vardata);
		if (isdefault)
			return false;
	}
	if (rel->tuples > 0)
		nd = Min(nd, rel->tuples);
	*result = Max(nd, 1.0);
	if (k >= 2)
		rjs_nd_from_product = true;
	return true;
}

/*
 * Choose an index of P in which a combination of values of all group
 * columns can be looked up in one descent: its key columns up to the last
 * group column are the group columns (each once, in any order) or bound by
 * "column = constant".  Prefer the most constant-bound columns.
 */
static bool
rjs_choose_group_index(PlannerInfo *root, RelOptInfo *relP, Node **nodesP,
					   Oid *opsP, Oid *colls, int k, RjsIndexPlan *plan)
{
	ListCell   *lc;
	bool		have_plan = false;
	int			best_nconst = 0;

	foreach(lc, relP->indexlist)
	{
		IndexOptInfo *index = (IndexOptInfo *) lfirst(lc);
		RjsIndexPlan cand;
		bool		used[RJS_MAX_GROUP] = {0};
		int			nbound = 0;
		int			nconst = 0;
		int			pos;

		if (index->relam != BTREE_AM_OID ||
			index->hypothetical ||
			index->indpred != NIL)
			continue;

		cand.const_sel = 1.0;
		for (pos = 0; pos < index->nkeycolumns && nbound < k; pos++)
		{
			Selectivity s;
			int			d;

			for (d = 0; d < k; d++)
			{
				if (!used[d] &&
					match_index_to_operand(nodesP[d], pos, index) &&
					RjsIndexCollMatches(index->indexcollations[pos], colls[d]) &&
					get_op_opfamily_strategy(opsP[d], index->opfamily[pos]) ==
					BTEqualStrategyNumber)
					break;
			}
			if (d < k)
			{
				Oid			lefttype;
				Oid			righttype;

				used[d] = true;
				nbound++;
				op_input_types(opsP[d], &lefttype, &righttype);
				ScanKeyEntryInitialize(&cand.skeys[pos],
									   0,
									   pos + 1,
									   BTEqualStrategyNumber,
									   righttype,
									   index->indexcollations[pos],
									   get_opcode(opsP[d]),
									   (Datum) 0);
				cand.valkey[d] = pos;
				continue;
			}

			if (rjs_const_scankey(root, relP, index, pos, &cand.skeys[pos], &s))
			{
				nconst++;
				cand.const_sel *= s;
				continue;
			}
			break;
		}
		if (nbound < k)
			continue;

		/*
		 * Prefer the index with the most columns bound by constants, as
		 * rjs_choose_index does: its lookups see just the rows that the
		 * query's conditions select.
		 */
		if (have_plan &&
			(nconst < best_nconst ||
			 (nconst == best_nconst && index->indexoid >= plan->index->indexoid)))
			continue;

		plan->index = index;
		plan->nkeys = pos;
		memcpy(plan->skeys, cand.skeys, sizeof(ScanKeyData) * pos);
		plan->nvals = k;
		memcpy(plan->valkey, cand.valkey, sizeof(int) * k);
		plan->nenum = 0;
		plan->ncombos = 1;
		plan->const_sel = cand.const_sel;
		plan->enum_sel = 1.0;
		plan->enum_join_sel = 1.0;
		best_nconst = nconst;
		have_plan = true;
	}

	return have_plan;
}

/* Does 'rel' have an MCV statistics object covering all of 'vars'? */
static bool
rjs_rel_has_mcv_stats(RelOptInfo *rel, bool inh, Var **vars, int k)
{
	ListCell   *lc;

	foreach(lc, rel->statlist)
	{
		StatisticExtInfo *info = (StatisticExtInfo *) lfirst(lc);
		bool		covers = true;

		if (info->kind != STATS_EXT_MCV || info->inherit != inh)
			continue;
		for (int i = 0; i < k && covers; i++)
			covers = bms_is_member(vars[i]->varattno, info->keys);
		if (covers)
			return true;
	}
	return false;
}

/* Has every one of the columns 'vars' a per-column MCV list? */
static bool
rjs_all_columns_have_mcv(PlannerInfo *root, Var **vars, int k)
{
	for (int i = 0; i < k; i++)
	{
		VariableStatData vardata;
		bool		has;

		examine_variable(root, (Node *) vars[i], 0, &vardata);
		has = rjs_has_mcv(&vardata);
		ReleaseVariableStats(vardata);
		if (!has)
			return false;
	}
	return true;
}

/* Does a unique index of 'rel' have all its key columns among 'vars'? */
static bool
rjs_has_unique_index(RelOptInfo *rel, Var **vars, int k)
{
	ListCell   *lc;

	foreach(lc, rel->indexlist)
	{
		IndexOptInfo *index = (IndexOptInfo *) lfirst(lc);
		bool		inside = index->unique && index->indpred == NIL &&
			index->nkeycolumns > 0;

		for (int j = 0; j < index->nkeycolumns && inside; j++)
		{
			bool		found = false;

			for (int i = 0; i < k; i++)
				found |= (vars[i]->varattno == index->indexkeys[j]);
			inside = found;
		}
		if (inside)
			return true;
	}
	return false;
}

/* Does an MCV item's value (possibly NULL) pass a test? */
static bool
rjs_item_passes(RjsValueTest *test, Datum value, bool isnull)
{
	if (isnull)
		return test->kind == RJS_TEST_NULL && !test->is_not_null;
	return rjs_value_passes(test, value);
}

/* Outcome of one orientation of the multi-column path */
typedef struct RjsGroupResult
{
	Selectivity selec;
	double		measured;		/* share of M's qualifying rows the MCV list covers */
	Oid			statoid;
	Oid			indexoid;
	int			nprobed;
	int			nfound;
	double		ndM;
	double		ndP;
	bool		ndM_product;	/* ndM is the product of per-column numbers */
	bool		scanned;		/* P was read instead of probed */
	bool		readm;			/* M was read and its values probed */
	int			nknown;
	double		scanrows;		/* ... its rows that pass its conditions */
	BlockNumber scanpages;
	int			scanentries;	/* ... its distinct combinations */
	bool		counted;		/* rows behind the found values were counted */
	double		meanrows;		/* ... their mean */
	double		minrows;
	double		maxrows;
	int			ncapped;		/* ... how many hit count_limit */
	int			ncounted;
	int			nsampled;
	int			nlive;
	double		tail_share;
	Var		   *varsM[RJS_MAX_GROUP];
	Var		   *varsP[RJS_MAX_GROUP];
} RjsGroupResult;

/*
 * Estimate the group with relation M ('m_is_1': the relation of var1) as
 * the side whose multi-column MCV list is probed against an index of P.
 * Runs in a temporary memory context set up by the caller; *res holds only
 * scalars and pointers to the planner's own Vars.
 */
static bool
rjs_group_oriented(PlannerInfo *root, RjsCand *cands, int k, bool m_is_1,
				   bool probe_it, RjsGroupResult *res, const char **reason)
{
	Var		  **varsM = res->varsM;
	Var		  **varsP = res->varsP;
	double		nullfracM[RJS_MAX_GROUP];
	Node	   *nodesP[RJS_MAX_GROUP];
	Oid			opsP[RJS_MAX_GROUP];
	Oid			colls[RJS_MAX_GROUP];
	int			dimM[RJS_MAX_GROUP];
	int16		typlen[RJS_MAX_GROUP];
	bool		typbyval[RJS_MAX_GROUP];
	AttrNumber	dimattr[STATS_MAX_DIMENSIONS];
	int			ndims = 0;
	RelOptInfo *relM;
	RelOptInfo *relP;
	RangeTblEntry *rteM;
	StatisticExtInfo *stat = NULL;
	ListCell   *lc;
	List	   *tests = NIL;
	List	   *tested = NIL;	/* RestrictInfos used as tests */
	List	   *tested_nongroup = NIL;
	Selectivity same_sel = 1.0;
	Selectivity nongroup_sel = 1.0;
	RjsIndexPlan plan;
	double		ndM;
	double		ndP;
	double		nullM = 1.0;
	double		nullP = 1.0;
	MCVList    *mcv;
	Datum	   *pvalues;
	float4	   *pfreqs;
	int			nout = 0;
	int			nexcluded = 0;
	double		mass_excluded = 0.0;
	double		mass_passing = 0.0;
	Selectivity notnull_sel;
	int			nexam;
	double		minfreq;
	RjsProbe	probe;
	double		avail;
	double		ndMeff;
	double		ndPc;
	int			attno;
	bool		have_index;
	bool		use_scan;
	int			limit;
	double		mass_ng = 0.0;	/* MCV mass passing the non-group tests */
	int			n_ng = 0;		/* ... and the number of such items */

	for (int i = 0; i < k; i++)
	{
		varsM[i] = m_is_1 ? cands[i].var1 : cands[i].var2;
		varsP[i] = m_is_1 ? cands[i].var2 : cands[i].var1;
		nodesP[i] = m_is_1 ? cands[i].node2 : cands[i].node1;
		/* The operator in "P column op value of M" form */
		opsP[i] = m_is_1 ? get_commutator(cands[i].opno) : cands[i].opno;
		colls[i] = cands[i].collation;
		if (!OidIsValid(opsP[i]))
		{
			*reason = "operator has no commutator";
			return false;
		}
	}

	relM = find_base_rel(root, varsM[0]->varno);
	relP = find_base_rel(root, varsP[0]->varno);
	rteM = planner_rt_fetch(relM->relid, root);

	if (!rjs_rel_is_probeable(root, relP))
	{
		*reason = "the probed side is not a plain table";
		return false;
	}

	/*
	 * A small temporary M is read and its own combinations are looked up
	 * (see rjs_readm_selectivity): no statistics of M needed, and they
	 * measure all of M.  A single clause is left to the per-column path,
	 * which does the same.  If the read fails, M's MCV list is used below.
	 */
	if (k >= 2 && rjs_read_values && rjs_count_limit > 0 &&
		rjs_max_probes > 0 && rjs_scan_allowed(root, relM))
	{
		Oid			opsM[RJS_MAX_GROUP];
		bool		same = true;

		/*
		 * Like the per-column path, only for columns that no third column is
		 * equated to: the planner would apply the share of M with a partner
		 * once for every member of the class.
		 */
		for (int i = 0; i < k && same; i++)
		{
			Oid			lefttype;
			Oid			righttype;

			op_input_types(cands[i].opno, &lefttype, &righttype);
			same = (lefttype == righttype) &&
				rjs_eclass_members(root, cands[i].var1, cands[i].var2) <= 2;
			opsM[i] = cands[i].opno;
		}
		if (same &&
			rjs_choose_group_index(root, relP, nodesP, opsP, colls, k, &plan))
		{
			RjsReadResult rres;
			double		avgrows = 0.0;
			double		ndPr = 0.0;
			const char *rreason = NULL;
			Datum	   *pvals;
			float4	   *pfr;
			int			pn;

			if (!probe_it)
			{
				res->measured = 1.0;
				return true;
			}

			if (rjs_joint_ndistinct(root, relP, false, varsP, k, &ndPr))
			{
				double		notnullP = 1.0;

				for (int i = 0; i < k; i++)
				{
					VariableStatData vardata;

					examine_variable(root, (Node *) varsP[i], 0, &vardata);
					notnullP *= 1.0 - rjs_nullfrac(&vardata);
					ReleaseVariableStats(vardata);
				}
				avgrows = notnullP /
					Max(rjs_subset_ndistinct(ndPr, relP->tuples,
											 plan.const_sel), 1.0) *
					relP->tuples * plan.const_sel;
			}

			pn = rjs_p_mcv_items(root, relP, varsP, k, &pvals, &pfr);
			if (rjs_readm_selectivity(root, relM, varsM, opsM, colls, k,
									  relP, &plan, avgrows, pvals, pfr, pn,
									  &res->selec, &rres, &rreason))
			{
				res->measured = 1.0;
				res->statoid = InvalidOid;
				res->indexoid = plan.index->indexoid;
				res->scanned = false;
				res->readm = true;
				res->scanrows = rres.nrows;
				res->scanpages = rres.nblocks;
				res->scanentries = rres.nentries;
				res->nprobed = rres.probe.nprobed;
				res->nfound = rres.probe.nfound;
				res->counted = rres.probe.counted;
				res->meanrows = rres.probe.counted ?
					rres.probe.count_sum / rres.probe.ncounted : 0.0;
				res->minrows = rres.probe.count_min;
				res->maxrows = rres.probe.count_max;
				res->ncapped = rres.probe.ncapped;
				res->ncounted = rres.probe.ncounted;
				res->nsampled = rres.probe.nsampled;
				res->nlive = rres.probe.nlive;
				res->tail_share = rres.tail_share;
				res->nknown = rres.nknown;
				res->ndM = rres.nentries;
				res->ndP = ndPr;
				return true;
			}
		}
	}

	/* The MCV statistics with the fewest columns that covers the group */
	foreach(lc, relM->statlist)
	{
		StatisticExtInfo *info = (StatisticExtInfo *) lfirst(lc);
		bool		covers = true;

		if (info->kind != STATS_EXT_MCV || info->inherit != rteM->inh)
			continue;
		for (int i = 0; i < k && covers; i++)
			covers = bms_is_member(varsM[i]->varattno, info->keys);
		if (!covers)
			continue;
		if (stat != NULL &&
			(bms_num_members(info->keys) > bms_num_members(stat->keys) ||
			 (bms_num_members(info->keys) == bms_num_members(stat->keys) &&
			  info->statOid > stat->statOid)))
			continue;
		stat = info;
	}
	if (stat == NULL)
	{
		/* The usual case, not worth a trace line */
		*reason = NULL;
		return false;
	}

	/* Dimensions of the items: the columns in attnum order, then expressions */
	attno = -1;
	while ((attno = bms_next_member(stat->keys, attno)) >= 0)
		dimattr[ndims++] = attno;
	for (int i = 0; i < k; i++)
	{
		for (int d = 0; d < ndims; d++)
		{
			if (dimattr[d] == varsM[i]->varattno)
				dimM[i] = d;
		}
	}

	/* Conditions of M on the columns of the statistics object */
	foreach(lc, relM->baserestrictinfo)
	{
		RestrictInfo *rinfo = lfirst_node(RestrictInfo, lc);

		if (rinfo->pseudoconstant)
			continue;
		for (int d = 0; d < ndims; d++)
		{
			Var			colvar = *varsM[0];
			RjsValueTest *test;
			RjsItemTest *itest;
			bool		ingroup = false;

			colvar.varattno = dimattr[d];
			test = rjs_make_value_test((Node *) rinfo->clause, &colvar);
			if (test == NULL)
				continue;
			if (!rjs_column_selectable(root, relM->relid, dimattr[d]))
				break;

			for (int i = 0; i < k; i++)
				ingroup |= (dimM[i] == d);

			itest = (RjsItemTest *) palloc(sizeof(RjsItemTest));
			itest->dim = d;
			itest->nongroup = !ingroup;
			itest->test = test;
			tests = lappend(tests, itest);
			tested = lappend(tested, rinfo);
			if (!ingroup)
				tested_nongroup = lappend(tested_nongroup, rinfo);
			break;
		}
	}

	/*
	 * A single clause gains nothing over its per-column MCV list unless the
	 * other columns of the statistics narrow the values down.
	 */
	if (k == 1 && tested_nongroup == NIL)
	{
		*reason = NULL;
		return false;
	}

	/*
	 * Without an index that covers the columns, a small P is read instead
	 * (see rjs_scan_selectivity).  That measures P's combinations exactly,
	 * so neither the skew rule nor P's number of distinct values is needed.
	 */
	have_index = rjs_choose_group_index(root, relP, nodesP, opsP, colls, k,
										&plan);
	use_scan = !have_index && rjs_scan_allowed(root, relP);
	if (!have_index && !use_scan)
	{
		*reason = "no index covers the columns of the probed side";
		return false;
	}

	/*
	 * The formula takes every combination of P to be equally frequent.  If
	 * P is skewed on these columns (a self-join, a many-to-many join), the
	 * estimate would be far too low: leave it to the core, as main leaves a
	 * pair with MCV lists on both sides to eqjoinsel().  P counts as skewed
	 * if it has MCV statistics on the columns, or a per-column MCV list on
	 * every one of them: a combination is never more frequent than any of
	 * its values, so one column without a list rules heavy combinations
	 * out.  A unique index makes P uniform anyway.  With counts the formula
	 * no longer takes P to be uniform: the found combinations bring their
	 * own rows and the rest what P leaves (see rjs_compute_selectivity), so
	 * the rule holds only without them.
	 */
	if (!use_scan && (rjs_count_limit <= 0 || !rjs_both_mcv) &&
		(rjs_rel_has_mcv_stats(relP, false, varsP, k) ||
		 rjs_all_columns_have_mcv(root, varsP, k)) &&
		!rjs_has_unique_index(relP, varsP, k))
	{
		*reason = "MCV statistics on both sides";
		return false;
	}

	rjs_nd_from_product = false;
	if (!rjs_joint_ndistinct(root, relM, rteM->inh, varsM, k, &ndM))
	{
		*reason = "number of distinct values is unknown";
		return false;
	}
	res->ndM_product = rjs_nd_from_product;
	ndP = 0.0;
	if (!use_scan && !rjs_joint_ndistinct(root, relP, false, varsP, k, &ndP))
	{
		*reason = "number of distinct values is unknown";
		return false;
	}

	/*
	 * The part of M that passes the tests, estimated as the planner
	 * estimates M's own rows: over the list of clauses, which lets it use
	 * the extended statistics on correlated columns.  (We are inside the
	 * detour, so this goes straight to the original.)  The divisor below
	 * then cancels what the planner applies to M.
	 */
	if (tested != NIL)
		same_sel = clauselist_selectivity(root, tested, 0, JOIN_INNER, NULL);
	if (tested_nongroup != NIL)
		nongroup_sel = clauselist_selectivity(root, tested_nongroup, 0,
											  JOIN_INNER, NULL);

	for (int i = 0; i < k; i++)
	{
		VariableStatData vardata;

		examine_variable(root, (Node *) varsM[i], 0, &vardata);
		nullfracM[i] = rjs_nullfrac(&vardata);
		nullM *= 1.0 - nullfracM[i];
		ReleaseVariableStats(vardata);
		examine_variable(root, (Node *) varsP[i], 0, &vardata);
		nullP *= 1.0 - rjs_nullfrac(&vardata);
		ReleaseVariableStats(vardata);
	}
	nullM = 1.0 - nullM;
	nullP = 1.0 - nullP;

	mcv = statext_mcv_load(stat->statOid, rteM->inh);
	if (mcv == NULL || mcv->nitems == 0)
	{
		*reason = "the MCV statistics is empty";
		return false;
	}
	for (int i = 0; i < k; i++)
		get_typlenbyval(mcv->types[dimM[i]], &typlen[i], &typbyval[i]);

	/*
	 * Select the items to probe, most frequent first.  Once max_probes
	 * distinct values are chosen, the remaining items of the window are
	 * still scanned, but only to merge into values already chosen.  A pass
	 * over P looks every item up and needs no merging: the frequencies of
	 * items that differ only in other columns add up in the lookups anyway.
	 */
	limit = use_scan ? mcv->nitems : rjs_max_probes;
	pvalues = (Datum *) palloc(sizeof(Datum) * limit * k);
	pfreqs = (float4 *) palloc(sizeof(float4) * limit);
	nexam = use_scan ? mcv->nitems :
		Min(mcv->nitems, rjs_max_probes * RJS_FILTER_FACTOR);
	for (int it = 0; it < nexam; it++)
	{
		MCVItem    *item = &mcv->items[it];
		bool		pass = true;
		bool		group_fail = false;
		bool		nongroup_fail = false;
		bool		merged = false;

		/*
		 * A NULL in a join column has no partner.  Its mass is already out
		 * of 'avail', and NULL is not one of the ndM distinct values, so it
		 * is not counted as excluded at all.
		 */
		for (int i = 0; i < k && pass; i++)
			pass = !item->isnull[dimM[i]];
		if (!pass)
			continue;

		foreach(lc, tests)
		{
			RjsItemTest *itest = (RjsItemTest *) lfirst(lc);

			if (!rjs_item_passes(itest->test, item->values[itest->dim],
								 item->isnull[itest->dim]))
			{
				pass = false;
				if (itest->nongroup)
					nongroup_fail = true;
				else
					group_fail = true;
			}
		}
		/* For the scan's tail: the items under the non-group tests alone */
		if (!nongroup_fail)
		{
			mass_ng += item->frequency;
			n_ng++;
		}
		if (!pass)
		{
			mass_excluded += item->frequency;
			if (group_fail && nout < limit)
				nexcluded++;
			continue;
		}
		mass_passing += item->frequency;

		CHECK_FOR_INTERRUPTS();

		if (use_scan)
		{
			for (int i = 0; i < k; i++)
				pvalues[nout * k + i] = item->values[dimM[i]];
			pfreqs[nout] = item->frequency;
			nout++;
			continue;
		}

		/*
		 * Items that differ only in other columns are one value for us.  If
		 * the statistics object has no other columns, the items are distinct
		 * combinations already.
		 */
		for (int j = 0; j < nout && !merged && bms_num_members(stat->keys) > k; j++)
		{
			bool		same = true;

			for (int i = 0; i < k && same; i++)
				same = datumIsEqual(pvalues[j * k + i],
									item->values[dimM[i]],
									typbyval[i], typlen[i]);
			if (same)
			{
				pfreqs[j] += item->frequency;
				merged = true;
			}
		}
		if (merged)
			continue;
		if (nout >= limit)
		{
			/* Only merging is left to do, and there is nothing to merge */
			if (bms_num_members(stat->keys) <= k)
				break;
			continue;
		}

		for (int i = 0; i < k; i++)
			pvalues[nout * k + i] = item->values[dimM[i]];
		pfreqs[nout] = item->frequency;
		nout++;
	}
	minfreq = mcv->items[mcv->nitems - 1].frequency;

	if (nout == 0)
	{
		*reason = "no MCV item passes the conditions";
		return false;
	}

	/*
	 * The part of M that can reach the join: not NULL in a join column and
	 * passing the tests.  It is never less than the frequency of the MCV
	 * items seen to pass.
	 */
	avail = 1.0 - nullM;
	if (tested != NIL)
	{
		/*
		 * The rows that pass the tests and have no NULL in a join column.
		 * A test on a join column already rejects its NULLs (or accepts
		 * only NULLs, which cannot join), so IS NOT NULL is added only for
		 * the join columns without a test, and only if they have NULLs.
		 * Adding a clause cannot select more rows, whatever the estimator
		 * says: the result is capped at same_sel.
		 */
		List	   *quals = list_copy(tested);
		bool		added = false;

		for (int i = 0; i < k; i++)
		{
			NullTest   *nt;
			bool		has_test = false;

			foreach(lc, tests)
				has_test |= ((RjsItemTest *) lfirst(lc))->dim == dimM[i];
			if (has_test || nullfracM[i] <= 0.0)
				continue;
			added = true;

			nt = makeNode(NullTest);

			nt->arg = (Expr *) varsM[i];
			nt->nulltesttype = IS_NOT_NULL;
			nt->argisrow = false;
			nt->location = -1;
			/* A RestrictInfo, so that extended statistics still apply */
			quals = lappend(quals, make_simple_restrictinfo(root, (Expr *) nt));
		}
		notnull_sel = added ?
			Min(clauselist_selectivity(root, quals, 0, JOIN_INNER, NULL),
				same_sel) :
			same_sel;
		avail = Min(notnull_sel, Max(avail - mass_excluded, 0.0));
	}
	avail = Max(avail, mass_passing);
	ndMeff = tested_nongroup != NIL ?
		rjs_subset_ndistinct(ndM, relM->tuples, nongroup_sel) : ndM;

	/*
	 * Without probing, report only how much of M's rows the list measures:
	 * that decides between the two orientations (see rjs_group_compute), so
	 * only the winner needs to be probed.
	 */
	if (!probe_it)
	{
		res->measured = avail > 0.0 ? Min(mass_passing / avail, 1.0) : 0.0;
		return true;
	}

	if (use_scan)
	{
		List	   *mtests[RJS_MAX_GROUP];
		RjsScanResult sres;
		bool		have_mtests = false;
		bool		all_mtests = true;
		double		ftail;
		double		ndtail;

		/*
		 * M's conditions on a join column also hold for P's value of it, if
		 * the types agree (the tests take M's type).
		 */
		for (int i = 0; i < k; i++)
		{
			mtests[i] = NIL;
			foreach(lc, tests)
			{
				RjsItemTest *itest = (RjsItemTest *) lfirst(lc);

				if (itest->dim != dimM[i])
					continue;
				if (varsP[i]->vartype != varsM[i]->vartype)
					all_mtests = false;
				else
				{
					mtests[i] = lappend(mtests[i], itest->test);
					have_mtests = true;
				}
			}
		}
		if (!all_mtests)
		{
			for (int i = 0; i < k; i++)
				mtests[i] = NIL;
			have_mtests = false;
		}

		if (have_mtests)
		{
			/*
			 * P's values outside the list are tested against M's conditions
			 * on the join columns themselves: each one that passes stands for
			 * an average value of the rest of M under the other conditions
			 * only.  The items are not merged here, so n_ng may count a
			 * combination more than once when the statistics object has more
			 * columns than the group; that only lowers ndtail a little.
			 */
			double		avail_ng = (1.0 - nullM) *
				(tested_nongroup != NIL ? nongroup_sel : 1.0);

			avail_ng = Max(avail_ng, mass_ng);
			ndtail = Max(ndMeff - n_ng, 1.0);
			ftail = Max(avail_ng - mass_ng, 0.0) / ndtail;
		}
		else
		{
			ndtail = Max(ndMeff - nout - nexcluded, 1.0);
			ftail = Max(avail - mass_passing, 0.0) / ndtail;
		}

		if (!rjs_scan_selectivity(root, relP, varsP, opsP, colls, k,
								  pvalues, pfreqs, nout,
								  bms_num_members(stat->keys) == k,
								  mtests, ftail, ndtail,
								  tested != NIL ? same_sel : 1.0,
								  &res->selec, &sres, reason))
			return false;

		res->measured = avail > 0.0 ? Min(mass_passing / avail, 1.0) : 0.0;
		res->statoid = stat->statOid;
		res->indexoid = InvalidOid;
		res->nprobed = sres.nlooked;
		res->nfound = sres.nfound;
		res->ndM = ndMeff;
		res->ndP = sres.nentries;
		res->scanned = true;
		res->scanrows = sres.nrows;
		res->scanpages = sres.nblocks;
		res->scanentries = sres.nentries;
		res->counted = false;
		return true;
	}

	{
		Datum	   *pvals;
		float4	   *pfr;
		int			pn = rjs_p_mcv_items(root, relP, varsP, k, &pvals, &pfr);

		rjs_probe_with_pmcv(root, planner_rt_fetch(relP->relid, root)->relid,
							&plan, pvalues, pfreqs, nout, k, opsP, colls,
							pvals, pfr, pn, relP->tuples * plan.const_sel,
							&probe);
	}
	if (probe.nprobed == 0)
	{
		*reason = "no value could be probed";
		return false;
	}
	probe.nexcluded = nexcluded;
	probe.mcv_mass = 0.0;
	for (int it = 0; it < mcv->nitems; it++)
		probe.mcv_mass += mcv->items[it].frequency;
	probe.mcv_mass = Max(probe.mcv_mass - mass_excluded, 0.0);

	ndPc = rjs_subset_ndistinct(ndP, relP->tuples, plan.const_sel);

	/*
	 * Not more than if every row of M found a partner: avail can be raised
	 * to the MCV mass, which may exceed the planner's estimate of M.
	 */
	res->selec = rjs_compute_selectivity(&probe, minfreq, ndMeff, avail,
										 ndP, ndPc, ndPc, nullP,
										 relP->tuples * plan.const_sel,
										 tested != NIL ? same_sel : 1.0,
										 true, &res->tail_share);
	res->measured = avail > 0.0 ? Min(mass_passing / avail, 1.0) : 0.0;
	res->statoid = stat->statOid;
	res->indexoid = plan.index->indexoid;
	res->scanned = false;
	res->nprobed = probe.nprobed;
	res->nfound = probe.nfound;
	res->ndM = ndMeff;
	res->ndP = ndP;
	res->counted = probe.counted;
	res->meanrows = probe.counted ? probe.count_sum / probe.ncounted : 0.0;
	res->minrows = probe.count_min;
	res->maxrows = probe.count_max;
	res->ncapped = probe.ncapped;
	res->ncounted = probe.ncounted;
	res->nsampled = probe.nsampled;
	res->nlive = probe.nlive;

	elog(DEBUG1, "pg_refjoinsel: group inputs: mass_probed %g mass_found %g nexcluded %d mass_excluded %g mass_passing %g same_sel %g nongroup_sel %g avail %g minfreq %g ndM %g ndP %g ndPc %g nullP %g measured %g selec %g",
		 probe.mass_probed, probe.mass_found, probe.nexcluded, mass_excluded,
		 mass_passing, same_sel, nongroup_sel, avail, minfreq, ndMeff, ndP,
		 ndPc, nullP, res->measured, res->selec);

	return true;
}

/*
 * Try the multi-column path for a group of k clauses between the same two
 * relations.  If it applies in both orientations, the one whose MCV list
 * measures more of the rows that can reach the join wins, so that the
 * result does not depend on the order of the relations in the query.
 */
static bool
rjs_group_compute(PlannerInfo *root, RjsCand *cands, int k,
				  Selectivity *result)
{
	const char *reason = NULL;
	Var		   *vars1[RJS_MAX_GROUP];
	Var		   *vars2[RJS_MAX_GROUP];
	RjsGroupResult res1;
	RjsGroupResult res2;
	RjsGroupResult *best = NULL;
	MemoryContext tmpcxt;
	MemoryContext oldcxt;

	for (int i = 0; i < k; i++)
	{
		vars1[i] = cands[i].var1;
		vars2[i] = cands[i].var2;

		for (int j = 0; j < i; j++)
		{
			if (vars1[i]->varattno == vars1[j]->varattno ||
				vars2[i]->varattno == vars2[j]->varattno)
				reason = "a column takes part in two clauses";
		}
		if (reason == NULL &&
			(!rjs_column_selectable(root, vars1[i]->varno, vars1[i]->varattno) ||
			 !rjs_column_selectable(root, vars2[i]->varno, vars2[i]->varattno)))
			reason = "no privilege to read the columns";
		if (reason == NULL && OidIsValid(cands[i].collation) &&
			!get_collation_isdeterministic(cands[i].collation))
			reason = "non-deterministic collation";
		if (reason == NULL && !rjs_eclass_allows(root, vars1[i], vars2[i]))
			reason = "equated to another column without MCV list";
	}

	if (reason == NULL)
	{
		const char *reason1 = NULL;
		const char *reason2 = NULL;
		bool		ok1;
		bool		ok2;

		tmpcxt = AllocSetContextCreate(CurrentMemoryContext,
									   "pg_refjoinsel group",
									   ALLOCSET_DEFAULT_SIZES);
		oldcxt = MemoryContextSwitchTo(tmpcxt);

		/*
		 * First see which orientations apply and how much of M each list
		 * measures, without touching P.  Probing (and counting) is the
		 * expensive part: do it for the winner only, and for the other
		 * orientation only on a tie or if the winner's probes fail.
		 */
		memset(&res1, 0, sizeof(res1));
		memset(&res2, 0, sizeof(res2));
		ok1 = rjs_group_oriented(root, cands, k, true, false, &res1, &reason1);
		ok2 = rjs_group_oriented(root, cands, k, false, false, &res2, &reason2);
		if (ok1 && ok2 && fabs(res1.measured - res2.measured) >= 1e-9)
		{
			bool		first_is_1 = res1.measured > res2.measured;

			if (first_is_1)
			{
				ok1 = rjs_group_oriented(root, cands, k, true, true,
										 &res1, &reason1);
				ok2 = !ok1 &&
					rjs_group_oriented(root, cands, k, false, true,
									   &res2, &reason2);
			}
			else
			{
				ok2 = rjs_group_oriented(root, cands, k, false, true,
										 &res2, &reason2);
				ok1 = !ok2 &&
					rjs_group_oriented(root, cands, k, true, true,
									   &res1, &reason1);
			}
		}
		else
		{
			if (ok1)
				ok1 = rjs_group_oriented(root, cands, k, true, true,
										 &res1, &reason1);
			if (ok2)
				ok2 = rjs_group_oriented(root, cands, k, false, true,
										 &res2, &reason2);
		}

		MemoryContextSwitchTo(oldcxt);
		MemoryContextDelete(tmpcxt);

		if (ok1 && ok2)
		{
			/*
			 * The side whose MCV list measures the larger share of its rows
			 * that can reach the join wins.  On a tie (a self-join through
			 * the same statistics, typically) neither order may be
			 * preferred: take the geometric mean.
			 */
			if (fabs(res1.measured - res2.measured) < 1e-9)
			{
				res1.selec = sqrt(res1.selec * res2.selec);
				best = &res1;
			}
			else
				best = res1.measured > res2.measured ? &res1 : &res2;
		}
		else if (ok1)
			best = &res1;
		else if (ok2)
			best = &res2;
		else
			reason = reason1 != NULL ? reason1 : reason2;
	}

	if (best != NULL)
	{
		*result = best->selec;

		rjs_logrec.have_method = true;
		rjs_logrec.scanned = best->scanned;
		rjs_logrec.readm = best->readm;
		rjs_logrec.nknown = best->nknown;
		rjs_logrec.relM = planner_rt_fetch(best->varsM[0]->varno, root)->relid;
		rjs_logrec.relP = planner_rt_fetch(best->varsP[0]->varno, root)->relid;
		rjs_logrec.k = k;
		for (int i = 0; i < k; i++)
		{
			rjs_logrec.attnoM[i] = best->varsM[i]->varattno;
			rjs_logrec.attnoP[i] = best->varsP[i]->varattno;
		}
		rjs_logrec.indexoid = best->indexoid;
		rjs_logrec.statoid = best->statoid;
		rjs_logrec.pages = best->scanpages;
		rjs_logrec.rows = best->scanrows;
		rjs_logrec.nentries = best->scanentries;
		rjs_logrec.nprobed = best->nprobed;
		rjs_logrec.nfound = best->nfound;
		rjs_logrec.counted = best->counted;
		rjs_logrec.meanrows = best->meanrows;
		rjs_logrec.minrows = best->minrows;
		rjs_logrec.maxrows = best->maxrows;
		rjs_logrec.ncapped = best->ncapped;
		rjs_logrec.ncounted = best->ncounted;
		rjs_logrec.nsampled = best->nsampled;
		rjs_logrec.nlive = best->nlive;
		rjs_logrec.tail_share = best->tail_share;

		if (rjs_trace)
		{
			char		buf[512];

			if (best->scanned)
				snprintf(buf, sizeof(buf),
						 "statistics %s, scan of %s (%u pages, %.0f rows): looked up %d, found %d, ndistinct %.0f%s / %.0f",
						 rjs_stat_name(best->statoid),
						 get_rel_name(planner_rt_fetch(best->varsP[0]->varno,
													   root)->relid),
						 best->scanpages, best->scanrows,
						 best->nprobed, best->nfound, best->ndM,
						 best->ndM_product ? " (product)" : "", best->ndP);
			else if (best->readm)
				snprintf(buf, sizeof(buf),
						 "read %s (%u pages, %.0f rows, %d values), index %s: probed %d, found %d",
						 get_rel_name(planner_rt_fetch(best->varsM[0]->varno,
													   root)->relid),
						 best->scanpages, best->scanrows, best->scanentries,
						 get_rel_name(best->indexoid),
						 best->nprobed, best->nfound);
			else
				snprintf(buf, sizeof(buf),
						 "statistics %s, index %s: probed %d, found %d, ndistinct %.0f%s / %.0f",
						 rjs_stat_name(best->statoid),
						 get_rel_name(best->indexoid),
						 best->nprobed, best->nfound, best->ndM,
						 best->ndM_product ? " (product)" : "", best->ndP);
			rjs_trace_group(root, best->varsM, best->varsP, k, buf);
		}
		return true;
	}

	/*
	 * For a single clause the multi-column path is only an opportunity; the
	 * per-column path follows and reports on its own.
	 */
	if (k > 1)
		rjs_logrec.reason = reason;
	if (reason != NULL && rjs_trace && k > 1)
	{
		char		buf[256];

		snprintf(buf, sizeof(buf), "multicolumn not applied (%s)", reason);
		rjs_trace_group(root, vars1, vars2, k, buf);
	}

	return false;
}

/*
 * The selectivity of a group of join clauses between two relations, if the
 * multi-column path applies.  Cached for the rest of the planning, like the
 * per-column results.
 */
static bool
rjs_group_selectivity(PlannerInfo *root, RjsCand *cands, int k,
					  Selectivity *selec)
{
	RjsCache   *cache = rjs_get_cache(root);
	RjsGroupKey key;
	RjsGroupEntry *entry;
	RjsLogRec	saved_logrec;
	instr_time	t0;
	instr_time	t1;
	bool		found;
	bool		applied;
	Selectivity result = 0.0;

	if (cache == NULL || k > RJS_MAX_GROUP)
		return false;

	memset(&key, 0, sizeof(key));
	key.root = root;
	key.varno1 = cands[0].var1->varno;
	key.varno2 = cands[0].var2->varno;
	key.nclauses = k;
	for (int i = 0; i < k; i++)
	{
		key.attno1[i] = cands[i].var1->varattno;
		key.attno2[i] = cands[i].var2->varattno;
		key.opno[i] = cands[i].opno;
		key.collation[i] = cands[i].collation;
	}

	entry = (RjsGroupEntry *) hash_search(cache->grouptab, &key,
										  HASH_FIND, NULL);
	if (entry != NULL)
	{
		*selec = entry->selec;
		return entry->applied;
	}

	saved_logrec = rjs_logrec;
	memset(&rjs_logrec, 0, sizeof(rjs_logrec));
	INSTR_TIME_SET_CURRENT(t0);
	applied = rjs_group_compute(root, cands, k, &result);
	INSTR_TIME_SET_CURRENT(t1);
	INSTR_TIME_SUBTRACT(t1, t0);
	rjs_logrec.msec = INSTR_TIME_GET_MILLISEC(t1);

	/* Enter the result only now: the computation may throw an error */
	entry = (RjsGroupEntry *) hash_search(cache->grouptab, &key,
										  HASH_ENTER, &found);
	entry->applied = applied;
	entry->selec = result;

	if (rjs_log != RJS_LOG_OFF)
	{
		Var		   *vars1[RJS_MAX_GROUP];
		Var		   *vars2[RJS_MAX_GROUP];
		Selectivity standard = 1.0;

		for (int i = 0; i < k; i++)
		{
			vars1[i] = cands[i].var1;
			vars2[i] = cands[i].var2;
			if (applied && standard >= 0.0)
			{
				Selectivity s1 = rjs_standard_selectivity(root, cands[i].opno,
														  cands[i].collation,
														  cands[i].node1,
														  cands[i].node2);

				standard = s1 >= 0.0 ? standard * s1 : -1.0;
			}
		}
		rjs_log_estimate(root, "group", vars1, vars2, k, applied, result,
						 applied ? standard : -1.0);
	}
	rjs_logrec = saved_logrec;

	*selec = result;
	return applied;
}

/*
 * Try the multi-column path for subsets of a group: for every MCV
 * statistics object of either relation, the clauses whose column on that
 * side it covers.  Larger subsets first; the first that applies wins and
 * its clauses are marked consumed.
 */
static bool
rjs_subgroup_selectivity(PlannerInfo *root, RjsCand *cands, int k,
						 Selectivity *selec)
{
	uint32		masks[2 * 64];
	int			nmasks = 0;
	uint32		full = (1U << k) - 1;

	for (int side = 0; side < 2; side++)
	{
		Index		varno = side == 0 ? cands[0].var1->varno : cands[0].var2->varno;
		RelOptInfo *rel = find_base_rel(root, varno);
		bool		inh = planner_rt_fetch(varno, root)->inh;
		ListCell   *lc;

		foreach(lc, rel->statlist)
		{
			StatisticExtInfo *info = (StatisticExtInfo *) lfirst(lc);
			uint32		mask = 0;
			bool		dup = false;

			if (info->kind != STATS_EXT_MCV || info->inherit != inh)
				continue;
			for (int i = 0; i < k; i++)
			{
				Var		   *var = side == 0 ? cands[i].var1 : cands[i].var2;

				if (bms_is_member(var->varattno, info->keys))
					mask |= 1U << i;
			}
			if (mask == 0 || mask == full)
				continue;
			for (int m = 0; m < nmasks && !dup; m++)
				dup = (masks[m] == mask);
			if (!dup && nmasks < lengthof(masks))
				masks[nmasks++] = mask;
		}
	}

	/* Largest subsets first */
	for (int a = 0; a < nmasks; a++)
		for (int b = a + 1; b < nmasks; b++)
			if (pg_popcount32(masks[b]) > pg_popcount32(masks[a]))
			{
				uint32		t = masks[a];

				masks[a] = masks[b];
				masks[b] = t;
			}

	for (int m = 0; m < nmasks; m++)
	{
		RjsCand		sub[RJS_MAX_GROUP];
		int			n = 0;

		for (int i = 0; i < k; i++)
			if (masks[m] & (1U << i))
				sub[n++] = cands[i];

		if (rjs_group_selectivity(root, sub, n, selec))
		{
			for (int i = 0; i < k; i++)
				if (masks[m] & (1U << i))
					cands[i].consumed = true;
			return true;
		}
	}
	return false;
}

/*
 * Estimate the candidate clauses: group by pair of relations, try the
 * multi-column path for each group, else each clause on its own.  Marks
 * the clauses estimated here and returns the product of their
 * selectivities.
 */
static Selectivity
rjs_estimate_candidates(PlannerInfo *root, RjsCand *cands, int ncands)
{
	Selectivity s = 1.0;
	int			i = 0;

	qsort(cands, ncands, sizeof(RjsCand), rjs_cand_cmp);

	while (i < ncands)
	{
		int			j = i + 1;
		int			k;
		Selectivity sel;

		while (j < ncands &&
			   cands[j].var1->varno == cands[i].var1->varno &&
			   cands[j].var2->varno == cands[i].var2->varno)
			j++;
		k = j - i;

		if (rjs_multicolumn && k <= RJS_MAX_GROUP &&
			rjs_group_selectivity(root, &cands[i], k, &sel))
		{
			for (int c = i; c < j; c++)
				cands[c].consumed = true;
			s *= sel;
			rjs_detour_groups++;
		}
		else
		{
			/*
			 * Not the whole group: maybe the part of it that MCV statistics
			 * of one side cover (a composite reference joined together with
			 * a column that is not in the statistics, a data separator for
			 * example).  The rest goes clause by clause.
			 */
			if (rjs_multicolumn && k > 1 && k <= RJS_MAX_GROUP &&
				rjs_subgroup_selectivity(root, &cands[i], k, &sel))
			{
				s *= sel;
				rjs_detour_groups++;
			}

			for (int c = i; c < j; c++)
			{
				if (cands[c].consumed)
					continue;
				if (rjs_pair_selectivity(root, cands[c].opno,
										 cands[c].collation,
										 cands[c].node1, cands[c].node2,
										 &sel))
				{
					cands[c].consumed = true;
					s *= sel;
					rjs_detour_pairs++;
				}
			}
		}
		i = j;
	}

	return s;
}

/*
 * The detour of clauselist_selectivity_ext().  Estimates the join clauses
 * it can and leaves the rest of the list to the original function.
 */
static Selectivity
rjs_clauselist_detour(PlannerInfo *root, List *clauses, int varRelid,
					  JoinType jointype, SpecialJoinInfo *sjinfo,
					  bool use_extended_stats)
{
	RjsCand    *cands;
	int			ncands = 0;
	int			nconsumed = 0;
	bool	   *consumed;
	ListCell   *lc;
	Selectivity s = 1.0;
	List	   *rest = NIL;

	/*
	 * Like eqjoinsel(), go by the join type in sjinfo, not by the jointype
	 * argument: compute_semi_anti_join_factors() asks for JOIN_SEMI with the
	 * sjinfo of an inner join, and expects the same answer as for the inner
	 * join.  A list estimated with varRelid = 0 and no sjinfo is treated as
	 * restriction clauses by the original; leave it alone.
	 */
	rjs_detour_calls++;
	if (!rjs_enable || !rjs_clauselist || rjs_max_probes <= 0 ||
		rjs_detour_depth > 0 || rjs_divisor_depth > 0 ||
		!use_extended_stats || root == NULL || clauses == NIL ||
		(varRelid == 0 && sjinfo == NULL) ||
		(sjinfo != NULL &&
		 (sjinfo->jointype == JOIN_SEMI || sjinfo->jointype == JOIN_ANTI)))
		return rjs_clauselist_original(root, clauses, varRelid, jointype,
									   sjinfo, use_extended_stats);

	/* Cheap test first: is there any join clause at all? */
	foreach(lc, clauses)
	{
		Node	   *c = (Node *) lfirst(lc);

		if (IsA(c, RestrictInfo) &&
			bms_num_members(((RestrictInfo *) c)->clause_relids) == 2 &&
			IsA(((RestrictInfo *) c)->clause, OpExpr))
			break;
	}
	if (lc == NULL)
		return rjs_clauselist_original(root, clauses, varRelid, jointype,
									   sjinfo, use_extended_stats);

	cands = (RjsCand *) palloc(sizeof(RjsCand) * list_length(clauses));

	rjs_detour_depth++;
	PG_TRY();
	{
		foreach(lc, clauses)
		{
			if (rjs_candidate(root, (Node *) lfirst(lc), varRelid,
							  &cands[ncands]))
			{
				cands[ncands].listidx = foreach_current_index(lc);
				ncands++;
			}
		}
		if (ncands > 0)
			s = rjs_estimate_candidates(root, cands, ncands);
	}
	PG_FINALLY();
	{
		rjs_detour_depth--;
	}
	PG_END_TRY();

	consumed = (bool *) palloc0(sizeof(bool) * list_length(clauses));
	for (int i = 0; i < ncands; i++)
	{
		if (cands[i].consumed)
		{
			consumed[cands[i].listidx] = true;
			nconsumed++;
		}
	}
	pfree(cands);

	if (nconsumed == 0)
	{
		pfree(consumed);
		return rjs_clauselist_original(root, clauses, varRelid, jointype,
									   sjinfo, use_extended_stats);
	}

	rjs_detour_lists++;
	foreach(lc, clauses)
	{
		if (!consumed[foreach_current_index(lc)])
			rest = lappend(rest, lfirst(lc));
	}
	pfree(consumed);

	if (rest != NIL)
	{
		s *= rjs_clauselist_original(root, rest, varRelid, jointype,
									 sjinfo, use_extended_stats);
		list_free(rest);
	}

	CLAMP_PROBABILITY(s);
	return s;
}

/*
 * Join selectivity estimator.  Signature and meaning are those of
 * eqjoinsel().
 */
Datum
pg_refjoinsel_join(PG_FUNCTION_ARGS)
{
	PlannerInfo *root = (PlannerInfo *) PG_GETARG_POINTER(0);
	Oid			operator = PG_GETARG_OID(1);
	List	   *args = (List *) PG_GETARG_POINTER(2);
	SpecialJoinInfo *sjinfo = (SpecialJoinInfo *) PG_GETARG_POINTER(4);
	Oid			collation = PG_GET_COLLATION();
	Selectivity selec;

	/*
	 * Like eqjoinsel(), go by the join type in sjinfo and not by the
	 * jointype argument.  Semi and anti joins ask a different question
	 * (what fraction of the outer rows has a partner), which eqjoinsel()
	 * answers with a different formula.  Leave them alone, including the
	 * inner-join estimate the planner asks for while costing them.
	 */
	if (rjs_enable && rjs_max_probes > 0 && rjs_divisor_depth == 0 &&
		list_length(args) == 2 &&
		(sjinfo->jointype == JOIN_INNER ||
		 sjinfo->jointype == JOIN_LEFT ||
		 sjinfo->jointype == JOIN_FULL) &&
		!rjs_crosses_semijoin(root, (Node *) linitial(args),
							  (Node *) lsecond(args)) &&
		rjs_pair_selectivity(root, operator, collation,
							 (Node *) linitial(args), (Node *) lsecond(args),
							 &selec))
		PG_RETURN_FLOAT8((float8) selec);

	return DirectFunctionCall5Coll(eqjoinsel, collation,
								   PG_GETARG_DATUM(0),
								   PG_GETARG_DATUM(1),
								   PG_GETARG_DATUM(2),
								   PG_GETARG_DATUM(3),
								   PG_GETARG_DATUM(4));
}

/*
 * Restriction selectivity estimator.  Signature and meaning are those of
 * eqsel().
 *
 * The planner calls it with varRelid != 0 for a join clause that is being
 * used as a parameterized scan condition: "what fraction of this relation
 * matches one row of the other one?"  eqsel() answers 1/ndistinct of this
 * relation's column, whatever the other relation is.  If the pair has been
 * probed we return the refined join selectivity instead, which is the same
 * quantity averaged over the rows of the other relation.
 */
Datum
pg_refjoinsel_restrict(PG_FUNCTION_ARGS)
{
	PlannerInfo *root = (PlannerInfo *) PG_GETARG_POINTER(0);
	Oid			operator = PG_GETARG_OID(1);
	List	   *args = (List *) PG_GETARG_POINTER(2);
	int			varRelid = PG_GETARG_INT32(3);
	Oid			collation = PG_GET_COLLATION();
	Selectivity selec;

	if (rjs_enable && rjs_max_probes > 0 &&
		varRelid != 0 && list_length(args) == 2)
	{
		Var		   *lvar = rjs_plain_var(root, (Node *) linitial(args));
		Var		   *rvar = rjs_plain_var(root, (Node *) lsecond(args));

		/* One side belongs to varRelid, the other to a different relation */
		if (lvar != NULL && rvar != NULL &&
			((int) lvar->varno == varRelid) != ((int) rvar->varno == varRelid) &&
			rjs_pair_selectivity(root, operator, collation,
								 (Node *) linitial(args),
								 (Node *) lsecond(args),
								 &selec))
			PG_RETURN_FLOAT8((float8) selec);
	}

	return DirectFunctionCall4Coll(eqsel, collation,
								   PG_GETARG_DATUM(0),
								   PG_GETARG_DATUM(1),
								   PG_GETARG_DATUM(2),
								   PG_GETARG_DATUM(3));
}

static get_relation_info_hook_type rjs_prev_get_relation_info = NULL;

/*
 * The size of a small table that was never vacuumed or analyzed.  The
 * planner then takes it for at least 10 pages of rows, while the
 * selectivities of the read paths are relative to the rows actually read;
 * multiplied together the two would be off by that guess, once for every
 * clause of the table.  For a table the read paths may read, count its rows
 * instead, which also corrects every other estimate built on them.
 */
static void
rjs_get_relation_info(PlannerInfo *root, Oid relationObjectId, bool inhparent,
					  RelOptInfo *rel)
{
	if (rjs_prev_get_relation_info)
		rjs_prev_get_relation_info(root, relationObjectId, inhparent, rel);

	if (rjs_enable && rjs_scan_max_pages > 0 && !inhparent &&
		rel->reloptkind == RELOPT_BASEREL && rel->rtekind == RTE_RELATION &&
		ActiveSnapshotSet() && !IsInParallelMode())
	{
		Relation	r = table_open(relationObjectId, NoLock);

		if (r->rd_rel->relkind == RELKIND_RELATION &&
			r->rd_rel->reltuples < 0 &&
			(r->rd_rel->relpersistence == RELPERSISTENCE_TEMP ?
			 !RELATION_IS_OTHER_TEMP(r) : rjs_scan_permanent))
		{
			BlockNumber nblocks = RelationGetNumberOfBlocks(r);

			if (nblocks <= (BlockNumber) rjs_scan_max_pages)
			{
				TupleTableSlot *slot = table_slot_create(r, NULL);
				TableScanDesc scan = table_beginscan_strat(r, GetActiveSnapshot(),
														   0, NULL,
														   false, false);
				double		ntuples = 0.0;

				while (table_scan_getnextslot(scan, ForwardScanDirection, slot))
				{
					CHECK_FOR_INTERRUPTS();
					ntuples += 1.0;
				}
				table_endscan(scan);
				ExecDropSingleTupleTableSlot(slot);

				rel->pages = nblocks;
				rel->tuples = ntuples;
				rel->allvisfrac = 0.0;
			}
		}
		table_close(r, NoLock);
	}
}

/*
 * State of the clause-list detour in this backend: whether it is installed
 * (or why not), and how often it has been called and has estimated
 * something.  Lets one tell "not intercepted" from "declined".
 */
Datum
pg_refjoinsel_detour_status(PG_FUNCTION_ARGS)
{
	TupleDesc	tupdesc;
	Datum		values[6];
	bool		nulls[6] = {0};

	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");

	values[0] = BoolGetDatum(rjs_detour_active);
	if (rjs_detour_failure != NULL)
		values[1] = CStringGetTextDatum(rjs_detour_failure);
	else
		nulls[1] = true;
	values[2] = Int64GetDatum(rjs_detour_calls);
	values[3] = Int64GetDatum(rjs_detour_lists);
	values[4] = Int64GetDatum(rjs_detour_groups);
	values[5] = Int64GetDatum(rjs_detour_pairs);

	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(tupdesc, values, nulls)));
}

void
_PG_init(void)
{
	DefineCustomBoolVariable("pg_refjoinsel.enable",
							 "Refines join selectivity by probing MCV values through an index.",
							 NULL,
							 &rjs_enable,
							 true,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("pg_refjoinsel.max_probes",
							"Maximum number of MCV values looked up per pair of columns.",
							"Zero disables probing.",
							&rjs_max_probes,
							32,
							0, 1000,
							PGC_USERSET,
							0,
							NULL, NULL, NULL);

	DefineCustomIntVariable("pg_refjoinsel.max_prefix_values",
							"Maximum number of value combinations tried for leading index columns.",
							"A leading index column that the query joins to a column with at "
							"most this many distinct values is probed with each of them. "
							"Zero requires all leading columns to be bound by constants.",
							&rjs_max_prefix_values,
							4,
							0, 64,
							PGC_USERSET,
							0,
							NULL, NULL, NULL);

	DefineCustomIntVariable("pg_refjoinsel.scan_max_pages",
							"Largest table, in pages, that is read instead of probed when it has no usable index.",
							"Every MCV value is then looked up in the values the table holds. "
							"Zero disables reading.",
							&rjs_scan_max_pages,
							4,
							0, 64,
							PGC_USERSET,
							0,
							NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_refjoinsel.scan_permanent",
							 "Allows reading a permanent table, not only a temporary one, instead of probing it.",
							 "Reading a permanent table while planning counts as a sequential scan "
							 "in the statistics, takes a predicate lock under SERIALIZABLE and may "
							 "prune pages.",
							 &rjs_scan_permanent,
							 false,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomEnumVariable("pg_refjoinsel.tail",
							 "How to estimate the values that were not probed.",
							 "\"containment\" keeps the planner's assumption that the smaller "
							 "set of values is contained in the larger one; \"extrapolate\" "
							 "additionally applies the hit ratio of the probes.",
							 &rjs_tail,
							 RJS_TAIL_CONTAINMENT,
							 rjs_tail_options,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_refjoinsel.trace",
							 "Reports every probed pair of columns with a NOTICE.",
							 NULL,
							 &rjs_trace,
							 false,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_refjoinsel.clauselist",
							 "Estimates whole lists of join clauses by intercepting clauselist_selectivity_ext().",
							 "Has no effect if the interception could not be installed.",
							 &rjs_clauselist,
							 true,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_refjoinsel.multicolumn",
							 "Estimates join clauses between two relations together, from multi-column MCV statistics.",
							 NULL,
							 &rjs_multicolumn,
							 true,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomIntVariable("pg_refjoinsel.count_limit",
							"Maximum number of index entries counted per probed value.",
							"A probe that finds its value goes on to count the rows behind it, "
							"so that a found value brings its own number of partners instead of "
							"the average. Zero only checks that the value exists.",
							&rjs_count_limit,
							1000,
							0, 100000,
							PGC_USERSET,
							0,
							NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_refjoinsel.read_values",
							 "Reads a small table on either side of a join and looks its own values up in the other side's index.",
							 "Applies to tables that may be read instead of probed (see scan_max_pages and scan_permanent), "
							 "with counting on; no MCV list is needed.",
							 &rjs_read_values,
							 true,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_refjoinsel.both_mcv",
							 "Probes one side's MCV list even when the other side has one too.",
							 "With counting on, the probed side is no longer taken to be uniform, so the "
							 "join need not be left to eqjoinsel().",
							 &rjs_both_mcv,
							 true,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomEnumVariable("pg_refjoinsel.log",
							 "Reports estimated joins in the server log, with the statement's queryId.",
							 "\"applied\" logs every join estimated here: the probed table, "
							 "index or sequential scan, and the selectivity next to the standard one; "
							 "\"verbose\" also logs the joins declined, with the reason.",
							 &rjs_log,
							 RJS_LOG_OFF,
							 rjs_log_options,
							 PGC_SUSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("pg_refjoinsel.log_timing",
							 "Adds the time each estimate took to its pg_refjoinsel.log line.",
							 NULL,
							 &rjs_log_timing,
							 true,
							 PGC_SUSET,
							 0,
							 NULL, NULL, NULL);

	MarkGUCPrefixReserved("pg_refjoinsel");

	rjs_prev_get_relation_info = get_relation_info_hook;
	get_relation_info_hook = rjs_get_relation_info;


	if (!rjs_detour_active)
	{
		const char *reason = NULL;

		if (rjs_detour_install(rjs_clauselist_detour, &reason))
			rjs_detour_active = true;
		else
		{
			rjs_detour_failure = reason;
			ereport(WARNING,
					(errmsg("pg_refjoinsel: clause-list estimation is not available: %s",
							reason)));
		}
	}
}
