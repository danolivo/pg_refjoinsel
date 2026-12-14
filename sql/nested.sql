--
-- nested: planning inside planning, and failures in the middle of the
-- probes.  Functions evaluated at plan time that run joins themselves, an
-- index comparison function that fails, sleeps until the statement times
-- out, or runs a query of its own, planning in a parallel worker, and
-- planning in subtransactions that are rolled back.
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
SELECT pg_refjoinsel_attach('=(integer,integer)');
--
-- fact.x / dim.y: bytea, the usual "found some" pair.
-- ifact.x / idim.y: the same with integers, where idim.y is indexed with an
-- operator class whose comparison function misbehaves on request:
--   SET rjs.cmp = 'error'   it raises an error
--   SET rjs.cmp = 'sleep'   it sleeps for a second, once
--   SET rjs.cmp = 'query'   it runs a join of fact and dim, once
--
CREATE TABLE fact (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT g, k(CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2 WHEN g <= 850 THEN 3 ELSE g + 150 END)
      FROM generate_series(1, 1000) g;
CREATE TABLE dim (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim VALUES (k(1), 1), (k(3), 3);
INSERT INTO dim SELECT k(1000 + g), g FROM generate_series(1, 198) g;
CREATE TABLE ifact (id int, x int) WITH (autovacuum_enabled = off);
INSERT INTO ifact
    SELECT g, CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2 WHEN g <= 850 THEN 3 ELSE g + 150 END
      FROM generate_series(1, 1000) g;
CREATE TABLE idim (y int, n int) WITH (autovacuum_enabled = off);
INSERT INTO idim VALUES (1, 1), (3, 3);
INSERT INTO idim SELECT 1000 + g, g FROM generate_series(1, 198) g;
ANALYZE fact, dim, ifact, idim;
CREATE FUNCTION moody_cmp(a int, b int) RETURNS int
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    mode text := current_setting('rjs.cmp', true);
    n bigint;
BEGIN
    IF mode = 'error' THEN
        RAISE EXCEPTION 'comparison of % and % failed on purpose', a, b;
    ELSIF mode = 'sleep' THEN
        PERFORM set_config('rjs.cmp', 'off', false);
        PERFORM pg_sleep(1);
    ELSIF mode = 'query' THEN
        PERFORM set_config('rjs.cmp', 'off', false);
        SELECT count(*) INTO n FROM rjs.fact f JOIN rjs.dim d ON f.x = d.y;
        RAISE NOTICE 'query inside a comparison: % rows', n;
    END IF;
    RETURN btint4cmp(a, b);
END $$;
CREATE OPERATOR CLASS moody_int_ops FOR TYPE int USING btree AS
    OPERATOR 1 <, OPERATOR 2 <=, OPERATOR 3 =, OPERATOR 4 >=, OPERATOR 5 >,
    FUNCTION 1 moody_cmp(int, int);
CREATE INDEX idim_y ON idim (y moody_int_ops);
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
SELECT est('SELECT * FROM ifact f JOIN idim d ON f.x = d.y') AS ints;

--
-- Functions that run a join while another statement is being planned
--
-- (dynamic SQL, so that the join is planned at every call)
CREATE FUNCTION joined_const() RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    n int;
BEGIN
    EXECUTE 'SELECT count(*) FROM rjs.fact f JOIN rjs.dim d ON f.x = d.y' INTO n;
    RETURN n;
END $$;
CREATE FUNCTION joined_stable() RETURNS int LANGUAGE plpgsql STABLE AS $$
DECLARE
    n int;
BEGIN
    EXECUTE 'SELECT count(*) FROM rjs.ifact f JOIN rjs.idim d ON f.x = d.y' INTO n;
    RETURN n;
END $$;
-- an immutable function is folded to a constant before the joins are
-- planned: its join is traced first
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y WHERE f.id < joined_const()');
-- a stable function is executed when the restriction is estimated, in the
-- middle of the planning of the outer statement; both use the same pair
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y WHERE f.id < joined_stable()');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE f.id < joined_stable() AND d.n < joined_const()');
-- the estimates are those of the plain statements
--   ifact.id < 700 keeps 699 rows; 699 * 200 * 0.0035 = 489.3
-- (the join returns 400 rows: the condition removes k(3), which was found)
SELECT joined_stable() AS bound,
       est('SELECT * FROM ifact f JOIN idim d ON f.x = d.y WHERE f.id < joined_stable()') AS estimate,
       (SELECT count(*) FROM ifact f JOIN idim d ON f.x = d.y WHERE f.id < 700) AS actual;
-- a function in the select list plans its join at every execution
SET pg_refjoinsel.trace = on;
SELECT sum(joined_stable()) FROM generate_series(1, 3);
RESET pg_refjoinsel.trace;

--
-- An error in the middle of the probes
--
SET rjs.cmp = 'error';
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
SELECT count(*) FROM ifact f JOIN idim d ON f.x = d.y;
-- other statements are not affected
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
-- nor is the same statement afterwards
RESET rjs.cmp;
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
SELECT count(*) FROM ifact f JOIN idim d ON f.x = d.y;
-- in a transaction, with a savepoint
BEGIN;
SAVEPOINT s;
SET LOCAL rjs.cmp = 'error';
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
ROLLBACK TO s;
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
COMMIT;
-- caught in PL/pgSQL, many times in one statement, then committed
SET pg_refjoinsel.trace = on;
DO $$
DECLARE
    failures int := 0;
    n numeric;
BEGIN
    FOR i IN 1 .. 20 LOOP
        BEGIN
            PERFORM set_config('rjs.cmp', CASE WHEN i % 2 = 0 THEN 'error' ELSE 'off' END, false);
            n := est('SELECT * FROM ifact f JOIN idim d ON f.x = d.y WHERE f.id > ' || i);
        EXCEPTION WHEN raise_exception THEN
            failures := failures + 1;
        END;
    END LOOP;
    PERFORM set_config('rjs.cmp', 'off', false);
    RAISE NOTICE '% failures, last estimate %', failures, n;
    -- the caches of the failed statements went away with their memory
    RAISE NOTICE 'caches left: %',
        (SELECT count(*) FROM pg_backend_memory_contexts WHERE name = 'pg_refjoinsel cache');
END $$;
RESET pg_refjoinsel.trace;
-- an error in a nested statement, while the outer one is being planned
CREATE FUNCTION failing_stable() RETURNS int LANGUAGE plpgsql STABLE AS $$
DECLARE
    n int;
BEGIN
    PERFORM set_config('rjs.cmp', 'error', true);
    EXECUTE 'SELECT count(*) FROM rjs.ifact f JOIN rjs.idim d ON f.x = d.y' INTO n;
    RETURN n;
END $$;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE f.id < failing_stable()');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');

