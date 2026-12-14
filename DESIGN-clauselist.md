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
needs no `CREATE EXTENSION` and no `ALTER OPERATOR`. Prefer
`shared_preload_libraries`. When the library is loaded lazily, during the
planning of the first query that uses an attached operator, that query is
planned with a mix of core and detour estimates. For an A/B comparison,
preload the library on both sides and set `pg_refjoinsel.clauselist = off`
for the baseline.

**Never put a breakpoint or a uprobe on `clauselist_selectivity_ext()`
while the patch is in place**: no gdb `break`, no `perf probe`, no
bpftrace. The jump reads its target address as data from the patched
bytes. An `int3` written into them sends it to a garbage address; a uprobe
single-steps the original first instruction from the file and then runs
into the middle of the jump. Every backend crashes or corrupts memory; this
was reproduced with gdb. Probe `rjs_clauselist_detour()` instead. If a
probe is already there when the library loads (`0xCC` at the entry), the
module refuses to patch.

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
* `sjinfo` says SEMI or ANTI. The decision follows `sjinfo->jointype`,
  as in `eqjoinsel()`, and not the `jointype` argument:
  `compute_semi_anti_join_factors()` asks with `JOIN_SEMI` and the sjinfo
  of an inner join, and must get the inner-join answer;
* `varRelid == 0` and `sjinfo == NULL`, which the original treats as
  restriction semantics;
* the list has no candidate clause. This check is the fast path and must
  stay cheap.

**Candidate clause.** A `RestrictInfo`, not pseudoconstant, not marked
redundant (`norm_selec > 1`), with `mergeopfamilies != NIL`, whose operator
has `eqjoinsel` (or our own `pg_refjoinsel_join`) as its join estimator, whose
clause is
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
* Both relations are partitions or inheritance children (partitionwise
  join), or neither is. A child joined to a parent is declined. Otherwise the
  parameterized scan of the child would be refined, once per child, while
  the size of the join with the parent, which is not probeable, would not.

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
   all clauses of the group are consumed. If not, it is tried on the subsets
   of the group that one MCV statistics object of either side covers,
   largest first (a composite reference joined together with a data
   separator, for example). The first subset that applies is consumed, and
   the rest of the group goes on to step 2.
2. **Per-column path.** Otherwise each clause of the group goes through the
   existing `rjs_pair_selectivity()`, with the same cache and the same rules
   as the operator estimators. A refined clause is consumed. A declined
   clause goes to the remainder.

## 4. Multi-column path

Group G: clauses `M.a_i op_i P.b_i`, i = 1..k. Both orientations are
tried. If both apply, the one whose MCV list measures the larger share of
the rows that can reach the join (`mass_passing / avail`) wins. On an exact
tie the result is the geometric mean of the two selectivities. Self-joins
through the same statistics object no longer get there: rule 6 below
declines them. So the result does not
depend on the order of the relations in the query.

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
   enumerated. Preference, as in `main`: the most constant-bound columns,
   then the lowest index OID.
