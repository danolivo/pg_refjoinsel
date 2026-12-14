--
-- basic: the refinement on bytea columns.  Row estimates are checked against
-- values derived by hand from the formula in rjs_compute_selectivity(), for
-- tables small enough that ANALYZE reads every row.
--
-- Start from a known state even if an earlier test file failed half-way,
-- then create the extension (in schema public), the schema rjs for the test
-- objects, and the helpers:
--   CALL trace(query)    plans the query with pg_refjoinsel.trace = on
--   est(query)           row estimate of the top plan node
--   explain_rows(query)  EXPLAIN with the row estimate of every node
--   plan_cost(query), plan_cost_disabled(query)  total cost, for comparisons
--   k(n)                 two-byte bytea key number n
-- Messages are shown in terse form (no CONTEXT lines).
\set ECHO none
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
-- these tests cover the operator estimators; the detour has tests of its own
SET pg_refjoinsel.clauselist = off;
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
DROP SCHEMA IF EXISTS rjs_home, "Rjs Home", "Rjs Ops" CASCADE;
DROP SCHEMA IF EXISTS rjs CASCADE;
DROP ROLE IF EXISTS regress_rjs_alice, regress_rjs_bob, regress_rjs_user, regress_rjs_owner;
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

-- Plan a query with the trace on and show nothing but the trace
CREATE PROCEDURE trace(query text)
LANGUAGE plpgsql SET pg_refjoinsel.trace = on AS $$
BEGIN
    EXECUTE 'EXPLAIN ' || query;
END $$;

-- Total cost of the plan, with the refinement and with enable = off
CREATE FUNCTION plan_cost(query text) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE
    plan json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
    RETURN (plan->0->'Plan'->>'Total Cost')::numeric;
END $$;
CREATE FUNCTION plan_cost_disabled(query text) RETURNS numeric
LANGUAGE sql SET pg_refjoinsel.enable = off
RETURN plan_cost(query);

-- Two-byte bytea key number n
CREATE FUNCTION k(n int) RETURNS bytea
LANGUAGE sql IMMUTABLE STRICT
RETURN decode(lpad(to_hex(n), 4, '0'), 'hex');
\set VERBOSITY terse
\set ECHO all


