--
-- cl_scan: a small probed table without a usable index is read instead of
-- probed (pg_refjoinsel.scan_max_pages, pg_refjoinsel.scan_permanent).  One
-- pass over P, under the planner's snapshot and with the query's simple
-- conditions on P applied, collects P's join values with their row counts;
-- every MCV value of M that passes M's conditions is looked up there with
-- the hash and equality functions of the join operator.  Then
--
--   selec = sum over P's values v of freqM(v) * count_P(v)
--           / rows_P / divisor
--
--   rows_P   the planner's rows of P for the conditions applied in the pass:
--            P's tuples * their selectivity, rounded as the planner rounds
--            its row counts (not the rows read)
--   freqM(v) v's MCV frequency if v is in the (filtered) MCV list, else
--            ftail.  A value of P outside the list that fails M's conditions
--            on the join column contributes nothing; at most ndtail such
--            values count.
--   ftail    M has conditions on the join column, applied to P's values
--            (same types):
--              per column: (1 - nullfrac - MCV mass) / (ndM - nMCV)
--              group:      (avail_ng - mass_ng) / (ndMeff - n_ng), where
--                          avail_ng = (1 - nullfrac) * nongroup_sel and
--                          mass_ng, n_ng are the mass and the number of the
--                          MCV items that pass the non-group conditions
--            otherwise:
--              max(avail - mass, 0) / max(ndM - npass - nexcluded, 1)
--              (mass: the MCV values that pass M's conditions; avail: what
--              they leave, 1 - nullfrac without conditions)
--            ndtail is the denominator
--   divisor  selectivity of M's conditions on the join column (1 if none)
--
-- The planner multiplies selec with its own row counts of M and P, so the
-- join comes out as M's rows * sum / divisor, whatever it thinks of P.
--
-- chk(query, derived) prints the estimate, and "(derived N)" if it differs
-- from the hand-derived number.
--
\set ECHO none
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
-- the values of a small table read and looked up are tested in cl_read
SET pg_refjoinsel.read_values = off;

--
-- big (10000 rows, ANALYZE reads all of it):
--   k: 1 .. 20 100 rows each (0.01), 21 .. 40 50 rows each (0.005),
--      1001 .. 8000 once each (0.0001)
--      MCV {1 .. 40}, mass 0.3; nd 7040; the rest 0.7 over 7000 values
--   k8 bigint, km money, kn numeric, kt text: the same values
--   kf float8 = k - 1 (MCV {0 .. 39}), kv varbit[] = {k as bit(16)}
--   g = (id - 1) % 20 + 1, 500 rows each, statistics target 5:
--      MCV {1 .. 5} 0.05 each, nd 20; the rest 0.75 over 15 values
--   a = b = k, statistics (mcv, ndistinct) on (a, b) with 40 items:
--      the same frequencies as k, ndistinct 7040
--   index on k only
--
CREATE TABLE big (id int, k int, k8 bigint, km money, kn numeric, kt text,
                  kf float8, kv varbit[], g int, a int, b int)
  WITH (autovacuum_enabled = off);
INSERT INTO big SELECT i, (i - 1) / 100 + 1 FROM generate_series(1, 2000) i;
INSERT INTO big SELECT i, (i - 2001) / 50 + 21 FROM generate_series(2001, 3000) i;
INSERT INTO big SELECT i, i - 2000 FROM generate_series(3001, 10000) i;
UPDATE big SET k8 = k, km = k, kn = k, kt = k, kf = k - 1,
               kv = ARRAY[k::bit(16)::varbit],
               g = (id - 1) % 20 + 1, a = k, b = k;
ALTER TABLE big ALTER g SET STATISTICS 5;
CREATE STATISTICS big_ab (mcv, ndistinct) ON a, b FROM big;
ALTER STATISTICS big_ab SET STATISTICS 40;
CREATE INDEX big_k ON big (k);
ANALYZE big;
SELECT attname, n_distinct, null_frac,
       array_length(most_common_freqs, 1) AS nmcv,
       (SELECT array_agg(DISTINCT f ORDER BY f DESC)
          FROM unnest(most_common_freqs) f) AS freqs
  FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename = 'big' AND attname IN ('k', 'k8', 'km', 'kn', 'kt', 'kf', 'kv', 'g')
 ORDER BY 1;
SELECT most_common_vals FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename = 'big' AND attname IN ('k', 'g')
 ORDER BY attname;
SELECT statistics_name, n_distinct, array_length(most_common_freqs, 1) AS nitems,
       (SELECT array_agg(DISTINCT f ORDER BY f DESC)
          FROM unnest(most_common_freqs) f) AS freqs
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs';

