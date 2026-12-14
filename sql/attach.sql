--
-- attach: pg_refjoinsel_attach(operator, with_restrict),
-- pg_refjoinsel_detach(), pg_refjoinsel_detach_all() and the
-- pg_refjoinsel_operators view; their error paths and privileges; commutators;
-- DROP EXTENSION while an operator is attached; installation into another
-- schema; and the configuration parameters.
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


\set VERBOSITY default
-- Nothing is attached after CREATE EXTENSION
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT proname, pg_get_function_arguments(oid) AS arguments, prosecdef,
       has_function_privilege('public', oid, 'EXECUTE') AS public_execute
  FROM pg_proc WHERE proname LIKE 'pg\_refjoinsel\_%' ORDER BY proname;

-- Detaching an operator that is not attached does nothing
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_detach_all();
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;

--
-- By default only the join estimator is replaced
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- again: nothing changes
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
SELECT pg_refjoinsel_attach('=(bytea,bytea)', false);
SELECT pg_refjoinsel_attach(op => '=(bytea,bytea)', with_restrict => false);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- the operator now depends on the join estimator only
SELECT refobjid::regproc AS depends_on, deptype
  FROM pg_depend
 WHERE classid = 'pg_operator'::regclass
   AND objid = '=(bytea,bytea)'::regoperator
 ORDER BY 1;
-- with_restrict adds the restriction estimator
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT refobjid::regproc AS depends_on, deptype
  FROM pg_depend
 WHERE classid = 'pg_operator'::regclass
   AND objid = '=(bytea,bytea)'::regoperator
 ORDER BY 1;
-- attaching never removes an estimator
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
SELECT pg_refjoinsel_attach('=(bytea,bytea)', false);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- detach removes both
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT count(*) FROM pg_depend
 WHERE classid = 'pg_operator'::regclass AND objid = '=(bytea,bytea)'::regoperator;
-- both at once
SELECT pg_refjoinsel_attach('=(bytea,bytea)', with_restrict => true);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";

