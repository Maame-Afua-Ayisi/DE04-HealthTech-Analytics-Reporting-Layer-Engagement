-- Reporting database foundation. Run as the superuser, connected to the
-- (empty) reporting database. Variables from scripts/healthtech.py (.env):
--   etl_user, analyst_user, reader_user, reader_pw,
--   src_host, src_port, src_db, fetch_size
--
-- The reporting layer reaches the clinical database through postgres_fdw,
-- logged in as the read-only reader. Nothing is created in the clinical DB.
\set ON_ERROR_STOP on

CREATE EXTENSION IF NOT EXISTS postgres_fdw;
CREATE EXTENSION IF NOT EXISTS btree_gist;   -- no-overlap rule on provider history

DROP SERVER IF EXISTS clinical_src CASCADE;
CREATE SERVER clinical_src FOREIGN DATA WRAPPER postgres_fdw
    OPTIONS (host :'src_host', port :'src_port', dbname :'src_db',
             fetch_size :'fetch_size', application_name 'healthtech_reporting_extract');
GRANT USAGE ON FOREIGN SERVER clinical_src TO :"etl_user";

-- Everything else belongs to the ETL role.
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CREATE, USAGE ON SCHEMA public TO :"etl_user";
SET ROLE :"etl_user";

CREATE USER MAPPING FOR :"etl_user" SERVER clinical_src
    OPTIONS (user :'reader_user', password :'reader_pw');

CREATE SCHEMA src;    -- foreign tables: live, read-only view of the clinical schema
CREATE SCHEMA stg;    -- nightly snapshot copy of the source, validated before use
CREATE SCHEMA dw;     -- star schema (dimensions, facts, bridges)
CREATE SCHEMA mart;   -- pre-computed answers to the leadership questions
CREATE SCHEMA etl;    -- run log, data-quality results, exclusions, health check

COMMENT ON SCHEMA src  IS 'Foreign tables over the clinical database (postgres_fdw, read-only login). Used only by the extract step.';
COMMENT ON SCHEMA stg  IS 'Snapshot of the clinical source taken at the start of each refresh. Contains patient names: ETL role only.';
COMMENT ON SCHEMA dw   IS 'Dimensional model. Grain of each table documented in its COMMENT.';
COMMENT ON SCHEMA mart IS 'Pre-computed aggregates that answer the four leadership questions instantly.';
COMMENT ON SCHEMA etl  IS 'Refresh orchestration, audit log, data-quality results and refresh health monitoring.';

IMPORT FOREIGN SCHEMA clinical FROM SERVER clinical_src INTO src;
