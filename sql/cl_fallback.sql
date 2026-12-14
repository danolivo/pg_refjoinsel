--
-- cl_fallback: when the clause-list detour must leave the estimate to the
-- core (DESIGN-clauselist.md, section 3), and robustness: missing
-- statistics, semi and anti joins, privileges, row-level security,
-- clauses of three tables, equivalence classes with a third member, types.
--
-- Most checks compare with the core estimate: onoff(query) prints the
-- estimate with clauselist = on and with clauselist = off, as "N" if they
-- agree and "on N, off M" if not.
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

-- the same data as in cl_multicol: refined 598, per-column 2.62, core 2.16
CREATE TABLE m (id int, a int, b int, c int) WITH (autovacuum_enabled = off);
INSERT INTO m SELECT g, 1, 1 FROM generate_series(1, 300) g;
INSERT INTO m SELECT g, 2, 2 FROM generate_series(301, 500) g;
INSERT INTO m SELECT g, 3, 3 FROM generate_series(501, 600) g;
INSERT INTO m SELECT g, 4, 4 FROM generate_series(601, 700) g;
INSERT INTO m SELECT g, 300 + g, 300 + g FROM generate_series(701, 1000) g;
UPDATE m SET c = id % 10;
CREATE STATISTICS s_m (mcv, ndistinct) ON a, b FROM m;
ALTER STATISTICS s_m SET STATISTICS 4;
CREATE TABLE p (x int, y int, n int) WITH (autovacuum_enabled = off);
INSERT INTO p VALUES (1, 1, 1), (3, 3, 2), (2, 999, 3), (999, 4, 4);
INSERT INTO p SELECT 1000 + g, 1000 + g, 4 + g FROM generate_series(1, 196) g;
CREATE INDEX p_xy ON p (x, y);
ANALYZE m, p;

--
-- CREATE EXTENSION has loaded the library (the validator of its C
-- functions does).  In a new session it is not loaded: the core estimate.
-- (Nothing here calls into the library: no operator is attached.)
--
\c
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SET search_path = rjs, public;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 2) AS not_loaded;
LOAD 'pg_refjoinsel';
SHOW pg_refjoinsel.clauselist;
SELECT installed, failure FROM pg_refjoinsel_detour_status();
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 598) AS loaded;
-- loading it again changes nothing
LOAD 'pg_refjoinsel';
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 598) AS loaded_twice;
SET pg_refjoinsel.clauselist = on;

-- Row estimate with clauselist = on and off
CREATE FUNCTION est_core(query text) RETURNS numeric
LANGUAGE sql SET pg_refjoinsel.clauselist = off
RETURN est(query);
CREATE FUNCTION onoff(query text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    e_on numeric := est(query);
    e_off numeric := est_core(query);
BEGIN
    RETURN CASE WHEN e_on = e_off THEN e_on::text
                ELSE 'on ' || e_on || ', off ' || e_off END;
END $$;

--
-- GUCs.
--
SELECT onoff('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y') AS defaults;
-- clauselist = off: the core, no trace
SET pg_refjoinsel.clauselist = off;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 2) AS clauselist_off;
RESET pg_refjoinsel.clauselist;
-- multicolumn = off: the per-column path
SET pg_refjoinsel.multicolumn = off;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 3) AS multicolumn_off;
RESET pg_refjoinsel.multicolumn;
-- enable = off switches off everything, the detour too, and the trace
SET pg_refjoinsel.enable = off;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 2) AS enable_off;
RESET pg_refjoinsel.enable;
-- max_probes = 0
SET pg_refjoinsel.max_probes = 0;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 2) AS max_probes_0;
RESET pg_refjoinsel.max_probes;
-- read at every planning, also inside a transaction
BEGIN;
SET LOCAL pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 2) AS set_local;
ROLLBACK;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 598) AS after_rollback;
-- a prepared statement without parameters keeps its generic plan, made
-- with the settings of its first planning: 598 both times
PREPARE q1 AS SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y;
SELECT explain_rows('EXECUTE q1');
SET pg_refjoinsel.clauselist = off;
SELECT explain_rows('EXECUTE q1');
RESET pg_refjoinsel.clauselist;
DEALLOCATE q1;

