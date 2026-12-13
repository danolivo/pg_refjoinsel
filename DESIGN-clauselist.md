# Estimating whole clause lists: design of the `master` branch

Status: prototype. The aim is to work out the method, not to make it
production-ready.

## 1. Why

The operator estimators of `main` see one clause at a time. A join on
several columns, such as a composite reference `(type, id)` or a multi-column
key, is estimated clause by clause, and the results are multiplied as if the
columns were independent. The planner has no hook on the level of a clause
list, and only vendor binaries are available where this matters, so the core
cannot be patched.

The branch intercepts `clauselist_selectivity_ext()` in the running binary.
The interception sees every clause list the planner estimates. It takes the
join clauses it can estimate better, estimates them, and passes the rest of
the list to the original function.

## 2. Interception (`rjs_detour.c`)

* `clauselist_selectivity()` is a two-instruction wrapper. In LTO builds
  every caller calls `clauselist_selectivity_ext()` directly, so the
  wrapper cannot be intercepted. The target is `_ext`.
* `_PG_init()` finds the target with `dlsym(RTLD_DEFAULT, ...)`. It
  decodes whole instructions from the entry until at least 14 bytes are
  covered, using a small x86-64 length decoder that knows only typical
  prologue instructions: `endbr64`, `push`/`pop` of a register,
  `mov`/`lea`/`sub`/`add`/`xor`/`test`/`cmp` with a ModRM operand,
  immediates, and an `fs:`/`gs:` prefix. An unknown opcode, a RIP-relative
  operand, or any branch makes it refuse, and then nothing is patched.
* The trampoline holds the stolen instructions followed by
  `jmp *0(%rip); .quad target+n`. The entry is overwritten with
  `jmp *0(%rip); .quad rjs_clauselist_detour` and padded with `nop`. The
  text page is made writable for the write and executable again after it.
* On any failure the module logs a WARNING once, and the clause-list path
  stays inactive. The operator estimators of `main` keep working.
* x86-64 Linux only. On other platforms the module builds, but the
  detour reports that it is unsupported.
* Patching is safe even while a frame of `_ext` is on the stack, which is
  the case when the library is loaded lazily during planning: no return
  address can point into the prologue.

Loading: `shared_preload_libraries` (patched once in the postmaster,
inherited by `fork()`), `session_preload_libraries`, or `LOAD`. The detour
needs no `CREATE EXTENSION` and no `ALTER OPERATOR`.

## 3. The detour

```
rjs_clauselist_detour(root, clauses, varRelid, jointype, sjinfo, use_ext)
```

The detour passes the whole list to the original unchanged when any of
these holds:

* `pg_refjoinsel.enable` or `pg_refjoinsel.clauselist` is off, or
  `max_probes = 0`;
* the detour is re-entered (a depth counter), or a binding-clause divisor is
  being computed (`rjs_divisor_depth > 0`);
* `use_extended_stats` is false (internal calls from `statext` /
  `dependencies` on single-relation subsets);
* `sjinfo` says SEMI or ANTI;
* the list has no candidate clause. This check is the fast path and must
  stay cheap.

**Candidate clause.** A `RestrictInfo`, not pseudoconstant, whose clause is
a binary `OpExpr` with plain Vars on both sides (`rjs_plain_var`, which
allows a binary-compatible `RelabelType`), from two different base relations
of this query level. The operator must have a btree equality strategy in
some opfamily, which is checked through `op_mergejoinable()` or
`get_op_btree_interpretation()`. The clause must not cross a semi/anti join
(`rjs_crosses_semijoin`). Neither Var may be nulled
(`varnullingrels == NULL`).

* With `varRelid != 0` (parameterized scan, index costing), one Var must
  belong to `varRelid` and the other to a different relation. Otherwise the
  clause is not a candidate.
* With `varRelid == 0` (join size), any two different base relations.

**Grouping.** Candidates are grouped by the unordered pair of relations
`{r1, r2}`, in canonical order with the lower varno first. Each group is
estimated on its own, and the estimates of all groups are multiplied with
the original's estimate of the remainder. The remainder is every
non-candidate clause and every candidate clause the module did not estimate.
The remainder is passed in its original order. If the remainder is empty,
its selectivity is 1.0 and the original is not called.

**Within a group:**

1. **Multi-column path** (`pg_refjoinsel.multicolumn = on`). It is tried
   first if the group has at least 2 clauses, or 1 clause and a usable test
   on another column of the statistics object (see below). If it applies,
   all clauses of the group are consumed.
2. **Per-column path.** Otherwise each clause of the group goes through the
   existing `rjs_pair_selectivity()`, with the same cache and the same rules
   as the operator estimators. A refined clause is consumed. A declined
   clause goes to the remainder.

## 4. Multi-column path

Group G: clauses `M.a_i op_i P.b_i`, i = 1..k. Which relation is M and
which is P is decided per orientation; both orientations are tried, M = r1
first, and the first that applies wins.

Requirements:

1. Every column of M and of P in the group is distinct, so that no column
   appears twice.
2. Every Var of the group is readable (`rjs_column_selectable`), the
   collation of each clause is deterministic, and `rjs_eclass_allows` holds
   for every clause.
3. P is probeable (`rjs_rel_is_probeable`).
4. M has, in `rel->statlist`, a statistics object of kind MCV
   (`STATS_EXT_MCV`, `inherit = rte->inh`) whose `keys` contain all
   `a_i`. Expression statistics are not used. If there are several, the
   one with the fewest keys wins, ties broken by the lowest OID.
