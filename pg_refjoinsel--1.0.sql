/* pg_refjoinsel--1.0.sql */

-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION pg_refjoinsel" to load this file. \quit

--
-- Selectivity estimators.  They take the place of eqsel() and eqjoinsel()
-- for an operator and delegate to them whenever the refinement does not
-- apply.
--
CREATE FUNCTION pg_refjoinsel_restrict(internal, oid, internal, integer)
RETURNS double precision
AS 'MODULE_PATHNAME'
LANGUAGE C STABLE STRICT;

CREATE FUNCTION pg_refjoinsel_join(internal, oid, internal, smallint, internal)
RETURNS double precision
AS 'MODULE_PATHNAME'
LANGUAGE C STABLE STRICT;

-- State of the clause-list detour in the current backend (branch master)
CREATE FUNCTION pg_refjoinsel_detour_status(OUT installed boolean,
                                            OUT failure text,
                                            OUT calls bigint,
                                            OUT lists bigint,
                                            OUT groups bigint,
                                            OUT pairs bigint)
RETURNS record
AS 'MODULE_PATHNAME'
LANGUAGE C VOLATILE PARALLEL RESTRICTED;

--
-- Operators currently attached in this database.
--
CREATE VIEW pg_refjoinsel_operators AS
SELECT p.oid::regoperator AS operator,
       p.oprjoin = '@extschema@.pg_refjoinsel_join(internal,oid,internal,smallint,internal)'::regprocedure AS join_estimator,
       p.oprrest = '@extschema@.pg_refjoinsel_restrict(internal,oid,internal,integer)'::regprocedure AS restrict_estimator
  FROM pg_catalog.pg_operator p
 WHERE p.oprjoin = '@extschema@.pg_refjoinsel_join(internal,oid,internal,smallint,internal)'::regprocedure
    OR p.oprrest = '@extschema@.pg_refjoinsel_restrict(internal,oid,internal,integer)'::regprocedure;

GRANT SELECT ON pg_refjoinsel_operators TO PUBLIC;

--
-- pg_refjoinsel_attach(operator, with_restrict)
--
-- Make an equality operator use the join estimator above and, if
-- with_restrict is true, the restriction estimator as well.
--
-- With the join estimator alone, only the size of joins is refined.  The
-- restriction estimator carries the refinement over to the row estimate of
-- a parameterized index scan (the inner side of a nested loop).  It has a
-- price: PostgreSQL applies extended statistics only to clauses whose
-- operator uses eqsel() itself, so they stop being used for this operator.
--
-- The operator must currently use eqsel() and eqjoinsel(): those are what
-- the estimators fall back on.  Its commutator, if it is a different
-- operator, is attached too, because the planner is free to use either form
-- of a join clause.  Attaching never removes an estimator that is already
-- attached.
--
-- The change is made in the catalog of the current database with ALTER
-- OPERATOR, which requires superuser rights.
--
CREATE FUNCTION pg_refjoinsel_attach(op regoperator,
                                     with_restrict boolean DEFAULT false)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    our_rest CONSTANT oid := '@extschema@.pg_refjoinsel_restrict(internal,oid,internal,integer)'::regprocedure;
    our_join CONSTANT oid := '@extschema@.pg_refjoinsel_join(internal,oid,internal,smallint,internal)'::regprocedure;
    std_rest CONSTANT oid := 'pg_catalog.eqsel(internal,oid,internal,integer)'::regprocedure;
    std_join CONSTANT oid := 'pg_catalog.eqjoinsel(internal,oid,internal,smallint,internal)'::regprocedure;
    o record;
    n integer := 0;
