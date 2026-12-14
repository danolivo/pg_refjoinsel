--
-- prefix: leading index columns bound through a join clause ("enumerated
-- prefix").  Two tables are joined on a composite reference (type, id) and
-- the index is on the pair.  If the type column of the MCV side has only a
-- few values and its MCV list names all of them, each frequent id is looked
-- up under every one of them.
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


SELECT pg_refjoinsel_attach('=(integer,integer)');
--
-- docs: 5 types with 200 documents each; the ids are unique over all types
-- (type t has the ids (t - 1) * 1000 + 1 .. 200).  The primary key is
-- (type, id); there is no index on id alone.
--
CREATE TABLE docs (type int, id int, body text, PRIMARY KEY (type, id))
    WITH (autovacuum_enabled = off);
INSERT INTO docs SELECT t, (t - 1) * 1000 + i, 'doc'
  FROM generate_series(1, 5) t, generate_series(1, 200) i;
-- lines1 refers to documents of type 1 only:
--   id 5 400 rows, id 7 300 rows, id 999 150 rows (no such document),
--   ids 11 .. 160 once each
CREATE TABLE lines1 (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines1 SELECT 1, 5 FROM generate_series(1, 400);
INSERT INTO lines1 SELECT 1, 7 FROM generate_series(1, 300);
INSERT INTO lines1 SELECT 1, 999 FROM generate_series(1, 150);
INSERT INTO lines1 SELECT 1, 10 + g FROM generate_series(1, 150) g;
-- lines2 refers to types 1 and 2 (600 and 400 rows):
--   (1, 5) 300 rows, (1, 7) 200, (2, 1005) 200, (2, 1999) 100 (no such
--   document), and 100 unique references into each of the two types
CREATE TABLE lines2 (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines2 SELECT 1, 5 FROM generate_series(1, 300);
INSERT INTO lines2 SELECT 1, 7 FROM generate_series(1, 200);
INSERT INTO lines2 SELECT 2, 1005 FROM generate_series(1, 200);
INSERT INTO lines2 SELECT 2, 1999 FROM generate_series(1, 100);
INSERT INTO lines2 SELECT 1, 10 + g FROM generate_series(1, 100) g;
INSERT INTO lines2 SELECT 2, 1010 + g FROM generate_series(1, 100) g;
-- lines5: 200 rows for each of the five types, 100 of them for document 5
-- of the type and 100 unique references
CREATE TABLE lines5 (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines5 SELECT t, (t - 1) * 1000 + 5 FROM generate_series(1, 5) t, generate_series(1, 100);
INSERT INTO lines5 SELECT t, (t - 1) * 1000 + 10 + g FROM generate_series(1, 5) t, generate_series(1, 100) g;
ANALYZE docs, lines1, lines2, lines5;
SELECT tablename, attname, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename IN ('docs', 'lines1', 'lines2', 'lines5')
   AND attname IN ('type', 'id', 'ref_type', 'ref_id')
 ORDER BY 1, 2;

--
-- One type.
--
-- Two pairs of columns are considered: the types (an MCV list on both
-- sides, left to eqjoinsel: 1.0 * 0.2 = 0.2) and the ids.  For the ids the
-- type column of the index is bound to the one value of lines1.ref_type.
-- The id is assumed to determine the type, so the clause on the types,
-- which the planner multiplies in, removes nothing that the lookups have
-- not already counted; our selectivity is divided by its estimate,
-- enum_join_sel = freq(lines1.ref_type = 1) * freq(docs.type = 1) = 0.2.
--   part of docs with that type      0.2
--   ndP_enum = 1000 * (1 - 0.8^1)    = 200 (bounds the keys left for the rest)
--   ids 5 and 7 found, 999 not       mass_found = 0.7, rest 0.15
--   match = 1 (150 remaining values, 198 remaining keys)
--   selectivity = (0.7 + 0.15 * 1) / 1000 / 0.2 = 0.00425
--   estimate = 1000 * 1000 * 0.2 * 0.00425      = 850
-- The standard estimate is 1000 * 1000 * 0.2 / 1000 = 200; the join returns
-- 850 rows.
--
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS refined,
       (SELECT count(*) FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS standard;
RESET pg_refjoinsel.enable;
-- the clauses in other places and orders
CALL trace('SELECT * FROM docs d JOIN lines1 l ON d.id = l.ref_id AND d.type = l.ref_type');
CALL trace('SELECT * FROM lines1 l, docs d WHERE d.type = l.ref_type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON (l.ref_type, l.ref_id) = (d.type, d.id)');
CREATE VIEW docs_ref AS SELECT type AS ref_type, id AS ref_id, body FROM docs;
CALL trace('SELECT * FROM lines1 l JOIN docs_ref d USING (ref_type, ref_id)');
CALL trace('SELECT * FROM lines1 l NATURAL JOIN docs_ref d');
-- outer joins: the clauses are not in equivalence classes there
CALL trace('SELECT * FROM lines1 l LEFT JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l RIGHT JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l FULL JOIN docs d ON d.type = l.ref_type AND d.id = l.ref_id');
SELECT est('SELECT * FROM lines1 l LEFT JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS left_join,
       est('SELECT * FROM lines1 l RIGHT JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS right_join,
       est('SELECT * FROM lines1 l FULL JOIN docs d ON d.type = l.ref_type AND d.id = l.ref_id') AS full_join;
-- A constant for the type as well: it wins over the enumeration, on both
-- sides (the planner derives d.type = 1 from l.ref_type = 1)
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.type = 1');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE l.ref_type = 1');
-- A constant binding restricts docs itself, and a remaining value of lines1
-- is taken to be in that part with probability ndP_const / ndP = 0.2:
--   1000 rows of lines1, 200 of docs, (0.7 + 0.15 * 0.2) / 200 -> 730
-- Doubtful: the same join gives 850 through the enumeration above, which is
-- also the actual number of rows; here every row of lines1 has type 1.
SELECT est('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.type = 1') AS constant_type;
-- a constant that contradicts the data: type 2 has none of the ids
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id WHERE d.type = 2');
-- without the clause on the types there is nothing to bind the column with
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id AND l.ref_type <> d.type');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id AND l.ref_type = d.type + 0');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id AND l.ref_type < d.type');
-- nor if the types are tied to a third table only
CREATE TABLE types (type int PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO types VALUES (1), (2), (3), (4), (5);
ANALYZE types;
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id JOIN types t ON t.type = d.type');
-- A clause on the types in the ON condition of an outer join to a third
-- table mentions only lines1 and docs, but it decides only whether that
-- third table matches; it does not filter the join of lines1 and docs, and
-- does not bind the type column
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id LEFT JOIN types t ON t.type = d.type AND l.ref_type = d.type');
CALL trace('SELECT * FROM docs d JOIN lines1 l ON l.ref_id = d.id LEFT JOIN types t ON l.ref_type = d.type');
SELECT est('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id LEFT JOIN types t ON t.type = d.type AND l.ref_type = d.type') AS refined,
       (SELECT count(*) FROM lines1 l JOIN docs d ON l.ref_id = d.id LEFT JOIN types t ON t.type = d.type AND l.ref_type = d.type) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id LEFT JOIN types t ON t.type = d.type AND l.ref_type = d.type') AS standard;
RESET pg_refjoinsel.enable;
-- in the ON condition of the pair's own join it binds, inner or outer
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_id = d.id AND l.ref_type = d.type LEFT JOIN types t ON t.type = d.type');
CALL trace('SELECT * FROM lines1 l LEFT JOIN docs d ON l.ref_id = d.id AND l.ref_type = d.type LEFT JOIN types t ON t.type = d.type');
CALL trace('SELECT * FROM types t RIGHT JOIN (lines1 l LEFT JOIN docs d ON l.ref_id = d.id AND l.ref_type = d.type) ON t.type = d.type');

--
-- Two types: every id is looked up under both.
--   part of docs with type 1 or 2    0.4,  ndP_enum = 400
--   found: 5, 7 (type 1), 1005 (type 2); not found: 1999
--   rest 0.2 over 200 values, 397 keys left: match = 1
--   types: enum_join_sel = 0.6 * 0.2 + 0.4 * 0.2 = 0.2
--   selectivity = (0.7 + 0.2 * 1) / 1000 / 0.2 = 0.0045
--   estimate = 1000 * 1000 * 0.2 * 0.0045 = 900
-- which is exact.  (An earlier version gave 390 here.)
--
CALL trace('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS refined,
       (SELECT count(*) FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS standard;
RESET pg_refjoinsel.enable;
CALL trace('SELECT * FROM lines2 l LEFT JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM docs d LEFT JOIN lines2 l ON l.ref_type = d.type AND l.ref_id = d.id') AS docs_left_join;
-- A condition on lines2.ref_id is applied to its MCV values: 1005 and 1999
-- are not probed.  The list of types that are tried does not change.
--   avail = sel(ref_id < 1000) = 0.6, 2 values excluded
--   F = 0.5 + (0.6 - 0.5) * 1 = 0.6, divided by 0.6 (the planner applies
--   the condition to lines2 itself) and by 0.2 (the types):
--   600 * 1000 * 0.2 * 0.6 / 0.6 / 0.2 / 1000 = 600 (601 with the planner's
--   0.6005 for the condition), and the join returns 600 rows
CALL trace('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE l.ref_id < 1000');
SELECT est('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE l.ref_id < 1000') AS refined,
       (SELECT count(*) FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE l.ref_id < 1000) AS actual;
-- A condition on the other column of lines2 cannot be applied to the
-- values.  Here the planner derives d.type = 1 from it, so the type column
-- of the index is bound by a constant (200 keys) rather than enumerated:
-- 5 and 7 are found, 1005 and 1999 are not (mass 0.3 missing).
--   match = 198/200 * 200/1000 = 0.198, F = 0.5 + 0.2 * 0.198 = 0.5396
--   600 * 200 * 0.5396 / 200 = 323.8
-- The join returns 600 rows: the condition removes exactly the references
-- of type 2, among them those that were not found, which are subtracted a
-- second time (the limitation the README states for conditions on other
-- columns).
SELECT est('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE l.ref_type = 1') AS refined,
       (SELECT count(*) FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE l.ref_type = 1) AS actual;
-- one value at a time is enough to see the order of the lookups
SET pg_refjoinsel.max_probes = 3;
CALL trace('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
RESET pg_refjoinsel.max_probes;

--
-- pg_refjoinsel.max_prefix_values
--
-- five types are more than the default of 4
SHOW pg_refjoinsel.max_prefix_values;
CALL trace('SELECT * FROM lines5 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM lines5 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS not_refined;
SET pg_refjoinsel.max_prefix_values = 5;
CALL trace('SELECT * FROM lines5 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
-- all of docs is covered: ndP_enum = ndP = 1000, enum_join_sel = 5 * 0.2 * 0.2
--   (0.5 + 0.5 * 1) / 1000 / 0.2 * 0.2 * 1000000 = 1000, which is exact
-- (the standard estimate is 200)
SELECT est('SELECT * FROM lines5 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS refined,
       (SELECT count(*) FROM lines5 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id) AS actual;
SET pg_refjoinsel.max_prefix_values = 64;
CALL trace('SELECT * FROM lines5 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
-- two types need 2
SET pg_refjoinsel.max_prefix_values = 1;
CALL trace('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SET pg_refjoinsel.max_prefix_values = 2;
CALL trace('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
-- 0 switches the feature off; constants still work
SET pg_refjoinsel.max_prefix_values = 0;
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.type = 1');
RESET pg_refjoinsel.max_prefix_values;

--
-- The MCV list of the type column must name every value
--
-- two frequent types and three that occur once: 5 distinct values, 2 listed
CREATE TABLE lines_tail (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_tail SELECT ref_type, ref_id FROM lines2;
INSERT INTO lines_tail VALUES (3, 2001), (4, 3001), (5, 4001);
-- every type occurs once or not at all: no MCV list
CREATE TABLE lines_uniq (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_uniq SELECT g % 5 + 1, 5 FROM generate_series(1, 5) g;
INSERT INTO lines_uniq SELECT 100 + g, 7 FROM generate_series(1, 5) g;
-- never analyzed, and analyzed with statistics switched off for the column
CREATE TABLE lines_raw (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_raw SELECT ref_type, ref_id FROM lines1;
CREATE TABLE lines_nostat (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
ALTER TABLE lines_nostat ALTER COLUMN ref_type SET STATISTICS 0;
INSERT INTO lines_nostat SELECT ref_type, ref_id FROM lines1;
ANALYZE lines_tail, lines_uniq, lines_nostat;
SELECT tablename, attname, n_distinct, most_common_vals
  FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename IN ('lines_tail', 'lines_uniq', 'lines_nostat')
 ORDER BY 1, 2;
CALL trace('SELECT * FROM lines_tail l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines_uniq l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines_raw l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines_nostat l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
-- Statistics that are out of date: the types and ids of the last ANALYZE
-- are what is looked up, here id 7 under type 1, although its rows now
-- refer to (2, 1005)
CREATE TABLE lines_stale (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_stale SELECT ref_type, ref_id FROM lines1;
ANALYZE lines_stale;
UPDATE lines_stale SET ref_type = 2, ref_id = 1005 WHERE ref_id = 7;
CALL trace('SELECT * FROM lines_stale l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
-- NULL types on either side are no obstacle
CREATE TABLE lines_null (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_null SELECT ref_type, ref_id FROM lines1;
INSERT INTO lines_null SELECT NULL, 5 FROM generate_series(1, 100);
ANALYZE lines_null;
CALL trace('SELECT * FROM lines_null l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');

--
-- The enumerated values are those of the statistics, whatever they are
--
-- types that docs does not have: nothing is found, and the part of docs
-- they select is empty
CREATE TABLE lines_other (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_other SELECT ref_type + 10, ref_id FROM lines2;
ANALYZE lines_other;
CALL trace('SELECT * FROM lines_other l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM lines_other l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS no_such_types;
-- hand-made statistics: four values claimed, complete or not
CREATE TABLE lines_made (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_made SELECT ref_type, ref_id FROM lines1;
ANALYZE lines_made;
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'lines_made',
           'attname', 'ref_type', 'inherited', false, 'n_distinct', 4::real,
           'most_common_vals', '{4,3,2,1}'::text,
           'most_common_freqs', '{0.25,0.25,0.25,0.25}'::real[]);
CALL trace('SELECT * FROM lines_made l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'lines_made',
           'attname', 'ref_type', 'inherited', false, 'n_distinct', 4.5::real);
CALL trace('SELECT * FROM lines_made l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'lines_made',
           'attname', 'ref_type', 'inherited', false, 'n_distinct', -0.004::real);
CALL trace('SELECT * FROM lines_made l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'lines_made',
           'attname', 'ref_type', 'inherited', false, 'n_distinct', 3::real);
CALL trace('SELECT * FROM lines_made l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');

--
-- A constant for one leading column and an enumeration for the next, and
-- two enumerated columns
--
-- vault: docs for two tenants.  Tenant 1 has the documents of docs, tenant 2
-- the same with ids shifted by 10000.
CREATE TABLE vault (tenant int, type int, id int, PRIMARY KEY (tenant, type, id))
    WITH (autovacuum_enabled = off);
INSERT INTO vault SELECT 1, type, id FROM docs;
INSERT INTO vault SELECT 2, type, id + 10000 FROM docs;
CREATE TABLE vlines (tenant int, ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO vlines SELECT 1, ref_type, ref_id FROM lines2;
INSERT INTO vlines SELECT 2, ref_type, ref_id + 10000 FROM lines2 WHERE ref_type = 1;
ANALYZE vault, vlines;
SELECT attname, n_distinct, most_common_vals, most_common_freqs FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename = 'vlines' ORDER BY 1;
-- tenant by constant, type by enumeration: two lookups per id
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.tenant = 1');
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.tenant = 2');
-- Both enumerated: 2 tenants * 2 types = 4 lookups per id, the default limit.
--   vlines.ref_id: 5 and 10005 with 0.1875 each, 7, 1005, 10007 with 0.125
--   each, 1999 with 0.0625 (not found); rest 0.1875
--   part of vault with these tenants and types: 1.0 * 0.4, ndP_enum = 800
--   enum_join_sel = (0.625 * 0.5 + 0.375 * 0.5) * (0.75 * 0.2 + 0.25 * 0.2) = 0.1
--   selectivity = (0.75 + 0.1875 * 1) / 2000 / 0.1 = 0.0046875
--   tenants 0.5, types 0.2: 1600 * 2000 * 0.5 * 0.2 * 0.0046875 = 1500
-- against 160 by the standard formula.  1500 is exact, by design: the ids
-- of tenant 2 are those of tenant 1 shifted by 10000, so an id determines
-- both its tenant and its type, as the estimate assumes.
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id') AS refined,
       (SELECT count(*) FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id') AS standard;
RESET pg_refjoinsel.enable;
CALL trace('SELECT * FROM vlines l LEFT JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id');
-- When the id does not determine the type the join is overestimated, as
-- the README says.  docs_dup has ids 1 .. 200 under both types 1 and 2.
--   lines_dup: (1, 5) 300 rows, (2, 7) 200, (1, 999) 100 (no such
--   document), and ids 11 .. 210 under each of the two types once
--   ref_id: 203 values; the MCV list has 5, 7, 999 with 0.3, 0.2, 0.1
--   and 100 of the others with 0.002 each.  32 are probed: 999 is not
--   found, the other 31 are (each under one type or the other).
--   docs_dup.id: 200 distinct values, 2 rows each, no MCV list
--   enum_join_sel = 0.6 * 0.5 + 0.4 * 0.5 = 0.5, ndP_enum = 200
--   F = 0.558 + 0.342 * 169/171 = 0.896
--   1000 * 400 * 0.5 * 0.896 / 200 / 0.5 = 1792
-- The join returns 880 rows: a reference of type 1 does not match the
-- document of type 2 with the same id, which the estimate counts.  The
-- standard estimate is 1000 * 400 * 0.5 / 203 = 985.
CREATE TABLE docs_dup (type int, id int, PRIMARY KEY (type, id)) WITH (autovacuum_enabled = off);
INSERT INTO docs_dup SELECT t, i FROM generate_series(1, 2) t, generate_series(1, 200) i;
CREATE TABLE lines_dup (ref_type int, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_dup SELECT 1, 5 FROM generate_series(1, 300);
INSERT INTO lines_dup SELECT 2, 7 FROM generate_series(1, 200);
INSERT INTO lines_dup SELECT 1, 999 FROM generate_series(1, 100);
INSERT INTO lines_dup SELECT t, 10 + g FROM generate_series(1, 2) t, generate_series(1, 200) g;
ANALYZE docs_dup, lines_dup;
-- ANALYZE lists the ids of docs_dup, each held twice, as common values;
-- replace that by statistics without a list
SELECT pg_clear_attribute_stats('rjs', 'docs_dup', 'id', false);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'docs_dup',
           'attname', 'id', 'inherited', false, 'null_frac', 0::real,
           'avg_width', 4, 'n_distinct', -0.5::real);
SELECT tablename, attname, n_distinct, array_length(most_common_freqs, 1) AS mcv_values,
       most_common_freqs[1:4] AS first_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename IN ('docs_dup', 'lines_dup')
 ORDER BY 1, 2;
CALL trace('SELECT * FROM lines_dup l JOIN docs_dup d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM lines_dup l JOIN docs_dup d ON l.ref_type = d.type AND l.ref_id = d.id') AS refined,
       (SELECT count(*) FROM lines_dup l JOIN docs_dup d ON l.ref_type = d.type AND l.ref_id = d.id) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM lines_dup l JOIN docs_dup d ON l.ref_type = d.type AND l.ref_id = d.id') AS standard;
RESET pg_refjoinsel.enable;
-- the product of the two counts is what is limited
SET pg_refjoinsel.max_prefix_values = 3;
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.tenant = 1');
RESET pg_refjoinsel.max_prefix_values;
-- only the second leading column is tied: the first stays unbound
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.ref_type = d.type AND l.ref_id = d.id');
-- only the first one
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_id = d.id');
-- an index that needs fewer lookups per id is preferred, whatever its length
CREATE INDEX vault_type_id ON vault (type, id);
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id');
CREATE INDEX vault_id ON vault (id);
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.tenant = d.tenant AND l.ref_type = d.type AND l.ref_id = d.id');
-- with the same number of lookups, the longer bound prefix
CALL trace('SELECT * FROM vlines l JOIN vault d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.tenant = 1 AND d.type = 1');
DROP INDEX vault_type_id, vault_id;

--
-- Types of different data types
--
SELECT pg_refjoinsel_attach('=(bigint,integer)');
CREATE TABLE lines_x (ref_type smallint, ref_id bigint) WITH (autovacuum_enabled = off);
INSERT INTO lines_x SELECT ref_type, ref_id FROM lines2;
CREATE TABLE lines_t (ref_type text, ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_t SELECT ref_type::text, ref_id FROM lines2;
ANALYZE lines_x, lines_t;
-- smallint against integer types, bigint against integer ids
CALL trace('SELECT * FROM lines_x l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM docs d LEFT JOIN lines_x l ON d.type = l.ref_type AND d.id = l.ref_id');
SELECT est('SELECT * FROM lines_x l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS cross_type;
-- a type column that has to be cast is not a column any more
CALL trace('SELECT * FROM lines_t l JOIN docs d ON l.ref_type::int = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines_t l JOIN docs d ON l.ref_type = d.type::text AND l.ref_id = d.id');

--
-- Text types, where the collation of the index has to agree with the clause
--
CREATE TABLE docs_c (tname text COLLATE "C", id int, PRIMARY KEY (tname, id))
    WITH (autovacuum_enabled = off);
INSERT INTO docs_c SELECT 'type ' || type, id FROM docs;
CREATE TABLE lines_c (ref_type text COLLATE "C", ref_id int) WITH (autovacuum_enabled = off);
INSERT INTO lines_c SELECT 'type ' || ref_type, ref_id FROM lines2;
ANALYZE docs_c, lines_c;
SELECT pg_refjoinsel_attach('=(text,text)');
CALL trace('SELECT * FROM lines_c l JOIN docs_c d ON l.ref_type = d.tname AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines_c l LEFT JOIN docs_c d ON l.ref_type = d.tname AND l.ref_id = d.id');
SELECT est('SELECT * FROM lines_c l JOIN docs_c d ON l.ref_type = d.tname AND l.ref_id = d.id') AS text_types,
       est('SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS integer_types;
-- compared under another collation, the index column is not bound
CALL trace('SELECT * FROM lines_c l JOIN docs_c d ON l.ref_type = d.tname COLLATE "POSIX" AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines_c l LEFT JOIN docs_c d ON l.ref_type = d.tname COLLATE "POSIX" AND l.ref_id = d.id');
CALL trace($$SELECT * FROM lines_c l JOIN docs_c d ON l.ref_id = d.id WHERE d.tname = 'type 1' COLLATE "POSIX"$$);
CALL trace($$SELECT * FROM lines_c l JOIN docs_c d ON l.ref_id = d.id WHERE d.tname = 'type 1'$$);
SELECT pg_refjoinsel_detach('=(text,text)');

--
-- Clauses on the leading column that cannot bind it
--
-- not an equality of two columns
CALL trace('SELECT * FROM lines1 l JOIN docs d ON (l.ref_type = d.type OR l.ref_type IS NULL) AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type IS NOT DISTINCT FROM d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type >= d.type AND l.ref_type <= d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type + 0 = d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = d.type + 0 AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type = ANY (ARRAY[d.type]) AND l.ref_id = d.id');
-- a prefix operator over columns of both tables
CREATE FUNCTION is_zero(int) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS
$$ BEGIN RETURN $1 = 0; END $$;
CREATE OPERATOR @=@ (RIGHTARG = int, FUNCTION = is_zero);
CALL trace('SELECT * FROM lines1 l JOIN docs d ON @=@ (l.ref_type - d.type) AND l.ref_id = d.id');
-- an equality operator that is not in the operator class of the index and
-- has no commutator: either way round it is not used
CREATE FUNCTION same_int(int, int) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS
$$ BEGIN RETURN $1 = $2; END $$;
CREATE OPERATOR === (LEFTARG = int, RIGHTARG = int, FUNCTION = same_int,
                     RESTRICT = eqsel, JOIN = eqjoinsel);
CALL trace('SELECT * FROM lines1 l JOIN docs d ON l.ref_type === d.type AND l.ref_id = d.id');
CALL trace('SELECT * FROM lines1 l JOIN docs d ON d.type === l.ref_type AND l.ref_id = d.id');
DROP OPERATOR === (int, int);
DROP OPERATOR @=@ (NONE, int);
-- A parameter for the type.  A custom plan sees a constant; in a generic
-- plan the parameter cannot be used for the lookups, but the planner has
-- put it into one equivalence class with both type columns, and the list of
-- lines2.ref_type binds the column instead: id 1005 is then found (under
-- type 2).
PREPARE by_type(int) AS
    SELECT * FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.type = $1;
SET pg_refjoinsel.trace = on;
SET plan_cache_mode = force_custom_plan;
EXPLAIN (COSTS OFF) EXECUTE by_type(1);
SET plan_cache_mode = force_generic_plan;
EXPLAIN (COSTS OFF) EXECUTE by_type(1);
RESET plan_cache_mode;
RESET pg_refjoinsel.trace;
DEALLOCATE by_type;

--
-- Privileges: the values of both type columns take part in the lookups
--
CREATE ROLE regress_rjs_alice;
GRANT USAGE ON SCHEMA rjs TO regress_rjs_alice;
GRANT SELECT (ref_id) ON lines2 TO regress_rjs_alice;
GRANT SELECT (id) ON docs TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.id FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
RESET SESSION AUTHORIZATION;
GRANT SELECT (ref_type) ON lines2 TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.id FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
RESET SESSION AUTHORIZATION;
REVOKE SELECT (ref_type) ON lines2 FROM regress_rjs_alice;
GRANT SELECT (type) ON docs TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.id FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
RESET SESSION AUTHORIZATION;
GRANT SELECT (ref_type) ON lines2 TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.id FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT d.id FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id') AS all_four_columns;
RESET SESSION AUTHORIZATION;
-- mixed: the tenant column bound by a constant needs the privilege too
GRANT SELECT (ref_type, ref_id) ON vlines TO regress_rjs_alice;
GRANT SELECT (type, id) ON vault TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.id FROM vlines l JOIN vault d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.tenant = 1');
RESET SESSION AUTHORIZATION;
GRANT SELECT (tenant) ON vault TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.id FROM vlines l JOIN vault d ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.tenant = 1');
RESET SESSION AUTHORIZATION;
-- row-level security on the table with the type list
ALTER TABLE lines2 ENABLE ROW LEVEL SECURITY;
CREATE POLICY all_rows ON lines2 USING (true);
GRANT SELECT ON lines2 TO regress_rjs_alice;
SET SESSION AUTHORIZATION regress_rjs_alice;
CALL trace('SELECT d.id FROM lines2 l JOIN docs d ON l.ref_type = d.type AND l.ref_id = d.id');
RESET SESSION AUTHORIZATION;
ALTER TABLE lines2 DISABLE ROW LEVEL SECURITY;

--
-- With the restriction estimator the parameterized scan of lines1 gets the
-- refined selectivity for the id clause: 1000 * 1.0 * 0.00365 = 3.65 rows
-- per document, 7 (1000 / 153) without
--
CREATE INDEX lines1_ref ON lines1 (ref_type, ref_id);
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_material = off;
SET enable_memoize = off;
SET enable_bitmapscan = off;
SET enable_seqscan = off;
SELECT explain_rows('SELECT * FROM docs d JOIN lines1 l ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.type = 1');
SELECT pg_refjoinsel_attach('=(integer,integer)', true);
SELECT explain_rows('SELECT * FROM docs d JOIN lines1 l ON l.ref_type = d.type AND l.ref_id = d.id WHERE d.type = 1');
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;
RESET enable_memoize;
RESET enable_bitmapscan;
RESET enable_seqscan;

--
-- Bytea references, as a composite key usually looks
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
CREATE TABLE bdocs (type bytea, id bytea, PRIMARY KEY (type, id)) WITH (autovacuum_enabled = off);
INSERT INTO bdocs SELECT k(type), k(id) FROM docs;
CREATE TABLE blines (ref_type bytea, ref_id bytea) WITH (autovacuum_enabled = off);
INSERT INTO blines SELECT k(ref_type), k(ref_id) FROM lines2;
ANALYZE bdocs, blines;
CALL trace('SELECT * FROM blines l JOIN bdocs d ON l.ref_type = d.type AND l.ref_id = d.id');
SELECT est('SELECT * FROM blines l JOIN bdocs d ON l.ref_type = d.type AND l.ref_id = d.id') AS bytea_refs;

SELECT pg_refjoinsel_detach_all();

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP ROLE regress_rjs_alice;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
