--
-- scenarios: cases raised in the review of the extension
--   (a) statistics that went stale: a complete MCV list of which nothing is
--       found, and rows of a new value added since the last ANALYZE; and
--       that the protection against it costs nothing with fresh statistics
--   (b) a "marker" value (no reference) that holds a large share of the
--       referencing column and is absent from the referenced table
--   (d) conditions of the query on the side with the MCV list, on the join
--       column and on other columns
--   (c) DROP EXTENSION while operators are attached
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


SELECT pg_refjoinsel_attach('=(bytea,bytea)');

--
-- (a) Stale statistics
--
-- orders.ref has three values and all of them are in the MCV list: 500, 300
-- and 200 rows.  The list is complete, so the statistics say that there is
-- no other value.  refs has 200 unique keys and none of the three.
--
CREATE TABLE orders (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO orders
    SELECT g, k(CASE WHEN g <= 500 THEN 1 WHEN g <= 800 THEN 2 ELSE 3 END)
      FROM generate_series(1, 1000) g;
CREATE TABLE refs (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO refs SELECT k(1000 + g), g FROM generate_series(1, 200) g;
ANALYZE orders, refs;
SELECT n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'orders' AND attname = 'ref';
CALL trace('SELECT * FROM orders o JOIN refs r ON o.ref = r.y');
-- Nothing is found and nothing is left: the frequencies sum up to 1.  The
-- share that finds a partner is nevertheless taken to be at least the
-- frequency of the rarest MCV value, capped at 0.1, times the containment
-- match of a remaining value (1 here), as if one such value had appeared
-- since ANALYZE:
--   F = min(0.2, 0.1) * 1 = 0.1, 1000 * 200 * 0.1 / 200 = 100
-- The same in both tail modes.
SELECT est('SELECT * FROM orders o JOIN refs r ON o.ref = r.y') AS containment,
       (SELECT count(*) FROM orders o JOIN refs r ON o.ref = r.y) AS actual;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM orders o JOIN refs r ON o.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;
-- 150 rows of a value that the statistics have not seen, no ANALYZE: the
-- estimate does not collapse to one row
INSERT INTO orders SELECT 1000 + g, k(1001) FROM generate_series(1, 150) g;
CALL trace('SELECT * FROM orders o JOIN refs r ON o.ref = r.y');
--   the table has grown to 6 pages and is taken to have 1200 rows:
--   1200 * 200 * 0.1 / 200 = 120
SELECT est('SELECT * FROM orders o JOIN refs r ON o.ref = r.y') AS estimate,
       (SELECT count(*) FROM orders o JOIN refs r ON o.ref = r.y) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM orders o JOIN refs r ON o.ref = r.y') AS standard;
RESET pg_refjoinsel.enable;
-- After ANALYZE the new value is in the list, with frequency 150/1150, and
-- is found: 0.1304 * 1150 * 200 / 200 = 150, which is exact
ANALYZE orders;
CALL trace('SELECT * FROM orders o JOIN refs r ON o.ref = r.y');
SELECT est('SELECT * FROM orders o JOIN refs r ON o.ref = r.y') AS estimate,
       (SELECT count(*) FROM orders o JOIN refs r ON o.ref = r.y) AS actual;

-- The same with a longer complete list: twelve values of 100 rows each,
-- none of them found.  The floor is min(1/12, 0.1) * 1, in both modes: the
-- hit ratio of "extrapolate", 1/13, does not reduce it.
--   1200 * 200 * 1/12 / 200 = 100
CREATE TABLE orders12 (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO orders12 SELECT g, k(g % 12 + 1) FROM generate_series(1, 1200) g;
ANALYZE orders12;
CALL trace('SELECT * FROM orders12 o JOIN refs r ON o.ref = r.y');
SELECT est('SELECT * FROM orders12 o JOIN refs r ON o.ref = r.y') AS containment;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM orders12 o JOIN refs r ON o.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;
INSERT INTO orders12 SELECT 1200 + g, k(1001) FROM generate_series(1, 150) g;
SELECT est('SELECT * FROM orders12 o JOIN refs r ON o.ref = r.y') AS containment,
       (SELECT count(*) FROM orders12 o JOIN refs r ON o.ref = r.y) AS actual;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM orders12 o JOIN refs r ON o.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;
-- A hundred values of 30 rows each, all probed, none found: the floor is
-- min(0.01, 0.1) * 1, 3000 * 0.01 = 30 rows in both modes (an earlier
-- version gave one row in "extrapolate" mode).  150 rows of a new value
-- are then estimated as 30.
CREATE TABLE orders100 (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO orders100 SELECT g, k(g % 100 + 1) FROM generate_series(1, 3000) g;
ANALYZE orders100;
SET pg_refjoinsel.max_probes = 100;
CALL trace('SELECT * FROM orders100 o JOIN refs r ON o.ref = r.y');
INSERT INTO orders100 SELECT 3000 + g, k(1001) FROM generate_series(1, 150) g;
SELECT est('SELECT * FROM orders100 o JOIN refs r ON o.ref = r.y') AS containment,
       (SELECT count(*) FROM orders100 o JOIN refs r ON o.ref = r.y) AS actual;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM orders100 o JOIN refs r ON o.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;
RESET pg_refjoinsel.max_probes;
-- With the default of 32 probes the list is not exhausted and the rest keeps
-- its weight, 0.68 over 68 values, all of which may have a partner:
--   containment: 3000 * 0.68 = 2040
--   extrapolate: limited to 1/33 of it: 3000 * 0.68 / 33 = 61.8
CALL trace('SELECT * FROM orders100 o JOIN refs r ON o.ref = r.y');
SELECT est('SELECT * FROM orders100 o JOIN refs r ON o.ref = r.y') AS containment;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM orders100 o JOIN refs r ON o.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;

--
-- The floor does not inflate estimates when the statistics are fresh (an
-- earlier version raised the rest to the frequency of the last MCV entry,
-- which gave up to twice the referencing table here).
--
-- A complete list of which every value is found, the commonest case of a
-- valid foreign key: 1.0 * 1000 * 200 / 200 = 1000, exact
CREATE TABLE orders_fk (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO orders_fk
    SELECT g, k(CASE WHEN g <= 500 THEN 1 WHEN g <= 800 THEN 2 ELSE 3 END)
      FROM generate_series(1, 1000) g;
CREATE TABLE refs_fk (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO refs_fk SELECT k(g), g FROM generate_series(1, 3) g;
INSERT INTO refs_fk SELECT k(1000 + g), g FROM generate_series(1, 197) g;
ANALYZE orders_fk, refs_fk;
CALL trace('SELECT * FROM orders_fk o JOIN refs_fk r ON o.ref = r.y');
SELECT est('SELECT * FROM orders_fk o JOIN refs_fk r ON o.ref = r.y') AS estimate,
       (SELECT count(*) FROM orders_fk o JOIN refs_fk r ON o.ref = r.y) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM orders_fk o JOIN refs_fk r ON o.ref = r.y') AS standard;
RESET pg_refjoinsel.enable;
-- a tail that is rarer than the last MCV entry: 400, 300 and 200 rows and
-- 100 unique values, all with a partner: (0.9 + 0.1 * 1) * 1000 = 1000
CREATE TABLE orders_tail (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO orders_tail
    SELECT g, k(CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2 WHEN g <= 900 THEN 3 ELSE g + 100 END)
      FROM generate_series(1, 1000) g;
ANALYZE orders_tail;
CALL trace('SELECT * FROM orders_tail o JOIN refs_fk r ON o.ref = r.y');
SELECT est('SELECT * FROM orders_tail o JOIN refs_fk r ON o.ref = r.y') AS estimate,
       (SELECT count(*) FROM orders_tail o JOIN refs_fk r ON o.ref = r.y) AS actual;
-- a column with one value, which is found: 1.0 * 1000 = 1000
CREATE TABLE orders_one (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO orders_one SELECT g, k(1) FROM generate_series(1, 1000) g;
ANALYZE orders_one;
CALL trace('SELECT * FROM orders_one o JOIN refs_fk r ON o.ref = r.y');
SELECT est('SELECT * FROM orders_one o JOIN refs_fk r ON o.ref = r.y') AS estimate,
       (SELECT count(*) FROM orders_one o JOIN refs_fk r ON o.ref = r.y) AS actual;
-- With a declared foreign key the planner takes the size of the join from
-- the key and not from the estimator, as the README says; the pair is still
-- probed, for the other uses of the clause
ALTER TABLE orders_fk ADD FOREIGN KEY (ref) REFERENCES refs_fk;
CALL trace('SELECT * FROM orders_fk o JOIN refs_fk r ON o.ref = r.y');
SELECT est('SELECT * FROM orders_fk o JOIN refs_fk r ON o.ref = r.y') AS with_foreign_key;

--
-- (b) A marker value
--
-- docs.ref: 600 rows hold k(0), "no reference"; then 100, 80 and 60 rows of
-- three real keys and 160 keys used once.  refs_b has the real keys, 200
-- in all, and no row for the marker.
--   MCV list {k(0), k(1), k(2), k(3)}: 0.6, 0.1, 0.08, 0.06; rest 0.16
--
CREATE TABLE docs (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO docs
    SELECT g, k(CASE WHEN g <= 600 THEN 0 WHEN g <= 700 THEN 1 WHEN g <= 780 THEN 2
                     WHEN g <= 840 THEN 3 ELSE g + 160 END)
      FROM generate_series(1, 1000) g;
CREATE TABLE refs_b (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO refs_b SELECT k(g), g FROM generate_series(1, 3) g;
INSERT INTO refs_b SELECT k(1000 + g), g FROM generate_series(1, 197) g;
ANALYZE docs, refs_b;
SELECT n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'docs' AND attname = 'ref';
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y');
-- standard: 1000 * 200 / 200 = 1000, every row is expected to find its key
-- refined:  1/200 * (0.24 + 0.16 * 1) * 1000 * 200 = 400, which is exact
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y') AS containment,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y) AS actual;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y') AS standard;
RESET pg_refjoinsel.enable;
-- probing the marker alone is enough: 1/200 * (0 + 0.4 * 1) * 200000 = 400
SET pg_refjoinsel.max_probes = 1;
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y');
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y') AS one_probe;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y') AS one_probe_extrapolate;
RESET pg_refjoinsel.tail;
RESET pg_refjoinsel.max_probes;
-- a small referenced table: the three real keys and 47 of the rare ones.
-- 160 values of the rest can match at most 47 keys:
--   1/50 * (0.24 + 0.16 * 47/160) * 1000 * 50 = 287, exact again
CREATE TABLE refs_small (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO refs_small SELECT k(g), g FROM generate_series(1, 3) g;
INSERT INTO refs_small SELECT k(1000 + g), g FROM generate_series(1, 47) g;
ANALYZE refs_small;
SELECT est('SELECT * FROM docs d JOIN refs_small r ON d.ref = r.y') AS containment,
       (SELECT count(*) FROM docs d JOIN refs_small r ON d.ref = r.y) AS actual;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM docs d JOIN refs_small r ON d.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM docs d JOIN refs_small r ON d.ref = r.y') AS standard;
RESET pg_refjoinsel.enable;
-- the marker as a NULL instead: nothing to probe for it, the 60% of NULLs
-- are no part of the frequencies
--   1/200 * (0.24 + 0.16 * 1) * 1000 * 200 = 400
CREATE TABLE docs_null (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO docs_null SELECT id, nullif(ref, k(0)) FROM docs;
ANALYZE docs_null;
CALL trace('SELECT * FROM docs_null d JOIN refs_b r ON d.ref = r.y');
SELECT est('SELECT * FROM docs_null d JOIN refs_b r ON d.ref = r.y') AS estimate,
       (SELECT count(*) FROM docs_null d JOIN refs_b r ON d.ref = r.y) AS actual;
-- a marker and eleven real keys of 40 rows each: twelve values are probed
-- and one of them is not found, so "extrapolate" expects 12 of 13 values of
-- the rest to have a partner
--   extrapolate: 1/200 * (0.44 + 0.16 * 12/13) * 200000 = 587.7
--   containment: 1/200 * (0.44 + 0.16 * 1)     * 200000 = 600
CREATE TABLE docs12 (id int, ref bytea) WITH (autovacuum_enabled = off);
INSERT INTO docs12
    SELECT g, k(CASE WHEN g <= 400 THEN 0 WHEN g <= 840 THEN (g - 401) / 40 + 1 ELSE g + 160 END)
      FROM generate_series(1, 1000) g;
CREATE TABLE refs12 (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO refs12 SELECT k(g), g FROM generate_series(1, 11) g;
INSERT INTO refs12 SELECT k(1000 + g), g FROM generate_series(1, 189) g;
ANALYZE docs12, refs12;
CALL trace('SELECT * FROM docs12 d JOIN refs12 r ON d.ref = r.y');
SELECT est('SELECT * FROM docs12 d JOIN refs12 r ON d.ref = r.y') AS containment,
       (SELECT count(*) FROM docs12 d JOIN refs12 r ON d.ref = r.y) AS actual;
SET pg_refjoinsel.tail = extrapolate;
SELECT est('SELECT * FROM docs12 d JOIN refs12 r ON d.ref = r.y') AS extrapolate;
RESET pg_refjoinsel.tail;

--
-- (d) Conditions of the query on the side with the MCV list (docs above:
-- k(0) the marker with 0.6, k(1) 0.1, k(2) 0.08, k(3) 0.06, 160 keys used
-- once; refs_b has everything but the marker; the join returns 400 rows)
--
-- Simple conditions on the join column itself ("column op constant",
-- "column op ANY/ALL (constant array)", "column IS [NOT] NULL") are applied
-- to the MCV values before the lookups, if the planner would evaluate the
-- operator on MCV values itself: its restriction estimator is eqsel, neqsel
-- or scalar{lt,le,gt,ge}sel, and its function is strict and immutable.
-- The marker is excluded; its mass is not lost twice (once by the
-- condition, once by the probe):
--   avail = sel(ref <> k(0)) = 0.4, F = 0.24 + (0.4 - 0.24) * 1 = 0.4,
--   divided by 0.4: 400 * 200 * 1 / 200 = 400, exact (an earlier version
--   gave 400 * 200 * 0.4 / 200 = 160; the standard estimate assumes that
--   every row has a partner and gives 400 as well)
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0)');
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0)') AS refined,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0)) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0)') AS standard;
RESET pg_refjoinsel.enable;
-- The same written the other way round
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE k(0) <> d.ref');
-- Two of them.  The planner multiplies their selectivities, 0.4 * 0.9 =
-- 0.36 (0.3 in truth).  The share that passes is taken to be no more than
-- what the MCV list leaves after the rejected values, 1 - 0.6 - 0.1 = 0.3:
--   k(2), k(3) probed and found, F = 0.14 + (0.3 - 0.14) * 1 = 0.3,
--   divided by 0.36: 360 * 200 * 0.3 / 0.36 / 200 = 300, exact (360 in an
--   earlier version)
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0) AND d.ref <> k(1)');
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0) AND d.ref <> k(1)') AS refined,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0) AND d.ref <> k(1)) AS actual;
-- an equality with a constant leaves no join clause: the planner puts the
-- constant into the class and both tables get "= k(1)"
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref = k(1)');
-- IN lists: k(0) and k(1) pass, k(1) is found
--   avail = 0.7, F = max(0.1, min(0.06, 0.1) * 1) = 0.1, divided by 0.7:
--   700 * 200 * 0.1 / 0.7 / 200 = 100, exact
-- A NULL element changes nothing: it matches no value.
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1))');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1), NULL)');
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1))') AS in_list,
       est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1), NULL)') AS with_null,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1))) AS actual;
