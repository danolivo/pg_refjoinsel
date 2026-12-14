--
-- cl_read: reading a small side and looking its own values up in the
-- other side's index (pg_refjoinsel.read_values, DESIGN 4b), and MCV lists
-- on both sides (pg_refjoinsel.both_mcv, DESIGN 4c).
--
-- Reading.  If a side M may be read (a temporary table of this session, or
-- any table with scan_permanent; at most scan_max_pages pages) and the
-- other side P has a usable btree index, rjs_readm_selectivity() reads M
-- with its simple conditions applied and collects its distinct join values
-- (combinations, for a group) with their numbers of rows:
--
--   nrows    rows of M that pass its conditions (NULL keys included)
--   freq_v   rows of M with value v / nrows
--   rowsP    P's tuples * const_sel (the part of P the lookups see)
--   known    sum(freq_v * freqP(v) * rowsP) over the values v that P's MCV
--            list holds (per-column, or P's extended MCV statistics for a
--            group): they are not looked up ("in the MCV list of P")
--   take-all the other values with freq_v >= 1/max_probes, at most
--            max_probes/2 of them, most frequent first: all looked up
--   sample   up to max_probes - |take-all| of the rest, chosen by a partial
--            Fisher-Yates shuffle seeded with 0x5DEECE66D ^ (number of the
--            rest), looked up
--   rows(S)  for a set S of looked-up values: sum(freq_v * count_v) over
--            the counted v; a count cut by count_limit is raised to avgrows
--            if that is larger; the found values the budget left uncounted
--            get mean = (sum of counts + avgrows) / (ncounted + 1) of S
--            alone (with avgrows = 0 the plain mean; with nothing counted
--            in S, max(avgrows, 1))
--   avgrows  P's rows per value in its part, if P's number of distinct
--            values is known, else 0
--   J        = known + rows(take-all) + rows(sample), if the sample is the
--              whole rest; else rows(sample) / mass(sample) * mass(rest),
--              or mass(rest) / (nprobed(sample) + 2) * max(avgrows, 1) if
--              the sample found nothing
--   selec    = J / rowsP / enum_join_sel
--
-- J is per row of M read.  The planner multiplies selec by its own rows of
-- M and P, so with no other conditions the join comes out as nrows * J:
-- exact when every value is looked up or known.  A small table never
-- vacuumed or analyzed is counted when the planner first sees it
-- (get_relation_info_hook), so its rows are right too; M's conditions keep
-- the planner's own selectivity.  The operators must take one type on both
-- sides, and the pair's equivalence class must have at most two non-constant
-- members.  The per-column path tries M = the first relation, then the
-- second; the multi-column path tries it for groups of two or more clauses,
-- where it counts as measuring all of M.
--
-- MCV lists on both sides.  With counting on (count_limit > 0) and both_mcv
-- on, the per-column path no longer leaves such a pair to eqjoinsel(): M is
-- the side whose partner can be probed or read, and of two such the side
-- whose first max_probes MCV frequencies add up to more; M's MCV values
-- that P's list holds bring freqP * rowsP rows without a lookup, the rest
-- are probed and counted, and rjs_compute_selectivity() follows (see
-- cl_count).  If both lists hold every value of their columns, or the
-- class has a third member, eqjoinsel() keeps the pair.  The multi-column
-- path no longer declines a probed side with MCV statistics.
--
-- No table here is vacuumed: a VACUUM may or may not set pages all-visible,
-- depending on the other sessions of the cluster.  So no page is
-- all-visible, every count rests on a sample of at most 16 entries per
-- value checked under the planner's snapshot, all of them live: the counts
-- are exact.
--
-- chk(query, derived) prints the estimate, and "(derived N)" if it differs
-- from the number derived by hand in the comment above the query.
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
RESET client_min_messages;
CREATE EXTENSION pg_refjoinsel;
CREATE SCHEMA rjs;
SET search_path = rjs, public;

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

-- Plan a query and show nothing but the messages of the planner
CREATE PROCEDURE plan(query text)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE 'EXPLAIN ' || query;
END $$;
\set VERBOSITY terse
\set ECHO all

LOAD 'pg_refjoinsel';
SET pg_refjoinsel.clauselist = on;
SET max_parallel_workers_per_gather = 0;
SET pg_refjoinsel.log_timing = off;
SHOW pg_refjoinsel.read_values;
SHOW pg_refjoinsel.both_mcv;
SHOW pg_refjoinsel.scan_max_pages;
SHOW pg_refjoinsel.max_probes;

--
-- reg (7000 rows, 31 pages, permanent): k 1 .. 50 100 rows each ("hot"),
-- 51 .. 1050 2 rows each ("cold"); index on k.  ANALYZE reads every row;
-- every value repeats, so n_distinct = 1050 and the MCV list has 100
-- entries: 1 .. 50 (1/70 each: 100 rows) and 51 .. 100 (2/7000: 2 rows),
-- mass 0.728571.
--   avgrows = 7000 / 1050 = 6.6667
-- regn: the same rows with n_distinct 1050 and no MCV list: every value
-- is looked up.
-- regx: the same rows, analyzed, then its statistics on k cleared: its
-- number of distinct values is a default and avgrows = 0.
--
CREATE TABLE reg (k int, v int) WITH (autovacuum_enabled = off);
INSERT INTO reg SELECT k, i FROM generate_series(1, 50) k, generate_series(1, 100) i;
INSERT INTO reg SELECT k, i FROM generate_series(51, 1050) k, generate_series(1, 2) i;
CREATE INDEX reg_k ON reg (k);
ANALYZE reg;
CREATE TABLE regn (k int, v int) WITH (autovacuum_enabled = off);
INSERT INTO regn SELECT * FROM reg;
CREATE INDEX regn_k ON regn (k);
ANALYZE regn;
SELECT pg_clear_attribute_stats('rjs', 'regn', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'regn',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 1050::real);
CREATE TABLE regx (k int, v int) WITH (autovacuum_enabled = off);
INSERT INTO regx SELECT * FROM reg;
CREATE INDEX regx_k ON regx (k);
ANALYZE regx;
SELECT pg_clear_attribute_stats('rjs', 'regx', 'k', false);
SELECT relname, reltuples, relpages FROM pg_class
 WHERE relname IN ('reg', 'regn', 'regx') ORDER BY 1;
SELECT tablename, n_distinct, array_length(most_common_freqs, 1) AS nmcv,
       (SELECT array_agg(DISTINCT f ORDER BY f DESC)
          FROM unnest(most_common_freqs) f) AS freqs,
       (most_common_vals::text::int[])[49:52] AS vals_49_52,
       (most_common_vals::text::int[])[100] AS val_100
  FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename IN ('reg', 'regn', 'regx')
   AND attname = 'k'
 ORDER BY 1;

--
-- 1. Unique keys, every value known or looked up: exact.
--
-- m20 (temp, 20 rows, analyzed): k 1 .. 20, unique, so no MCV list.
--   Against reg: all 20 values are in reg's MCV list, nothing is looked up:
--     known = 20 * (1/20) * (1/70) * 7000 = 100 = J
--   Against regn: 20 values of 1/20 >= 1/32: 16 are taken all, the other
--   4 are the whole rest; all found with 100 rows: J = 100
--   20 * 100 = 2000, exact, with m20 on either side of the join.
-- mmix (temp, 30 rows, analyzed): k 1 .. 10 (hot), 51 .. 60 (cold),
-- 5001 .. 5010 (not in reg), unique.
--   reg:  1 .. 10 and 51 .. 60 known, 5001 .. 5010 looked up, not found
--   regn: all 30 looked up (16 taken all, 14 the rest)
--   J = (10 * 100 + 10 * 2) / 30 = 34, 30 * 34 = 1020, exact
--
CREATE TEMP TABLE m20 (k int);
INSERT INTO m20 SELECT generate_series(1, 20);
CREATE TEMP TABLE mmix (k int);
INSERT INTO mmix SELECT generate_series(1, 10);
INSERT INTO mmix SELECT generate_series(51, 60);
INSERT INTO mmix SELECT generate_series(5001, 5010);
ANALYZE m20, mmix;
SELECT tablename, n_distinct, most_common_vals FROM pg_stats
 WHERE tablename IN ('m20', 'mmix') ORDER BY 1;
