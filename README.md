# pg_refjoinsel

A PostgreSQL extension that refines the selectivity of an equi-join by looking
up the most common values of one side in an index of the other side while the
query is being planned.

## The problem

To estimate `a.x = b.y`, `eqjoinsel()` matches the most-common-values (MCV)
lists of the two columns. When only one column has an MCV list there is
nothing to match, and the estimate falls back on

    selectivity = (1 - nullfrac_a) * (1 - nullfrac_b) / max(nd_a, nd_b)

which assumes that every value of the side with fewer distinct values has a
partner on the other side and that all partners are of average weight. A
column has no MCV list when its values are unique, which is the usual case for
a primary key, or for a small table that holds the keys a query is about to
process.

The assumption fails in both directions:

* The frequent values of the first table may be absent from the second one.
  A typical case is a "no value" marker that fills a large part of a
  reference column and never appears in the referenced table. The join is
  then overestimated by that part, and the error multiplies along a chain of
  joins.
* The second table may hold exactly the heavy values. The join is then
  underestimated.

The same clause is estimated again when the planner considers a nested loop
with a parameterized inner index scan. That estimate comes from `eqsel()` and
is `1 / nd` of the inner column, whatever the outer table contains.

## What the extension does

When exactly one side of the clause has an MCV list and the other side has a
btree index on the join column, the extension takes the most frequent values
from the MCV list and looks each of them up in that index. From the outcome
it computes the join selectivity:

* a probed value that was found contributes its exact frequency;
* a probed value that was not found contributes nothing;
* the values that were not probed are estimated as before: the smaller set of
  remaining values is assumed to be contained in the larger one. Optionally,
  they can be scaled by the hit ratio of the probes (see
  `pg_refjoinsel.tail`).

With zero probes the formula is exactly the one `eqjoinsel()` uses.

How many rows of the indexed side each partner brings is not taken from
its average. A probe that finds its value goes on counting the index
entries for it, up to `pg_refjoinsel.count_limit` (1000 by default). The
keys a query brings along are seldom an average sample of a large table:
in the 1C workload a temporary table holds the portion of keys being
processed, and their rows in a register differ from the register's average
by tens of times either way. Then:

* a counted value brings its own count. A count that reaches the limit is a
  lower bound, and gives way to the average if that is larger;
* the mean count, pulled slightly towards the average (as if one more value
  with the average count had been counted), stands for the found values
  left uncounted and for the values of the MCV list that were not probed;
* the values outside the MCV list bring what the indexed side has left once
  the found values and their rows are taken out: its remaining rows over its
  remaining distinct values, at least one row.

Entries on all-visible heap pages count as rows. Of the others, a random
sample of 16 per value (reservoir sampling, seeded per value so that plans
do not change by chance) is checked under the planner's snapshot, and the
share of live rows in it is applied to the rest; dead, aborted and
in-progress rows therefore count only in proportion. All counts of one
estimate together read at most `8 * count_limit` entries; values found
after that are not counted and bring the mean.

The result is cached while one statement is planned. If the restriction
estimator is attached as well (see Usage), the same number is returned for
the clause used as a parameterized index condition, so the two estimates
agree.

### Which index can be probed

An index is used only if every key column before the join column is bound, so
that a lookup is a descent of the tree and never a skip scan or a full index
scan. A leading index column can be bound in two ways:

* by a `column = constant` condition of the query;
* by a join clause with the other table, when the statistics list every value
  of the column on that side and there are at most
  `pg_refjoinsel.max_prefix_values` of them. Each value is tried in turn.

The second way is what makes composite references work. A reference stored as
a pair of columns `(type, id)` is joined on both, and the index is on the
pair. The `type` column has a handful of values, so each MCV value of `id` is
looked up under each of them: it has a partner only if one of the lookups
finds it.

When leading columns are bound by constants, the lookups see only a part of
the table. The estimate is then made for that part; the planner applies the
selectivity of the constant conditions separately, as usual.

When leading columns are bound through join clauses, the extension assumes
that the join column determines them, as the `id` of a reference determines
its `type`. The planner estimates the join clauses on those columns
separately and multiplies them with ours; under that assumption they filter
nothing that the lookups have not already counted, so our estimate is divided
by their selectivity, which is taken from the operator's own estimator. If the assumption does not hold (the same `id` occurs
under several `type`s), the join is overestimated.

