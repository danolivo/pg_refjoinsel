--
-- cl_count: counting the rows behind the probed values
-- (pg_refjoinsel.count_limit), and reporting estimates in the server log
-- (pg_refjoinsel.log).
--
-- A probe that finds its value in P's index goes on counting the index
-- entries for it, under every combination of enumerated leading columns,
-- up to count_limit entries; the count is "capped" only if an entry beyond
-- the limit exists.  Entries on all-visible heap pages count as rows; of
-- the others (after the first visible one) a reservoir sample of 16 per
-- value is checked under the planner's snapshot:
--   count = nsure + nunsure * live / sampled
-- so with at most 16 such entries, or when they are all live or all dead,
-- the count is the number of live rows.  All counts of one estimate read
-- at most 8 * count_limit entries; a value cut short by that budget (not
-- by count_limit) is dropped, and it and the values after it are found
-- but not counted.  rjs_compute_selectivity() (pg_refjoinsel.c) then turns
-- F, the share of M's rows with a partner (unchanged by counting), into a
-- selectivity:
--
--   rows      = P's tuples * const_sel (the part of P the lookups see)
--   avgrows   = (1 - nullP) / ndP_c * rows    (P's average per value)
--   found     = sum over counted v of freq(v) * count(v), where the capped
--               ones together bring at least capped_mass * avgrows
--   sum_rows  = sum of the counts, the capped ones at least
--               ncapped * avgrows
--   mean      = (sum_rows + avgrows) / (ncounted + 1)
--   found    += (mass_found - mass_counted) * mean    (found, not counted)
--   sum_rows += (nfound - ncounted) * mean
--               found is scaled by F / mass_found if mass_found > F
--   remrows   = max(max(rows * (1 - nullP) - sum_rows, 0)
--                   / max(ndP_c - nfound, 1), 1)
--   tail      = max(F - mass_found, 0)
--   share     = min(max(mcv_mass - mass_probed, 0) / rest, 1), where
--               mcv_mass is M's MCV mass (minus what M's conditions
--               exclude) and rest = max(avail - mass_probed, 0)
--   J         = found + tail * (share * mean + (1 - share) * remrows)
--               (rows of P per row of M)
--   selec     = J / (F * rows) * F / divisor, where the group path takes
--               F / divisor at most 1
--
-- With count_limit = 0, or when nothing is counted, the old formula holds:
-- selec = (1 - nullP) / ndP_c * F / divisor.  The planner multiplies selec
-- with its rows of M and of P (= rows), so with divisor 1 the join comes
-- out as M's rows * J.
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
DROP ROLE IF EXISTS regress_rjs_count_user;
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
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SET max_parallel_workers_per_gather = 0;
SHOW pg_refjoinsel.count_limit;

--
-- reg (19750 rows): k 1 .. 50 300 rows each ("hot"), 51 .. 1000 5 rows
-- each ("cold"); index on k.  ANALYZE reads every row; then k gets
-- n_distinct 1000 and no MCV list, as a large column would have:
--   avgrows = 19750 / 1000 = 19.75
-- reg is never vacuumed: no page is all-visible, every count rests on the
-- sample of 16 per value, and all of it is live, so the counts are exact.
--
CREATE TABLE reg (k int, v int) WITH (autovacuum_enabled = off);
INSERT INTO reg SELECT k, i FROM generate_series(1, 50) k, generate_series(1, 300) i;
INSERT INTO reg SELECT k, i FROM generate_series(51, 1000) k, generate_series(1, 5) i;
CREATE INDEX reg_k ON reg (k);
ANALYZE reg;
SELECT pg_clear_attribute_stats('rjs', 'reg', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'reg',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 1000::real);
SELECT reltuples FROM pg_class WHERE oid = 'reg'::regclass;
SELECT attname, n_distinct, most_common_vals FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename = 'reg' AND attname = 'k';

--
-- The tables of keys M:
--   m_hot   (temp, 60 rows):  k 1 .. 20 three times, freq 0.05 each
--   m_cold  (temp, 60 rows):  k 501 .. 520 three times
--   m_none  (temp, 60 rows):  k 5001 .. 5020 three times, not in reg
--   m_miss  (temp, 80 rows):  k 1 .. 5 and 5001 .. 5015 four times each
--   m_mix   (plain, 120 rows): k 1 .. 10 four times (1/30 each),
--                              501 .. 540 twice (1/60 each)
--   m_part  (temp, 500 rows): k 1 .. 10 ten times (0.02 each),
--                              601 .. 1000 once each
-- In the first five every value appears more than once and there are
-- fewer than 100, so ANALYZE lists them all in the MCV list (values of
-- equal frequency in value order).  m_part's list has only 1 .. 10, mass
-- 0.2; nd = 410.
--
CREATE TEMP TABLE m_hot (k int);
INSERT INTO m_hot SELECT k FROM generate_series(1, 20) k, generate_series(1, 3);
CREATE TEMP TABLE m_cold (k int);
INSERT INTO m_cold SELECT k FROM generate_series(501, 520) k, generate_series(1, 3);
CREATE TEMP TABLE m_none (k int);
INSERT INTO m_none SELECT k FROM generate_series(5001, 5020) k, generate_series(1, 3);
CREATE TEMP TABLE m_miss (k int);
INSERT INTO m_miss SELECT k FROM generate_series(1, 5) k, generate_series(1, 4);
INSERT INTO m_miss SELECT k FROM generate_series(5001, 5015) k, generate_series(1, 4);
CREATE TABLE m_mix (k int) WITH (autovacuum_enabled = off);
INSERT INTO m_mix SELECT k FROM generate_series(1, 10) k, generate_series(1, 4);
INSERT INTO m_mix SELECT k FROM generate_series(501, 540) k, generate_series(1, 2);
CREATE TEMP TABLE m_part (k int);
INSERT INTO m_part SELECT k FROM generate_series(1, 10) k, generate_series(1, 10);
INSERT INTO m_part SELECT generate_series(601, 1000);
ANALYZE m_hot, m_cold, m_none, m_miss, m_mix, m_part;
SELECT tablename, n_distinct, array_length(most_common_vals::text::int[], 1) AS nmcv,
       (SELECT array_agg(DISTINCT f ORDER BY f DESC)
          FROM unnest(most_common_freqs) f) AS freqs
  FROM pg_stats
 WHERE tablename IN ('m_hot', 'm_cold', 'm_none', 'm_miss', 'm_mix', 'm_part')
   AND attname = 'k'
 ORDER BY 1;

