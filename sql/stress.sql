--
-- stress: every operator that uses eqsel/eqjoinsel attached at once, and
-- then a variety of catalog and user-table joins planned and executed with
-- the trace on.  Nothing here checks an estimate; the point is that every
-- statement completes, on an assert-enabled server in particular.  The trace
-- goes to the server log only, because what the catalogs contain, and
-- hence what is probed, is not the same on every installation.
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
-- Every operator that uses the standard equality estimators, first with the
-- join estimator only
--
SELECT count(*) > 40 AS attached_many
  FROM (SELECT pg_refjoinsel_attach(oid::regoperator)
          FROM pg_operator
         WHERE oprrest = 'eqsel'::regproc AND oprjoin = 'eqjoinsel'::regproc) s;
SELECT count(*) AS not_attached
  FROM pg_operator
 WHERE oprrest = 'eqsel'::regproc AND oprjoin = 'eqjoinsel'::regproc;
SELECT count(*) > 40 AS join_only FROM pg_refjoinsel_operators WHERE NOT restrict_estimator;
SELECT count(*) AS others FROM pg_refjoinsel_operators WHERE restrict_estimator OR NOT join_estimator;
SET pg_refjoinsel.trace = on;
SET pg_refjoinsel.max_probes = 1000;
SET log_min_messages = notice;
SET client_min_messages = warning;

--
-- Every system view, planned and read
--
DO $$
DECLARE
    v record;
    n bigint;
    views int := 0;
BEGIN
    FOR v IN SELECT schemaname, viewname FROM pg_views
              WHERE schemaname IN ('pg_catalog', 'information_schema')
              ORDER BY 1, 2
    LOOP
        EXECUTE format('EXPLAIN SELECT * FROM %I.%I', v.schemaname, v.viewname);
        -- some views cannot be read in every configuration; planning them is enough
        BEGIN
            EXECUTE format('SELECT count(*) FROM %I.%I', v.schemaname, v.viewname) INTO n;
        EXCEPTION WHEN OTHERS THEN
            NULL;
        END;
        views := views + 1;
    END LOOP;
    RAISE WARNING 'system views planned: %', CASE WHEN views > 100 THEN 'more than 100' ELSE views::text END;
END $$;

--
-- Catalog joins of the kind that psql and other clients send, under
-- various planner settings
--
CREATE PROCEDURE catalog_joins()
LANGUAGE plpgsql AS $$
DECLARE
    q text;
    n bigint;
