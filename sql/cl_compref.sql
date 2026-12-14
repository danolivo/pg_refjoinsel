--
-- cl_compref: composite references through the multi-column path.
--
-- lines(t, id) refers to a document of type t with number id.  A number
-- means different documents under different types, so the per-column MCV
-- list of lines.id mixes them.  The statistics object on (t, id) keeps
-- them apart:
--   * joined on id only, to a table that holds the documents of one type,
--     with lines.t fixed by a constant: a group of one clause, and the
--     constant is a test on a non-group column of the statistics object;
--   * joined on (t, id) to a table of all types: a group of two clauses.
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
-- lines (1000 rows):
--   (1, 5) 300 rows, (2, 5) 200, (1, 7) 100, (2, 8) 100,
--   (1, 100 + g) and (2, 300 + g) once each, g = 1 .. 150
-- per column: t {1: 0.55, 2: 0.45}, nd 2; id {5: 0.5, 7: 0.1, 8: 0.1},
-- nd 303.  Statistics (mcv, ndistinct) on (t, id), 4 items:
--   (1, 5) 0.3, (2, 5) 0.2, (1, 7) 0.1, (2, 8) 0.1; ndistinct 304
-- docs1 (200 rows): the documents of type 1, unique id, primary key:
--   5 (7 is missing), 8 (a number that only type 2 uses), 101 .. 200 and
--   1001 .. 1098
--
CREATE TABLE lines (t int, id int) WITH (autovacuum_enabled = off);
INSERT INTO lines SELECT 1, 5 FROM generate_series(1, 300);
INSERT INTO lines SELECT 2, 5 FROM generate_series(1, 200);
INSERT INTO lines SELECT 1, 7 FROM generate_series(1, 100);
INSERT INTO lines SELECT 2, 8 FROM generate_series(1, 100);
INSERT INTO lines SELECT 1, 100 + g FROM generate_series(1, 150) g;
INSERT INTO lines SELECT 2, 300 + g FROM generate_series(1, 150) g;
CREATE STATISTICS s_lines (mcv, ndistinct) ON t, id FROM lines;
ALTER STATISTICS s_lines SET STATISTICS 4;
CREATE TABLE docs1 (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO docs1 VALUES (5, 'five'), (8, 'eight');
INSERT INTO docs1 SELECT 100 + g, 'doc' FROM generate_series(1, 100) g;
INSERT INTO docs1 SELECT 1000 + g, 'doc' FROM generate_series(1, 98) g;
ANALYZE lines, docs1;
SELECT attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'lines' ORDER BY 1;
SELECT most_common_vals, most_common_freqs, n_distinct
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' AND statistics_name = 's_lines';

--
-- No restriction: a group of one clause and no test on another column of
-- the statistics object, so the per-column path does it, with the MCV list
-- of lines.id: 5 and 8 found, 7 not.
--   mass_found 0.6, rest 0.3, ndM_rest 300, ndP_rest 198, match 0.66
--   F = 0.6 + 0.3 * 0.66 = 0.798, 1000 * 200 * 0.798 / 200 = 798
-- (the join returns 300 + 200 + 100 + 100 = 700)
--
CALL trace('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id');
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id', 798) AS per_column,
       (SELECT count(*) FROM lines l JOIN docs1 d ON l.id = d.id) AS actual;
-- the same as the operator estimator of main
SET pg_refjoinsel.clauselist = off;
SELECT pg_refjoinsel_attach('=(integer,integer)');
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id', 798) AS operator_path;
SELECT pg_refjoinsel_detach('=(integer,integer)');
SET pg_refjoinsel.clauselist = on;

--
-- lines.t = 1: a test on t, a non-group column of s_lines.
--   same_sel = 0.55; the items: (1, 5) passes, probed, found;
--   (2, 5) fails; (1, 7) passes, not found; (2, 8) fails
--   nprobed 2, nfound 1, mass_probed 0.4, mass_found 0.3,
--   mass_excluded 0.3; nexcluded 0: the failed test is on a non-group
--   column, which the scaling of ndM accounts for
--   avail = min(0.55, 1 - 0.3) = 0.55, rest = 0.15
--   ndM' = 303 * (1 - 0.45 ^ (1000/303)) = 281.3 -> 281
--   ndM_rest = 281 - 2 = 279, ndP_rest = 199, match = 199/279
--   F = 0.3 + 0.15 * 0.71326 = 0.40699, selec = F / 200 / 0.55
--   rows of lines: 550; 550 * 200 * selec = 407.0
-- The join returns 300 + 100 = 400.  The core: 550 * 200 / 303 = 363.0;
-- the per-column path (multicolumn = off): 550 * 200 * 0.00399 = 438.9.
--
CALL trace('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1');
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1', 407) AS type_1,
       (SELECT count(*) FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1) AS actual;
SET pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1', 363) AS core;
SET pg_refjoinsel.clauselist = on;
SET pg_refjoinsel.multicolumn = off;
CALL trace('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1');
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1', 439) AS per_column;
RESET pg_refjoinsel.multicolumn;
-- the constant on the other side of the operator, or as a one-element array
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE 1 = l.t', 407) AS const_left,
       chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t IN (1)', 407) AS in_list;
--
-- lines.t = 2: (2, 5) and (2, 8) probed, both found (docs1 holds 5 and 8,
-- though as type 1 documents)
--   same_sel = 0.45, mass_excluded 0.4 (nexcluded 0); avail = 0.45
--   mass_found = mass_probed = 0.3, rest 0.15
--   ndM' = 303 * (1 - 0.55 ^ 3.30033) = 260.9 -> 261, ndM_rest = 259,
--   ndP_rest = 198, F = 0.3 + 0.15 * 198/259 = 0.41467
--   450 * 200 * F / 200 / 0.45 = 414.7  (the join returns 300)
--
CALL trace('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 2');
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 2', 415) AS type_2,
       (SELECT count(*) FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 2) AS actual;
--
-- A test on the group column as well: l.t = 1 AND l.id <> 5
--   same_sel = clauselist_selectivity of the two clauses, as for the rows
--   of lines, with s_lines: item (1, 7) matches, mcv_sel 0.1, base
--   0.55 * 0.1 = 0.055; simple 0.275, other = 0.275 - 0.055 = 0.22 (at
--   most 1 - 0.7): 0.32, 320 rows.  nongroup_sel = sel(t = 1) = 0.55.
--   (1, 5) fails id <> 5, (2, 5) fails both: nexcluded 2; (2, 8) fails
--   t = 1 only: not counted; mass_excluded 0.6
--   only (1, 7) passes: probed 1, found 0, mass_probed 0.1
--   avail = min(0.32, 1 - 0.6) = 0.32, rest 0.22
--   ndM' = 281, ndM_rest = 281 - 1 - 2 = 278, ndP_rest = 200,
--   match = 200/278, F = 0.22 * 0.71942 = 0.15827
--   selec = F / 200 / 0.32, 320 * 200 * selec = 158.3  (the join returns 100)
--
SELECT est('SELECT * FROM lines l WHERE l.t = 1 AND l.id <> 5') AS lines_rows;
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1 AND l.id <> 5', 158) AS type_1_not_5,
       (SELECT count(*) FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1 AND l.id <> 5) AS actual;
--
-- Tests that are not applied: a condition of another form on t, and a
-- condition on a column outside the statistics object.  With no usable
-- test on a non-group column, the one-clause group goes to the per-column
-- path (as without restriction: selectivity 0.00399).
--   t + 0 = 1: rows of lines 1000 * 0.005 (default for an expression) = 5,
--   5 * 200 * 0.00399 = 3.99
--
CALL trace('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t + 0 = 1');
SELECT chk('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t + 0 = 1', 4) AS expr_on_t;
--
-- The parameterized scan gets the same selectivity: docs1 inner, probed by
-- its primary key, 200 * 0.0037 = 0.74 rows per row of lines (shown as
-- 1); the join is 550 * 0.74 = 407.0.
--
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_memoize = off;
SET enable_material = off;
SELECT explain_rows('SELECT * FROM lines l JOIN docs1 d ON l.id = d.id WHERE l.t = 1');
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_memoize;
RESET enable_material;

--
-- docs (153 rows): all types, primary key (type, id):
--   (1, 5), (2, 8), (1, 101 .. 200), (2, 301 .. 351)
--   per column: type {1: 101/153, 2: 52/153}, id unique, nd 153
-- Joined on (t, id): a group of two clauses.
--   nd_M = 304 (ndistinct), nd_P = 2 * 153 clamped to 153
--   items: (1, 5) found, (2, 5) not, (1, 7) not, (2, 8) found
--   mass_found 0.4, rest 0.3, ndM_rest 300, ndP_rest 151, match 151/300
--   F = 0.4 + 0.3 * 0.50333 = 0.551, 1000 * 153 * F / 153 = 551
-- The join returns 300 + 100 + 100 + 51 = 551.
-- The core: l.t = d.type from the two MCV lists,
--   0.55 * 101/153 + 0.45 * 52/153 = 0.51601, times 1/303 for the ids:
--   1000 * 153 * 0.51601 / 303 = 260.6
-- The per-column path (multicolumn = off): l.t = d.type has MCV lists on
-- both sides (core); l.id is probed in docs_pkey under both types (the
-- enumeration of main), and the clause on the types is divided out:
--   5, 8 found, 7 not, F = 0.6 + 0.3 * 151/300 = 0.751 -> 751
--
CREATE TABLE docs (type int, id int, body text, PRIMARY KEY (type, id))
    WITH (autovacuum_enabled = off);
INSERT INTO docs VALUES (1, 5, 'five'), (2, 8, 'eight');
INSERT INTO docs SELECT 1, 100 + g, 'doc' FROM generate_series(1, 100) g;
INSERT INTO docs SELECT 2, 300 + g, 'doc' FROM generate_series(1, 51) g;
ANALYZE docs;
CALL trace('SELECT * FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id');
SELECT chk('SELECT * FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id', 551) AS two_columns,
       (SELECT count(*) FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id) AS actual;
-- the same in other forms
SELECT chk('SELECT * FROM docs d JOIN lines l ON d.id = l.id AND d.type = l.t', 551) AS swapped,
       chk('SELECT * FROM lines l JOIN docs d ON (l.t, l.id) = (d.type, d.id)', 551) AS row_form;
SET pg_refjoinsel.clauselist = off;
SELECT chk('SELECT * FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id', 261) AS core;
SET pg_refjoinsel.clauselist = on;
SET pg_refjoinsel.multicolumn = off;
CALL trace('SELECT * FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id');
SELECT chk('SELECT * FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id', 751) AS per_column;
RESET pg_refjoinsel.multicolumn;
-- A constant on the type and the join on both columns.  The constant
-- joins the equivalence class {l.t, d.type}: the planner applies l.t = 1
-- to lines and d.type = 1 to docs, and drops the clause l.t = d.type.  The
-- group is l.id = d.id alone, with the test l.t = 1 on a non-group column,
-- and the index on (type, id) has its first column bound by d.type = 1.
--   items as for lines.t = 1 above: probed 2, found 1 ((1, 5)), mass 0.4
--   and 0.3, nexcluded 0, avail 0.55, rest 0.15, ndM' = 281, ndM_rest 279
--   nd_P = nd(docs.id) = 153, const_sel = 101/153,
--   ndP_c = 153 * (1 - (52/153) ^ 1) = 101
--   ndP_rest = 101 * 153/101 - 1 = 152, match = 152/279 * 101/153 = 0.35964
--   F = 0.3 + 0.15 * 0.35964 = 0.35395, selec = F / 101 / 0.55
--   550 * 101 * selec = 353.9  (the join returns 400)
CALL trace('SELECT * FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id WHERE l.t = 1');
SELECT chk('SELECT * FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id WHERE l.t = 1', 354) AS type_const,
       (SELECT count(*) FROM lines l JOIN docs d ON l.t = d.type AND l.id = d.id WHERE l.t = 1) AS actual;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