A leading column bound through a join clause relies on the statistics of the
other side listing all its values. If they are stale (a value added since the
last `ANALYZE`), lookups under that value are not made.

Only columns of the table can be bound, not expressions of an expression
index.

### Conditions on the side with the MCV list

The MCV frequencies describe the whole column, while the query may filter the
table first. The planner multiplies the selectivity of such a filter and of
the join as if they were independent, which is wrong when the filter removes
exactly the rows whose values have no partner: their absence would be counted
twice.

* Simple conditions on the join column itself are applied to the MCV values
  before the lookups: `column op constant` (either order),
  `column op ANY/ALL (constant array)` and `column IS [NOT] NULL`. The
  operator must be one the planner evaluates on MCV values itself: its
  restriction estimator is `eqsel`, `neqsel` or one of the `scalar*sel`
  functions, and its function is strict and immutable. A value they reject is
  neither looked up nor counted, and the part of the table that passes is
  taken to be no more than the MCV list leaves. This covers the usual
  `ref <> marker`. Conditions of any other form, even on the join column, are
  not evaluated. With the restriction estimator attached, the operator's own
  `=` no longer qualifies.
* Conditions on other columns are taken to be independent of the join
  column, as the planner takes them. If a condition on another column
  removes exactly the rows whose values have no partner (a `kind` column that
  says which rows hold a marker, say), their absence is counted twice and the
  join is underestimated.

### When it does not apply

Everything else is left to the standard estimators:

* clauses that are not `column = column` between two tables;
* columns that both have, or both lack, an MCV list;
* a probed side that is not a plain table or a materialized view (an
  inheritance parent or a partitioned table has no single index; a single
  partition joined on its own in a partitionwise join does qualify), or has
  no suitable btree index (partial indexes are not used);
* columns whose number of distinct values is not known from statistics or a
  unique index;
* clauses with a non-deterministic collation;
* columns the user may not read in full: any column whose values take part in
  a lookup requires the `SELECT` privilege on it, and tables with row-level
  security or behind a security-barrier view are never probed;
* a column that the query equates with more than one column lacking an MCV
  list (`m.x = p.id AND p.id = q.id`): the planner derives a clause for every
  pair, and refining several of them would count the same missing rows more
  than once;
* semi and anti joins (`IN`, `EXISTS`, `NOT EXISTS`): neither their size nor
  the inner-join estimate the planner makes while costing them. A semi join
  that the planner turns into an inner join (an `EXISTS` against a unique
  key) is an inner join and is refined. With the restriction estimator
  attached, the row estimate of a parameterized index scan inside a semi or
  anti join is still refined.

### Cost

For one pair of columns the extension does at most `pg_refjoinsel.max_probes
* pg_refjoinsel.max_prefix_values` index descents, each followed by at most
one heap page visit to check visibility unless the page is all-visible, and
then by reading up to `pg_refjoinsel.count_limit` index entries of the value
(a few leaf pages at 1000), at most `8 * count_limit` for the pair, with
about 16 * (1 + ln(n / 16)) heap checks per value over n entries on pages
that are not all-visible. If
the side with the MCV list has simple conditions on the join column, up to
`4 * pg_refjoinsel.max_probes` of its MCV values are tested against them
with the operator functions, which is the kind of work the planner's own
estimators for those operators do anyway. This
happens once per planning of a statement, not once per estimate. A statement
that is planned for every execution (a custom plan of a prepared statement, a
query built by `EXECUTE`) pays it every time.

The lookups are subject to the same hazard as the planner's own index reads
for histogram end points: an index range full of entries that point to dead
rows has to be walked until `VACUUM` removes them. Lookups stop for a pair of
columns after 100 heap pages were visited in vain. They may also set hint
bits and mark dead index entries, as any index scan does.

## Branch `master`: estimating whole clause lists (prototype)

This branch adds a second way to use the estimator, which needs neither
`CREATE EXTENSION` nor `ALTER OPERATOR`. When the library is loaded, it
redirects the planner's `clauselist_selectivity_ext()` in the running
server to its own function, at run time (x86-64 Linux only). That function
sees every list of clauses the planner estimates. It groups the join clauses
of a list by pair of relations, estimates each group, and passes the rest of
the list to the original function.