--
-- All keys hot.  The 20 values of m_hot are probed and found, 300 rows
-- each (6000 entries, within the budget of 8000).  Nothing is left
-- unprobed: F = mass_found = 1, tail = 0.
--   J = 1 * 300, 60 * 300 = 18000, exact
--
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 18000) AS hot,
       chk('SELECT * FROM reg r JOIN m_hot m ON m.k = r.k', 18000) AS swapped,
       (SELECT count(*) FROM m_hot m JOIN reg r ON r.k = m.k) AS actual;
--
-- All keys cold: 5 rows each.  J = 5, 60 * 5 = 300, exact.
--
SELECT chk('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k', 300) AS cold,
       (SELECT count(*) FROM m_cold m JOIN reg r ON r.k = m.k) AS actual;
--
-- count_limit = 0: existence only, every partner brings the average
--   60 * 19750 / 1000 * F = 1185 for both
--
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 1185) AS hot_uncounted,
       chk('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k', 1185) AS cold_uncounted;

--
-- A small limit, and the budget of 8 * count_limit entries.
-- count_limit = 100 (budget 800), above the average 19.75.  The hot
-- values 1 .. 8 are capped at 100 and use up the budget; 9 .. 20 are found
-- but not counted.
--   found    = 8 * 0.05 * 100 = 40 (more than 0.4 * 19.75)
--   sum_rows = 800, mean = (800 + 19.75) / 9 = 91.0833
--   found   += 0.6 * 91.0833 = 54.65,  J = 94.65 (tail 0)
--   60 * 94.65 = 5679
-- The cold values (5 < 100, 100 entries in all) are counted in full: 300.
--
SET pg_refjoinsel.count_limit = 100;
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 5679) AS hot_limit100,
       chk('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k', 300) AS cold_limit100;
--
-- count_limit = 10 (budget 80), below the average.
-- Hot: 8 values capped at 10, raised to the average together:
--   found = max(0.4 * 10, 0.4 * 19.75) = 7.9, sum_rows = max(80, 158)
--   mean = (158 + 19.75) / 9 = 19.75, found += 0.6 * 19.75: J = 19.75
--   60 * 19.75 = 1185, as without counting
-- Cold: 16 values of 5 entries use up the budget, 17 .. 20 not counted:
--   found = 16 * 0.05 * 5 = 4, mean = (80 + 19.75) / 17 = 5.8676
--   J = 4 + 0.2 * 5.8676 = 5.1735, 60 * J = 310.4
--
SET pg_refjoinsel.count_limit = 10;
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 1185) AS hot_limit10,
       chk('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k', 310) AS cold_limit10;
--
-- A count equal to the limit is not capped: count_limit = 5 on the cold
-- values of 5 rows.  Budget 40: 8 values counted with 5, then none left:
--   found = 0.4 * 5 = 2, mean = (40 + 19.75) / 9 = 6.6389
--   J = 2 + 0.6 * 6.6389 = 5.9833, 60 * J = 359
-- count_limit = 6, budget 48: 9 values take 45 entries; the 10th may read
-- only 3, meets a 4th and is dropped (cut by the budget, not by the
-- limit), and so are the ones after it:
--   found = 0.45 * 5 = 2.25, mean = (45 + 19.75) / 10 = 6.475
--   J = 2.25 + 0.55 * 6.475 = 5.81125, 60 * J = 348.7
--
SET pg_refjoinsel.count_limit = 5;
SELECT chk('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k', 359) AS cold_limit5;
SET pg_refjoinsel.count_limit = 6;
SELECT chk('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k', 349) AS cold_limit6;
--
-- count_limit = 1 (budget 8): 8 values capped at 1, raised to 19.75; the
-- mean is 19.75 and so is J: the old formula again, 1185 for both.
--
SET pg_refjoinsel.count_limit = 1;
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 1185) AS hot_limit1,
       chk('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k', 1185) AS cold_limit1;
RESET pg_refjoinsel.count_limit;

--
-- Nothing found: no counts, the old formula with the floor of F.
--   20 probed, 0 found; ndM_rest = max(20 - 20, 1) = 1,
--   ndP_rest = 1000, match = 1
--   F = max(0, min(0.05, 0.1) * 1) = 0.05
--   60 * 19750 / 1000 * 0.05 = 59.25  (the join is empty)
--
SELECT chk('SELECT * FROM m_none m JOIN reg r ON r.k = m.k', 59) AS none_found;