5. P has a btree index, not partial and not hypothetical, whose key
   columns `0..m-1` are each either a `b_i` (each `b_i` exactly once, any
   order) or bound by `column = const` in P's restrictions
   (`rjs_const_scankey`). For each `b_i` the operator in "P.b_i op value"
   form (the commutator if needed) is in the column's opfamily with the
   equality strategy, and the collation matches. The prefix columns are not
   enumerated. Preference: the fewest constant-bound columns, then the
   lowest index OID.
6. `nd_M` and `nd_P`, the joint numbers of distinct values of `a_*` and
   `b_*` over the whole table, are known: from the ndistinct statistics
   for exactly that set of columns if available, otherwise the product of
   the per-column `get_variable_numdistinct()` values, clamped to
   `rel->tuples`. A default per-column estimate means the path does not
   apply. The product overestimates the number of combinations of
   correlated columns, and the containment tail then underestimates. So
   create the statistics of M as `(mcv, ndistinct)`.

**Tests on M.** For each restriction clause of M that `rjs_make_value_test`
accepts for some column `c` of the statistics object (group column or not),
the test is applied to dimension `c` of each MCV item. `same_sel` is the
product of the selectivities of those clauses. When `k = 1`, the path
requires at least one test on a non-group column. Otherwise the per-column
path, with its own per-column MCV list, is better.

**Items.** The list is `statext_mcv_load(statOid, inh)`, most frequent
first. Items are taken in order. Up to `RJS_FILTER_FACTOR * max_probes`
items are examined, and up to `max_probes` items are probed.

* An item that fails a test is excluded: `nexcluded++`,
  `mass_excluded += freq`.
* An item with NULL in some group column cannot match. It is excluded the
  same way.
* Otherwise the item is probed: its group-column values are projected onto
  P's index scan keys. Items that project to the same tuple of group
  values (the object has more columns than the group) are probed once.
  Their frequencies are summed, and their count goes into
  `nprobed`/`nfound` as one value.

Probing uses `SnapshotNonVacuumable` with the same visited-pages limit as
`main`. All group columns are bound in one descent, along with the
constant-bound columns.

**Formula.** This is the per-column formula of `rjs_compute_selectivity`
with joint quantities:

```
nullM   = 1 - prod(1 - nullfrac(a_i))
nullP   = 1 - prod(1 - nullfrac(b_i))
avail   = 1 - nullM;  if tests exist: avail = min(same_sel, max(avail - mass_excluded, 0))
ndM'    = nd_M, scaled by rjs_subset_ndistinct(nd_M, tuplesM, nongroup_sel)
          if tests on non-group columns exist (nongroup_sel = their selectivity)
ndP_c   = rjs_subset_ndistinct(nd_P, tuplesP, const_sel)
selec   = rjs_compute_selectivity(probe, minfreq, ndM', avail,
                                  nd_P, ndP_c, ndP_c, nullP,
                                  divisor = (tests ? same_sel : 1))
```

`minfreq` is the frequency of the rarest item of the list, as in `main`. The tail rules
(containment, or extrapolation when `pg_refjoinsel.tail = extrapolate`) and
the floor are the same as in `main`.

**Cache.** The key is (root, varno M, varno P, k, sorted `(attM, attP,
opno, collation)`, up to `RJS_MAX_GROUP` = 8 clauses). Larger groups do
not use the multi-column path. The value is `applied` and `selec`. The same
group gives the same number in join mode and in parameterized mode.

## 5. Consistency

For a parameterized path on R with the outer side O, the rows per probe are
`R.tuples * sel_G * orig(R's restrictions)`. The join size is
`|O'| * |R'| * sel_G`, so both use the same `sel_G`. Index costing
(`btcostestimate`, `genericcostestimate`) calls `_ext` with `varRelid = R`
and the index clauses only, which can be a subset of the group. It then gets
the estimate of that subset, which is what it asks for.

## 6. GUCs

| GUC | default | meaning |
|---|---|---|
| `pg_refjoinsel.clauselist` | on | use the detour (no effect if the patch failed) |
| `pg_refjoinsel.multicolumn` | on | try the multi-column path |

The existing GUCs (`enable`, `max_probes`, `max_prefix_values`, `tail`,
`trace`) keep their meaning. `trace` also reports groups:

```
pg_refjoinsel: group m(a, b) = p(x, y): statistics s_m, index p_xy: probed N, found F, ndistinct NDM / NDP
pg_refjoinsel: group m(a, b) = p(x, y): multicolumn not applied (<reason>)
```

The relation names are those of the tables. A column list is in the order
of the sorted group clauses. `NDM` is the number of distinct values of M
after the scaling for conditions on non-group columns. The second line is
not printed for single-clause groups, or when no MCV statistics covers the
columns, which is the usual case. At `client_min_messages = debug1`, a DEBUG
line shows every input of the formula.

## 7. Decisions taken without the author (to revisit)

* The detour lives in the extension itself (`rjs_detour.c`) and does not
  depend on `pg_clsel_detour`.
* A length decoder for prologue instructions, instead of a fixed byte
  pattern, so that the same module works on `-O0` assert builds and on
  `-O2 -flto` vendor builds.
* The operator-estimator path of `main` is kept unchanged. The old
  regression tests run with `pg_refjoinsel.clauselist = off`. New tests
  cover the detour.
* Semi and anti joins are left to the core, as in `main`.
* The multi-column path does not enumerate prefix columns. Composite
  references are covered when both of their columns are in the join, and,
  through tests on non-group columns of the statistics object, when the type
  column is fixed by a constant on the M side.
