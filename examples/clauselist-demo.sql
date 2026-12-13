-- Demonstration of the clause-list path: run with psql on a scratch database.
-- Loads the library itself; no CREATE EXTENSION or ALTER OPERATOR is needed.
\pset pager off
LOAD 'pg_refjoinsel';
DROP TABLE IF EXISTS m, p;
CREATE TABLE m (a int, b int, c int);
-- 20000 rows; heavy combos (0,0) never in p; combos (i,i%7) for i<200 present in p
INSERT INTO m SELECT CASE WHEN i % 4 = 0 THEN 0 ELSE i % 300 END, CASE WHEN i % 4 = 0 THEN 0 ELSE (i % 300) % 7 END, i FROM generate_series(1,20000) i;
CREATE TABLE p (x int, y int, payload text);
INSERT INTO p SELECT i, i % 7, 'x' FROM generate_series(1, 200) i;
CREATE INDEX p_xy ON p (x, y);
CREATE STATISTICS m_ab (mcv, ndistinct) ON a, b FROM m;
ANALYZE m, p;
SET pg_refjoinsel.trace = on; 
EXPLAIN SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y;
SET pg_refjoinsel.clauselist = off;
EXPLAIN SELECT * FROM m JOIN p ON m.a = p.x AND m.b = p.y;
RESET pg_refjoinsel.clauselist;
SELECT count(*) FROM m JOIN p ON m.a = p.x AND m.b = p.y;
SET enable_hashjoin = off; SET enable_mergejoin = off; SET enable_bitmapscan = off;
EXPLAIN SELECT * FROM p JOIN m ON m.a = p.x AND m.b = p.y WHERE m.c < 1000;
SET client_min_messages = warning;
DROP TABLE IF EXISTS lines, docs_a, docs_b, r, s, t;
RESET client_min_messages;
-- composite reference: lines(t, id); docs_a holds documents of type 1 only
CREATE TABLE lines (t int, id int, v int);
-- type 1: ids 1..50 heavy-ish (each 40 rows) = 2000 rows; type 2: ids 1..50 (each 40 rows) = 2000 rows; type 1 ids 1000.. rare
INSERT INTO lines SELECT 1, i % 50 + 1, i FROM generate_series(1,2000) i;
INSERT INTO lines SELECT 2, i % 50 + 1001, i FROM generate_series(1,2000) i;
INSERT INTO lines SELECT 1, 5000 + i, i FROM generate_series(1,2000) i;
CREATE TABLE docs_a (id int PRIMARY KEY);
INSERT INTO docs_a SELECT i FROM generate_series(1, 25) i;   -- only half of the heavy type-1 ids
INSERT INTO docs_a SELECT 5000 + i FROM generate_series(1, 2000) i;
CREATE STATISTICS lines_tid (mcv, ndistinct) ON t, id FROM lines;
ANALYZE lines, docs_a;
SET pg_refjoinsel.trace = on;
EXPLAIN SELECT * FROM lines l JOIN docs_a d ON l.id = d.id WHERE l.t = 1;
SELECT count(*) FROM lines l JOIN docs_a d ON l.id = d.id WHERE l.t = 1;
SET pg_refjoinsel.multicolumn = off;
EXPLAIN SELECT * FROM lines l JOIN docs_a d ON l.id = d.id WHERE l.t = 1;
SET pg_refjoinsel.clauselist = off;
EXPLAIN SELECT * FROM lines l JOIN docs_a d ON l.id = d.id WHERE l.t = 1;
RESET ALL;
SET pg_refjoinsel.trace = on;
-- different tables: r.a = s.a AND r.b = t.b, joined in one step
CREATE TABLE r (a int, b int);
INSERT INTO r SELECT CASE WHEN i % 2 = 0 THEN 0 ELSE i % 100 END, CASE WHEN i % 3 = 0 THEN 0 ELSE i % 100 END FROM generate_series(1,10000) i;
CREATE TABLE s (a int PRIMARY KEY); INSERT INTO s SELECT generate_series(1,100);
CREATE TABLE t (b int PRIMARY KEY); INSERT INTO t SELECT generate_series(1,100);
ANALYZE r, s, t;
EXPLAIN SELECT * FROM s, t, r WHERE r.a = s.a AND r.b = t.b;
SELECT count(*) FROM s, t, r WHERE r.a = s.a AND r.b = t.b;
SET pg_refjoinsel.clauselist = off;
EXPLAIN SELECT * FROM s, t, r WHERE r.a = s.a AND r.b = t.b;
