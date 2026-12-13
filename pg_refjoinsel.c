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
 * up in a btree index of the other side.  The number of lookups is bounded
 * and the table itself is never scanned.  The result corrects the join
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

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/stratnum.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/visibilitymap.h"
#include "catalog/pg_am.h"
#include "catalog/pg_class.h"
#include "catalog/pg_statistic.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "lib/ilist.h"
#include "miscadmin.h"
#include "nodes/nodeFuncs.h"
#include "nodes/pathnodes.h"
#include "optimizer/optimizer.h"
#include "optimizer/paths.h"
#include "parser/parsetree.h"
#include "storage/bufmgr.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/selfuncs.h"
#include "utils/snapmgr.h"

#if PG_VERSION_NUM < 180000
#error "pg_refjoinsel requires PostgreSQL 18 or later"
#endif

PG_MODULE_MAGIC_EXT(.name = "pg_refjoinsel", .version = "1.0");

PG_FUNCTION_INFO_V1(pg_refjoinsel_restrict);
PG_FUNCTION_INFO_V1(pg_refjoinsel_join);

/*
 * Give up probing once this many heap pages have been visited without
 * finding a visible tuple.  Same value and same purpose as
 * VISITED_PAGES_LIMIT in get_actual_variable_endpoint().
 */
#define RJS_VISITED_PAGES_LIMIT 100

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

/* GUC variables */
static bool rjs_enable = true;
static int	rjs_max_probes = 32;
static int	rjs_tail = RJS_TAIL_EXTRAPOLATE;
static bool rjs_trace = false;

/*
 * Cache of probe results.
 *
 * A join clause is estimated many times while one query is planned: once
 * per candidate join relation, and once per index path and parameterization
 * as a restriction.  The result of the probes is a property of the two
 * columns, so it is computed once and kept for the rest of the planning.
 *
 * There is one cache per PlannerGlobal.  Its memory context is a child of
 * the planner's context, so it goes away with the planning data.  The reset
 * callback unlinks the cache then, which is what makes it safe to identify
 * a planner run by the address of its PlannerGlobal.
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
	HTAB	   *htab;
	MemoryContextCallback callback;
} RjsCache;

static dlist_head rjs_caches = DLIST_STATIC_INIT(rjs_caches);

/* Result of probing the MCV values of one column in the other's index */
typedef struct RjsProbe
{
	int			nprobed;		/* MCV values looked up */
	int			nfound;			/* ... of which have a partner */
	double		mass_probed;	/* sum of frequencies of the probed values */
	double		mass_found;		/* sum of frequencies of the found values */
	Oid			indexoid;		/* index used, for the trace message */
} RjsProbe;

#define RjsIndexCollMatches(idxcoll, exprcoll) \
	((idxcoll) == InvalidOid || (idxcoll) == (exprcoll))


/*
 * Memory context callback: the planner's context is being reset or
 * deleted, so forget the cache that lived in it.
 */
static void
rjs_cache_reset_callback(void *arg)
{
	RjsCache   *cache = (RjsCache *) arg;

	dlist_delete(&cache->node);
}

/*
 * Find or create the cache for the planner run that 'root' belongs to.
 * Returns NULL if there is nowhere to keep it.
 */
