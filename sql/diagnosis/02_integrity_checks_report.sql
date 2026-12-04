-- Data-quality profile of the clinical extract, run against the clinical
-- schema as-is (read-only). The checks themselves live in
-- sql/diagnosis/02_integrity_checks.sql so the reporting layer applies exactly the
-- same rules on every refresh (view etl.v_dq_checks over its staging copy).
\set ON_ERROR_STOP on
SET default_transaction_read_only = on;
SET search_path = clinical;
SET max_parallel_workers_per_gather = 0;  -- many small scalar sub-queries: serial is faster
\pset format unaligned
\pset fieldsep '|'
\pset footer off
\set dq_sql `cat /workspace/sql/diagnosis/02_integrity_checks.sql`

SELECT check_code, entity, affected, base,
       round(100.0 * affected / nullif(base, 0), 3) AS pct, description
FROM (
:dq_sql
) checks
ORDER BY entity, check_code;