--
-- Values not found count nothing.  m_miss: 20 values of 0.05, all probed;
-- 1 .. 5 are found (300 rows each), 5001 .. 5015 are not.
--   mass_found = 0.25, rest = 0, F = 0.25
--   J = 0.25 * 300 = 75, 80 * 75 = 6000, exact
-- (count_limit = 0: 80 * 19750 / 1000 * 0.25 = 395)
--
SELECT chk('SELECT * FROM m_miss m JOIN reg r ON r.k = m.k', 6000) AS miss,
       (SELECT count(*) FROM m_miss m JOIN reg r ON r.k = m.k) AS actual;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m_miss m JOIN reg r ON r.k = m.k', 395) AS miss_uncounted;
RESET pg_refjoinsel.count_limit;

--
-- The MCV values that were not probed (max_probes) take the mean of the
-- counted ones, pulled towards P's average by one value.  m_hot's list is
-- all of it (mcv_mass 1), so share = 1.
-- max_probes = 1: mass_found 0.05, rest 0.95, ndM_rest 19 <= ndP_rest
--   999: F = 1.  mean = (300 + 19.75) / 2 = 159.875
--   J = 0.05 * 300 + 0.95 * 159.875 = 166.88, 60 * J = 10012.9
-- max_probes = 9: mean = (2700 + 19.75) / 10 = 271.975
--   J = 0.45 * 300 + 0.55 * 271.975 = 284.586, 60 * J = 17075.2
-- max_probes = 10: mean = (3000 + 19.75) / 11 = 274.5227
--   J = 0.5 * 300 + 0.5 * 274.5227 = 287.261, 60 * J = 17235.7
-- (no jump at 10 found values any more)
--
SET pg_refjoinsel.max_probes = 1;
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 10013) AS found1;
SET pg_refjoinsel.max_probes = 9;
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 17075) AS found9;
SET pg_refjoinsel.max_probes = 10;
SELECT chk('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k', 17236) AS found10;
--
-- Also when values are probed but missing: m_miss with max_probes = 10
-- probes 1 .. 5 (found) and 5001 .. 5005 (not).
--   mass_probed 0.5, mass_found 0.25, rest 0.5, ndM_rest 10, ndP_rest 995
--   match = 1, F = 0.25 + 0.5 = 0.75, share = (1 - 0.5) / 0.5 = 1
--   mean = (1500 + 19.75) / 6 = 253.2917
--   J = 0.25 * 300 + 0.5 * 253.2917 = 201.646, 80 * J = 16131.7
-- (containment takes every unprobed value for found; the join returns
-- 6000)
--
SELECT chk('SELECT * FROM m_miss m JOIN reg r ON r.k = m.k', 16132) AS miss_found5;
RESET pg_refjoinsel.max_probes;

--
-- Hot and cold keys mixed, M a plain table.  m_mix: the MCV list has the
-- 10 hot values (1/30) first, then the 40 cold ones (1/60).  32 are
-- probed: 1 .. 10 (300 rows) and 501 .. 522 (5 rows), all found and
-- counted (3110 entries).
--   mass_found = 10/30 + 22/60 = 0.7, rest = 0.3 (18 MCV values), F = 1,
--   share = 1
--   found = 10/30 * 300 + 22/60 * 5 = 101.8333
--   mean  = (10 * 300 + 22 * 5 + 19.75) / 33 = 94.8409
--   J = 101.8333 + 0.3 * 94.8409 = 130.2856, 120 * J = 15634.3
-- (the join returns 12400; count_limit = 0: 120 * 19.75 = 2370)
--
SELECT chk('SELECT * FROM m_mix m JOIN reg r ON r.k = m.k', 15634) AS mix,
       (SELECT count(*) FROM m_mix m JOIN reg r ON r.k = m.k) AS actual;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m_mix m JOIN reg r ON r.k = m.k', 2370) AS mix_uncounted;
RESET pg_refjoinsel.count_limit;
--
-- With 50 probes every value is probed and counted (3200 entries):
--   J = 40/120 * 300 + 80/120 * 5 = 103.3333, 120 * J = 12400, exact
--
SET pg_refjoinsel.max_probes = 50;
SELECT chk('SELECT * FROM m_mix m JOIN reg r ON r.k = m.k', 12400) AS mix_all_probed;
RESET pg_refjoinsel.max_probes;
--
-- The budget with the tail: count_limit = 100.  Hot 1 .. 8 are capped at
-- 100 and use up the budget of 800; 9, 10 and the 22 cold ones probed are
-- found, not counted.
--   found = 8/30 * 100 = 26.6667 (more than 8/30 * 19.75)
--   mean  = (800 + 19.75) / 9 = 91.0833
--   found += (0.7 - 8/30) * 91.0833 = 39.4694  ->  66.1361
--   J = 66.1361 + 0.3 * 91.0833 = 93.4611, 120 * J = 11215.3
--
SET pg_refjoinsel.count_limit = 100;
SELECT chk('SELECT * FROM m_mix m JOIN reg r ON r.k = m.k', 11215) AS mix_budget;
RESET pg_refjoinsel.count_limit;
--
-- A condition of M on the join column: m_mix with k <= 10.  The MCV
-- values 1 .. 10 pass, same_sel = 10/30 is the divisor and the planner
-- takes m_mix for 120 / 3 = 40 rows.  avail = min(1/3, 1 - 2/3) = 1/3;
-- the 10 values are probed and found, F = 1/3, tail 0:
--   selec = (1/3 * 300) / (1/3 * 19750) * (1/3) / (1/3) = 300 / 19750
--   40 * 19750 * selec = 12000, exact
--
SELECT est('SELECT * FROM m_mix WHERE k <= 10') AS m_rows,
       chk('SELECT * FROM m_mix m JOIN reg r ON r.k = m.k WHERE m.k <= 10', 12000) AS mix_filtered,
       (SELECT count(*) FROM m_mix m JOIN reg r ON r.k = m.k WHERE m.k <= 10) AS actual;

