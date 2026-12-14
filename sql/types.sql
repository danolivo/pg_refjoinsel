--
-- types: operators other than bytea equality.  Integer, text with
-- collations, binary-compatible relabeling, cross-type operators,
-- polymorphic operators, a user-defined operator class, an operator without
-- commutator, and wide values.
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
-- make_pair(name, type, expr) creates for a data type the tables
--   m_<name> (x): expr for n = 1 (400 rows), 2 (300), 3 (150), 1001 .. 1150
--   p_<name> (y): expr for n = 1, 3, 1001 .. 1198, with a unique index
-- that is, the "found some" case of the basic test:
--   standard estimate 1000 * 200 / 200 = 1000
--   refined           (0.55 + 0.15 * 1) / 200 * 200000 = 700
-- try(name, operator) shows the estimate before and after attaching the
-- operator (its join estimator), and the trace.
--
CREATE PROCEDURE make_pair(name text, typ text, expr text)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE TABLE m_%s (x %s) WITH (autovacuum_enabled = off)', name, typ);
    EXECUTE format('CREATE TABLE p_%s (y %s) WITH (autovacuum_enabled = off)', name, typ);
    EXECUTE format('INSERT INTO m_%s SELECT %s FROM (SELECT CASE WHEN g <= 400 THEN 1'
                   ' WHEN g <= 700 THEN 2 WHEN g <= 850 THEN 3 ELSE g + 150 END AS n'
                   ' FROM generate_series(1, 1000) g) s', name, expr);
    EXECUTE format('INSERT INTO p_%s SELECT %s FROM (SELECT 1 AS n UNION ALL SELECT 3'
                   ' UNION ALL SELECT 1000 + g FROM generate_series(1, 198) g) s', name, expr);
    EXECUTE format('CREATE UNIQUE INDEX p_%s_y ON p_%s (y)', name, name);
    EXECUTE format('ANALYZE m_%s, p_%s', name, name);
END $$;
CREATE FUNCTION try(name text, op regoperator, OUT standard numeric, OUT refined numeric)
LANGUAGE plpgsql AS $$
DECLARE
    q text := format('SELECT * FROM m_%s m JOIN p_%s p ON m.x = p.y', name, name);
BEGIN
    standard := est(q);
    PERFORM pg_refjoinsel_attach(op);
    CALL trace(q);
    refined := est(q);
END $$;

--
-- Integer
--
CALL make_pair('int4', 'integer', 'n');
SELECT * FROM try('int4', '=(integer,integer)');
-- bytea equality is not attached in this test
CALL make_pair('bytea', 'bytea', 'k(n)');
CALL trace('SELECT * FROM m_bytea m JOIN p_bytea p ON m.x = p.y');
SELECT est('SELECT * FROM m_bytea m JOIN p_bytea p ON m.x = p.y') AS bytea_not_attached;
-- nor are the other integer operators
CALL make_pair('int8', 'bigint', 'n::bigint');
CALL make_pair('int2', 'smallint', 'n::smallint');
CALL trace('SELECT * FROM m_int8 m JOIN p_int8 p ON m.x = p.y');
CALL trace('SELECT * FROM m_int4 m JOIN p_int8 p ON m.x = p.y');
CALL trace('SELECT * FROM m_int2 m JOIN p_int4 p ON m.x = p.y');
-- an integer comparison of expressions is not a comparison of columns
CALL trace('SELECT * FROM m_int4 m JOIN p_int4 p ON m.x + 0 = p.y');
CALL trace('SELECT * FROM m_int4 m JOIN p_int4 p ON m.x = p.y + 0');
CALL trace('SELECT * FROM m_int2 m JOIN p_int4 p ON m.x::integer = p.y');
CALL trace('SELECT * FROM m_int8 m JOIN p_int4 p ON m.x::integer = p.y');

