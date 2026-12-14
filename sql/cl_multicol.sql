--
-- cl_multicol: the multi-column path of the clause-list detour
-- (DESIGN-clauselist.md, section 4).  A join on two columns is estimated
-- from an extended MCV list of one side, whose items are looked up in a
-- composite btree index of the other side.
--
-- Every row estimate is checked by chk(query, derived): it prints the
-- estimate, and "(derived N)" after it if the estimate differs from the
-- number derived by hand in the comment above the query.  The derivations
-- use the formula of rjs_compute_selectivity() (pg_refjoinsel.c):
--
--   rest      = max(avail - mass_probed, 0)
--   ndM_rest  = max(ndM - nprobed - nexcluded, 1)
--   ndP_rest  = max(ndP_enum * ndP / ndP_c - nfound, 0)
--   match     = (ndM_rest <= ndP_rest ? 1 : ndP_rest / ndM_rest) * ndP_c / ndP
--   F         = max(mass_found + rest * match, min(minfreq, 0.1) * match),
--               at most avail
--   selec     = (1 - nullP) / ndP_c * F / divisor
--
-- and the rules of the multi-column path: avail = 1 - nullM, with tests
-- min(same_sel, avail - mass_excluded), and never below mass_passing;
-- same_sel = clauselist_selectivity() of the tests (as for M's rows);
-- items with a NULL group value and items failing a test on a group
-- column count in nexcluded; minfreq is the rarest item of the list.
-- At client_min_messages = debug1 the module prints these inputs.
--
-- Tables are small enough that ANALYZE reads every row, so the statistics
-- are exact.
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

-- The detour is installed when the library is loaded
LOAD 'pg_refjoinsel';
SET pg_refjoinsel.clauselist = on;
SHOW pg_refjoinsel.multicolumn;

--
-- m (1000 rows): a and b are equal in every row.
--   (1, 1) 300 rows, (2, 2) 200, (3, 3) 100, (4, 4) 100,
--   (1000 + g, 1000 + g) once each, g = 1 .. 300
-- per column: MCV {1, 2, 3, 4} with 0.3, 0.2, 0.1, 0.1, nd = 304, no NULLs.
-- c = id % 10 is a column outside the statistics object (10 values, 0.1).
-- The statistics object keeps 4 items: ANALYZE reads the whole table, so
-- without a target it would keep the unique tail as well.
--
-- p (200 rows), x and y unique, no MCV list, index on (x, y):
--   (1, 1) and (3, 3) are there, (2, 2) and (4, 4) are not, but x = 2 and
--   y = 4 are: (2, 999), (999, 4); tail (1000 + g, 1000 + g), g = 1 .. 196
--
CREATE TABLE m (id int, a int, b int, c int) WITH (autovacuum_enabled = off);
INSERT INTO m SELECT g, 1, 1 FROM generate_series(1, 300) g;
INSERT INTO m SELECT g, 2, 2 FROM generate_series(301, 500) g;
INSERT INTO m SELECT g, 3, 3 FROM generate_series(501, 600) g;
INSERT INTO m SELECT g, 4, 4 FROM generate_series(601, 700) g;
INSERT INTO m SELECT g, 300 + g, 300 + g FROM generate_series(701, 1000) g;
UPDATE m SET c = id % 10;
CREATE STATISTICS s_m (mcv) ON a, b FROM m;
ALTER STATISTICS s_m SET STATISTICS 4;
CREATE TABLE p (x int, y int, n int) WITH (autovacuum_enabled = off);
INSERT INTO p VALUES (1, 1, 1), (3, 3, 2), (2, 999, 3), (999, 4, 4);
INSERT INTO p SELECT 1000 + g, 1000 + g, 4 + g FROM generate_series(1, 196) g;
CREATE INDEX p_xy ON p (x, y);
ANALYZE m, p;
SELECT tablename, attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename IN ('m', 'p') AND attname IN ('a', 'b', 'x', 'y')
 ORDER BY 1, 2;
SELECT statistics_name, most_common_vals, most_common_freqs
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' ORDER BY 1;
-- (1, 1) 300 + (3, 3) 100 + 196 of the tail
SELECT count(*) AS actual FROM m JOIN p ON m.a = p.x AND m.b = p.y;

--
-- The core estimate (clauselist = off), clause by clause, as if the columns
-- were independent:
--   1000 * 200 / max(304, 200) / max(304, 200) = 2.16
--
SET pg_refjoinsel.clauselist = off;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 2) AS core;
SET pg_refjoinsel.clauselist = on;