--
-- The commutator of a cross-type operator is attached and detached with it
--
SELECT pg_refjoinsel_attach('=(integer,bigint)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- the other one of the pair, with the restriction estimator this time
SELECT pg_refjoinsel_attach('=(bigint,integer)', true);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_attach('=(smallint,bigint)', true);
SELECT pg_refjoinsel_attach('=(integer,integer)');
SELECT pg_refjoinsel_attach('=(text,text)', true);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- detaching either one of a pair detaches both
SELECT pg_refjoinsel_detach('=(bigint,integer)');
SELECT pg_refjoinsel_detach('=(integer,bigint)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- detach_all counts the operators it finds attached
SELECT pg_refjoinsel_detach_all();
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_detach_all();

--
-- Arguments that are refused
--
-- NULLs
SELECT pg_refjoinsel_attach(NULL);
SELECT pg_refjoinsel_attach(NULL, true);
SELECT pg_refjoinsel_attach('=(bytea,bytea)', NULL);
SELECT pg_refjoinsel_detach(NULL);
-- not estimated by eqsel/eqjoinsel
SELECT pg_refjoinsel_attach('<(integer,integer)');
SELECT pg_refjoinsel_attach('<>(bytea,bytea)', true);
SELECT pg_refjoinsel_attach('~~(text,text)');
SELECT pg_refjoinsel_attach('&&(anyarray,anyarray)');
-- no estimators at all
SELECT pg_refjoinsel_attach('+(integer,integer)');
-- prefix operators
SELECT pg_refjoinsel_attach('-(NONE,integer)');
SELECT pg_refjoinsel_attach('@(NONE,bigint)', true);
-- nonexistent operators and types
SELECT pg_refjoinsel_attach('=(bytea,integer)');
SELECT pg_refjoinsel_attach('===(integer,integer)');
SELECT pg_refjoinsel_attach('=(no_such_type,integer)');
SELECT pg_refjoinsel_attach('=');
SELECT pg_refjoinsel_attach('');
SELECT pg_refjoinsel_attach(0::oid::regoperator);
SELECT pg_refjoinsel_attach(4000000000::oid::regoperator, true);
SELECT pg_refjoinsel_detach('=(bytea,integer)');
-- detach of an unknown OID is an error, as for attach; detach of an
-- operator that never was attached does nothing
SELECT pg_refjoinsel_detach(0::oid::regoperator);
SELECT pg_refjoinsel_detach(4000000000::oid::regoperator);
SELECT pg_refjoinsel_detach('<(integer,integer)');
SELECT pg_refjoinsel_detach('-(NONE,integer)');
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '<(integer,integer)'::regoperator;
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '-(NONE,integer)'::regoperator;
-- nothing of the above changed the catalog
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";

--
-- User-defined operators, in a schema and with a type that need quoting
--
CREATE SCHEMA "Rjs Ops";
CREATE DOMAIN "Rjs Ops"."Key Type" AS integer;
CREATE FUNCTION "Rjs Ops".key_eq("Rjs Ops"."Key Type", "Rjs Ops"."Key Type") RETURNS boolean
    LANGUAGE sql IMMUTABLE RETURN $1::integer = $2::integer;
CREATE FUNCTION "Rjs Ops".key_eq("Rjs Ops"."Key Type", bigint) RETURNS boolean
    LANGUAGE sql IMMUTABLE RETURN $1::bigint = $2;
CREATE FUNCTION "Rjs Ops".key_eq(bigint, "Rjs Ops"."Key Type") RETURNS boolean
    LANGUAGE sql IMMUTABLE RETURN $1 = $2::bigint;
CREATE OPERATOR "Rjs Ops".=== (
    LEFTARG = "Rjs Ops"."Key Type", RIGHTARG = "Rjs Ops"."Key Type",
    FUNCTION = "Rjs Ops".key_eq, COMMUTATOR = OPERATOR("Rjs Ops".===),
    RESTRICT = eqsel, JOIN = eqjoinsel);
CREATE OPERATOR "Rjs Ops".<<>> (
    LEFTARG = "Rjs Ops"."Key Type", RIGHTARG = "Rjs Ops"."Key Type",
    FUNCTION = "Rjs Ops".key_eq,
    RESTRICT = neqsel, JOIN = neqjoinsel);
SELECT pg_refjoinsel_attach('"Rjs Ops".===("Rjs Ops"."Key Type","Rjs Ops"."Key Type")');
SELECT pg_refjoinsel_attach('"Rjs Ops".===("Rjs Ops"."Key Type","Rjs Ops"."Key Type")', true);
SELECT pg_refjoinsel_attach('"Rjs Ops".<<>>("Rjs Ops"."Key Type","Rjs Ops"."Key Type")');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT oprname, oprrest, oprjoin FROM pg_operator WHERE oprname IN ('===', '<<>>') ORDER BY oprname COLLATE "C", oid;
SELECT pg_refjoinsel_detach('"Rjs Ops".===("Rjs Ops"."Key Type","Rjs Ops"."Key Type")');
SELECT oprname, oprrest, oprjoin FROM pg_operator WHERE oprname IN ('===', '<<>>') ORDER BY oprname COLLATE "C", oid;
-- a cross-type pair whose commutator cannot be attached: nothing is changed
CREATE OPERATOR "Rjs Ops".=== (
    LEFTARG = "Rjs Ops"."Key Type", RIGHTARG = bigint,
    FUNCTION = "Rjs Ops".key_eq, COMMUTATOR = OPERATOR("Rjs Ops".===),
    RESTRICT = eqsel, JOIN = eqjoinsel);
CREATE OPERATOR "Rjs Ops".=== (
    LEFTARG = bigint, RIGHTARG = "Rjs Ops"."Key Type",
    FUNCTION = "Rjs Ops".key_eq, COMMUTATOR = OPERATOR("Rjs Ops".===),
    RESTRICT = neqsel, JOIN = eqjoinsel);
SELECT pg_refjoinsel_attach('"Rjs Ops".===("Rjs Ops"."Key Type",bigint)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
ALTER OPERATOR "Rjs Ops".=== (bigint, "Rjs Ops"."Key Type") SET (RESTRICT = eqsel);
SELECT pg_refjoinsel_attach('"Rjs Ops".===("Rjs Ops"."Key Type",bigint)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_detach('"Rjs Ops".===(bigint,"Rjs Ops"."Key Type")');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";

--
-- Operators changed by hand
--
-- only the restriction estimator is ours: the view shows it, attach
-- completes it, detach resets it
ALTER OPERATOR "Rjs Ops".=== ("Rjs Ops"."Key Type", "Rjs Ops"."Key Type")
    SET (RESTRICT = pg_refjoinsel_restrict);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_attach('"Rjs Ops".===("Rjs Ops"."Key Type","Rjs Ops"."Key Type")');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_detach('"Rjs Ops".===("Rjs Ops"."Key Type","Rjs Ops"."Key Type")');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- Our join estimator on an operator whose restriction estimator is
-- neqsel: attach refuses it; detach resets the join estimator only (to
-- eqjoinsel, as it cannot know what was there) and leaves neqsel alone
ALTER OPERATOR "Rjs Ops".<<>> ("Rjs Ops"."Key Type", "Rjs Ops"."Key Type")
    SET (JOIN = pg_refjoinsel_join);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_attach('"Rjs Ops".<<>>("Rjs Ops"."Key Type","Rjs Ops"."Key Type")', true);
SELECT pg_refjoinsel_detach('"Rjs Ops".<<>>("Rjs Ops"."Key Type","Rjs Ops"."Key Type")');
SELECT oprname, oprrest, oprjoin FROM pg_operator WHERE oprname = '<<>>';
-- the same through detach_all
ALTER OPERATOR "Rjs Ops".<<>> ("Rjs Ops"."Key Type", "Rjs Ops"."Key Type")
    SET (JOIN = pg_refjoinsel_join, RESTRICT = scalarltsel);
SELECT pg_refjoinsel_detach_all();
SELECT oprname, oprrest, oprjoin FROM pg_operator WHERE oprname = '<<>>';
DROP SCHEMA "Rjs Ops" CASCADE;

--
-- Functions with the names of the estimators, elsewhere and with other
-- arguments, are not mistaken for them
--
CREATE FUNCTION public.pg_refjoinsel_join(integer) RETURNS float8
    LANGUAGE sql RETURN 0.5;
CREATE FUNCTION public.pg_refjoinsel_restrict(text) RETURNS float8
    LANGUAGE sql RETURN 0.5;
CREATE FUNCTION rjs.pg_refjoinsel_join(internal, oid, internal, smallint, internal) RETURNS float8
    LANGUAGE internal STABLE STRICT AS 'eqjoinsel';
CREATE FUNCTION rjs.pg_refjoinsel_restrict(internal, oid, internal, integer) RETURNS float8
    LANGUAGE internal STABLE STRICT AS 'eqsel';
CREATE FUNCTION rjs.eqsel(internal, oid, internal, integer) RETURNS float8
    LANGUAGE internal STABLE STRICT AS 'neqsel';
CREATE FUNCTION rjs.eqjoinsel(integer) RETURNS float8
    LANGUAGE sql RETURN 0.5;
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
SELECT oprrest::regprocedure, oprjoin::regprocedure
  FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- an operator that uses the look-alikes is not ours
CREATE FUNCTION rjs.int_same(integer, integer) RETURNS boolean
    LANGUAGE sql IMMUTABLE RETURN $1 = $2;
CREATE OPERATOR rjs.=== (
    LEFTARG = integer, RIGHTARG = integer, FUNCTION = rjs.int_same,
    COMMUTATOR = OPERATOR(rjs.===),
    RESTRICT = rjs.pg_refjoinsel_restrict, JOIN = rjs.pg_refjoinsel_join);
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_attach('rjs.===(integer,integer)');
SELECT pg_refjoinsel_detach('rjs.===(integer,integer)');
SELECT oprrest::regprocedure, oprjoin::regprocedure FROM pg_operator WHERE oprname = '===';
ALTER OPERATOR rjs.=== (integer, integer) SET (RESTRICT = rjs.eqsel, JOIN = eqjoinsel);
SELECT pg_refjoinsel_attach('rjs.===(integer,integer)');
SELECT pg_refjoinsel_detach_all();
SELECT oprrest::regprocedure, oprjoin::regprocedure
  FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
DROP OPERATOR rjs.=== (integer, integer);
DROP FUNCTION rjs.int_same(integer, integer);
DROP FUNCTION public.pg_refjoinsel_join(integer);
DROP FUNCTION public.pg_refjoinsel_restrict(text);
DROP FUNCTION rjs.pg_refjoinsel_join(internal, oid, internal, smallint, internal);
DROP FUNCTION rjs.pg_refjoinsel_restrict(internal, oid, internal, integer);
DROP FUNCTION rjs.eqsel(internal, oid, internal, integer);
DROP FUNCTION rjs.eqjoinsel(integer);

--
-- Privileges
--
CREATE ROLE regress_rjs_user;
CREATE ROLE regress_rjs_owner;
GRANT USAGE ON SCHEMA rjs TO regress_rjs_user, regress_rjs_owner;
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
SET SESSION AUTHORIZATION regress_rjs_user;
-- the view is readable by everybody
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- the functions are not
SELECT pg_refjoinsel_attach('=(integer,integer)');
SELECT pg_refjoinsel_attach('=(integer,integer)', true);
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_detach_all();
-- nor can the catalog be changed directly
ALTER OPERATOR = (integer, integer) SET (JOIN = pg_refjoinsel_join);
ALTER OPERATOR = (bytea, bytea) SET (JOIN = eqjoinsel);
DROP EXTENSION pg_refjoinsel;
RESET SESSION AUTHORIZATION;
-- EXECUTE on the functions is not enough
GRANT EXECUTE ON FUNCTION pg_refjoinsel_attach(regoperator, boolean),
                          pg_refjoinsel_detach(regoperator),
                          pg_refjoinsel_detach_all()
    TO regress_rjs_user, regress_rjs_owner;
SET SESSION AUTHORIZATION regress_rjs_user;
SELECT pg_refjoinsel_attach('=(integer,integer)');
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_detach_all();
RESET SESSION AUTHORIZATION;
-- not even for an operator the caller owns: only a superuser may set an
-- estimator that is not built in
GRANT CREATE ON SCHEMA rjs TO regress_rjs_owner;
SET SESSION AUTHORIZATION regress_rjs_owner;
CREATE FUNCTION rjs.int_same(integer, integer) RETURNS boolean
    LANGUAGE sql IMMUTABLE RETURN $1 = $2;
CREATE OPERATOR rjs.=== (
    LEFTARG = integer, RIGHTARG = integer, FUNCTION = rjs.int_same,
    COMMUTATOR = OPERATOR(rjs.===), RESTRICT = eqsel, JOIN = eqjoinsel);
SELECT pg_refjoinsel_attach('rjs.===(integer,integer)');
RESET SESSION AUTHORIZATION;
-- a superuser attaches it; another role cannot detach it, the owner can
SELECT pg_refjoinsel_attach('rjs.===(integer,integer)', true);
SET SESSION AUTHORIZATION regress_rjs_user;
SELECT pg_refjoinsel_detach('rjs.===(integer,integer)');
RESET SESSION AUTHORIZATION;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SET SESSION AUTHORIZATION regress_rjs_owner;
SELECT pg_refjoinsel_detach('rjs.===(integer,integer)');
RESET SESSION AUTHORIZATION;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
DROP OPERATOR rjs.=== (integer, integer);
DROP FUNCTION rjs.int_same(integer, integer);
REVOKE ALL ON SCHEMA rjs FROM regress_rjs_user, regress_rjs_owner;
REVOKE EXECUTE ON FUNCTION pg_refjoinsel_attach(regoperator, boolean),
                           pg_refjoinsel_detach(regoperator),
                           pg_refjoinsel_detach_all()
    FROM regress_rjs_user, regress_rjs_owner;
DROP ROLE regress_rjs_user, regress_rjs_owner;
-- the estimators cannot be called from SQL
SELECT pg_refjoinsel_join(NULL, 0, NULL, 0::smallint, NULL);
SELECT pg_refjoinsel_restrict(NULL, 0, NULL, 0);

--
-- DROP EXTENSION while a built-in operator is attached.  It is refused, also
-- with CASCADE, though the message names the operator and not the extension.
--
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
DROP EXTENSION pg_refjoinsel;
DROP EXTENSION pg_refjoinsel CASCADE;
DROP FUNCTION pg_refjoinsel_join(internal, oid, internal, smallint, internal) CASCADE;
DROP FUNCTION pg_refjoinsel_attach(regoperator, boolean);
DROP FUNCTION pg_refjoinsel_detach_all();
DROP VIEW pg_refjoinsel_operators;
-- nothing was damaged: the operator is still attached and still plans
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
CREATE TABLE att_m (x bytea) WITH (autovacuum_enabled = off);
CREATE TABLE att_p (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO att_m SELECT k(g % 4) FROM generate_series(1, 40) g;
INSERT INTO att_p SELECT k(g) FROM generate_series(1, 20) g;
ANALYZE att_m, att_p;
SET pg_refjoinsel.trace = on;
SELECT count(*) FROM att_m JOIN att_p ON att_m.x = att_p.y;
RESET pg_refjoinsel.trace;
-- CREATE EXTENSION twice
CREATE EXTENSION pg_refjoinsel;
CREATE EXTENSION IF NOT EXISTS pg_refjoinsel;
-- after detaching, the extension goes away and bytea equality still plans
SELECT pg_refjoinsel_detach_all();
DROP EXTENSION pg_refjoinsel;
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT count(*) FROM pg_depend
 WHERE classid = 'pg_operator'::regclass AND objid = '=(bytea,bytea)'::regoperator;
SET pg_refjoinsel.trace = on;
SELECT count(*) FROM att_m JOIN att_p ON att_m.x = att_p.y;
RESET pg_refjoinsel.trace;

--
-- The extension in a schema of its own
--
CREATE SCHEMA rjs_home;
CREATE EXTENSION pg_refjoinsel SCHEMA rjs_home;
SELECT pg_refjoinsel_attach('=(bytea,bytea)');     -- not on the search path
SELECT rjs_home.pg_refjoinsel_attach('=(bytea,bytea)', true);
SELECT rjs_home.pg_refjoinsel_attach('=(integer,bigint)');
SELECT * FROM rjs_home.pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SET pg_refjoinsel.trace = on;
SELECT count(*) FROM att_m JOIN att_p ON att_m.x = att_p.y;
RESET pg_refjoinsel.trace;
-- the extension is not relocatable
ALTER EXTENSION pg_refjoinsel SET SCHEMA public;
DROP SCHEMA rjs_home CASCADE;
SELECT rjs_home.pg_refjoinsel_detach('=(bytea,bytea)');
SELECT rjs_home.pg_refjoinsel_detach_all();
SELECT * FROM rjs_home.pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
DROP SCHEMA rjs_home CASCADE;
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
-- In a schema whose name needs quoting (failed in an earlier version,
-- which quoted the name twice)
CREATE SCHEMA "Rjs Home";
CREATE EXTENSION pg_refjoinsel SCHEMA "Rjs Home";
SELECT "Rjs Home".pg_refjoinsel_attach('=(bytea,bytea)');
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT "Rjs Home".pg_refjoinsel_attach('=(bytea,bytea)', true);
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT * FROM "Rjs Home".pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- and the estimators run from there
CREATE TABLE home_m (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO home_m SELECT k(g % 3) FROM generate_series(1, 300) g;
CREATE TABLE home_p (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO home_p SELECT k(g) FROM generate_series(1, 100) g;
ANALYZE home_m, home_p;
CALL trace('SELECT * FROM home_m m JOIN home_p p ON m.x = p.y');
DROP TABLE home_m, home_p;
SELECT "Rjs Home".pg_refjoinsel_detach('=(bytea,bytea)');
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
SELECT "Rjs Home".pg_refjoinsel_attach('=(integer,bigint)');
SELECT "Rjs Home".pg_refjoinsel_detach_all();
DROP SCHEMA "Rjs Home" CASCADE;
SELECT oprrest, oprjoin FROM pg_operator WHERE oid = '=(bytea,bytea)'::regoperator;
-- a schema name that cannot be embedded into the script is refused
CREATE SCHEMA "rjs'quote";
CREATE EXTENSION pg_refjoinsel SCHEMA "rjs'quote";
DROP SCHEMA "rjs'quote";

--
-- Attaching inside a transaction that is rolled back
--
CREATE EXTENSION pg_refjoinsel SCHEMA public;
BEGIN;
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
SET LOCAL pg_refjoinsel.trace = on;
SELECT count(*) FROM att_m JOIN att_p ON att_m.x = att_p.y;
ROLLBACK;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SET pg_refjoinsel.trace = on;
SELECT count(*) FROM att_m JOIN att_p ON att_m.x = att_p.y;
-- attach and detach take effect for already cached plans too
PREPARE att_q AS SELECT count(*) FROM att_m JOIN att_p ON att_m.x = att_p.y;
EXECUTE att_q;
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
EXECUTE att_q;
EXECUTE att_q;
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
EXECUTE att_q;
DEALLOCATE att_q;
RESET pg_refjoinsel.trace;

--
-- Configuration parameters
--
SELECT name, setting, min_val, max_val, enumvals, context, vartype
  FROM pg_settings WHERE name LIKE 'pg\_refjoinsel.%' ORDER BY name;
SET pg_refjoinsel.max_probes = -1;
SET pg_refjoinsel.max_probes = 1001;
SET pg_refjoinsel.max_probes = 1000;
SET pg_refjoinsel.max_probes = 'many';
SET pg_refjoinsel.max_prefix_values = -1;
SET pg_refjoinsel.max_prefix_values = 65;
SET pg_refjoinsel.max_prefix_values = 64;
SET pg_refjoinsel.max_prefix_values = 0;
SET pg_refjoinsel.tail = 'none';
SET pg_refjoinsel.tail = 'CONTAINMENT';
SHOW pg_refjoinsel.tail;
SET pg_refjoinsel.enable = maybe;
SET pg_refjoinsel.trace = 2;
SET pg_refjoinsel.no_such_parameter = 1;
RESET pg_refjoinsel.max_probes;
RESET pg_refjoinsel.max_prefix_values;
RESET pg_refjoinsel.tail;
-- an unprivileged role may set all of them
CREATE ROLE regress_rjs_user;
SET SESSION AUTHORIZATION regress_rjs_user;
SET pg_refjoinsel.enable = off;
SET pg_refjoinsel.max_probes = 5;
SET pg_refjoinsel.max_prefix_values = 5;
SET pg_refjoinsel.tail = containment;
SET pg_refjoinsel.trace = on;
RESET SESSION AUTHORIZATION;
RESET pg_refjoinsel.enable;
RESET pg_refjoinsel.max_probes;
RESET pg_refjoinsel.max_prefix_values;
RESET pg_refjoinsel.tail;
RESET pg_refjoinsel.trace;
DROP ROLE regress_rjs_user;

-- Parameters set before the library is loaded are checked when it loads,
-- which happens in the middle of planning
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
\c -
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SET pg_refjoinsel.clauselist = off;
SET search_path = rjs, public;
SET pg_refjoinsel.tail = 'sometimes';
SET pg_refjoinsel.max_probes = 2;
SET pg_refjoinsel.max_prefix_values = 100;
SET pg_refjoinsel.trace = on;
SET pg_refjoinsel.no_such_parameter = 1;
SELECT count(*) FROM att_m JOIN att_p ON att_m.x = att_p.y;
SHOW pg_refjoinsel.tail;
SHOW pg_refjoinsel.max_probes;
SHOW pg_refjoinsel.max_prefix_values;
SHOW pg_refjoinsel.no_such_parameter;
\c -
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SET pg_refjoinsel.clauselist = off;
SET search_path = rjs, public;
LOAD 'pg_refjoinsel';
SHOW pg_refjoinsel.max_probes;
SELECT pg_refjoinsel_detach_all();

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
