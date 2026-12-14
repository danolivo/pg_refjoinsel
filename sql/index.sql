--
-- index: which index is probed.  Multi-column indexes with leading columns
-- bound by constants, the choice among several indexes, and all the kinds of
-- index that must not be used.
--
-- Start from a known state even if an earlier test file failed half-way,
-- then create the extension (in schema public), the schema rjs for the test
-- objects, and the helpers:
--   CALL trace(query)    plans the query with pg_refjoinsel.trace = on
--   est(query)           row estimate of the top plan node
--   explain_rows(query)  EXPLAIN with the row estimate of every node
--   plan_cost(query), plan_cost_disabled(query)  total cost, for comparisons
--   k(n)                 two-byte bytea key number n
-- Messages are shown in terse form (no CONTEXT lines).
\set ECHO none
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
-- these tests cover the operator estimators; the detour has tests of its own
SET pg_refjoinsel.clauselist = off;
SET client_min_messages = warning;
DO $$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT o.oid::regoperator AS op
               FROM pg_operator o
              WHERE o.oprrest::text LIKE '%pg_refjoinsel_restrict'
                 OR o.oprjoin::text LIKE '%pg_refjoinsel_join'
    LOOP
        EXECUTE format('ALTER OPERATOR %s SET (RESTRICT = eqsel, JOIN = eqjoinsel)', r.op);
    END LOOP;
END $$;
DROP EXTENSION IF EXISTS pg_refjoinsel;
DROP SCHEMA IF EXISTS rjs_home, "Rjs Home", "Rjs Ops" CASCADE;
DROP SCHEMA IF EXISTS rjs CASCADE;
DROP ROLE IF EXISTS regress_rjs_alice, regress_rjs_bob, regress_rjs_user, regress_rjs_owner;
RESET client_min_messages;
CREATE EXTENSION pg_refjoinsel;
CREATE SCHEMA rjs;
SET search_path = rjs, public;

-- EXPLAIN without costs and widths, but with the row estimate of every node
CREATE FUNCTION explain_rows(query text) RETURNS SETOF text
LANGUAGE plpgsql AS $$
DECLARE
    ln text;
BEGIN
    FOR ln IN EXECUTE 'EXPLAIN ' || query LOOP
        RETURN NEXT regexp_replace(ln, '\(cost=\S+ rows=(\d+) width=\d+\)', '(rows=\1)');
    END LOOP;
END $$;

-- Row estimate of the top plan node
CREATE FUNCTION est(query text) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE
    plan json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
    RETURN (plan->0->'Plan'->>'Plan Rows')::numeric;
END $$;

-- Plan a query with the trace on and show nothing but the trace
CREATE PROCEDURE trace(query text)
LANGUAGE plpgsql SET pg_refjoinsel.trace = on AS $$
BEGIN
    EXECUTE 'EXPLAIN ' || query;
END $$;

-- Total cost of the plan, with the refinement and with enable = off
CREATE FUNCTION plan_cost(query text) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE
    plan json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
    RETURN (plan->0->'Plan'->>'Total Cost')::numeric;
END $$;
CREATE FUNCTION plan_cost_disabled(query text) RETURNS numeric
LANGUAGE sql SET pg_refjoinsel.enable = off
RETURN plan_cost(query);

-- Two-byte bytea key number n
CREATE FUNCTION k(n int) RETURNS bytea
LANGUAGE sql IMMUTABLE STRICT
RETURN decode(lpad(to_hex(n), 4, '0'), 'hex');
\set VERBOSITY terse
\set ECHO all


