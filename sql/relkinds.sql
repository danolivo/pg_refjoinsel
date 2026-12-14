--
-- relkinds: the kinds of relation on either side of the join.  Ordinary,
-- temporary and unlogged tables and materialized views qualify; partitioned
-- tables, inheritance parents, views that are not flattened, and everything
-- that is not a table do not.  Also statistics states: MCV lists on both
-- sides or on neither, empty tables, NULL-only columns, hand-made statistics.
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
-- fact.x: k(1) 400 rows, k(2) 300, k(3) 150, 150 unique values (MCV list);
-- dim.y: 200 unique keys with k(1) and k(3), without k(2) (no MCV list).
--
CREATE TABLE fact (id int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT g, k(CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2 WHEN g <= 850 THEN 3 ELSE g + 150 END)
      FROM generate_series(1, 1000) g;
CREATE TABLE dim (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
INSERT INTO dim VALUES (k(1), 1), (k(3), 3);
INSERT INTO dim SELECT k(1000 + g), g FROM generate_series(1, 198) g;
ANALYZE fact, dim;
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');

--
-- Statistics
--
-- an MCV list on both sides: eqjoinsel() matches the lists itself
CREATE TABLE fact2 (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact2 SELECT k(g % 5) FROM generate_series(1, 100) g;
CREATE INDEX fact2_x ON fact2 (x);
CREATE INDEX fact_x ON fact (x);
ANALYZE fact2;
CALL trace('SELECT * FROM fact f JOIN fact2 f2 ON f.x = f2.x');
SELECT est('SELECT * FROM fact f JOIN fact2 f2 ON f.x = f2.x') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN fact2 f2 ON f.x = f2.x') AS standard;
RESET pg_refjoinsel.enable;
DROP INDEX fact_x;
-- on neither side
CREATE TABLE dim2 (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO dim2 SELECT k(g) FROM generate_series(1, 50) g;
ANALYZE dim2;
CALL trace('SELECT * FROM dim d JOIN dim2 d2 ON d.y = d2.y');
-- neither table analyzed: without statistics there is no MCV list
CREATE TABLE raw1 (x bytea) WITH (autovacuum_enabled = off);
CREATE TABLE raw2 (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO raw1 SELECT x FROM fact;
INSERT INTO raw2 SELECT y FROM dim;
CALL trace('SELECT * FROM raw1 r1 JOIN raw2 r2 ON r1.x = r2.y');
-- the MCV side has no index, the indexed side has no statistics but a
-- unique index: fine; the other way round there is nothing to probe with
CALL trace('SELECT * FROM fact f JOIN raw2 r2 ON f.x = r2.y');
CALL trace('SELECT * FROM raw1 r1 JOIN dim d ON r1.x = d.y');
-- statistics switched off for the column
CREATE TABLE fact_nostat (x bytea) WITH (autovacuum_enabled = off);
ALTER TABLE fact_nostat ALTER COLUMN x SET STATISTICS 0;
INSERT INTO fact_nostat SELECT x FROM fact;
ANALYZE fact_nostat;
CALL trace('SELECT * FROM fact_nostat f JOIN dim d ON f.x = d.y');
-- A statistics target of 1: one MCV value.  (ANALYZE then samples 300
-- rows, so the table has only 100: k(1) 40 times, k(2) 30, k(3) 15, ...)
--   (0.4 + 0.6 * min(1, 2/2)) / 200 * 100 * 200 = 100
CREATE TABLE fact_stat1 (x bytea) WITH (autovacuum_enabled = off);
ALTER TABLE fact_stat1 ALTER COLUMN x SET STATISTICS 1;
INSERT INTO fact_stat1 SELECT x FROM fact WHERE id % 10 = 0;
ANALYZE fact_stat1;
SELECT most_common_vals, most_common_freqs FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename = 'fact_stat1';
CALL trace('SELECT * FROM fact_stat1 f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact_stat1 f JOIN dim d ON f.x = d.y') AS one_mcv;
-- an MCV list longer than max_probes (default 32) and than its maximum
CREATE TABLE fact_many (x bytea) WITH (autovacuum_enabled = off);
ALTER TABLE fact_many ALTER COLUMN x SET STATISTICS 400;
INSERT INTO fact_many SELECT k(g % 300 + 1000) FROM generate_series(1, 1200) g;
ANALYZE fact_many;
SELECT array_length(most_common_vals::text::bytea[], 1) AS mcv_values
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename = 'fact_many';
-- 300 values with frequency 1/300 each, and nothing else.  The first 32
-- are k(1000) .. k(1031), of which dim has 31:
--   (31/300 + 268/300 * 169/268) / 200 * 1200 * 200 = 800
-- (in extrapolate mode the same: the hit ratio 32/33 is not lower)
CALL trace('SELECT * FROM fact_many f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact_many f JOIN dim d ON f.x = d.y') AS probes_32;
-- every value looked up: 198 found, and nothing is left for the rest:
--   198/300 / 200 * 1200 * 200 = 792, which is exact (the floor,
--   1/300 * 1, is far below)
SET pg_refjoinsel.max_probes = 1000;
CALL trace('SELECT * FROM fact_many f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact_many f JOIN dim d ON f.x = d.y') AS estimate,
       (SELECT count(*) FROM fact_many f JOIN dim d ON f.x = d.y) AS actual;
RESET pg_refjoinsel.max_probes;
-- a column of NULLs only, on the MCV side and on the probed side
CREATE TABLE nulls_m (x bytea) WITH (autovacuum_enabled = off);
CREATE TABLE nulls_p (y bytea) WITH (autovacuum_enabled = off);
INSERT INTO nulls_m SELECT NULL FROM generate_series(1, 100);
INSERT INTO nulls_p SELECT NULL FROM generate_series(1, 100);
CREATE INDEX nulls_p_y ON nulls_p (y);
ANALYZE nulls_m, nulls_p;
SELECT tablename, null_frac, n_distinct FROM pg_stats
 WHERE schemaname = 'rjs' AND tablename LIKE 'nulls%' ORDER BY 1;
CALL trace('SELECT * FROM nulls_m m JOIN dim d ON m.x = d.y');
CALL trace('SELECT * FROM fact f JOIN nulls_p p ON f.x = p.y');
SELECT est('SELECT * FROM nulls_m m JOIN dim d ON m.x = d.y') AS null_mcv_side,
       est('SELECT * FROM fact f JOIN nulls_p p ON f.x = p.y') AS null_probed_side;
-- empty tables: never analyzed, analyzed, and truncated after ANALYZE
CREATE TABLE empty_m (x bytea) WITH (autovacuum_enabled = off);
CREATE TABLE empty_p (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
CALL trace('SELECT * FROM empty_m m JOIN dim d ON m.x = d.y');
CALL trace('SELECT * FROM fact f JOIN empty_p p ON f.x = p.y');
SELECT est('SELECT * FROM fact f JOIN empty_p p ON f.x = p.y') AS empty_never_analyzed;
ANALYZE empty_m, empty_p;
CALL trace('SELECT * FROM empty_m m JOIN dim d ON m.x = d.y');
CALL trace('SELECT * FROM fact f JOIN empty_p p ON f.x = p.y');
CALL trace('SELECT * FROM empty_m m JOIN empty_p p ON m.x = p.y');
SELECT est('SELECT * FROM fact f JOIN empty_p p ON f.x = p.y') AS empty_analyzed;
CREATE TABLE trunc_m (x bytea) WITH (autovacuum_enabled = off);
CREATE TABLE trunc_p (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO trunc_m SELECT x FROM fact;
INSERT INTO trunc_p SELECT y FROM dim;
ANALYZE trunc_m, trunc_p;
TRUNCATE trunc_p;
CALL trace('SELECT * FROM fact f JOIN trunc_p p ON f.x = p.y');
SELECT est('SELECT * FROM fact f JOIN trunc_p p ON f.x = p.y') AS truncated_probed_side;
-- the statistics of a truncated table survive: its old MCV values are probed
TRUNCATE trunc_m;
CALL trace('SELECT * FROM trunc_m m JOIN dim d ON m.x = d.y');

--
-- Statistics written by hand
--
-- stale: the MCV list names values that are gone, and misses the new ones
CREATE TABLE stale_m (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO stale_m SELECT x FROM fact;
ANALYZE stale_m;
UPDATE stale_m SET x = k(3) WHERE x = k(2);
CALL trace('SELECT * FROM stale_m m JOIN dim d ON m.x = d.y');
-- restored with pg_restore_attribute_stats(): frequencies that do not add
-- up, more distinct values than rows, a list in no particular order
CREATE TABLE made_m (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO made_m SELECT x FROM fact;
ANALYZE made_m;
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'made_m',
           'attname', 'x', 'inherited', false,
           'null_frac', 0.0::real, 'avg_width', 3::integer, 'n_distinct', 5000::real,
           'most_common_vals', '{"\\x0003","\\x0002","\\x0001","\\x03e9"}'::text,
           'most_common_freqs', '{0.9,0.8,0.7,0.6}'::real[]);
CALL trace('SELECT * FROM made_m m JOIN dim d ON m.x = d.y');
-- k(3), k(1) and k(1001) are found, 2.2 of the column by these numbers;
-- nothing is left for the rest.  The share that finds a partner cannot
-- exceed the share that is not NULL, 1.0:
--   1.0 / 200 * 200000 = 1000
-- which is also what eqjoinsel() would assume.
SELECT est('SELECT * FROM made_m m JOIN dim d ON m.x = d.y') AS impossible_frequencies;
-- with the probed side claiming a single distinct value the selectivity
-- would be 2.2 / 1; it is clamped to 1, that is 1000 * 200 rows.  That
-- holds without counting: the counts (one row per found value) replace
-- the claimed average, and the found share, scaled down to F = 1.0, gives
-- 1.0 * 1 row per row of M, 1000 rows
CREATE TABLE made_p (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO made_p SELECT y FROM dim;
ANALYZE made_p;
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'made_p',
           'attname', 'y', 'inherited', false, 'n_distinct', 1::real);
ALTER TABLE made_p DROP CONSTRAINT made_p_pkey;
CREATE INDEX made_p_y ON made_p (y);
CALL trace('SELECT * FROM made_m m JOIN made_p d ON m.x = d.y');
SELECT est('SELECT * FROM made_m m JOIN made_p d ON m.x = d.y') AS counted;
SET pg_refjoinsel.count_limit = 0;
SELECT est('SELECT * FROM made_m m JOIN made_p d ON m.x = d.y') AS clamped;
RESET pg_refjoinsel.count_limit;
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'made_m',
           'attname', 'x', 'inherited', false,
           'null_frac', 1.0::real, 'n_distinct', 0::real,
           'most_common_vals', '{"\\x0001"}'::text,
           'most_common_freqs', '{1}'::real[]);
-- (no number of distinct values was given, so none is known)
CALL trace('SELECT * FROM made_m m JOIN dim d ON m.x = d.y');
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'made_m',
           'attname', 'x', 'inherited', false, 'n_distinct', 1::real);
CALL trace('SELECT * FROM made_m m JOIN dim d ON m.x = d.y');
-- statistics that contradict themselves (all NULL, and one value in every
-- row): the share that is not NULL, 0, bounds the result, and the estimate
-- is one row, as eqjoinsel() gives for a column that is all NULL
SELECT est('SELECT * FROM made_m m JOIN dim d ON m.x = d.y') AS null_frac_one;
-- an MCV list on the probed side as well, added by hand
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'raw2',
           'attname', 'y', 'inherited', false,
           'null_frac', 0.0::real, 'n_distinct', -1::real,
           'most_common_vals', '{"\\x0001"}'::text,
           'most_common_freqs', '{0.005}'::real[]);
CALL trace('SELECT * FROM fact f JOIN raw2 r2 ON f.x = r2.y');
-- a damaged pg_statistic row: MCV values without matching frequencies
UPDATE pg_statistic SET stanumbers1 = stanumbers1[1:2]
 WHERE starelid = 'stale_m'::regclass AND stakind1 = 1;
CALL trace('SELECT * FROM stale_m m JOIN dim d ON m.x = d.y');
SELECT count(*) FROM stale_m m JOIN dim d ON m.x = d.y;

--
-- Kinds of tables that can be probed
--
-- temporary and unlogged tables
CREATE TEMP TABLE temp_fact (x bytea);
CREATE TEMP TABLE temp_dim (y bytea PRIMARY KEY);
INSERT INTO temp_fact SELECT x FROM fact;
INSERT INTO temp_dim SELECT y FROM dim;
ANALYZE temp_fact, temp_dim;
CALL trace('SELECT * FROM temp_fact f JOIN temp_dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN temp_dim d ON f.x = d.y');
CALL trace('SELECT * FROM temp_fact f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM temp_fact f JOIN temp_dim d ON f.x = d.y') AS temp_tables;
DROP TABLE temp_fact, temp_dim;
BEGIN;
CREATE TEMP TABLE temp_dim (y bytea PRIMARY KEY) ON COMMIT DROP;
INSERT INTO temp_dim SELECT y FROM dim;
CALL trace('SELECT * FROM fact f JOIN temp_dim d ON f.x = d.y');
COMMIT;
CREATE UNLOGGED TABLE unlogged_dim (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO unlogged_dim SELECT y FROM dim;
ANALYZE unlogged_dim;
CALL trace('SELECT * FROM fact f JOIN unlogged_dim d ON f.x = d.y');
-- materialized views, on either side
CREATE MATERIALIZED VIEW dim_mv AS SELECT y, n FROM dim;
CREATE UNIQUE INDEX dim_mv_y ON dim_mv (y);
CREATE MATERIALIZED VIEW fact_mv AS SELECT x FROM fact;
ANALYZE dim_mv, fact_mv;
CALL trace('SELECT * FROM fact f JOIN dim_mv d ON f.x = d.y');
CALL trace('SELECT * FROM fact_mv f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact_mv f JOIN dim_mv d ON f.x = d.y');
SELECT est('SELECT * FROM fact_mv f JOIN dim_mv d ON f.x = d.y') AS matviews;
-- a materialized view that was never populated can be planned, though not
-- scanned; its index is empty
CREATE MATERIALIZED VIEW dim_mv_nodata AS SELECT y FROM dim WITH NO DATA;
CREATE UNIQUE INDEX dim_mv_nodata_y ON dim_mv_nodata (y);
CALL trace('SELECT * FROM fact f JOIN dim_mv_nodata d ON f.x = d.y');
-- a table with dropped columns before the join column
CREATE TABLE dim_dropped (a int, b text, y bytea, c int) WITH (autovacuum_enabled = off);
INSERT INTO dim_dropped SELECT n, 'x', y, n FROM dim;
ALTER TABLE dim_dropped DROP COLUMN a, DROP COLUMN b;
CREATE INDEX dim_dropped_y ON dim_dropped (y);
CREATE TABLE fact_dropped (a int, x bytea) WITH (autovacuum_enabled = off);
INSERT INTO fact_dropped SELECT id, x FROM fact;
ALTER TABLE fact_dropped DROP COLUMN a;
ANALYZE dim_dropped, fact_dropped;
CALL trace('SELECT * FROM fact_dropped f JOIN dim_dropped d ON f.x = d.y');
-- a stored generated column
CREATE TABLE dim_gen (raw bytea, y bytea GENERATED ALWAYS AS (raw) STORED)
    WITH (autovacuum_enabled = off);
INSERT INTO dim_gen (raw) SELECT y FROM dim;
CREATE INDEX dim_gen_y ON dim_gen (y);
ANALYZE dim_gen;
CALL trace('SELECT * FROM fact f JOIN dim_gen d ON f.x = d.y');
-- a virtual generated column is replaced by its expression: here a plain
-- column, which has an index, and below a real expression
CREATE TABLE dim_virt (raw bytea PRIMARY KEY, y bytea GENERATED ALWAYS AS (raw) VIRTUAL)
    WITH (autovacuum_enabled = off);
INSERT INTO dim_virt (raw) SELECT y FROM dim;
ANALYZE dim_virt;
CALL trace('SELECT * FROM fact f JOIN dim_virt d ON f.x = d.y');
CREATE TABLE fact_virt (raw bytea, x bytea GENERATED ALWAYS AS (raw || '\x'::bytea) VIRTUAL)
    WITH (autovacuum_enabled = off);
INSERT INTO fact_virt (raw) SELECT x FROM fact;
ANALYZE fact_virt;
CALL trace('SELECT * FROM fact_virt f JOIN dim d ON f.x = d.y');
-- TABLESAMPLE reads a table all the same
CALL trace('SELECT * FROM fact f TABLESAMPLE SYSTEM (50) REPEATABLE (1) JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d TABLESAMPLE BERNOULLI (50) REPEATABLE (1) ON f.x = d.y');
-- FOR UPDATE / FOR SHARE
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y FOR UPDATE');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y FOR SHARE OF d SKIP LOCKED');

--
-- Views
--
-- a simple view is flattened, and the tables are probed
CREATE VIEW dim_v AS SELECT y, n FROM dim WHERE n >= 0;
CREATE VIEW fact_v AS SELECT x AS vx, id FROM fact;
CALL trace('SELECT * FROM fact f JOIN dim_v d ON f.x = d.y');
CALL trace('SELECT * FROM fact_v f JOIN dim_v d ON f.vx = d.y');
-- a view that cannot be flattened is planned as a subquery
CREATE VIEW dim_v_distinct AS SELECT DISTINCT y FROM dim;
CREATE VIEW dim_v_offset AS SELECT y FROM dim OFFSET 0;
CREATE VIEW dim_v_agg AS SELECT y, count(*) AS cnt FROM dim GROUP BY y;
CALL trace('SELECT * FROM fact f JOIN dim_v_distinct d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_v_offset d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN dim_v_agg d ON f.x = d.y');
-- a join inside a view
CREATE VIEW joined_v AS SELECT f.id, d.n FROM fact f JOIN dim d ON f.x = d.y;
CALL trace('SELECT * FROM joined_v');
CALL trace('SELECT * FROM joined_v v1 JOIN joined_v v2 USING (id)');

--
-- Things that are not tables
--
CALL trace('SELECT * FROM fact f JOIN (VALUES (''\x0001''::bytea), (''\x0002'')) v (y) ON f.x = v.y');
CALL trace('SELECT * FROM fact f JOIN unnest(ARRAY[''\x0001''::bytea]) u (y) ON f.x = u.y');
CALL trace('SELECT * FROM dim d JOIN unnest(ARRAY[''\x0001''::bytea]) u (x) ON u.x = d.y');
CALL trace('SELECT * FROM dim d JOIN LATERAL (SELECT ''\x0001''::bytea AS x) s ON s.x = d.y');
CALL trace('SELECT * FROM dim d JOIN json_to_recordset(''[{"x":"\\\\x0001"}]'') AS j (x bytea) ON j.x = d.y');
CREATE FUNCTION fact_rows() RETURNS SETOF fact LANGUAGE plpgsql STABLE AS
    'BEGIN RETURN QUERY SELECT * FROM fact; END';
CALL trace('SELECT * FROM fact_rows() f JOIN dim d ON f.x = d.y');
-- a set-returning SQL function is inlined into a join of tables
CREATE FUNCTION fact_rows_sql() RETURNS SETOF fact LANGUAGE sql STABLE
    BEGIN ATOMIC SELECT * FROM fact; END;
CALL trace('SELECT * FROM fact_rows_sql() f JOIN dim d ON f.x = d.y');

--
-- Partitioned tables
--
CREATE TABLE part_dim (y bytea PRIMARY KEY, n int) PARTITION BY HASH (y);
CREATE TABLE part_dim_0 PARTITION OF part_dim FOR VALUES WITH (MODULUS 2, REMAINDER 0)
    WITH (autovacuum_enabled = off);
CREATE TABLE part_dim_1 PARTITION OF part_dim FOR VALUES WITH (MODULUS 2, REMAINDER 1)
    WITH (autovacuum_enabled = off);
INSERT INTO part_dim SELECT y, n FROM dim;
CREATE TABLE part_fact (id int, x bytea) PARTITION BY HASH (x);
CREATE TABLE part_fact_0 PARTITION OF part_fact FOR VALUES WITH (MODULUS 2, REMAINDER 0)
    WITH (autovacuum_enabled = off);
CREATE TABLE part_fact_1 PARTITION OF part_fact FOR VALUES WITH (MODULUS 2, REMAINDER 1)
    WITH (autovacuum_enabled = off);
INSERT INTO part_fact SELECT id, x FROM fact;
ANALYZE part_dim, part_fact;
SELECT tablename, inherited, most_common_vals IS NOT NULL AS has_mcv
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename LIKE 'part%' AND attname IN ('x', 'y')
 ORDER BY 1;
-- not as the probed side: it has no index of its own
CALL trace('SELECT * FROM fact f JOIN part_dim d ON f.x = d.y');
CALL trace('SELECT * FROM part_fact f JOIN part_dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN part_dim d ON f.x = d.y') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN part_dim d ON f.x = d.y') AS standard;
RESET pg_refjoinsel.enable;
-- as the MCV side it will do: the statistics of the whole partitioned table
-- give the values, (0.55 + 0.15) / 200 * 200000 = 700
CALL trace('SELECT * FROM part_fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM dim d LEFT JOIN part_fact f ON f.x = d.y');
SELECT est('SELECT * FROM part_fact f JOIN dim d ON f.x = d.y') AS refined;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM part_fact f JOIN dim d ON f.x = d.y') AS standard;
RESET pg_refjoinsel.enable;
-- also when all partitions but one are pruned
CALL trace('SELECT * FROM part_fact f JOIN dim d ON f.x = d.y WHERE f.x = ''\x0001''');
CALL trace('SELECT * FROM part_fact f JOIN dim d ON f.x = d.y WHERE f.x IN (''\x0001'', ''\x0003'')');
-- the condition on the join column is applied to the MCV values: k(2) is
-- not probed.  avail = 0.55, F = 0.4 + 0.15 = 0.55, divided by 0.55:
--   rows(fact) * 0.55 * 200 / 200, about 550 (the planner takes the IN list
--   to keep 552 rows); the join returns 550
SELECT est('SELECT * FROM part_fact f JOIN dim d ON f.x = d.y WHERE f.x IN (''\x0001'', ''\x0003'')') AS estimate,
       (SELECT count(*) FROM part_fact f JOIN dim d ON f.x = d.y WHERE f.x IN ('\x0001', '\x0003')) AS actual;
-- nor with ONLY, nor with pruning down to one partition
CALL trace('SELECT * FROM fact f JOIN ONLY part_dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN part_dim d ON f.x = d.y WHERE d.y = ''\x0001''');
-- In a partitionwise join each partition of part_dim is joined on its own,
-- and is a plain table with an index: each pair of partitions is probed,
-- with the statistics of the partitions.  (Hash partitioning on the key
-- puts a value into partitions of the same number on both sides.)
--   part_fact_0: 534 rows, k(2) 0.5618, k(3) 0.2809, 84 values used once
--                (0.1573); part_dim_0: 112 keys with k(3), not k(2)
--     F = 0.2809 + 0.1573 * 1 = 0.4382, 534 * 112 * 0.4382 / 112 = 234
--   part_fact_1: 466 rows, k(1) 0.8584, 66 values used once (0.1416);
--                part_dim_1: 88 keys with k(1)
--     F = 0.8584 + 0.1416 = 1.0, 466 rows
-- 234 + 466 = 700, all exact (the standard estimate is 1000 with or without
-- partitionwise join)
SELECT tablename, n_distinct, most_common_vals, most_common_freqs
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename IN ('part_fact_0', 'part_fact_1') AND attname = 'x'
 ORDER BY 1;
SET enable_partitionwise_join = on;
CALL trace('SELECT * FROM part_fact f JOIN part_dim d ON f.x = d.y');
SELECT explain_rows('SELECT * FROM part_fact f JOIN part_dim d ON f.x = d.y');
SELECT (SELECT count(*) FROM part_fact_0 f JOIN part_dim_0 d ON f.x = d.y) AS partitions_0,
       (SELECT count(*) FROM part_fact_1 f JOIN part_dim_1 d ON f.x = d.y) AS partitions_1;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM part_fact f JOIN part_dim d ON f.x = d.y') AS standard;
RESET pg_refjoinsel.enable;
RESET enable_partitionwise_join;
-- a partition addressed directly is an ordinary table
CALL trace('SELECT * FROM fact f JOIN part_dim_0 d ON f.x = d.y');
CALL trace('SELECT * FROM part_fact_0 f JOIN dim d ON f.x = d.y');
-- a partitioned table without partitions
CREATE TABLE part_none (y bytea PRIMARY KEY) PARTITION BY HASH (y);
CALL trace('SELECT * FROM fact f JOIN part_none d ON f.x = d.y');

--
-- Inheritance
--
CREATE TABLE inh_dim (y bytea PRIMARY KEY, n int) WITH (autovacuum_enabled = off);
CREATE TABLE inh_dim_child () INHERITS (inh_dim) WITH (autovacuum_enabled = off);
INSERT INTO inh_dim SELECT y, n FROM dim WHERE n <= 100;
INSERT INTO inh_dim_child SELECT y, n FROM dim WHERE n > 100;
CREATE INDEX inh_dim_child_y ON inh_dim_child (y);
CREATE TABLE inh_fact (id int, x bytea) WITH (autovacuum_enabled = off);
CREATE TABLE inh_fact_child () INHERITS (inh_fact) WITH (autovacuum_enabled = off);
INSERT INTO inh_fact SELECT id, x FROM fact WHERE id <= 500;
INSERT INTO inh_fact_child SELECT id, x FROM fact WHERE id > 500;
ANALYZE inh_dim, inh_dim_child, inh_fact, inh_fact_child;
-- the parent stands for its children too: it is not probed, but it can be
-- the MCV side
CALL trace('SELECT * FROM fact f JOIN inh_dim d ON f.x = d.y');
CALL trace('SELECT * FROM inh_fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM inh_fact f JOIN inh_dim d ON f.x = d.y');
SELECT est('SELECT * FROM inh_fact f JOIN dim d ON f.x = d.y') AS inheritance_parent;
-- ONLY reads one table, and so does a child addressed directly
CALL trace('SELECT * FROM fact f JOIN ONLY inh_dim d ON f.x = d.y');
CALL trace('SELECT * FROM ONLY inh_fact f JOIN dim d ON f.x = d.y');
CALL trace('SELECT * FROM fact f JOIN inh_dim_child d ON f.x = d.y');
CALL trace('SELECT * FROM inh_fact_child f JOIN ONLY inh_dim d ON f.x = d.y');
-- Without children left, the parent is an ordinary table again, once
-- ANALYZE has noticed that
ALTER TABLE inh_dim_child NO INHERIT inh_dim;
CALL trace('SELECT * FROM fact f JOIN inh_dim d ON f.x = d.y');
ANALYZE inh_dim;
CALL trace('SELECT * FROM fact f JOIN inh_dim d ON f.x = d.y');
-- a UNION ALL view is an append relation as well
CREATE VIEW dim_union AS SELECT y FROM inh_dim UNION ALL SELECT y FROM inh_dim_child;
CALL trace('SELECT * FROM fact f JOIN dim_union d ON f.x = d.y');

--
-- Foreign tables: neither postgres_fdw nor file_fdw is needed to see that
-- planning stops before the estimators are reached
--
CREATE FOREIGN DATA WRAPPER rjs_dummy_fdw;
CREATE SERVER rjs_dummy_server FOREIGN DATA WRAPPER rjs_dummy_fdw;
CREATE FOREIGN TABLE dim_foreign (y bytea) SERVER rjs_dummy_server;
CALL trace('SELECT * FROM fact f JOIN dim_foreign d ON f.x = d.y');
DROP FOREIGN DATA WRAPPER rjs_dummy_fdw CASCADE;

SELECT pg_refjoinsel_detach('=(bytea,bytea)');

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
