--
-- joins: join types and clause shapes.  Semi and anti joins, outer joins
-- above other outer joins, clauses that are not "column = column", and
-- constructs that reach the estimators through other paths (IS DISTINCT
-- FROM, IN lists, OR, row comparisons).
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
-- fact.x: k(1) 400 rows, k(2) 300, k(3) 150, 150 unique values (MCV list),
-- with an index.  dim.y: 200 distinct keys with k(1) and k(3), without k(2),
-- in a plain (not unique) index, so that the planner cannot turn a semi join
-- into an inner join.  other.z: 50 unique keys.
--
CREATE TABLE fact (id int, x bytea, x2 bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT g, k(n), k(n)
      FROM (SELECT g, CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2
                           WHEN g <= 850 THEN 3 ELSE g + 150 END AS n
              FROM generate_series(1, 1000) g) s;
CREATE INDEX fact_x ON fact (x);
CREATE TABLE dim (y bytea, y2 bytea, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim VALUES (k(1), k(1), 1), (k(3), k(3), 3);
INSERT INTO dim SELECT k(1000 + g), k(1000 + g), g FROM generate_series(1, 198) g;
CREATE INDEX dim_y ON dim (y);
CREATE INDEX dim_y2 ON dim (y2);
CREATE TABLE other (z bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO other SELECT k(1000 + g), g FROM generate_series(1, 50) g;
ANALYZE fact, dim, other;
-- inner join: (0.55 + 0.15) / 200 * 200000 = 700
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y') AS inner_join;

--
-- Semi and anti joins.  Their size is left to the standard estimator.
--
SELECT est('SELECT * FROM fact f WHERE EXISTS (SELECT 1 FROM dim d WHERE d.y = f.x)') AS semi_exists,
       est('SELECT * FROM fact f WHERE f.x IN (SELECT y FROM dim)') AS semi_in,
       est('SELECT * FROM fact f WHERE f.x = ANY (SELECT y FROM dim)') AS semi_any,
       est('SELECT * FROM fact f WHERE NOT EXISTS (SELECT 1 FROM dim d WHERE d.y = f.x)') AS anti_not_exists,
       est('SELECT f.* FROM fact f LEFT JOIN dim d ON d.y = f.x WHERE d.y IS NULL') AS anti_left_join,
       est('SELECT * FROM dim d WHERE EXISTS (SELECT 1 FROM fact f WHERE d.y = f.x)') AS semi_reversed,
       est('SELECT * FROM dim d WHERE NOT EXISTS (SELECT 1 FROM fact f WHERE d.y = f.x)') AS anti_reversed;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f WHERE EXISTS (SELECT 1 FROM dim d WHERE d.y = f.x)') AS semi_exists,
       est('SELECT * FROM fact f WHERE f.x IN (SELECT y FROM dim)') AS semi_in,
       est('SELECT * FROM fact f WHERE f.x = ANY (SELECT y FROM dim)') AS semi_any,
       est('SELECT * FROM fact f WHERE NOT EXISTS (SELECT 1 FROM dim d WHERE d.y = f.x)') AS anti_not_exists,
       est('SELECT f.* FROM fact f LEFT JOIN dim d ON d.y = f.x WHERE d.y IS NULL') AS anti_left_join,
       est('SELECT * FROM dim d WHERE EXISTS (SELECT 1 FROM fact f WHERE d.y = f.x)') AS semi_reversed,
       est('SELECT * FROM dim d WHERE NOT EXISTS (SELECT 1 FROM fact f WHERE d.y = f.x)') AS anti_reversed;
RESET pg_refjoinsel.enable;
-- With the join estimator alone nothing inside a semi or anti join is
-- refined.  To cost such a join the planner also asks for the inner-join
-- selectivity of its clauses (compute_semi_anti_join_factors), with a
-- made-up SpecialJoinInfo of type JOIN_INNER; a clause that crosses a semi
-- or anti join is left alone in that request too.  Nothing is probed, and
-- nothing is traced (an earlier version probed here).
CALL trace('SELECT * FROM fact f WHERE EXISTS (SELECT 1 FROM dim d WHERE d.y = f.x)');
CALL trace('SELECT * FROM fact f WHERE f.x IN (SELECT y FROM dim)');
CALL trace('SELECT * FROM fact f WHERE NOT EXISTS (SELECT 1 FROM dim d WHERE d.y = f.x)');
CALL trace('SELECT f.* FROM fact f LEFT JOIN dim d ON d.y = f.x WHERE d.y IS NULL');
CALL trace('SELECT * FROM dim d WHERE EXISTS (SELECT 1 FROM fact f WHERE d.y = f.x)');
CALL trace('SELECT * FROM dim d WHERE NOT EXISTS (SELECT 1 FROM fact f WHERE d.y = f.x)');
-- The parameterized index scan inside an anti join.  other.z has 50 unique
-- keys, none of them frequent in fact: (0.15 * 50/150) / 50 = 0.001.
-- With the join estimator alone the scan of fact is estimated at
-- 1000 / 153 = 7 rows per key, as without the extension.
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_bitmapscan = off;
SET enable_material = off;
SET enable_memoize = off;
SELECT explain_rows('SELECT * FROM other o WHERE NOT EXISTS (SELECT 1 FROM fact f WHERE o.z = f.x)');
-- The cost of the nested-loop semi join depends on how many rows of fact a
-- key is expected to match if it matches at all, which comes from that
-- inner-join selectivity: it is the same as without the extension.
SELECT plan_cost('SELECT * FROM other o WHERE EXISTS (SELECT 1 FROM fact f WHERE o.z = f.x)')
       = plan_cost_disabled('SELECT * FROM other o WHERE EXISTS (SELECT 1 FROM fact f WHERE o.z = f.x)')
       AS semi_join_cost_unchanged;
-- With the restriction estimator the scan is refined, as documented:
-- 1000 * 0.001 = 1 row per key.
SELECT pg_refjoinsel_attach('=(bytea,bytea)', true);
SELECT explain_rows('SELECT * FROM other o WHERE NOT EXISTS (SELECT 1 FROM fact f WHERE o.z = f.x)');
SELECT explain_rows('SELECT * FROM other o WHERE EXISTS (SELECT 1 FROM fact f WHERE o.z = f.x)');
SET pg_refjoinsel.enable = off;
SELECT explain_rows('SELECT * FROM other o WHERE NOT EXISTS (SELECT 1 FROM fact f WHERE o.z = f.x)');
RESET pg_refjoinsel.enable;
SELECT pg_refjoinsel_detach('=(bytea,bytea)');
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_bitmapscan;
RESET enable_material;
RESET enable_memoize;
-- NOT IN is not a join at all
CALL trace('SELECT * FROM fact f WHERE f.x NOT IN (SELECT y FROM dim)');
-- A semi join to a unique key is an inner join to the planner, which drops
-- the semi join from its list: the clause is refined as for the inner join.
--   (0.15 * 50/150) / 50 * 1000 * 50 = 50 (the floor, 0.1 * 50/150, is lower)
CALL trace('SELECT * FROM fact f WHERE EXISTS (SELECT 1 FROM other o WHERE o.z = f.x)');
SELECT est('SELECT * FROM fact f WHERE EXISTS (SELECT 1 FROM other o WHERE o.z = f.x)') AS semi_to_unique,
       est('SELECT * FROM fact f JOIN other o ON o.z = f.x') AS inner_join,
       (SELECT count(*) FROM fact f WHERE EXISTS (SELECT 1 FROM other o WHERE o.z = f.x)) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f WHERE EXISTS (SELECT 1 FROM other o WHERE o.z = f.x)') AS standard;
RESET pg_refjoinsel.enable;
-- A semi join whose inner side is a join: the clauses inside the subquery
-- are refined, the clause that crosses the semi join is not
CALL trace('SELECT * FROM other o WHERE EXISTS (SELECT 1 FROM fact f JOIN dim d ON f.x = d.y WHERE f.x2 = o.z)');
CALL trace('SELECT * FROM other o WHERE NOT EXISTS (SELECT 1 FROM fact f JOIN dim d ON f.x = d.y WHERE f.x2 = o.z)');

--
-- Outer joins above outer joins.  A column that a lower outer join can
-- set to NULL does not match its index any more.
--
-- two left joins in a chain: fact against dim is probed
CALL trace('SELECT * FROM other o LEFT JOIN dim d ON o.z = d.y LEFT JOIN fact f ON d.y = f.x');
CALL trace('SELECT * FROM fact f LEFT JOIN dim d ON d.y = f.x LEFT JOIN other o ON o.z = d.y');
-- The probed column comes out of a full join: "no usable index", though
-- the index is there.
CALL trace('SELECT * FROM other o FULL JOIN dim d ON o.z = d.y FULL JOIN fact f ON d.y = f.x');
CALL trace('SELECT * FROM (other o LEFT JOIN dim d ON o.z = d.y) FULL JOIN fact f ON d.y = f.x');
SELECT est('SELECT * FROM (other o LEFT JOIN dim d ON o.z = d.y) FULL JOIN fact f ON d.y = f.x') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM (other o LEFT JOIN dim d ON o.z = d.y) FULL JOIN fact f ON d.y = f.x') AS standard;
RESET pg_refjoinsel.enable;
-- the MCV column coming out of an outer join is no obstacle
CALL trace('SELECT * FROM (other o LEFT JOIN fact f ON o.z = f.x2) FULL JOIN dim d ON d.y = f.x');
-- right and full joins of two tables
CALL trace('SELECT * FROM fact f RIGHT JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f FULL JOIN dim d ON f.x = d.y');
-- an outer join that the WHERE clause turns into an inner join
CALL trace('SELECT * FROM fact f LEFT JOIN dim d ON f.x = d.y WHERE d.n > 0');

--
-- Clauses that are not "column = column of another table"
--
-- expressions on either side: not considered, not traced
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x || ''\x''::bytea = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y || ''\x''::bytea');
CALL trace('SELECT * FROM fact f JOIN dim d ON substring(f.x from 1 for 2) = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON coalesce(f.x, ''\x''::bytea) = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = (SELECT d.y)');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = CASE WHEN d.n > 0 THEN d.y END');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x || ''\x''::bytea = d.y') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x || ''\x''::bytea = d.y') AS standard;
RESET pg_refjoinsel.enable;
-- a cast that changes nothing is dropped by the parser
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x::bytea = d.y::bytea');
-- both columns of one table
CALL trace('SELECT * FROM fact f WHERE f.x = f.x2');
CALL trace('SELECT * FROM fact f JOIN dim d ON d.y = d.y2');
-- ... also when a join to another table is around
CALL trace('SELECT * FROM dim d JOIN fact f ON f.x = d.y WHERE f.x = f.x2');
-- comparisons with constants and parameters
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = ''\x0001'' AND d.y = ''\x0001''');
CALL trace('SELECT * FROM fact f WHERE f.x = ''\x0001''');
SELECT est('SELECT * FROM fact f WHERE f.x = ''\x0001''') AS const_mcv,
       est('SELECT * FROM fact f WHERE f.x = ''\x0064''') AS const_other,
       est('SELECT * FROM dim d WHERE d.y = ''\x0001''') AS const_dim;
-- a constant in the equivalence class leaves no join clause
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE d.y = ''\x0001''');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y WHERE f.x = ''\x0001''');
-- other operators
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x <> d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x < d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x >= d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x LIKE d.y');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x <> d.y') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x <> d.y') AS standard;
RESET pg_refjoinsel.enable;
-- no join clause at all
CALL trace('SELECT * FROM fact f CROSS JOIN dim d');
CALL trace('SELECT * FROM fact f JOIN dim d ON true');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.id = d.n');