--
-- The tail split between M's MCV values and the values outside its list.
-- m_part: the list (1 .. 10, 0.02 each, mcv_mass 0.2) is probed whole and
-- found, 300 rows each.  The other 0.8 of m_part is 400 values outside
-- the list: they get what reg has left once the found values are out.
--   mass_found = mass_probed = 0.2, rest = 0.8, ndM_rest = 400 <=
--   ndP_rest = 990: F = 1, share = (0.2 - 0.2) / 0.8 = 0
--   remrows = (19750 - 3000) / (1000 - 10) = 16.9192
--   J = 0.2 * 300 + 0.8 * 16.9192 = 73.5354, 500 * J = 36767.7
-- (the join returns 32000: the values outside are cold, 5 rows;
--  count_limit = 0: 500 * 19.75 = 9875)
--
SELECT chk('SELECT * FROM m_part m JOIN reg r ON r.k = m.k', 36768) AS part,
       (SELECT count(*) FROM m_part m JOIN reg r ON r.k = m.k) AS actual;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m_part m JOIN reg r ON r.k = m.k', 9875) AS part_uncounted;
RESET pg_refjoinsel.count_limit;
--
-- max_probes = 4: 4 of the 10 listed values probed (0.08).  rest = 0.92,
-- of which 0.12 is the 6 listed values not probed:
--   share = (0.2 - 0.08) / 0.92 = 0.1304
--   mean = (1200 + 19.75) / 5 = 243.95
--   remrows = (19750 - 1200) / (1000 - 4) = 18.6245
--   J = 0.08 * 300 + 0.12 * 243.95 + 0.8 * 18.6245 = 68.1736
--   500 * J = 34086.8
--
SET pg_refjoinsel.max_probes = 4;
SELECT chk('SELECT * FROM m_part m JOIN reg r ON r.k = m.k', 34087) AS part_probes4;
RESET pg_refjoinsel.max_probes;

--
-- A leading index column bound by a constant.  reg2 (8000 rows), index on
-- (sep, k):
--   sep = 1: k 1 .. 20 100 rows each, 21 .. 1020 2 rows each (4000 rows)
--   sep = 2: k 1 .. 1000 4 rows each (4000 rows)
-- sep has the MCV list {1, 2}, 0.5 each: const_sel = 0.5, rows = 4000.
-- k gets n_distinct 1020 and no MCV list.  The lookups see only the part
-- of reg2 the constant selects, and count there.
--   sep = 1: J = 100, 60 * 4000 * 100 / 4000 = 6000, exact
--   sep = 2: J = 4, 240, exact
-- (count_limit = 0: ndP_c = 1020 * (1 - 0.5 ^ (8000 / 1020)) = 1015.56,
--  rounded to 1016; 60 * 4000 / 1016 = 236.2 for both)
--
CREATE TABLE reg2 (sep int, k int) WITH (autovacuum_enabled = off);
INSERT INTO reg2 SELECT 1, k FROM generate_series(1, 20) k, generate_series(1, 100);
INSERT INTO reg2 SELECT 1, k FROM generate_series(21, 1020) k, generate_series(1, 2);
INSERT INTO reg2 SELECT 2, k FROM generate_series(1, 1000) k, generate_series(1, 4);
CREATE INDEX reg2_sk ON reg2 (sep, k);
ANALYZE reg2;
SELECT pg_clear_attribute_stats('rjs', 'reg2', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'reg2',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 1020::real);
SELECT attname, n_distinct, most_common_vals, most_common_freqs FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename = 'reg2' ORDER BY 1;
SELECT chk('SELECT * FROM m_hot m JOIN reg2 r ON r.k = m.k WHERE r.sep = 1', 6000) AS sep1,
       chk('SELECT * FROM m_hot m JOIN reg2 r ON r.k = m.k WHERE r.sep = 2', 240) AS sep2,
       (SELECT count(*) FROM m_hot m JOIN reg2 r ON r.k = m.k WHERE r.sep = 1) AS actual1,
       (SELECT count(*) FROM m_hot m JOIN reg2 r ON r.k = m.k WHERE r.sep = 2) AS actual2;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m_hot m JOIN reg2 r ON r.k = m.k WHERE r.sep = 1', 236) AS sep1_uncounted,
       chk('SELECT * FROM m_hot m JOIN reg2 r ON r.k = m.k WHERE r.sep = 2', 236) AS sep2_uncounted;
--
-- count_limit = 50 (budget 400) in the part sep = 1: 8 values capped at
-- 50, the other 12 found and not counted.  The average of the part,
-- 4000 / 1016 = 3.937, is lower:
--   found = 0.4 * 50 = 20, mean = (400 + 3.937) / 9 = 44.8819
--   J = 20 + 0.6 * 44.8819 = 46.9291, 60 * J = 2815.7
--
SET pg_refjoinsel.count_limit = 50;
SELECT chk('SELECT * FROM m_hot m JOIN reg2 r ON r.k = m.k WHERE r.sep = 1', 2816) AS sep1_limit50;
RESET pg_refjoinsel.count_limit;