CALL trace('SELECT * FROM m20 m JOIN reg r ON r.k = m.k');
CALL trace('SELECT * FROM reg r JOIN m20 m ON m.k = r.k');
CALL trace('SELECT * FROM m20 m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM m20 m JOIN reg r ON r.k = m.k', 2000) AS m20_reg,
       chk('SELECT * FROM reg r JOIN m20 m ON m.k = r.k', 2000) AS reg_m20,
       chk('SELECT * FROM m20 m JOIN regn r ON r.k = m.k', 2000) AS m20_regn,
       (SELECT count(*) FROM m20 m JOIN reg r ON r.k = m.k) AS actual;
CALL trace('SELECT * FROM mmix m JOIN reg r ON r.k = m.k');
CALL trace('SELECT * FROM mmix m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM mmix m JOIN reg r ON r.k = m.k', 1020) AS mmix_reg,
       chk('SELECT * FROM mmix m JOIN regn r ON r.k = m.k', 1020) AS mmix_regn,
       (SELECT count(*) FROM mmix m JOIN reg r ON r.k = m.k) AS actual;
--
-- read_values = off: the previous decisions.
-- Against regn: no MCV list on either side, eqjoinsel:
--   m20:  20 * 7000 / max(20, 1050) = 133.3
--   mmix: 30 * 7000 / 1050 = 200
-- Against reg: reg's MCV list is looked up in a pass over M (cl_scan),
-- divided by the rows read:
--   m20:  20 values of 1/70, sum 2/7, 7000 * 20 * (2/7) / 20 = 2000
--   mmix: 1 .. 10 (1/70) and 51 .. 60 (2/7000) are in the list:
--         10/70 + 20/7000 = 0.145714; 5001 .. 5010 are outside, at
--         ftail = (1 - 0.728571) / (1050 - 100) = 2/7000 each: 0.002857
--         sum 0.148571, 7000 * 30 * 0.148571 / 30 = 1040
--
SET pg_refjoinsel.read_values = off;
CALL trace('SELECT * FROM m20 m JOIN regn r ON r.k = m.k');
CALL trace('SELECT * FROM mmix m JOIN reg r ON r.k = m.k');
SELECT chk('SELECT * FROM m20 m JOIN regn r ON r.k = m.k', 133) AS m20_regn_off,
       chk('SELECT * FROM mmix m JOIN regn r ON r.k = m.k', 200) AS mmix_regn_off,
       chk('SELECT * FROM m20 m JOIN reg r ON r.k = m.k', 2000) AS m20_reg_off,
       chk('SELECT * FROM mmix m JOIN reg r ON r.k = m.k', 1040) AS mmix_reg_off;
RESET pg_refjoinsel.read_values;
--
-- It needs counting and probes: count_limit = 0 or max_probes = 0 turn it
-- off (max_probes = 0 turns everything off: eqjoinsel, 133 and 200).
--
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m20 m JOIN regn r ON r.k = m.k', 133) AS m20_uncounted;
RESET pg_refjoinsel.count_limit;
SET pg_refjoinsel.max_probes = 0;
SELECT chk('SELECT * FROM mmix m JOIN regn r ON r.k = m.k', 200) AS mmix_noprobes;
RESET pg_refjoinsel.max_probes;

--
-- 2. More values than max_probes: strata and a sample.
--
-- m40 (temp, 40 rows): k 1 .. 40, all hot; regn.  1/40 < 1/32: nothing is
-- taken all, 32 of the 40 are sampled; whichever they are, each has 100
-- rows:
--   rows(sample) = 32 * (1/40) * 100 = 80, mass 0.8, the rest's mass 1
--   J = 80 / 0.8 = 100, 40 * 100 = 4000, exact; tail 1 - 0.8 = 20%
--
CREATE TEMP TABLE m40 (k int);
INSERT INTO m40 SELECT generate_series(1, 40);
ANALYZE m40;
CALL trace('SELECT * FROM m40 m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM m40 m JOIN regn r ON r.k = m.k', 4000) AS m40,
       (SELECT count(*) FROM m40 m JOIN regn r ON r.k = m.k) AS actual;
--
-- msamp (temp, 40 rows): k 1 .. 20 (hot) and 5001 .. 5020 (not in reg),
-- inserted in that order.  Against regn: nothing taken all, 32 of 40
-- sampled.  Which depends on the order of M's hash set (64 buckets,
-- hashint4, a new entry first in its bucket; sorting 40 equal counts
-- keeps it: the sort returns a presorted array as it is) and on the
-- shuffle seeded with 0x5DEECE66D ^ 40.  A replica of both (pg_prng
-- xoroshiro128**, outside this test) gives the sample
--   17 5006 5014 7 5011 5019 5016 14 5001 19 5008 5003 12 5002 3 10
--   18 5013 5012 1 5020 20 13 6 9 5009 5018 5017 8 5 5004 5015
-- which leaves out 2, 4, 11, 15, 16 and 5005, 5007, 5010: 15 hot values
-- found.
--   rows(sample) = 15 * (1/40) * 100 = 37.5, J = 37.5 / 0.8 = 46.875
--   40 * 46.875 = 1875  (the join returns 2000)
-- max_probes = 16 takes the first 16 of the same shuffle (the seed depends
-- on the number of values only): 17 7 14 19 12 3 10 are hot, 7 found.
--   J = 7 * (1/40) * 100 / 0.4 = 43.75, 40 * 43.75 = 1750
-- max_probes = 40: every value, exact: 2000
--
CREATE TEMP TABLE msamp (k int);
INSERT INTO msamp SELECT generate_series(1, 20);
INSERT INTO msamp SELECT generate_series(5001, 5020);
ANALYZE msamp;
CALL trace('SELECT * FROM msamp m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM msamp m JOIN regn r ON r.k = m.k', 1875) AS sampled32,
       (SELECT count(*) FROM msamp m JOIN regn r ON r.k = m.k) AS actual;
SET pg_refjoinsel.max_probes = 16;
CALL trace('SELECT * FROM msamp m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM msamp m JOIN regn r ON r.k = m.k', 1750) AS sampled16;
SET pg_refjoinsel.max_probes = 40;
SELECT chk('SELECT * FROM msamp m JOIN regn r ON r.k = m.k', 2000) AS all40;
RESET pg_refjoinsel.max_probes;
--
-- Against reg the hot half is known from reg's MCV list (known = 20 *
-- (1/40) * 100 = 50); the 20 others are the rest.
--   max_probes = 32: all 20 looked up, none found: J = 50, 2000, exact
--   max_probes = 16: 16 of 20 sampled, none found:
--     J = 50 + (20/40) / (16 + 2) * 6.6667 = 50.1852, 40 * J = 2007.4
--
CALL trace('SELECT * FROM msamp m JOIN reg r ON r.k = m.k');
SELECT chk('SELECT * FROM msamp m JOIN reg r ON r.k = m.k', 2000) AS msamp_reg;
SET pg_refjoinsel.max_probes = 16;
SELECT chk('SELECT * FROM msamp m JOIN reg r ON r.k = m.k', 2007) AS msamp_reg16;
RESET pg_refjoinsel.max_probes;
--
-- A sample that finds nothing: mnone (temp, 40 rows), k 5001 .. 5040,
-- none in reg's list.  The rest may still hold a partner, with P's
-- average:
--   J = 1 / (32 + 2) * 6.6667 = 0.196078, 40 * J = 7.8
--   selectivity 0.196078 / 7000 = 2.80112e-05
-- With every value looked up and none found, J = 0: the selectivity is 0
-- (the planner still says 1 row).
--
CREATE TEMP TABLE mnone (k int);
INSERT INTO mnone SELECT generate_series(5001, 5040);
ANALYZE mnone;
SELECT chk('SELECT * FROM mnone m JOIN reg r ON r.k = m.k', 8) AS none_sampled;
SET pg_refjoinsel.max_probes = 40;
SELECT chk('SELECT * FROM mnone m JOIN reg r ON r.k = m.k', 1) AS none_all;
RESET pg_refjoinsel.max_probes;
--
-- Strata.  mstrat (temp, 100 rows): k 1 .. 4 ten times each (0.1, hot),
-- 51 .. 110 once each (0.01, cold: 2 rows in regn).  Against regn, the
-- four hot values (0.1 >= 1/32) are taken all; 28 of the 60 others are
-- sampled, every one with 2 rows, so whichever they are:
--   rows(take-all) = 4 * 0.1 * 100 = 40
--   rows(sample) = 28 * 0.01 * 2 = 0.56, mass 0.28, the rest's 0.6
--   J = 40 + 0.56 / 0.28 * 0.6 = 41.2, 100 * J = 4120, exact
--   tail (0.6 - 0.28) / 1 = 32%
-- (one sample of 32 among all 64 values would hold the four hot ones or
-- not, by chance)
--
CREATE TEMP TABLE mstrat (k int);
INSERT INTO mstrat SELECT k FROM generate_series(1, 4) k, generate_series(1, 10);
INSERT INTO mstrat SELECT generate_series(51, 110);
ANALYZE mstrat;
CALL trace('SELECT * FROM mstrat m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM mstrat m JOIN regn r ON r.k = m.k', 4120) AS strata,
       (SELECT count(*) FROM mstrat m JOIN regn r ON r.k = m.k) AS actual;