--
-- A statement timeout in the middle of the probes.  The comparison runs
-- under a buffer lock, where interrupts are held off, so the timeout takes
-- effect at the next check for interrupts after the first comparison.
--
SET rjs.cmp = 'sleep';
SET statement_timeout = '200ms';
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
RESET statement_timeout;
RESET rjs.cmp;
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');

--
-- A query that is planned and executed inside an index comparison, that
-- is, while the probes of the outer statement have an index scan open
--
SET rjs.cmp = 'query';
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
SELECT est('SELECT * FROM ifact f JOIN idim d ON f.x = d.y') AS ints;
-- and one that probes the very same index
CREATE OR REPLACE FUNCTION moody_cmp(a int, b int) RETURNS int
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    n bigint;
BEGIN
    IF current_setting('rjs.cmp', true) = 'query' THEN
        PERFORM set_config('rjs.cmp', 'off', false);
        EXECUTE 'SELECT count(*) FROM rjs.ifact f JOIN rjs.idim d ON f.x = d.y WHERE f.id < 10' INTO n;
        RAISE NOTICE 'query inside a comparison: % rows', n;
    END IF;
    RETURN btint4cmp(a, b);
END $$;
SET rjs.cmp = 'query';
CALL trace('SELECT * FROM ifact f JOIN idim d ON f.x = d.y');
RESET rjs.cmp;

--
-- Planning in a parallel worker
--
CREATE FUNCTION est_in_worker(query text) RETURNS numeric
LANGUAGE plpgsql PARALLEL SAFE SET pg_refjoinsel.trace = on AS $$
DECLARE
    plan json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
    RETURN (plan->0->'Plan'->>'Plan Rows')::numeric;
END $$;
SET debug_parallel_query = on;
SET max_parallel_workers_per_gather = 2;
SELECT est_in_worker('SELECT * FROM rjs.fact f JOIN rjs.dim d ON f.x = d.y') AS in_worker;
SELECT est_in_worker('SELECT * FROM rjs.ifact f JOIN rjs.idim d ON f.x = d.y') AS in_worker;
RESET debug_parallel_query;
RESET max_parallel_workers_per_gather;

DROP OPERATOR CLASS moody_int_ops USING btree CASCADE;
DROP OPERATOR FAMILY moody_int_ops USING btree;
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_detach('=(integer,integer)');

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