--
-- Cross-type operators.  "int4 = int8" and "int8 = int4" are two operators,
-- and the planner uses either, whatever the query says.  Attaching one
-- attaches its commutator too.
--
SELECT * FROM try('int8', '=(bigint,bigint)');
SELECT pg_refjoinsel_attach('=(integer,bigint)');
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
-- int4 MCV values are looked up in an int8 index and the other way round
CALL trace('SELECT * FROM m_int4 m JOIN p_int8 p ON m.x = p.y');
CALL trace('SELECT * FROM m_int4 m JOIN p_int8 p ON p.y = m.x');
CALL trace('SELECT * FROM m_int8 m JOIN p_int4 p ON m.x = p.y');
CALL trace('SELECT * FROM m_int8 m JOIN p_int4 p ON p.y = m.x');
CALL trace('SELECT * FROM m_int4 m LEFT JOIN p_int8 p ON m.x = p.y');
CALL trace('SELECT * FROM m_int4 m LEFT JOIN p_int8 p ON p.y = m.x');
CALL trace('SELECT * FROM m_int8 m LEFT JOIN p_int4 p ON m.x = p.y');
CALL trace('SELECT * FROM p_int4 p LEFT JOIN m_int8 m ON p.y = m.x');
SELECT est('SELECT * FROM m_int4 m JOIN p_int8 p ON m.x = p.y') AS int4_mcv_int8_index,
       est('SELECT * FROM m_int8 m JOIN p_int4 p ON p.y = m.x') AS int8_mcv_int4_index,
       est('SELECT * FROM m_int4 m LEFT JOIN p_int8 p ON p.y = m.x') AS left_join;
-- the pair with smallint is another pair of operators
CALL trace('SELECT * FROM m_int2 m JOIN p_int8 p ON m.x = p.y');
SELECT pg_refjoinsel_attach('=(bigint,smallint)');
CALL trace('SELECT * FROM m_int2 m JOIN p_int8 p ON m.x = p.y');
CALL trace('SELECT * FROM m_int8 m JOIN p_int2 p ON m.x = p.y');
-- MCV values outside the range of the index column's type are simply not
-- found.  m_huge.x: 1 (30 rows), 9e18 (20), -9e18 (10), and nothing else.
--   0.5 / 200 * 60 * 200 = 30, which is exact.  The list is complete, so
-- nothing is left for the rest; the floor for values that may have appeared
-- since ANALYZE, min(0.1667, 0.1) * 1 = 0.1, is below what was found.
CREATE TABLE m_huge (x bigint) WITH (autovacuum_enabled = off);
INSERT INTO m_huge SELECT 1 FROM generate_series(1, 30);
INSERT INTO m_huge SELECT 9000000000000000000 FROM generate_series(1, 20);
INSERT INTO m_huge SELECT -9000000000000000000 FROM generate_series(1, 10);
ANALYZE m_huge;
CALL trace('SELECT * FROM m_huge m JOIN p_int4 p ON m.x = p.y');
CALL trace('SELECT * FROM m_huge m JOIN p_int2 p ON m.x = p.y');
SELECT est('SELECT * FROM m_huge m JOIN p_int4 p ON m.x = p.y') AS estimate,
       (SELECT count(*) FROM m_huge m JOIN p_int2 p ON m.x = p.y) AS actual;