--
-- Multi-column path.  The statistics object has no ndistinct, so
-- nd_M = 304 * 304 clamped to the 1000 rows of m; nd_P = 200 * 200 clamped
-- to 200.
--   items: (1, 1) 0.3 found, (2, 2) 0.2 not, (3, 3) 0.1 found, (4, 4) 0.1 not
--   mass_found 0.4, mass_probed 0.7, rest 0.3
--   ndM_rest = 1000 - 4 = 996, ndP_rest = 200 - 2 = 198, match = 198/996
--   F = 0.4 + 0.3 * 0.19880 = 0.45964, selec = F / 200
--   1000 * 200 * F / 200 = 459.6
--
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 460) AS mcv_only;
-- the clauses in another order, the operands swapped, the tables swapped
-- (both orientations are tried; M = p fails: p has no statistics)
SELECT chk('SELECT * FROM m JOIN p ON p.y = m.b AND p.x = m.a', 460) AS swapped_ops,
       chk('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y', 460) AS swapped_rels,
       chk('SELECT * FROM p, m WHERE p.y = m.b AND m.a = p.x', 460) AS where_form,
       chk('SELECT * FROM m JOIN p ON (m.a, m.b) = (p.x, p.y)', 460) AS row_form;
CALL trace('SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y');

--
-- With ndistinct statistics on exactly (a, b): nd_M = 304.
--   ndM_rest = 304 - 4 = 300, ndP_rest = 198, match = 0.66
--   F = 0.4 + 0.3 * 0.66 = 0.598  ->  598  (the join returns 596)
--
CREATE STATISTICS s_m_nd (ndistinct) ON a, b FROM m;
ANALYZE m;
SELECT statistics_name, n_distinct FROM pg_stats_ext
 WHERE statistics_schemaname = 'rjs' AND n_distinct IS NOT NULL ORDER BY 1;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 598) AS with_ndistinct;
-- four probes: the hit ratio is not used, both tail modes agree
SET pg_refjoinsel.tail = extrapolate;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 598) AS extrapolate;
RESET pg_refjoinsel.tail;

--
-- multicolumn = off: the per-column path for each clause.
--   m.a = p.x: per-column MCV of m.a probed in p_xy (x is its first column):
--     1, 2, 3 found, 4 not; mass_found 0.6, rest 0.3
--     ndM_rest = 304 - 4 = 300, ndP_rest = 200 - 3 = 197, match = 197/300
--     F = 0.6 + 0.3 * 0.65667 = 0.797, selec = 0.003985
--   m.b = p.y: y is the second column of p_xy, and x cannot be bound (no
--     constant; m.a has more than a few values), so it is declined and
--     estimated by the core: 1 / 304
--   1000 * 200 * 0.003985 / 304 = 2.62
--
SET pg_refjoinsel.multicolumn = off;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 3) AS per_column;
RESET pg_refjoinsel.multicolumn;

--
-- max_probes limits the items that are looked up.
--   1: (1, 1) found.  rest 0.7, ndM_rest 303, ndP_rest 199,
--      F = 0.3 + 0.7 * 199/303 = 0.75974  ->  759.7
--   2: (1, 1) found, (2, 2) not.  rest 0.5, ndM_rest 302, ndP_rest 199,
--      F = 0.3 + 0.5 * 199/302 = 0.62947  ->  629.5
--   0: no probing at all, the core estimate, no trace
--
SET pg_refjoinsel.max_probes = 1;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 760) AS probes_1;
SET pg_refjoinsel.max_probes = 2;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 629) AS probes_2;
SET pg_refjoinsel.max_probes = 0;
CALL trace('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y');
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y', 2) AS probes_0;
RESET pg_refjoinsel.max_probes;

--
-- Restrictions of m.
--
-- On a group column: m.a <> 1 is applied to the items.
--   same_sel = 0.7; (1, 1) excluded (mass 0.3); (2, 2) not found,
--   (3, 3) found, (4, 4) not
--   avail = min(0.7, 1 - 0.3) = 0.7, rest = 0.7 - 0.4 = 0.3
--   ndM_rest = 304 - 3 - 1 = 300, ndP_rest = 199, match = 199/300
--   F = 0.1 + 0.3 * 0.66333 = 0.299, selec = F / 200 / 0.7
--   700 * 200 * selec = 299  (the join returns 296)
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE m.a <> 1', 299) AS a_ne_1,
       (SELECT count(*) FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE m.a <> 1) AS actual;
