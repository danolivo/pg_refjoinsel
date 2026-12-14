--
-- cl_nulls: NULLs in the multi-column path, a unique index with NULLs on
-- the probed side, self-joins through one statistics object, and the clamp
-- of the selectivity at (1 - nullP) / ndP_c.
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

--
-- mq (1000 rows): half of the join column id is NULL.
--   (1, NULL) 300, (2, NULL) 200, (1, 5) 150, (2, 5) 50, (1, 7) 50,
--   (2, 8) 50, (1, 100 + g) and (2, 300 + g) once each, g = 1 .. 100
--   t: {1: 0.6, 2: 0.4}; id: nullfrac 0.5, MCV {5: 0.2, 7: 0.05, 8: 0.05},
--   nd 203; statistics (mcv) on (t, id) with the six repeated pairs
-- pq (200 rows): id primary key, 5, 8, 101 .. 150, 1001 .. 1148
--
CREATE TABLE mq (t int, id int) WITH (autovacuum_enabled = off);
INSERT INTO mq SELECT 1, NULL FROM generate_series(1, 300);
INSERT INTO mq SELECT 2, NULL FROM generate_series(1, 200);
INSERT INTO mq SELECT 1, 5 FROM generate_series(1, 150);
INSERT INTO mq SELECT 2, 5 FROM generate_series(1, 50);
INSERT INTO mq SELECT 1, 7 FROM generate_series(1, 50);
INSERT INTO mq SELECT 2, 8 FROM generate_series(1, 50);
INSERT INTO mq SELECT 1, 100 + g FROM generate_series(1, 100) g;
INSERT INTO mq SELECT 2, 300 + g FROM generate_series(1, 100) g;
CREATE STATISTICS s_mq (mcv) ON t, id FROM mq;
ALTER STATISTICS s_mq SET STATISTICS 6;
CREATE TABLE pq (id int PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO pq VALUES (5), (8);
INSERT INTO pq SELECT 100 + g FROM generate_series(1, 50) g;
INSERT INTO pq SELECT 1000 + g FROM generate_series(1, 148) g;
ANALYZE mq, pq;
SELECT attname, null_frac, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'mq' ORDER BY 1;
SELECT most_common_vals, most_common_freqs
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' AND statistics_name = 's_mq';

--
-- 1. M with NULLs in the join column and a test on a non-group column.
--   mq.t = 1: same_sel = nongroup_sel = 0.6
--   items: (1, NULL), (2, NULL) skipped (not counted anywhere);
--   (1, 5) passes, found; (2, 5) fails (0.05); (1, 7) passes, not found;
--   (2, 8) fails (0.05): mass_passing 0.2, mass_excluded 0.1, nexcluded 0
--   avail: the tests together with id IS NOT NULL, as the planner
--   estimates them with s_mq: items (1, 5), (1, 7) match, mcv_sel 0.2,
--   base 0.6 * 0.2 + 0.6 * 0.05 = 0.15; simple 0.6 * 0.5 = 0.3,
--   other = 0.3 - 0.15 = 0.15 (at most 1 - 0.8): 0.35
--   avail = min(0.35, 1 - 0.5 - 0.1) = 0.35, rest = 0.35 - 0.2 = 0.15
--   ndM' = 203 * (1 - 0.4 ^ (1000/203)) = 200.8 -> 201, ndM_rest = 199
--   nd_P = 200 (primary key), ndP_rest = 199: match 1
--   F = 0.15 + 0.15 = 0.3, selec = 0.3 / 200 / 0.6 = 0.0025
--   600 * 200 * 0.0025 = 300
-- The join returns 150 + 50 = 200; the core: 600 * 200 * 0.5 / 203 = 295.6
--
CALL trace('SELECT * FROM mq JOIN pq ON mq.id = pq.id WHERE mq.t = 1');
SELECT chk('SELECT * FROM mq JOIN pq ON mq.id = pq.id WHERE mq.t = 1', 300) AS m_nulls,
       (SELECT count(*) FROM mq JOIN pq ON mq.id = pq.id WHERE mq.t = 1) AS actual;

--
-- 2. P with a unique column (not a primary key), half of it NULL.
--   pu (400 rows): the 200 ids of pq and 200 NULLs
--   nd_P = 400 * (1 - 0.5) = 200 (rows with a NULL key are not values),
--   nullP = 0.5; the rest as in 1:
--   selec = 0.5 / 200 * 0.3 / 0.6 = 0.00125, 600 * 400 * selec = 300
-- The NULL rows of P change nothing: they double |P| and halve selec.
--
CREATE TABLE pu (id int UNIQUE, n int) WITH (autovacuum_enabled = off);
INSERT INTO pu SELECT id, 1 FROM pq;
INSERT INTO pu SELECT NULL, 2 FROM generate_series(1, 200);
ANALYZE pu;
CALL trace('SELECT * FROM mq JOIN pu ON mq.id = pu.id WHERE mq.t = 1');
SELECT chk('SELECT * FROM mq JOIN pu ON mq.id = pu.id WHERE mq.t = 1', 300) AS p_unique_nulls,
       (SELECT count(*) FROM mq JOIN pu ON mq.id = pu.id WHERE mq.t = 1) AS actual;

--
-- 3. A self-join through one statistics object.  m: the data of
-- cl_multicol, statistics (mcv, ndistinct) on (a, b), indexes on (a, b)
-- and on (c, a, b).  The probed side has the same MCV statistics, so it
-- is not uniform, and the multi-column path declines both orientations
-- ("MCV statistics on both sides"); probing would give 1000 * 1000 / 304 =
-- 3289 against an actual 300^2 + 200^2 + 100^2 + 100^2 + 300 = 150300.
-- The per-column path declines as well (MCV lists on both sides), so the
-- core estimate stands, in both alias orders: 22590.
--
CREATE TABLE m (id int, a int, b int, c int) WITH (autovacuum_enabled = off);
INSERT INTO m SELECT g, 1, 1 FROM generate_series(1, 300) g;
INSERT INTO m SELECT g, 2, 2 FROM generate_series(301, 500) g;
INSERT INTO m SELECT g, 3, 3 FROM generate_series(501, 600) g;
INSERT INTO m SELECT g, 4, 4 FROM generate_series(601, 700) g;
INSERT INTO m SELECT g, 300 + g, 300 + g FROM generate_series(701, 1000) g;
UPDATE m SET c = id % 10;
CREATE STATISTICS s_m (mcv, ndistinct) ON a, b FROM m;
ALTER STATISTICS s_m SET STATISTICS 4;
CREATE INDEX m_ab ON m (a, b);
CREATE INDEX m_cab ON m (c, a, b);
ANALYZE m;
CALL trace('SELECT * FROM m m1 JOIN m m2 ON m1.a = m2.a AND m1.b = m2.b');
SELECT chk('SELECT * FROM m m1 JOIN m m2 ON m1.a = m2.a AND m1.b = m2.b', 22590) AS self_join,
       chk('SELECT * FROM m m2 JOIN m m1 ON m1.a = m2.a AND m1.b = m2.b', 22590) AS swapped;
SET pg_refjoinsel.clauselist = off;
SELECT est('SELECT * FROM m m1 JOIN m m2 ON m1.a = m2.a AND m1.b = m2.b') AS core;
SET pg_refjoinsel.clauselist = on;
--   With c = 3 on either side: declined in the same way, core estimate
--   2259 in every order.  (The join returns 15030.)  The geometric mean
--   for a tie of the two orientations is no longer reachable by a
--   self-join.
CALL trace('SELECT * FROM m m1 JOIN m m2 ON m1.a = m2.a AND m1.b = m2.b WHERE m2.c = 3');
SELECT chk('SELECT * FROM m m1 JOIN m m2 ON m1.a = m2.a AND m1.b = m2.b WHERE m2.c = 3', 2259) AS self_join_c,
       chk('SELECT * FROM m m2 JOIN m m1 ON m1.a = m2.a AND m1.b = m2.b WHERE m2.c = 3', 2259) AS swapped,
       chk('SELECT * FROM m m1 JOIN m m2 ON m1.a = m2.a AND m1.b = m2.b WHERE m1.c = 3', 2259) AS other_side;

--
-- 4. The clamp at (1 - nullP) / ndP_c.  The MCV list of (t, id) is stale:
-- ANALYZE of a column list does not rebuild extended statistics.
--   m4 at the first ANALYZE: (1, 5) 500 rows (n = 1 .. 500), (1, 7) 300,
--   (1, 1000 + g) 200; statistics (mcv) on (t, id) with 2 items,
--   (1, 5) 0.5, (1, 7) 0.3; id: MCV {5: 0.5, 7: 0.3}, nd 202
--   then t = 2 except for n <= 250, and ANALYZE m4 (t): t {2: 0.75, 1: 0.25}
--   m4.t = 1: same_sel = nongroup_sel = 0.25 (per column); both items pass
--   by the stale list: mass_passing 0.8 > 0.25
--   avail: t = 1 AND id IS NOT NULL with s_m4: mcv_sel 0.8, base 0.8,
--   simple 0.25, other 0: 0.8; avail = max(min(0.8, 1), 0.8) = 0.8
--   5 found (0.5), 7 not: rest 0, F = 0.5
--   selec = 1/200 * 0.5 / 0.25 = 0.01 > 1/200: clamped to 0.005
--   250 * 200 * 0.005 = 250 (unclamped: 500); the join returns 250
--
CREATE TABLE m4 (n int, t int, id int) WITH (autovacuum_enabled = off);
INSERT INTO m4 SELECT g, 1, 5 FROM generate_series(1, 500) g;
INSERT INTO m4 SELECT g, 1, 7 FROM generate_series(501, 800) g;
INSERT INTO m4 SELECT g, 1, 200 + g FROM generate_series(801, 1000) g;
CREATE STATISTICS s_m4 (mcv) ON t, id FROM m4;
ALTER STATISTICS s_m4 SET STATISTICS 2;
ANALYZE m4;
UPDATE m4 SET t = 2 WHERE n > 250;
ANALYZE m4 (t);
SELECT attname, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'm4' AND attname IN ('t', 'id') ORDER BY 1;
SELECT most_common_vals, most_common_freqs
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' AND statistics_name = 's_m4';
CREATE TABLE pk (id int PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO pk VALUES (5);
INSERT INTO pk SELECT 1000 + g FROM generate_series(1, 199) g;
ANALYZE pk;
CALL trace('SELECT * FROM m4 JOIN pk ON m4.id = pk.id WHERE m4.t = 1');
SELECT chk('SELECT * FROM m4 JOIN pk ON m4.id = pk.id WHERE m4.t = 1', 250) AS clamped,
       (SELECT count(*) FROM m4 JOIN pk ON m4.id = pk.id WHERE m4.t = 1) AS actual;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