-- NOT IN, that is <> ALL: k(2) and k(3) pass
--   avail = 0.3, F = 0.14 + 0.16 = 0.3, divided by 0.3: 300 * 200 / 200 = 300
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), k(1))');
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), k(1))') AS not_in,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), k(1))) AS actual;
-- NOT IN with a NULL element is true for no row, and no value passes
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), NULL)');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> ALL (ARRAY[k(0), NULL])');
SELECT count(*) AS actual FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), NULL);
-- a range that holds k(1) .. k(3) and none of the keys used once
--   avail = 0.24, F = 0.24, divided by 0.24: 240 * 200 / 200 = 240, exact
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref BETWEEN k(1) AND k(3)');
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref BETWEEN k(1) AND k(3)') AS refined,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref BETWEEN k(1) AND k(3)) AS actual;
-- no MCV value passes: the standard estimate
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref > k(3) AND d.ref < k(2000)');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IS NULL');
-- At most 4 * max_probes values are tested against the conditions: with
-- max_probes = 1, k(3) is the fourth value and passes; then none does
SET pg_refjoinsel.max_probes = 1;
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), k(1), k(2))');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), k(1), k(2), k(3))');
RESET pg_refjoinsel.max_probes;
-- NULLs: the marker as a NULL (docs_null).  IS NOT NULL and a strict
-- operator keep the same rows: avail = 0.4, F = 0.4, divided by 0.4
--   400 * 200 / 200 = 400, exact
CALL trace('SELECT * FROM docs_null d JOIN refs_b r ON d.ref = r.y WHERE d.ref IS NOT NULL');
SELECT est('SELECT * FROM docs_null d JOIN refs_b r ON d.ref = r.y WHERE d.ref IS NOT NULL') AS is_not_null,
       est('SELECT * FROM docs_null d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(5)') AS strict_operator,
       (SELECT count(*) FROM docs_null d JOIN refs_b r ON d.ref = r.y) AS actual;

