--
-- cl_percol: the per-column path of the clause-list detour.  A group with
-- one clause and no test on a non-group column of a statistics object goes
-- through rjs_pair_selectivity(), as the operator estimators of main do;
-- the numbers must be the same, with no operator attached.  The data and
-- the derivations are those of basic.sql, with integer keys:
--
--   selectivity = (1 - nullP) / ndP * F,
--   F = mass_found + rest * match, at least min(last MCV freq, 0.1) * match
--
-- chk(query, derived) prints the estimate, and "(derived N)" if it differs
-- from the hand-derived number.
--
\set ECHO none
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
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
DROP SCHEMA IF EXISTS rjs CASCADE;
DROP ROLE IF EXISTS regress_rjs_cl_user;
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

-- The estimate, followed by the hand-derived number if they differ
CREATE FUNCTION chk(query text, derived numeric) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    e numeric := est(query);
BEGIN
    RETURN e::text || CASE WHEN e = derived THEN '' ELSE ' (derived ' || derived || ')' END;
END $$;

-- Plan a query with the trace on and show nothing but the trace
CREATE PROCEDURE trace(query text)
LANGUAGE plpgsql SET pg_refjoinsel.trace = on AS $$
BEGIN
    EXECUTE 'EXPLAIN ' || query;
END $$;
\set VERBOSITY terse
\set ECHO all

LOAD 'pg_refjoinsel';
SET pg_refjoinsel.clauselist = on;

