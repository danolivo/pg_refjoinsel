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

--
-- pg_refjoinsel_attach(operator)
--
-- Make an equality operator use the estimators above.  The operator must
-- currently use eqsel() and eqjoinsel(): those are what the estimators fall
-- back on.  Attaching an operator that is already attached does nothing.
--
-- The change is made in the catalog of the current database with ALTER
-- OPERATOR, so the caller must own the operator (be a superuser, for a
-- built-in one).  Detach every operator before dropping the extension.
--
CREATE FUNCTION pg_refjoinsel_attach(op regoperator)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    o record;
BEGIN
    SELECT n.nspname, p.oprname, p.oprleft, p.oprright, p.oprrest, p.oprjoin
      INTO o
      FROM pg_operator p JOIN pg_namespace n ON n.oid = p.oprnamespace
     WHERE p.oid = op;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'operator with OID % does not exist', op::oid;
    END IF;

    IF o.oprrest = '@extschema@.pg_refjoinsel_restrict'::regproc
       AND o.oprjoin = '@extschema@.pg_refjoinsel_join'::regproc THEN
        RETURN;
    END IF;

    IF o.oprleft = 0 OR o.oprright = 0 THEN
        RAISE EXCEPTION 'operator % is not a binary operator', op;
    END IF;

    IF o.oprrest <> 'pg_catalog.eqsel'::regproc
       OR o.oprjoin <> 'pg_catalog.eqjoinsel'::regproc THEN
        RAISE EXCEPTION 'operator % does not use eqsel and eqjoinsel', op
            USING HINT = 'Only operators estimated by eqsel() and eqjoinsel() can be attached.';
    END IF;

    EXECUTE format('ALTER OPERATOR %I.%s (%s, %s) SET (RESTRICT = %s, JOIN = %s)',
                   o.nspname, o.oprname,
                   format_type(o.oprleft, NULL), format_type(o.oprright, NULL),
                   '@extschema@.pg_refjoinsel_restrict',
                   '@extschema@.pg_refjoinsel_join');
END;
$$;

--
-- pg_refjoinsel_detach(operator)
--
-- Give the operator its standard estimators back.  Detaching an operator
-- that is not attached does nothing.
--
CREATE FUNCTION pg_refjoinsel_detach(op regoperator)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    o record;
BEGIN
    SELECT n.nspname, p.oprname, p.oprleft, p.oprright, p.oprrest, p.oprjoin
      INTO o
      FROM pg_operator p JOIN pg_namespace n ON n.oid = p.oprnamespace
     WHERE p.oid = op;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'operator with OID % does not exist', op::oid;
    END IF;

    IF o.oprrest <> '@extschema@.pg_refjoinsel_restrict'::regproc
       AND o.oprjoin <> '@extschema@.pg_refjoinsel_join'::regproc THEN
        RETURN;
    END IF;

    EXECUTE format('ALTER OPERATOR %I.%s (%s, %s) SET (RESTRICT = %s, JOIN = %s)',
                   o.nspname, o.oprname,
                   format_type(o.oprleft, NULL), format_type(o.oprright, NULL),
                   'pg_catalog.eqsel', 'pg_catalog.eqjoinsel');
END;
$$;

REVOKE ALL ON FUNCTION pg_refjoinsel_attach(regoperator) FROM PUBLIC;
REVOKE ALL ON FUNCTION pg_refjoinsel_detach(regoperator) FROM PUBLIC;

--
-- Operators currently attached in this database.
--
CREATE VIEW pg_refjoinsel_operators AS
SELECT p.oid::regoperator AS operator
  FROM pg_catalog.pg_operator p
 WHERE p.oprjoin = '@extschema@.pg_refjoinsel_join'::regproc
    OR p.oprrest = '@extschema@.pg_refjoinsel_restrict'::regproc;

GRANT SELECT ON pg_refjoinsel_operators TO PUBLIC;