-- Conditions of any other form are not applied to the values and are taken
-- to be independent of the join column, as the planner takes them: all four
-- MCV values are probed.  When such a condition removes the marker, its
-- mass is subtracted twice: 400 * 200 * 0.4 / 200 = 160, where the join
-- returns 400 (the README states this limitation).
-- a function that is not immutable
CREATE FUNCTION marker() RETURNS bytea LANGUAGE plpgsql STABLE AS
$$ BEGIN RETURN k(0); END $$;
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> marker()');
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> marker()') AS stable_function,
       est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> CASE WHEN now() > ''2000-01-01'' THEN k(0) END') AS with_now,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> marker()) AS actual;
-- a volatile one: the planner takes 0.995 of docs, 995 * 200 * 0.4 / 200 = 398
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> CASE WHEN random() >= 0 THEN k(0) END') AS volatile;
-- a cast or another expression on the column
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref::text <> ''\x0000''');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE nullif(d.ref, k(1)) <> k(0)');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE substring(d.ref from 1 for 1) <> substring(d.ref from 2 for 1)');
-- an operator whose function is not strict
CREATE FUNCTION lax_ne(bytea, bytea) RETURNS boolean LANGUAGE plpgsql IMMUTABLE CALLED ON NULL INPUT AS
$$ BEGIN RETURN $1 IS DISTINCT FROM $2; END $$;
CREATE OPERATOR <-> (LEFTARG = bytea, RIGHTARG = bytea, FUNCTION = lax_ne);
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <-> k(0)');
-- With the restriction estimator attached to "=", that operator no longer
-- uses eqsel and is not evaluated on the values: an IN list on the join
-- column is not applied (all four values are probed), as the README says.
-- The planner still sums the elements of the list (the operator is the
-- default equality of bytea), 0.7 of docs, and
--   700 * 200 * 0.4 / 200 = 280, where the join returns 100 (100 without
--   the restriction estimator).
-- Conditions with "<>", which keeps neqsel, are still applied.
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1))');
SELECT est('SELECT * FROM docs d WHERE d.ref IN (k(0), k(1))') AS docs_rows,
       est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1))') AS with_restrict,
       (SELECT count(*) FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref IN (k(0), k(1))) AS actual;
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> k(0)');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref NOT IN (k(0), k(1))');
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
-- A condition on the column whose values cannot all be converted: the
-- reviewer's entity-attribute-value shape.  The cast puts it out of reach;
-- the query plans and runs.  eav.val: red, green, blue with about 1/6
-- each, 50 numbers with 0.01 each, a complete list.  32 values are probed:
-- red and 29 numbers are found (0.457), 21 numbers are left (0.21) with
-- 271 keys: F = 0.667.  eav is taken to keep 2000 * 0.5 * 1/3 = 333 rows:
--   333 * 301 * 0.667 / 301 = 222; standard 333, actual 500
SELECT pg_refjoinsel_attach('=(text,text)');
CREATE TABLE eav (id int, attr text, val text) WITH (autovacuum_enabled = off);
INSERT INTO eav
    SELECT g, CASE WHEN g % 2 = 0 THEN 'color' ELSE 'size' END,
           CASE WHEN g % 2 = 0 THEN (ARRAY['red', 'green', 'blue'])[g % 3 + 1]
                ELSE (g % 100)::text END
      FROM generate_series(1, 2000) g;
CREATE TABLE eav_vals (v text PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO eav_vals SELECT g::text FROM generate_series(1, 300) g;
INSERT INTO eav_vals VALUES ('red');
ANALYZE eav, eav_vals;
CALL trace('SELECT * FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = ''size'' AND e.val::int > 50');
SELECT est('SELECT * FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = ''size'' AND e.val::int > 50') AS refined,
       (SELECT count(*) FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = 'size' AND e.val::int > 50) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = ''size'' AND e.val::int > 50') AS standard;
RESET pg_refjoinsel.enable;
-- The same condition hidden in an operator, "column op constant" with a
-- strict function.  The operator has no restriction estimator, so the
-- planner never calls its function, and neither does the extension (an
-- earlier version did, and planning failed with "invalid input syntax for
-- type integer"); at execution the cheaper condition on attr is tested
-- first.  Both return 500.
CREATE FUNCTION num_gt(text, text) RETURNS boolean LANGUAGE plpgsql IMMUTABLE STRICT AS
$$ BEGIN RETURN $1::int > $2::int; END $$;
CREATE OPERATOR #> (LEFTARG = text, RIGHTARG = text, FUNCTION = num_gt);
SELECT count(*) FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = 'size' AND e.val #> '50';
SET pg_refjoinsel.enable = off;
SELECT count(*) FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = 'size' AND e.val #> '50';
RESET pg_refjoinsel.enable;
-- With a restriction estimator that evaluates it on the MCV values the
-- planner itself fails on such an operator, with or without the extension
CREATE OPERATOR #>> (LEFTARG = text, RIGHTARG = text, FUNCTION = num_gt, RESTRICT = scalargtsel);
SELECT count(*) FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = 'size' AND e.val #>> '50';
SET pg_refjoinsel.enable = off;
SELECT count(*) FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.attr = 'size' AND e.val #>> '50';
RESET pg_refjoinsel.enable;
DROP OPERATOR #>> (text, text);
-- A strict function that returns NULL: the operator is not used for the
-- values (no restriction estimator), and the query plans (an earlier
-- version failed with "function ... returned NULL")
CREATE FUNCTION null_gt(text, text) RETURNS boolean LANGUAGE plpgsql IMMUTABLE STRICT AS
$$ BEGIN RETURN NULL; END $$;
CREATE OPERATOR #< (LEFTARG = text, RIGHTARG = text, FUNCTION = null_gt);
DO $$
BEGIN
    PERFORM est('SELECT * FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.val #< ''50''');
    RAISE NOTICE 'planned';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'planning failed: %', regexp_replace(SQLERRM, '[0-9]+', 'N');
