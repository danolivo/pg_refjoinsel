--
-- planner: attaching must change nothing where the refinement does not
-- apply.  Plans, costs and row estimates of a list of such queries are
-- compared with the operator detached, attached with the join estimator
-- only (nothing may change, extended statistics included), and attached
-- with the restriction estimator too (extended statistics are lost, which
-- the README documents).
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
-- Two tables of 1000 rows without any index: nothing can be probed.
-- a and b take ten values each and are equal in every row.
--
CREATE TABLE t1 (a bytea, b bytea, c int, i int, arr bytea[]) WITH (autovacuum_enabled = off);
INSERT INTO t1 SELECT k(g % 10), k(g % 10), g, g % 10, ARRAY[k(g % 10)] FROM generate_series(1, 1000) g;
CREATE TABLE t2 (a bytea, b bytea, c int) WITH (autovacuum_enabled = off);
INSERT INTO t2 SELECT k(g % 20), k(g), g FROM generate_series(1, 500) g;
CREATE STATISTICS t1_a_b (dependencies, mcv, ndistinct) ON a, b FROM t1;
ANALYZE t1, t2;

CREATE FUNCTION plan_text(query text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    ln text;
    result text := '';
BEGIN
    FOR ln IN EXECUTE 'EXPLAIN ' || query LOOP
        result := result || ln || E'\n';
    END LOOP;
    RETURN result;
END $$;
CREATE TABLE queries (id int GENERATED ALWAYS AS IDENTITY, query text,
                      plan_detached text, plan_attached text, plan_disabled text,
                      rows_detached numeric, rows_attached numeric);
INSERT INTO queries (query) VALUES
    -- restrictions
    ($$SELECT * FROM t1 WHERE a = '\x0001'$$),
    ($$SELECT * FROM t1 WHERE '\x0001' = a$$),
    ($$SELECT * FROM t1 WHERE a = '\x0abc'$$),
    ($$SELECT * FROM t1 WHERE a = NULL$$),
    ($$SELECT * FROM t1 WHERE a <> '\x0001'$$),
    ($$SELECT * FROM t1 WHERE NOT (a = '\x0001')$$),
    ($$SELECT * FROM t1 WHERE a > '\x0001'$$),
    ($$SELECT * FROM t1 WHERE a IS NULL$$),
    ($$SELECT * FROM t1 WHERE a IS DISTINCT FROM '\x0001'$$),
    ($$SELECT * FROM t1 WHERE (a = '\x0001') IS NOT TRUE$$),
    ($$SELECT * FROM t1 WHERE a = b$$),
    ($$SELECT * FROM t1 WHERE a = k(c)$$),
    ($$SELECT * FROM t1 WHERE a = (SELECT min(a) FROM t2)$$),
    ($$SELECT * FROM t1 WHERE a = '\x0001' OR a = '\x0002'$$),
    ($$SELECT * FROM t1 WHERE a = '\x0001' OR b = '\x0002'$$),
    ($$SELECT * FROM t1 WHERE a = '\x0001' AND c < 500$$),
    ($$SELECT * FROM t1 WHERE a IN ('\x0001', '\x0002', '\x0003')$$),
    ($$SELECT * FROM t1 WHERE a NOT IN ('\x0001', '\x0002', '\x0003')$$),
    ($$SELECT * FROM t1 WHERE a = ANY (arr)$$),
    ($$SELECT * FROM t1 WHERE '\x0001' = ANY (arr)$$),
    ($$SELECT * FROM t1 WHERE a = ALL (arr)$$),
    ($$SELECT * FROM t1 WHERE nullif(a, '\x0001') IS NULL$$),
    ($$SELECT * FROM t1 WHERE (a, c) = ('\x0001', 5)$$),
    -- grouping
    ($$SELECT a, count(*) FROM t1 GROUP BY a$$),
    ($$SELECT a, b, count(*) FROM t1 GROUP BY a, b$$),
    ($$SELECT DISTINCT a FROM t1$$),
    ($$SELECT a FROM t1 UNION SELECT a FROM t2$$),
    ($$SELECT a FROM t1 EXCEPT SELECT a FROM t2$$),
    ($$SELECT count(DISTINCT a) FROM t1$$),
    -- joins
    ($$SELECT * FROM t1 JOIN t2 ON t1.a = t2.a$$),
    ($$SELECT * FROM t1 JOIN t2 ON t1.a = t2.b$$),
    ($$SELECT * FROM t1 JOIN t2 ON t1.a = t2.a AND t1.b = t2.b$$),
    ($$SELECT * FROM t1 LEFT JOIN t2 ON t1.a = t2.b$$),
    ($$SELECT * FROM t1 FULL JOIN t2 ON t1.a = t2.b$$),
    ($$SELECT * FROM t1 WHERE EXISTS (SELECT 1 FROM t2 WHERE t1.a = t2.b)$$),
    ($$SELECT * FROM t1 WHERE NOT EXISTS (SELECT 1 FROM t2 WHERE t1.a = t2.b)$$),
    ($$SELECT * FROM t1 WHERE a IN (SELECT b FROM t2)$$),
    ($$SELECT * FROM t1 WHERE a NOT IN (SELECT b FROM t2)$$),
    ($$SELECT * FROM t1 JOIN t2 ON t1.a = t2.a WHERE t2.a = '\x0001'$$),
    ($$SELECT * FROM t1 x JOIN t1 y ON x.a = y.a$$),
    ($$SELECT * FROM t1 JOIN t2 ON t1.a <> t2.b$$),
    ($$SELECT * FROM t1 JOIN t2 ON t1.a = t2.b || '\x'::bytea$$),
    ($$SELECT * FROM t1 JOIN t2 USING (a, b)$$),
    ($$SELECT * FROM t1, LATERAL (SELECT * FROM t2 WHERE t2.b = t1.a OFFSET 0) s$$),
    -- two columns covered by the extended statistics object
    ($$SELECT * FROM t1 WHERE a = '\x0001' AND b = '\x0001'$$),
    ($$SELECT * FROM t1 WHERE a = '\x0001' AND b = '\x0002'$$),
    ($$SELECT * FROM t1 WHERE a IN ('\x0001', '\x0002') AND b IN ('\x0001', '\x0002')$$),
    ($$SELECT * FROM t1 WHERE (a = '\x0001' AND b = '\x0001') OR (a = '\x0002' AND b = '\x0002')$$),
    ($$SELECT * FROM t1 WHERE a = '\x0001' AND b <> '\x0001'$$),
    ($$SELECT * FROM t1 JOIN t2 ON t1.c = t2.c WHERE t1.a = '\x0001' AND t1.b = '\x0001'$$);

UPDATE queries SET plan_detached = plan_text(query), rows_detached = est(query);

--
-- With the join estimator alone nothing changes: plans, costs and row
-- estimates are the same, and extended statistics keep working
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
UPDATE queries SET plan_attached = plan_text(query), rows_attached = est(query);
SELECT count(*) AS queries,
       count(*) FILTER (WHERE plan_attached = plan_detached) AS same_plan_and_costs
  FROM queries;
SELECT query, rows_detached, rows_attached
  FROM queries
 WHERE plan_attached IS DISTINCT FROM plan_detached
 ORDER BY id;
-- every row of t1 has a = b, which the statistics object knows: 100 rows,
-- where the two conditions multiplied would give 10
SELECT est($$SELECT * FROM t1 WHERE a = '\x0001' AND b = '\x0001'$$) AS estimate,
       (SELECT count(*) FROM t1 WHERE a = '\x0001' AND b = '\x0001') AS actual;
-- the trace of all of them: nothing was probed
DO $$
DECLARE
    q text;
BEGIN
    FOR q IN SELECT query FROM queries ORDER BY id LOOP
        CALL trace(q);
    END LOOP;
END $$;

--
-- With the restriction estimator attached, the planner no longer uses
-- extended statistics for clauses with this operator, as the README warns:
-- its "compatible clause" tests recognize an equality by
-- get_oprrest(operator) == F_EQSEL.  These are the queries whose plans
-- change.
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)', with_restrict => true);
UPDATE queries SET plan_attached = plan_text(query), rows_attached = est(query);
SET pg_refjoinsel.enable = off;
UPDATE queries SET plan_disabled = plan_text(query);
RESET pg_refjoinsel.enable;
SELECT count(*) AS queries,
       count(*) FILTER (WHERE plan_attached = plan_detached) AS same_plan_and_costs,
       count(*) FILTER (WHERE plan_disabled = plan_attached) AS enable_makes_no_difference
  FROM queries;