--
-- The motivating case: a temporary table of 40 keys, which are the 40
-- frequent values of big, joined without an index.
--   sum = 20 * 0.01 + 20 * 0.005 = 0.3, rows_P = 40, selec = 0.3 / 40
-- Never analyzed, the planner would take keys40 for 10 pages of
-- (8192 - 24) / (24 + 8 + 4) = 226 rows (two int columns); the extension
-- counts the 40 rows instead (get_relation_info_hook), and the sum is
-- divided by the 40 rows read:
--   10000 * 40 * 0.3 / 40 = 3000, exact
-- (the core, with 2260 rows: 10000 * 2260 / 7040 = 3210.2)
--
CREATE TEMP TABLE keys40 (k int, n int);
INSERT INTO keys40 SELECT i, i FROM generate_series(1, 40) i;
CALL trace('SELECT * FROM big b JOIN keys40 t ON b.k = t.k');
SELECT est('SELECT * FROM keys40') AS p_rows,
       chk('SELECT * FROM big b JOIN keys40 t ON b.k = t.k', 3000) AS never_analyzed;
-- Analyzed: 40 rows, unique keys, no MCV list.  10000 * 40 * 0.3 / 40 =
-- 3000, which is exact.
ANALYZE keys40;
SELECT chk('SELECT * FROM big b JOIN keys40 t ON b.k = t.k', 3000) AS analyzed,
       chk('SELECT * FROM keys40 t JOIN big b ON t.k = b.k', 3000) AS swapped,
       (SELECT count(*) FROM big b JOIN keys40 t ON b.k = t.k) AS actual;
-- scan_max_pages = 0: the old behavior, no usable index, eqjoinsel:
--   10000 * 40 / max(7040, 40) = 56.8
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
CALL trace('SELECT * FROM big b JOIN keys40 t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN keys40 t ON b.k = t.k', 57) AS scan_off;
RESET pg_refjoinsel.scan_max_pages;

--
-- Keys partly outside the MCV list.  tmix (40 rows, analyzed, unique k):
--   n = 1: 1 .. 10 (MCV, 0.01), 1001 .. 1010 (tail of big)
--   n = 2: 31 .. 35 (MCV, 0.005), 1011 .. 1020 (tail), 9001 .. 9005 (not
--          in big)
-- found: 10 * 0.01 + 5 * 0.005 = 0.125
-- tail: 25 values of one row each (25 <= 7000), ftail = 0.7 / 7000 = 0.0001
--   sum = 0.125 + 25 * 0.0001 = 0.1275, selec = 0.1275 / 40
--   10000 * 40 * selec = 1275  (the join returns 1270: 9001 .. 9005 are
--   not in big)
--
CREATE TEMP TABLE tmix (k int, n int);
INSERT INTO tmix SELECT i, 1 FROM generate_series(1, 10) i;
INSERT INTO tmix SELECT i, 1 FROM generate_series(1001, 1010) i;
INSERT INTO tmix SELECT i, 2 FROM generate_series(31, 35) i;
INSERT INTO tmix SELECT i, 2 FROM generate_series(1011, 1020) i;
INSERT INTO tmix SELECT i, 2 FROM generate_series(9001, 9005) i;
ANALYZE tmix;
CALL trace('SELECT * FROM big b JOIN tmix t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN tmix t ON b.k = t.k', 1275) AS tail,
       (SELECT count(*) FROM big b JOIN tmix t ON b.k = t.k) AS actual;

--
-- Duplicate keys in P.  tdup (40 rows): 1 .. 5 three times, 21 .. 25 and
-- 1001 .. 1005 twice, 9001 five times.  The statistics target of k is 0,
-- so that ANALYZE counts the rows but builds no MCV list (with one, both
-- sides would have a list, and the pair would be left to eqjoinsel).
--   found: 5 * 0.01 * 3 + 5 * 0.005 * 2 = 0.2
--   tail: 1001 .. 1005 and 9001, 6 values, 15 rows: 15 * 0.0001 = 0.0015
--   10000 * 40 * 0.2015 / 40 = 2015  (the join returns 2010)
--
CREATE TEMP TABLE tdup (k int);
INSERT INTO tdup SELECT i FROM generate_series(1, 5) i, generate_series(1, 3);
INSERT INTO tdup SELECT i FROM generate_series(21, 25) i, generate_series(1, 2);
INSERT INTO tdup SELECT i FROM generate_series(1001, 1005) i, generate_series(1, 2);
INSERT INTO tdup SELECT 9001 FROM generate_series(1, 5);
ALTER TABLE tdup ALTER k SET STATISTICS 0;
ANALYZE tdup;
CALL trace('SELECT * FROM big b JOIN tdup t ON b.k = t.k');
SELECT est('SELECT * FROM tdup') AS p_rows,
       chk('SELECT * FROM big b JOIN tdup t ON b.k = t.k', 2015) AS duplicates,
       (SELECT count(*) FROM big b JOIN tdup t ON b.k = t.k) AS actual;