--
-- 3. NULL keys in M.  NULLs are rows read but not values; the planner's
-- null_frac of M plays no part.  All against regn.
-- mnull (temp, 20 rows, analyzed, null_frac 0.5): k 1 .. 10 and 10 NULLs.
--   nrows 20, 10 values: J = 10 * (1/20) * 100 = 50, 20 * 50 = 1000, exact
-- mnull80 (temp, 80 rows): k 1 .. 40 and 40 NULLs; 1/80 < 1/32, 32 of 40
-- values sampled, the rest's mass 0.5:
--   rows(sample) = 32 * (1/80) * 100 = 40, mass 0.4
--   J = 40 / 0.4 * 0.5 = 50, 80 * 50 = 4000, exact
-- mnull80n: k 5001 .. 5040 and 40 NULLs:
--   J = 0.5 / 34 * 6.6667 = 0.0980392, 80 * J = 7.8
--   selectivity 0.0980392 / 7000 = 1.40056e-05
--
CREATE TEMP TABLE mnull (k int);
INSERT INTO mnull SELECT generate_series(1, 10);
INSERT INTO mnull SELECT NULL FROM generate_series(1, 10);
CREATE TEMP TABLE mnull80 (k int);
INSERT INTO mnull80 SELECT generate_series(1, 40);
INSERT INTO mnull80 SELECT NULL FROM generate_series(1, 40);
CREATE TEMP TABLE mnull80n (k int);
INSERT INTO mnull80n SELECT generate_series(5001, 5040);
INSERT INTO mnull80n SELECT NULL FROM generate_series(1, 40);
ANALYZE mnull, mnull80, mnull80n;
SELECT tablename, null_frac FROM pg_stats
 WHERE tablename IN ('mnull', 'mnull80', 'mnull80n') ORDER BY 1;
CALL trace('SELECT * FROM mnull m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM mnull m JOIN regn r ON r.k = m.k', 1000) AS nulls,
       chk('SELECT * FROM mnull80 m JOIN regn r ON r.k = m.k', 4000) AS nulls_sampled,
       chk('SELECT * FROM mnull80n m JOIN regn r ON r.k = m.k', 8) AS nulls_none,
       (SELECT count(*) FROM mnull m JOIN regn r ON r.k = m.k) AS actual;

--
-- 4. M's conditions, and a never-analyzed M.
-- mc (temp, 40 rows, never analyzed): k 1 .. 20 with f = k, k 5001 ..
-- 5020 with f = k - 5000.  The planner would take it for 10 pages of 226
-- rows; get_relation_info_hook counts its 40 rows instead (est 40), and
-- the planner applies its default 1/3 to "f <= 5": 13.3 -> 13.
--
CREATE TEMP TABLE mc (k int, f int);
INSERT INTO mc SELECT k, k FROM generate_series(1, 20) k;
INSERT INTO mc SELECT k, k - 5000 FROM generate_series(5001, 5020) k;
SELECT est('SELECT * FROM mc') AS m_rows,
       est('SELECT * FROM mc WHERE f <= 5') AS m_rows_cond;
--
-- "f <= 5" is applied in the pass: 10 rows, 10 values; 1 .. 5 are known
-- from reg's list, 5001 .. 5005 looked up, not found.
--   J = 5 * (1/10) * 100 = 50, selec = 50 / 7000 = 0.00714286
--   the join: 13 * 7000 * selec = 650  (it returns 500: the planner's own
--   1/3 for the condition stands)
-- "k <= 3", on the join column: 3 rows, J = 100, 13 * 100 = 1300 (300)
-- "(f + 0) < 3" is not simple, so not applied in the pass; with "f <= 5"
-- the planner takes 40 / 9 = 4.4 -> 4 rows: 4 * 50 = 200 (200)
--
CALL trace('SELECT * FROM mc m JOIN reg r ON r.k = m.k WHERE m.f <= 5');
SELECT chk('SELECT * FROM mc m JOIN reg r ON r.k = m.k WHERE m.f <= 5', 650) AS cond,
       (SELECT count(*) FROM mc m JOIN reg r ON r.k = m.k WHERE m.f <= 5) AS actual;
SELECT chk('SELECT * FROM mc m JOIN reg r ON r.k = m.k WHERE m.k <= 3', 1300) AS cond_join_column,
       (SELECT count(*) FROM mc m JOIN reg r ON r.k = m.k WHERE m.k <= 3) AS actual;
SELECT est('SELECT * FROM mc WHERE f <= 5 AND (f + 0) < 3') AS m_rows_two,
       chk('SELECT * FROM mc m JOIN reg r ON r.k = m.k WHERE m.f <= 5 AND (m.f + 0) < 3', 200) AS not_simple,
       (SELECT count(*) FROM mc m JOIN reg r ON r.k = m.k WHERE m.f <= 5 AND (m.f + 0) < 3) AS actual;
--
-- Without conditions, against regn: 40 values, the keys of msamp in the
-- same order: the same sample, 15 found, J = 46.875, 40 * J = 1875.
-- read_values = off: eqjoinsel with mc's default number of distinct
-- values (its 40 rows): 40 * 7000 / max(40, 1050) = 266.7.
-- scan_max_pages = 0: no counting either, the planner's 2260 rows
-- (10 pages of (8192 - 24) / (24 + 8 + 4) = 226), and eqjoinsel
-- 2260 * 7000 / max(200, 1050) = 15066.7.
--
SELECT chk('SELECT * FROM mc m JOIN regn r ON r.k = m.k', 1875) AS never_analyzed;
SET pg_refjoinsel.read_values = off;
SELECT chk('SELECT * FROM mc m JOIN regn r ON r.k = m.k', 267) AS never_analyzed_off;
RESET pg_refjoinsel.read_values;
SET pg_refjoinsel.scan_max_pages = 0;
SELECT est('SELECT * FROM mc') AS m_rows_uncounted,
       chk('SELECT * FROM mc m JOIN regn r ON r.k = m.k', 15067) AS never_analyzed_noscan;