--
-- An enumerated leading column.  reg3 (2990 rows), index on (t, k):
--   t = 1: k 1 .. 10 50 rows each, 11 .. 500 2 rows each (1480 rows)
--   t = 2: k 501 .. 510 50 rows each, 511 .. 1000 2 rows each, and
--          k = 3 30 rows (1510 rows)
-- k gets n_distinct 1000 and no MCV list; t has the MCV list {1, 2}.
-- m3 (temp, 40 rows): (1, 1 .. 10) and (2, 501 .. 510), twice each; t has
-- the MCV list {1, 2}, which lists all of it, so the probes of m3.k run
-- under t = 1 and t = 2 (ncombos 2 <= max_prefix_values).  The clause on t
-- has MCV lists on both sides and goes to eqjoinsel; its selectivity is
-- the divisor of ours, so the join is 40 * J.
-- A probe counts the entries under every combination: k = 3 has 50 + 30.
--   all 20 found, F = 1, tail 0
--   J = (19 * 50 + 80) / 20 = 51.5, 40 * 51.5 = 2060
-- (the join returns 2000: (1, 3) does not meet the rows (2, 3);
--  count_limit = 0: 40 / 1000 * 2990 = 119.6)
--
CREATE TABLE reg3 (t int, k int) WITH (autovacuum_enabled = off);
INSERT INTO reg3 SELECT 1, k FROM generate_series(1, 10) k, generate_series(1, 50);
INSERT INTO reg3 SELECT 1, k FROM generate_series(11, 500) k, generate_series(1, 2);
INSERT INTO reg3 SELECT 2, k FROM generate_series(501, 510) k, generate_series(1, 50);
INSERT INTO reg3 SELECT 2, k FROM generate_series(511, 1000) k, generate_series(1, 2);
INSERT INTO reg3 SELECT 2, 3 FROM generate_series(1, 30);
CREATE INDEX reg3_tk ON reg3 (t, k);
ANALYZE reg3;
SELECT pg_clear_attribute_stats('rjs', 'reg3', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'reg3',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 1000::real);
CREATE TEMP TABLE m3 (t int, k int);
INSERT INTO m3 SELECT 1, k FROM generate_series(1, 10) k, generate_series(1, 2);
INSERT INTO m3 SELECT 2, k FROM generate_series(501, 510) k, generate_series(1, 2);
ANALYZE m3;
SELECT tablename, attname, n_distinct, most_common_vals FROM pg_stats
 WHERE tablename IN ('reg3', 'm3') AND attname = 't' ORDER BY 1;
SELECT chk('SELECT * FROM m3 m JOIN reg3 r ON r.t = m.t AND r.k = m.k', 2060) AS enumerated,
       (SELECT count(*) FROM m3 m JOIN reg3 r ON r.t = m.t AND r.k = m.k) AS actual;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM m3 m JOIN reg3 r ON r.t = m.t AND r.k = m.k', 120) AS enumerated_uncounted;
RESET pg_refjoinsel.count_limit;
--
-- count_limit = 60 (budget 480), values in the order 1 .. 10, 501 .. 510:
-- 1 and 2 take 50 each; 3 goes on into the second combination and is
-- capped at 60 there; 4 .. 9 take 50 each, which leaves 20 for 10: it is
-- cut short by the budget and dropped, as are 501 .. 510.
--   ncounted 9, sum 8 * 50 + 60 = 460, average 2990 / 1000 = 2.99
--   found = 0.4 * 50 + 0.05 * 60 = 23, mean = (460 + 2.99) / 10 = 46.299
--   J = 23 + 0.55 * 46.299 = 48.4645, 40 * J = 1938.6
--
SET pg_refjoinsel.count_limit = 60;
SELECT chk('SELECT * FROM m3 m JOIN reg3 r ON r.t = m.t AND r.k = m.k', 1939) AS enumerated_limit60;
RESET pg_refjoinsel.count_limit;

