--
-- cl_consistency: the join estimate and the parameterized inner scan use
-- the same selectivity of the group (DESIGN-clauselist.md, section 5):
--   join rows      = |O'| * |R'| * sel_G * orig(remainder)
--   rows per probe = R.tuples * sel_G * orig(R's restrictions and the
--                    remainder)
-- and the clauses the module does not take are still estimated by the core.
--
-- chk(query, derived) prints the estimate, and "(derived N)" if it differs
-- from the hand-derived number; see cl_multicol for the formula.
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
SET max_parallel_workers_per_gather = 0;

--
-- m (10000 rows), a = b in every row:
--   (1, 1) 3000 rows, (2, 2) 2000, (3, 3) 1000, (4, 4) 1000,
--   (1000 + g, 1000 + g) once each, g = 1 .. 3000
--   per column: MCV {1, 2, 3, 4} with 0.3, 0.2, 0.1, 0.1, nd 3004
--   c = id % 10: ten values, 0.1 each
--   statistics (mcv, ndistinct) on (a, b), 4 items; ndistinct 3004
--   index on (a, b) for the parameterized scans of m
-- p (200 rows), unique x and y, index on (x, y):
--   (1, 1), (3, 3), (2, 999), (999, 4), (1000 + g, 1000 + g), g = 1 .. 196
--
-- sel_G: (1, 1), (3, 3) found, (2, 2), (4, 4) not: mass_found 0.4, rest 0.3
--   ndM_rest = 3004 - 4 = 3000, ndP_rest = 198, match = 0.066
--   F = 0.4 + 0.3 * 0.066 = 0.4198, sel_G = F / 200 = 0.002099
--   join: 10000 * 200 * sel_G = 4198 (the join returns 3000 + 1000 + 196)
--   m inner: 10000 * sel_G = 20.99 rows per row of p
--   p inner: 200 * sel_G = 0.42 rows per row of m (shown as 1)
--
CREATE TABLE m (id int, a int, b int, c int) WITH (autovacuum_enabled = off);
INSERT INTO m SELECT g, 1, 1 FROM generate_series(1, 3000) g;
INSERT INTO m SELECT g, 2, 2 FROM generate_series(3001, 5000) g;
INSERT INTO m SELECT g, 3, 3 FROM generate_series(5001, 6000) g;
INSERT INTO m SELECT g, 4, 4 FROM generate_series(6001, 7000) g;
INSERT INTO m SELECT g, g - 6000, g - 6000 FROM generate_series(7001, 10000) g;
UPDATE m SET c = id % 10;
CREATE STATISTICS s_m (mcv, ndistinct) ON a, b FROM m;
ALTER STATISTICS s_m SET STATISTICS 4;
CREATE INDEX m_ab ON m (a, b);
CREATE TABLE p (x int, y int, n int) WITH (autovacuum_enabled = off);
INSERT INTO p VALUES (1, 1, 1), (3, 3, 2), (2, 999, 3), (999, 4, 4);
INSERT INTO p SELECT 1000 + g, 1000 + g, 4 + g FROM generate_series(1, 196) g;
CREATE INDEX p_xy ON p (x, y);
VACUUM ANALYZE m, p;
SELECT attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'm' AND attname IN ('a', 'b') ORDER BY 1;
SELECT most_common_vals, most_common_freqs, n_distinct
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs';
SELECT count(*) AS actual FROM m JOIN p ON m.a = p.x AND m.b = p.y;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 4198) AS join_rows;

SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_bitmapscan = off;
SET enable_memoize = off;
SET enable_material = off;
--
-- m inner: 21 rows per row of p, 200 * 20.99 = 4198.  One trace line,
-- although the group is estimated for the join and for the scans of both
-- sides (the cache).
--
CALL trace('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y');
SELECT explain_rows('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y');
-- the core: 10000 / 3004 / 3004 = 0.0011 rows per row (shown as 1), the
-- join 0.22 (shown as 1)
SET pg_refjoinsel.clauselist = off;
SELECT explain_rows('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y');
SET pg_refjoinsel.clauselist = on;
--
-- A restriction of the inner side is applied on top, by the core:
--   m.c > 5 selects 0.4; rows per row of p 10000 * 0.002099 * 0.4 = 8.4;
--   join 4000 * 200 * 0.002099 = 1679.2 = 200 * 8.396
--
SELECT explain_rows('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y WHERE m.c > 5');
SELECT chk('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y WHERE m.c > 5', 1679) AS restricted;
--
-- A restriction of the outer side changes only the number of loops:
--   p.n <= 100 selects 100 rows; join 10000 * 100 * 0.002099 = 2099,
--   20.99 rows per loop
--
SELECT explain_rows('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y WHERE p.n <= 100');
--
-- An index of m on a alone: the index condition is a subset of the group,
-- b = p.y is a filter.  The rows of the scan are those of the whole
-- group (21 per row); index costing asks for the subset only.
--
DROP INDEX m_ab;
CREATE INDEX m_a ON m (a);
SELECT explain_rows('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y');
DROP INDEX m_a;
--
-- p inner (m has no index now): 0.42 rows per row of m, shown as 1; the
-- join 4198 = 10000 * 0.42.
--
SELECT explain_rows('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
CREATE INDEX m_ab ON m (a, b);
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_bitmapscan;
RESET enable_memoize;
RESET enable_material;

--
-- The remainder.  Clauses that are not candidates are left to the core,
-- and multiplied with sel_G.
--
-- m.c < p.x: not an equality, DEFAULT_INEQ_SEL = 1/3
--   4198 / 3 = 1399.3
SET pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM m JOIN p ON m.c < p.x', 666667) AS core_lt;
SET pg_refjoinsel.clauselist = on;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y AND m.c < p.x');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y AND m.c < p.x', 1399) AS with_lt;
-- an OR of conditions on the two tables: 0.1 + 0.005 - 0.0005 = 0.1045
--   4198 * 0.1045 = 438.7
SET pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM m JOIN p ON (m.c = 3 OR p.x = 1)', 209000) AS core_or;
SET pg_refjoinsel.clauselist = on;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y AND (m.c = 3 OR p.x = 1)', 439) AS with_or;
-- an OR of the join clauses themselves is not a candidate either
--   m.a = p.x OR m.b = p.y: s1 + s2 - s1 * s2 with s = 1 / 3004 each,
--   alone: 2000000 * 0.00066557 = 1331.1
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x OR m.b = p.y', 1331) AS or_of_joins;
-- an equality of expressions: 1 / max(200, 200) (default numbers of
-- distinct values): 4198 / 200 = 20.99
SET pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM m JOIN p ON m.a + 0 = p.y + 1', 10000) AS core_expr;
SET pg_refjoinsel.clauselist = on;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y AND m.a + 0 = p.y + 1', 21) AS with_expr;
-- the three together: 4198 / 3 * 0.1045 / 200 = 0.73
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y AND m.c < p.x AND (m.c = 3 OR p.x = 1) AND m.a + 0 = p.y + 1', 1) AS all_three;
-- The remainder in the parameterized scan of m: the join clauses that are
-- not candidates become filters of the scan and are estimated there too:
--   m.c < p.x: rows per row of p 20.99 / 3 = 7.0, join 1399.3
--   OR:        rows per row of p 20.99 * 0.1045 = 2.19, join 438.7
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_bitmapscan = off;
SET enable_memoize = off;
SET enable_material = off;
SELECT explain_rows('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y AND m.c < p.x');
SELECT explain_rows('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y AND (m.c = 3 OR p.x = 1)');
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_bitmapscan;
RESET enable_memoize;
RESET enable_material;

--
-- A third table, one join step at a time.  q (40 rows) holds x = 1 .. 40;
-- q.x = p.n joins q to p (a group of its own: no MCV list on either side
-- of it, so the core: 1 / max(40, 200)).
--   m and p first: 4198; then q: 4198 * 40 / 200 = 839.6
-- The order the planner picks must not change the estimate.
--
CREATE TABLE q (x int PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO q SELECT g FROM generate_series(1, 40) g;
ANALYZE q;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y JOIN q ON q.x = p.n', 840) AS three_tables;
SET join_collapse_limit = 1;
SELECT chk('SELECT * FROM (q JOIN p ON q.x = p.n) JOIN m ON m.a = p.x AND m.b = p.y', 840) AS q_p_first;
SELECT chk('SELECT * FROM (m CROSS JOIN q) JOIN p ON m.a = p.x AND m.b = p.y AND q.x = p.n', 840) AS m_q_first;
RESET join_collapse_limit;

-- Leave nothing behind
RESET max_parallel_workers_per_gather;
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