BEGIN
    FOREACH q IN ARRAY ARRAY[
        'SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_attribute a ON a.attrelid = c.oid JOIN pg_type t ON t.oid = a.atttypid',
        'SELECT count(*) FROM pg_class c LEFT JOIN pg_index i ON i.indrelid = c.oid LEFT JOIN pg_class ic ON ic.oid = i.indexrelid LEFT JOIN pg_am am ON am.oid = ic.relam',
        'SELECT count(*) FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_attribute a2 ON a2.attrelid = c.oid AND a2.attname = a.attname',
        'SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace JOIN pg_type t ON t.oid = p.prorettype JOIN pg_language l ON l.oid = p.prolang',
        'SELECT count(*) FROM pg_operator o JOIN pg_proc p ON p.oid = o.oprcode JOIN pg_type l ON l.oid = o.oprleft JOIN pg_type r ON r.oid = o.oprright FULL JOIN pg_amop ao ON ao.amopopr = o.oid',
        'SELECT count(*) FROM pg_depend d JOIN pg_class c ON d.classid = c.tableoid AND d.objid = c.oid JOIN pg_class r ON d.refclassid = r.tableoid AND d.refobjid = r.oid',
        'SELECT count(*) FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN pg_namespace n ON n.oid = con.connamespace LEFT JOIN pg_class f ON f.oid = con.confrelid',
        'SELECT count(*) FROM pg_statistic s JOIN pg_class c ON c.oid = s.starelid JOIN pg_attribute a ON a.attrelid = s.starelid AND a.attnum = s.staattnum',
        'SELECT count(*) FROM pg_type t JOIN pg_type e ON e.oid = t.typelem JOIN pg_type arr ON arr.oid = t.typarray JOIN pg_namespace n ON n.oid = t.typnamespace',
        'SELECT count(*) FROM pg_class c JOIN pg_class c2 ON c.relname = c2.relname JOIN pg_namespace n ON n.nspname = c.relname::text',
        'SELECT count(*) FROM pg_attribute a JOIN pg_type t ON a.attname = t.typname',
        'SELECT count(*) FROM pg_proc p JOIN pg_proc p2 ON p.proname = p2.proname AND p.pronargs = p2.pronargs AND p.proargtypes = p2.proargtypes',
        'SELECT count(*) FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = c.relnatts AND a.attisdropped = c.relispartition',
        'SELECT count(*) FROM pg_class c JOIN pg_type t ON c.relkind = t.typtype',
        'SELECT count(*) FROM pg_opclass oc JOIN pg_opfamily f ON f.oid = oc.opcfamily JOIN pg_amop ao ON ao.amopfamily = f.oid AND ao.amoplefttype = oc.opcintype JOIN pg_amproc ap ON ap.amprocfamily = f.oid AND ap.amproclefttype = ao.amoplefttype AND ap.amprocrighttype = ao.amoprighttype',
        'SELECT count(*) FROM pg_class c WHERE c.relnamespace IN (SELECT oid FROM pg_namespace) AND NOT EXISTS (SELECT 1 FROM pg_inherits i WHERE i.inhrelid = c.oid) AND c.reltype = ANY (SELECT oid FROM pg_type)',
        'SELECT count(*) FROM pg_description d JOIN pg_class c ON c.oid = d.objoid AND c.tableoid = d.classoid JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = d.objsubid',
        'SELECT count(*) FROM pg_roles r JOIN pg_class c ON c.relowner = r.oid JOIN pg_database d ON d.datdba = r.oid JOIN pg_tablespace ts ON ts.oid = d.dattablespace',
        'SELECT count(*) FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey) JOIN pg_class c ON c.oid = i.indexrelid',
        'SELECT count(*) FROM pg_class c JOIN pg_class c2 ON c.ctid = c2.ctid AND c.xmin = c2.xmin AND c.tableoid = c2.tableoid',
        'SELECT count(*) FROM pg_attribute a JOIN pg_attribute b ON a.attrelid = b.attrelid AND a.attnum = b.attnum AND a.attbyval = b.attbyval AND a.attalign = b.attalign AND a.attacl = b.attacl',
        'SELECT count(*) FROM pg_class c JOIN pg_class c2 ON c.reloptions = c2.reloptions AND c.relacl = c2.relacl',
        'SELECT count(*) FROM pg_class a, pg_class b, pg_class c, pg_class d, pg_namespace n, pg_type t, pg_attribute at, pg_index i, pg_am am, pg_tablespace ts, pg_authid au, pg_constraint con, pg_depend dep WHERE a.oid = b.oid AND b.oid = c.oid AND c.oid = d.oid AND n.oid = a.relnamespace AND t.oid = a.reltype AND at.attrelid = a.oid AND i.indrelid = b.oid AND am.oid = c.relam AND ts.oid = d.reltablespace AND au.oid = a.relowner AND con.conrelid = a.oid AND dep.objid = a.oid',
        'WITH RECURSIVE deps AS (SELECT objid, refobjid FROM pg_depend WHERE deptype = ''n'' UNION SELECT d.objid, deps.refobjid FROM pg_depend d JOIN deps ON d.refobjid = deps.objid WHERE d.deptype = ''n'') SELECT count(*) FROM deps JOIN pg_class c ON c.oid = deps.objid'
    ] LOOP
        EXECUTE 'EXPLAIN ' || q;
        EXECUTE q INTO n;
    END LOOP;
END $$;
CALL catalog_joins();
-- from here on with the restriction estimator too
SELECT count(*) > 40 AS attached_many
  FROM (SELECT pg_refjoinsel_attach(operator, true) FROM pg_refjoinsel_operators) s;
SELECT count(*) AS join_only FROM pg_refjoinsel_operators WHERE NOT restrict_estimator;
SELECT count(*) AS not_attached
  FROM pg_operator
 WHERE oprrest = 'eqsel'::regproc AND oprjoin = 'eqjoinsel'::regproc;
