--
-- cl_skew: the multi-column path is declined when the probed side P may
-- be skewed on the group columns: no unique index has all its key columns
-- among them, and either MCV statistics of P cover them or every one of
-- them has a per-column MCV list.  The formula takes every combination of
-- P to be equally frequent, which a many-to-many join breaks.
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
CREATE FUNCTION est_core(query text) RETURNS numeric
LANGUAGE sql SET pg_refjoinsel.clauselist = off
RETURN est(query);

--
-- m (1000 rows), as in cl_multicol: (1, 1) 300, (2, 2) 200, (3, 3) 100,
-- (4, 4) 100, 300 unique pairs; MCV {1, 2, 3, 4} per column, nd 304;
-- statistics (mcv, ndistinct) on (a, b), 4 items, ndistinct 304.
--
CREATE TABLE m (id int, a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m SELECT g, 1, 1 FROM generate_series(1, 300) g;
INSERT INTO m SELECT g, 2, 2 FROM generate_series(301, 500) g;
INSERT INTO m SELECT g, 3, 3 FROM generate_series(501, 600) g;
INSERT INTO m SELECT g, 4, 4 FROM generate_series(601, 700) g;
INSERT INTO m SELECT g, 300 + g, 300 + g FROM generate_series(701, 1000) g;
CREATE STATISTICS s_m (mcv, ndistinct) ON a, b FROM m;
ALTER STATISTICS s_m SET STATISTICS 4;
ANALYZE m;

--
-- 1. p1 (200 rows), heavy combinations, no statistics object:
--   (1, 1) 20 rows, (3, 3) 20, (2, 999), (999, 4),
--   (1000 + g, 1000 + g), g = 1 .. 158
--   per column: x and y both MCV {1: 0.1, 3: 0.1}, nd 162; plain index
-- Every group column of p1 has an MCV list: declined, and the per-column
-- path declines too (MCV lists on both sides): the core.
--   eqjoinsel for m.a = p1.x (and the same for m.b = p1.y):
--     matched 1 and 3: 0.3 * 0.1 + 0.1 * 0.1 = 0.04
--     m: matched 0.4, unmatched 0.3, other 0.3; p1: matched 0.2,
--     unmatched 0, other 0.8
--     totalsel1 = 0.04 + 0.3 * 0.8 / 160 + 0.3 * 0.8 / 160 = 0.043
--     totalsel2 = 0.04 + 0 + 0.8 * (0.3 + 0.3) / 302 = 0.0415894
--     selec = 0.0415894
--   1000 * 200 * 0.0415894 ^ 2 = 345.9
-- The join returns 300 * 20 + 100 * 20 + 158 = 8158.  (Applied, the
-- path would give 1000 * 200 * 0.56 / 162 = 691.)
--
CREATE TABLE p1 (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p1 SELECT 1, 1 FROM generate_series(1, 20);
INSERT INTO p1 SELECT 3, 3 FROM generate_series(1, 20);
INSERT INTO p1 VALUES (2, 999), (999, 4);
INSERT INTO p1 SELECT 1000 + g, 1000 + g FROM generate_series(1, 158) g;
CREATE INDEX p1_xy ON p1 (x, y);
ANALYZE p1;
SELECT attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'p1' ORDER BY 1;
CALL trace('SELECT * FROM m JOIN p1 ON m.a = p1.x AND m.b = p1.y');
SELECT chk('SELECT * FROM m JOIN p1 ON m.a = p1.x AND m.b = p1.y', 346) AS skewed,
       est_core('SELECT * FROM m JOIN p1 ON m.a = p1.x AND m.b = p1.y') AS core,
       (SELECT count(*) FROM m JOIN p1 ON m.a = p1.x AND m.b = p1.y) AS actual;

--
-- 2. p2 (200 rows): x as in p1, y unique, so no combination can be heavy:
--   x = 1: (1, 1) and (1, 5001 .. 5019); x = 3: (3, 3), (3, 6001 .. 6019);
--   (2, 999), (999, 4), (1000 + g, 1000 + g), g = 1 .. 158
--   x: MCV {1: 0.1, 3: 0.1}, nd 162; y: no MCV list, nd 200
-- Applied.  nd_P = 162 * 200 clamped to 200, as for p in cl_multicol:
--   (1, 1), (3, 3) found, (2, 2), (4, 4) not; F = 0.4 + 0.3 * 198/300
--   = 0.598, 1000 * 200 * 0.598 / 200 = 598  (the join returns 558)
-- The core: 1000 * 200 * 0.0415894 / 304 = 27.4
--
CREATE TABLE p2 (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p2 VALUES (1, 1), (3, 3), (2, 999), (999, 4);
INSERT INTO p2 SELECT 1, 5000 + g FROM generate_series(1, 19) g;
INSERT INTO p2 SELECT 3, 6000 + g FROM generate_series(1, 19) g;
INSERT INTO p2 SELECT 1000 + g, 1000 + g FROM generate_series(1, 158) g;
CREATE INDEX p2_xy ON p2 (x, y);
ANALYZE p2;
SELECT attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'p2' ORDER BY 1;
CALL trace('SELECT * FROM m JOIN p2 ON m.a = p2.x AND m.b = p2.y');
SELECT chk('SELECT * FROM m JOIN p2 ON m.a = p2.x AND m.b = p2.y', 598) AS one_column_unique,
       est_core('SELECT * FROM m JOIN p2 ON m.a = p2.x AND m.b = p2.y') AS core,
       (SELECT count(*) FROM m JOIN p2 ON m.a = p2.x AND m.b = p2.y) AS actual;

--
-- 3. p3 (200 rows): MCV lists on both columns, but every pair is unique,
-- with a UNIQUE index on (x, y):
--   x = 1: (1, 1), (1, 5001 .. 5019); y = 1 also: (7001 .. 7019, 1)
--   x = 3: (3, 3), (3, 6001 .. 6019); y = 3 also: (8001 .. 8019, 3)
--   (2, 999), (999, 4), (1000 + g, 1000 + g), g = 1 .. 120
--   x and y: MCV {1: 0.1, 3: 0.1}, nd 162
-- Applied: the unique index makes every combination equally frequent.
--   nd_P = 200 * (1 - 0) = 200 (unique index); F = 0.4 + 0.3 * 198/300
--   = 0.598  ->  598  (the join returns 300 + 100 + 120 = 520)
-- The core: as for p1, 345.9.
--
CREATE TABLE p3 (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p3 VALUES (1, 1), (3, 3), (2, 999), (999, 4);
INSERT INTO p3 SELECT 1, 5000 + g FROM generate_series(1, 19) g;
INSERT INTO p3 SELECT 7000 + g, 1 FROM generate_series(1, 19) g;
INSERT INTO p3 SELECT 3, 6000 + g FROM generate_series(1, 19) g;
INSERT INTO p3 SELECT 8000 + g, 3 FROM generate_series(1, 19) g;
INSERT INTO p3 SELECT 1000 + g, 1000 + g FROM generate_series(1, 120) g;
CREATE UNIQUE INDEX p3_xy ON p3 (x, y);
ANALYZE p3;
SELECT attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'p3' ORDER BY 1;
CALL trace('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y');
SELECT chk('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y', 598) AS unique_pairs,
       est_core('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y') AS core,
       (SELECT count(*) FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y) AS actual;
-- the same rows with a plain index: both columns have MCV lists, declined
DROP INDEX p3_xy;
CREATE INDEX p3_xy ON p3 (x, y);
CALL trace('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y');
SELECT chk('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y', 346) AS plain_index;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