* **Multi-column path.** If one side of a group has `CREATE STATISTICS ...
  (mcv)` on all its join columns and the other side has a btree index whose
  key columns are those columns (in any order, possibly after columns fixed by
  `column = constant`), the most frequent combinations are looked up in the
  index in one descent each. The group gets one selectivity instead of a
  product of per-column guesses. Conditions of the MCV side on any column of
  the statistics object filter the combinations first. So a composite
  reference `(type, id)` joined on `id` alone, with `type = constant` on the
  referencing side, is probed with only the ids of that type.
* **Per-column path.** Otherwise each clause of the group is estimated as
  described above, as if its operator were attached. This also covers a
  relation joined to several others in one step (`r.a = s.a AND r.b =
  t.b`).
* **Small table read, its values looked up.** Before any MCV list is
  used, a side that is a temporary table of the session (or any table with
  `pg_refjoinsel.scan_permanent = on`) of at most
  `pg_refjoinsel.scan_max_pages` pages is read under the planner's snapshot,
  with the query's simple conditions on it applied, if the other side has a
  usable btree index. Its own distinct join values (combinations, for a
  group) are looked up in that index, and the rows behind each are counted.
  Values that the other side's MCV list holds (per-column, or extended
  statistics for a group) need no lookup: they bring that list's frequency,
  so the heaviest keys are never cut short by `count_limit`. Of the rest,
  the values frequent in the small table (at least `1/max_probes` of it,
  at most `max_probes/2` of them) are all looked up, and a random sample of
  the others fills `max_probes` and is scaled to them. The selectivity is
  relative to the rows read. A small table never vacuumed or analyzed is
  counted when the planner first sees it (`get_relation_info_hook`), so the
  planner's own row estimate for it is right too, for every clause. Only
  pairs whose equivalence class holds no third column qualify. No MCV list
  is needed on either side:
  this is the 1C case of a temporary table holding a portion of keys,
  unique or nearly so, joined to a register. It needs counting
  (`count_limit > 0`) and a join operator with the same type on both sides
  that can hash; `pg_refjoinsel.read_values = off` turns it off.
* **MCV lists on both sides.** With counting on, the per-column path no
  longer leaves such a pair to `eqjoinsel()`, and the multi-column path no
  longer declines a probed side with MCV statistics: the found values bring
  their own counts and the rest what the probed side leaves, so it need not
  be uniform. A value of M that the probed side's list holds is taken from
  that list without a lookup. Of two lists the one whose partner can be
  probed or read is used, and of two such the one whose first `max_probes`
  values cover more of its column. If both lists hold every value of their
  columns, or the pair's equivalence class has a third column, the pair stays
  with `eqjoinsel()`. `pg_refjoinsel.both_mcv = off` restores the old rule.
* **Small probed side without an index.** If the probed side is a
  temporary table of the session with no usable index and at most
  `pg_refjoinsel.scan_max_pages` pages (4 by default), both paths read it
  once instead, under the planner's snapshot, applying the query's simple
  conditions on it. Every MCV value (or MCV item) of the other side is then
  looked up in the values the table holds, with the hash and equality
  functions of the join operator, as a hash join would. The number of join
  rows per row of M is `sum(freq_M(v) * count_P(v))` over the values of the
  small table, a value outside the MCV list counting as an average value of
  the rest of M; it is divided by the planner's own estimate of the small
  table's rows, so the join size is right even if that table was never
  analyzed. This is the shape of a temporary table filled with a few dozen
  keys and joined, unindexed, to a large table whose frequent values those
  keys are; the core falls back on `1/max(nd1, nd2)` there and can be off
  by orders of magnitude. The operator must support hashing for the column
  types. Permanent tables are read only with
  `pg_refjoinsel.scan_permanent = on`: reading one while planning counts as
  a sequential scan in `pg_stat_user_tables`, takes a predicate lock under
  `SERIALIZABLE` (even for a bare `EXPLAIN`) and may prune pages.

The same number is used for the size of the join and for the rows of a
parameterized inner scan, so the two agree. Create the statistics as `(mcv,
ndistinct)`: without the ndistinct part, the number of distinct combinations
is taken as the product of the columns' numbers, which is too high for
correlated columns.

Load the library with `shared_preload_libraries` (one patch in the
postmaster, inherited by every backend), `session_preload_libraries` or
`LOAD 'pg_refjoinsel'`. New parameters:

| Parameter | Default | Meaning |
|---|---|---|
| `pg_refjoinsel.clauselist` | `on` | Use the clause-list interception. |
| `pg_refjoinsel.multicolumn` | `on` | Try the multi-column path for groups of clauses. |
| `pg_refjoinsel.scan_max_pages` | `4` | Largest probed table, in pages (at most 64), that is read instead when it has no usable index. `0` disables reading. |
| `pg_refjoinsel.scan_permanent` | `off` | Also read permanent tables, not only temporary ones. |
| `pg_refjoinsel.read_values` | `on` | Read a small table on either side and look its own values up in the other side's index (needs counting). |
| `pg_refjoinsel.both_mcv` | `on` | Probe one side's MCV list even when the other side has one too (needs counting). |

**This is a prototype for test systems.** It rewrites machine code of the
running server. **Never put a breakpoint or a uprobe (gdb, `perf probe`,
bpftrace) on `clauselist_selectivity_ext()` while it is loaded**: every
backend crashes or corrupts memory. Probe `rjs_clauselist_detour()` instead. If the entry of the function does not look as expected, it
patches nothing and logs a WARNING. The design, the formulas and the
decisions still open are in [DESIGN-clauselist.md](DESIGN-clauselist.md).
`examples/clauselist-demo.sql` shows both paths.

## Installation

    make USE_PGXS=1 install

PostgreSQL 18 is required. The library needs no `shared_preload_libraries`
entry; it is loaded when an attached operator is first planned.

## Usage

    CREATE EXTENSION pg_refjoinsel;
    SELECT pg_refjoinsel_attach('=(bytea,bytea)');

`pg_refjoinsel_attach(operator regoperator, with_restrict boolean DEFAULT
false)` switches the estimators of the operator with `ALTER OPERATOR`. This
requires superuser rights and is local to the current database.

* By default only the `JOIN` estimator is replaced. The size of joins is
  refined; everything else about the operator stays as it was.
* With `with_restrict => true` the `RESTRICT` estimator is replaced too. The
  refinement then also reaches the row estimate of a parameterized index scan,
  so that the cost of a nested loop agrees with the size of the join.
  **This turns extended statistics off for the operator.** PostgreSQL applies
  them (`CREATE STATISTICS`: functional dependencies, multivariate MCV lists)
  only to clauses whose operator has `eqsel` as its restriction estimator, and
  there is no way for an extension to change that. For the same reason an
  `IN` list or `= ANY(array)` on such an operator is estimated as a generic
  array condition rather than as a set of equalities. Use this mode only for
  operators and databases where extended statistics do not matter.

The operator must currently use `eqsel` and `eqjoinsel`. Its commutator, if
it is a different operator (as for `=(integer,bigint)` and
`=(bigint,integer)`), is attached as well, because the planner may use either
form of a clause.

    SELECT * FROM pg_refjoinsel_operators;   -- what is attached, and how
    SELECT pg_refjoinsel_detach('=(bytea,bytea)');
    SELECT pg_refjoinsel_detach_all();       -- or all at once
    DROP EXTENSION pg_refjoinsel;

**Detach every operator before dropping the extension.** An attached operator
depends on the extension's functions:

* for a built-in operator, `DROP EXTENSION` fails, with or without `CASCADE`,
  saying that the operator is required by the database system;
* for a user-defined operator, `DROP EXTENSION ... CASCADE` drops the operator
  together with everything that uses it.

Other things to know before attaching an operator:

* The catalog change is replicated and is part of a physical backup. A standby
  or a restored copy must have the library installed, or every query that uses
  the operator fails while it is planned. Think twice before attaching the
  equality operator of a type the system catalogs rely on (`oid`, `name`,
  `integer`, `text`).
* A changed estimator of a built-in operator is not part of a dump, so after
  `pg_upgrade` or a restore from `pg_dump` the operator is back to its
  standard estimators and has to be attached again.

## Configuration