--
-- Conditions on P are applied to the rows read; rows_P = 40 * 0.5 (the
-- MCV list of n).
--   t.n = 1: 20 rows; found 1 .. 10: 0.1;
--     tail 1001 .. 1010: 0.001; 10000 * 20 * 0.101 / 20 = 1010, exact
--   t.n = 2: 20 rows; found 31 .. 35: 0.025; tail 15 values: 0.0015;
--     10000 * 20 * 0.0265 / 20 = 265  (the join returns 260)
--
CALL trace('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE t.n = 1');
SELECT chk('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE t.n = 1', 1010) AS n_1,
       chk('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE t.n = 2', 265) AS n_2;
-- A condition that the pass cannot evaluate (two columns) is not applied:
-- all 40 rows are read, sum 0.1275 as above, rows_P = 40.  The planner
-- applies it to P (DEFAULT_INEQ_SEL: 40 / 3 = 13.3, 13 rows),
-- independently:
--   10000 * 13 * 0.1275 / 40 = 414.4  (the join returns 1170)
CALL trace('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE t.n < t.k');
SELECT est('SELECT * FROM tmix t WHERE t.n < t.k') AS p_rows,
       chk('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE t.n < t.k', 414) AS two_columns;
-- No row of P passes: not applied, eqjoinsel with the planner's 1 row of
-- P (n = 3 is not in n's MCV list, which covers the column):
--   10000 * 1 / 7040 = 1.4
CALL trace('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE t.n = 3');
SELECT chk('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE t.n = 3', 1) AS no_rows;

--
-- Conditions of M on the join column: applied to the MCV list and to P's
-- values outside it; the planner applies them to M's rows, the divisor
-- cancels that.
-- P's values outside the list are tested against the conditions too, so
-- each one that passes is an average value of the rest of M:
--   ftail = (1 - 0.3) / (7040 - 40) = 0.0001
--   b.k NOT IN (1, 2, 3, 4, 5): same_sel = 1 - 5 * 0.01 = 0.95
--   excluded 1 .. 5, 35 MCV values pass
--   P's 1 .. 5 fail the condition: nothing; found 6 .. 10 and 31 .. 35:
--   0.075; tail 25 values: 0.0025
--   selec = 0.0775 / 40 / 0.95, 9500 * 40 * selec = 775  (the join
--   returns 770)
--
SELECT est('SELECT * FROM big b WHERE b.k NOT IN (1, 2, 3, 4, 5)') AS m_rows;
CALL trace('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE b.k NOT IN (1, 2, 3, 4, 5)');
SELECT chk('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE b.k NOT IN (1, 2, 3, 4, 5)', 775) AS not_in;
--
-- A value of P outside the MCV list that fails M's condition.  tg = {1,
-- 6, 7, 8}, joined on g (MCV {1 .. 5}, nd 20):
--   no condition: found 1: 0.05; tail 6, 7, 8: ftail = 0.75 / 15 = 0.05
--     10000 * 4 * (0.05 + 3 * 0.05) / 4 = 2000, exact
--   b.g <> 6: same_sel = 1 - 0.75 / 15 = 0.95, no MCV value excluded
--     ftail = (1 - 0.25) / (20 - 5) = 0.05
--     6 fails the condition; found 1: 0.05; tail 7, 8: 0.1
--     selec = 0.15 / 4 / 0.95, 9500 * 4 * selec = 1500, exact
--     (with 6 counted it would be 1900)
--
CREATE TEMP TABLE tg (g int);
INSERT INTO tg VALUES (1), (6), (7), (8);
ANALYZE tg;
SELECT est('SELECT * FROM big b WHERE b.g <> 6') AS m_rows;
CALL trace('SELECT * FROM big b JOIN tg t ON b.g = t.g WHERE b.g <> 6');
SELECT chk('SELECT * FROM big b JOIN tg t ON b.g = t.g', 2000) AS g_all,
       chk('SELECT * FROM big b JOIN tg t ON b.g = t.g WHERE b.g <> 6', 1500) AS g_ne_6,
       (SELECT count(*) FROM big b JOIN tg t ON b.g = t.g WHERE b.g <> 6) AS actual;
