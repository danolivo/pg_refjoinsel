--
-- collation: non-deterministic collations.  Two different strings may be
-- equal under such a collation, so looking single values up and adding their
-- frequencies would be wrong; the refinement must not apply.
--
-- ICU collations cannot be created in a database with the SQL_ASCII
-- encoding, which is what a cluster initialized with --locale=C gives the
-- regression database.  The test therefore runs in a UTF8 database of its
-- own.  Without ICU it is skipped (see collation_1.out).
--
SELECT count(*) > 0 AS have_icu FROM pg_collation WHERE collprovider = 'i' AND collname LIKE '%-x-icu' \gset
\if :have_icu
\else
\quit
\endif
\set VERBOSITY terse
SELECT current_database() AS regression_db \gset
SET client_min_messages = warning;
DROP DATABASE IF EXISTS regress_rjs_utf8;
RESET client_min_messages;
CREATE DATABASE regress_rjs_utf8 TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C';
\c regress_rjs_utf8
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SET pg_refjoinsel.clauselist = off;
\set VERBOSITY terse
CREATE EXTENSION pg_refjoinsel;
SELECT pg_refjoinsel_attach('=(text,text)');
CREATE PROCEDURE trace(query text)
LANGUAGE plpgsql SET pg_refjoinsel.trace = on AS $$
BEGIN
    EXECUTE 'EXPLAIN ' || query;
END $$;
CREATE FUNCTION est(query text) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE
    plan json;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
    RETURN (plan->0->'Plan'->>'Plan Rows')::numeric;
END $$;
CREATE COLLATION ignore_case (provider = icu, locale = 'und-u-ks-level2', deterministic = false);
CREATE COLLATION plain_icu (provider = icu, locale = 'und');

--
-- fact.x: 'key 1' 400 rows, 'key 2' 300, 'key 3' 150, 150 unique values.
-- dim.y: 200 unique keys with 'KEY 1' and 'KEY 3' in upper case.
--
CREATE TABLE fact (x text, x_ci text COLLATE ignore_case, x_icu text COLLATE plain_icu)
    WITH (autovacuum_enabled = off);
INSERT INTO fact
    SELECT 'key ' || n, 'key ' || n, 'key ' || n
      FROM (SELECT CASE WHEN g <= 400 THEN 1 WHEN g <= 700 THEN 2
                        WHEN g <= 850 THEN 3 ELSE g + 150 END AS n
              FROM generate_series(1, 1000) g) s;
CREATE TABLE dim (y text, y_ci text COLLATE ignore_case, y_icu text COLLATE plain_icu)
    WITH (autovacuum_enabled = off);
INSERT INTO dim VALUES ('KEY 1', 'KEY 1', 'KEY 1'), ('KEY 3', 'KEY 3', 'KEY 3');
INSERT INTO dim SELECT 'key ' || n, 'key ' || n, 'key ' || n FROM generate_series(1001, 1198) n;
CREATE UNIQUE INDEX dim_y ON dim (y);
CREATE UNIQUE INDEX dim_y_ci ON dim (y_ci);
CREATE UNIQUE INDEX dim_y_icu ON dim (y_icu);
ANALYZE fact, dim;

-- the default collation: upper and lower case differ, nothing but the
-- unique values is found
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x = d.y') AS estimate,
       (SELECT count(*) FROM fact f JOIN dim d ON f.x = d.y) AS actual;
-- a deterministic ICU collation is treated like any other
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x_icu = d.y_icu');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x_icu = d.y_icu') AS estimate,
       (SELECT count(*) FROM fact f JOIN dim d ON f.x_icu = d.y_icu) AS actual;
-- The case-insensitive collation: 'key 1' equals 'KEY 1'.  An index lookup
-- would even find it, but the refinement is not applied and the estimate is
-- the standard one.
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x_ci = d.y_ci');
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x_ci = d.y_ci') AS refined,
       (SELECT count(*) FROM fact f JOIN dim d ON f.x_ci = d.y_ci) AS actual;
SET pg_refjoinsel.enable = off;
SELECT est('SELECT * FROM fact f JOIN dim d ON f.x_ci = d.y_ci') AS standard;
RESET pg_refjoinsel.enable;
-- the collation given in the clause, for columns that do not have it
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x = d.y COLLATE ignore_case');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x COLLATE ignore_case = d.y');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x_icu = d.y_icu COLLATE ignore_case');
-- and a deterministic one given for columns that are case-insensitive: the
-- index on y_ci has another collation; one on (y_ci COLLATE "C") will do
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x_ci = d.y_ci COLLATE "C"');
CREATE INDEX dim_y_ci_c ON dim (y_ci COLLATE "C");
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x_ci = d.y_ci COLLATE "C"');
-- with the restriction estimator attached, and in outer joins
SELECT pg_refjoinsel_attach('=(text,text)', true);
CALL trace('SELECT * FROM fact f LEFT JOIN dim d ON f.x_ci = d.y_ci');
CALL trace('SELECT * FROM fact f FULL JOIN dim d ON f.x_ci = d.y_ci');
CALL trace('SELECT * FROM fact f JOIN dim d ON f.x_ci = d.y_ci WHERE d.y_ci = ''KEY 1''');
SELECT pg_refjoinsel_detach_all();

-- A case-insensitive leading index column bound by a constant: the
-- lookups follow the collation of the index, so rows tagged 'a' are seen
-- when the query asks for 'A' (every row, that is)
SELECT pg_refjoinsel_attach('=(text,text)');
CREATE TABLE dim_tag (tag text COLLATE ignore_case, tag_c text, y text)
    WITH (autovacuum_enabled = off);
INSERT INTO dim_tag SELECT 'a', 'a', lower(y) FROM dim WHERE y LIKE '%1';
INSERT INTO dim_tag SELECT 'A', 'A', lower(y) FROM dim WHERE y NOT LIKE '%1';
CREATE INDEX dim_tag_tag_y ON dim_tag (tag, y);
ANALYZE dim_tag;
SELECT (SELECT count(*) FROM dim_tag WHERE tag = 'A') AS tag_a_ignoring_case,
       (SELECT count(*) FROM dim_tag WHERE tag_c = 'A') AS tag_a_exactly;
CALL trace('SELECT * FROM fact f JOIN dim_tag d ON f.x = d.y WHERE d.tag = ''A''');
DROP INDEX dim_tag_tag_y;
CREATE INDEX dim_tag_tag_c_y ON dim_tag (tag_c, y);
CALL trace('SELECT * FROM fact f JOIN dim_tag d ON f.x = d.y WHERE d.tag_c = ''A''');
SELECT pg_refjoinsel_detach_all();

\c :regression_db
SET pg_refjoinsel.scan_max_pages = 0;
SET pg_refjoinsel.read_values = off;
SET pg_refjoinsel.both_mcv = off;
SET pg_refjoinsel.log_timing = off;
SET pg_refjoinsel.clauselist = off;
DROP DATABASE regress_rjs_utf8;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