SELECT query, rows_detached, rows_attached
  FROM queries
 WHERE plan_attached IS DISTINCT FROM plan_detached
 ORDER BY id;
-- detaching brings them back
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
UPDATE queries SET plan_attached = plan_text(query);
SELECT count(*) FILTER (WHERE plan_attached = plan_detached) AS same_plan_and_costs FROM queries;

--
-- The same with integer columns and a cross-type operator
--
CREATE TABLE t3 (i int, j int) WITH (autovacuum_enabled = off);
INSERT INTO t3 SELECT g % 10, g % 10 FROM generate_series(1, 1000) g;
CREATE STATISTICS t3_i_j (dependencies) ON i, j FROM t3;
ANALYZE t3;
TRUNCATE queries;
INSERT INTO queries (query) VALUES
    ($$SELECT * FROM t3 WHERE i = 1$$),
    ($$SELECT * FROM t3 WHERE i = 1::bigint$$),
    ($$SELECT * FROM t3 WHERE i IN (1, 2, 3)$$),
    ($$SELECT * FROM t3 WHERE i = ANY ('{1,2,3}'::bigint[])$$),
    ($$SELECT * FROM t3 WHERE i <> ALL ('{1,2,3}'::bigint[])$$),
    ($$SELECT * FROM t3 WHERE i = 1 AND j = 1$$),
    ($$SELECT * FROM t3 WHERE i = 1::bigint AND j = 1::bigint$$),
    ($$SELECT * FROM t3 x JOIN t3 y ON x.i = y.j$$),
    ($$SELECT * FROM t3 x JOIN t3 y ON x.i = y.j::bigint$$);
UPDATE queries SET plan_detached = plan_text(query), rows_detached = est(query);
SELECT pg_refjoinsel_attach('=(integer,integer)');
SELECT pg_refjoinsel_attach('=(integer,bigint)');
UPDATE queries SET plan_attached = plan_text(query), rows_attached = est(query);
SELECT count(*) AS queries,
       count(*) FILTER (WHERE plan_attached = plan_detached) AS same_plan_and_costs
  FROM queries;
SELECT pg_refjoinsel_attach('=(integer,integer)', true);
SELECT pg_refjoinsel_attach('=(integer,bigint)', true);
UPDATE queries SET plan_attached = plan_text(query), rows_attached = est(query);
-- Besides the extended statistics, an IN list compared with a cross-type
-- operator is estimated differently: scalararraysel() sums the
-- probabilities of the list elements only for the default equality operator
-- of the type or for an operator whose restriction estimator is eqsel; for
-- "int4 = int8" with our estimator it combines them as independent events,
-- 1 - 0.9^3 = 0.271 instead of 0.3, as the README says.
SELECT query, rows_detached, rows_attached
  FROM queries
 WHERE plan_attached IS DISTINCT FROM plan_detached
 ORDER BY id;
SELECT pg_refjoinsel_detach_all();

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