RESET pg_refjoinsel.scan_max_pages;
--
-- No row passes: "f > 100".  The read gives up, and the MCV paths follow:
-- reg's MCV list against a pass over mc, which has no qualifying rows
-- either, so the core estimate stands.  Against regn, nothing at all: the
-- reason of the read is kept.
--
CALL trace('SELECT * FROM mc m JOIN reg r ON r.k = m.k WHERE m.f > 100');
CALL trace('SELECT * FROM mc m JOIN regn r ON r.k = m.k WHERE m.f > 100');
--
-- A never-analyzed M joined to two tables.  mc2 (temp, 20 rows): k = j =
-- 1 .. 20.  regj (240 rows): j 1 .. 20 three times, 21 .. 200 once; index
-- on j; its MCV list holds 1 .. 20 (3/240).
--   m.k = regn.k: 20 values looked up, 100 rows each: J1 = 100
--   m.j = regj.j: 20 values known: J2 = 20 * (1/20) * (3/240) * 240 = 3
--   20 * J1 * J2 = 6000, exact.  Each selectivity is per row read, and
--   the rows of mc2 are counted once, by the hook (est 20).
--
CREATE TEMP TABLE mc2 (k int, j int);
INSERT INTO mc2 SELECT i, i FROM generate_series(1, 20) i;
CREATE TABLE regj (j int) WITH (autovacuum_enabled = off);
INSERT INTO regj SELECT j FROM generate_series(1, 20) j, generate_series(1, 3);
INSERT INTO regj SELECT generate_series(21, 200);
CREATE INDEX regj_j ON regj (j);
ANALYZE regj;
SELECT array_length(most_common_vals::text::int[], 1) AS nmcv,
       (most_common_vals::text::int[])[1:3] AS first3, most_common_freqs[1] AS freq
  FROM pg_stats WHERE tablename = 'regj';
CALL trace('SELECT * FROM mc2 m JOIN regn r ON r.k = m.k JOIN regj q ON q.j = m.j');
SELECT est('SELECT * FROM mc2') AS m_rows,
       chk('SELECT * FROM mc2 m JOIN regn r ON r.k = m.k JOIN regj q ON q.j = m.j', 6000) AS two_tables,
       (SELECT count(*) FROM mc2 m JOIN regn r ON r.k = m.k JOIN regj q ON q.j = m.j) AS actual;

--
-- 5. P's leading column bound by a constant: const_sel.
-- regs (9100 rows): sep = 1 holds the rows of reg (7000), sep = 2 has k
-- 1 .. 1050 twice each (2100); one index on (sep, k), usable only with
-- sep bound.  regs's MCV list on k: 1 .. 50 (102/9100 each), 51 .. 100
-- (4/9100), taken for the whole table: a known value brings
-- freqP * tuples * const_sel rows, whatever its rows under the constant.
--   sep = 1 (rowsP 7000): 1 .. 10 bring 102/9100 * 7000 = 78.46 (they
--     have 100), 51 .. 60 3.08 (2); 5001 .. 5010 not found:
--     J = (10 * 78.4615 + 10 * 3.0769) / 30 = 27.1795, 30 * J = 815.4
--   sep = 2 (rowsP 2100): 23.54 and 0.92 rows (2 each):
--     J = (10 * 23.5385 + 10 * 0.9231) / 30 = 8.1538, 30 * J = 244.6
--     (the join returns 40)
-- regsn: regs without the MCV list on k (n_distinct 1050): every value is
-- counted under the constant, exact:
--   sep = 1: J = 34, 1020;  sep = 2: J = 20 * 2 / 30, 40
--
CREATE TABLE regs (sep int, k int) WITH (autovacuum_enabled = off);
INSERT INTO regs SELECT 1, k FROM reg;
INSERT INTO regs SELECT 2, k FROM generate_series(1, 1050) k, generate_series(1, 2);
CREATE INDEX regs_sep_k ON regs (sep, k);
ANALYZE regs;
CREATE TABLE regsn (sep int, k int) WITH (autovacuum_enabled = off);
INSERT INTO regsn SELECT * FROM regs;
CREATE INDEX regsn_sep_k ON regsn (sep, k);
ANALYZE regsn;
SELECT pg_clear_attribute_stats('rjs', 'regsn', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'regsn',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 1050::real);
SELECT attname, (most_common_vals::text::int[])[1:2] AS vals,
       (SELECT array_agg(DISTINCT f ORDER BY f DESC)
          FROM unnest(most_common_freqs) f) AS freqs
  FROM pg_stats WHERE tablename = 'regs' ORDER BY 1;
CALL trace('SELECT * FROM mmix m JOIN regs r ON r.k = m.k WHERE r.sep = 2');
SELECT chk('SELECT * FROM mmix m JOIN regs r ON r.k = m.k WHERE r.sep = 1', 815) AS sep1,
       chk('SELECT * FROM mmix m JOIN regs r ON r.k = m.k WHERE r.sep = 2', 245) AS sep2,
       (SELECT count(*) FROM mmix m JOIN regs r ON r.k = m.k WHERE r.sep = 1) AS actual1,
       (SELECT count(*) FROM mmix m JOIN regs r ON r.k = m.k WHERE r.sep = 2) AS actual2;
SELECT chk('SELECT * FROM mmix m JOIN regsn r ON r.k = m.k WHERE r.sep = 1', 1020) AS sep1_counted,
       chk('SELECT * FROM mmix m JOIN regsn r ON r.k = m.k WHERE r.sep = 2', 40) AS sep2_counted;

--
-- 6. Which side is read.  The per-column path tries the relation that
-- comes first in the query, then the other.
-- t1 (temp, 50 rows): k 1 .. 10 five times; t2 (temp, 30 rows): k 5 .. 14
-- three times; both indexed and analyzed, each with an MCV list of all its
-- values (0.1 each).  The join: 6 values * 5 * 3 = 90.
--   t1 read: 5 .. 10 known from t2's list, 0.1 * 30 = 3 rows each,
--     1 .. 4 looked up: J = 6 * (5/50) * 3 = 1.8, 50 * 1.8 = 90
--   t2 read: J = 6 * (3/30) * 0.1 * 50 = 3, 30 * 3 = 90
-- m20 has no index, so with t1 it is always m20 that is read:
--   J = 10 * (1/20) * 5 = 2.5, 20 * 2.5 = 50
--
CREATE TEMP TABLE t1 (k int);
INSERT INTO t1 SELECT k FROM generate_series(1, 10) k, generate_series(1, 5);
CREATE INDEX t1_k ON t1 (k);
CREATE TEMP TABLE t2 (k int);
INSERT INTO t2 SELECT k FROM generate_series(5, 14) k, generate_series(1, 3);
CREATE INDEX t2_k ON t2 (k);
ANALYZE t1, t2;
CALL trace('SELECT * FROM t1 JOIN t2 ON t1.k = t2.k');
CALL trace('SELECT * FROM t2 JOIN t1 ON t1.k = t2.k');
CALL trace('SELECT * FROM t1 JOIN m20 m ON t1.k = m.k');
SELECT chk('SELECT * FROM t1 JOIN t2 ON t1.k = t2.k', 90) AS t1_t2,
       chk('SELECT * FROM t2 JOIN t1 ON t1.k = t2.k', 90) AS t2_t1,
       chk('SELECT * FROM t1 JOIN m20 m ON t1.k = m.k', 50) AS t1_m20,
       (SELECT count(*) FROM t1 JOIN m20 m ON t1.k = m.k) AS actual;

