-- Cluster-level roles. Run once, as the superuser, in database "postgres".
-- Variables (passed by scripts/healthtech.py from .env):
--   reader_user / reader_pw     read-only login the reporting layer uses to extract
--   etl_user    / etl_pw        owner of the reporting databases, runs the refresh
--   analyst_user / analyst_pw   read-only analyst login for dw / mart / etl views
--
-- Nothing here creates, alters or grants anything INSIDE a clinical database:
-- the reader gets the built-in pg_read_all_data role (PostgreSQL 14+), so the
-- clinical schema needs no GRANT statements, and every session it opens is
-- read-only by default. In production the DBA would create this login on a
-- streaming replica, not on the primary.
\set ON_ERROR_STOP on

SELECT format('CREATE ROLE %I LOGIN', :'reader_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'reader_user') \gexec
SELECT format('CREATE ROLE %I LOGIN', :'etl_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'etl_user') \gexec
SELECT format('CREATE ROLE %I LOGIN', :'analyst_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'analyst_user') \gexec

ALTER ROLE :"reader_user"  PASSWORD :'reader_pw'  NOSUPERUSER NOCREATEDB NOCREATEROLE;
ALTER ROLE :"etl_user"     PASSWORD :'etl_pw'     NOSUPERUSER CREATEDB   NOCREATEROLE;
ALTER ROLE :"analyst_user" PASSWORD :'analyst_pw' NOSUPERUSER NOCREATEDB NOCREATEROLE;

GRANT pg_read_all_data TO :"reader_user";
-- Belt and braces: every transaction this login starts is read-only.
ALTER ROLE :"reader_user" SET default_transaction_read_only = on;
-- Keep the extraction from ever running away on the source.
ALTER ROLE :"reader_user" SET statement_timeout = '30min';

-- Analysts can only read, and never hold long locks on the reporting DB.
ALTER ROLE :"analyst_user" SET default_transaction_read_only = on;
ALTER ROLE :"analyst_user" SET statement_timeout = '5min';
