--
-- cache: the result of the probes is computed once per pair of columns and
-- per planned statement, however often the planner estimates the clause.
-- Seen through the trace: one line per pair.  Covers many joins, subqueries,
-- CTEs, set operations, self-joins, GEQO, data-modifying statements,
-- prepared statements, PL/pgSQL, cursors and parallel plans.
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
-- fact has three reference columns with the same distribution (k(1) 400
-- rows, k(2) 300, k(3) 150, 150 unique values); each dim_N has 200 unique
-- keys with k(1) .. k(N) among them.
--
CREATE TABLE fact (id int, a bytea, b bytea, c bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT g, k(n), k(n), k(n)
      FROM (SELECT g, CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2
                           WHEN g <= 850 THEN 3 ELSE g + 150 END AS n
              FROM generate_series(1, 1000) g) s;
CREATE TABLE dim_1 (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
CREATE TABLE dim_2 (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
CREATE TABLE dim_3 (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim_1 SELECT k(g), g FROM generate_series(1, 1) g;
INSERT INTO dim_2 SELECT k(g), g FROM generate_series(1, 2) g;
INSERT INTO dim_3 SELECT k(g), g FROM generate_series(1, 3) g;
INSERT INTO dim_1 SELECT k(1000 + g), g FROM generate_series(1, 199) g;
INSERT INTO dim_2 SELECT k(1000 + g), g FROM generate_series(1, 198) g;
INSERT INTO dim_3 SELECT k(1000 + g), g FROM generate_series(1, 197) g;
-- a second index on each, so that there are plenty of paths to cost
CREATE INDEX dim_1_y_n ON dim_1 (y, n);
CREATE INDEX dim_2_n_y ON dim_2 (n, y);
CREATE INDEX fact_a ON fact (a);
CREATE INDEX fact_b ON fact (b);
ANALYZE fact, dim_1, dim_2, dim_3;

--
-- One line per pair, however many join methods and paths are considered
--
CALL trace('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y ORDER BY d.y LIMIT 3');
CALL trace('SELECT d.n, count(*) FROM fact f JOIN dim_1 d ON f.a = d.y WHERE f.id < 500 GROUP BY d.n ORDER BY 2');
-- the same clause written twice, and in both directions
CALL trace('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y AND d.y = f.a AND f.a = d.y');
-- three dimensions: three pairs
CALL trace('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y');
CALL trace('SELECT * FROM fact f LEFT JOIN dim_1 d1 ON f.a = d1.y LEFT JOIN dim_2 d2 ON f.b = d2.y LEFT JOIN dim_3 d3 ON f.c = d3.y');
CALL trace('SELECT * FROM dim_3 d3, dim_2 d2, dim_1 d1, fact f WHERE d1.y = f.a AND d2.y = f.b AND d3.y = f.c');
-- One fact column joined to two dimensions.  The three columns are in one
-- equivalence class; the planner considers every pair, and none is refined
-- (see the eclass test).
CALL trace('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.a = d2.y');
-- two columns of the fact table against one dimension column
CALL trace('SELECT * FROM fact f JOIN dim_3 d ON f.a = d.y AND f.b = d.y');
-- the estimates multiply as usual:
--   dim_1 alone: (0.4 + 0.15) / 200 * 200000   = 550
--   dim_2 alone: (0.7 + 0.15) / 200 * 200000   = 850
--   dim_3 alone: (0.85 + 0.15) / 200 * 200000  = 1000
--   all three, for the 500 rows of fact with id <= 500:
--                0.00275 * 0.00425 * 0.005 * 500 * 200^3 = 233.75
--   The join returns 400 rows: the condition keeps k(1) and 100 rows of
--   k(2), so the values that were not found are partly removed twice.
SELECT est('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y') AS dim_1,
       est('SELECT * FROM fact f JOIN dim_2 d ON f.b = d.y') AS dim_2,
       est('SELECT * FROM fact f JOIN dim_3 d ON f.c = d.y') AS dim_3,
       est('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y WHERE f.id <= 500') AS all_three;
SELECT count(*) AS all_three_actual
  FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y WHERE f.id <= 500;

--
-- The same tables under several aliases: every pair of aliases is a pair
--
CALL trace('SELECT * FROM fact f1 JOIN dim_1 d1 ON f1.a = d1.y JOIN fact f2 ON f1.id = f2.id JOIN dim_1 d2 ON f2.a = d2.y');
-- self-joins: an MCV list on both sides, or on neither
CALL trace('SELECT * FROM fact f1 JOIN fact f2 ON f1.a = f2.a');
CALL trace('SELECT * FROM fact f1 JOIN fact f2 ON f1.a = f2.b');
CALL trace('SELECT * FROM dim_1 d1 JOIN dim_2 d2 ON d1.y = d2.y');
-- a self-join on a unique key is removed by the planner: no clause is left
CALL trace('SELECT * FROM dim_1 d1 JOIN dim_1 d2 ON d1.y = d2.y');
-- so is a left join to a unique key that nothing else refers to
CALL trace('SELECT f.* FROM fact f LEFT JOIN dim_3 d ON f.a = d.y');

--
-- Subqueries.  A subquery that is planned on its own has its own pairs.
--
-- pulled up: one planner run, one pair
CALL trace('SELECT * FROM fact f JOIN (SELECT * FROM dim_1 WHERE n > 0) d ON f.a = d.y');
CALL trace('SELECT * FROM (SELECT * FROM fact WHERE id > 0) f JOIN (SELECT y FROM dim_1) d ON f.a = d.y');
-- not pulled up: the join inside is traced, the join to its output is not a
-- join of two tables
CALL trace('SELECT * FROM (SELECT f.id, d.y FROM fact f JOIN dim_1 d ON f.a = d.y OFFSET 0) s JOIN dim_2 d2 ON s.y = d2.y');
CALL trace('SELECT * FROM fact f JOIN (SELECT y FROM dim_1 OFFSET 0) d ON f.a = d.y');
CALL trace('SELECT * FROM fact f JOIN (SELECT DISTINCT y FROM dim_1) d ON f.a = d.y');
CALL trace('SELECT * FROM fact f JOIN (SELECT y, count(*) FROM dim_1 GROUP BY y) d ON f.a = d.y');
CALL trace('SELECT * FROM (SELECT a, count(*) FROM fact GROUP BY a) f JOIN dim_1 d ON f.a = d.y');
-- the same pair in the outer query and in a subquery: once each
CALL trace('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y WHERE f.id IN (SELECT f2.id FROM fact f2 JOIN dim_1 d2 ON f2.a = d2.y OFFSET 0)');
CALL trace('SELECT *, (SELECT count(*) FROM fact f2 JOIN dim_2 d2 ON f2.b = d2.y) FROM fact f JOIN dim_1 d ON f.a = d.y');
-- a correlated subquery compares with a parameter, not with a column
CALL trace('SELECT *, (SELECT n FROM dim_1 d WHERE d.y = f.a) FROM fact f');
CALL trace('SELECT * FROM fact f WHERE f.id = (SELECT max(n) FROM dim_1 d WHERE d.y = f.a)');
-- LATERAL: pulled up, and not
CALL trace('SELECT * FROM fact f, LATERAL (SELECT * FROM dim_1 d WHERE d.y = f.a) s');
CALL trace('SELECT * FROM fact f, LATERAL (SELECT * FROM dim_1 d WHERE d.y = f.a OFFSET 0) s');
CALL trace('SELECT * FROM fact f LEFT JOIN LATERAL (SELECT * FROM dim_1 d WHERE d.y = f.a LIMIT 1) s ON true');

--
-- CTEs
--
CALL trace('WITH d AS (SELECT * FROM dim_1) SELECT * FROM fact f JOIN d ON f.a = d.y');
CALL trace('WITH d AS MATERIALIZED (SELECT * FROM dim_1) SELECT * FROM fact f JOIN d ON f.a = d.y');
CALL trace('WITH j AS MATERIALIZED (SELECT f.id, d.n FROM fact f JOIN dim_1 d ON f.a = d.y) SELECT * FROM j j1 JOIN j j2 USING (id)');
CALL trace('WITH j AS (SELECT f.id, d.n FROM fact f JOIN dim_1 d ON f.a = d.y) SELECT * FROM j j1 JOIN j j2 USING (id)');
CALL trace('WITH RECURSIVE r AS (SELECT y, n FROM dim_1 WHERE n = 1 UNION ALL SELECT d.y, d.n + 1 FROM r JOIN fact f ON f.a = r.y JOIN dim_1 d ON d.y = f.b WHERE d.n < 3) SELECT * FROM r');
CALL trace('WITH del AS (DELETE FROM dim_3 d USING fact f WHERE f.c = d.y AND f.id < 0 RETURNING d.*) SELECT * FROM del JOIN fact f ON f.a = del.y');

--
-- Set operations
--
CALL trace('SELECT f.id FROM fact f JOIN dim_1 d ON f.a = d.y UNION ALL SELECT f.id FROM fact f JOIN dim_2 d ON f.b = d.y');
CALL trace('SELECT f.id FROM fact f JOIN dim_1 d ON f.a = d.y UNION SELECT f.id FROM fact f JOIN dim_1 d ON f.a = d.y');
CALL trace('SELECT f.id FROM fact f JOIN dim_1 d ON f.a = d.y EXCEPT SELECT f.id FROM fact f JOIN dim_1 d ON f.a = d.y');
-- a join to a UNION ALL subquery is a join to an append relation
CALL trace('SELECT * FROM fact f JOIN (SELECT y FROM dim_1 UNION ALL SELECT y FROM dim_2) d ON f.a = d.y');
CALL trace('SELECT * FROM (SELECT a FROM fact UNION ALL SELECT b FROM fact) f JOIN dim_1 d ON f.a = d.y');

--
-- Many tables, planned by exhaustive search and by GEQO
--
CREATE TABLE link (id int PRIMARY KEY, next_id int) WITH (autovacuum_enabled = off);
INSERT INTO link SELECT g, g % 1000 + 1 FROM generate_series(1, 1000) g;
ANALYZE link;
CALL trace('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y JOIN link l1 ON l1.id = f.id JOIN link l2 ON l2.id = l1.next_id JOIN link l3 ON l3.id = l2.next_id JOIN link l4 ON l4.id = l3.next_id');
SELECT est('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y JOIN link l1 ON l1.id = f.id JOIN link l2 ON l2.id = l1.next_id JOIN link l3 ON l3.id = l2.next_id JOIN link l4 ON l4.id = l3.next_id WHERE f.id <= 500') AS exhaustive;
SET geqo_threshold = 2;
SHOW geqo;
CALL trace('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y JOIN link l1 ON l1.id = f.id JOIN link l2 ON l2.id = l1.next_id JOIN link l3 ON l3.id = l2.next_id JOIN link l4 ON l4.id = l3.next_id');
SELECT est('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y JOIN link l1 ON l1.id = f.id JOIN link l2 ON l2.id = l1.next_id JOIN link l3 ON l3.id = l2.next_id JOIN link l4 ON l4.id = l3.next_id WHERE f.id <= 500') AS geqo;
CALL trace('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.a = d2.y JOIN dim_3 d3 ON f.a = d3.y');
SET geqo_effort = 10;
SET geqo_seed = 0.5;
CALL trace('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y JOIN link l1 ON l1.id = f.id JOIN link l2 ON l2.id = l1.next_id JOIN link l3 ON l3.id = l2.next_id JOIN link l4 ON l4.id = l3.next_id');
SELECT count(*) FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y JOIN link l1 ON l1.id = f.id JOIN link l2 ON l2.id = l1.next_id JOIN link l3 ON l3.id = l2.next_id JOIN link l4 ON l4.id = l3.next_id;
RESET geqo_threshold;
RESET geqo_effort;
RESET geqo_seed;
-- a join order fixed by the query
SET join_collapse_limit = 1;
CALL trace('SELECT * FROM fact f JOIN dim_1 d1 ON f.a = d1.y JOIN dim_2 d2 ON f.b = d2.y JOIN dim_3 d3 ON f.c = d3.y');
RESET join_collapse_limit;

--
-- Statements other than SELECT
--
SET pg_refjoinsel.trace = on;
BEGIN;
INSERT INTO link SELECT -f.id, d.n FROM fact f JOIN dim_1 d ON f.a = d.y WHERE f.id < 3;
UPDATE dim_1 d SET n = d.n FROM fact f WHERE f.a = d.y AND f.id < 3;
UPDATE fact f SET id = f.id FROM dim_1 d WHERE f.a = d.y AND d.n < 0;
DELETE FROM dim_1 d USING fact f WHERE f.a = d.y AND f.id < 0;
MERGE INTO dim_1 d USING fact f ON f.a = d.y AND f.id < 0
    WHEN MATCHED THEN UPDATE SET n = d.n
    WHEN NOT MATCHED THEN DO NOTHING;
CREATE TABLE joined AS SELECT f.id, d.n FROM fact f JOIN dim_1 d ON f.a = d.y;
CREATE MATERIALIZED VIEW joined_mv AS SELECT f.id, d.n FROM fact f JOIN dim_1 d ON f.a = d.y;
REFRESH MATERIALIZED VIEW joined_mv;
SELECT count(*) FROM joined;
-- defining a view, a rule or a function plans nothing
CREATE VIEW joined_v AS SELECT f.id, d.n FROM fact f JOIN dim_1 d ON f.a = d.y;
CREATE FUNCTION joined_count() RETURNS bigint LANGUAGE sql STABLE
    RETURN (SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y);
-- using them does
SELECT count(*) FROM joined_v;
SELECT joined_count();
-- EXPLAIN ANALYZE plans once
DO $$
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, BUFFERS OFF) SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y';
END $$;
-- a cursor is planned when it is declared
DECLARE cur CURSOR FOR SELECT f.id FROM fact f JOIN dim_1 d ON f.a = d.y ORDER BY f.id;
FETCH 2 FROM cur;
FETCH 2 FROM cur;
CLOSE cur;
ROLLBACK;

--
-- Prepared statements
--
-- without parameters: planned once
PREPARE q0 AS SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y;
EXECUTE q0;
EXECUTE q0;
-- with a parameter: five custom plans, then the generic plan is built and
-- kept; nothing is probed any more
PREPARE q1(int) AS SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y WHERE f.id > $1;
EXECUTE q1(0);
EXECUTE q1(0);
EXECUTE q1(0);
EXECUTE q1(0);
EXECUTE q1(0);
EXECUTE q1(0);
EXECUTE q1(0);
EXECUTE q1(0);
-- forced custom plans: every execution probes
SET plan_cache_mode = force_custom_plan;
EXECUTE q1(0);
EXECUTE q1(0);
-- forced generic plan: the one built above is still there
SET plan_cache_mode = force_generic_plan;
EXECUTE q1(0);
EXECUTE q1(0);
-- a new index invalidates it, and so does dropping one
CREATE INDEX dim_1_n ON dim_1 (n);
EXECUTE q1(0);
DROP INDEX dim_1_n;
EXECUTE q1(0);
-- a cached generic plan keeps the estimate it was built with, whatever
-- happens to the data and to the parameters afterwards
SET pg_refjoinsel.trace = off;
PREPARE q2 AS SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y;
CREATE FUNCTION est_execute(stmt text) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE
    plan json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE ' || stmt INTO plan;
    RETURN (plan->0->'Plan'->>'Plan Rows')::numeric;
END $$;
SELECT est_execute('q2') AS before;
SET pg_refjoinsel.tail = containment;
SET pg_refjoinsel.max_probes = 0;
SELECT est_execute('q2') AS cached;
RESET pg_refjoinsel.tail;
RESET pg_refjoinsel.max_probes;
RESET plan_cache_mode;
DEALLOCATE ALL;
SET pg_refjoinsel.trace = on;

--
-- PL/pgSQL
--
-- a static statement without parameters is planned at the first call
CREATE FUNCTION count_joined() RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    result bigint;
BEGIN
    SELECT count(*) INTO result FROM fact f JOIN dim_1 d ON f.a = d.y;
    RETURN result;
END $$;
SELECT count_joined();
SELECT count_joined();
SELECT sum(count_joined()) FROM generate_series(1, 20);
-- with a parameter: five custom plans, the generic plan, then nothing
CREATE FUNCTION count_joined(lo int) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    result bigint;
BEGIN
    SELECT count(*) INTO result FROM fact f JOIN dim_1 d ON f.a = d.y WHERE f.id > lo;
    RETURN result;
END $$;
SELECT sum(count_joined(g)) FROM generate_series(1, 20) g;
SELECT sum(count_joined(g)) FROM generate_series(1, 20) g;
-- dynamic SQL is planned at every execution
CREATE FUNCTION count_joined_dynamic(times int) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    result bigint;
    total bigint := 0;
BEGIN
    FOR i IN 1 .. times LOOP
        EXECUTE 'SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y' INTO result;
        total := total + result;
    END LOOP;
    RETURN total;
END $$;
SELECT count_joined_dynamic(3);
-- many plannings in one statement, quietly: the caches of finished
-- plannings must not pile up or get in each other's way
SET pg_refjoinsel.trace = off;
SELECT count_joined_dynamic(300);
DO $$
DECLARE
    n numeric;
BEGIN
    FOR i IN 1 .. 200 LOOP
        n := est('SELECT * FROM fact f JOIN dim_' || (i % 3 + 1) || ' d ON f.a = d.y');
        IF n NOT IN (550, 850, 1000) THEN
            RAISE EXCEPTION 'unexpected estimate %', n;
        END IF;
    END LOOP;
END $$;
-- an error in the middle of a function, caught, and planning goes on
DO $$
DECLARE
    n numeric;
BEGIN
    FOR i IN 1 .. 5 LOOP
        BEGIN
            n := est('SELECT 1 / (count(*) - count(*)) FROM fact f JOIN dim_1 d ON f.a = d.y');
            EXECUTE 'SELECT 1 / (count(*) - count(*)) FROM fact f JOIN dim_1 d ON f.a = d.y';
        EXCEPTION WHEN division_by_zero THEN
            n := est('SELECT * FROM fact f JOIN dim_2 d ON f.a = d.y');
        END;
    END LOOP;
    RAISE NOTICE 'last estimate %', n;
END $$;
RESET pg_refjoinsel.trace;

--
-- Parallel plans: the leader plans, the workers probe nothing
--
SET max_parallel_workers_per_gather = 2;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET min_parallel_index_scan_size = 0;
SET pg_refjoinsel.trace = on;
SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y;
SET debug_parallel_query = on;
SELECT count(*) FROM fact f JOIN dim_2 d ON f.a = d.y;
RESET debug_parallel_query;
RESET pg_refjoinsel.trace;
SELECT est('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y') AS parallel_settings;
RESET max_parallel_workers_per_gather;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
RESET min_parallel_index_scan_size;

--
-- The cache lives in a child of the memory context that holds the state of
-- the planner run, and goes away with it: nothing is left behind after a
-- statement, however many statements were planned inside it
--
CREATE FUNCTION live_caches() RETURNS bigint LANGUAGE sql VOLATILE AS
$$ SELECT count(*) FROM pg_backend_memory_contexts WHERE name = 'pg_refjoinsel cache' $$;
SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y;
SELECT live_caches();
-- dynamic and static statements of a PL/pgSQL loop
DO $$
DECLARE
    n bigint;
    most bigint := 0;
BEGIN
    FOR i IN 1 .. 300 LOOP
        EXECUTE 'SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y WHERE f.id > ' || i INTO n;
        most := greatest(most, live_caches());
        SELECT count(*) INTO n FROM fact f JOIN dim_2 d ON f.a = d.y WHERE f.id > i;
        most := greatest(most, live_caches());
    END LOOP;
    RAISE NOTICE 'caches alive between the statements of the loop: %', most;
END $$;
-- a function that plans a join at every call, called for every row; a few
-- caches may be alive while the statement runs, but not one per call
CREATE FUNCTION joined_above(i int) RETURNS bigint LANGUAGE sql VOLATILE AS
$$ SELECT count(*) FROM rjs.fact f JOIN rjs.dim_1 d ON f.a = d.y WHERE f.id > i $$;
CREATE FUNCTION joined_above_dynamic(i int) RETURNS bigint LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    n bigint;
BEGIN
    EXECUTE 'SELECT count(*) FROM rjs.fact f JOIN rjs.dim_1 d ON f.a = d.y WHERE f.id > ' || i INTO n;
    RETURN n;
END $$;
SET plan_cache_mode = force_custom_plan;
SELECT count(*) AS calls, max(alive) < 5 AS few_caches_alive
  FROM (SELECT joined_above(g), joined_above_dynamic(g), live_caches() AS alive
          FROM generate_series(1, 300) g) s;
RESET plan_cache_mode;
SELECT live_caches();
-- open cursors and prepared statements keep nothing either
BEGIN;
DECLARE cur_1 CURSOR FOR SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y;
DECLARE cur_2 CURSOR WITH HOLD FOR SELECT * FROM fact f JOIN dim_2 d ON f.a = d.y;
PREPARE prep AS SELECT count(*) FROM fact f JOIN dim_1 d ON f.a = d.y WHERE f.id > $1;
EXECUTE prep(1);
SELECT live_caches();
COMMIT;
SELECT live_caches();
CLOSE cur_2;
DEALLOCATE prep;
-- subtransactions that are rolled back after planning
DO $$
DECLARE
    n numeric;
BEGIN
    FOR i IN 1 .. 50 LOOP
        BEGIN
            n := est('SELECT * FROM fact f JOIN dim_1 d ON f.a = d.y JOIN dim_2 e ON f.a = e.y WHERE f.id > ' || i);
            PERFORM 1 / (i - i);
        EXCEPTION WHEN division_by_zero THEN
            NULL;
        END;
    END LOOP;
    RAISE NOTICE 'caches alive after 50 subtransactions rolled back: %', live_caches();
END $$;

SELECT pg_refjoinsel_detach('=(bytea,bytea)');

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
