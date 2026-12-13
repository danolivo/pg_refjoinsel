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
* the values that were not probed are estimated as before, optionally scaled
  by the hit ratio of the probes (see `pg_refjoinsel.tail`).

With zero probes the formula is exactly the one `eqjoinsel()` uses.

The result is cached for the duration of the planning of one statement and is
returned both for the join clause and for the same clause used as a
parameterized index condition, so the two estimates agree.

The cost is bounded: at most `pg_refjoinsel.max_probes` index descents per
pair of columns, once per statement. The table is never scanned. An index is
used only if the join column is its first key column or all key columns before
it are fixed by `column = constant` conditions of the query, so a lookup is
always a single descent.

Everything else is left to the standard estimators: clauses that are not
`column = column` between two plain tables, semi and anti joins, columns that
both have or both lack an MCV list, tables without a suitable index,
inheritance and partitioned tables, and columns the user may not read in full.

## Installation

    make USE_PGXS=1 install

PostgreSQL 18 is required. The library needs no `shared_preload_libraries`
entry; it is loaded when an attached operator is first planned.

## Usage

    CREATE EXTENSION pg_refjoinsel;
    SELECT pg_refjoinsel_attach('=(bytea,bytea)');

`pg_refjoinsel_attach(regoperator)` switches the operator's `RESTRICT` and
`JOIN` estimators with `ALTER OPERATOR`. The operator must currently use
`eqsel` and `eqjoinsel`. The change is local to the current database and
requires ownership of the operator, that is, superuser rights for a built-in
operator.

    SELECT * FROM pg_refjoinsel_operators;   -- what is attached
    SELECT pg_refjoinsel_detach('=(bytea,bytea)');
    DROP EXTENSION pg_refjoinsel;

Detach every operator before dropping the extension. While an operator is
attached, the extension cannot be dropped.

A changed estimator of a built-in operator is not part of a dump, so after
`pg_upgrade` or a restore the operator is back to its standard estimators and
has to be attached again.

## Configuration

| Parameter | Default | Meaning |
|---|---|---|
| `pg_refjoinsel.enable` | `on` | Turns the refinement off without touching the catalog. |
| `pg_refjoinsel.max_probes` | `32` | Maximum number of MCV values looked up per pair of columns. `0` disables probing. |
| `pg_refjoinsel.tail` | `extrapolate` | How to estimate the values that were not probed. `containment` keeps the planner's assumption that the smaller set of values is contained in the larger one. `extrapolate` additionally limits the matching fraction to `(found + 1) / (probed + 1)`. |
| `pg_refjoinsel.trace` | `off` | Emits a `NOTICE` for every pair of columns that was considered: the index used and the number of values probed and found, or the reason the refinement was not applied. |

All parameters can be set by any user in a session.

## Limitations

* Only one direction is measured: MCV values of one side against the index of
  the other. Values outside the MCV list are still estimated.
* The plan depends on the data at planning time. A cached generic plan keeps
  the estimate it was built with.
* Visibility is checked with a "not known dead" snapshot, as the planner does
  when it reads the ends of an index: rows of uncommitted transactions count
  as present.

## License

MIT, see [LICENSE](LICENSE).