static RjsCache *
rjs_get_cache(PlannerInfo *root)
{
	dlist_iter	iter;
	MemoryContext cxt;
	RjsCache   *cache;
	HASHCTL		ctl;

	if (root->glob == NULL || root->planner_cxt == NULL)
		return NULL;

	dlist_foreach(iter, &rjs_caches)
	{
		cache = dlist_container(RjsCache, node, iter.cur);
		if (cache->glob == root->glob)
			return cache;
	}

	cxt = AllocSetContextCreate(root->planner_cxt,
								"pg_refjoinsel cache",
								ALLOCSET_SMALL_SIZES);
	cache = (RjsCache *) MemoryContextAllocZero(cxt, sizeof(RjsCache));
	cache->glob = root->glob;

	ctl.keysize = sizeof(RjsKey);
	ctl.entrysize = sizeof(RjsEntry);
	ctl.hcxt = cxt;
	cache->htab = hash_create("pg_refjoinsel cache", 16, &ctl,
							  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

	cache->callback.func = rjs_cache_reset_callback;
	cache->callback.arg = cache;
	MemoryContextRegisterResetCallback(cxt, &cache->callback);
	dlist_push_head(&rjs_caches, &cache->node);

	return cache;
}

/*
 * If 'node' is a plain column of a base relation of this query level,
 * possibly under a binary-compatible relabeling, return the Var.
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
		var->varno >= root->simple_rel_array_size ||
		var->varattno <= 0)
		return NULL;

	return var;
}

/*
 * Can the index of 'rel' be probed for values of this relation?  Only
 * ordinary tables read by themselves qualify: an inheritance parent stands
 * for its children too, and its own index does not cover them.
 */
static bool
rjs_rel_is_probeable(PlannerInfo *root, RelOptInfo *rel)
{
	RangeTblEntry *rte;

	if (rel == NULL || rel->reloptkind != RELOPT_BASEREL)
		return false;

	rte = planner_rt_fetch(rel->relid, root);
	if (rte->rtekind != RTE_RELATION || rte->inh)
		return false;
	if (rte->relkind != RELKIND_RELATION && rte->relkind != RELKIND_MATVIEW)
		return false;

	return true;
}

/*
 * Look for "indexcol = Const" among the restriction clauses of the
 * relation.  On success, fill the scan key for that index column.
 *
 * This is what lets an index be probed when the join column is not its
 * first column but everything before it is fixed by the query.
 */
static bool
rjs_const_scankey(RelOptInfo *rel, IndexOptInfo *index, int indexcol,
				  ScanKey skey)
{
	ListCell   *lc;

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
		return true;
	}

	return false;
}

/*
 * Choose an index of 'rel' in which values of the column 'node' can be
 * looked up with the operator 'opno' ("column opno value"), and build the
 * scan keys.
 *
 * The column must be a key column of a btree index, and every index column
 * before it must be bound to a constant by the query.  A lookup is then a
 * single descent of the tree.  We never leave a leading column unbound:
 * that would turn the lookup into a skip scan or a full index scan, whose
 * cost is not bounded.
 *
 * On success returns the index, sets *nkeys, and leaves the scan key of the
 * probed column (the last one) to be completed with the value.
 */
static IndexOptInfo *
rjs_choose_index(RelOptInfo *rel, Node *node, Oid opno, Oid collation,
				 ScanKeyData *skeys, int *nkeys)
{
	IndexOptInfo *best = NULL;
	ListCell   *lc;

	foreach(lc, rel->indexlist)
	{
		IndexOptInfo *index = (IndexOptInfo *) lfirst(lc);
		ScanKeyData keys[INDEX_MAX_KEYS];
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

		/* Prefer the index that needs the fewest leading columns */
		if (best != NULL && pos >= *nkeys - 1)
			continue;

		if (!RjsIndexCollMatches(index->indexcollations[pos], collation))
			continue;
		if (get_op_opfamily_strategy(opno, index->opfamily[pos]) !=
			BTEqualStrategyNumber)
			continue;

		/* Every leading column must be fixed by a constant */
		for (i = 0; i < pos; i++)
		{
			if (!rjs_const_scankey(rel, index, i, &keys[i]))
				break;
		}
		if (i < pos)
			continue;

		op_input_types(opno, &lefttype, &righttype);
		ScanKeyEntryInitialize(&keys[pos],
							   0,
							   pos + 1,
							   BTEqualStrategyNumber,
							   righttype,
							   index->indexcollations[pos],
							   get_opcode(opno),
							   (Datum) 0);

		memcpy(skeys, keys, sizeof(ScanKeyData) * (pos + 1));
		*nkeys = pos + 1;
		best = index;

		if (pos == 0)
			break;				/* cannot do better */
	}

	return best;
}

/*
 * Look up the most frequent values of one column in an index of the other
 * relation.
 *
 * 'values' and 'freqs' are the MCV list, most frequent first.  The last
 * scan key is the one that takes the value.
 *
 * Visibility is checked like get_actual_variable_endpoint() does it: with
 * SnapshotNonVacuumable, which accepts everything that is not known dead,
 * and with a limit on the heap pages visited in vain.  When the limit is
 * hit we stop; the value being looked up then counts as not probed.
 */