END $$;
-- An operator with a polymorphic PL/pgSQL function is not used either (an
-- earlier version failed with "could not determine actual argument type").
-- The planner takes the condition to keep half of eav; F = 0.667 as above:
--   1000 * 301 * 0.667 / 301 = 667
CREATE FUNCTION poly_ne(anyelement, anyelement) RETURNS boolean LANGUAGE plpgsql IMMUTABLE STRICT AS
$$ BEGIN RETURN $1 <> $2; END $$;
CREATE OPERATOR <~> (LEFTARG = anyelement, RIGHTARG = anyelement, FUNCTION = poly_ne);
SELECT est('SELECT * FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.val <~> ''red''::text') AS polymorphic;
-- A volatile operator function is not run while the query is planned (an
-- earlier version ran it once per MCV value tested, side effects included)
CREATE TABLE calls (n int);
CREATE FUNCTION logging_ne(text, text) RETURNS boolean LANGUAGE plpgsql VOLATILE STRICT AS
$$ BEGIN INSERT INTO rjs.calls VALUES (1); RETURN $1 <> $2; END $$;
CREATE OPERATOR <!> (LEFTARG = text, RIGHTARG = text, FUNCTION = logging_ne);
SELECT est('SELECT * FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.val <!> ''red''') IS NOT NULL AS planned;
SELECT count(*) AS calls_while_planning FROM calls;
SET pg_refjoinsel.enable = off;
TRUNCATE calls;
SELECT est('SELECT * FROM eav e JOIN eav_vals v ON e.val = v.v WHERE e.val <!> ''red''') IS NOT NULL AS planned;
SELECT count(*) AS calls_without_extension FROM calls;
RESET pg_refjoinsel.enable;
-- A varchar column: the clause compares it as text, through a relabeling,
-- and is applied to the values.  With three probes: red, green, blue
-- (red found) without the condition; red, green and the first number (both
-- found) with "<> 'blue'"; red and green with the IN list
CREATE TABLE eav_v (id int, val varchar(10)) WITH (autovacuum_enabled = off);
INSERT INTO eav_v SELECT id, val FROM eav;
ANALYZE eav_v;
SET pg_refjoinsel.max_probes = 3;
CALL trace('SELECT * FROM eav_v e JOIN eav_vals v ON e.val = v.v');
CALL trace('SELECT * FROM eav_v e JOIN eav_vals v ON e.val = v.v WHERE e.val <> ''blue''');
CALL trace('SELECT * FROM eav_v e JOIN eav_vals v ON e.val = v.v WHERE e.val IN (''red'', ''green'')');
RESET pg_refjoinsel.max_probes;
SELECT pg_refjoinsel_detach('=(text,text)');