--
-- fact.x holds three frequent values and a tail of unique ones:
--   k(1) 400 rows, k(2) 300 rows, k(3) 150 rows, k(1001) .. k(1150) once each
-- so the MCV list is {k(1), k(2), k(3)} with frequencies 0.4, 0.3, 0.15, the
-- rest has frequency 0.15, and there are 153 distinct values.
--
CREATE TABLE fact (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact SELECT g, k(1) FROM generate_series(1, 400) g;
INSERT INTO fact SELECT g, k(2) FROM generate_series(401, 700) g;
INSERT INTO fact SELECT g, k(3) FROM generate_series(701, 850) g;
INSERT INTO fact SELECT g, k(150 + g) FROM generate_series(851, 1000) g;
CREATE INDEX fact_x ON fact (x);
-- The dimension tables have unique keys, hence no MCV list:
--   dim_some   200 keys: k(1), k(3) and k(1001) .. k(1198); k(2) is missing
--   dim_all    200 keys: k(1), k(2), k(3) and k(1001) .. k(1197)
--   dim_none   200 keys: k(1001) .. k(1200), none of the frequent ones
--   dim_heavy    5 keys: k(1), k(2), k(3) and two that fact does not have
CREATE TABLE dim_some (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_some VALUES (k(1), 1), (k(3), 3);
INSERT INTO dim_some SELECT k(1000 + g), g FROM generate_series(1, 198) g;
CREATE TABLE dim_all (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_all VALUES (k(1), 1), (k(2), 2), (k(3), 3);
INSERT INTO dim_all SELECT k(1000 + g), g FROM generate_series(1, 197) g;
CREATE TABLE dim_none (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_none SELECT k(1000 + g), g FROM generate_series(1, 200) g;
CREATE TABLE dim_heavy (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_heavy VALUES (k(1), 1), (k(2), 2), (k(3), 3), (k(9001), 4), (k(9002), 5);
ANALYZE fact, dim_some, dim_all, dim_none, dim_heavy;
SELECT tablename, attname, null_frac, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats
 WHERE schemaname = 'rjs' AND attname IN ('x', 'y')
 ORDER BY tablename;
-- what the joins really return
SELECT (SELECT count(*) FROM fact f JOIN dim_some d ON f.x = d.y) AS dim_some,
       (SELECT count(*) FROM fact f JOIN dim_all d ON f.x = d.y) AS dim_all,
       (SELECT count(*) FROM fact f JOIN dim_none d ON f.x = d.y) AS dim_none,
       (SELECT count(*) FROM fact f JOIN dim_heavy d ON f.x = d.y) AS dim_heavy;

--
-- Not attached: no trace, standard estimates.
--   rows(fact) * rows(dim) / max(nd_fact, nd_dim) = 1000 * 200 / 200 = 1000
--   and for dim_heavy 1000 * 5 / 153 = 32.7
--
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS dim_some,
       est('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y') AS dim_all,
       est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS dim_none,
       est('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y') AS dim_heavy;

--
-- Attached (the join estimator only)
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";

-- The MCV side on the left and on the right of the operator, and first and
-- second in the FROM list: always one line, naming the MCV column and the
-- index that was probed.
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_some d ON d.y = f.x');
CALL trace('SELECT * FROM dim_some d JOIN fact f ON f.x = d.y');
CALL trace('SELECT * FROM dim_some d JOIN fact f ON d.y = f.x');
CALL trace('SELECT * FROM fact f, dim_some d WHERE f.x = d.y');
CALL trace('SELECT * FROM fact f CROSS JOIN dim_some d WHERE d.y = f.x AND f.id > 0');
-- found all, found none, found all of a small table
CALL trace('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y');

--
-- Estimates.
--
-- selectivity = (1 - nullP) / ndP * F, where
--   F     = mass_found + rest * match, but not less than
--           min(last MCV frequency, 0.1) * match = 0.1 * match here
--   rest  = 1 - nullM - mass_probed = 0.15
--   match = 1 if ndM - probed <= ndP - found, else the ratio of the two
-- (with fewer than ten values probed the hit ratio is not applied, so the
-- two tail modes give the same result; the default mode is containment).
--
-- dim_some:  (0.4 + 0.15 + 0.15 * 1) / 200      = 0.0035   -> 700
-- dim_all:   (0.85 + 0.15 * 1) / 200            = 0.005    -> 1000
-- dim_none:  (0.0 + 0.15 * 1) / 200             = 0.00075  -> 150
-- dim_heavy: (0.85 + 0.15 * 2/150) / 5          = 0.1704   -> 852
--
SHOW pg_refjoinsel.tail;
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS dim_some,
       est('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y') AS dim_all,
       est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS dim_none,
       est('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y') AS dim_heavy;
-- the same with the operands or the tables swapped
SELECT est('SELECT * FROM fact f JOIN dim_some d ON d.y = f.x') AS swapped_op,
       est('SELECT * FROM dim_some d JOIN fact f ON f.x = d.y') AS swapped_rel,
       est('SELECT * FROM dim_some d, fact f WHERE d.y = f.x') AS swapped_both;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS dim_some,
       est('SELECT * FROM fact f JOIN dim_all d ON f.x = d.y') AS dim_all,
       est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS dim_none,
       est('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y') AS dim_heavy;
RESET pg_refjoinsel.tail;

--
-- max_probes
--
-- 0: no probing at all, no trace, the standard estimate
SET pg_refjoinsel.max_probes = 0;
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS dim_some,
       est('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y') AS dim_heavy;
-- 1: only k(1) is looked up
--   dim_some (found):     (0.4 + 0.6 * 1) / 200 -> 1000
--   dim_none (not found): (0.0 + 0.6 * 1) / 200 -> 600
SET pg_refjoinsel.max_probes = 1;
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS dim_some,
       est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS dim_none;
-- 2: k(1) found, k(2) not found in dim_some: (0.4 + 0.3 * 1) / 200 -> 700
SET pg_refjoinsel.max_probes = 2;
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS probes_2;
-- as many as the MCV list has, and more
SET pg_refjoinsel.max_probes = 3;
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS probes_3;
SET pg_refjoinsel.max_probes = 1000;
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS probes_1000;
RESET pg_refjoinsel.max_probes;

--
-- enable = off: the standard estimate and no trace, without detaching
--
SET pg_refjoinsel.enable = off;
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS dim_some,
       est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS dim_none,
       est('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y') AS dim_heavy;
RESET pg_refjoinsel.enable;

--
-- The hit ratio of the probes (tail = extrapolate) needs ten probed values.
--
-- wide.x: k(1) .. k(20) 40 rows each (frequency 0.04), k(1001) .. k(1200)
-- once each: rest 0.2, 220 distinct values.
--   wide_5    200 keys: k(1) .. k(5) and k(1001) .. k(1195)
--   wide_20   200 keys: k(1) .. k(20) and k(1001) .. k(1180)
--   wide_0    200 keys: k(1001) .. k(1200)
--
CREATE TABLE wide (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO wide SELECT k(v) FROM generate_series(1, 20) v, generate_series(1, 40);
INSERT INTO wide SELECT k(1000 + g) FROM generate_series(1, 200) g;
CREATE TABLE wide_5 (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO wide_5 SELECT k(g) FROM generate_series(1, 5) g;
INSERT INTO wide_5 SELECT k(1000 + g) FROM generate_series(1, 195) g;
CREATE TABLE wide_20 (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO wide_20 SELECT k(g) FROM generate_series(1, 20) g;
INSERT INTO wide_20 SELECT k(1000 + g) FROM generate_series(1, 180) g;
CREATE TABLE wide_0 (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO wide_0 SELECT k(1000 + g) FROM generate_series(1, 200) g;
ANALYZE wide, wide_5, wide_20, wide_0;
SELECT n_distinct, array_length(most_common_freqs, 1) AS mcv_values,
       most_common_freqs[1] AS first_freq, most_common_freqs[20] AS last_freq
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'wide';
CALL trace('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y');
CALL trace('SELECT * FROM wide f JOIN wide_20 d ON f.x = d.y');
CALL trace('SELECT * FROM wide f JOIN wide_0 d ON f.x = d.y');
-- extrapolate: match = min(containment, (found + 1) / (probed + 1))
--   wide_5:  (0.2 + 0.2 * min(195/200, 6/21)) / 200  -> 257
--   wide_20: (0.8 + 0.2 * min(180/200, 21/21)) / 200 -> 980
--   wide_0:  0.2 * min(1, 1/21) = 0.0095 is below the floor
--            min(0.04, 0.1) * 1 (the containment match): 0.04 / 200 -> 40
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y') AS wide_5,
       est('SELECT * FROM wide f JOIN wide_20 d ON f.x = d.y') AS wide_20,
       est('SELECT * FROM wide f JOIN wide_0 d ON f.x = d.y') AS wide_0;
RESET pg_refjoinsel.tail;
-- containment, the default:
--   wide_5:  (0.2 + 0.2 * 195/200) / 200 -> 395
--   wide_20: (0.8 + 0.2 * 180/200) / 200 -> 980
--   wide_0:  (0.0 + 0.2 * 1) / 200       -> 200
SELECT est('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y') AS wide_5,
       est('SELECT * FROM wide f JOIN wide_20 d ON f.x = d.y') AS wide_20,
       est('SELECT * FROM wide f JOIN wide_0 d ON f.x = d.y') AS wide_0;
SELECT (SELECT count(*) FROM wide f JOIN wide_5 d ON f.x = d.y) AS wide_5,
       (SELECT count(*) FROM wide f JOIN wide_20 d ON f.x = d.y) AS wide_20,
       (SELECT count(*) FROM wide f JOIN wide_0 d ON f.x = d.y) AS wide_0;
-- nine probes: the ratio is not used, both modes agree
--   wide_5: (0.2 + 0.64 * 195/211) / 200 -> 791
SET pg_refjoinsel.max_probes = 9;
CALL trace('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y');
SELECT est('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y') AS containment_9;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y') AS extrapolate_9;
-- ten probes: it is
--   extrapolate: (0.2 + 0.6 * min(195/210, 6/11)) / 200 -> 527
--   containment: (0.2 + 0.6 * 195/210) / 200            -> 757
SET pg_refjoinsel.max_probes = 10;
CALL trace('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y');
SELECT est('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y') AS extrapolate_10;
RESET pg_refjoinsel.tail;
SELECT est('SELECT * FROM wide f JOIN wide_5 d ON f.x = d.y') AS containment_10;
RESET pg_refjoinsel.max_probes;

--
-- Outer joins use the same selectivity; the planner then keeps at least the
-- rows of the preserved side.
--   dim_none, inner 150:  LEFT from fact -> 1000, LEFT from dim -> 200,
--                         FULL -> 1000
--   dim_heavy, inner 852: LEFT from fact -> 1000, LEFT from dim -> 852,
--                         FULL -> 1000
--
SELECT est('SELECT * FROM fact f LEFT JOIN dim_none d ON f.x = d.y') AS left_fact,
       est('SELECT * FROM fact f RIGHT JOIN dim_none d ON f.x = d.y') AS right_dim,
       est('SELECT * FROM dim_none d LEFT JOIN fact f ON f.x = d.y') AS left_dim,
       est('SELECT * FROM fact f FULL JOIN dim_none d ON f.x = d.y') AS full_join;
SELECT est('SELECT * FROM fact f LEFT JOIN dim_heavy d ON f.x = d.y') AS left_fact,
       est('SELECT * FROM dim_heavy d LEFT JOIN fact f ON f.x = d.y') AS left_dim,
       est('SELECT * FROM fact f FULL JOIN dim_heavy d ON f.x = d.y') AS full_join;
CALL trace('SELECT * FROM fact f LEFT JOIN dim_none d ON f.x = d.y');
CALL trace('SELECT * FROM dim_none d LEFT JOIN fact f ON f.x = d.y');
CALL trace('SELECT * FROM fact f FULL JOIN dim_none d ON f.x = d.y');

--
-- Restrictions on either table.
--   dim_some.n <= 100 is estimated at 102 rows: 1000 * 102 * 0.0035 = 357,
--   multiplied as usual.
--   fact.id <= 500, a condition on another column of the MCV side, is taken
--   to be independent of the join column, as the planner takes it:
--   500 * 200 * 0.0035 = 350.  It keeps all of k(1) and 100 rows of k(2):
--   the join returns 400 rows.
--
SELECT est('SELECT * FROM fact f WHERE id <= 500') AS fact_part,
       est('SELECT * FROM dim_some d WHERE n <= 100') AS dim_part;
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.id <= 500') AS fact_part,
       est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y WHERE d.n <= 100') AS dim_part;
SELECT (SELECT count(*) FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.id <= 500) AS fact_part,
       (SELECT count(*) FROM fact f JOIN dim_some d ON f.x = d.y WHERE d.n <= 100) AS dim_part;
-- the same for any share of fact: 980 * 200 * 0.0035 = 686
SELECT est('SELECT * FROM fact f WHERE id <= 980') AS fact_rows,
       est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.id <= 980') AS refined,
       (SELECT count(*) FROM fact f JOIN dim_some d ON f.x = d.y WHERE f.id <= 980) AS actual;

--
-- NULLs on both sides.
--   factn.x: 200 NULLs, k(1) 400 rows, k(2) 200 rows, 200 unique values
--            nullM = 0.2, ndM = 202, rest = 0.2
--   dimn.y:  50 NULLs and 200 unique keys with k(1) and without k(2)
--            nullP = 0.2, ndP = 200
--   standard: 0.8 * 0.8 / 202 * 250000                    -> 792
--   refined:  0.8 / 200 * (0.4 + 0.2 * 199/200) * 250000  -> 599
--
CREATE TABLE factn (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO factn SELECT g, NULL FROM generate_series(1, 200) g;
INSERT INTO factn SELECT g, k(1) FROM generate_series(1, 400) g;
INSERT INTO factn SELECT g, k(2) FROM generate_series(1, 200) g;
INSERT INTO factn SELECT g, k(1000 + g) FROM generate_series(1, 200) g;
CREATE TABLE dimn (y bytea, n int) WITH (autovacuum_enabled = off);
CREATE UNIQUE INDEX dimn_y ON dimn (y);
INSERT INTO dimn SELECT NULL, g FROM generate_series(1, 50) g;
INSERT INTO dimn VALUES (k(1), 0);
INSERT INTO dimn SELECT k(1000 + g), g FROM generate_series(1, 199) g;
ANALYZE factn, dimn;
SELECT tablename, null_frac, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename IN ('factn', 'dimn') AND attname IN ('x', 'y')
 ORDER BY tablename;
CALL trace('SELECT * FROM factn f JOIN dimn d ON f.x = d.y');
SELECT est('SELECT * FROM factn f JOIN dimn d ON f.x = d.y') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM factn f JOIN dimn d ON f.x = d.y') AS standard;
RESET pg_refjoinsel.enable;
SELECT count(*) FROM factn f JOIN dimn d ON f.x = d.y;

--
-- The probed side was never analyzed.  With a unique index its number of
-- distinct values is its row count, which the planner takes from its size:
--   selectivity = (0.55 + 0.15) / rows(dim), estimate = 1000 * 0.7 = 700
--
CREATE TABLE dim_raw (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_raw SELECT y, n FROM dim_some;
SELECT count(*) FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'dim_raw';
CALL trace('SELECT * FROM fact f JOIN dim_raw d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_raw d ON f.x = d.y') AS dim_raw;
-- With a plain index the number of distinct values is anybody's guess, and
-- the refinement is not applied.
CREATE TABLE dim_raw2 (y bytea, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_raw2 SELECT y, n FROM dim_some;
CREATE INDEX dim_raw2_y ON dim_raw2 (y);
CALL trace('SELECT * FROM fact f JOIN dim_raw2 d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_raw2 d ON f.x = d.y') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN dim_raw2 d ON f.x = d.y') AS standard;
RESET pg_refjoinsel.enable;

--
-- A parameterized index scan.  With the join estimator alone its row
-- estimate is the standard one, 1000 / 153 = 6.5 rows whatever the outer
-- table is, although the join above it is refined.
--
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_bitmapscan = off;
SET enable_memoize = off;
SET enable_material = off;
SELECT explain_rows('SELECT * FROM dim_heavy d JOIN fact f ON f.x = d.y');
SELECT explain_rows('SELECT * FROM dim_all d JOIN fact f ON f.x = d.y');
-- With the restriction estimator attached as well it gets the selectivity of
-- the join, so that inner rows times outer rows is the join estimate:
--   dim_heavy outer, fact inner: 1000 * 0.1704 = 170 rows per outer row
--   dim_all outer, fact inner:   1000 * 0.005  = 5 rows per outer row
SELECT pg_refjoinsel_attach('=(bytea,bytea)', with_restrict => true);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT explain_rows('SELECT * FROM dim_heavy d JOIN fact f ON f.x = d.y');
SELECT explain_rows('SELECT * FROM dim_all d JOIN fact f ON f.x = d.y');
SET pg_refjoinsel.enable = off;
SELECT explain_rows('SELECT * FROM dim_heavy d JOIN fact f ON f.x = d.y');
SELECT explain_rows('SELECT * FROM dim_all d JOIN fact f ON f.x = d.y');
RESET pg_refjoinsel.enable;
-- with the probed table inside: 200 * 0.00075 = 0.15 rows per row of fact
DROP INDEX fact_x;
SELECT explain_rows('SELECT * FROM dim_none d JOIN fact f ON f.x = d.y');
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_bitmapscan;
RESET enable_memoize;
RESET enable_material;
-- one trace line also when the pair is first met as a scan condition
CALL trace('SELECT * FROM dim_none d JOIN fact f ON f.x = d.y');
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";

--
-- The refinement changes the plan.
--
-- big_fact.x: k(1) 8000 rows, k(2) 6000, k(3) 3000, and 3000 unique values,
-- so frequencies 0.4, 0.3, 0.15 again, with 3003 distinct values.
--
CREATE TABLE big_fact (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO big_fact SELECT g, k(1) FROM generate_series(1, 8000) g;
INSERT INTO big_fact SELECT g, k(2) FROM generate_series(8001, 14000) g;
INSERT INTO big_fact SELECT g, k(3) FROM generate_series(14001, 17000) g;
INSERT INTO big_fact SELECT g, k(g - 16000) FROM generate_series(17001, 20000) g;
CREATE INDEX big_fact_x ON big_fact (x);
CREATE TABLE detail (id int PRIMARY KEY, payload text) WITH (autovacuum_enabled = off);
INSERT INTO detail SELECT g, 'payload ' || g FROM generate_series(1, 20000) g;
ANALYZE big_fact, detail;
SET max_parallel_workers_per_gather = 0;
-- Overestimated by the standard formula: dim_none has none of the heavy
-- values, so few rows are left to look up in "detail".
--   standard: 20000 * 200 / 3003 = 1332 rows: hash join, seq scan of detail
--   refined:  0.15 * (200/3000) / 200 * 4000000 = 200 rows: nested loop with
--             an index scan of detail
SET pg_refjoinsel.enable = off;
SELECT explain_rows('SELECT * FROM big_fact f JOIN dim_none d ON f.x = d.y JOIN detail t ON t.id = f.id');
SET pg_refjoinsel.enable = on;
SELECT explain_rows('SELECT * FROM big_fact f JOIN dim_none d ON f.x = d.y JOIN detail t ON t.id = f.id');
SELECT count(*) FROM big_fact f JOIN dim_none d ON f.x = d.y JOIN detail t ON t.id = f.id;
-- Underestimated by the standard formula: the five keys of dim_heavy include
-- the three heaviest values.
--   standard: 20000 * 5 / 3003 = 33 rows, 7 per key: nested loop with index
--   refined:  (0.85 + 0.15 * 2/3000) / 5 * 100000 = 17002 rows
-- With the join estimator alone the row estimate of the join is right, but
-- the nested loop is still costed as if every key had 7 rows, and wins.
SET pg_refjoinsel.enable = off;
SELECT explain_rows('SELECT * FROM big_fact f JOIN dim_heavy d ON f.x = d.y');
SET pg_refjoinsel.enable = on;
SELECT explain_rows('SELECT * FROM big_fact f JOIN dim_heavy d ON f.x = d.y');
-- with the restriction estimator: 3400 rows per key, one seq scan instead
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
SELECT explain_rows('SELECT * FROM big_fact f JOIN dim_heavy d ON f.x = d.y');
SELECT count(*) FROM big_fact f JOIN dim_heavy d ON f.x = d.y;
RESET pg_refjoinsel.enable;
RESET max_parallel_workers_per_gather;

--
-- Parameters are read at every planning: a change shows in the next statement
--
SELECT est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS probes_32;
SET pg_refjoinsel.max_probes = 1;
SELECT est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS probes_1;
BEGIN;
SET LOCAL pg_refjoinsel.max_probes = 0;
SELECT est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS probes_0;
ROLLBACK;
SELECT est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS probes_1;
RESET pg_refjoinsel.max_probes;
-- the trace is off by default: est() above printed nothing
SHOW pg_refjoinsel.trace;

--
-- Detached again: standard estimates, no trace
--
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
CALL trace('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_some d ON f.x = d.y') AS dim_some,
       est('SELECT * FROM fact f JOIN dim_none d ON f.x = d.y') AS dim_none,
       est('SELECT * FROM fact f JOIN dim_heavy d ON f.x = d.y') AS dim_heavy;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