--
-- fact.x (1000 rows): 1 400 rows, 2 300, 3 150, 1001 .. 1150 once each:
--   MCV {1, 2, 3} with 0.4, 0.3, 0.15, rest 0.15, nd 153.  x2 = x.
-- dimensions, unique keys, no MCV list:
--   dim_some   200 keys: 1, 3 and 1001 .. 1198; 2 is missing
--   dim_all    200 keys: 1, 2, 3 and 1001 .. 1197
--   dim_none   200 keys: 1001 .. 1200
--   dim_heavy    5 keys: 1, 2, 3, 9001, 9002
--
CREATE TABLE fact (id int, x int, x2 int) WITH (autovacuum_enabled = off);
INSERT INTO fact SELECT g, 1 FROM generate_series(1, 400) g;
INSERT INTO fact SELECT g, 2 FROM generate_series(401, 700) g;
INSERT INTO fact SELECT g, 3 FROM generate_series(701, 850) g;
INSERT INTO fact SELECT g, 150 + g FROM generate_series(851, 1000) g;
UPDATE fact SET x2 = x;
CREATE INDEX fact_x ON fact (x);
CREATE TABLE dim_some (y int PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_some VALUES (1, 1), (3, 3);
INSERT INTO dim_some SELECT 1000 + g, g FROM generate_series(1, 198) g;
CREATE TABLE dim_all (y int PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_all VALUES (1, 1), (2, 2), (3, 3);
INSERT INTO dim_all SELECT 1000 + g, g FROM generate_series(1, 197) g;
CREATE TABLE dim_none (y int PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_none SELECT 1000 + g, g FROM generate_series(1, 200) g;
CREATE TABLE dim_heavy (y int PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_heavy VALUES (1, 1), (2, 2), (3, 3), (9001, 4), (9002, 5);
ANALYZE fact, dim_some, dim_all, dim_none, dim_heavy;
SELECT tablename, attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats
 WHERE schemaname = 'rjs' AND attname IN ('x', 'y')
 ORDER BY 1, 2;

--
-- The core (clauselist = off, nothing attached):
--   1000 * 200 / 200 = 1000 for the three, 1000 * 5 / 153 = 32.7
--
SET pg_refjoinsel.clauselist = off;
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y', 1000) AS dim_some,
       chk('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y', 1000) AS dim_all,
       chk('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y', 1000) AS dim_none,
       chk('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y', 33) AS dim_heavy;
SET pg_refjoinsel.clauselist = on;

--
-- Through the detour, nothing attached:
--   dim_some:  (0.4 + 0.15 + 0.15 * 1) / 200      -> 700
--   dim_all:   (0.85 + 0.15 * 1) / 200            -> 1000
--   dim_none:  (0.0 + 0.15 * 1) / 200             -> 150
--   dim_heavy: (0.85 + 0.15 * 2/150) / 5          -> 852
-- One trace line per pair, in the format of main, and no group line: no
-- statistics object is involved.
--
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_none d ON d.y = f.x');
CALL trace('SELECT * FROM dim_heavy d JOIN fact f ON f.x = d.y');
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y', 700) AS dim_some,
       chk('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y', 1000) AS dim_all,
       chk('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y', 150) AS dim_none,
       chk('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y', 852) AS dim_heavy;
-- the operands or the tables swapped
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON d.y = f.x', 700) AS swapped_op,
       chk('SELECT * FROM dim_some d JOIN fact f ON f.x = d.y', 700) AS swapped_rel,
       chk('SELECT * FROM dim_some d, fact f WHERE d.y = f.x', 700) AS where_form;
-- outer joins: the same selectivity, at least the rows of the preserved
-- side: 1000, max(150, 200) = 200, 852
SELECT chk('SELECT * FROM fact f LEFT JOIN dim_none d ON f.x = d.y', 1000) AS left_fact,
       chk('SELECT * FROM dim_none d LEFT JOIN fact f ON f.x = d.y', 200) AS left_dim,
       chk('SELECT * FROM dim_heavy d LEFT JOIN fact f ON f.x = d.y', 852) AS left_heavy;
-- A condition on the join column is applied to the MCV values, as in main:
--   x <> 1: same_sel 0.6, 1 excluded (0.4); 2 not found, 3 found
--   avail = min(0.6, 0.6), rest = 0.6 - 0.45 = 0.15
--   ndM_rest = 153 - 2 - 1 = 150 <= ndP_rest = 199: match 1
--   F = 0.15 + 0.15 = 0.3, 600 * 200 * 0.3 / 200 / 0.6 = 300, which is exact
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.x <> 1', 300) AS filtered,
       (SELECT count(*) FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.x <> 1) AS actual;
-- max_probes = 1: only 1 is looked up
--   dim_some (found):     (0.4 + 0.6 * 1) / 200 -> 1000
--   dim_none (not found): (0.0 + 0.6 * 1) / 200 -> 600
SET pg_refjoinsel.max_probes = 1;
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y', 1000) AS dim_some,
       chk('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y', 600) AS dim_none;
RESET pg_refjoinsel.max_probes;
-- MCV lists on both sides: declined, left to eqjoinsel (the remainder)
CALL trace('SELECT * FROM fact f1 JOIN fact f2 ON f1.x = f2.x');
SELECT est('SELECT * FROM fact f1 JOIN fact f2 ON f1.x = f2.x') AS both_mcv;
SET pg_refjoinsel.clauselist = off;
SELECT est('SELECT * FROM fact f1 JOIN fact f2 ON f1.x = f2.x') AS both_mcv_core;
SET pg_refjoinsel.clauselist = on;

--
-- The operator estimators of main give the same numbers, with the detour
-- off, and with both on (the detour estimates the clause; the operator
-- estimator is not reached, or finds the cached result).
--
SELECT pg_refjoinsel_attach('=(integer,integer)', with_restrict => true);
SET pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y', 700) AS dim_some,
       chk('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y', 1000) AS dim_all,
       chk('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y', 150) AS dim_none,
       chk('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y', 852) AS dim_heavy;
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.x <> 1', 300) AS filtered;
SET pg_refjoinsel.clauselist = on;
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y', 700) AS dim_some,
       chk('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y', 1000) AS dim_all,
       chk('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y', 150) AS dim_none,
       chk('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y', 852) AS dim_heavy;
-- With the operator attached, x <> 1 uses neqsel still (the negator is not
-- attached), so the filter is applied as before.
SELECT chk('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.x <> 1', 300) AS filtered;
-- A declined pair is reported once, although the remainder goes to the
-- operator estimator, which declines it again (from the cache).
-- dim_raw2 was never analyzed and has a plain index: unknown ndistinct.
CREATE TABLE dim_raw2 (y int, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_raw2 SELECT y, n FROM dim_some;
CREATE INDEX dim_raw2_y ON dim_raw2 (y);
CALL trace('SELECT * FROM fact f JOIN dim_raw2 d ON f.x = d.y');
SELECT pg_refjoinsel_detach('=(integer,integer)');

--
-- A parameterized index scan of fact: inner rows per loop times outer rows
-- is the join estimate.
--   dim_heavy outer: 1000 * 0.1704 = 170.4 rows per row, join 852
--   dim_all outer:   1000 * 0.005  = 5 rows per row, join 1000
-- With clauselist = off: 1000 / 153 = 6.5 rows per row whatever the outer
-- table is, join 33 and 1000.
--
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_bitmapscan = off;
SET enable_memoize = off;
SET enable_material = off;
SELECT explain_rows('SELECT * FROM dim_heavy d JOIN fact f ON f.x = d.y');
SELECT explain_rows('SELECT * FROM dim_all d JOIN fact f ON f.x = d.y');
SET pg_refjoinsel.clauselist = off;
SELECT explain_rows('SELECT * FROM dim_heavy d JOIN fact f ON f.x = d.y');
SET pg_refjoinsel.clauselist = on;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_bitmapscan;
RESET enable_memoize;
RESET enable_material;

--
-- Different tables in one join step: fact joined to dim_some and dim_heavy
-- at once (the cross join of the two is built first).  Two groups,
-- {fact, dim_some} and {fact, dim_heavy}, one clause each, per-column:
--   1000 * 200 * 5 * 0.0035 * 0.1704 = 596.4
-- The same in the order the planner chooses itself:
--   fact with dim_some: 700, then with dim_heavy: 700 * 5 * 0.1704 = 596.4
-- The join returns: 1 has 400 rows in fact, 3 has 150 (both keys in both
-- dimensions, x2 = x): 550.
--
SET join_collapse_limit = 1;
CALL trace('SELECT * FROM (dim_some s CROSS JOIN dim_heavy t) JOIN fact f ON f.x = s.y AND f.x2 = t.y');
SELECT explain_rows('SELECT * FROM (dim_some s CROSS JOIN dim_heavy t) JOIN fact f ON f.x = s.y AND f.x2 = t.y');
SELECT chk('SELECT * FROM (dim_some s CROSS JOIN dim_heavy t) JOIN fact f ON f.x = s.y AND f.x2 = t.y', 596) AS one_step;
RESET join_collapse_limit;
SELECT chk('SELECT * FROM dim_some s, dim_heavy t, fact f WHERE f.x = s.y AND f.x2 = t.y', 596) AS planner_order,
       (SELECT count(*) FROM dim_some s, dim_heavy t, fact f WHERE f.x = s.y AND f.x2 = t.y) AS actual;
SET pg_refjoinsel.clauselist = off;
-- the core: 1000 * 200 * 5 / 200 / 153 = 32.7
SELECT chk('SELECT * FROM dim_some s, dim_heavy t, fact f WHERE f.x = s.y AND f.x2 = t.y', 33) AS core;
SET pg_refjoinsel.clauselist = on;
-- Two clauses between the same pair, one refined, one declined.  fact has
-- no statistics object, so the multi-column path does not apply; then
--   f.x = d.y: per-column, 0.00075
--   f.x2 = d.n: declined (dim_none.n is not indexed), core 1 / max(153, 200)
--   1000 * 200 * 0.00075 / 200 = 0.75  (the core: 5)
CALL trace('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y AND f.x2 = d.n');
SELECT chk('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y AND f.x2 = d.n', 1) AS mixed;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