-- More forms that are not applied (all four values probed): a prefix
-- operator, a NULL constant with an operator that is not strict, an array
-- that is not a constant, an array with an operator that is not strict
CREATE FUNCTION is_marker(bytea) RETURNS boolean LANGUAGE plpgsql IMMUTABLE STRICT AS
$$ BEGIN RETURN $1 = k(0); END $$;
CREATE OPERATOR ?! (RIGHTARG = bytea, FUNCTION = is_marker);
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE NOT ?! d.ref');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE ?! d.ref');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <-> NULL::bytea');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <> ALL (ARRAY[k(0), marker()])');
CALL trace('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y WHERE d.ref <-> ALL (ARRAY[k(0)])');

-- On other columns.  docs_k: the marker rows are those of kind 2, the
-- references those of kind 1 (the reviewer's shape); bucket alternates.
CREATE TABLE docs_k (id int, ref bytea, kind int, bucket int) WITH (autovacuum_enabled = off);
INSERT INTO docs_k SELECT id, ref, CASE WHEN ref = k(0) THEN 2 ELSE 1 END, id % 2 FROM docs;
ANALYZE docs_k;
-- kind = 1 removes exactly the marker rows, which the probes have already
-- discounted: the missing mass is subtracted twice.
--   400 * 200 * 0.4 / 200 = 160; the join returns 400 rows.  A documented
--   limitation: the planner takes such conditions to be independent, and
--   so does the extension.
CALL trace('SELECT * FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.kind = 1');
SELECT est('SELECT * FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.kind = 1') AS correlated,
       (SELECT count(*) FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.kind = 1) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.kind = 1') AS standard;
RESET pg_refjoinsel.enable;
-- bucket = 0 keeps half of every value: 500 * 200 * 0.4 / 200 = 200, exact
SELECT est('SELECT * FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.bucket = 0') AS independent,
       (SELECT count(*) FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.bucket = 0) AS actual;
-- kind = 2 keeps only the marker rows: 600 * 200 * 0.4 / 200 = 240, where
-- the join is empty
SELECT est('SELECT * FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.kind = 2') AS anticorrelated,
       (SELECT count(*) FROM docs_k d JOIN refs_b r ON d.ref = r.y WHERE d.kind = 2) AS actual;

--
-- (c) DROP EXTENSION while operators are attached
--
-- A user-defined equality operator, with an operator class that makes
-- indexes usable for it, an index of that class and a view that uses it
CREATE OPERATOR === (LEFTARG = bytea, RIGHTARG = bytea, FUNCTION = byteaeq,
                     COMMUTATOR = ===, RESTRICT = eqsel, JOIN = eqjoinsel, MERGES);
CREATE OPERATOR CLASS same_bytea_ops FOR TYPE bytea USING btree AS
    OPERATOR 1 <, OPERATOR 2 <=, OPERATOR 3 ===, OPERATOR 4 >=, OPERATOR 5 >,
    FUNCTION 1 byteacmp(bytea, bytea);
CREATE UNIQUE INDEX refs_b_same ON refs_b (y same_bytea_ops);
CREATE VIEW docs_refs AS SELECT d.id, r.n FROM docs d JOIN refs_b r ON d.ref === r.y;
SELECT pg_refjoinsel_detach_all();
SELECT pg_refjoinsel_attach('===(bytea,bytea)');
CALL trace('SELECT * FROM docs_refs');
SELECT est('SELECT * FROM docs_refs') AS estimate;
-- Only the user-defined operator is attached.  Without CASCADE the
-- extension is not dropped.
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
\set VERBOSITY default
DROP EXTENSION pg_refjoinsel;
-- With CASCADE the operator goes, and with it everything that needs it:
-- the operator class, the unique index and the view.
DROP EXTENSION pg_refjoinsel CASCADE;
\set VERBOSITY terse
SELECT count(*) AS operators FROM pg_operator WHERE oprname = '===';
SELECT count(*) AS operator_classes FROM pg_opclass WHERE opcname = 'same_bytea_ops';
SELECT indexrelid::regclass FROM pg_index WHERE indrelid = 'refs_b'::regclass ORDER BY 1;
SELECT * FROM docs_refs;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
-- the tables are intact and the built-in operator plans as usual
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y') AS standard;

-- Only built-in operators attached: refused, with and without CASCADE, and
-- nothing is changed
CREATE EXTENSION pg_refjoinsel SCHEMA public;
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
SELECT pg_refjoinsel_attach('=(integer,bigint)');
DROP EXTENSION pg_refjoinsel;
DROP EXTENSION pg_refjoinsel CASCADE;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT est('SELECT * FROM docs d JOIN refs_b r ON d.ref = r.y') AS still_refined;
-- Both kinds attached: refused as a whole, the user-defined operator and
-- its dependants survive
CREATE OPERATOR === (LEFTARG = bytea, RIGHTARG = bytea, FUNCTION = byteaeq,
                     COMMUTATOR = ===, RESTRICT = eqsel, JOIN = eqjoinsel, MERGES);
CREATE VIEW docs_refs AS SELECT d.id, r.n FROM docs d JOIN refs_b r ON d.ref === r.y;
SELECT pg_refjoinsel_attach('===(bytea,bytea)');
DROP EXTENSION pg_refjoinsel CASCADE;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT count(*) FROM docs_refs;
-- in a transaction that drops the user-defined operator first
BEGIN;
DROP OPERATOR === (bytea, bytea) CASCADE;
DROP EXTENSION pg_refjoinsel CASCADE;
ROLLBACK;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- once the built-in operators are detached, CASCADE takes the rest
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_detach('=(bigint,integer)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
DROP EXTENSION pg_refjoinsel CASCADE;
SELECT count(*) AS operators FROM pg_operator WHERE oprname = '===';
SELECT oprrest, oprjoin FROM pg_operator
 WHERE oid IN ('=(bytea,bytea)'::regoperator, '=(integer,bigint)'::regoperator,
               '=(bigint,integer)'::regoperator)
 ORDER BY oid;
-- for the cleanup below
CREATE EXTENSION pg_refjoinsel SCHEMA public;

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