--
-- The multi-column path.  gp (1980 rows), index on (x, y):
--   (i, i) for i = 1 .. 10 100 rows each, 11 .. 500 2 rows each
-- ndistinct statistics on (x, y): 500; x and y get n_distinct 500 and no
-- MCV list (a per-column MCV list on every column would count as skew):
--   avgrows = 1980 / 500 = 3.96
-- gm (200 rows), statistics (mcv, ndistinct) on (a, b, c):
--   (i, i, 1) for i = 1 .. 5 20 rows each (0.1)
--   (i, i, 2) for i = 601 .. 605 8 rows each (0.04), not in gp
--   (i, i, 2) for i = 401 .. 410 6 rows each (0.03)
-- 20 items; nd(a, b) = 20 from the ndistinct statistics.
--
CREATE TABLE gp (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO gp SELECT i, i FROM generate_series(1, 10) i, generate_series(1, 100);
INSERT INTO gp SELECT i, i FROM generate_series(11, 500) i, generate_series(1, 2);
CREATE INDEX gp_xy ON gp (x, y);
CREATE STATISTICS gp_nd (ndistinct) ON x, y FROM gp;
ANALYZE gp;
SELECT pg_clear_attribute_stats('rjs', 'gp', 'x', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'gp',
           'attname', 'x', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 500::real);
SELECT pg_clear_attribute_stats('rjs', 'gp', 'y', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'gp',
           'attname', 'y', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 500::real);
CREATE TABLE gm (a int, b int, c int) WITH (autovacuum_enabled = off);
INSERT INTO gm SELECT i, i, 1 FROM generate_series(1, 5) i, generate_series(1, 20);
INSERT INTO gm SELECT i, i, 2 FROM generate_series(601, 605) i, generate_series(1, 8);
INSERT INTO gm SELECT i, i, 2 FROM generate_series(401, 410) i, generate_series(1, 6);
CREATE STATISTICS gm_s (mcv, ndistinct) ON a, b, c FROM gm;
ANALYZE gm;
SELECT statistics_name, n_distinct, array_length(most_common_freqs, 1) AS nitems
  FROM pg_stats_ext WHERE statistics_schemaname = 'rjs' ORDER BY 1;
--
-- All 20 items probed: 1 .. 5 found with 100 rows, 601 .. 605 not found,
-- 401 .. 410 found with 2 rows.  mass_found = 0.5 + 0.3 = 0.8, rest 0,
-- F = 0.8, tail 0.
--   found = 0.5 * 100 + 0.3 * 2 = 50.6
--   J = 50.6, 200 * 50.6 = 10120, exact
-- (count_limit = 0: 200 * 1980 / 500 * 0.8 = 633.6)
--
SELECT chk('SELECT * FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y', 10120) AS group_counted,
       chk('SELECT * FROM gp JOIN gm ON gp.y = gm.b AND gp.x = gm.a', 10120) AS swapped,
       (SELECT count(*) FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y) AS actual;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y', 634) AS group_uncounted;
RESET pg_refjoinsel.count_limit;
--
-- max_probes = 3: three items of 0.1 found with 100 rows.  The list is
-- all of gm (mcv_mass 1), so the 17 items not probed take the mean:
--   mass_found = mass_probed = 0.3, rest = 0.7, ndM_rest 17,
--   ndP_rest = 497: F = 1, share = 1
--   mean = (300 + 3.96) / 4 = 75.99
--   J = 0.3 * 100 + 0.7 * 75.99 = 83.193, 200 * J = 16638.6
--
SET pg_refjoinsel.max_probes = 3;
SELECT chk('SELECT * FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y', 16639) AS group_found3;
RESET pg_refjoinsel.max_probes;
--
-- The F / divisor cap.  c gets a hand-made MCV list that says c = 1 is in
-- 0.2 of the rows (it is in 0.5): same_sel = 0.2, the planner takes gm
-- for 200 * 0.2 = 40 rows under "c = 1", and divides by 0.2.  The test on
-- c (not a group column) passes the 5 items of c = 1, mass_passing 0.5:
--   avail = max(min(0.2, 1 - 0.5), 0.5) = 0.5
--   ndM_eff = 20 * (1 - 0.8 ^ (200 / 20)) = 17.85, rounded to 18
--   5 probed and found (100 rows each): mass_found 0.5, rest 0, F = 0.5
--   J = 0.5 * 100 = 50, selec = 50 / (0.5 * 1980) * min(0.5 / 0.2, 1)
--   40 * 1980 * selec = 4000
-- Without the cap it would be 10000.  The planner's 40 rows of gm each
-- find J / F = 100 rows (the join returns 10000).
-- (count_limit = 0: 40 * 1980 / 500 * 1 = 158.4)
--
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'gm',
           'attname', 'c', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 2::real,
           'most_common_vals', '{2,1}'::text,
           'most_common_freqs', '{0.8,0.2}'::real[]);
SELECT est('SELECT * FROM gm WHERE c = 1') AS gm_rows;
SELECT chk('SELECT * FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y WHERE gm.c = 1', 4000) AS group_capped,
       (SELECT count(*) FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y WHERE gm.c = 1) AS actual;
SET pg_refjoinsel.count_limit = 0;
SELECT chk('SELECT * FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y WHERE gm.c = 1', 158) AS group_capped_uncounted;
RESET pg_refjoinsel.count_limit;

--
-- Dead rows.  dp (423 rows): k = 1 100 rows, k 2 .. 20 17 rows each
-- (j = id - 100 - (k - 2) * 17 = 1 .. 17), inserted in id order, so the
-- index entries of a value follow the heap order; k gets
-- n_distinct 20 and no MCV list.  At 226 rows per page, page 0 holds k 1
-- .. 8 and the first 7 rows of k 9, page 1 the rest.
-- VACUUM FREEZE makes both pages all-visible: every entry is a sure row.
--   J = (100 + 19 * 17) * 0.05 = 21.15, 60 * 21.15 = 1269, exact
--
CREATE TABLE dp (id int, k int) WITH (autovacuum_enabled = off);
INSERT INTO dp SELECT j, 1 FROM generate_series(1, 100) j;
INSERT INTO dp SELECT g, 2 + (g - 101) / 17 FROM generate_series(101, 423) g;
CREATE INDEX dp_k ON dp (k);
VACUUM (FREEZE, ANALYZE) dp;
SELECT pg_clear_attribute_stats('rjs', 'dp', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'dp',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 20::real);
SELECT (ctid::text::point)[0] AS page, min(k), max(k), count(*)
  FROM dp GROUP BY 1 ORDER BY 1;
SELECT relpages, relallvisible FROM pg_class WHERE oid = 'dp'::regclass;
SELECT chk('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k', 1269) AS frozen;
--
-- Delete on page 0 only, which is then no longer all-visible:
--   k = 1:     all but the first row (99 rows)
--   k 2 .. 6:  the rows with an even j (8 of 17)
--   k 7, 8:    the first row
-- A probe meets the first visible row (k 7, 8: the dead first entry is
-- skipped), then samples the entries on page 0 (all of them up to 16):
--   k = 1:     1 + 99 * 0 / 16 = 1        (16 sampled, all dead)
--   k 2 .. 6:  1 + 16 * 8 / 16 = 9        (16 sampled, 8 live)
--   k 7, 8:    1 + 15 * 15 / 15 = 16      (all 15 sampled, live)
--   k = 9:     1 + 6 (page 0, sampled) + 10 (page 1, sure) = 17
--   k 10 .. 20: 17 sure
-- Every count is the number of live rows:
--   J = (1 + 5 * 9 + 2 * 16 + 17 + 11 * 17) * 0.05 = 282 * 0.05 = 14.1
--   P is still taken for 423 rows: 60 * 423 * 14.1 / 423 = 846, exact
--
DELETE FROM dp WHERE (k = 1 AND id > 1)
                  OR (k BETWEEN 2 AND 6 AND (id - 100 - (k - 2) * 17) % 2 = 0)
                  OR (k IN (7, 8) AND id - 100 - (k - 2) * 17 = 1);
