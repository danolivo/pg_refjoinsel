--
-- eclass: columns that the query equates with more than one other column.
-- The planner puts them into one equivalence class and derives a clause for
-- every pair.  A pair is refined only if every other column of its class
-- has an MCV list; clauses of outer joins are not in classes and stand
-- alone.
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
-- fact.x and fact.x2: k(1) 400 rows, k(2) 300, k(3) 150, 150 unique values.
-- small.x: the same distribution in 100 rows.
-- p, q, r: 200 unique keys each; p and q have k(1) and k(3), r has none of
-- the frequent values.
--
CREATE TABLE fact (id int, x bytea, x2 bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT g, k(n), k(n)
      FROM (SELECT g, CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2
                           WHEN g <= 850 THEN 3 ELSE g + 150 END AS n
              FROM generate_series(1, 1000) g) s;
CREATE TABLE small (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO small
    SELECT k(CASE WHEN g <= 40 THEN 1 WHEN g <= 70 THEN 2 WHEN g <= 85 THEN 3 ELSE g + 915 END)
      FROM generate_series(1, 100) g;
CREATE TABLE p (id bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO p VALUES (k(1), 1), (k(3), 3);
INSERT INTO p SELECT k(1000 + g), g FROM generate_series(1, 198) g;
CREATE TABLE q (id bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO q SELECT id, n FROM p;
CREATE TABLE r (id bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO r SELECT k(1000 + g), g FROM generate_series(1, 200) g;
ANALYZE fact, small, p, q, r;

--
-- Two columns: the pair is refined.
--   (0.55 + 0.15) / 200 * 200000 = 700
--
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id');
SELECT est('SELECT * FROM fact f JOIN p ON f.x = p.id') AS fact_p,
       est('SELECT * FROM small s JOIN p ON s.x = p.id') AS small_p;

--
-- Three columns, two of them without MCV list: every pair is considered,
-- none is refined
--
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON p.id = q.id');
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON f.x = q.id');
CALL trace('SELECT * FROM fact f, p, q WHERE q.id = p.id AND q.id = f.x');
SELECT est('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON p.id = q.id') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON p.id = q.id') AS standard;
RESET pg_refjoinsel.enable;
SELECT count(*) AS actual FROM fact f JOIN p ON f.x = p.id JOIN q ON p.id = q.id;
-- the pair of fact and p is not refined either when it is all that is left
-- to estimate, as in the scan of a subquery's join
CALL trace('SELECT * FROM (SELECT f.x, p.id FROM fact f JOIN p ON f.x = p.id) s JOIN q ON s.id = q.id');
-- four columns
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON p.id = q.id JOIN r ON q.id = r.id');
-- the third member is the output column of a subquery that is planned on
-- its own: not a table column, so nothing is known about it
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN (SELECT id FROM q OFFSET 0) s ON p.id = s.id');
-- two classes that share a table, but no column
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON f.x2 = q.id');
-- Each pair: k(1), k(3) found, k(2) not, F = 0.7.  With fact.id <= 500:
--   500 * 200 * 200 * 0.0035^2 = 245
-- The condition keeps k(1) and 100 rows of k(2): the join returns 400 rows.
SELECT est('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON f.x2 = q.id WHERE f.id <= 500') AS two_classes,
       (SELECT count(*) FROM fact f JOIN p ON f.x = p.id JOIN q ON f.x2 = q.id WHERE f.id <= 500) AS actual;

--
-- The third column has an MCV list: clauses between two MCV columns are
-- estimated by eqjoinsel from the lists, and the pairs with p are refined
--
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN small s ON s.x = p.id');
CALL trace('SELECT * FROM fact f JOIN small s ON f.x = s.x JOIN p ON s.x = p.id');
-- two columns of one table
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id AND f.x2 = p.id');
-- with a fourth column without MCV list: not refined
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN small s ON s.x = p.id JOIN q ON q.id = s.x');
-- The estimate of the three-way join depends on which of the derived
-- clauses the planner uses for the second join:
--   fact with p              700 rows
--   then small.x = fact.x    (MCV lists: 0.16 + 0.09 + 0.0225, plus the
--                            tails) 700 * 100 * 0.27265 = 19086
-- the join returns 18265 rows.
SELECT est('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN small s ON s.x = p.id') AS refined,
       (SELECT count(*) FROM fact f JOIN p ON f.x = p.id JOIN small s ON s.x = p.id) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN small s ON s.x = p.id') AS standard;
RESET pg_refjoinsel.enable;

--
-- Other members of a class
--
-- a constant: the columns are compared with it, no join clause is left
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id WHERE p.id = ''\x0001''');
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON p.id = q.id WHERE f.x = ''\x0001''');
-- a constant in another class does not matter
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON q.n = p.n WHERE q.id = ''\x0001''');
-- an expression
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN q ON p.id = q.id || ''\x''::bytea');
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id AND p.id = f.x2 || ''\x''::bytea');
-- a column of something that is not a table
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN (VALUES (''\x0001''::bytea), (''\x0002'')) v (z) ON v.z = p.id');
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id JOIN unnest(ARRAY[''\x0001''::bytea]) u (z) ON u.z = f.x');
-- A table that is only tested with IN or EXISTS is a member like any other:
-- the planner treats the clause of a semi join as it does that of an inner
-- join
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id WHERE f.x IN (SELECT id FROM q)');
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id WHERE EXISTS (SELECT 1 FROM q WHERE q.id = p.id)');
-- but not with NOT EXISTS.  The clause between p and r crosses the anti
-- join and is left alone without a trace line.
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id WHERE NOT EXISTS (SELECT 1 FROM r WHERE r.id = p.id)');
-- a self-join on the key, which the planner removes
CALL trace('SELECT * FROM fact f JOIN p p1 ON f.x = p1.id JOIN p p2 ON p1.id = p2.id');
-- a join to a unique key that nothing else uses, removed as well
CALL trace('SELECT f.*, p.* FROM fact f JOIN p ON f.x = p.id LEFT JOIN q ON p.id = q.id');

--
-- Outer joins: their clauses are not in equivalence classes
--
CALL trace('SELECT * FROM fact f LEFT JOIN p ON f.x = p.id LEFT JOIN q ON p.id = q.id');
CALL trace('SELECT * FROM fact f JOIN p ON f.x = p.id LEFT JOIN q ON p.id = q.id');
CALL trace('SELECT * FROM fact f LEFT JOIN p ON f.x = p.id LEFT JOIN q ON f.x = q.id');
CALL trace('SELECT * FROM fact f FULL JOIN p ON f.x = p.id FULL JOIN q ON f.x = q.id');
-- fact with p: 700, each of them finds its key in q: 700
-- fact with p and, from fact again, with q: 700 * 0.0035 * 200 = 490, kept
-- at 1000 by the left joins
SELECT est('SELECT * FROM fact f JOIN p ON f.x = p.id LEFT JOIN q ON p.id = q.id') AS inner_then_left,
       est('SELECT * FROM fact f LEFT JOIN p ON f.x = p.id LEFT JOIN q ON f.x = q.id') AS two_left_joins;
-- an inner join above: the class has three members again
CALL trace('SELECT * FROM q JOIN (fact f LEFT JOIN p ON f.x = p.id) ON q.id = f.x');
CALL trace('SELECT * FROM q JOIN (p LEFT JOIN fact f ON f.x = p.id) ON q.id = p.id');

--
-- With the restriction estimator the same rule holds for the parameterized
-- scans
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
CREATE INDEX fact_x ON fact (x);
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_material = off;
SET enable_memoize = off;
SET enable_bitmapscan = off;
CALL trace('SELECT * FROM p JOIN q ON p.id = q.id JOIN fact f ON f.x = p.id WHERE p.n < 5');
SELECT explain_rows('SELECT * FROM p JOIN q ON p.id = q.id JOIN fact f ON f.x = p.id WHERE p.n < 5');
-- A partitioned table as the side with the MCV list.  The planner also
-- estimates the clauses for each partition, with the partition's column;
-- the class holds the column of the partitioned table, which the partition
-- column is translated to.  In a class of three, every pair is refused,
-- the partitions' pairs included.
CREATE TABLE fact_parts (id int, x bytea) PARTITION BY RANGE (id);
CREATE TABLE fact_parts_1 PARTITION OF fact_parts FOR VALUES FROM (1) TO (501);
CREATE TABLE fact_parts_2 PARTITION OF fact_parts FOR VALUES FROM (501) TO (1001);
INSERT INTO fact_parts SELECT id, x FROM fact;
CREATE INDEX ON fact_parts (x);
ANALYZE fact_parts;
CALL trace('SELECT * FROM fact_parts f JOIN p ON f.x = p.id JOIN q ON p.id = q.id');
SELECT explain_rows('SELECT * FROM fact_parts f JOIN p ON f.x = p.id JOIN q ON p.id = q.id');
-- in a class of two, the partitions' pairs are refined with the
-- partitions' own statistics
CALL trace('SELECT * FROM fact_parts f JOIN p ON f.x = p.id');
SELECT explain_rows('SELECT * FROM fact_parts f JOIN p ON f.x = p.id');
SET enable_partitionwise_join = on;
CREATE TABLE p_parts (id bytea, n int) PARTITION BY RANGE (n);
CREATE TABLE p_parts_1 PARTITION OF p_parts FOR VALUES FROM (0) TO (100);
CREATE TABLE p_parts_2 PARTITION OF p_parts FOR VALUES FROM (100) TO (1000);
INSERT INTO p_parts SELECT id, n FROM p;
CREATE INDEX ON p_parts (id);
ANALYZE p_parts;
CALL trace('SELECT * FROM fact_parts f JOIN p_parts pp ON f.x = pp.id JOIN q ON pp.id = q.id');
RESET enable_partitionwise_join;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;
RESET enable_memoize;
RESET enable_bitmapscan;

SELECT pg_refjoinsel_detach_all();

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