--
-- Constructs that reach the join estimator with a pair of columns.
-- The planner calls it for each of these, so they are refined too.
--
-- NATURAL and USING are plain equalities
CREATE VIEW dim_x AS SELECT y AS x, n FROM dim;
CALL trace('SELECT * FROM fact f JOIN dim_x d USING (x)');
CALL trace('SELECT * FROM fact f NATURAL JOIN dim_x d');
-- the clause next to others, under AND, with a volatile neighbour
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y AND f.id > d.n AND random() < 2');
-- two equalities between the same tables: two pairs
--   0.0035 * 0.0035 * 200000 = 2.45
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y AND f.x2 = d.y2');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y AND f.x2 = d.y2') AS two_clauses;
-- a row comparison is the same thing
CALL trace('SELECT * FROM fact f JOIN dim d ON (f.x, f.x2) = (d.y, d.y2)');
SELECT est('SELECT * FROM fact f JOIN dim d ON (f.x, f.x2) = (d.y, d.y2)') AS row_comparison;
-- OR: s1 + s2 - s1 * s2 = 0.00698775 -> 1397.55
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y OR f.x2 = d.y2');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y OR f.x2 = d.y2') AS or_clause;
-- IS DISTINCT FROM and IS NOT TRUE: 1 - s = 0.9965 -> 199300
-- (NOT (a = b) becomes a <> b, which has estimators of its own)
CALL trace('SELECT * FROM fact f JOIN dim d ON NOT (f.x = d.y)');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x IS DISTINCT FROM d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON (f.x = d.y) IS NOT TRUE');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x IS DISTINCT FROM d.y') AS is_distinct,
       est('SELECT * FROM fact f JOIN dim d ON f.x IS NOT DISTINCT FROM d.y') AS is_not_distinct;