| Parameter | Default | Meaning |
|---|---|---|
| `pg_refjoinsel.enable` | `on` | Turns the refinement off without touching the catalog. |
| `pg_refjoinsel.max_probes` | `32` | Maximum number of MCV values looked up per pair of columns. `0` disables probing. |
| `pg_refjoinsel.max_prefix_values` | `4` | Maximum number of value combinations tried for the leading index columns that are bound by a join clause rather than a constant. `0` requires constants. The worst case for one pair of columns is `max_probes * max_prefix_values` index descents. |
| `pg_refjoinsel.tail` | `containment` | How to estimate the values that were not probed. `containment` keeps the planner's assumption that the smaller set of values is contained in the larger one. `extrapolate` additionally limits the matching fraction to `(found + 1) / (probed + 1)`, provided at least 10 values were probed. |
| `pg_refjoinsel.count_limit` | `1000` | Maximum number of index entries counted per found value (at most 100000). `0` only checks that the value exists, and every partner brings the average number of rows. |
| `pg_refjoinsel.trace` | `off` | Emits a `NOTICE` for every pair of columns that was considered: the index used and the number of values probed and found, or the reason the refinement was not applied. |
| `pg_refjoinsel.log_timing` | `on` | Adds the time each estimate took to its log line (superuser). |
| `pg_refjoinsel.log` | `off` | Reports estimates in the server log, one `LOG` line each, with the queryId of the statement (as in `pg_stat_statements`). `applied`: every join estimated here. `verbose`: also the ones declined, with the reason. Superuser only. See below. |

All parameters except `pg_refjoinsel.log` can be set by any user in a
session.

A line of `pg_refjoinsel.log` is written once per join and planning, when
the estimate is computed (later uses come from the cache):

```
LOG:  pg_refjoinsel: queryid Q: m(k) -> p(k): column via index p_k_idx: probed 32, found 32, rows per found value 700.0 (700..700, 11 counted), tail 68%: selectivity 0.0073, standard 0.0005
LOG:  pg_refjoinsel: queryid Q: m(a, b) -> p(x, y): group (statistics s_m) via index p_xy: probed N, found F, rows per found value MEAN (MIN..MAX, C at the limit, L of S checked live), tail T%: selectivity S, standard S0
LOG:  pg_refjoinsel: queryid Q: m(k) -> p(k): column via seqscan of 1 pages, 500 rows, 500 values: looked up L, found F: selectivity S, standard S0
LOG:  pg_refjoinsel: queryid Q: tt16(k) -> reg(k): column via index reg_sep_k after reading tt16 (3 pages, 500 rows, 500 values, 1 in the MCV list of reg): probed 32, found 32, rows per found value 30.0 (30..30), tail 94%: selectivity S, standard S0, 0.412 ms
LOG:  pg_refjoinsel: queryid Q: m(k) = p(k): column not applied: MCV list on both sides
```

The side before `->` is the one whose MCV list was used, the side after it
the probed (or read) table. `N counted` appears when the budget left some
found values uncounted; `L of S checked live` sums the heap checks of all
values; `tail` is the share of the matching rows of M that rests on values
that were not looked up. Write `SET pg_refjoinsel.log = verbose` (`all` would
need quotes, so the value is called `verbose`). The queryId is 0 unless
`compute_query_id` is on (or `auto` with `pg_stat_statements` loaded). `standard` is what the operator's own estimator
gives for the same clauses as an inner join: the product of the per-clause
estimates for a group. The selectivity is relative to the rows of the
probed table that the planner multiplies it with.

## Limitations

* Only one direction is measured: MCV values of one side against the index of
  the other. Values outside the MCV list are still estimated. The
  `extrapolate` mode assumes that they are as likely to have a partner as the
  frequent values. That is often false: the most frequent values tend to be
  special ones (an empty reference, a predefined item) that are absent from
  the other side for that very reason, while the rest are ordinary references.
  `extrapolate` then underestimates badly, which is why it is not the default.
* The statistics are as old as the last `ANALYZE`, the lookups see the table
  as it is now. To stay on the safe side the estimate never goes to zero:
  however few values were found, the matching fraction is at least the
  frequency of the rarest value of the MCV list (capped at 10%), as if one
  such value had appeared since, times the chance of a remaining value to
  have a partner under the containment assumption.
* Apart from the enumerated leading columns described above, each clause of a
  multi-column join is still estimated on its own and the results are
  multiplied, as the planner always does. Probing tells whether a value
  exists on the other side; it does not measure the correlation between the
  columns of a composite key.
* The plan depends on the data at planning time. A cached generic plan keeps
  the estimate it was built with, and when a leading index column is bound by
  a parameter rather than a constant, the generic plan is costed without the
  refinement.
* Visibility is checked with a "not known dead" snapshot, as the planner does
  when it reads the ends of an index: rows of uncommitted transactions and
  recently deleted rows count as present.
* When a foreign key matches the join, the planner takes the size of the join
  from the foreign key, not from this estimator.

## License

MIT, see [LICENSE](LICENSE).