--
-- 7. M too big, and other sides that cannot be read.
-- mbig (temp, 2000 rows, 9 pages): k 1 .. 20 and 5001 .. 6980, unique.
-- More than scan_max_pages = 4: not read.  No MCV list on mbig; reg's
-- list cannot be probed into mbig (no index, too big to scan): eqjoinsel,
--   2000 * 7000 / max(2000, 1050) = 7000
-- scan_max_pages = 16: read; 1 .. 20 known (known = 20 * (1/2000) * 100 =
-- 1), the 1980 others the rest, none in reg, so the sample finds nothing
-- whichever it is:
--   max_probes 32:   J = 1 + 0.99 / 34 * 6.6667 = 1.19412, 2388.2
--   max_probes 1000: J = 1 + 0.99 / 1002 * 6.6667 = 1.00659, 2013.2
--   (the join returns 2000)
--
CREATE TEMP TABLE mbig (k int);
INSERT INTO mbig SELECT generate_series(1, 20);
INSERT INTO mbig SELECT generate_series(5001, 6980);
ANALYZE mbig;
SELECT pg_relation_size('mbig') / current_setting('block_size')::int AS pages;
CALL trace('SELECT * FROM mbig m JOIN reg r ON r.k = m.k');
SELECT chk('SELECT * FROM mbig m JOIN reg r ON r.k = m.k', 7000) AS too_big;
SET pg_refjoinsel.scan_max_pages = 16;
CALL trace('SELECT * FROM mbig m JOIN reg r ON r.k = m.k');
SELECT chk('SELECT * FROM mbig m JOIN reg r ON r.k = m.k', 2388) AS big_sampled;
SET pg_refjoinsel.max_probes = 1000;
SELECT chk('SELECT * FROM mbig m JOIN reg r ON r.k = m.k', 2013) AS big_1000;
RESET pg_refjoinsel.max_probes;
RESET pg_refjoinsel.scan_max_pages;
--
-- scan_max_pages = 0: nothing is read (m20 / regn: eqjoinsel, 133).
--
SET pg_refjoinsel.scan_max_pages = 0;
SELECT chk('SELECT * FROM m20 m JOIN regn r ON r.k = m.k', 133) AS no_reading;
RESET pg_refjoinsel.scan_max_pages;
--
-- An operator with different types: m8.k bigint = regn.k int (int84eq).
-- The read compares M's values among themselves with the join operator:
-- not done.  Then no MCV list anywhere: eqjoinsel, 20 * 7000 / 1050 =
-- 133.3, where m20 gets 2000.
--
CREATE TEMP TABLE m8 (k bigint);
INSERT INTO m8 SELECT generate_series(1, 20);
ANALYZE m8;
CALL trace('SELECT * FROM m8 m JOIN regn r ON r.k = m.k');
SELECT chk('SELECT * FROM m8 m JOIN regn r ON r.k = m.k', 133) AS int8_int4;
--
-- Keys stored compressed: mt (temp) holds 20 long, compressible text keys
-- that regt (indexed) holds 10 times each.  The read gives up, and the
-- trace keeps its reason.  Values wider than 1 kB are left out of
-- ANALYZE's statistics and taken to be all distinct: no MCV list on
-- either side, n_distinct 20 and 200.  eqjoinsel: 20 * 200 / 200 = 20
-- (the join returns 200).
--
CREATE TEMP TABLE mt (k text);
INSERT INTO mt SELECT repeat('x', 3000) || i FROM generate_series(1, 20) i;
CREATE TABLE regt (k text) WITH (autovacuum_enabled = off);
INSERT INTO regt SELECT repeat('x', 3000) || i FROM generate_series(1, 20) i, generate_series(1, 10);
CREATE INDEX regt_k ON regt (k);
ANALYZE regt;
ANALYZE mt;
CALL trace('SELECT * FROM mt m JOIN regt r ON r.k = m.k');
SELECT chk('SELECT * FROM mt m JOIN regt r ON r.k = m.k', 20) AS compressed,
       (SELECT count(*) FROM mt m JOIN regt r ON r.k = m.k) AS actual;

--
-- 8. Counting within the read: count_limit, its budget of 8 * count_limit
-- entries shared by the strata, and heavy values in P's MCV list.
-- m20, count_limit = 50 (budget 400).
--   reg: every value known from the list, nothing counted: 2000, exact.
--   regn: 16 values taken all; 1 .. 8 of them (in the order of the hash
--     set) capped at 50 use up the budget, the other 8 and the 4 of the
--     rest are found, not counted.  Each stratum has its own mean:
--     take-all: found = 8 * (1/20) * 50 = 20, mean = (400 + 6.6667) / 9
--               = 45.1852, rows = 20 + 0.4 * 45.1852 = 38.0741
--     rest:     nothing counted, mean max(6.6667, 1): 0.2 * 6.6667 = 1.3333
--     J = 39.4074, 20 * J = 788.1
--   regx (avgrows 0): take-all 20 + 0.4 * 50 = 40, rest 0.2 * 1 = 0.2,
--     J = 40.2, 20 * J = 804
-- count_limit = 5 (budget 40) against regn, below the average: 8 capped
-- at 5, raised to 6.6667: take-all found 0.4 * 6.6667, mean 6.6667,
-- rows 0.8 * 6.6667; rest 0.2 * 6.6667: J = 6.6667, 20 * J = 133.3
--
SET pg_refjoinsel.count_limit = 50;
SELECT chk('SELECT * FROM m20 m JOIN reg r ON r.k = m.k', 2000) AS limit50_known,
       chk('SELECT * FROM m20 m JOIN regn r ON r.k = m.k', 788) AS limit50,
       chk('SELECT * FROM m20 m JOIN regx r ON r.k = m.k', 804) AS limit50_nd_unknown;
SET pg_refjoinsel.count_limit = 5;
SELECT chk('SELECT * FROM m20 m JOIN regn r ON r.k = m.k', 133) AS limit5;
RESET pg_refjoinsel.count_limit;
--
-- A heavy key.  regh (5000 rows): k = 1 3000 rows, 2 .. 1001 2 rows each;
-- MCV list 1 (0.6), 2 .. 100 (0.0004); n_distinct 1001.  reghn: the same
-- without the list.  mh (temp, 20 rows): k 1 and 2001 .. 2019.
--   regh:  1 is known, 0.6 * 5000 = 3000 rows; the 19 others looked up,
--          not found: J = (1/20) * 3000 = 150, 20 * J = 3000, exact
--   reghn: 1 is looked up, its count stops at count_limit = 1000 (more
--          than the average 5000 / 1001): J = (1/20) * 1000 = 50, 1000
--
CREATE TABLE regh (k int) WITH (autovacuum_enabled = off);
INSERT INTO regh SELECT 1 FROM generate_series(1, 3000);
INSERT INTO regh SELECT k FROM generate_series(2, 1001) k, generate_series(1, 2);
CREATE INDEX regh_k ON regh (k);
ANALYZE regh;
CREATE TABLE reghn (k int) WITH (autovacuum_enabled = off);
INSERT INTO reghn SELECT * FROM regh;
CREATE INDEX reghn_k ON reghn (k);
ANALYZE reghn;
SELECT pg_clear_attribute_stats('rjs', 'reghn', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'reghn',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 1001::real);
SELECT n_distinct, array_length(most_common_freqs, 1) AS nmcv,
       (most_common_vals::text::int[])[1:4] AS first4, most_common_freqs[1:2] AS freqs
  FROM pg_stats WHERE tablename = 'regh';
CREATE TEMP TABLE mh (k int);
INSERT INTO mh SELECT 1;
INSERT INTO mh SELECT generate_series(2001, 2019);
ANALYZE mh;
CALL trace('SELECT * FROM mh m JOIN regh r ON r.k = m.k');
SELECT chk('SELECT * FROM mh m JOIN regh r ON r.k = m.k', 3000) AS heavy_known,
       chk('SELECT * FROM mh m JOIN reghn r ON r.k = m.k', 1000) AS heavy_capped,
       (SELECT count(*) FROM mh m JOIN regh r ON r.k = m.k) AS actual;