static void
rjs_probe_index(Oid heapoid, IndexOptInfo *index,
				ScanKeyData *skeys, int nkeys,
				Datum *values, float4 *freqs, int nvalues,
				RjsProbe *probe)
{
	MemoryContext tmpcontext;
	MemoryContext oldcontext;
	Relation	heapRel;
	Relation	indexRel;
	TupleTableSlot *slot;
	SnapshotData snapshot;
	IndexScanDesc scan;
	Buffer		vmbuffer = InvalidBuffer;
	BlockNumber last_heap_block = InvalidBlockNumber;
	int			nvisited = 0;
	bool		giveup = false;
	int			i;

	memset(probe, 0, sizeof(RjsProbe));
	probe->indexoid = index->indexoid;

	tmpcontext = AllocSetContextCreate(CurrentMemoryContext,
									   "pg_refjoinsel probe",
									   ALLOCSET_DEFAULT_SIZES);
	oldcontext = MemoryContextSwitchTo(tmpcontext);

	/* The planner already holds locks on both relations */
	heapRel = table_open(heapoid, NoLock);
	indexRel = index_open(index->indexoid, NoLock);

	/* Another session's temporary table cannot be read at all */
	if (RELATION_IS_OTHER_TEMP(heapRel))
		goto done;

	slot = table_slot_create(heapRel, NULL);
	InitNonVacuumableSnapshot(snapshot, GlobalVisTestFor(heapRel));
	scan = index_beginscan(heapRel, indexRel, &snapshot, NULL, nkeys, 0);

	for (i = 0; i < nvalues && !giveup; i++)
	{
		ItemPointer tid;
		bool		found = false;

		CHECK_FOR_INTERRUPTS();

		skeys[nkeys - 1].sk_argument = values[i];
		index_rescan(scan, skeys, nkeys, NULL, 0);

		while ((tid = index_getnext_tid(scan, ForwardScanDirection)) != NULL)
		{
			BlockNumber block = ItemPointerGetBlockNumber(tid);

			if (VM_ALL_VISIBLE(heapRel, block, &vmbuffer))
			{
				found = true;
				break;
			}
			if (index_fetch_heap(scan, slot))
			{
				ExecClearTuple(slot);
				found = true;
				break;
			}

			/* No visible tuple behind this index entry, try the next one */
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

		if (giveup)
			break;

		probe->nprobed++;
		probe->mass_probed += freqs[i];
		if (found)
		{
			probe->nfound++;
			probe->mass_found += freqs[i];
		}
	}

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

/*
 * Turn the probe result into a join selectivity.
 *
 * M is the side with the MCV list, P the probed side.  P has no MCV list,
 * so each of its ndP distinct values is taken to hold (1 - nullP) / ndP of
 * its rows.  The selectivity is the sum over values of freqM(v) * freqP(v):
 *
 *	 - probed values that were found contribute their exact frequency in M;
 *	 - probed values that were not found contribute nothing;
 *	 - the rest of M (MCV values not probed and everything outside the MCV
 *	   list) has total frequency 'rest' spread over ndM - nprobed values, of
 *	   which a fraction 'match' is assumed to have a partner in P.
 *
 * With no information, 'match' is what eqjoinsel() assumes: the smaller set
 * of remaining values is contained in the larger one.  In 'extrapolate'
 * mode it is further limited by the hit ratio seen in the probes, with one
 * pseudo-hit added so that a handful of misses does not zero the estimate.
 *
 * With zero probes this is exactly eqjoinsel's 1 / max(ndM, ndP) formula.
 */
static Selectivity
rjs_compute_selectivity(const RjsProbe *probe,
						double ndM, double nullM,
						double ndP, double nullP)
{
	double		rest;
	double		ndM_rest;
	double		ndP_rest;
	double		match;
	Selectivity selec;

	ndM = Max(ndM, 1.0);
	ndP = Max(ndP, 1.0);

	rest = Max(1.0 - nullM - probe->mass_probed, 0.0);
	ndM_rest = Max(ndM - probe->nprobed, 0.0);
	ndP_rest = Max(ndP - probe->nfound, 0.0);

	if (ndP_rest <= 0.0)
		match = 0.0;			/* every value of P is already matched */
	else if (ndM_rest <= ndP_rest)
		match = 1.0;
	else
		match = ndP_rest / ndM_rest;

	if (rjs_tail == RJS_TAIL_EXTRAPOLATE)
	{
		double		hit = (probe->nfound + 1.0) / (probe->nprobed + 1.0);

		match = Min(match, hit);
	}

	selec = (1.0 - nullP) / ndP * (probe->mass_found + rest * match);
	CLAMP_PROBABILITY(selec);

	return selec;
}

static double
rjs_nullfrac(VariableStatData *vardata)
{
	if (!HeapTupleIsValid(vardata->statsTuple))
		return 0.0;
	return ((Form_pg_statistic) GETSTRUCT(vardata->statsTuple))->stanullfrac;
}

static void
rjs_trace_skip(PlannerInfo *root, Var *var1, Var *var2, const char *reason)
{
	if (!rjs_trace)
		return;

	ereport(NOTICE,
			(errmsg("pg_refjoinsel: %s.%s = %s.%s: not applied (%s)",
					get_rel_name(planner_rt_fetch(var1->varno, root)->relid),
					get_attname(planner_rt_fetch(var1->varno, root)->relid,
								var1->varattno, false),
					get_rel_name(planner_rt_fetch(var2->varno, root)->relid),
					get_attname(planner_rt_fetch(var2->varno, root)->relid,
								var2->varattno, false),
					reason)));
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
	AttStatsSlot sslot1;
	AttStatsSlot sslot2;
	AttStatsSlot *sslotM;
	bool		have_mcv1 = false;
	bool		have_mcv2 = false;
	bool		applied = false;
	const char *reason = NULL;
	Node	   *nodeP;
	Oid			opnoP;
	IndexOptInfo *index;
	ScanKeyData skeys[INDEX_MAX_KEYS];
	int			nkeys = 0;
	RjsProbe	probe;
	bool		isdefault;
	double		ndM;
	double		ndP;

	memset(&sslot1, 0, sizeof(sslot1));
	memset(&sslot2, 0, sizeof(sslot2));

	examine_variable(root, node1, 0, &vardata1);
	examine_variable(root, node2, 0, &vardata2);

	if (!rjs_rel_is_probeable(root, vardata1.rel) ||
		!rjs_rel_is_probeable(root, vardata2.rel))
	{
		/* No trace: the columns may not even belong to tables */
		goto cleanup;
	}

	/*
	 * The MCV values of one table are used to look into the other one, and
	 * the outcome shows in the row estimates.  Insist on the right to read
	 * both columns in full, so that nothing is revealed that the user could
	 * not have found out with a query.
	 */
	if (!vardata1.acl_ok || !vardata2.acl_ok)
	{
		reason = "no privilege to read the columns";
		goto cleanup;
	}

	if (HeapTupleIsValid(vardata1.statsTuple))
		have_mcv1 = get_attstatsslot(&sslot1, vardata1.statsTuple,
									 STATISTIC_KIND_MCV, InvalidOid,
									 ATTSTATSSLOT_VALUES | ATTSTATSSLOT_NUMBERS);
	if (HeapTupleIsValid(vardata2.statsTuple))
		have_mcv2 = get_attstatsslot(&sslot2, vardata2.statsTuple,
									 STATISTIC_KIND_MCV, InvalidOid,
									 ATTSTATSSLOT_VALUES | ATTSTATSSLOT_NUMBERS);

	if (have_mcv1 == have_mcv2)
	{
		/* eqjoinsel() matches the two lists itself, or has nothing to use */
		reason = have_mcv1 ? "MCV list on both sides" : "no MCV list";
		goto cleanup;
	}

	if (have_mcv1)
	{
		/* Side 2 is probed: need the operator in "column2 op value" form */
		vardataM = &vardata1;
		vardataP = &vardata2;
		sslotM = &sslot1;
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
		sslotM = &sslot2;
		nodeP = node1;
		opnoP = opno;
	}

	if (sslotM->nvalues <= 0 || sslotM->nvalues != sslotM->nnumbers)
	{
		reason = "no MCV list";
		goto cleanup;
	}

	index = rjs_choose_index(vardataP->rel, nodeP, opnoP, collation,
							 skeys, &nkeys);
	if (index == NULL)
	{
		reason = "no usable index";
		goto cleanup;
	}

	rjs_probe_index(planner_rt_fetch(vardataP->rel->relid, root)->relid,
					index, skeys, nkeys,
					sslotM->values, sslotM->numbers,
					Min(sslotM->nvalues, rjs_max_probes),
					&probe);
	if (probe.nprobed == 0)
	{
		reason = "no value could be probed";
		goto cleanup;
	}

	ndM = get_variable_numdistinct(vardataM, &isdefault);
	ndP = get_variable_numdistinct(vardataP, &isdefault);

	*selec = rjs_compute_selectivity(&probe,
									 ndM, rjs_nullfrac(vardataM),
									 ndP, rjs_nullfrac(vardataP));
	applied = true;

	if (rjs_trace)
	{
		Var		   *varM = have_mcv1 ? var1 : var2;
		Oid			relM = planner_rt_fetch(varM->varno, root)->relid;

		ereport(NOTICE,
				(errmsg("pg_refjoinsel: %s.%s in index %s: probed %d, found %d",
						get_rel_name(relM),
						get_attname(relM, varM->varattno, false),
						get_rel_name(probe.indexoid),
						probe.nprobed, probe.nfound)));
	}

cleanup:
	if (!applied && reason != NULL)
		rjs_trace_skip(root, var1, var2, reason);

	free_attstatsslot(&sslot1);
	free_attstatsslot(&sslot2);
	ReleaseVariableStats(vardata1);
	ReleaseVariableStats(vardata2);

	return applied;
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
			return false;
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

	applied = rjs_compute(root, opno, collation,
						  left, lvar, right, rvar, &result);

	/* Enter the result only now: the computation may throw an error */
	entry = (RjsEntry *) hash_search(cache->htab, &key, HASH_ENTER, &found);
	entry->applied = applied;
	entry->selec = result;

	*selec = result;
	return applied;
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
	JoinType	jointype = (JoinType) PG_GETARG_INT16(3);
	Oid			collation = PG_GET_COLLATION();
	Selectivity selec;
	Datum		base;

	base = DirectFunctionCall5Coll(eqjoinsel, collation,
								   PG_GETARG_DATUM(0),
								   PG_GETARG_DATUM(1),
								   PG_GETARG_DATUM(2),
								   PG_GETARG_DATUM(3),
								   PG_GETARG_DATUM(4));

	if (!rjs_enable || rjs_max_probes <= 0)
		PG_RETURN_DATUM(base);

	/*
	 * Semi and anti joins ask a different question (what fraction of the
	 * outer rows has a partner), which eqjoinsel() answers with a different
	 * formula.  Leave them alone.
	 */
	if (jointype != JOIN_INNER &&
		jointype != JOIN_LEFT &&
		jointype != JOIN_FULL)
		PG_RETURN_DATUM(base);

	if (list_length(args) != 2)
		PG_RETURN_DATUM(base);

	if (rjs_pair_selectivity(root, operator, collation,
							 (Node *) linitial(args), (Node *) lsecond(args),
							 &selec))
		PG_RETURN_FLOAT8((float8) selec);

	PG_RETURN_DATUM(base);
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
	Datum		base;
	Var		   *lvar;
	Var		   *rvar;

	base = DirectFunctionCall4Coll(eqsel, collation,
								   PG_GETARG_DATUM(0),
								   PG_GETARG_DATUM(1),
								   PG_GETARG_DATUM(2),
								   PG_GETARG_DATUM(3));

	if (!rjs_enable || rjs_max_probes <= 0)
		PG_RETURN_DATUM(base);

	if (varRelid == 0 || list_length(args) != 2)
		PG_RETURN_DATUM(base);

	/* One side must belong to varRelid, the other to a different relation */
	lvar = rjs_plain_var(root, (Node *) linitial(args));
	rvar = rjs_plain_var(root, (Node *) lsecond(args));
	if (lvar == NULL || rvar == NULL ||
		((int) lvar->varno == varRelid) == ((int) rvar->varno == varRelid))
		PG_RETURN_DATUM(base);

	if (rjs_pair_selectivity(root, operator, collation,
							 (Node *) linitial(args), (Node *) lsecond(args),
							 &selec))
		PG_RETURN_FLOAT8((float8) selec);

	PG_RETURN_DATUM(base);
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
							0, 10000,
							PGC_USERSET,
							0,
							NULL, NULL, NULL);

	DefineCustomEnumVariable("pg_refjoinsel.tail",
							 "How to estimate the values that were not probed.",
							 "\"containment\" keeps the planner's assumption that the smaller "
							 "set of values is contained in the larger one; \"extrapolate\" "
							 "additionally applies the hit ratio of the probes.",
							 &rjs_tail,
							 RJS_TAIL_EXTRAPOLATE,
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

	MarkGUCPrefixReserved("pg_refjoinsel");
}