CALL catalog_joins();
SET enable_hashjoin = off;
CALL catalog_joins();
SET enable_mergejoin = off;
SET enable_memoize = off;
CALL catalog_joins();
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_memoize;
SET geqo_threshold = 2;
CALL catalog_joins();
RESET geqo_threshold;
SET from_collapse_limit = 1;
SET join_collapse_limit = 1;
CALL catalog_joins();
RESET from_collapse_limit;
RESET join_collapse_limit;
SET pg_refjoinsel.tail = containment;
SET pg_refjoinsel.max_probes = 1;
SET pg_refjoinsel.max_prefix_values = 64;
SET enable_partitionwise_join = on;
SET debug_parallel_query = on;
CALL catalog_joins();
RESET debug_parallel_query;
RESET enable_partitionwise_join;
RESET pg_refjoinsel.tail;
RESET pg_refjoinsel.max_prefix_values;
SET pg_refjoinsel.max_probes = 1000;
-- as a role without privileges on some of the catalogs
CREATE ROLE regress_rjs_user;
GRANT USAGE ON SCHEMA rjs TO regress_rjs_user;
SET SESSION AUTHORIZATION regress_rjs_user;
DO $$
DECLARE
    v record;
BEGIN
    FOR v IN SELECT schemaname, viewname FROM pg_views
              WHERE schemaname IN ('pg_catalog', 'information_schema')
              ORDER BY 1, 2
    LOOP
        BEGIN
            EXECUTE format('EXPLAIN SELECT * FROM %I.%I', v.schemaname, v.viewname);
        EXCEPTION WHEN insufficient_privilege THEN
            NULL;
        END;
    END LOOP;
END $$;
RESET SESSION AUTHORIZATION;
REVOKE USAGE ON SCHEMA rjs FROM regress_rjs_user;
DROP ROLE regress_rjs_user;

--
-- User tables with columns of many types, every column joined to every
-- column of the same type, with all kinds of joins
--
CREATE TABLE mix_m (i2 smallint, i4 int, i8 bigint, f4 real, f8 float8, num numeric,
                    t text, vc varchar(20), ch char(8), nm name, b bytea, bl bool,
                    d date, ts timestamp, tz timestamptz, tm time, iv interval,
                    u uuid, o oid, inet_col inet, mac macaddr, js jsonb, arr int[],
                    r int4range, bits bit(8), vb varbit, c "char", m money, tt timetz)
    WITH (autovacuum_enabled = off);
INSERT INTO mix_m
    SELECT n, n, n, n, n, n, 'v' || n, 'v' || n, 'v' || n, 'v' || n, k(n), n % 2 = 0,
           '2000-01-01'::date + n, '2000-01-01'::timestamp + n * interval '1 hour',
           '2000-01-01 00:00+00'::timestamptz + n * interval '1 hour',
           '00:00'::time + n * interval '1 minute', n * interval '1 hour',
           ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid, n::oid,
           '10.0.0.0'::inet + n, ('08:00:2b:01:02:' || lpad(to_hex(n % 256), 2, '0'))::macaddr,
           jsonb_build_object('k', n), ARRAY[n, n], int4range(n, n + 3),
           (n % 256)::bit(8), (n % 256)::bit(8)::varbit, chr(65 + n % 26)::"char",
           n::money, '00:00+00'::timetz + n * interval '1 minute'
      FROM (SELECT CASE WHEN g <= 200 THEN 1 WHEN g <= 350 THEN 2 WHEN g <= 450 THEN 3 ELSE g END AS n
              FROM generate_series(1, 500) g) s;
CREATE TABLE mix_p (LIKE mix_m) WITH (autovacuum_enabled = off);
INSERT INTO mix_p SELECT DISTINCT ON (i4) * FROM mix_m WHERE i4 <> 2 ORDER BY i4;
INSERT INTO mix_p (i4) VALUES (NULL), (NULL);
DO $$
DECLARE
    col record;
BEGIN
    FOR col IN SELECT attname FROM pg_attribute
                WHERE attrelid = 'mix_p'::regclass AND attnum > 0 AND attname NOT IN ('js', 'r', 'mac')
    LOOP
        EXECUTE format('CREATE INDEX ON mix_p (%I)', col.attname);
        EXECUTE format('CREATE INDEX ON mix_p (i4, %I)', col.attname);
        EXECUTE format('CREATE INDEX ON mix_p (bl, c, %I)', col.attname);
    END LOOP;