SELECT pg_refjoinsel_attach('=(bytea,bytea)');
--
-- fact.x: k(1) 400 rows, k(2) 300 rows, k(3) 150 rows, 150 unique values;
-- MCV list {k(1), k(2), k(3)} with frequencies 0.4, 0.3, 0.15.
--
-- dim has 200 unique keys in two groups of 100:
--   grp = 1: k(1) and k(1001) .. k(1099)
--   grp = 2: k(3) and k(1100) .. k(1198)
-- so k(1) exists only in group 1, k(3) only in group 2, k(2) nowhere.
--
CREATE TABLE fact (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact SELECT g, k(1) FROM generate_series(1, 400) g;
INSERT INTO fact SELECT g, k(2) FROM generate_series(401, 700) g;
INSERT INTO fact SELECT g, k(3) FROM generate_series(701, 850) g;
INSERT INTO fact SELECT g, k(150 + g) FROM generate_series(851, 1000) g;
CREATE TABLE dim (grp int, sub int, y bytea, n int, flag bool, tag text)
    WITH (autovacuum_enabled = off);
INSERT INTO dim VALUES (1, 10, k(1), 1, true, 'a'), (2, 20, k(3), 2, false, 'b');
INSERT INTO dim SELECT 1, 10, k(1000 + g), 2 + g, true, 'a' FROM generate_series(1, 99) g;
INSERT INTO dim SELECT 2, 20, k(1000 + g), 2 + g, false, 'b' FROM generate_series(100, 198) g;
ANALYZE fact, dim;
SELECT attname, n_distinct, most_common_vals IS NOT NULL AS has_mcv
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'dim' ORDER BY attname;

--
-- No index at all, then a plain one, then none again: nothing is remembered
-- from one statement to the next.
--
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
CREATE INDEX dim_y ON dim (y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');

--
-- Index properties that do not matter
--
CREATE INDEX dim_y ON dim (y DESC NULLS LAST);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
CREATE UNIQUE INDEX dim_y ON dim (y) INCLUDE (n, tag) WITH (fillfactor = 50);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
-- the join column first, other columns after it
CREATE INDEX dim_y_grp ON dim (y, grp, sub);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 2');
DROP INDEX dim_y_grp;

--
-- Indexes that cannot be probed
--
-- other access methods
CREATE INDEX dim_y ON dim USING hash (y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
CREATE INDEX dim_y ON dim USING brin (y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
-- partial, even if the query implies the predicate
CREATE INDEX dim_y ON dim (y) WHERE n > 0;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.n > 0');
DROP INDEX dim_y;
CREATE INDEX dim_y ON dim (y) WHERE y IS NOT NULL;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
-- an expression over the column
CREATE INDEX dim_y ON dim ((y || '\x'::bytea));
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
CREATE INDEX dim_y ON dim (substring(y from 1 for 2));
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y;
-- the column only as an INCLUDE column
CREATE INDEX dim_y ON dim (n) INCLUDE (y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.n = 1');
DROP INDEX dim_y;
-- an index on another column
CREATE INDEX dim_n ON dim (n);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_n;
-- an invalid index, left behind by a failed CREATE INDEX CONCURRENTLY
CREATE TABLE dim_dup (y bytea, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_dup SELECT y, n FROM dim;
INSERT INTO dim_dup VALUES (k(5000), 0);
CREATE INDEX CONCURRENTLY dim_dup_y ON dim_dup (y, (1 / n));
SELECT indisvalid FROM pg_index WHERE indexrelid = 'dim_dup_y'::regclass;
ANALYZE dim_dup;
CALL trace('SELECT * FROM fact f JOIN dim_dup d ON f.x = d.y');
DROP TABLE dim_dup;

--
-- A two-column index, the join column second
--
CREATE INDEX dim_grp_y ON dim (grp, y);
-- the leading column is not bound
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
-- bound by "column = constant": k(1) is in group 1, k(3) in group 2
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 2');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 3');
-- "constant = column", and the condition in other places
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE 1 = d.grp');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y AND d.grp = 1');
CALL trace('SELECT * FROM fact f JOIN (SELECT * FROM dim WHERE grp = 2) d ON f.x = d.y');
CALL trace('SELECT * FROM dim d LEFT JOIN fact f ON f.x = d.y WHERE d.grp = 1');
-- a constant expression is folded first
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 4 - 3');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = abs(-1)');
-- a constant of another type of the same operator family
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1::bigint');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE 2::smallint = d.grp');
-- the constant comes through an equivalence class
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = f.id AND f.id = 1');
-- with other conditions around it
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.n > 0 AND d.tag IS NOT NULL AND d.grp = 1 AND d.sub IN (10, 20)');
-- In an outer join, a condition in ON on the preserved side does not
-- restrict the scan of that table, so it does not bind the column
CALL trace('SELECT * FROM dim d LEFT JOIN fact f ON f.x = d.y AND d.grp = 1');
-- on the nullable side it does
CALL trace('SELECT * FROM fact f LEFT JOIN dim d ON f.x = d.y AND d.grp = 1');

-- conditions that do not bind the leading column
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp < 2');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp IN (1, 2)');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = ANY (ARRAY[1])');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 OR d.grp = 2');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp IS NULL');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp IS NOT DISTINCT FROM 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp BETWEEN 1 AND 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = (SELECT 1)');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = d.sub');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = f.id');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp + 0 = 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1.0');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp::text = ''1''');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = (random() * 0)::int + 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = txid_current() - txid_current() + 1');
-- a constant on another column
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.sub = 10');
-- a prepared statement: bound in a custom plan, not bound in a generic one
PREPARE idx_q(int) AS SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = $1;
SET pg_refjoinsel.trace = on;
SET plan_cache_mode = force_custom_plan;
EXPLAIN (COSTS OFF) EXECUTE idx_q(2);
SET plan_cache_mode = force_generic_plan;
EXPLAIN (COSTS OFF) EXECUTE idx_q(2);
RESET plan_cache_mode;
RESET pg_refjoinsel.trace;
DEALLOCATE idx_q;