--
-- 9. The multi-column path.
-- gp (2000 rows, permanent): (i, i) for i 1 .. 10 100 rows each, (i, i + 1)
-- 2 rows each, (i, 0) for i 11 .. 990 once; index on (x, y).  Both
-- columns have MCV lists; no extended statistics, so nothing is known.
--   joint ndistinct (product, clamped): min(990 * 12, 2000) = 2000
-- gmt (temp, 8 rows, never analyzed, counted by the hook: 8; no statistics
-- object): (1,1) .. (5,5), (1,2), (2,3), (20,20).  Read as a whole, 8
-- combinations (all taken all) looked up in gp_xy in one descent each:
--   J = (5 * 100 + 2 * 2) / 8 = 63, 8 * 63 = 504, exact
--   selec = 63 / 2000 = 0.0315
--   standard: 1 / max(8, 990) * 1 / max(8, 12) = 8.41751e-05
-- The other orientation (M = gp) has no MCV statistics, so the read is the
-- only one.
--
CREATE TABLE gp (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO gp SELECT i, i FROM generate_series(1, 10) i, generate_series(1, 100);
INSERT INTO gp SELECT i, i + 1 FROM generate_series(1, 10) i, generate_series(1, 2);
INSERT INTO gp SELECT i, 0 FROM generate_series(11, 990) i;
CREATE INDEX gp_xy ON gp (x, y);
ANALYZE gp;
SELECT attname, n_distinct, most_common_vals FROM pg_stats
 WHERE tablename = 'gp' ORDER BY 1;
CREATE TEMP TABLE gmt (a int, b int);
INSERT INTO gmt VALUES (1, 1), (2, 2), (3, 3), (4, 4), (5, 5), (1, 2), (2, 3), (20, 20);
CALL trace('SELECT * FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b');
SELECT chk('SELECT * FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b', 504) AS group_read,
       chk('SELECT * FROM gp JOIN gmt m ON gp.x = m.a AND gp.y = m.b', 504) AS swapped,
       (SELECT count(*) FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b) AS actual;
--
-- count_limit = 50 (budget 400): (1,1) .. (5,5) are capped at 50 (250
-- entries), (1,2), (2,3) counted with 2.  avgrows = 2000 / 2000 = 1.
--   J = 5 * (1/8) * 50 + 2 * (1/8) * 2 = 31.75, 8 * J = 254
--
SET pg_refjoinsel.count_limit = 50;
SELECT chk('SELECT * FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b', 254) AS group_limit50;
RESET pg_refjoinsel.count_limit;
--
-- M's conditions in the group: "a <= 2" leaves (1,1), (2,2), (1,2),
-- (2,3), 4 rows: J = (100 + 100 + 2 + 2) / 4 = 51.  The planner takes
-- 8 / 3 = 2.7 -> 3 rows: 3 * 51 = 153 (the join returns 204).
--
SELECT chk('SELECT * FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b WHERE m.a <= 2', 153) AS group_cond,
       (SELECT count(*) FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b WHERE m.a <= 2) AS actual;
--
-- read_values = off: neither orientation has MCV statistics, the group is
-- left to the per-column path.  Each clause has an MCV list on gp only;
-- gmt has no index, so gp's list is looked up in a pass over gmt (cl_scan),
-- divided by its 8 rows read:
--   a = x: gmt.a holds 1, 2 twice, 3, 4, 5, 20 once; x's list 1 .. 10
--          (0.051), mass 0.51, nd 990; 20 is outside the list, at
--          ftail = 0.49 / (990 - 10) = 0.0005:
--          (7 * 0.051 + 0.0005) / 8 = 0.0446875
--   b = y: gmt.b holds 1, 4, 5, 20 once, 2, 3 twice; y's list is all of
--          y (mass 1), so 20 gets nothing: (0.05 + 6 * 0.051) / 8 = 0.0445
--   8 * 2000 * 0.0446875 * 0.0445 = 31.8  (each clause alone is right,
--   715 and 712 rows; their product, taken as independent, is not)
--
SET pg_refjoinsel.read_values = off;
CALL trace('SELECT * FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b');
SELECT chk('SELECT * FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b', 32) AS group_off;
RESET pg_refjoinsel.read_values;

--
-- 10. MCV lists on both sides, per column.
-- mm (300 rows, permanent, no index): k 1 .. 10, 51 .. 60, 3001 .. 3010,
-- 10 rows each: MCV list of all 30 values, 1/30 each, mass 1.  Only reg
-- can be probed (mm is permanent and has no index), so M = mm.  1 .. 10
-- and 51 .. 60 are in reg's list: 1/70 * 7000 = 100 and 2/7000 * 7000 = 2
-- rows, no lookup; 3001 .. 3010 are looked up, not found.
--   F = mass_found = 2/3 (nothing left: rest 0)
--   found = 10/30 * 100 + 10/30 * 2 = 34, tail 0
--   selec = 34 / (F * 7000) * F = 34 / 7000, 300 * 34 = 10200, exact
-- eqjoinsel with both lists (matched 1 .. 10 and 51 .. 60):
--   matchprod = 10/30 * 1/70 + 10/30 * 2/7000 = 0.0048571
--   totalsel1 = matchprod + 1/3 * 0.271429 / (1050 - 100) = 0.0049524
--   totalsel2 = matchprod + 0.271429 * 1/3 / (30 - 20) = 0.0139048
--   0.0049524 * 300 * 7000 = 10400
--
CREATE TABLE mm (k int) WITH (autovacuum_enabled = off);
INSERT INTO mm SELECT k FROM generate_series(1, 10) k, generate_series(1, 10);
INSERT INTO mm SELECT k FROM generate_series(51, 60) k, generate_series(1, 10);
INSERT INTO mm SELECT k FROM generate_series(3001, 3010) k, generate_series(1, 10);
ANALYZE mm;
--
-- mm3 (300 rows, permanent, index on k): k 1 .. 10 10 rows each, 3001 ..
-- 3200 once: MCV list of 1 .. 10, nd 210.  Both sides can be probed; the
-- first 32 values of reg's list add up to 32/70 = 0.457, mm3's 10 to 1/3:
-- M = reg.  Its first 32 values (1 .. 32, 1/70 each) are looked up in
-- mm3; 1 .. 10 are in mm3's list, 1/30 * 300 = 10 rows each.
--   mass_probed = 32/70, mass_found = 10/70, rest = 38/70
--   ndM_rest = 1050 - 32 = 1018, ndP_rest = 210 - 10 = 200
--   match = 200 / 1018 = 0.196464, F = 10/70 + 38/70 * match = 0.249509
--   rows = 300, avgrows = 300 / 210 = 1.428571
--   found = 10/70 * 10 = 1.428571, mean = (100 + 1.428571) / 11 = 9.220779
--   remrows = max((300 - 100) / (210 - 10), 1) = 1
--   share = (0.728571 - 32/70) / (38/70) = 0.5
--   J = 1.428571 + (F - 10/70) * (0.5 * 9.220779 + 0.5 * 1) = 1.973604
--   selec = J / 300 = 0.00657868, 7000 * 300 * selec = 13815.2
--   (the join returns 10000)
-- eqjoinsel (matched 1 .. 10):
--   matchprod = 10/30 * 1/70 = 0.0047619
--   totalsel1 = matchprod + 2/3 * (0.271429 + 0.585714) / (1050 - 10)
--             = 0.0053114
--   totalsel2 = matchprod + 0.585714 * 2/3 / 200 + 0.271429 * 2/3 / 200
--             = 0.0076190
--   0.0053114 * 300 * 7000 = 11153.9
--
CREATE TABLE mm3 (k int) WITH (autovacuum_enabled = off);
INSERT INTO mm3 SELECT k FROM generate_series(1, 10) k, generate_series(1, 10);
INSERT INTO mm3 SELECT generate_series(3001, 3200);
CREATE INDEX mm3_k ON mm3 (k);
ANALYZE mm3;
SELECT tablename, n_distinct, array_length(most_common_freqs, 1) AS nmcv,
       (SELECT sum(f) FROM unnest(most_common_freqs) f) AS mass
  FROM pg_stats WHERE tablename IN ('mm', 'mm3') ORDER BY 1;
CALL trace('SELECT * FROM mm m JOIN reg r ON r.k = m.k');
CALL trace('SELECT * FROM mm3 m JOIN reg r ON r.k = m.k');
SELECT chk('SELECT * FROM mm m JOIN reg r ON r.k = m.k', 10200) AS both_mm,
       chk('SELECT * FROM reg r JOIN mm m ON r.k = m.k', 10200) AS both_mm_swapped,
       chk('SELECT * FROM mm3 m JOIN reg r ON r.k = m.k', 13815) AS both_mm3,
       (SELECT count(*) FROM mm m JOIN reg r ON r.k = m.k) AS actual_mm,
       (SELECT count(*) FROM mm3 m JOIN reg r ON r.k = m.k) AS actual_mm3;
--
-- mmi: mm with an index on k.  Now both sides can be probed, and mm's
-- list (1) covers more than the first 32 of reg's (0.457): M = mmi,
-- 10200.
--
CREATE TABLE mmi (k int) WITH (autovacuum_enabled = off);
INSERT INTO mmi SELECT * FROM mm;
CREATE INDEX mmi_k ON mmi (k);
ANALYZE mmi;
CALL trace('SELECT * FROM reg r JOIN mmi m ON r.k = m.k');
SELECT chk('SELECT * FROM reg r JOIN mmi m ON r.k = m.k', 10200) AS both_mmi;
--
-- Both lists hold every value of their columns: eqjoinsel() is exact and
-- keeps the pair.  mmc (150 rows, indexed): k 1 .. 10 and 51 .. 55 ten
-- times each, MCV list of all 15 (1/15), n_distinct 15 (mm's is 30: both
-- are stored as counts, not as fractions of the rows).  With mm:
--   15 matched: 15 * 1/30 * 1/15 = 1/30, nothing else
--   300 * 150 / 30 = 1500, exact
--
CREATE TABLE mmc (k int) WITH (autovacuum_enabled = off);
INSERT INTO mmc SELECT k FROM generate_series(1, 10) k, generate_series(1, 10);
INSERT INTO mmc SELECT k FROM generate_series(51, 55) k, generate_series(1, 10);
CREATE INDEX mmc_k ON mmc (k);
ANALYZE mmc;
SELECT tablename, n_distinct, array_length(most_common_freqs, 1) AS nmcv
  FROM pg_stats WHERE tablename IN ('mm', 'mmc') ORDER BY 1;
CALL trace('SELECT * FROM mm m JOIN mmc c ON c.k = m.k');
SELECT chk('SELECT * FROM mm m JOIN mmc c ON c.k = m.k', 1500) AS both_complete,
       (SELECT count(*) FROM mm m JOIN mmc c ON c.k = m.k) AS actual;
--
-- A heavy key on both sides.  mmh (60 rows, permanent, no index): k 1, 2,
-- 3, 4, 3001, 3002 ten times each, MCV list of all six (1/6).  M = mmh,
-- P = regh (whose list is not complete: n_distinct 1001).  1 .. 4 are in
-- regh's list: 0.6 * 5000 = 3000 and 0.0004 * 5000 = 2 rows; 3001, 3002
-- are looked up, not found.
--   F = mass_found = 4/6, rest 0, tail 0
--   found = 1/6 * 3000 + 3/6 * 2 = 501, selec = 501 / 5000
--   60 * 501 = 30060, exact (a count would stop at count_limit = 1000)
-- eqjoinsel (both_mcv = off): matched 1 .. 4:
--   matchprod = 1/6 * 0.6 + 3/6 * 0.0004 = 0.1002
--   totalsel1 = matchprod + 1/3 * 0.3604 / (1001 - 100) = 0.1003333
--   totalsel2 = matchprod + 0.3604 * 1/3 / (6 - 4) = 0.1602667
--   60 * 5000 * 0.1003333 = 30100
--
CREATE TABLE mmh (k int) WITH (autovacuum_enabled = off);
INSERT INTO mmh SELECT k FROM (VALUES (1), (2), (3), (4), (3001), (3002)) v(k), generate_series(1, 10);
ANALYZE mmh;
CALL trace('SELECT * FROM mmh m JOIN regh r ON r.k = m.k');
SELECT chk('SELECT * FROM mmh m JOIN regh r ON r.k = m.k', 30060) AS both_heavy,
       (SELECT count(*) FROM mmh m JOIN regh r ON r.k = m.k) AS actual;
--
-- both_mcv = off, or count_limit = 0: the previous decision, eqjoinsel.
--
SET pg_refjoinsel.both_mcv = off;
CALL trace('SELECT * FROM mm m JOIN reg r ON r.k = m.k');
SELECT chk('SELECT * FROM mm m JOIN reg r ON r.k = m.k', 10400) AS mm_off,
       chk('SELECT * FROM mm3 m JOIN reg r ON r.k = m.k', 11154) AS mm3_off,
       chk('SELECT * FROM mmh m JOIN regh r ON r.k = m.k', 30100) AS mmh_off;
RESET pg_refjoinsel.both_mcv;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM mm m JOIN reg r ON r.k = m.k', 10400) AS mm_uncounted;
RESET pg_refjoinsel.count_limit;
--
-- With scan_permanent, mm3 (2 pages) may be read, and reading comes
-- first.  1 .. 10 are in reg's list: known = 10 * (10/300) * 100 = 33.333;
-- the 200 others (1/300 < 1/32) are the rest, none in reg, so the sample
-- of 32 finds nothing whichever it is:
--   J = 33.333 + (200/300) / 34 * 6.6667 = 33.4641, 300 * J = 10039.2
-- max_probes = 210: all 200 looked up, J = 33.333, 10000, exact.
--
SET pg_refjoinsel.scan_permanent = on;
CALL trace('SELECT * FROM mm3 m JOIN reg r ON r.k = m.k');
SELECT chk('SELECT * FROM mm3 m JOIN reg r ON r.k = m.k', 10039) AS mm3_read;
SET pg_refjoinsel.max_probes = 210;
SELECT chk('SELECT * FROM mm3 m JOIN reg r ON r.k = m.k', 10000) AS mm3_read_all;
RESET pg_refjoinsel.max_probes;
RESET pg_refjoinsel.scan_permanent;

--
-- 11. MCV statistics on both sides, multi-column.
-- gm2 (50 rows, permanent): (1,1), (2,2), (3,3), (1,2), (30,30) 10 times
-- each; statistics (mcv, ndistinct): 5 items of 0.2, ndistinct 5.  gp has
-- per-column MCV lists on x and y, which used to decline the orientation
-- M = gm2 ("MCV statistics on both sides"), and no extended statistics,
-- so nothing is known.  Now it is probed:
--   5 probed, 4 found: (1,1), (2,2), (3,3) 100 rows, (1,2) 2 rows
--   F = mass_found = 0.8 (rest 0), found = 0.2 * 302 = 60.4, tail 0
--   selec = 60.4 / (0.8 * 2000) * 0.8 = 0.0302, 50 * 2000 * selec = 3020,
--   exact
--
CREATE TABLE gm2 (a int, b int) WITH (autovacuum_enabled = off);
INSERT INTO gm2 SELECT a, b FROM (VALUES (1, 1), (2, 2), (3, 3), (1, 2), (30, 30)) v(a, b),
                                generate_series(1, 10);
CREATE STATISTICS gm2_ab (mcv, ndistinct) ON a, b FROM gm2;
ANALYZE gm2;
SELECT n_distinct, most_common_vals, most_common_freqs FROM pg_stats_ext
 WHERE statistics_name = 'gm2_ab';
CALL trace('SELECT * FROM gm2 m JOIN gp ON gp.x = m.a AND gp.y = m.b');
SELECT chk('SELECT * FROM gm2 m JOIN gp ON gp.x = m.a AND gp.y = m.b', 3020) AS group_both,
       (SELECT count(*) FROM gm2 m JOIN gp ON gp.x = m.a AND gp.y = m.b) AS actual;
--
-- both_mcv = off: the group is declined, and so is each clause (MCV lists
-- on both sides): eqjoinsel per clause.
--   a = x: gm2.a {1: 0.4, 2, 3, 30: 0.2}, nd 4; gp.x {1 .. 10: 0.051}, nd
--          990; matched 1, 2, 3:
--     matchprod = 0.051 * 0.8 = 0.0408
--     totalsel1 = 0.0408 + 0.2 * 0.49 / (990 - 10) = 0.0409
--     totalsel2 = 0.0408 + 0.49 * 0.2 / (4 - 3) = 0.1388     -> 0.0409
--   b = y: gm2.b {2: 0.4, 1, 3, 30: 0.2}, nd 4; gp.y {0: 0.49, 1: 0.05,
--          2 .. 10: 0.051, 11: 0.001}, nd 12; both lists cover their
--          columns (no other values); matched 1, 2, 3:
--     matchprod = 0.2 * 0.05 + 0.4 * 0.051 + 0.2 * 0.051 = 0.0406
--     nothing else: both totalsels are 0.0406
--   50 * 2000 * 0.0409 * 0.0406 = 166.1
--
SET pg_refjoinsel.both_mcv = off;
CALL trace('SELECT * FROM gm2 m JOIN gp ON gp.x = m.a AND gp.y = m.b');
SELECT chk('SELECT * FROM gm2 m JOIN gp ON gp.x = m.a AND gp.y = m.b', 166) AS group_both_off;
RESET pg_refjoinsel.both_mcv;

--
-- 12. An equivalence class of three columns: neither the read nor the
-- both-MCV rule applies to its pairs (the planner would apply only some of
-- the refined pairs).
-- m20, regn and regn2 (a copy of regn, n_distinct 1050, no MCV list): no
-- MCV list anywhere, so every pair is left to eqjoinsel, 1/1050 each:
--   20 * 7000 / 1050 = 133.3, rounded to 133 rows for the join of two,
--   133 * 7000 / 1050 = 886.7  (the join returns 200000)
-- mm, reg and mmi all have MCV lists: their pairs say so.
--
CREATE TABLE regn2 (k int, v int) WITH (autovacuum_enabled = off);
INSERT INTO regn2 SELECT * FROM regn;
CREATE INDEX regn2_k ON regn2 (k);
ANALYZE regn2;
SELECT pg_clear_attribute_stats('rjs', 'regn2', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'regn2',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 1050::real);
CALL trace('SELECT * FROM m20 m JOIN regn r ON r.k = m.k JOIN regn2 r2 ON r2.k = m.k');
SELECT chk('SELECT * FROM m20 m JOIN regn r ON r.k = m.k JOIN regn2 r2 ON r2.k = m.k', 887) AS ec3;
CALL trace('SELECT * FROM mm m JOIN reg r ON r.k = m.k JOIN mmi m2 ON m2.k = m.k');

--
-- 13. The log lines (pg_refjoinsel.log = applied; client_min_messages =
-- log shows them here, compute_query_id = off makes the queryid 0,
-- log_timing = off leaves out the time).  A read reports "after reading M
-- (pages, rows, values, how many of them P's MCV list holds)", then what
-- the lookups found.  Nothing is all-visible: after the first entry of a
-- found value, min(16, count - 1) entries are checked, all live.
--   m20 / reg:    20 in the list of reg, probed 0; selectivity 100 / 7000
--                 = 0.0142857, standard 1 / 1050
--   msamp / regn: 32 probed, 15 found (15 * 16 checked), tail 20%,
--                 selectivity 46.875 / 7000 = 0.00669643
--   mnone / reg:  selectivity 2.80112e-05, tail 20%; with max_probes =
--                 40, 40 probed, none found: selectivity 0
--   mnull80n:     selectivity 1.40056e-05, tail 20% (of the non-NULL);
--                 standard 0.5 / max(40, 1050)
--   mstrat:       32 probed (4 + 28), 32 found, rows 2 .. 100 (4 * 16 + 28
--                 checked), tail 32%, selectivity 41.2 / 7000 = 0.00588571
--   mc, f <= 5:   rows 10 of 1 page, 5 in the list, 5 probed, selectivity
--                 50 / 7000; standard 1 / max(40, 1050)
--   regs, sep = 2: 20 in the list of regs, selectivity 8.1538 / 2100 =
--                 0.00388278
--   regsn, sep = 2: 30 probed, 20 found, 2 rows each (1 checked each),
--                 selectivity (40 / 30) / 2100 = 0.000634921
--   m20 / regn, count_limit = 50: 20 probed, 20 found, 8 counted, 8 at
--                 the limit (8 * 16 checked), selectivity 39.4074 / 7000
--                 = 0.00562963
--   mh / regh:    1 in the list, 19 probed, selectivity 150 / 5000 = 0.03
--   gmt / gp:     group, mean (5 * 100 + 2 * 2) / 7 = 72, 5 * 16 + 2
--                 checked, selectivity 0.0315, standard 8.41751e-05
--   mm / reg:     column via index reg_k (an MCV probe), 30 probed, 20
--                 found, 20 of them from reg's list (rows 2 .. 100, none
--                 checked), selectivity 34 / 7000 = 0.00485714, standard
--                 0.0049524
--   mm3 / reg:    reg(k) -> mm3(k), 32 probed, 10 found (from mm3's list,
--                 10 rows), tail (F - 10/70) / F = 43%, selectivity
--                 0.00657868, standard 0.0053114
--   mmh / regh:   6 probed, 4 found (all from the list: 2 .. 3000),
--                 selectivity 0.1002, standard 0.100333
--   gm2 / gp:     group (statistics gm2_ab), 3 * 16 + 1 checked,
--                 selectivity 0.0302, standard 0.0409 * 0.0406 = 0.00166054
--
SET compute_query_id = off;
SET client_min_messages = log;
SET pg_refjoinsel.log = applied;
CALL plan('SELECT * FROM m20 m JOIN reg r ON r.k = m.k');
CALL plan('SELECT * FROM msamp m JOIN regn r ON r.k = m.k');
CALL plan('SELECT * FROM mnone m JOIN reg r ON r.k = m.k');
SET pg_refjoinsel.max_probes = 40;
CALL plan('SELECT * FROM mnone m JOIN reg r ON r.k = m.k');
RESET pg_refjoinsel.max_probes;
CALL plan('SELECT * FROM mnull80n m JOIN regn r ON r.k = m.k');
CALL plan('SELECT * FROM mstrat m JOIN regn r ON r.k = m.k');
CALL plan('SELECT * FROM mc m JOIN reg r ON r.k = m.k WHERE m.f <= 5');
CALL plan('SELECT * FROM mmix m JOIN regs r ON r.k = m.k WHERE r.sep = 2');
CALL plan('SELECT * FROM mmix m JOIN regsn r ON r.k = m.k WHERE r.sep = 2');
SET pg_refjoinsel.count_limit = 50;
CALL plan('SELECT * FROM m20 m JOIN regn r ON r.k = m.k');
RESET pg_refjoinsel.count_limit;
CALL plan('SELECT * FROM mh m JOIN regh r ON r.k = m.k');
CALL plan('SELECT * FROM gmt m JOIN gp ON gp.x = m.a AND gp.y = m.b');
CALL plan('SELECT * FROM mm m JOIN reg r ON r.k = m.k');
CALL plan('SELECT * FROM mm3 m JOIN reg r ON r.k = m.k');
CALL plan('SELECT * FROM mmh m JOIN regh r ON r.k = m.k');
CALL plan('SELECT * FROM gm2 m JOIN gp ON gp.x = m.a AND gp.y = m.b');
--
-- verbose: the declined ones with their reasons.
--
SET pg_refjoinsel.log = verbose;
CALL plan('SELECT * FROM m8 m JOIN regn r ON r.k = m.k');
CALL plan('SELECT * FROM mc m JOIN regn r ON r.k = m.k WHERE m.f > 100');
CALL plan('SELECT * FROM mm m JOIN mmc c ON c.k = m.k');
CALL plan('SELECT * FROM mm m JOIN reg r ON r.k = m.k JOIN mmi m2 ON m2.k = m.k');
SET pg_refjoinsel.both_mcv = off;
CALL plan('SELECT * FROM mm m JOIN reg r ON r.k = m.k');
CALL plan('SELECT * FROM gm2 m JOIN gp ON gp.x = m.a AND gp.y = m.b');
RESET pg_refjoinsel.both_mcv;
RESET pg_refjoinsel.log;
RESET client_min_messages;
RESET compute_query_id;
RESET max_parallel_workers_per_gather;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