END $$;
CREATE INDEX ON mix_p (js);
CREATE INDEX ON mix_p USING gist (r);
CREATE INDEX ON mix_p USING hash (mac);
ANALYZE mix_m, mix_p;
CREATE PROCEDURE mix_joins(mismatches INOUT int)
LANGUAGE plpgsql AS $$
DECLARE
    pair record;
    q text;
    jt text;
    n1 bigint;
    n2 bigint;
BEGIN
    mismatches := 0;
    FOR pair IN SELECT a.attname AS x, b.attname AS y
                  FROM pg_attribute a, pg_attribute b
                 WHERE a.attrelid = 'mix_m'::regclass AND a.attnum > 0
                   AND b.attrelid = 'mix_p'::regclass AND b.attnum > 0
                   AND EXISTS (SELECT 1 FROM pg_operator o
                                WHERE o.oprname = '=' AND o.oprleft = a.atttypid
                                  AND o.oprright = b.atttypid)
                 ORDER BY a.attnum, b.attnum
    LOOP
        FOREACH jt IN ARRAY ARRAY['JOIN', 'LEFT JOIN', 'RIGHT JOIN', 'FULL JOIN'] LOOP
            CONTINUE WHEN jt = 'FULL JOIN' AND pair.x <> pair.y;
            q := format('SELECT count(*) FROM mix_m m %s mix_p p ON m.%I = p.%I', jt, pair.x, pair.y);
            EXECUTE 'EXPLAIN ' || q || ' WHERE p.i4 = 1';
            EXECUTE 'EXPLAIN ' || q || ' WHERE m.i4 < 400 AND p.i4 > 2';
            -- leading index columns bound by a constant and by the values of
            -- a column with a complete MCV list ("bl" has two values, "c" has 26)
            EXECUTE 'EXPLAIN ' || q || ' AND m.bl = p.bl';
            EXECUTE 'EXPLAIN ' || q || ' AND m.bl = p.bl AND m.c = p.c';
            EXECUTE 'EXPLAIN ' || q || ' AND m.c = p.c WHERE p.bl';
            -- the result must not depend on the estimates
            EXECUTE q INTO n1;
            SET LOCAL pg_refjoinsel.enable = off;
            EXECUTE q INTO n2;
            SET LOCAL pg_refjoinsel.enable = on;
            IF n1 IS DISTINCT FROM n2 THEN
                mismatches := mismatches + 1;
                RAISE WARNING 'results differ for %', q;
            END IF;
        END LOOP;
        q := format('SELECT count(*) FROM mix_m m WHERE EXISTS (SELECT 1 FROM mix_p p WHERE m.%I = p.%I)'
                    ' AND NOT EXISTS (SELECT 1 FROM mix_p p WHERE p.%I = m.%I AND p.i4 = 3)'
                    ' AND m.%I IN (SELECT p2.%I FROM mix_p p2 JOIN mix_m m2 ON m2.%I = p2.%I)',
                    pair.x, pair.y, pair.y, pair.x, pair.x, pair.y, pair.x, pair.y);
        EXECUTE q INTO n1;
    END LOOP;
END $$;
CALL mix_joins(NULL);
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET pg_refjoinsel.max_prefix_values = 64;
CALL mix_joins(NULL);
RESET enable_hashjoin;
RESET enable_mergejoin;
SET pg_refjoinsel.max_prefix_values = 0;
SET pg_refjoinsel.tail = containment;
CALL mix_joins(NULL);
RESET pg_refjoinsel.tail;
RESET pg_refjoinsel.max_prefix_values;
-- with rows deleted, updated and inserted but not committed
BEGIN;
DELETE FROM mix_p WHERE i4 % 3 = 0;
UPDATE mix_p SET i4 = i4 WHERE i4 % 3 = 1;
INSERT INTO mix_p SELECT * FROM mix_m WHERE i4 = 2 LIMIT 1;
CALL mix_joins(NULL);
ROLLBACK;
CALL mix_joins(NULL);

RESET client_min_messages;
RESET log_min_messages;
RESET pg_refjoinsel.trace;
RESET pg_refjoinsel.max_probes;
SELECT pg_refjoinsel_detach_all() > 40 AS detached_many;
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