-- IN with columns of the other table, and = ANY over an array of them
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x IN (d.y, d.y2)');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = ANY (ARRAY[d.y, d.y2])');
CALL trace('SELECT * FROM fact f JOIN dim d ON d.y = ANY (ARRAY[f.x, f.x2])');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x <> ALL (ARRAY[d.y, d.y2])');
-- an array column, an array constant
CREATE TABLE arr (ys bytea[]) WITH (autovacuum_enabled = off);
INSERT INTO arr SELECT ARRAY[k(g), k(g + 1)] FROM generate_series(1, 20) g;
ANALYZE arr;
CALL trace('SELECT * FROM fact f JOIN arr a ON f.x = ANY (a.ys)');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = ANY (''{"\\\\x0001","\\\\x0002"}''::bytea[]) AND d.y = ANY (''{"\\\\x0001"}''::bytea[])');
-- NULLIF and CASE use the operator without estimating it as a clause
CALL trace('SELECT nullif(f.x, d.y) FROM fact f JOIN dim d ON f.id = d.n');
CALL trace('SELECT CASE f.x WHEN d.y THEN 1 END FROM fact f JOIN dim d ON f.id = d.n');
-- a join clause in the HAVING clause and in a window partition
CALL trace('SELECT f.x, count(*) FROM fact f JOIN dim d ON f.x = d.y GROUP BY f.x, d.y HAVING f.x = d.y');
CALL trace('SELECT count(*) OVER (PARTITION BY f.x = d.y) FROM fact f JOIN dim d ON f.id = d.n');
-- grouping, DISTINCT and ordering by the join column
CALL trace('SELECT DISTINCT f.x FROM fact f JOIN dim d ON f.x = d.y ORDER BY f.x');
-- three tables whose columns are all equal: every pair is considered, none
-- is refined (see the eclass test)
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y JOIN other o ON o.z = d.y');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y JOIN other o ON o.z = d.y') AS three_tables;

SELECT pg_refjoinsel_detach('=(bytea,bytea)');

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