-- An array: m.a IN (1, 2), same_sel = 0.5; (3, 3), (4, 4) excluded (0.2)
--   avail = min(0.5, 0.8) = 0.5, rest = 0.5 - 0.5 = 0, F = 0.3
--   500 * 200 * 0.3 / 200 / 0.5 = 300, which is exact
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE m.a IN (1, 2)', 300) AS a_in,
       (SELECT count(*) FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE m.a IN (1, 2)) AS actual;
-- On both group columns: m.a IN (1, 2) AND m.b <> 1
--   same_sel = clauselist_selectivity of the two clauses, which the
--   planner computes with the extended MCV list of (a, b): item (2, 2)
--   matches, mcv_sel 0.2, base 0.2 * 0.2; simple 0.5 * 0.7 = 0.35,
--   other = 0.35 - 0.04 = 0.31, at most 1 - 0.7 -> 0.3: 0.5, 500 rows
--   only (2, 2) passes (mass_passing 0.2), not found; excluded (1, 1),
--   (3, 3), (4, 4): 3, mass 0.5
--   avail = min(0.5, 1 - 0.5) = 0.5, rest = 0.5 - 0.2 = 0.3
--   ndM_rest = 304 - 1 - 3 = 300, ndP_rest = 200, match = 2/3
--   F = 0.3 * 2/3 = 0.2, selec = 0.2 / 200 / 0.5
--   500 * 200 * selec = 200  (the join returns 0; the planner's 500 rows
--   of m are 200 in fact: the tail rows fail a IN (1, 2))
SELECT est('SELECT * FROM m WHERE m.a IN (1, 2) AND m.b <> 1') AS m_rows;
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE m.a IN (1, 2) AND m.b <> 1', 200) AS both_cols;
-- On a column outside the statistics object: not a test, taken to be
-- independent: 100 * 200 * 0.00299 = 59.8
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE m.c = 3', 60) AS other_col;
-- Restrictions of p: none of them is a test.  p.n <= 100 selects 100 rows:
--   1000 * 100 * 0.00299 = 299
SELECT chk('SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y WHERE p.n <= 100', 299) AS p_restricted;

--
-- Outer joins use the same selectivity (598); the planner keeps at least
-- the rows of the preserved side.
--   m LEFT JOIN p -> max(598, 1000) = 1000, p LEFT JOIN m -> 598,
--   FULL -> 1000; with the core: 1000, 200, 1000
--
SELECT chk('SELECT * FROM m LEFT JOIN p ON m.a = p.x AND m.b = p.y', 1000) AS left_m,
       chk('SELECT * FROM p LEFT JOIN m ON m.a = p.x AND m.b = p.y', 598) AS left_p,
       chk('SELECT * FROM m FULL JOIN p ON m.a = p.x AND m.b = p.y', 1000) AS full_join;
CALL trace('SELECT * FROM p LEFT JOIN m ON m.a = p.x AND m.b = p.y');

--
-- A wider statistics object, (a, b, c): items that project to the same
-- (a, b) are probed once, with their frequencies summed.
-- m3 (1000 rows): (2, 2, 0) 200, (1, 1, 0) 150, (1, 1, 1) 150,
-- (3, 3, 0) 100, (4, 4, 0) 100, tail (1000 + g, 1000 + g, 0) 300.
-- No ndistinct: nd_M = 304 * 304 clamped to 1000.
--   all items: (2, 2) 0.2 not found, (1, 1) 0.15 + 0.15 found, (3, 3) found,
--   (4, 4) not: probed 4, found 2, as for m above:  ->  459.6
--
CREATE TABLE m3 (a int, b int, c int) WITH (autovacuum_enabled = off);
INSERT INTO m3 SELECT 2, 2, 0 FROM generate_series(1, 200);
INSERT INTO m3 SELECT 1, 1, 0 FROM generate_series(1, 150);
INSERT INTO m3 SELECT 1, 1, 1 FROM generate_series(1, 150);
INSERT INTO m3 SELECT 3, 3, 0 FROM generate_series(1, 100);
INSERT INTO m3 SELECT 4, 4, 0 FROM generate_series(1, 100);
INSERT INTO m3 SELECT 1000 + g, 1000 + g, 0 FROM generate_series(1, 300) g;
CREATE STATISTICS s_m3 (mcv) ON a, b, c FROM m3;
ALTER STATISTICS s_m3 SET STATISTICS 5;
ANALYZE m3;
SELECT most_common_vals, most_common_freqs
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' AND statistics_name = 's_m3';
CALL trace('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y');
SELECT chk('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y', 460) AS merged,
       (SELECT count(*) FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y) AS actual;