--
-- A condition that removes most of the rest of M:
--   b.k IN (1, 1001, 1002, 1003): same_sel = 0.01 + 3 * 0.0001 = 0.0103
--   1 passes, 39 MCV values excluded; ftail = 0.7 / 7000 = 0.0001
--   found 1: 0.01; tail 1001 .. 1003 (the other values of tmix fail the
--   condition): 0.0003
--   103 * 40 * 0.0103 / 40 / 0.0103 = 103, exact
--
SELECT est('SELECT * FROM big b WHERE b.k IN (1, 1001, 1002, 1003)') AS m_rows;
SELECT chk('SELECT * FROM big b JOIN tmix t ON b.k = t.k WHERE b.k IN (1, 1001, 1002, 1003)', 103) AS in_list,
       (SELECT count(*) FROM big b JOIN tmix t ON b.k = t.k WHERE b.k IN (1, 1001, 1002, 1003)) AS actual;

--
-- NULLs in P's join column.  tnull: 1 .. 10 and 10 NULLs (analyzed:
-- null_frac 0.5, no MCV list).  The NULL rows are read and count in rows_P,
-- but have no partner:
--   10000 * 20 * 0.1 / 20 = 1000, exact
--   with t.k IS NOT NULL (applied by the pass, selectivity 0.5):
--   10000 * 10 * 0.1 / (20 * 0.5)
-- scan_max_pages = 0: eqjoinsel, 10000 * 20 * 0.5 / 7040 = 14.2
--
CREATE TEMP TABLE tnull (k int);
INSERT INTO tnull SELECT i FROM generate_series(1, 10) i;
INSERT INTO tnull SELECT NULL FROM generate_series(1, 10);
ANALYZE tnull;
CALL trace('SELECT * FROM big b JOIN tnull t ON b.k = t.k');
CALL trace('SELECT * FROM big b JOIN tnull t ON b.k = t.k WHERE t.k IS NOT NULL');
SELECT chk('SELECT * FROM big b JOIN tnull t ON b.k = t.k', 1000) AS nulls,
       chk('SELECT * FROM big b JOIN tnull t ON b.k = t.k WHERE t.k IS NOT NULL', 1000) AS not_null;
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SELECT chk('SELECT * FROM big b JOIN tnull t ON b.k = t.k', 14) AS scan_off;
RESET pg_refjoinsel.scan_max_pages;

--
-- The multi-column path: (a, b) of big, through its statistics object.
-- tpair (20 rows, statistics target 0 on both columns):
--   (1, 1) .. (10, 10), (21, 21) twice, (11, 12), (12, 11),
--   (1001, 1001) .. (1005, 1005), (9001, 9001)
--   found: 10 * 0.01 + 2 * 0.005 = 0.11 (11 combinations)
--   tail: (11, 12), (12, 11), 1001 .. 1005, 9001: 8 rows;
--     ndM 7040 (ndistinct), ftail = 0.7 / (7040 - 40) = 0.0001
--   10000 * 20 * 0.1108 / 20 = 1108  (the join returns 1105)
--
CREATE TEMP TABLE tpair (a int, b int);
INSERT INTO tpair SELECT i, i FROM generate_series(1, 10) i;
INSERT INTO tpair VALUES (21, 21), (21, 21), (11, 12), (12, 11), (9001, 9001);
INSERT INTO tpair SELECT i, i FROM generate_series(1001, 1005) i;
ALTER TABLE tpair ALTER a SET STATISTICS 0, ALTER b SET STATISTICS 0;
ANALYZE tpair;
CALL trace('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b');
SELECT chk('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b', 1108) AS pair,
       chk('SELECT * FROM tpair t JOIN big m ON t.b = m.b AND t.a = m.a', 1108) AS swapped,
       (SELECT count(*) FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b) AS actual;
-- A condition of M on a group column: m.a NOT IN (1, 2)
--   same_sel = 0.98; items (1, 1), (2, 2) excluded; no non-group
--   condition: avail_ng = 1, mass_ng = 0.3, n_ng = 40,
--   ftail = 0.7 / (7040 - 40) = 0.0001
--   P's (1, 1), (2, 2) fail it; found (3, 3) .. (10, 10), (21, 21) x 2:
--   0.09; tail 8 rows: 0.0008
--   9800 * 20 * 0.0908 / 20 / 0.98 = 908  (the join returns 905)
CALL trace('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b WHERE m.a NOT IN (1, 2)');
SELECT chk('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b WHERE m.a NOT IN (1, 2)', 908) AS m_cond;
-- A condition of P: t.a < 1000 passes 14 rows, found 0.11, tail (11, 12),
-- (12, 11): 0.0002.  The planner, without statistics on t.a, takes 1/3
-- of P: 20 / 3 = 6.67 rows, rounded: 7.  The sum is relative to the 14
-- rows read; the planner's error on P is left as the core leaves it (a
-- correction folded into the selectivity would be applied once more for
-- every other clause of P):
--   10000 * 7 * 0.1102 / 14 = 551  (the join returns 1100)
SELECT est('SELECT * FROM tpair t WHERE t.a < 1000') AS p_rows,
       chk('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b WHERE t.a < 1000', 551) AS p_cond;