--
-- Estimates with a bound leading column.
--
-- The lookups see only the rows with grp = 1, and the estimate is made for
-- that part of the table.  The planner takes grp = 1 to select half of dim;
-- of the 200 distinct keys
--   ndP_const = 200 * (1 - (1 - 0.5)^(200/200)) = 100
-- are expected there.  In group 1 only k(1) is found.  The rest of fact,
-- 150 values with 0.15 of the rows, is matched by containment against the
-- 200 - 1 keys of all of dim, and a value that has a partner somewhere is in
-- the part with probability ndP_const / ndP = 1/2:
--   match       = 1 * 1/2
--   selectivity = (0.4 + 0.15 * 0.5) / 100 = 0.00475
-- To keep clear of a rounding boundary dim is also restricted on n, which
-- no index has: 80 rows are expected, all 100 of group 1 qualify.
--   estimate    = 1000 * 80 * 0.00475 = 380
-- The standard estimate is 1000 * 80 / 200 = 400, and the join returns 499
-- rows: 400 for k(1) and 99 for the unique values.  (An earlier version
-- applied the part twice, matching the rest against 99 keys and then
-- halving: 360.)
--
SELECT est('SELECT * FROM dim d WHERE d.grp = 1 AND d.n <= 160') AS dim_rows,
       est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.n <= 160') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.n <= 160') AS standard;
RESET pg_refjoinsel.enable;
SELECT count(*) AS actual FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.n <= 160;
-- group 2 has k(3): (0.15 + 0.15 * 0.5) / 100 * 1000 * 80 = 180; it
-- returns 150 + 51 rows
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 2 AND d.n <= 160') AS refined,
       (SELECT count(*) FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 2 AND d.n <= 160) AS actual;
-- Group 3 does not exist.  The planner gives it a selectivity of 0 and one
-- row; one distinct key is assumed there, and nothing is found:
--   F = 0.15 * 1/200 = 0.00075, (0.00075 / 1) * 1000 * 1 = 0.75, one row
SELECT est('SELECT * FROM dim d WHERE d.grp = 3') AS dim_rows,
       est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 3') AS refined;
