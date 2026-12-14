--
-- security: what an unprivileged role can make the planner look up.  The
-- probes read an index of one table with values of another, at planning
-- time, before the executor checks any privilege; their outcome shows in
-- the trace and in the row estimates.  The refinement must therefore apply
-- only when the role may read both columns in full.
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
CREATE ROLE regress_rjs_alice;
CREATE ROLE regress_rjs_bob;
GRANT USAGE ON SCHEMA rjs TO regress_rjs_alice, regress_rjs_bob;
GRANT CREATE ON SCHEMA rjs TO regress_rjs_alice;
--
-- fact.x: k(1) 400 rows, k(2) 300, k(3) 150, 150 unique values (MCV list);
-- dim.y: 200 unique keys with k(1) and k(3), without k(2).
--
CREATE TABLE fact (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT g, k(CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2 WHEN g <= 850 THEN 3 ELSE g + 150 END)
      FROM generate_series(1, 1000) g;
CREATE TABLE dim (y bytea PRIMARY KEY, n int, secret text) WITH (autovacuum_enabled = off);
INSERT INTO dim VALUES (k(1), 1, 's'), (k(3), 3, 's');
INSERT INTO dim SELECT k(1000 + g), g, 's' FROM generate_series(1, 198) g;
ANALYZE fact, dim;

--
-- Table privileges
--
-- none at all
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
RESET SESSION AUTHORIZATION;
-- on one of the tables only
GRANT SELECT ON fact TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
RESET SESSION AUTHORIZATION;
REVOKE SELECT ON fact FROM regress_rjs_alice;
GRANT SELECT ON dim TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
RESET SESSION AUTHORIZATION;
-- on both
GRANT SELECT ON fact TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y') AS both_tables;
RESET SESSION AUTHORIZATION;
REVOKE SELECT ON fact, dim FROM regress_rjs_alice;
-- privileges other than SELECT do not count
GRANT INSERT, UPDATE, DELETE ON fact, dim TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('DELETE FROM dim d USING fact f WHERE f.x = d.y');
RESET SESSION AUTHORIZATION;
REVOKE ALL ON fact, dim FROM regress_rjs_alice;
-- through a role the user is a member of
GRANT SELECT ON fact, dim TO regress_rjs_bob;
GRANT regress_rjs_bob TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
RESET SESSION AUTHORIZATION;
REVOKE regress_rjs_bob FROM regress_rjs_alice;
REVOKE SELECT ON fact, dim FROM regress_rjs_bob;

--
-- Column privileges
--
-- on the join columns only: enough
GRANT SELECT (x) ON fact TO regress_rjs_alice;
GRANT SELECT (y) ON dim TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT f.x FROM fact f JOIN dim d ON f.x = d.y');
SELECT est('SELECT f.x FROM fact f JOIN dim d ON f.x = d.y') AS join_columns;
RESET SESSION AUTHORIZATION;
-- on other columns only: not enough
REVOKE SELECT (y) ON dim FROM regress_rjs_alice;
GRANT SELECT (n) ON dim TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT f.x FROM fact f JOIN dim d ON f.x = d.y');
RESET SESSION AUTHORIZATION;
REVOKE SELECT (n) ON dim FROM regress_rjs_alice;
GRANT SELECT (y) ON dim TO regress_rjs_alice;
REVOKE SELECT (x) ON fact FROM regress_rjs_alice;
GRANT SELECT (id) ON fact TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT f.id FROM fact f JOIN dim d ON f.x = d.y');
RESET SESSION AUTHORIZATION;
REVOKE ALL ON fact, dim FROM regress_rjs_alice;

--
-- The probed table was never analyzed.  The planner's own check of the
-- privileges is not made for a column without statistics, so the extension
-- has to make it: a role without any privilege on the table must not get
-- its index probed with values of the role's own choosing.
--
CREATE TABLE dim_raw (y bytea PRIMARY KEY, n int, secret text) WITH (autovacuum_enabled = off);
INSERT INTO dim_raw SELECT y, n, secret FROM dim;
SET SESSION AUTHORIZATION regress_rjs_alice;
SELECT count(*) FROM dim_raw;
CREATE TABLE guess (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO guess SELECT k(1) FROM generate_series(1, 4);
INSERT INTO guess SELECT k(2) FROM generate_series(1, 3);
INSERT INTO guess SELECT k(3) FROM generate_series(1, 2);
ANALYZE guess;
CALL trace('SELECT * FROM guess g JOIN dim_raw d ON g.x = d.y');
-- one value at a time
SET pg_refjoinsel.max_probes = 1;
CALL trace('SELECT * FROM guess g JOIN dim_raw d ON g.x = d.y');
DELETE FROM guess WHERE x = k(1);
ANALYZE guess;
CALL trace('SELECT * FROM guess g JOIN dim_raw d ON g.x = d.y');
RESET pg_refjoinsel.max_probes;
-- the same table once it has statistics
RESET SESSION AUTHORIZATION;
ANALYZE dim_raw;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM guess g JOIN dim_raw d ON g.x = d.y');
RESET SESSION AUTHORIZATION;

--
-- A leading index column bound by a constant.  The role may read the join
-- column of dim_grp but not "grp": the index on (grp, y) must not be used,
-- or the trace would tell in which group a key lives.
--
CREATE TABLE dim_grp (grp int, y bytea, secret text) WITH (autovacuum_enabled = off);
INSERT INTO dim_grp SELECT CASE WHEN n <= 100 THEN 1 ELSE 2 END, y, secret FROM dim;
UPDATE dim_grp SET grp = 2 WHERE y = k(3);
CREATE INDEX dim_grp_grp_y ON dim_grp (grp, y);
ANALYZE dim_grp;
GRANT SELECT (y) ON dim_grp TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
SELECT grp FROM dim_grp LIMIT 1;
CALL trace('SELECT d.y FROM guess g JOIN dim_grp d ON g.x = d.y');
CALL trace('SELECT d.y FROM guess g JOIN dim_grp d ON g.x = d.y WHERE d.grp = 1');
CALL trace('SELECT d.y FROM guess g JOIN dim_grp d ON g.x = d.y WHERE d.grp = 2');
CALL trace('SELECT d.y FROM guess g JOIN dim_grp d ON g.x = d.y WHERE d.grp = 3');
RESET SESSION AUTHORIZATION;
-- with the privilege on both columns this is legitimate
GRANT SELECT (grp) ON dim_grp TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.y FROM guess g JOIN dim_grp d ON g.x = d.y WHERE d.grp = 2');
RESET SESSION AUTHORIZATION;

--
-- Row-level security
--
CREATE TABLE dim_rls (y bytea PRIMARY KEY, owner_name text) WITH (autovacuum_enabled = off);
INSERT INTO dim_rls SELECT y, 'regress_rjs_bob' FROM dim;
ALTER TABLE dim_rls ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_rows ON dim_rls USING (owner_name = current_user);
GRANT SELECT ON dim_rls TO regress_rjs_alice, regress_rjs_bob;
-- never analyzed, as above: the role sees no row of the table, and the
-- probes must not find the rows that the policy hides
SET SESSION AUTHORIZATION regress_rjs_alice;
SELECT count(*) FROM dim_rls;
CALL trace('SELECT * FROM guess g JOIN dim_rls d ON g.x = d.y');
RESET SESSION AUTHORIZATION;
-- analyzed: a role subject to the policy is refused
ANALYZE dim_rls;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM guess g JOIN dim_rls d ON g.x = d.y');
SELECT est('SELECT * FROM guess g JOIN dim_rls d ON g.x = d.y') AS with_policy;
-- with row_security = off the query is not planned at all
SET row_security = off;
CALL trace('SELECT * FROM guess g JOIN dim_rls d ON g.x = d.y');
RESET row_security;
RESET SESSION AUTHORIZATION;
-- the table owner and roles with BYPASSRLS are not subject to it
GRANT SELECT ON guess TO regress_rjs_bob;
CALL trace('SELECT * FROM guess g JOIN dim_rls d ON g.x = d.y');
ALTER ROLE regress_rjs_bob BYPASSRLS;
SET SESSION AUTHORIZATION regress_rjs_bob;
CALL trace('SELECT * FROM guess g JOIN dim_rls d ON g.x = d.y');
RESET SESSION AUTHORIZATION;
ALTER ROLE regress_rjs_bob NOBYPASSRLS;
-- unless the owner forces it upon himself
ALTER TABLE dim_rls OWNER TO regress_rjs_bob;
ALTER TABLE dim_rls FORCE ROW LEVEL SECURITY;
SET SESSION AUTHORIZATION regress_rjs_bob;
CALL trace('SELECT * FROM guess g JOIN dim_rls d ON g.x = d.y');
RESET SESSION AUTHORIZATION;
ALTER TABLE dim_rls NO FORCE ROW LEVEL SECURITY;
-- a policy on the MCV side
CREATE TABLE fact_rls (x bytea, owner_name text) WITH (autovacuum_enabled = off);
INSERT INTO fact_rls SELECT x, 'regress_rjs_bob' FROM fact;
ANALYZE fact_rls;
ALTER TABLE fact_rls ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_rows ON fact_rls USING (owner_name = current_user);
GRANT SELECT ON fact_rls, dim TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM fact_rls f JOIN dim d ON f.x = d.y');
RESET SESSION AUTHORIZATION;
REVOKE SELECT ON dim FROM regress_rjs_alice;

--
-- Views
--
-- A view is read with the privileges of its owner: a role that may read
-- the view, but not the tables, gets the refinement.
CREATE VIEW dim_view AS SELECT y, n FROM dim;
CREATE VIEW fact_view AS SELECT x FROM fact;
GRANT SELECT ON dim_view, fact_view TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM fact_view f JOIN dim_view d ON f.x = d.y');
CALL trace('SELECT * FROM guess g JOIN dim_view d ON g.x = d.y');
RESET SESSION AUTHORIZATION;
-- A view that filters rows is flattened as well, and the probes look past
-- the filter into the whole table.  (The standard planner is as liberal
-- with the statistics of such a view; a security-barrier view is the remedy.)
-- Here k(3) has n = 3 and is not in the view, but it is found.
CREATE VIEW dim_view_part AS SELECT y, n FROM dim WHERE n > 5;
GRANT SELECT ON dim_view_part TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
SELECT count(*) FROM dim_view_part WHERE y IN (k(1), k(2), k(3));
CALL trace('SELECT * FROM guess g JOIN dim_view_part d ON g.x = d.y');
RESET SESSION AUTHORIZATION;
-- a security-barrier view is not flattened: nothing is probed
CREATE VIEW dim_barrier WITH (security_barrier) AS SELECT y, n FROM dim WHERE n > 5;
GRANT SELECT ON dim_barrier TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM guess g JOIN dim_barrier d ON g.x = d.y');
RESET SESSION AUTHORIZATION;
CALL trace('SELECT * FROM fact f JOIN dim_barrier d ON f.x = d.y');
CREATE VIEW fact_barrier WITH (security_barrier) AS SELECT x FROM fact WHERE id > 0;
CALL trace('SELECT * FROM fact_barrier f JOIN dim d ON f.x = d.y');
-- a view with security_invoker is read with the caller's privileges
CREATE VIEW dim_invoker WITH (security_invoker) AS SELECT y, n FROM dim;
GRANT SELECT ON dim_invoker TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT * FROM guess g JOIN dim_invoker d ON g.x = d.y');
RESET SESSION AUTHORIZATION;
-- a view owned by a role that itself may not read the table
CREATE VIEW dim_view_bob AS SELECT y, n FROM dim;
ALTER VIEW dim_view_bob OWNER TO regress_rjs_bob;
CALL trace('SELECT * FROM fact f JOIN dim_view_bob d ON f.x = d.y');

--
-- A SECURITY DEFINER function plans with the privileges of its owner
--
CREATE FUNCTION definer_trace() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET pg_refjoinsel.trace = on AS
    'BEGIN EXECUTE ''EXPLAIN SELECT * FROM rjs.fact f JOIN rjs.dim d ON f.x = d.y''; END';
GRANT EXECUTE ON FUNCTION definer_trace() TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
SELECT definer_trace();
RESET SESSION AUTHORIZATION;

--
-- The parameters are user-settable, so a role can raise max_probes to its
-- maximum; the privilege checks do not depend on any of them
--
SET SESSION AUTHORIZATION regress_rjs_alice;
SET pg_refjoinsel.max_probes = 1000;
SET pg_refjoinsel.tail = containment;
CALL trace('SELECT * FROM guess g JOIN dim d ON g.x = d.y');
RESET pg_refjoinsel.max_probes;
RESET pg_refjoinsel.tail;
RESET SESSION AUTHORIZATION;

DROP TABLE guess;

--
-- The same checks hold for the restriction estimator
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
CREATE TABLE guess2 (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO guess2 SELECT k(1) FROM generate_series(1, 4);
INSERT INTO guess2 SELECT k(3) FROM generate_series(1, 2);
CREATE INDEX guess2_x ON guess2 (x);
ANALYZE guess2;
GRANT SELECT ON guess2 TO regress_rjs_alice;
REVOKE SELECT (grp) ON dim_grp FROM regress_rjs_alice;
CREATE TABLE dim_raw2 (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO dim_raw2 SELECT y FROM dim;
SET SESSION AUTHORIZATION regress_rjs_alice;
SET enable_hashjoin = off;
SET enable_mergejoin = off;
CALL trace('SELECT * FROM guess2 g JOIN dim_raw2 d ON g.x = d.y');
CALL trace('SELECT g.x FROM guess2 g JOIN dim_grp d ON g.x = d.y WHERE d.grp = 2');
CALL trace('SELECT * FROM guess2 g WHERE EXISTS (SELECT 1 FROM dim_raw2 d WHERE g.x = d.y)');
CALL trace('SELECT * FROM guess2 g WHERE NOT EXISTS (SELECT 1 FROM dim_rls d WHERE g.x = d.y)');
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET SESSION AUTHORIZATION;
DROP TABLE dim_rls;
SELECT pg_refjoinsel_detach_all();

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP ROLE regress_rjs_alice, regress_rjs_bob;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