SELECT chk('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k', 846) AS deleted;
--
-- The log line: mean 282 / 20 = 14.1 (1 .. 17); checked
-- 16 + 5 * 16 + 2 * 15 + 6 = 132 entries, live 0 + 5 * 8 + 2 * 15 + 6 = 76;
-- selectivity 14.1 / 423 = 0.0333333, standard 1 / max(20, 20) = 0.05
--
SET compute_query_id = off;
SET client_min_messages = log;
SET pg_refjoinsel.log = applied;
CALL plan('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k');
RESET pg_refjoinsel.log;
RESET client_min_messages;
RESET compute_query_id;
SELECT count(*) AS actual FROM m_hot m JOIN dp ON dp.k = m.k;
-- the same again: the dead first entries are now marked dead in the index
SELECT chk('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k', 846) AS deleted_again;
--
-- An uncommitted delete: the sample is checked under the planner's
-- snapshot, which sees its own transaction.  Delete the rows of k = 20
-- but the first (16 more rows, page 1 loses all-visible):
--   k = 20: 1 + 16 * 0 / 16 = 1, J = (282 - 16) * 0.05 = 13.3
--   60 * 13.3 = 798
-- After the rollback page 1 stays not all-visible, but its rows are all
-- live: 846 again.
--
BEGIN;
DELETE FROM dp WHERE k = 20 AND id > 100 + 18 * 17 + 1;
SELECT chk('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k', 798) AS uncommitted_delete;
ROLLBACK;
SELECT chk('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k', 846) AS rolled_back;
--
-- More than 16 entries of mixed state: the sample decides, and the count
-- is about the live rows, not exactly.  dp2 (119 rows, one page): k = 1
-- 100 rows, k 2 .. 20 one row each; after VACUUM FREEZE the rows of k = 1
-- with an even j (50) are deleted.  k = 1: the first row is found, the
-- other 99 entries (49 live) are sampled, 16 of them; the log line says
-- how many of those are live, L, and
--   count = 1 + 99 * L / 16, J = 0.05 * (count + 19), the join 3 * (count
--   + 19); the join returns 3 * (50 + 19) = 207
-- The seed is fixed per value, so L is the same in every run: L = 8
-- (16 * 49 / 99 = 7.9 expected), count = 1 + 99 * 8 / 16 = 50.5,
-- 3 * 69.5 = 208.5; the log shows the range 1 .. 50 and the selectivity
-- 0.05 * 69.5 / 119 = 0.0292017.  (The sample is drawn after the scan,
-- from all 99 entries, by a partial shuffle.)
--
CREATE TABLE dp2 (id int, k int) WITH (autovacuum_enabled = off);
INSERT INTO dp2 SELECT j, 1 FROM generate_series(1, 100) j;
INSERT INTO dp2 SELECT 100 + k - 1, k FROM generate_series(2, 20) k;
CREATE INDEX dp2_k ON dp2 (k);
VACUUM (FREEZE, ANALYZE) dp2;
SELECT pg_clear_attribute_stats('rjs', 'dp2', 'k', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'dp2',
           'attname', 'k', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 4::integer,
           'n_distinct', 20::real);
DELETE FROM dp2 WHERE k = 1 AND id % 2 = 0;
SET compute_query_id = off;
SET client_min_messages = log;
SET pg_refjoinsel.log = applied;
CALL plan('SELECT * FROM m_hot m JOIN dp2 ON dp2.k = m.k');
RESET pg_refjoinsel.log;
RESET client_min_messages;
RESET compute_query_id;
SELECT chk('SELECT * FROM m_hot m JOIN dp2 ON dp2.k = m.k', 208) AS sampled,
       (SELECT count(*) FROM m_hot m JOIN dp2 ON dp2.k = m.k) AS actual;

--
-- VACUUM removes the dead entries and sets reltuples to 282:
--   J = 14.1, 60 * 282 * 14.1 / 282 = 846, exact
--
VACUUM dp;
SELECT reltuples FROM pg_class WHERE oid = 'dp'::regclass;
SELECT chk('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k', 846) AS after_vacuum;

