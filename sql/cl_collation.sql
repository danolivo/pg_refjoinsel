--
-- cl_collation: non-deterministic collations and the clause-list detour.
-- Two different strings may be equal under such a collation, so looking
-- the MCV items up one by one and adding their frequencies would be wrong:
-- neither the multi-column nor the per-column path may apply.
--
-- ICU is needed; it runs in a UTF8 database of its own, as collation.sql.
-- Without ICU the test is skipped: this expected output is that of a build
-- without ICU; a build with ICU needs an alternative output.
--
-- (The collation "unicode" has provider 'i' even in a build without ICU;
-- the collations imported from ICU by initdb are named *-x-icu.)
SELECT count(*) > 0 AS have_icu FROM pg_collation WHERE collname LIKE '%-x-icu' \gset
\if :have_icu
\else
\quit
\endif
\set VERBOSITY terse
SELECT current_database() AS regression_db \gset
SET client_min_messages = warning;
DROP DATABASE IF EXISTS regress_rjs_cl_utf8;
RESET client_min_messages;
CREATE DATABASE regress_rjs_cl_utf8 TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C';
\c regress_rjs_cl_utf8
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
\set VERBOSITY terse
LOAD 'pg_refjoinsel';
SET pg_refjoinsel.clauselist = on;
CREATE PROCEDURE trace(query text)
LANGUAGE plpgsql SET pg_refjoinsel.trace = on AS $$
BEGIN
    EXECUTE 'EXPLAIN ' || query;
END $$;
CREATE FUNCTION est(query text) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE
    plan json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
    RETURN (plan->0->'Plan'->>'Plan Rows')::numeric;
END $$;
CREATE FUNCTION chk(query text, derived numeric) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    e numeric := est(query);
BEGIN
    RETURN e::text || CASE WHEN e = derived THEN '' ELSE ' (derived ' || derived || ')' END;
END $$;
CREATE FUNCTION est_core(query text) RETURNS numeric
LANGUAGE sql SET pg_refjoinsel.clauselist = off
RETURN est(query);
CREATE COLLATION ignore_case (provider = icu, locale = 'und-u-ks-level2', deterministic = false);
CREATE COLLATION plain_icu (provider = icu, locale = 'und');

--
-- The data of cl_multicol with strings: 'key n'.  p has 'KEY 1' in upper
-- case: it matches (key 1, key 1) of m only when case is ignored.
--   m: (1, 1) 300, (2, 2) 200, (3, 3) 100, (4, 4) 100, 300 unique pairs
--   p: (KEY 1, KEY 1), (3, 3), (2, 999), (999, 4), 196 pairs of the tail
--
CREATE TABLE m (a text, b text, a_ci text COLLATE ignore_case, b_ci text COLLATE ignore_case,
                a_icu text COLLATE plain_icu, b_icu text COLLATE plain_icu)
    WITH (autovacuum_enabled = off);
INSERT INTO m
    SELECT 'key ' || n, 'key ' || n, 'key ' || n, 'key ' || n, 'key ' || n, 'key ' || n
      FROM (SELECT CASE WHEN g <= 300 THEN 1 WHEN g <= 500 THEN 2
                        WHEN g <= 600 THEN 3 WHEN g <= 700 THEN 4 ELSE g + 300 END AS n
              FROM generate_series(1, 1000) g) s;
CREATE STATISTICS s_m (mcv, ndistinct) ON a, b FROM m;
CREATE STATISTICS s_m_ci (mcv, ndistinct) ON a_ci, b_ci FROM m;
CREATE STATISTICS s_m_icu (mcv, ndistinct) ON a_icu, b_icu FROM m;
ALTER STATISTICS s_m SET STATISTICS 4;
ALTER STATISTICS s_m_ci SET STATISTICS 4;
ALTER STATISTICS s_m_icu SET STATISTICS 4;
CREATE TABLE p (x text, y text, x_ci text COLLATE ignore_case, y_ci text COLLATE ignore_case,
                x_icu text COLLATE plain_icu, y_icu text COLLATE plain_icu)
    WITH (autovacuum_enabled = off);
INSERT INTO p
    SELECT u, v, u, v, u, v
      FROM (VALUES ('KEY 1', 'KEY 1'), ('key 3', 'key 3'), ('key 2', 'key 999'),
                   ('key 999', 'key 4')) AS t(u, v);
INSERT INTO p SELECT 'key ' || (1000 + g), 'key ' || (1000 + g), 'key ' || (1000 + g),
                     'key ' || (1000 + g), 'key ' || (1000 + g), 'key ' || (1000 + g)
  FROM generate_series(1, 196) g;
CREATE INDEX p_xy ON p (x, y);
CREATE INDEX p_xy_ci ON p (x_ci, y_ci);
CREATE INDEX p_xy_icu ON p (x_icu, y_icu);
ANALYZE m, p;

-- The default (deterministic) collation: (key 3, key 3) found, the rest
-- of the items not:
--   F = 0.1 + 0.3 * 199/300 = 0.299  ->  299  (the join returns 296)
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 299) AS deterministic,
       (SELECT count(*) FROM m JOIN p ON m.a = p.x AND m.b = p.y) AS actual;
-- a deterministic ICU collation: the same
CALL trace('SELECT * FROM m JOIN p ON m.a_icu = p.x_icu AND m.b_icu = p.y_icu');
SELECT chk('SELECT * FROM m JOIN p ON m.a_icu = p.x_icu AND m.b_icu = p.y_icu', 299) AS deterministic_icu;
-- case-insensitive: not applied by either path, the core estimate
-- (the join returns 596)
CALL trace('SELECT * FROM m JOIN p ON m.a_ci = p.x_ci AND m.b_ci = p.y_ci');
SELECT est('SELECT * FROM m JOIN p ON m.a_ci = p.x_ci AND m.b_ci = p.y_ci') =
       est_core('SELECT * FROM m JOIN p ON m.a_ci = p.x_ci AND m.b_ci = p.y_ci') AS same_as_core,
       (SELECT count(*) FROM m JOIN p ON m.a_ci = p.x_ci AND m.b_ci = p.y_ci) AS actual;
-- one of the two clauses with an explicit non-deterministic collation
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x COLLATE ignore_case AND m.b = p.y');
SELECT est('SELECT * FROM m JOIN p ON m.a = p.x COLLATE ignore_case AND m.b = p.y') =
       est_core('SELECT * FROM m JOIN p ON m.a = p.x COLLATE ignore_case AND m.b = p.y') AS same_as_core;

\c :regression_db
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
DROP DATABASE regress_rjs_cl_utf8;
