# concurrent: what the probes see of other sessions.
#
# Rows inserted or deleted by a transaction that is still in progress count
# as present; rows of a transaction that rolled back do not.  Planning waits
# for locks like any other planning.  A temporary table of another session
# cannot be planned at all.

setup
{
    CREATE EXTENSION pg_refjoinsel;
    SELECT pg_refjoinsel_attach('=(bytea,bytea)');
    CREATE FUNCTION iso_k(n int) RETURNS bytea LANGUAGE sql IMMUTABLE
        RETURN decode(lpad(to_hex(n), 4, '0'), 'hex');
    -- plan a query with the trace on and show nothing but the trace
    CREATE PROCEDURE iso_trace(query text)
        LANGUAGE plpgsql SET pg_refjoinsel.trace = on
        SET pg_refjoinsel.scan_max_pages = 0 AS
        'BEGIN EXECUTE ''EXPLAIN '' || query; END';
    -- iso_fact.x: three frequent values, k(1), k(2), k(3), and 20 unique ones
    CREATE TABLE iso_fact (x bytea) WITH (autovacuum_enabled = off);
    INSERT INTO iso_fact SELECT iso_k(1) FROM generate_series(1, 40);
    INSERT INTO iso_fact SELECT iso_k(2) FROM generate_series(1, 30);
    INSERT INTO iso_fact SELECT iso_k(3) FROM generate_series(1, 20);
    INSERT INTO iso_fact SELECT iso_k(1000 + g) FROM generate_series(1, 20) g;
    -- iso_dim.y: 50 unique keys, none of the frequent ones
    CREATE TABLE iso_dim (y bytea, n int) WITH (autovacuum_enabled = off);
    INSERT INTO iso_dim SELECT iso_k(1000 + g), g FROM generate_series(1, 50) g;
    CREATE UNIQUE INDEX iso_dim_y ON iso_dim (y);
    ANALYZE iso_fact, iso_dim;
}

teardown
{
    SELECT pg_refjoinsel_detach('=(bytea,bytea)');
    DROP TABLE iso_fact, iso_dim;
    DROP PROCEDURE iso_trace(text);
    DROP FUNCTION iso_k(int);
    DROP EXTENSION pg_refjoinsel;
}

session s1
step s1_temp	{ CREATE TEMP TABLE iso_temp_dim (y bytea PRIMARY KEY);
		  INSERT INTO iso_temp_dim VALUES (iso_k(1)), (iso_k(3)); }
step s1_temp_drop	{ DROP TABLE iso_temp_dim; }
step s1_begin	{ BEGIN; }
step s1_insert	{ INSERT INTO iso_dim VALUES (iso_k(1), 0), (iso_k(3), 0); }
step s1_delete	{ DELETE FROM iso_dim WHERE y = iso_k(1001); }
step s1_update	{ UPDATE iso_dim SET y = iso_k(2) WHERE y = iso_k(1002); }
step s1_lock	{ LOCK TABLE iso_dim IN ACCESS EXCLUSIVE MODE; }
step s1_drop	{ DROP INDEX iso_dim_y; }
step s1_savepoint	{ SAVEPOINT sp; }
step s1_rollback_to	{ ROLLBACK TO sp; }
step s1_commit	{ COMMIT; }
step s1_rollback	{ ROLLBACK; }

session s2
step s2_trace	{ CALL iso_trace('SELECT * FROM iso_fact f JOIN iso_dim d ON f.x = d.y'); }
step s2_count	{ SELECT count(*) FROM iso_fact f JOIN iso_dim d ON f.x = d.y; }
step s2_begin_rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM iso_dim; }
step s2_commit	{ COMMIT; }
step s2_other_temp
{
    DO $$
    DECLARE
        temp_schema text;
    BEGIN
        SELECT n.nspname INTO temp_schema
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE c.relname = 'iso_temp_dim';
        CALL iso_trace(format('SELECT * FROM iso_fact f JOIN %I.iso_temp_dim d ON f.x = d.y',
                              temp_schema));
    EXCEPTION WHEN feature_not_supported THEN
        RAISE NOTICE 'planning failed: %', SQLERRM;
    END $$;
}

# nothing found to begin with; uncommitted rows are found; the session that
# plans does not see them itself
permutation s2_trace s1_begin s1_insert s2_trace s2_count s1_commit s2_trace s2_count
# after a rollback they are gone
permutation s1_begin s1_insert s2_trace s1_rollback s2_trace
# rows of a rolled-back subtransaction are gone while the transaction is open
permutation s1_begin s1_savepoint s1_insert s2_trace s1_rollback_to s2_trace s1_commit s2_trace
# a key moved to a frequent value by an uncommitted UPDATE is found
permutation s1_begin s1_update s2_trace s1_rollback s2_trace
# a snapshot taken earlier makes no difference: the probes do not use it
permutation s2_begin_rr s1_begin s1_insert s1_commit s2_trace s2_count s2_commit
# an uncommitted DELETE of other keys changes nothing
permutation s1_begin s1_insert s1_delete s2_trace s1_commit
# planning waits for a lock on the table, and then sees what was committed
permutation s1_begin s1_lock s1_insert s2_trace s1_commit
permutation s1_begin s1_lock s1_insert s2_trace s1_rollback
# an index dropped by a concurrent transaction: wait, then no usable index
permutation s1_begin s1_drop s2_trace s1_commit
permutation s1_begin s1_drop s2_trace s1_rollback
# a temporary table of another session
permutation s1_temp s2_other_temp s1_temp_drop