--
-- Semi and anti joins are left to the core, including the inner-join
-- estimate the planner makes while costing them, and the scan of m
-- parameterized by the unique-ified p.  No trace.
--
CALL trace('SELECT * FROM m WHERE EXISTS (SELECT 1 FROM p WHERE p.x = m.a AND p.y = m.b)');
CALL trace('SELECT * FROM m WHERE NOT EXISTS (SELECT 1 FROM p WHERE p.x = m.a AND p.y = m.b)');
CALL trace('SELECT * FROM p WHERE (x, y) IN (SELECT a, b FROM m)');
-- the counters of pg_refjoinsel_detour_status() do not move either
CREATE FUNCTION estimated(query text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    g0 bigint; p0 bigint; g1 bigint; p1 bigint;
BEGIN
    SELECT groups, pairs INTO g0, p0 FROM pg_refjoinsel_detour_status();
    EXECUTE 'EXPLAIN ' || query;
    SELECT groups, pairs INTO g1, p1 FROM pg_refjoinsel_detour_status();
    RETURN 'groups: ' || CASE WHEN g1 > g0 THEN 'used' ELSE 'none' END ||
           ', pairs: ' || CASE WHEN p1 > p0 THEN 'used' ELSE 'none' END;
END $$;
SELECT estimated('SELECT * FROM m WHERE EXISTS (SELECT 1 FROM p WHERE p.x = m.a AND p.y = m.b)') AS semi,
       estimated('SELECT * FROM m WHERE NOT EXISTS (SELECT 1 FROM p WHERE p.x = m.a AND p.y = m.b)') AS anti,
       estimated('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y') AS inner_join;
SELECT onoff('SELECT * FROM m WHERE EXISTS (SELECT 1 FROM p WHERE p.x = m.a AND p.y = m.b)') AS semi,
       onoff('SELECT * FROM m WHERE NOT EXISTS (SELECT 1 FROM p WHERE p.x = m.a AND p.y = m.b)') AS anti,
       onoff('SELECT * FROM p WHERE (x, y) IN (SELECT a, b FROM m)') AS semi_in,
       onoff('SELECT * FROM p WHERE NOT EXISTS (SELECT 1 FROM m WHERE p.x = m.a AND p.y = m.b)') AS anti_p;
-- A semi join next to an inner join of the same tables.  The clauses of
-- the semi join are mergejoinable and join the equivalence classes
-- {m.a, p.x, p2.x} and {m.b, p.y, p2.y}; p2.x has no MCV list, so
-- rjs_eclass_allows() refuses m.a = p.x too, and nothing is refined.
CREATE TABLE p2 (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p2 SELECT x, y FROM p;
CREATE INDEX p2_xy ON p2 (x, y);
ANALYZE p2;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE EXISTS (SELECT 1 FROM p2 WHERE p2.x = m.a AND p2.y = m.b)');

--
-- Missing statistics.
--
-- m_nostat: no statistics object: the per-column path, 2.62
CREATE TABLE m_nostat (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m_nostat SELECT a, b FROM m;
ANALYZE m_nostat;
CALL trace('SELECT * FROM m_nostat m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m_nostat m JOIN p ON m.a = p.x AND m.b = p.y', 3) AS no_object;
-- m_late: a statistics object created after the last ANALYZE has no data
CREATE TABLE m_late (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m_late SELECT a, b FROM m;
ANALYZE m_late;
CREATE STATISTICS s_m_late (mcv) ON a, b FROM m_late;
CALL trace('SELECT * FROM m_late m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m_late m JOIN p ON m.a = p.x AND m.b = p.y', 3) AS object_not_built;
-- an object of other kinds only (ndistinct, dependencies): per-column
CREATE TABLE m_other (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m_other SELECT a, b FROM m;
CREATE STATISTICS s_m_other (ndistinct, dependencies) ON a, b FROM m_other;
ANALYZE m_other;
CALL trace('SELECT * FROM m_other m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m_other m JOIN p ON m.a = p.x AND m.b = p.y', 3) AS no_mcv_kind;
-- s_m_late built now, with the default target: ANALYZE reads every row,
-- so the list keeps the tail too: 100 items, (1, 1), (2, 2), (3, 3),
-- (4, 4) and 96 unique pairs.  32 are probed: the four and 28 of the
-- tail, all of them in p (found 30), mass_probed 0.728, mass_found 0.428;
-- nd_M = 304 * 304 clamped to 1000 (no ndistinct):
--   ndM_rest = 1000 - 32 = 968, ndP_rest = 200 - 30 = 170
--   F = 0.428 + 0.272 * 170/968 = 0.47577 -> 475.8
-- (which tail pairs are in the list depends on the sort of ANALYZE; the
-- trace shows found 30)
ANALYZE m_late;
CALL trace('SELECT * FROM m_late m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m_late m JOIN p ON m.a = p.x AND m.b = p.y', 476) AS full_list;
-- m_raw: never analyzed, no statistics at all: the core
CREATE TABLE m_raw (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m_raw SELECT a, b FROM m;
CREATE STATISTICS s_m_raw (mcv) ON a, b FROM m_raw;
CALL trace('SELECT * FROM m_raw m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT onoff('SELECT * FROM m_raw m JOIN p ON m.a = p.x AND m.b = p.y') AS m_never_analyzed;
-- p_raw: never analyzed, plain index on (x, y): the numbers of distinct
-- values of x and y are defaults: not applied, and the per-column path
-- declines too: the core
CREATE TABLE p_raw (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p_raw SELECT x, y FROM p;
CREATE INDEX p_raw_xy ON p_raw (x, y);
CALL trace('SELECT * FROM m JOIN p_raw ON m.a = p_raw.x AND m.b = p_raw.y');
SELECT onoff('SELECT * FROM m JOIN p_raw ON m.a = p_raw.x AND m.b = p_raw.y') AS p_never_analyzed;
-- statistics switched off for one column of p: nd(y) is a default
CREATE TABLE p_nostat (x int, y int) WITH (autovacuum_enabled = off);
ALTER TABLE p_nostat ALTER COLUMN y SET STATISTICS 0;
INSERT INTO p_nostat SELECT x, y FROM p;
CREATE INDEX p_nostat_xy ON p_nostat (x, y);
ANALYZE p_nostat;
CALL trace('SELECT * FROM m JOIN p_nostat ON m.a = p_nostat.x AND m.b = p_nostat.y');
-- the per-column path still refines m.a = p_nostat.x: 2.62
SELECT chk('SELECT * FROM m JOIN p_nostat ON m.a = p_nostat.x AND m.b = p_nostat.y', 3) AS p_column_nostat;
-- empty p: analyzed with no rows
CREATE TABLE p_empty (x int, y int) WITH (autovacuum_enabled = off);
CREATE INDEX p_empty_xy ON p_empty (x, y);
ANALYZE p_empty;
CALL trace('SELECT * FROM m JOIN p_empty ON m.a = p_empty.x AND m.b = p_empty.y');
SELECT onoff('SELECT * FROM m JOIN p_empty ON m.a = p_empty.x AND m.b = p_empty.y') AS p_empty;

--
-- Groups the multi-column path does not take.
--
-- A group of three clauses, the statistics cover two of them.  The covered
-- subset (a, b) goes by the multi-column path, with the same result as the
-- join with p (598 rows out of 1000 * 200); c = z is left to the core
-- (no usable index), 1/200: 1000 * 200 * 598/200000 / 200 = 2.99.
-- With multicolumn = off: per-column for all three.
CREATE TABLE p3 (x int, y int, z int) WITH (autovacuum_enabled = off);
INSERT INTO p3 SELECT x, y, n FROM p;
CREATE INDEX p3_xyz ON p3 (x, y, z);
ANALYZE p3;
CALL trace('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y AND m.c = p3.z');
SELECT chk('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y AND m.c = p3.z', 3) AS three_clauses;
SET pg_refjoinsel.multicolumn = off;
SELECT est('SELECT * FROM m JOIN p3 ON m.a = p3.x AND m.b = p3.y AND m.c = p3.z') AS three_clauses_per_column;
RESET pg_refjoinsel.multicolumn;
-- The same column twice (outer join clauses are not merged into
-- equivalence classes): m.a = p.x AND m.a = p.y.  Not applied.
CALL trace('SELECT * FROM m LEFT JOIN p ON m.a = p.x AND m.a = p.y');
-- A non-equality operator in the list is not a candidate: m.a = p.x is a
-- group of one, m.b < p.y is left to the core (1/3)
--   1000 * 200 * 0.003985 / 3 = 265.7
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b < p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b < p.y', 266) AS non_equality;
-- An equivalence class with a third member that has no MCV list: q.x is
-- equated to p.x and m.a.  rjs_eclass_allows() fails for m.a = p.x: the
-- group is not taken, and neither clause by the per-column path: the core.
CREATE TABLE q (x int PRIMARY KEY, y int) WITH (autovacuum_enabled = off);
INSERT INTO q SELECT g, g FROM generate_series(1, 40) g;
ANALYZE q;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y JOIN q ON q.x = p.x');
SELECT onoff('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y JOIN q ON q.x = p.x') AS eclass_third;
-- A clause of three tables is not a candidate, the group of m and p is
-- still estimated:
--   m.c = p.n + q.y: core, 1 / max(nd(m.c) = 10, 200 (default for the
--   expression)) = 0.005; 1000 * 200 * 40 * 0.00299 * 0.005 = 119.6
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y JOIN q ON m.c = p.n + q.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y JOIN q ON m.c = p.n + q.y', 120) AS three_tables;
-- A Var nulled by an outer join is not a candidate: the clauses of the
-- second left join refer to p below the first one.  (Only the trace is
-- shown; the estimate combines several groups.)
CALL trace('SELECT * FROM m LEFT JOIN p ON m.a = p.x AND m.b = p.y LEFT JOIN p2 ON p2.x = p.x AND p2.y = p.y');

--
-- Types.
--
-- bigint columns on the probed side: cross-type equality in integer_ops,
-- probed with int4 values: 598
CREATE TABLE p_big (x bigint, y bigint) WITH (autovacuum_enabled = off);
INSERT INTO p_big SELECT x, y FROM p;
CREATE INDEX p_big_xy ON p_big (x, y);
ANALYZE p_big;
CALL trace('SELECT * FROM m JOIN p_big ON m.a = p_big.x AND m.b = p_big.y');
SELECT chk('SELECT * FROM m JOIN p_big ON m.a = p_big.x AND m.b = p_big.y', 598) AS bigint_p;
-- numeric: m.a is cast, not a plain column: no candidate, the core
CREATE TABLE p_num (x numeric, y numeric) WITH (autovacuum_enabled = off);
INSERT INTO p_num SELECT x, y FROM p;
CREATE INDEX p_num_xy ON p_num (x, y);
ANALYZE p_num;
CALL trace('SELECT * FROM m JOIN p_num ON m.a = p_num.x AND m.b = p_num.y');
SELECT onoff('SELECT * FROM m JOIN p_num ON m.a = p_num.x AND m.b = p_num.y') AS numeric_p;
-- text and varchar: binary-compatible, a candidate (RelabelType)
CREATE TABLE m_txt (a text, b varchar) WITH (autovacuum_enabled = off);
INSERT INTO m_txt SELECT a::text, b::text FROM m;
CREATE STATISTICS s_m_txt (mcv, ndistinct) ON a, b FROM m_txt;
ALTER STATISTICS s_m_txt SET STATISTICS 4;
CREATE TABLE p_txt (x varchar, y text) WITH (autovacuum_enabled = off);
INSERT INTO p_txt SELECT x::text, y::text FROM p;
CREATE INDEX p_txt_xy ON p_txt (x, y);
ANALYZE m_txt, p_txt;
-- text order: the items are the same, as are the hits: 598
CALL trace('SELECT * FROM m_txt m JOIN p_txt p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m_txt m JOIN p_txt p ON m.a = p.x AND m.b = p.y', 598) AS text_varchar;

--
-- Privileges.  The values of one table are looked up in the other, so
-- the user must be able to read every row of the columns involved.
--
CREATE ROLE regress_rjs_cl_user;
GRANT USAGE ON SCHEMA rjs TO regress_rjs_cl_user;
GRANT SELECT (a, b) ON m TO regress_rjs_cl_user;
GRANT SELECT (x, y) ON p TO regress_rjs_cl_user;
GRANT SELECT ON p2 TO regress_rjs_cl_user;
SET ROLE regress_rjs_cl_user;
-- column privileges are enough
CALL trace('SELECT m.a FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT m.a FROM m JOIN p ON m.a = p.x AND m.b = p.y', 598) AS column_privileges;
RESET ROLE;
-- row-level security on the probed side: not every row can be read
ALTER TABLE p2 ENABLE ROW LEVEL SECURITY;
CREATE POLICY p2_all ON p2 FOR SELECT USING (x > 0);
SET ROLE regress_rjs_cl_user;
CALL trace('SELECT m.a FROM m JOIN p2 ON m.a = p2.x AND m.b = p2.y');
SELECT onoff('SELECT m.a FROM m JOIN p2 ON m.a = p2.x AND m.b = p2.y') AS rls_probed_side;
RESET ROLE;
-- the owner is not subject to the policy: 598
SELECT chk('SELECT m.a FROM m JOIN p2 ON m.a = p2.x AND m.b = p2.y', 598) AS rls_owner;
-- on the side of the statistics
CREATE TABLE m_rls (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m_rls SELECT a, b FROM m;
CREATE STATISTICS s_m_rls (mcv, ndistinct) ON a, b FROM m_rls;
ALTER STATISTICS s_m_rls SET STATISTICS 4;
ANALYZE m_rls;
ALTER TABLE m_rls ENABLE ROW LEVEL SECURITY;
CREATE POLICY m_rls_all ON m_rls FOR SELECT USING (a > 0);
GRANT SELECT ON m_rls TO regress_rjs_cl_user;
SET ROLE regress_rjs_cl_user;
CALL trace('SELECT m.a FROM m_rls m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT onoff('SELECT m.a FROM m_rls m JOIN p ON m.a = p.x AND m.b = p.y') AS rls_statistics_side;
RESET ROLE;
-- a security-barrier view over p hides rows as well
CREATE VIEW p_sb WITH (security_barrier) AS SELECT x, y FROM p WHERE n > 2;
GRANT SELECT ON p_sb TO regress_rjs_cl_user;
SET ROLE regress_rjs_cl_user;
CALL trace('SELECT m.a FROM m JOIN p_sb ON m.a = p_sb.x AND m.b = p_sb.y');
RESET ROLE;

--
-- Collations: the index must have the collation of the clause.  p_c has
-- an index on (x COLLATE "C", y COLLATE "C"), the clauses use the default
-- collation of the columns: no usable index for either path, the core.
-- (Non-deterministic collations need ICU: see cl_collation.)
--
CREATE TABLE p_coll (x text, y text) WITH (autovacuum_enabled = off);
INSERT INTO p_coll SELECT x::text, y::text FROM p;
CREATE INDEX p_coll_xy ON p_coll (x COLLATE "C", y COLLATE "C");
ANALYZE p_coll;
CALL trace('SELECT * FROM m_txt m JOIN p_coll p ON m.a = p.x AND m.b = p.y');
SELECT onoff('SELECT * FROM m_txt m JOIN p_coll p ON m.a = p.x AND m.b = p.y') AS index_collation;
-- with an index in the default collation as well: 598
CREATE INDEX p_coll_xy2 ON p_coll (x, y);
SELECT chk('SELECT * FROM m_txt m JOIN p_coll p ON m.a = p.x AND m.b = p.y', 598) AS default_collation;

--
-- Loaded lazily: in a new session, the first planning that calls an
-- attached operator estimator loads the library, and the detour is
-- installed while clauselist_selectivity_ext() is on the stack.  That
-- call goes on in the original code: the join is estimated by the
-- operator estimators clause by clause (the per-column path of main for
-- m.a = p.x, eqjoinsel for m.b = p.y: 2.62).  The next planning goes
-- through the detour: 598.
--
SELECT pg_refjoinsel_attach('=(integer,integer)');
\c
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SET search_path = rjs, public;
\set VERBOSITY terse
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 3) AS first_planning;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 598) AS second_planning;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y AND m.c = 3', 60) AS third_planning;
SELECT pg_refjoinsel_detach('=(integer,integer)');

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP ROLE regress_rjs_cl_user;
DROP EXTENSION pg_refjoinsel;
