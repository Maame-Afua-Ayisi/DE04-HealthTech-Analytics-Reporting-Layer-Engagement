-- Analyst access: read the star schema, the marts and the health of the
-- refresh. No access to stg (patient names) or src (the clinical system).
-- Variables: analyst_user
\set ON_ERROR_STOP on

GRANT USAGE ON SCHEMA dw, mart, etl TO :"analyst_user";
GRANT SELECT ON ALL TABLES IN SCHEMA dw, mart TO :"analyst_user";
GRANT SELECT ON etl.run_log, etl.run_step, etl.dq_result, etl.dq_rule, etl.excluded_record,
                etl.reconciliation, etl.config, etl.v_refresh_history, etl.v_dq_drift, etl.v_health
             TO :"analyst_user";
GRANT EXECUTE ON FUNCTION etl.health_check(numeric, integer) TO :"analyst_user";
ALTER DEFAULT PRIVILEGES IN SCHEMA dw, mart GRANT SELECT ON TABLES TO :"analyst_user";
REVOKE ALL ON SCHEMA stg, src FROM PUBLIC;
REVOKE EXECUTE ON PROCEDURE etl.refresh(text, text) FROM PUBLIC;