-- Two leading columns bound: grp = 1 AND sub = 10 are taken as independent,
-- 0.25 of the table, 50 rows, ndP_const = 200 * (1 - 0.75) = 50.  With half
-- of fact (id <= 500, to keep clear of a rounding boundary):
--   match = 1 * 50/200, F = 0.4 + 0.15 * 0.25 = 0.4375
--   500 * 50 * 0.4375 / 50 = 218.75
-- Through the index on (grp, y) only grp is bound (F = 0.475):
--   500 * 50 * 0.475 / 100 = 118.75
-- The join returns 400 rows.  grp = 1 and sub = 10 select the same rows, so
-- the planner's 50 rows of dim are really 100, which the less specific
-- index cannot make up for; and fact.id <= 500, a condition on another
-- column of fact taken to be independent of the join column, keeps all of
-- k(1) and 100 rows of k(2), so the values not found are partly removed
-- twice (a limitation the README states).
CREATE INDEX dim_grp_sub_y ON dim (grp, sub, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub = 10');
SELECT est('SELECT * FROM dim d WHERE d.grp = 1 AND d.sub = 10') AS dim_rows,
       est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub = 10 AND f.id <= 500') AS three_columns;
DROP INDEX dim_grp_sub_y;
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub = 10 AND f.id <= 500') AS two_columns,
       (SELECT count(*) FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub = 10 AND f.id <= 500) AS actual;
-- A condition on the MCV side that really is independent of the join
-- column: every tenth row of each value.
--   100 * 80 * 0.00475 = 38; the join returns 49 rows.
CREATE TABLE fact_b (id int, x bytea, bucket int) WITH (autovacuum_enabled = off);
INSERT INTO fact_b SELECT id, x, id % 10 FROM fact;
ANALYZE fact_b;
SELECT est('SELECT * FROM fact_b f WHERE f.bucket = 0') AS fact_rows,
       est('SELECT * FROM fact_b f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.n <= 160 AND f.bucket = 0') AS independent,
       (SELECT count(*) FROM fact_b f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.n <= 160 AND f.bucket = 0) AS actual;

--
-- A selective constant on the leading column (the reviewer's case): p2 has
-- 20000 rows, y unique, c = y % 1000, so c = 42 selects 0.1%: 20 rows and
-- ndP_const = 20000 * (1 - 0.999^1) = 20.  m2: ten values with 1000 rows
-- each (100, 200, ..., 700, 1500, 2500, 3500 and 500; c is 500 for the
-- last four) and 10000 values used once, 10001 .. 20000.
--   c = 42:  none of the ten is found; the rest, 0.5 over 10000 values,
--            matches 20000 keys by containment, 1 * 20/20000:
--            F = 0.5 * 0.001 = 0.0005, 20000 * 20 * 0.0005 / 20 = 10
--   c = 500: 500, 1500, 2500, 3500 are found (0.2):
--            F = 0.2 + 0.0005 = 0.2005, 20000 * 20 * 0.2005 / 20 = 4010
-- both exact; the standard estimate is 20000 * 20 / 20000 = 20 for both.
-- (An earlier version matched the rest against the 20 keys of the part
-- before taking the part's share again, and gave 1 row for c = 42.)
CREATE TABLE p2 (c int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p2 SELECT g % 1000, g FROM generate_series(1, 20000) g;
CREATE INDEX p2_c_y ON p2 (c, y);
CREATE TABLE m2 (x int) WITH (autovacuum_enabled = off);
INSERT INTO m2 SELECT v FROM unnest(ARRAY[100, 200, 300, 400, 600, 700, 1500, 2500, 3500, 500]) v,
                            generate_series(1, 1000);
INSERT INTO m2 SELECT 10000 + g FROM generate_series(1, 10000) g;
ANALYZE p2, m2;
SELECT pg_refjoinsel_attach('=(integer,integer)');
CALL trace('SELECT * FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 42');
CALL trace('SELECT * FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 500');
SELECT est('SELECT * FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 42') AS c_42,
       (SELECT count(*) FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 42) AS actual_42,
       est('SELECT * FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 500') AS c_500,
       (SELECT count(*) FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 500) AS actual_500;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 42') AS c_42_standard,
       est('SELECT * FROM m2 JOIN p2 ON m2.x = p2.y WHERE p2.c = 500') AS c_500_standard;
RESET pg_refjoinsel.enable;
SELECT pg_refjoinsel_detach('=(integer,integer)');

--
-- The choice among several indexes.  All else being equal, the index with
-- the most bound leading columns wins: its lookups answer the question for
-- just the rows that the query selects.
--
CREATE INDEX dim_y ON dim (y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.n <= 160') AS both_indexes;
-- whatever the order of creation
DROP INDEX dim_grp_y;
CREATE INDEX dim_grp_y ON dim (grp, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1');
-- With only the single-column index the lookups see the whole table, where
-- k(1) and k(3) are found; k(3) is not in group 1, but that cannot be known:
--   (0.55 + 0.15) / 200 * 1000 * 80 = 280
-- against 380 with the two-column index and 499 in reality.
DROP INDEX dim_grp_y;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.n <= 160') AS single_column_index;
CREATE INDEX dim_grp_y ON dim (grp, y);
DROP INDEX dim_y;
-- three leading columns bound beat two
CREATE INDEX dim_grp_sub_y ON dim (grp, sub, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub = 10');
DROP INDEX dim_grp_y;
CREATE INDEX dim_grp_y ON dim (grp, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub = 10');
-- the longer one is of no use if one of its leading columns is not bound
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.sub = 10');
DROP INDEX dim_grp_y;
-- two equally good indexes: either will do
CREATE INDEX dim_y_1 ON dim (y);
CREATE INDEX dim_y_2 ON dim (y, n);
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y') AS two_indexes;
DROP INDEX dim_y_1, dim_y_2;
-- a usable index next to unusable ones
CREATE INDEX dim_y_hash ON dim USING hash (y);
CREATE INDEX dim_y_part ON dim (y) WHERE n > 0;
CREATE INDEX dim_y_expr ON dim ((y || '\x'::bytea));
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 2 AND d.sub = 20');
DROP INDEX dim_y_hash, dim_y_part, dim_y_expr;

--
-- A three-column index: every leading column must be bound
--
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub = 10');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.sub = 10 AND 1 = d.grp');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 2 AND d.sub = 10');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.sub = 10');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.sub > 0');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
-- two different constants for one column: the first one found is used
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp = 1 AND d.grp = 2 AND d.sub = 10');
DROP INDEX dim_grp_sub_y;

--
-- Leading columns of other kinds
--
-- an expression cannot be bound, not even by a constant
CREATE INDEX dim_expr_y ON dim ((n % 2), y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.n % 2 = 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE 0 = d.n % 2');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.n % 3 = 1');
DROP INDEX dim_expr_y;
-- a boolean column: "flag" and "flag = true" are not seen as a constant
CREATE INDEX dim_flag_y ON dim (flag, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.flag');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.flag = true');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE NOT d.flag');
DROP INDEX dim_flag_y;
-- a text column: the collation of the comparison must be that of the index
CREATE INDEX dim_tag_y ON dim (tag, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.tag = ''a''');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE ''b'' = d.tag');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.tag = ''a'' COLLATE "POSIX"');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.tag LIKE ''a''');
DROP INDEX dim_tag_y;
CREATE INDEX dim_tag_y ON dim (tag COLLATE "POSIX", y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.tag = ''a''');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.tag = ''a'' COLLATE "POSIX"');
DROP INDEX dim_tag_y;
CREATE INDEX dim_tag_y ON dim (tag text_pattern_ops, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.tag = ''a''');
DROP INDEX dim_tag_y;
-- a bytea leading column bound with the attached operator itself
CREATE INDEX dim_y_y ON dim (y, y);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
DROP INDEX dim_y_y;

--
-- Clauses of unusual shapes among the conditions on the probed table
--
-- (plpgsql functions, so that the planner cannot inline them)
CREATE FUNCTION is_one(int) RETURNS bool
    LANGUAGE plpgsql IMMUTABLE AS 'BEGIN RETURN $1 = 1; END';
CREATE OPERATOR !!! (RIGHTARG = int, FUNCTION = is_one);
CREATE FUNCTION same_or_null(int, int) RETURNS bool
    LANGUAGE plpgsql IMMUTABLE CALLED ON NULL INPUT AS 'BEGIN RETURN $1 = $2; END';
CREATE OPERATOR === (LEFTARG = int, RIGHTARG = int, FUNCTION = same_or_null);
CREATE INDEX dim_grp_y ON dim (grp, y);
-- a prefix operator, a pseudoconstant qual, a NULL constant, an operator
-- without commutator and outside the index's operator family
CALL trace('SELECT * FROM fact f JOIN (SELECT * FROM dim WHERE !!! grp) d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN (SELECT * FROM dim WHERE current_user <> ''nobody'') d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp === NULL');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE 1 === d.grp');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp === 1');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.grp < 5');
-- a constant compared with another column, constant first
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE 10 = d.sub');
-- under a full join a qual without variables stays with the table
CALL trace('SELECT * FROM fact f FULL JOIN (SELECT * FROM dim WHERE current_user <> ''nobody'') d ON f.x = d.y');
CALL trace('SELECT * FROM fact f FULL JOIN (SELECT * FROM dim WHERE current_user <> ''nobody'' AND 10 = sub AND grp = 2) d ON f.x = d.y');
-- and all of them before a usable condition
CALL trace('SELECT * FROM fact f JOIN (SELECT * FROM dim WHERE !!! grp AND current_user <> ''nobody'' AND grp === NULL AND 1 === grp AND grp === 1 AND grp < 5 AND grp = 1) d ON f.x = d.y');
DROP OPERATOR !!! (NONE, int);
DROP OPERATOR === (int, int);
DROP INDEX dim_grp_y;

SELECT pg_refjoinsel_detach('=(bytea,bytea)');

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