BEGIN
    IF op IS NULL OR with_restrict IS NULL THEN
        RAISE EXCEPTION 'arguments must not be null';
    END IF;

    -- Validate the operator and its commutator before changing anything
    FOR o IN
        SELECT p.oid::regoperator AS name, p.oprleft, p.oprright,
               p.oprrest::oid AS rest, p.oprjoin::oid AS jn
          FROM pg_operator p
         WHERE p.oid = op
            OR p.oid = (SELECT c.oprcom FROM pg_operator c WHERE c.oid = op)
    LOOP
        n := n + 1;
        IF o.oprleft = 0 OR o.oprright = 0 THEN
            RAISE EXCEPTION 'operator % is not a binary operator', o.name;
        END IF;
        IF NOT (o.rest IN (std_rest, our_rest) AND o.jn IN (std_join, our_join)) THEN
            RAISE EXCEPTION 'operator % does not use eqsel and eqjoinsel', o.name
                USING HINT = 'Only operators estimated by eqsel() and eqjoinsel() can be attached.';
        END IF;
    END LOOP;
    IF n = 0 THEN
        RAISE EXCEPTION 'operator with OID % does not exist', op::oid;
    END IF;

    FOR o IN
        SELECT n.nspname, p.oprname, p.oprleft, p.oprright,
               p.oprrest::oid AS rest, p.oprjoin::oid AS jn
          FROM pg_operator p JOIN pg_namespace n ON n.oid = p.oprnamespace
         WHERE (p.oid = op
                OR p.oid = (SELECT c.oprcom FROM pg_operator c WHERE c.oid = op))
           AND (p.oprjoin <> our_join OR (with_restrict AND p.oprrest <> our_rest))
    LOOP
        EXECUTE format('ALTER OPERATOR %I.%s (%s, %s) SET (%s)',
                       o.nspname, o.oprname,
                       format_type(o.oprleft, NULL), format_type(o.oprright, NULL),
                       concat_ws(', ',
                                 CASE WHEN o.jn <> our_join
                                      THEN 'JOIN = @extschema@.pg_refjoinsel_join' END,
                                 CASE WHEN with_restrict AND o.rest <> our_rest
                                      THEN 'RESTRICT = @extschema@.pg_refjoinsel_restrict' END));
    END LOOP;
END;
$$;

--
-- pg_refjoinsel_detach(operator)
--
-- Give the operator and its commutator their standard estimators back.
-- Detaching an operator that is not attached does nothing.
--
CREATE FUNCTION pg_refjoinsel_detach(op regoperator)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    our_rest CONSTANT oid := '@extschema@.pg_refjoinsel_restrict(internal,oid,internal,integer)'::regprocedure;
    our_join CONSTANT oid := '@extschema@.pg_refjoinsel_join(internal,oid,internal,smallint,internal)'::regprocedure;
    o record;
BEGIN
    IF op IS NULL THEN
        RAISE EXCEPTION 'arguments must not be null';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_operator WHERE oid = op) THEN
        RAISE EXCEPTION 'operator with OID % does not exist', op::oid;
    END IF;

    FOR o IN
        SELECT n.nspname, p.oprname, p.oprleft, p.oprright,
               p.oprrest::oid AS rest, p.oprjoin::oid AS jn
          FROM pg_operator p JOIN pg_namespace n ON n.oid = p.oprnamespace
         WHERE (p.oid = op
                OR p.oid = (SELECT c.oprcom FROM pg_operator c WHERE c.oid = op))
           AND (p.oprrest = our_rest OR p.oprjoin = our_join)
    LOOP
        EXECUTE format('ALTER OPERATOR %I.%s (%s, %s) SET (%s)',
                       o.nspname, o.oprname,
                       format_type(o.oprleft, NULL), format_type(o.oprright, NULL),
                       concat_ws(', ',
                                 CASE WHEN o.rest = our_rest THEN 'RESTRICT = pg_catalog.eqsel' END,
                                 CASE WHEN o.jn = our_join THEN 'JOIN = pg_catalog.eqjoinsel' END));
    END LOOP;
END;
$$;

--
-- pg_refjoinsel_detach_all()
--
-- Detach every operator in this database; returns how many there were.
-- Call it before dropping the extension.
--
CREATE FUNCTION pg_refjoinsel_detach_all()
RETURNS integer
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    o regoperator;
    n integer := 0;
BEGIN
    FOR o IN SELECT operator FROM @extschema@.pg_refjoinsel_operators
    LOOP
        PERFORM @extschema@.pg_refjoinsel_detach(o);
        n := n + 1;
    END LOOP;
    RETURN n;
END;
$$;

REVOKE ALL ON FUNCTION pg_refjoinsel_attach(regoperator, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION pg_refjoinsel_detach(regoperator) FROM PUBLIC;
REVOKE ALL ON FUNCTION pg_refjoinsel_detach_all() FROM PUBLIC;
