--
-- visibility: what counts as "found".  The probes use a "not known dead"
-- snapshot: rows of aborted transactions and rows deleted long enough ago
-- are absent, rows inserted or deleted by a transaction still in progress
-- are present.  Also the limit on heap pages visited in vain.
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
-- fact.x: k(1) 400 rows, k(2) 300, k(3) 150, 150 unique values (MCV list).
-- new_dim() makes a table of 197 unique keys k(1001) .. k(1197), analyzed;
-- the tests add k(1), k(2), k(3) in various states.
--
CREATE TABLE fact (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT g, k(CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2 WHEN g <= 850 THEN 3 ELSE g + 150 END)
      FROM generate_series(1, 1000) g;
ANALYZE fact;
CREATE PROCEDURE new_dim(name text, uniq boolean DEFAULT true)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE %I (y bytea, pad text) WITH (autovacuum_enabled = off)', name);
    EXECUTE format('ALTER TABLE %I ALTER COLUMN pad SET STORAGE PLAIN', name);
    EXECUTE format('CREATE %s INDEX %I ON %I (y)', CASE WHEN uniq THEN 'UNIQUE' ELSE '' END,
                   name || '_y', name);
    EXECUTE format('INSERT INTO %I SELECT k(1000 + g), NULL FROM generate_series(1, 197) g', name);
    EXECUTE format('ANALYZE %I', name);
END $$;
-- Wait until no other session of this database holds a snapshot that could
-- still see rows deleted by the given transaction (an autovacuum worker
-- might), so that the outcome of the probes does not depend on timing.
CREATE PROCEDURE wait_until_dead(deleter xid)
LANGUAGE plpgsql AS $$
BEGIN
    FOR i IN 1 .. 6000 LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN NOT EXISTS (SELECT 1 FROM pg_stat_activity
                               WHERE pid <> pg_backend_pid()
                                 AND datname = current_database()
                                 AND backend_xmin IS NOT NULL
                                 AND age(backend_xmin) >= age(deleter));
        PERFORM pg_sleep(0.01);
    END LOOP;
END $$;

--
-- Committed rows, before and after VACUUM (which sets the visibility map,
-- so that the heap is not visited at all)
--
CALL new_dim('dim_live');
INSERT INTO dim_live VALUES (k(1)), (k(3));
CALL trace('SELECT * FROM fact f JOIN dim_live d ON f.x = d.y');
VACUUM (FREEZE) dim_live;
CALL trace('SELECT * FROM fact f JOIN dim_live d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_live d ON f.x = d.y') AS live;

--
-- Rows of the planning transaction itself
--
CALL new_dim('dim_own');
BEGIN;
INSERT INTO dim_own VALUES (k(1)), (k(3));
-- inserted, not committed: present
CALL trace('SELECT * FROM fact f JOIN dim_own d ON f.x = d.y');
SAVEPOINT s;
INSERT INTO dim_own VALUES (k(2));
CALL trace('SELECT * FROM fact f JOIN dim_own d ON f.x = d.y');
ROLLBACK TO s;
-- inserted in a subtransaction that was rolled back: absent
CALL trace('SELECT * FROM fact f JOIN dim_own d ON f.x = d.y');
-- deleted, not committed: still present for the probes, though the
-- transaction itself does not see the rows any more
DELETE FROM dim_own WHERE y = k(1);
SELECT count(*) FROM dim_own WHERE y = k(1);
CALL trace('SELECT * FROM fact f JOIN dim_own d ON f.x = d.y');
-- a key moved to another value: the old and the new one are both present
UPDATE dim_own SET y = k(2) WHERE y = k(3);
CALL trace('SELECT * FROM fact f JOIN dim_own d ON f.x = d.y');
ROLLBACK;
-- the whole transaction rolled back: nothing of it is left
CALL trace('SELECT * FROM fact f JOIN dim_own d ON f.x = d.y');
-- in a read-only transaction and at other isolation levels
BEGIN TRANSACTION READ ONLY;
CALL trace('SELECT * FROM fact f JOIN dim_live d ON f.x = d.y');
COMMIT;
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM dim_own;
CALL trace('SELECT * FROM fact f JOIN dim_live d ON f.x = d.y');
COMMIT;
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT count(*) FROM dim_own;
CALL trace('SELECT * FROM fact f JOIN dim_live d ON f.x = d.y');
SELECT count(*) FROM fact f JOIN dim_live d ON f.x = d.y;
COMMIT;

--
-- Deleted and updated rows that have not been vacuumed
--
CALL new_dim('dim_deleted');
INSERT INTO dim_deleted VALUES (k(1)), (k(2)), (k(3));
CALL trace('SELECT * FROM fact f JOIN dim_deleted d ON f.x = d.y');
BEGIN;
DELETE FROM dim_deleted WHERE y = k(1);
UPDATE dim_deleted SET y = k(4) WHERE y = k(2);
UPDATE dim_deleted SET pad = 'same key, new row version' WHERE y = k(3);
SELECT pg_current_xact_id()::xid AS deleter \gset
COMMIT;
CALL wait_until_dead(:'deleter');
-- k(1) deleted, k(2) moved away, k(3) updated in place
CALL trace('SELECT * FROM fact f JOIN dim_deleted d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim_deleted d ON f.x = d.y') AS estimate,
       (SELECT count(*) FROM fact f JOIN dim_deleted d ON f.x = d.y) AS actual;
-- every row deleted: the index still has all its entries
CALL new_dim('dim_gone');
INSERT INTO dim_gone VALUES (k(1)), (k(2)), (k(3));
BEGIN;
DELETE FROM dim_gone;
SELECT pg_current_xact_id()::xid AS deleter \gset
COMMIT;
CALL wait_until_dead(:'deleter');
SELECT pg_relation_size('dim_gone_y') > 0 AS index_not_empty;
CALL trace('SELECT * FROM fact f JOIN dim_gone d ON f.x = d.y');
-- 0.15 / 200 * 1000 * 200 = 150, with the row count and the number of
-- distinct values still those of the last ANALYZE
SELECT est('SELECT * FROM fact f JOIN dim_gone d ON f.x = d.y') AS all_deleted;
-- after VACUUM the table is known to be empty, and nothing is known about
-- the values it does not have
VACUUM dim_gone;
CALL trace('SELECT * FROM fact f JOIN dim_gone d ON f.x = d.y');

--
-- The limit on heap pages visited in vain (100).  Rows of an aborted
-- transaction are dead at once; with a 5000-byte column there is one per
-- page.
--
-- 150 dead entries for the first value: the lookup is abandoned and, no
-- value having been probed, the refinement is not applied
CALL new_dim('dim_dead1', false);
BEGIN;
INSERT INTO dim_dead1 SELECT k(1), repeat('x', 5000) FROM generate_series(1, 150);
ROLLBACK;
INSERT INTO dim_dead1 VALUES (k(3));
SELECT pg_relation_size('dim_dead1') / current_setting('block_size')::int > 150 AS over_150_pages;
CALL trace('SELECT * FROM fact f JOIN dim_dead1 d ON f.x = d.y');
-- The index entries seen on the way were marked as dead, so the next
-- planning has fewer than 100 pages to visit and completes the probes.
CALL trace('SELECT * FROM fact f JOIN dim_dead1 d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_dead1 d ON f.x = d.y');
-- the first value is found, the second one runs into the limit: the result
-- of the first is used, the third value is not looked up any more
--   (0.4 + 0.6 * min(1, 2/2)) / 200 * 1000 * rows(dim)
CALL new_dim('dim_dead2', false);
INSERT INTO dim_dead2 VALUES (k(1)), (k(3));
BEGIN;
INSERT INTO dim_dead2 SELECT k(2), repeat('x', 5000) FROM generate_series(1, 150);
ROLLBACK;
-- (the number of distinct keys is taken to be the row count, so this is 1000)
SET pg_refjoinsel.trace = on;
SELECT est('SELECT * FROM fact f JOIN dim_dead2 d ON f.x = d.y') AS first_value_only;
RESET pg_refjoinsel.trace;
-- The limit counts pages over all values of one pair: 60 dead entries for
-- each of the first two values, and the second lookup is abandoned.
CALL new_dim('dim_dead3', false);
INSERT INTO dim_dead3 VALUES (k(3));
BEGIN;
INSERT INTO dim_dead3 SELECT k(1), repeat('x', 5000) FROM generate_series(1, 60);
INSERT INTO dim_dead3 SELECT k(2), repeat('x', 5000) FROM generate_series(1, 60);
ROLLBACK;
CALL trace('SELECT * FROM fact f JOIN dim_dead3 d ON f.x = d.y');
-- fewer than the limit altogether: all three values are probed
CALL new_dim('dim_dead4', false);
INSERT INTO dim_dead4 VALUES (k(3));
BEGIN;
INSERT INTO dim_dead4 SELECT k(1), repeat('x', 5000) FROM generate_series(1, 40);
INSERT INTO dim_dead4 SELECT k(2), repeat('x', 5000) FROM generate_series(1, 40);
ROLLBACK;
CALL trace('SELECT * FROM fact f JOIN dim_dead4 d ON f.x = d.y');
-- dead entries followed by a live one for the same value: found
CALL new_dim('dim_dead5', false);
BEGIN;
INSERT INTO dim_dead5 SELECT k(1), repeat('x', 5000) FROM generate_series(1, 90);
ROLLBACK;
INSERT INTO dim_dead5 VALUES (k(1)), (k(3));
CALL trace('SELECT * FROM fact f JOIN dim_dead5 d ON f.x = d.y');
-- many dead entries on few pages do not count as many pages
CALL new_dim('dim_dead6', false);
BEGIN;
INSERT INTO dim_dead6 SELECT k(1), NULL FROM generate_series(1, 5000);
ROLLBACK;
SELECT pg_relation_size('dim_dead6') / current_setting('block_size')::int < 100 AS under_100_pages;
CALL trace('SELECT * FROM fact f JOIN dim_dead6 d ON f.x = d.y');

--
-- Many live duplicates on the probed side: the first one ends the lookup
--
CREATE TABLE dim_dups (y bytea) WITH (autovacuum_enabled = off);
INSERT INTO dim_dups SELECT k(1) FROM generate_series(1, 20000);
INSERT INTO dim_dups SELECT k(3) FROM generate_series(1, 20000);
CREATE INDEX dim_dups_y ON dim_dups (y);
-- (statistics by hand: two distinct values and no MCV list)
SELECT pg_restore_relation_stats('schemaname', 'rjs', 'relname', 'dim_dups',
           'relpages', (pg_relation_size('dim_dups') / current_setting('block_size')::int)::integer,
           'reltuples', 40000::real);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'dim_dups',
           'attname', 'y', 'inherited', false, 'n_distinct', 2::real);
CALL trace('SELECT * FROM fact f JOIN dim_dups d ON f.x = d.y');
-- (0.55 + 0.15 * 0) / 2 * 1000 * 40000 = 11000000, which is exact
SELECT est('SELECT * FROM fact f JOIN dim_dups d ON f.x = d.y') AS estimate,
       (SELECT count(*) FROM fact f JOIN dim_dups d ON f.x = d.y) AS actual;

SELECT pg_refjoinsel_detach('=(bytea,bytea)');

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