-- A condition that removes most of the rest of M: m.a IN (1, 2, 1001, 1002)
--   same_sel = 0.02 + 2 * 0.0001 = 0.0202 (a's own MCV list), 202 rows
--   items (1, 1), (2, 2) pass; ftail = 0.7 / (7040 - 40) = 0.0001 as above
--   found (1, 1), (2, 2): 0.02; tail (1001, 1001), (1002, 1002): 0.0002
--   202 * 20 * 0.0202 / 20 / 0.0202 = 202, exact
CALL trace('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b WHERE m.a IN (1, 2, 1001, 1002)');
SELECT chk('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b WHERE m.a IN (1, 2, 1001, 1002)', 202) AS m_in,
       (SELECT count(*) FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b WHERE m.a IN (1, 2, 1001, 1002)) AS actual;
--
-- A condition on a column of the statistics object outside the group.
-- bigc: (a, b) of big and c = id % 2; statistics (mcv, ndistinct) on
-- (a, b, c) with 80 items: (k, k, 0) and (k, k, 1) for k = 1 .. 40,
-- 0.005 each for k <= 20, 0.0025 for k > 20; ndistinct of (a, b) 7040.
-- tq (11 rows, statistics target 0): (1, 1), (1001, 1001) .. (1010, 1010)
-- WHERE m.c = 0 AND m.a IN (1, 1001, .., 1010):
--   items passing: (1, 1, 0) 0.005
--   nongroup_sel = 0.5 (c's MCV list); avail_ng = 0.5
--   items passing c = 0: 40, mass_ng = 20 * 0.005 + 20 * 0.0025 = 0.15
--   ndMeff = 7040 * (1 - 0.5 ^ (10000 / 7040)) = 4409.8 -> 4410
--   ftail = (0.5 - 0.15) / (4410 - 40) = 0.000080092
--   sum = 0.005 + 10 * 0.000080092 = 0.0058009
--   same_sel (the extended MCV list): mcv_sel 0.005 for (1, 1, 0); simple
--   0.011 * 0.5 = 0.0055, less the base frequency 0.01 * 0.01 * 0.5 of
--   that item: 0.00545; same_sel = 0.01045, M's rows 104.5, rounded 104
--   104 * 11 * 0.0058009 / 11 / 0.01045 = 57.7  (the join returns 55:
--   half of 1001 .. 1010 have c = 0)
-- Items that fail both a group and a non-group condition stay out of
-- mass_ng and n_ng.
--
CREATE TABLE bigc WITH (autovacuum_enabled = off) AS
  SELECT id, a, b, id % 2 AS c FROM big;
CREATE STATISTICS bigc_abc (mcv, ndistinct) ON a, b, c FROM bigc;
ALTER STATISTICS bigc_abc SET STATISTICS 80;
ANALYZE bigc;
SELECT statistics_name, n_distinct, array_length(most_common_freqs, 1) AS nitems,
       (SELECT array_agg(DISTINCT f ORDER BY f DESC)
          FROM unnest(most_common_freqs) f) AS freqs
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' AND statistics_name = 'bigc_abc';
CREATE TEMP TABLE tq (a int, b int);
INSERT INTO tq VALUES (1, 1);
INSERT INTO tq SELECT i, i FROM generate_series(1001, 1010) i;
ALTER TABLE tq ALTER a SET STATISTICS 0, ALTER b SET STATISTICS 0;
ANALYZE tq;
CALL trace('SELECT * FROM bigc m JOIN tq t ON m.a = t.a AND m.b = t.b WHERE m.c = 0 AND m.a IN (1, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010)');
SELECT chk('SELECT * FROM bigc m JOIN tq t ON m.a = t.a AND m.b = t.b WHERE m.c = 0 AND m.a IN (1, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010)', 58) AS nongroup,
       (SELECT count(*) FROM bigc m JOIN tq t ON m.a = t.a AND m.b = t.b WHERE m.c = 0 AND m.a IN (1, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010)) AS actual;
-- multicolumn = off: each clause on its own through a scan, 19 values
--   m.a: found 1 .. 12 (one row each, 0.01): 0.12, and 21 (two rows,
--   0.005): 0.01; tail 1001 .. 1005, 9001: 0.0006; selec 0.1306 / 20
--   m.b: the same
--   10000 * 20 * (0.1306 / 20) ^ 2 = 8.5
SET pg_refjoinsel.multicolumn = off;
CALL trace('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b');
SELECT chk('SELECT * FROM big m JOIN tpair t ON m.a = t.a AND m.b = t.b', 9) AS per_column;
RESET pg_refjoinsel.multicolumn;

--
-- The size limit.  t400 (400 rows, 2 pages, analyzed, unique): 1 .. 40
-- and 1001 .. 1360.
--   scan_max_pages = 1: not read, no usable index; eqjoinsel:
--     10000 * 400 / 7040 = 568.2; keys40 (1 page) is still read
--   scan_max_pages = 2: found 0.3, tail 360 rows: 0.036
--     10000 * 400 * 0.336 / 400 = 3360, exact
--
CREATE TEMP TABLE t400 (k int, n int);
INSERT INTO t400 SELECT i, i FROM generate_series(1, 40) i;
INSERT INTO t400 SELECT i, i FROM generate_series(1001, 1360) i;
ANALYZE t400;
SELECT pg_relation_size('t400') / current_setting('block_size')::int AS pages;
SET pg_refjoinsel.scan_max_pages = 1;
CALL trace('SELECT * FROM big b JOIN t400 t ON b.k = t.k');
CALL trace('SELECT * FROM big b JOIN keys40 t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN t400 t ON b.k = t.k', 568) AS too_large;
SET pg_refjoinsel.scan_max_pages = 2;
CALL trace('SELECT * FROM big b JOIN t400 t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN t400 t ON b.k = t.k', 3360) AS read,
       (SELECT count(*) FROM big b JOIN t400 t ON b.k = t.k) AS actual;
RESET pg_refjoinsel.scan_max_pages;

--
-- The default limit is 4 pages.  t5p (1000 rows, 5 pages, analyzed,
-- unique): 1 .. 40 and 1001 .. 1960.
--   default: not read; eqjoinsel 10000 * 1000 / 7040 = 1420.5
--   scan_max_pages = 5: found 0.3, tail 960 * 0.0001 = 0.096
--     10000 * 1000 * 0.396 / 1000 = 3960, exact
--
SHOW pg_refjoinsel.scan_max_pages;
CREATE TEMP TABLE t5p (k int, n int);
INSERT INTO t5p SELECT i, i FROM generate_series(1, 40) i;
INSERT INTO t5p SELECT i, i FROM generate_series(1001, 1960) i;
ANALYZE t5p;
SELECT pg_relation_size('t5p') / current_setting('block_size')::int AS pages;
CALL trace('SELECT * FROM big b JOIN t5p t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN t5p t ON b.k = t.k', 1420) AS five_pages;
SET pg_refjoinsel.scan_max_pages = 5;
CALL trace('SELECT * FROM big b JOIN t5p t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN t5p t ON b.k = t.k', 3960) AS five_pages_read,
       (SELECT count(*) FROM big b JOIN t5p t ON b.k = t.k) AS actual;
RESET pg_refjoinsel.scan_max_pages;

--
-- A permanent table is read only with scan_permanent = on (reading it
-- while planning counts as a sequential scan and takes a predicate lock
-- under SERIALIZABLE).  perm40: the keys of keys40, analyzed.
--   off: no usable index, eqjoinsel 10000 * 40 / 7040 = 56.8
--   on:  3000, as for keys40
--
CREATE TABLE perm40 (k int) WITH (autovacuum_enabled = off);
INSERT INTO perm40 SELECT i FROM generate_series(1, 40) i;
ANALYZE perm40;
SHOW pg_refjoinsel.scan_permanent;
CALL trace('SELECT * FROM big b JOIN perm40 t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN perm40 t ON b.k = t.k', 57) AS permanent_off;
SET pg_refjoinsel.scan_permanent = on;
CALL trace('SELECT * FROM big b JOIN perm40 t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN perm40 t ON b.k = t.k', 3000) AS permanent_on;
RESET pg_refjoinsel.scan_permanent;
--
-- An index on P: probed, as before (max_probes = 32 values):
--   1 .. 20 and 21 .. 32 found: mass_found 0.26, rest 0.74
--   ndM_rest = 7040 - 32 = 7008, ndP_rest = 40 - 32 = 8, match = 8 / 7008
--   F = 0.26 + 0.74 * 8 / 7008 = 0.260845, 10000 * 40 * F / 40 = 2608.4
-- max_probes = 40: mass_found 0.3, ndP_rest 0: F = 0.3, 3000
--
CREATE TEMP TABLE kidx (k int, n int);
INSERT INTO kidx SELECT i, i FROM generate_series(1, 40) i;
CREATE INDEX kidx_k ON kidx (k);
ANALYZE kidx;
CALL trace('SELECT * FROM big b JOIN kidx t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN kidx t ON b.k = t.k', 2608) AS index_probed;
SET pg_refjoinsel.max_probes = 40;
SELECT chk('SELECT * FROM big b JOIN kidx t ON b.k = t.k', 3000) AS index_probed_40;
RESET pg_refjoinsel.max_probes;

--
-- An empty P: not applied (it may be filled before execution).  Never
-- analyzed, it is counted (0 rows) instead of the planner's 10 pages of
-- 255 rows, so the join is estimated at the planner's minimum of 1 row
-- (the core with 2550 rows: 10000 * 2550 / 7040 = 3622.2)
--
CREATE TEMP TABLE tempty (k int);
CALL trace('SELECT * FROM big b JOIN tempty t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN tempty t ON b.k = t.k', 1) AS empty;

--
-- The pass sees what the query would see.  ttx: 1001 .. 1040, analyzed
-- (40 rows in 1 page).
--   nothing found, tail 40 * 0.0001 = 0.004 (there is no floor):
--   10000 * 40 * 0.004 / 40 = 40, exact
-- Inserting 1 .. 10 in the transaction: 50 rows read, found 0.1, tail
-- 0.004, relative to the 50 rows read; the planner keeps 40 rows (the
-- density of the last ANALYZE), and that error stays:
--   10000 * 40 * 0.104 / 50 = 832  (the join returns 1040)
-- After ROLLBACK: 40 again.
--
CREATE TEMP TABLE ttx (k int);
INSERT INTO ttx SELECT i FROM generate_series(1001, 1040) i;
ANALYZE ttx;
CALL trace('SELECT * FROM big b JOIN ttx t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN ttx t ON b.k = t.k', 40) AS tail_only;
BEGIN;
INSERT INTO ttx SELECT i FROM generate_series(1, 10) i;
CALL trace('SELECT * FROM big b JOIN ttx t ON b.k = t.k');
SELECT chk('SELECT * FROM big b JOIN ttx t ON b.k = t.k', 832) AS in_transaction;
ROLLBACK;
SELECT chk('SELECT * FROM big b JOIN ttx t ON b.k = t.k', 40) AS rolled_back;

--
-- A cross-type operator, bigint = int: the hash functions of the two
-- types agree (both are in integer_ops).  As for int = int: 3000.
--
CALL trace('SELECT * FROM big b JOIN keys40 t ON b.k8 = t.k');
SELECT chk('SELECT * FROM big b JOIN keys40 t ON b.k8 = t.k', 3000) AS int8_int4,
       chk('SELECT * FROM big b JOIN keys40 t ON t.k = b.k8', 3000) AS int4_int8;
-- M's conditions take M's type, so they are not applied to P's values
-- of another type.  With b.k8 <> 5 (and b.k <> 5 for comparison):
--   same_sel 0.99, 5 excluded (0.01), mass 0.29
--   int = int:    ftail = 0.7 / 7000 = 0.0001; P's 5 fails the condition;
--                 9900 * 40 * 0.29 / 40 / 0.99 = 2900, exact
--   bigint = int: avail = min(0.99, 1 - 0.01), ftail = (0.99 - 0.29) /
--                 (7040 - 39 - 1) = 0.0001; P's 5 is tail: 0.29 + 0.0001,
--                 2901
SELECT chk('SELECT * FROM big b JOIN keys40 t ON b.k = t.k WHERE b.k <> 5', 2900) AS same_type,
       chk('SELECT * FROM big b JOIN keys40 t ON b.k8 = t.k WHERE b.k8 <> 5', 2901) AS cross_type;

--
-- An operator that cannot hash: money = money is mergejoinable only
-- (pg_operator.oprcanhash is false).  Declined; eqjoinsel:
--   10000 * 40 / 7040 = 56.8
--
SELECT oprcanhash, oprcanmerge FROM pg_operator WHERE oid = '=(money,money)'::regoperator;
CREATE TEMP TABLE kmoney (km money);
INSERT INTO kmoney SELECT i FROM generate_series(1, 40) i;
ANALYZE kmoney;
CALL trace('SELECT * FROM big b JOIN kmoney t ON b.km = t.km');
SELECT chk('SELECT * FROM big b JOIN kmoney t ON b.km = t.km', 57) AS no_hash;

--
-- Values that the operator calls equal but that are stored differently are
-- separate entries of the pass; a value of M finds all of them.
-- pnum (statistics target 0): 1.0, 1.00, 2.000, 1001.0
--   found 1 (two rows) and 2: 2 * 0.01 + 0.01; tail 1001: 0.0001
--   10000 * 4 * 0.0301 / 4 = 301, exact
-- pflt: 0, -0, 1 against kf = k - 1 (0 and 1 are 0.01):
--   2 * 0.01 + 0.01, 10000 * 3 * 0.03 / 3 = 300, exact
--
CREATE TEMP TABLE pnum (x numeric);
INSERT INTO pnum VALUES (1.0), (1.00), (2.000), (1001.0);
ALTER TABLE pnum ALTER x SET STATISTICS 0;
ANALYZE pnum;
CALL trace('SELECT * FROM big b JOIN pnum t ON b.kn = t.x');
SELECT chk('SELECT * FROM big b JOIN pnum t ON b.kn = t.x', 301) AS numeric_scales,
       (SELECT count(*) FROM big b JOIN pnum t ON b.kn = t.x) AS actual;
CREATE TEMP TABLE pflt (x float8);
INSERT INTO pflt VALUES ('0'), ('-0'), ('1');
ALTER TABLE pflt ALTER x SET STATISTICS 0;
ANALYZE pflt;
CALL trace('SELECT * FROM big b JOIN pflt t ON b.kf = t.x');
SELECT chk('SELECT * FROM big b JOIN pflt t ON b.kf = t.x', 300) AS signed_zeros,
       (SELECT count(*) FROM big b JOIN pflt t ON b.kf = t.x) AS actual;

--
-- An array of a type that cannot hash: varbit[] = varbit[] is array_eq,
-- whose hash support depends on the element type.  Declined without an
-- error; eqjoinsel: 10000 * 40 / 7040 = 56.8
--
CREATE TEMP TABLE pvb (v varbit[]);
INSERT INTO pvb SELECT ARRAY[i::bit(16)::varbit] FROM generate_series(1, 40) i;
ANALYZE pvb;
CALL trace('SELECT * FROM big b JOIN pvb t ON b.kv = t.v');
SELECT chk('SELECT * FROM big b JOIN pvb t ON b.kv = t.v', 57) AS varbit_array;

--
-- A key stored out of line is not fetched while planning: declined.
-- ptoast (statistics target 0, storage external): '1', '2' and a key of
-- 4000 bytes.  eqjoinsel with the default 200 distinct values of P:
--   10000 * 3 / 7040 = 4.3
-- With t.t IN ('1', '2') the long key fails the condition first, and the
-- pass goes on: found '1', '2': 0.02; rows_P = 3 * (2 * 0.005) = 0.03,
-- at least 1 (and the planner's row count of P is 1):
--   10000 * 1 * 0.02 / 1 = 200, exact
--
CREATE TEMP TABLE ptoast (t text);
ALTER TABLE ptoast ALTER t SET STORAGE EXTERNAL, ALTER t SET STATISTICS 0;
INSERT INTO ptoast VALUES ('1'), ('2'), (repeat('x', 4000));
ANALYZE ptoast;
SELECT pg_relation_size('ptoast') / current_setting('block_size')::int AS pages,
       pg_relation_size(reltoastrelid) > 0 AS toasted
  FROM pg_class WHERE oid = 'ptoast'::regclass;
CALL trace('SELECT * FROM big b JOIN ptoast t ON b.kt = t.t');
SELECT chk('SELECT * FROM big b JOIN ptoast t ON b.kt = t.t', 4) AS out_of_line;
CALL trace('SELECT * FROM big b JOIN ptoast t ON b.kt = t.t WHERE t.t IN (''1'', ''2'')');
SELECT chk('SELECT * FROM big b JOIN ptoast t ON b.kt = t.t WHERE t.t IN (''1'', ''2'')', 200) AS short_keys,
       (SELECT count(*) FROM big b JOIN ptoast t ON b.kt = t.t WHERE t.t IN ('1', '2')) AS actual;

--
-- The join and the parameterized index scan of big agree: rows per loop
-- times the outer rows is the join estimate.
--   keys40:               10000 * 0.3 / 40 = 75 per row, 40 * 75 = 3000
--   tmix, t.n = 1:        10000 * 0.101 / 20 = 50.5 per row, 20 * 50.5 = 1010
--   tmix, NOT IN (1 .. 5): 9500 * 0.0775 / 40 / 0.95 = 19.375 per row,
--                         40 * 19.375 = 775
-- With clauselist = off: 10000 / 7040 = 1.4 per row, 57.
--
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_bitmapscan = off;
SET enable_memoize = off;
SET enable_material = off;
SELECT explain_rows('SELECT * FROM keys40 t JOIN big b ON b.k = t.k');
SELECT explain_rows('SELECT * FROM tmix t JOIN big b ON b.k = t.k WHERE t.n = 1');
SELECT explain_rows('SELECT * FROM tmix t JOIN big b ON b.k = t.k WHERE b.k NOT IN (1, 2, 3, 4, 5)');
SET pg_refjoinsel.clauselist = off;
SELECT explain_rows('SELECT * FROM keys40 t JOIN big b ON b.k = t.k');
SET pg_refjoinsel.clauselist = on;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_bitmapscan;
RESET enable_memoize;
RESET enable_material;
RESET max_parallel_workers_per_gather;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