--
-- pg_refjoinsel.log reports each estimate in the server log, once per
-- planning.  client_min_messages = log shows the lines here, and with
-- compute_query_id = off the queryid is 0.  "rows per found value" is
-- the plain mean of the counts, with their range; "tail" the share of F
-- that rests on values not looked up.
--
SHOW pg_refjoinsel.log;
SET compute_query_id = off;
SET client_min_messages = log;
-- off: nothing
CALL plan('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k');
SET pg_refjoinsel.log = applied;
--
-- The per-column path through an index.  reg has no all-visible page: of
-- the 299 entries after the first, 16 are checked per value, 320 in all.
--   selectivity = 300 / 19750 = 0.0151899
--   standard (eqjoinsel without an MCV list on reg) = 1 / max(20, 1000)
--
CALL plan('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k');
-- the sides are named M -> P whatever their order in the query
CALL plan('SELECT * FROM reg r JOIN m_hot m ON m.k = r.k');
--
-- The budget: count_limit = 100, 8 counted, all at the limit, 8 * 16
-- checked; selectivity 94.65 / 19750 = 0.00479241.
-- A count equal to the limit: count_limit = 5 on m_cold, 8 counted with 5
-- (4 checked each), none at the limit; selectivity 5.98333 / 19750.
-- count_limit = 0: no counts, 1 / 1000.
--
SET pg_refjoinsel.count_limit = 100;
CALL plan('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k');
SET pg_refjoinsel.count_limit = 5;
CALL plan('SELECT * FROM m_cold m JOIN reg r ON r.k = m.k');
SET pg_refjoinsel.count_limit = 0;
CALL plan('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k');
RESET pg_refjoinsel.count_limit;
--
-- Nothing found: no counts, F is all tail.  selectivity 0.05 / 1000
--
CALL plan('SELECT * FROM m_none m JOIN reg r ON r.k = m.k');
--
-- The split tail: m_part, tail 80%, selectivity 73.5354 / 19750
--
CALL plan('SELECT * FROM m_part m JOIN reg r ON r.k = m.k');
--
-- The enumerated leading column: the clause on t is declined (not shown
-- with 'applied'), the clause on k is ours:
--   mean count (19 * 50 + 80) / 20 = 51.5, 50 .. 80
--   selectivity = 51.5 / 2990 / 0.5 = 0.0344482
--   standard 1 / 1000
--
CALL plan('SELECT * FROM m3 m JOIN reg3 r ON r.t = m.t AND r.k = m.k');
--
-- The multi-column path: 20 probed, 15 found, mean count
-- (5 * 100 + 10 * 2) / 15 = 34.67; 5 * 16 + 10 * 1 entries checked
--   selectivity = 50.6 / 1980 = 0.0255556
--   standard = 1 / max(20, 500) per clause, 0.002 * 0.002
--
CALL plan('SELECT * FROM gm JOIN gp ON gm.a = gp.x AND gm.b = gp.y');
--
-- dp after its VACUUM: every page is all-visible, nothing is checked;
-- mean 14.1 (1 .. 17), selectivity 14.1 / 282 = 0.05
--
CALL plan('SELECT * FROM m_hot m JOIN dp ON dp.k = m.k');
--
-- A small P read instead of probed: small (temp, 10 rows, k 1 .. 10 once
-- each, no index, no MCV list).  The pass collects P's 10 values, all of
-- them are looked up among m_hot's MCV values and found; the pass counts
-- the rows itself:
--   selectivity = 10 * 0.05 / 10 = 0.05, the join 60 * 10 * 0.05 = 30
--   standard = 1 / max(20, 10) = 0.05
--
CREATE TEMP TABLE small (k int);
INSERT INTO small SELECT generate_series(1, 10);
ANALYZE small;
SET pg_refjoinsel.scan_max_pages = 4;
CALL plan('SELECT * FROM m_hot m JOIN small s ON s.k = m.k');
SELECT chk('SELECT * FROM m_hot m JOIN small s ON s.k = m.k', 30) AS scanned;
RESET pg_refjoinsel.scan_max_pages;
--
-- 'verbose' adds the clauses declined, with the reason.
--   m3 / reg3: the clause on t has MCV lists on both sides
--   reg2 without a condition on sep: no usable index (sep is not bound)
--   m_hot / m_cold: MCV lists on both sides
--   reg / reg2: no MCV list on either side
--
SET pg_refjoinsel.log = 'all';
SET pg_refjoinsel.log = verbose;
CALL plan('SELECT * FROM m3 m JOIN reg3 r ON r.t = m.t AND r.k = m.k');
CALL plan('SELECT * FROM m_hot m JOIN reg2 r ON r.k = m.k');
CALL plan('SELECT * FROM m_hot h JOIN m_cold c ON h.k = c.k');
CALL plan('SELECT * FROM reg r JOIN reg2 r2 ON r.k = r2.k');
--
-- A group declined: gp2 is gp without an index (and scans are off), so
-- neither orientation applies; then each clause goes to the per-column
-- path, where both sides have MCV lists.
--
CREATE TABLE gp2 (x int, y int) WITH (autovacuum_enabled = off);
INSERT INTO gp2 SELECT x, y FROM gp;
ANALYZE gp2;
CALL plan('SELECT * FROM gm JOIN gp2 ON gm.a = gp2.x AND gm.b = gp2.y');
--
-- Every planning reports again: the cache lives for one planning only.
--
CALL plan('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k');
CALL plan('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k');
--
-- A user without the privilege to read reg.k: the join is declined, and
-- logged (the setting stays from the superuser); the query itself then
-- fails at executor start.
--
CREATE ROLE regress_rjs_count_user;
GRANT USAGE ON SCHEMA rjs TO regress_rjs_count_user;
GRANT SELECT ON m_hot TO regress_rjs_count_user;
GRANT SELECT (v) ON reg TO regress_rjs_count_user;
SET ROLE regress_rjs_count_user;
CALL plan('SELECT m.k FROM m_hot m JOIN reg r ON r.k = m.k');
RESET ROLE;
SET pg_refjoinsel.log = off;
CALL plan('SELECT * FROM m_hot m JOIN reg r ON r.k = m.k');
RESET client_min_messages;
RESET compute_query_id;
--
-- Only a superuser may set it; count_limit is for everyone, up to 100000.
--
SET ROLE regress_rjs_count_user;
SET pg_refjoinsel.log = applied;
SET pg_refjoinsel.count_limit = 10;
SHOW pg_refjoinsel.count_limit;
RESET pg_refjoinsel.count_limit;
RESET ROLE;
SHOW pg_refjoinsel.log;
SET pg_refjoinsel.count_limit = -1;
SET pg_refjoinsel.count_limit = 100001;
DROP OWNED BY regress_rjs_count_user;
DROP ROLE regress_rjs_count_user;
RESET max_parallel_workers_per_gather;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