-- max_probes = 2: (2, 2) and then (1, 1).  The rest of the window
-- (4 * max_probes items) is still scanned to merge items into the chosen
-- values: the second (1, 1) item is merged.
--   probed 2, found 1, mass_probed 0.5, mass_found 0.3, rest 0.5
--   ndM_rest = 998, ndP_rest = 199, F = 0.3 + 0.5 * 199/998 = 0.39970
--   -> 399.7
SET pg_refjoinsel.max_probes = 2;
CALL trace('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y');
SELECT chk('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y', 400) AS merged_2;
RESET pg_refjoinsel.max_probes;
-- A test on the non-group column c: c = 1, same_sel = 0.15, keeps
-- (1, 1, 1) only (found); 4 items fail it, mass 0.85 (not counted in
-- nexcluded: a non-group test, accounted for by the scaling of ndM)
--   avail = min(0.15, 1 - 0.85) = 0.15 = mass_probed, rest 0, F = 0.15
--   ndM' = 1000 * (1 - 0.85 ^ 1) = 150 (does not matter here)
--   selec = 0.15 / 200 / 0.15; 150 * 200 * selec = 150, which is exact
CALL trace('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y WHERE m3.c = 1');
SELECT chk('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y WHERE m3.c = 1', 150) AS non_group_test,
       (SELECT count(*) FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y WHERE m3.c = 1) AS actual;