--
-- Text.  The database collation is the default; "POSIX" is another one.
--
CALL make_pair('text', 'text', '''key '' || n');
SELECT * FROM try('text', '=(text,text)');
-- a clause with a collation other than that of the index
CALL trace('SELECT * FROM m_text m JOIN p_text p ON m.x = p.y COLLATE "POSIX"');
CALL trace('SELECT * FROM m_text m JOIN p_text p ON m.x COLLATE "POSIX" = p.y');
SELECT est('SELECT * FROM m_text m JOIN p_text p ON m.x = p.y COLLATE "POSIX"') AS other_collation;
-- with an index of that collation, and both indexes present
CREATE INDEX p_text_y_posix ON p_text (y COLLATE "POSIX");
CALL trace('SELECT * FROM m_text m JOIN p_text p ON m.x = p.y COLLATE "POSIX"');
CALL trace('SELECT * FROM m_text m JOIN p_text p ON m.x = p.y');
DROP INDEX p_text_y;
CALL trace('SELECT * FROM m_text m JOIN p_text p ON m.x = p.y');
DROP INDEX p_text_y_posix;
-- text_pattern_ops knows the equality operator too
CREATE INDEX p_text_y_pattern ON p_text (y text_pattern_ops);
CALL trace('SELECT * FROM m_text m JOIN p_text p ON m.x = p.y');
DROP INDEX p_text_y_pattern;
-- a hash index only
CREATE INDEX p_text_y_hash ON p_text USING hash (y);
CALL trace('SELECT * FROM m_text m JOIN p_text p ON m.x = p.y');
DROP INDEX p_text_y_hash;
-- columns declared with a collation: the clause and the index inherit it
CREATE TABLE m_textc (x text COLLATE "POSIX") WITH (autovacuum_enabled = off);
CREATE TABLE p_textc (y text COLLATE "POSIX" PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO m_textc SELECT x FROM m_text;
INSERT INTO p_textc SELECT y FROM p_text;
ANALYZE m_textc, p_textc;
CALL trace('SELECT * FROM m_textc m JOIN p_textc p ON m.x = p.y');
CALL trace('SELECT * FROM m_text m JOIN p_textc p ON m.x = p.y');
CALL trace('SELECT * FROM m_textc m JOIN p_textc p ON m.x = p.y COLLATE "C"');
-- other text operators are not attached
CALL trace('SELECT * FROM m_text m JOIN p_textc p ON m.x ~~ p.y');

--
-- Binary-compatible types reach the text operator through a relabeling
--
CALL make_pair('varchar', 'varchar(20)', '(''key '' || n)::varchar(20)');
CALL trace('SELECT * FROM m_varchar m JOIN p_varchar p ON m.x = p.y');
SELECT est('SELECT * FROM m_varchar m JOIN p_varchar p ON m.x = p.y') AS varchar_varchar;
CREATE INDEX p_text_y ON p_text (y);
CALL trace('SELECT * FROM m_varchar m JOIN p_text p ON m.x = p.y');
CALL trace('SELECT * FROM m_text m JOIN p_varchar p ON m.x = p.y');
SELECT est('SELECT * FROM m_varchar m JOIN p_text p ON m.x = p.y') AS varchar_text,
       est('SELECT * FROM m_text m JOIN p_varchar p ON m.x = p.y') AS text_varchar;
-- a domain over text, a domain over integer
CREATE DOMAIN label AS text CHECK (VALUE <> '');
CREATE DOMAIN code AS integer;
CALL make_pair('label', 'label', '(''key '' || n)::label');
CALL make_pair('code', 'code', 'n::code');
CALL trace('SELECT * FROM m_label m JOIN p_label p ON m.x = p.y');
CALL trace('SELECT * FROM m_label m JOIN p_text p ON m.x = p.y');
CALL trace('SELECT * FROM m_code m JOIN p_code p ON m.x = p.y');
CALL trace('SELECT * FROM m_code m JOIN p_int4 p ON m.x = p.y');
-- char(n) has an operator of its own
CALL make_pair('bpchar', 'char(12)', '(''key '' || n)::char(12)');
CALL trace('SELECT * FROM m_bpchar m JOIN p_bpchar p ON m.x = p.y');
SELECT * FROM try('bpchar', '=(character,character)');
-- comparing it with text casts the column: an expression, not a column,
-- and that is not traced
CALL trace('SELECT * FROM m_bpchar m JOIN p_text p ON m.x = p.y');
-- oid and regclass share an operator
CALL make_pair('oid', 'oid', 'n::oid');
CALL make_pair('regproc', 'regproc', 'n::oid::regproc');
SELECT * FROM try('oid', '=(oid,oid)');
CALL trace('SELECT * FROM m_regproc m JOIN p_oid p ON m.x = p.y');

--
-- A sample of other data types
--
CALL make_pair('numeric', 'numeric', 'n / 10.0');
SELECT * FROM try('numeric', '=(numeric,numeric)');
CALL make_pair('float8', 'double precision', 'n::float8 / 8');
SELECT * FROM try('float8', '=(double precision,double precision)');
CALL make_pair('uuid', 'uuid', '(''00000000-0000-0000-0000-'' || lpad(n::text, 12, ''0''))::uuid');
SELECT * FROM try('uuid', '=(uuid,uuid)');
CALL make_pair('date', 'date', '''2000-01-01''::date + n');
SELECT * FROM try('date', '=(date,date)');
CALL make_pair('tstz', 'timestamptz', '''2000-01-01 00:00+00''::timestamptz + n * interval ''1 day''');
SELECT * FROM try('tstz', '=(timestamp with time zone,timestamp with time zone)');
CALL make_pair('interval', 'interval', 'n * interval ''1 hour''');
SELECT * FROM try('interval', '=(interval,interval)');
CALL make_pair('inet', 'inet', '''10.0.0.0''::inet + n');
SELECT * FROM try('inet', '=(inet,inet)');
CALL make_pair('jsonb', 'jsonb', 'jsonb_build_object(''key'', n)');
SELECT * FROM try('jsonb', '=(jsonb,jsonb)');
CALL make_pair('name', 'name', '(''key '' || n)::name');
SELECT * FROM try('name', '=(name,name)');
-- cross-type within the date/time family: a stable comparison at plan time
SET timezone = 'UTC';
CALL make_pair('tstz0', 'timestamptz', '''2000-01-01''::date + n');
SELECT pg_refjoinsel_attach('=(date,timestamp with time zone)');
CALL trace('SELECT * FROM m_date m JOIN p_tstz0 p ON m.x = p.y');
SELECT est('SELECT * FROM m_date m JOIN p_tstz0 p ON m.x = p.y') AS date_eq_tstz;
SET timezone = 'Asia/Tokyo';
CALL trace('SELECT * FROM m_date m JOIN p_tstz0 p ON m.x = p.y');
RESET timezone;
-- name against text: the comparison uses the collation of "name", which is
-- that of an index on a name column but not that of an index on a text column
SELECT pg_refjoinsel_attach('=(name,text)');
CALL trace('SELECT * FROM m_text m JOIN p_name p ON m.x = p.y');
CALL trace('SELECT * FROM m_name m JOIN p_text p ON m.x = p.y');

--
-- Polymorphic operators serve every array, enum, range and composite type
--
CALL make_pair('int4arr', 'integer[]', 'ARRAY[n, -n]');
SELECT * FROM try('int4arr', '=(anyarray,anyarray)');
CALL make_pair('textarr', 'text[]', 'ARRAY[''key '' || n, NULL]');
CALL trace('SELECT * FROM m_textarr m JOIN p_textarr p ON m.x = p.y');
-- only a GIN index on the array column
DROP INDEX p_int4arr_y;
CREATE INDEX p_int4arr_y ON p_int4arr USING gin (y);
CALL trace('SELECT * FROM m_int4arr m JOIN p_int4arr p ON m.x = p.y');
-- ANALYZE collects no MCV list for a range column
CALL make_pair('range', 'int4range', 'int4range(n, n + 5)');
SELECT * FROM try('range', '=(anyrange,anyrange)');
CREATE TYPE pair AS (a integer, b text);
CALL make_pair('record', 'pair', 'ROW(n, ''key '' || n)::pair');
SELECT * FROM try('record', '=(record,record)');
CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy', 'glad', 'calm', 'keen');
CREATE TABLE m_enum (x mood) WITH (autovacuum_enabled = off);
CREATE TABLE p_enum (y mood PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO m_enum SELECT 'sad' FROM generate_series(1, 30);
INSERT INTO m_enum SELECT 'ok' FROM generate_series(1, 20);
INSERT INTO m_enum SELECT 'happy' FROM generate_series(1, 10);
INSERT INTO p_enum VALUES ('sad'), ('happy'), ('glad'), ('calm');
ANALYZE m_enum, p_enum;
-- probed 3, found 2; the list is complete and nothing is left for the
-- rest: (30/60 + 10/60) / 4 * 60 * 4 = 40, which is exact; standard 60
SELECT * FROM try('enum', '=(anyenum,anyenum)');
-- boolean: {f, t} with frequencies 0.75 and 0.25 against one row "true"
--   probed 2, found 1, and no other key left in the table to match the rest:
--   0.25 / 1 * 40 * 1 = 10; standard 40 * 1 / 2 = 20
CREATE TABLE m_bool (x boolean) WITH (autovacuum_enabled = off);
CREATE TABLE p_bool (y boolean PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO m_bool SELECT g > 30 FROM generate_series(1, 40) g;
INSERT INTO p_bool VALUES (true);
ANALYZE m_bool, p_bool;
SELECT * FROM try('bool', '=(boolean,boolean)');

--
-- A type whose equality operator belongs to no btree operator family
--
CREATE TABLE m_xid (x xid) WITH (autovacuum_enabled = off);
CREATE TABLE p_xid (y xid) WITH (autovacuum_enabled = off);
INSERT INTO m_xid SELECT (CASE WHEN g <= 30 THEN 3 ELSE g END)::text::xid FROM generate_series(1, 60) g;
INSERT INTO p_xid SELECT g::text::xid FROM generate_series(1, 20) g;
CREATE INDEX p_xid_y ON p_xid USING hash (y);
ANALYZE m_xid;
SELECT pg_restore_relation_stats('schemaname', 'rjs', 'relname', 'p_xid',
                                 'relpages', 1::integer, 'reltuples', 20::real);
SELECT pg_restore_attribute_stats('schemaname', 'rjs', 'relname', 'p_xid',
           'attname', 'y', 'inherited', false, 'n_distinct', -1::real);
SELECT tablename, most_common_vals IS NOT NULL AS has_mcv, n_distinct
  FROM pg_stats WHERE schemaname = 'rjs' AND tablename IN ('m_xid', 'p_xid') ORDER BY 1;
SELECT * FROM try('xid', '=(xid,xid)');

--
-- A user-defined operator class.  The operator === has no commutator, so
-- the index can be probed only when the clause already reads "indexed
-- column === value column".  Every other form is traced as such.
--
CREATE FUNCTION int_same(integer, integer) RETURNS boolean
    LANGUAGE internal IMMUTABLE STRICT AS 'int4eq';
CREATE OPERATOR === (LEFTARG = integer, RIGHTARG = integer, FUNCTION = int_same,
                     RESTRICT = eqsel, JOIN = eqjoinsel);
CREATE OPERATOR CLASS same_int_ops FOR TYPE integer USING btree AS
    OPERATOR 1 <, OPERATOR 2 <=, OPERATOR 3 ===, OPERATOR 4 >=, OPERATOR 5 >,
    FUNCTION 1 btint4cmp(integer, integer);
CREATE INDEX p_int4_same ON p_int4 (y same_int_ops);
SELECT pg_refjoinsel_attach('===(integer,integer)');
SELECT * FROM pg_refjoinsel_operators WHERE operator::text LIKE '===%' ORDER BY operator::text COLLATE "C";
-- the index column on the left, its table first
CALL trace('SELECT * FROM p_int4 p JOIN m_int4 m ON p.y === m.x');
SELECT est('SELECT * FROM p_int4 p JOIN m_int4 m ON p.y === m.x') AS probed;
-- the other three ways to write it
CALL trace('SELECT * FROM m_int4 m JOIN p_int4 p ON m.x === p.y');
CALL trace('SELECT * FROM p_int4 p JOIN m_int4 m ON m.x === p.y');
CALL trace('SELECT * FROM m_int4 m JOIN p_int4 p ON p.y === m.x');
SELECT est('SELECT * FROM m_int4 m JOIN p_int4 p ON m.x === p.y') AS not_probed;
-- with the ordinary operator the special index is skipped and the primary
-- one used; with === it is the other way round
CALL trace('SELECT * FROM m_int4 m JOIN p_int4 p ON m.x = p.y');
DROP INDEX p_int4_y;
CALL trace('SELECT * FROM m_int4 m JOIN p_int4 p ON m.x = p.y');
CALL trace('SELECT * FROM p_int4 p JOIN m_int4 m ON p.y === m.x');
SELECT pg_refjoinsel_detach('===(integer,integer)');
DROP OPERATOR CLASS same_int_ops USING btree CASCADE;
DROP OPERATOR FAMILY same_int_ops USING btree;
DROP OPERATOR === (integer, integer);

--
-- Wide values.  ANALYZE keeps values of up to 1024 bytes in an MCV list.
--
SELECT pg_refjoinsel_attach('=(bytea,bytea)');
CREATE FUNCTION wide(n int, len int) RETURNS bytea
    LANGUAGE sql IMMUTABLE RETURN decode(rpad(md5(n::text), len * 2, md5((n + 1)::text)), 'hex');
CALL make_pair('wide', 'bytea', 'wide(n, 1000)');
SELECT max(octet_length(x)) FROM m_wide;
CALL trace('SELECT * FROM m_wide m JOIN p_wide p ON m.x = p.y');
SELECT est('SELECT * FROM m_wide m JOIN p_wide p ON m.x = p.y') AS wide_1000;
-- wider than that: no MCV list on either side
CALL make_pair('wider', 'bytea', 'wide(n, 1100)');
CALL trace('SELECT * FROM m_wider m JOIN p_wider p ON m.x = p.y');
-- incompressible values near the size limit of an index entry
CREATE TABLE p_long (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
ALTER TABLE p_long ALTER COLUMN y SET STORAGE EXTERNAL;
INSERT INTO p_long SELECT y FROM p_wide;
INSERT INTO p_long
    SELECT decode(string_agg(md5((g * 1000 + i)::text), ''), 'hex')
      FROM generate_series(1, 20) g, generate_series(1, 160) i GROUP BY g;
SELECT max(octet_length(y)) FROM p_long;
CALL trace('SELECT * FROM m_wide m JOIN p_long p ON m.x = p.y');
-- the empty value and values with zero bytes: '' and two zero bytes are
-- found, (0.5 + 0.1667) / 4 * 60 * 4 = 40, which is exact
CREATE TABLE m_zero (x bytea) WITH (autovacuum_enabled = off);
INSERT INTO m_zero SELECT '\x' FROM generate_series(1, 30);
INSERT INTO m_zero SELECT '\x00' FROM generate_series(1, 20);
INSERT INTO m_zero SELECT '\x0000' FROM generate_series(1, 10);
CREATE TABLE p_zero (y bytea PRIMARY KEY) WITH (autovacuum_enabled = off);
INSERT INTO p_zero VALUES ('\x'), ('\x0000'), ('\x000000'), ('\x01');
ANALYZE m_zero, p_zero;
CALL trace('SELECT * FROM m_zero m JOIN p_zero p ON m.x = p.y');
SELECT est('SELECT * FROM m_zero m JOIN p_zero p ON m.x = p.y') AS estimate,
       (SELECT count(*) FROM m_zero m JOIN p_zero p ON m.x = p.y) AS actual;

-- Detach everything
SELECT operator, join_estimator, restrict_estimator
  FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";
SELECT pg_refjoinsel_detach_all();
SELECT * FROM pg_refjoinsel_operators ORDER BY operator::text COLLATE "C";

-- Leave nothing behind
SET client_min_messages = warning;
DROP SCHEMA rjs CASCADE;
RESET client_min_messages;
DROP EXTENSION pg_refjoinsel;
SELECT count(*) AS operators_left_attached
  FROM pg_operator
 WHERE oprrest >= 16384 OR oprjoin >= 16384;