6. P is uniform on its group columns as far as we know. If P has MCV
   statistics covering them, or a per-column MCV list on every one of
   them, as in a self-join or a many-to-many join, and no unique index has
   all its key columns among them, the orientation is declined ("MCV
   statistics on both sides"). One group column without a list is enough
   to rule out heavy combinations, because a combination is never more
   frequent than any of its values. The formula
   takes every combination of P to be equally frequent, and with a skewed
   P it underestimated 20 to 50 times in the tests. If both orientations
   are declined, the per-column path normally declines too (MCV lists on
   both sides), and the core estimate stands, as in `main`.
7. `nd_M` and `nd_P`, the joint numbers of distinct values of `a_*` and
   `b_*` over the whole table, are known. They come from, in this order:
   `rel->tuples * prod(1 - nullfrac)` over the key columns, if a unique,
   non-partial index has all its key columns among those columns (rows
   with a NULL key are not one of the values; not used for inheritance
   parents); the item of ndistinct statistics whose attribute
   set equals those columns, if any (it wins over per-column defaults);
   otherwise the product of
   the per-column `get_variable_numdistinct()` values, clamped to
   `rel->tuples`. A default per-column estimate means the path does not
   apply. The product overestimates the number of combinations of
   correlated columns, and the containment tail then underestimates. So
   create the statistics of M as `(mcv, ndistinct)`.

**Tests on M.** For each restriction clause of M that `rjs_make_value_test`
accepts for some column `c` of the statistics object (group column or not),
the test is applied to dimension `c` of each MCV item. `same_sel` is
`clauselist_selectivity()` over the clauses used as tests, and
`nongroup_sel` the same over those on non-group columns. That is how the
planner computes M's own rows, with extended statistics and range pairs, so
the divisor cancels what it applies to M. When `k = 1`, the path
requires at least one test on a non-group column. Otherwise the per-column
path, with its own per-column MCV list, is better.

**Items.** The list is `statext_mcv_load(statOid, inh)`, most frequent
first. Items are taken in order. Up to `RJS_FILTER_FACTOR * max_probes`
items are examined, and up to `max_probes` items are probed.

* An item with NULL in some group column cannot match. It is skipped before
  the tests: its mass is already outside `avail`, and NULL is not one of the
  `nd_M` values, so it counts neither in `mass_excluded` nor in
  `nexcluded`.
* An item that fails a test: `mass_excluded += freq`. `nexcluded++` only if
  a test on a group column failed, because values excluded by non-group
  tests are accounted for by scaling `ndM`.
* An item that passes adds its frequency to `mass_passing`.
* Otherwise the item is probed: its group-column values are projected onto
  P's index scan keys. Items that project to the same tuple of group
  values (the object has more columns than the group) are probed once.
  Their frequencies are summed, and their count goes into
  `nprobed`/`nfound` as one value. Equality is binary (`datumIsEqual`).
  Once `max_probes` values are chosen, the rest of the window is still
  scanned, but only to merge items into the chosen values and to count
  excluded mass. `nexcluded` counts only up to that point.

Probing uses `SnapshotNonVacuumable` with the same visited-pages limit as
`main`. All group columns are bound in one descent, along with the
constant-bound columns.

**Formula.** This is the per-column formula of `rjs_compute_selectivity`
with joint quantities:

```
nullM   = 1 - prod(1 - nullfrac(a_i))
nullP   = 1 - prod(1 - nullfrac(b_i))
avail   = 1 - nullM
if tests exist:
    notnull_sel = min(same_sel,
                      clauselist_selectivity(tested clauses + IS NOT NULL, as
                                             RestrictInfos, on each group column
                                             that has no test and has NULLs))
    avail = min(notnull_sel, max(avail - mass_excluded, 0))
avail   = max(avail, mass_passing)
ndM'    = nd_M, scaled by rjs_subset_ndistinct(nd_M, tuplesM, nongroup_sel)
          if tests on non-group columns exist (nongroup_sel = their selectivity)
ndP_c   = rjs_subset_ndistinct(nd_P, tuplesP, const_sel)
selec   = rjs_compute_selectivity(probe, minfreq, ndM', avail,
                                  nd_P, ndP_c, ndP_c, nullP,
                                  divisor = (tests ? same_sel : 1))
```

`minfreq` is the frequency of the rarest item of the list, as in `main`.
`F / divisor` is clamped at 1: no more rows of M can have a partner than
the planner expects M to have. `avail` can be raised to the MCV mass, which
may exceed the planner's estimate of M. The tail rules
(containment, or extrapolation when `pg_refjoinsel.tail = extrapolate`) and
the floor are the same as in `main`.

**Counts.** Without counts every partner brings `(1 - nullP) / ndP_c` of
P's part, its average. With `pg_refjoinsel.count_limit > 0` a probe that
finds its value counts the index entries for it (all enumerated
combinations, entries on pages that are not all-visible sampled in the heap), and both paths
use

```
rows    = tuplesP * const_sel                 the part of P the lookups see
avgrows = (1 - nullP) / ndP_c * rows
count_v = entries on all-visible pages
          + other entries * (live share of a random sample of 16)
          a count that hit count_limit is raised to avgrows if that is larger
mean    = (sum(count_v) + 1 * avgrows) / (ncounted + 1)
found   = sum(freq_v * count_v) over counted v
          + (mass_found - mass_counted) * mean        found but not counted
          scaled by F / mass_found if larger than F
rem     = max((rows * (1 - nullP) - sum of the found counts)
              / max(ndP_c - nfound, 1), 1)
share   = (mcv_mass - mass_probed) / rest             MCV values not probed
J       = found + max(F - mass_found, 0) * (share * mean + (1 - share) * rem)
selec   = J / (F * rows) * F / divisor   (F / divisor clamped at 1 here)
```

With no counts `J / (F * rows)` is `(1 - nullP) / ndP_c`, the old formula.
The MCV values of M that were not probed take the counted values' mean
rather than P's average: they come from the same population, and the keys a
query brings are a biased sample of P. Values outside M's list are another
population; they get what P leaves once the found values are taken out. A
count cut short by the budget (`8 * count_limit` entries per call) is
dropped, and that value and the ones after it are found but not counted.

**Cache.** The key is (root, varno M, varno P, k, sorted `(attM, attP,
opno, collation)`, up to `RJS_MAX_GROUP` = 8 clauses). Larger groups do
not use the multi-column path. The value is `applied` and `selec`. The same
group gives the same number in join mode and in parameterized mode.

## 4a. Reading a small probed side

Both paths need a btree index on the probed side P. The case they missed
most often is a small table without one: an application fills a temporary
table with a few dozen keys (frequently the most frequent values of a large
table) and joins it, unindexed, to that table. ANALYZE of such a table gives
no MCV list, as every key is unique, and eqjoinsel() falls back on
1/max(nd1, nd2). On the test stand one such join was estimated at 29
thousand rows instead of 1.9 million, and the plan chosen on that number
sorted the whole input instead of hashing it. In one logged run, three
quarters of the equality conditions between a permanent table and a
temporary table of at most 100 rows had no index usable on the temporary
side (none at all, or the join column not leading).

**Counted values are cached** per planner run (`RjsCache.counttab`, keyed by
two hashes of the index, `count_limit` and every scan key argument), so the
branches of a UNION ALL and the several paths reaching the same register do
not look the same value up twice. The entries on pages that are not
all-visible are collected during the scan, and a random sample of 16 is
checked afterwards in block order, by reading the heap page and searching it
(`heap_hot_search_buffer`) rather than through the index scan's heap fetch,
which would prune the page during planning.

**When.** P has no usable index, is a temporary table of this session (or
any table with `scan_permanent = on`), and has at most `scan_max_pages`
pages by `RelationGetNumberOfBlocks()`. `relP->pages` is not used: for a
table never vacuumed or analyzed it is the planner's guess of at least 10
pages. There must be an active snapshot, and the session must not be in
parallel mode (a temporary table cannot be read there). The join operator
must pass `op_hashjoinable()` for P's type, which also checks the element
types of arrays and records, and its equality and hash functions must be
immutable (and equality strict).

**Reading.** `table_beginscan_strat()` without a ring and without
synchronized scanning, under `GetActiveSnapshot()`: the snapshot the
planner runs under, so the pass sees what the query will see, including rows
inserted earlier in the transaction. Simple conditions of the query on
single columns of P (the same forms as the tests on M, and only on columns
the user may read in full) are applied to the rows; other conditions are
taken to be independent, as the planner takes them. Every row is processed
in a memory context reset after it. A key stored out of line or compressed
makes the pass give up, as does a set of more than 100000 distinct
combinations.

**Matching.** P's combinations go into a hash table with their row counts,
hashed with the left hash function of each join operator; the MCV values of
M are hashed with the right one and compared with the operator's function,
as a hash join compares. Entries are deduplicated by their bytes, so values
equal under the operator but stored differently (numeric 1.0 and 1.00,
float -0 and 0) may be separate entries: a lookup adds up every entry of the
chain that the operator calls equal. All MCV values (or extended MCV items)
that pass M's conditions are looked up; `max_probes` does not limit them
(but `max_probes = 0` still turns the whole refinement off), and
extended MCV items are not merged (their frequencies add up in the lookups).

**Formula.** Per row of M, the number of join rows is

```
J = sum over combinations v of P of  freq_M(v) * count_P(v)

freq_M(v) = the MCV frequency of v, if the list has v and v passes M's conditions
          = ftail, if v is outside the list and passes M's conditions on the join columns
          = 0 otherwise
```

If M's conditions on the join columns are applied to P's values (same
types), they already decide which tail values count, so `ftail` is the
frequency of an average value of the rest of M without them:
`(1 - nullfrac - MCV mass) / (ndM - MCV size)` per column, and in the group
path the same under the conditions on non-group columns only. Otherwise
`ftail = (avail - MCV mass passing) / (ndM - values passing - values
excluded)`, as in the probe formula. At most that many tail combinations of
P can match; if P has more, their rows count in proportion.

The planner multiplies the selectivity by its own estimate of P's rows.
For a temporary table that was never analyzed this is a guess from its size
on disk (2550 rows for one page), far from the rows read. So

```
selectivity = J / (relP->tuples * selectivity of P's conditions applied in the pass)
              / (selectivity of M's conditions on the join columns)
```

and the join size comes out right whatever the planner thinks of P (the
estimate of P's rows is rounded as the planner rounds `rel->rows`). The
selectivity cannot exceed 1, so if the planner believes P to be far smaller
than the rows that match (a table analyzed while empty and filled since),
the join is still underestimated, though much less than by the core. There is
no floor: P's values are known, so a value outside the list is estimated by
the tail term, not by a guess. P with no qualifying rows is left to the
core: it may be filled before execution. The skew rule of the multi-column
path does not apply, and P needs no statistics of its own.

**Side effects and cost.** Reading a permanent table while planning counts
as a sequential scan in the statistics views, takes a predicate lock under
SERIALIZABLE even for a bare EXPLAIN, and may prune pages (and write WAL);
hence `scan_permanent = off` by default. Reading a temporary table still
counts as a sequential scan of it.

Measured on an optimized build (planning time added per pair, MCV list of
500): about 9 µs for a one-page table, 42-50 µs for four pages, about
160 µs for 16 pages of 2400 keys, roughly 12 µs per page; at a statistics
target of 10000 the decompression of M's MCV list and the hashing of its
values dominate. A UNION ALL of 8 branches with 3 such joins each gained
11% planning time with one-page tables and 49% with four-page ones. Hence
the default of 4 pages and the ceiling of 64.

The lookups of M's values stop once every combination of P has been found,
when the values are distinct (per-column, or an extended MCV list on exactly
the join columns): for a table holding frequent keys of a large one this
skips most of M's list. P is read again for every pair and orientation, for
every subquery level (the result cache is per PlannerInfo), and up to three
times for one join when the group, subgroup and per-column paths all try
it; a cache of passes per planner run would save about 35 µs per repeated
pass of a four-page table and little for one page, and caching M's MCV list
matters only at large statistics targets. Both are left for later. A
generic plan keeps the selectivity from P's contents at planning time: DML
on a temporary table does not invalidate it.

## 4b. Reading a small side and looking its values up

An MCV list describes a column statistically; a temporary table of a few
pages can simply be read. If one side M is such a table (same conditions as
for 4a: a temporary table of this session or any table with
`scan_permanent`, at most `scan_max_pages` pages, not in parallel mode, a
snapshot to read with) and the other side P has a usable btree index (4 and
`rjs_choose_index`), `rjs_readm_selectivity` reads M with its simple
conditions applied (`rjs_scan_build`) and collects its distinct combinations
of join values with their numbers of rows. At most `max_probes` of them,
chosen by a partial Fisher-Yates shuffle seeded by the number of
combinations, are looked up in P's index with counting (`rjs_probe_index`):

```
freq_v   = rows of M with combination v / rows of M read
known    = sum(freq_v * freqP(v) * tuplesP * const_sel)  over v in P's MCV list
take-all = v with freq_v >= 1/max_probes, at most max_probes/2, all looked up
sample   = up to max_probes - |take-all| of the rest, at random, looked up
J        = known + sum(freq_v * count_v) over take-all
           + sum(freq_v * count_v) over the sample / (its frequency) * (the rest's)
           if the sample found nothing: the rest's frequency / (n + 2) * avgrows
selec    = J / (tuplesP * const_sel) / enum_join_sel
```

J is per row of M read under the conditions applied, which is what the
planner multiplies with (its estimate of them). Folding a correction of that
estimate into the selectivity would apply it once for every clause of M; a
small table never vacuumed or analyzed is counted in `get_relation_info_hook`
instead, which corrects the planner's own estimate. The same holds for 4a,
whose sum is now relative to the rows of P read. A sample cut short by the
visited-pages limit is not extrapolated: the read fails.

Capped counts and found values left uncounted by the budget are handled as
in 4 (Counts), with P's average when its number of distinct values is known.
Nothing about the values outside M is assumed: they are all there. The
operators must take one type on both sides (they also compare M's values
among themselves) and be hashable. The per-column path tries it first, M on
either side; the multi-column path tries it first for groups of two or more
clauses, and it counts as measuring all of M when the orientations are
compared. If the read fails (no rows, wide keys), the MCV paths follow.

## 4c. MCV lists on both sides

The rule that left a pair with MCV lists on both sides to `eqjoinsel()`, and
that declined a group whose probed side has MCV statistics, came from the
formula taking P to be uniform. Counting removes that: found values bring
their own counts, and the values outside M's list get what P leaves once
they are taken out. So with `count_limit > 0` and `both_mcv = on` the pair is
estimated: M is the side whose partner can be probed or read; if both can,
the one whose first `max_probes` values have the larger total frequency. A
value of M that P's list holds is not looked up: it brings P's frequency
(`rjs_probe_with_pmcv`), which a count stopped at `count_limit` could only
bound from below. The multi-column path does the same with P's extended MCV
statistics. If both lists hold every value of their columns `eqjoinsel()` is
exact and keeps the pair; so it does when the pair's equivalence class has a
third column, where the planner would apply only some of the refined pairs.

## 5. Consistency

For a parameterized path on R with the outer side O, the rows per probe are
`R.tuples * sel_G * orig(R's restrictions)`. The join size is
`|O'| * |R'| * sel_G`, so both use the same `sel_G`. Index costing
(`btcostestimate`, `genericcostestimate`) calls `_ext` with `varRelid = R`
and the index clauses only, which can be a subset of the group. It then gets
the estimate of that subset, which is what it asks for.

Known limits of the consistency:

* **Parameterized mode.** The original list (join clauses plus R's
  restrictions) spans several relations, so the original never applies
  extended statistics to R's restrictions there. Once the detour consumes
  the join clauses, the remainder is R's restrictions alone, and extended
  statistics apply, as they do for `rel->rows`. This makes the rows per
  probe consistent with `rel->rows`, but a declined group keeps the core
  behaviour. When evaluating, count it as a separate effect.
* **Foreign keys.** `calc_joinrel_size_estimate()` removes clauses matched
  to a foreign key before `clauselist_selectivity()`, so with declared FKs
  the join size is the FK estimate, while parameterized paths still go
  through the detour.
* `approx_tuple_count()` (hash and merge join costing) and `orclauses.c`
  call `clause_selectivity()` per clause and never reach the detour.
* Probing in planning reads pages: index descents and, without an all-visible
  map, heap pages; on a primary it can set LP_DEAD bits and prune, as
  `get_actual_variable_endpoint()` can. Nothing is cached across queries.
* The MCV list of a statistics object is deserialized for every group that
  needs it, and the core deserializes it again for its own estimates. Long
  lists make planning more expensive.

## 6. GUCs

| GUC | default | meaning |
|---|---|---|
| `pg_refjoinsel.clauselist` | on | use the detour (no effect if the patch failed) |
| `pg_refjoinsel.multicolumn` | on | try the multi-column path |
| `pg_refjoinsel.scan_max_pages` | 4 | read a probed side without a usable index if it has at most this many pages (0: never, at most 64) |
| `pg_refjoinsel.scan_permanent` | off | read permanent tables too, not only temporary ones |
| `pg_refjoinsel.read_values` | on | read a small side and look its values up in the other's index (4b) |
| `pg_refjoinsel.both_mcv` | on | estimate pairs with MCV lists on both sides (4c) |
| `pg_refjoinsel.count_limit` | 1000 | index entries counted per found value (0: existence only, at most 100000) |
| `pg_refjoinsel.log_timing` | on | add the time of each estimate to the log line |
| `pg_refjoinsel.log` | off | `applied` / `verbose`: one LOG line per estimate with the queryId (superuser) |

`pg_refjoinsel_detour_status()` (SQL, after `CREATE EXTENSION`) returns
`installed`, `failure`, and this backend's counters `calls` (detour
entered), `lists` (lists where something was estimated), `groups`
(multi-column) and `pairs` (per-column).

The existing GUCs (`enable`, `max_probes`, `max_prefix_values`, `tail`,
`trace`) keep their meaning. `trace` also reports groups:

```
pg_refjoinsel: group m(a, b) = p(x, y): statistics s_m, index p_xy: probed N, found F, ndistinct NDM / NDP
pg_refjoinsel: group m(a, b) = p(x, y): multicolumn not applied (<reason>)
pg_refjoinsel: group m(a, b) = p(x, y): statistics s_m, scan of p (N pages, R rows): looked up L, found F, ndistinct NDM / NDP
pg_refjoinsel: m.a against a scan of p (N pages, R rows, V values): looked up L, found F
```

For a scan, `NDP` is the exact number of distinct combinations among the
rows that pass P's conditions, and `L` counts every MCV value or item of M
that passes M's conditions. At `client_min_messages = debug1`, a DEBUG line
shows the rows read and the planner's estimate of them, the matched and
tail parts, `ftail` and the result.

` (product)` after `NDM` means that no ndistinct statistics and no unique
index gave the number, and it is the product of the per-column numbers.
That is too high for correlated columns, and the estimate then comes out too
low. The relation names are those of the tables. A column list is in the order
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
* Both orientations are probed when both apply, which doubles the lookups
  in that case.
* The multi-column path does not enumerate prefix columns. Composite
  references are covered when both of their columns are in the join, and,
  through tests on non-group columns of the statistics object, when the type
  column is fixed by a constant on the M side.