--
-- Index column order and bound leading columns.
--
-- p_yx: the same rows, index on (y, x): any order of the group columns
CREATE TABLE p_yx (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p_yx SELECT x, y FROM p;
CREATE INDEX p_yx_yx ON p_yx (y, x);
ANALYZE p_yx;
CALL trace('SELECT * FROM m JOIN p_yx ON m.a = p_yx.x AND m.b = p_yx.y');
SELECT chk('SELECT * FROM m JOIN p_yx ON m.a = p_yx.x AND m.b = p_yx.y', 598) AS index_yx;
-- p_xyz: a trailing column after the group columns does not matter
CREATE TABLE p_xyz (x int, y int, z int) WITH (autovacuum_enabled = off);
INSERT INTO p_xyz SELECT x, y, 0 FROM p;
CREATE INDEX p_xyz_xyz ON p_xyz (x, y, z);
ANALYZE p_xyz;
CALL trace('SELECT * FROM m JOIN p_xyz ON m.a = p_xyz.x AND m.b = p_xyz.y');
SELECT chk('SELECT * FROM m JOIN p_xyz ON m.a = p_xyz.x AND m.b = p_xyz.y', 598) AS index_xyz;
-- p_xzy: a column between the group columns must be bound by a constant.
-- z = 0 in every row: const_sel = 1, ndP_c = 200, 598 again.
CREATE TABLE p_xzy (x int, y int, z int) WITH (autovacuum_enabled = off);
INSERT INTO p_xzy SELECT x, y, 0 FROM p;
CREATE INDEX p_xzy_xzy ON p_xzy (x, z, y);
ANALYZE p_xzy;
CALL trace('SELECT * FROM m JOIN p_xzy ON m.a = p_xzy.x AND m.b = p_xzy.y WHERE p_xzy.z = 0');
SELECT chk('SELECT * FROM m JOIN p_xzy ON m.a = p_xzy.x AND m.b = p_xzy.y WHERE p_xzy.z = 0', 598) AS index_xzy_const;
-- without the constant: no usable index, not applied.  The per-column
-- path refines m.a = p_xzy.x (x leads the index: 0.003985) and cannot use
-- the index for y (z is unbound): 1000 * 200 * 0.003985 / 304 = 2.62
CALL trace('SELECT * FROM m JOIN p_xzy ON m.a = p_xzy.x AND m.b = p_xzy.y');
SELECT chk('SELECT * FROM m JOIN p_xzy ON m.a = p_xzy.x AND m.b = p_xzy.y', 3) AS index_xzy_unbound;

--
-- p_c (400 rows): c = 1 holds the rows of p, c = 2 has 200 rows that m
-- does not have, (2000 + g, 2000 + g).  Index on (c, x, y).
--   nd_P = 400 * 400 clamped to 400; const_sel = sel(c = 1) = 0.5
--   ndP_c = 400 * (1 - 0.5 ^ (400/400)) = 200
--   ndM_rest = 300, ndP_rest = 200 * 400/200 - 2 = 398 -> 1, * 200/400
--   match = 0.5, F = 0.4 + 0.3 * 0.5 = 0.55, selec = 0.55 / 200
--   rows of p_c: 200, 1000 * 200 * 0.00275 = 550  (the join returns 596)
--
CREATE TABLE p_c (c int, x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p_c SELECT 1, x, y FROM p;
INSERT INTO p_c SELECT 2, 2000 + g, 2000 + g FROM generate_series(1, 200) g;
CREATE INDEX p_c_cxy ON p_c (c, x, y);
ANALYZE p_c;
CALL trace('SELECT * FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y WHERE p_c.c = 1');
SELECT chk('SELECT * FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y WHERE p_c.c = 1', 550) AS const_bound,
       (SELECT count(*) FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y WHERE p_c.c = 1) AS actual;
-- the leading column unbound: the prefix is not enumerated, not applied,
-- and the per-column path has no usable index either: the core estimate
CALL trace('SELECT * FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y');
SET pg_refjoinsel.clauselist = off;
SELECT est('SELECT * FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y') AS core;
SET pg_refjoinsel.clauselist = on;
SELECT est('SELECT * FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y') AS unbound;
-- An index on (x, y) as well.  As in main, the index with the most
-- columns bound by constants is preferred: still p_c_cxy, 550.  (With
-- p_c_xy the probes would see the whole of p_c, and the estimate would be
-- 1000 * 200 * 0.7 / 400 = 350.)
CREATE INDEX p_c_xy ON p_c (x, y);
CALL trace('SELECT * FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y WHERE p_c.c = 1');
SELECT chk('SELECT * FROM m JOIN p_c ON m.a = p_c.x AND m.b = p_c.y WHERE p_c.c = 1', 550) AS most_constants;

--
-- Indexes that cannot be used.
--
-- p_x: an index on x alone does not cover the group: not applied.  The
-- per-column path refines m.a = p.x (0.003985, as above) and leaves
-- m.b = p.y to the core (1 / 304): 2.62
CREATE TABLE p_x (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p_x SELECT x, y FROM p;
CREATE INDEX p_x_x ON p_x (x);
ANALYZE p_x;
CALL trace('SELECT * FROM m JOIN p_x ON m.a = p_x.x AND m.b = p_x.y');
SELECT chk('SELECT * FROM m JOIN p_x ON m.a = p_x.x AND m.b = p_x.y', 3) AS index_x;
-- two single-column indexes are no better: still per-column, now both
-- clauses are refined.  m.b probed in p_x_y: 1, 3, 4 found, 2 not
-- ((2, 999)): mass_found 0.5, rest 0.3, ndP_rest 197,
-- F = 0.5 + 0.3 * 197/300 = 0.697, selec 0.003485
--   1000 * 200 * 0.003985 * 0.003485 = 2.78
CREATE INDEX p_x_y ON p_x (y);
CALL trace('SELECT * FROM m JOIN p_x ON m.a = p_x.x AND m.b = p_x.y');
SELECT chk('SELECT * FROM m JOIN p_x ON m.a = p_x.x AND m.b = p_x.y', 3) AS two_indexes;
-- p_part: a partial index is never used, by either path: the core
CREATE TABLE p_part (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p_part SELECT x, y FROM p;
CREATE INDEX p_part_xy ON p_part (x, y) WHERE x > 0;
ANALYZE p_part;
CALL trace('SELECT * FROM m JOIN p_part ON m.a = p_part.x AND m.b = p_part.y');
SELECT chk('SELECT * FROM m JOIN p_part ON m.a = p_part.x AND m.b = p_part.y', 2) AS partial;

--
-- NULLs.
--
-- m_n (1000 rows): (1, 1) 300, (NULL, 2) 200, (3, NULL) 100,
-- (NULL, NULL) 100, tail (1000 + g, 1000 + g) 300.
--   nullfrac(a) = 0.3, nullfrac(b) = 0.2, nullM = 1 - 0.7 * 0.8 = 0.44
--   nd_M = 304 (ndistinct of (a, b), NULL combinations included)
--   items with a NULL in a group column are skipped: 3 items, mass 0.4,
--   not counted in nexcluded (NULL is not one of the nd_M values)
--   (1, 1) found: mass 0.3
--   avail = 0.56, rest = 0.26, ndM_rest = 304 - 1 - 0 = 303,
--   ndP_rest = 199, F = 0.3 + 0.26 * 199/303 = 0.47076
--   1000 * 200 * F / 200 = 470.8  (the join returns 496)
--   core: 200000 * 0.7 / 302 * 0.8 / 302 = 1.23
--
CREATE TABLE m_n (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m_n SELECT 1, 1 FROM generate_series(1, 300);
INSERT INTO m_n SELECT NULL, 2 FROM generate_series(1, 200);
INSERT INTO m_n SELECT 3, NULL FROM generate_series(1, 100);
INSERT INTO m_n SELECT NULL, NULL FROM generate_series(1, 100);
INSERT INTO m_n SELECT 1000 + g, 1000 + g FROM generate_series(1, 300) g;
CREATE STATISTICS s_m_n (mcv, ndistinct) ON a, b FROM m_n;
ALTER STATISTICS s_m_n SET STATISTICS 4;
ANALYZE m_n;
SELECT attname, null_frac, n_distinct, most_common_vals
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'm_n' ORDER BY 1;
SELECT most_common_vals, most_common_freqs, n_distinct
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' AND statistics_name = 's_m_n';
CALL trace('SELECT * FROM m_n JOIN p ON m_n.a = p.x AND m_n.b = p.y');
SELECT chk('SELECT * FROM m_n JOIN p ON m_n.a = p.x AND m_n.b = p.y', 471) AS nulls_m,
       (SELECT count(*) FROM m_n JOIN p ON m_n.a = p.x AND m_n.b = p.y) AS actual;
SET pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM m_n JOIN p ON m_n.a = p.x AND m_n.b = p.y', 1) AS core;
SET pg_refjoinsel.clauselist = on;
-- IS NOT NULL on a group column is a test: same_sel = 0.7.  The items
-- with a NULL group value are excluded before the tests, and their mass
-- is not subtracted again (it is in nullM): mass_excluded = 0
--   the cap is clauselist_selectivity(a IS NOT NULL, b IS NOT NULL) = 0.56
--   (IS NOT NULL is added only for b, the group column without a test)
--   avail = min(0.56, 0.56 - 0) = 0.56, the rest as without the test:
--   F = 0.47076, selec = F / 200 / 0.7, 700 * 200 * selec = 470.8
SELECT chk('SELECT * FROM m_n JOIN p ON m_n.a = p.x AND m_n.b = p.y WHERE m_n.a IS NOT NULL', 471) AS not_null_test,
       (SELECT count(*) FROM m_n JOIN p ON m_n.a = p.x AND m_n.b = p.y WHERE m_n.a IS NOT NULL) AS actual;
-- p_n: p and 50 rows (NULL, NULL): nullfrac(x) = nullfrac(y) = 0.2,
--   nullP = 1 - 0.8 * 0.8 = 0.36; nd(x) = nd(y) = 200,
--   nd_P = 200 * 200 clamped to the 250 rows
--   ndM_rest = 300, ndP_rest = 250 - 2 = 248, match = 248/300
--   F = 0.4 + 0.3 * 0.82667 = 0.648
-- The probes count the rows behind the two found values: one each, where
-- the average (1 - nullP) / nd_P * 250 rows would say 0.64.  The list
-- covers all of m, so the rest of F (0.248) is m's values outside it.
-- They get what is left of P once the found values are taken out:
--   (250 * 0.64 - 2) / (250 - 2) = 0.637 rows, raised to 1 (a partner
--   has at least one row)
--   rows per M row = 0.4 * 1 + 0.248 * 1 = 0.648
--   1000 * 0.648 = 648  (the join returns 596; core 1.73;
--   without counting 0.64 / 250 * 0.648 * 250000 = 414.7)
CREATE TABLE p_n (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p_n SELECT x, y FROM p;
INSERT INTO p_n SELECT NULL, NULL FROM generate_series(1, 50);
CREATE INDEX p_n_xy ON p_n (x, y);
ANALYZE p_n;
CALL trace('SELECT * FROM m JOIN p_n ON m.a = p_n.x AND m.b = p_n.y');
SELECT chk('SELECT * FROM m JOIN p_n ON m.a = p_n.x AND m.b = p_n.y', 648) AS nulls_p;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m JOIN p_n ON m.a = p_n.x AND m.b = p_n.y', 415) AS nulls_p_uncounted;
RESET pg_refjoinsel.count_limit;

--
-- Both sides have a multi-column MCV list.
-- p_s (200 rows): (1, 1) 20 rows, (3, 3) 20, (2, 999), (999, 4), tail
-- (1000 + g, 1000 + g), g = 1 .. 158; statistics (mcv, ndistinct) with 2
-- items, (1, 1) 0.1 and (3, 3) 0.1; nd = 162.  m gets an index on (a, b).
-- The multi-column formula takes the probed side to be uniform, which a
-- side with MCV statistics of its own is not (probing m's list against
-- p_s gave 691 against an actual 8158).  So each orientation is declined
-- ("MCV statistics on both sides"), the per-column path declines too (MCV
-- lists on both sides), and the core estimate stands: 346 in both orders,
-- the same as with clauselist = off.
-- The join returns 300 * 20 + 100 * 20 + 158 = 8158.
--
CREATE TABLE p_s (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO p_s SELECT 1, 1 FROM generate_series(1, 20);
INSERT INTO p_s SELECT 3, 3 FROM generate_series(1, 20);
INSERT INTO p_s VALUES (2, 999), (999, 4);
INSERT INTO p_s SELECT 1000 + g, 1000 + g FROM generate_series(1, 158) g;
CREATE STATISTICS s_p_s (mcv, ndistinct) ON x, y FROM p_s;
ALTER STATISTICS s_p_s SET STATISTICS 2;
CREATE INDEX p_s_xy ON p_s (x, y);
CREATE INDEX m_ab ON m (a, b);
ANALYZE p_s;
SELECT most_common_vals, most_common_freqs, n_distinct
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' AND statistics_name = 's_p_s';
CALL trace('SELECT * FROM m JOIN p_s ON m.a = p_s.x AND m.b = p_s.y');
CALL trace('SELECT * FROM p_s JOIN m ON m.a = p_s.x AND m.b = p_s.y');
SELECT chk('SELECT * FROM m JOIN p_s ON m.a = p_s.x AND m.b = p_s.y', 346) AS m_first,
       chk('SELECT * FROM p_s JOIN m ON m.a = p_s.x AND m.b = p_s.y', 346) AS p_s_first,
       (SELECT count(*) FROM m JOIN p_s ON m.a = p_s.x AND m.b = p_s.y) AS actual;
SET pg_refjoinsel.clauselist = off;
SELECT est('SELECT * FROM m JOIN p_s ON m.a = p_s.x AND m.b = p_s.y') AS core;
SET pg_refjoinsel.clauselist = on;
DROP INDEX m_ab;

--
-- Statistics objects to choose from: the one with the fewest keys wins.
-- s_m3 (a, b, c) and s_m3_ab (a, b), created later (higher OID) but
-- smaller.  s_m3_ab keeps 4 items: (2, 2) 0.2, (1, 1) 0.3, (3, 3), (4, 4),
-- the same numbers as s_m3: 459.6, but the trace names s_m3_ab.
--
CREATE STATISTICS s_m3_ab (mcv) ON a, b FROM m3;
ALTER STATISTICS s_m3_ab SET STATISTICS 4;
ANALYZE m3;
CALL trace('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y');
SELECT chk('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y', 460) AS fewest_keys;
-- ndistinct statistics on (a, b, c) have an item for exactly (a, b): 304,
-- as for m: 598
CREATE STATISTICS s_m3_nd (ndistinct) ON a, b, c FROM m3;
ANALYZE m3;
CALL trace('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y');
SELECT chk('SELECT * FROM m3 JOIN p ON m3.a = p.x AND m3.b = p.y', 598) AS ndistinct_item;
-- Expression statistics are not used: the keys of s_m_expr are {b}, which
-- does not cover a: not applied, the per-column path gives 2.62 as above
CREATE TABLE m_expr (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO m_expr SELECT a, b FROM m;
CREATE STATISTICS s_m_expr (mcv) ON (a + 0), b FROM m_expr;
ANALYZE m_expr;
CALL trace('SELECT * FROM m_expr JOIN p ON m_expr.a = p.x AND m_expr.b = p.y');
SELECT chk('SELECT * FROM m_expr JOIN p ON m_expr.a = p.x AND m_expr.b = p.y', 3) AS expression_stats;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
