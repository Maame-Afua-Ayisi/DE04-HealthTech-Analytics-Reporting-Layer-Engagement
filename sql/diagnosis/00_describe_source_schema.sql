-- ---------------------------------------------------------------------------
-- Describe the clinical schema exactly as delivered (read-only).
--
-- Answers the first diagnosis questions before any data is looked at:
--   * which tables and columns exist, with their types and nullability,
--   * which keys, foreign keys and indexes protect them (spoiler: primary keys only),
--   * how big each table is.
-- Output goes to evidence/00_schema.txt.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET default_transaction_read_only = on;
\pset footer off

\echo == 1. Tables, row estimates and size on disk
SELECT c.relname                                    AS table_name,
       c.reltuples::bigint                          AS approx_rows,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'clinical' AND c.relkind = 'r'
ORDER BY pg_total_relation_size(c.oid) DESC;

\echo
\echo == 2. Columns
SELECT table_name, ordinal_position AS pos, column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema = 'clinical'
ORDER BY table_name, ordinal_position;

\echo
\echo == 3. Constraints (primary keys, foreign keys, checks)
SELECT conrelid::regclass AS table_name,
       CASE contype WHEN 'p' THEN 'primary key' WHEN 'f' THEN 'foreign key'
                    WHEN 'u' THEN 'unique'      WHEN 'c' THEN 'check' ELSE contype::text END AS kind,
       pg_get_constraintdef(oid) AS definition
FROM pg_constraint
WHERE connamespace = 'clinical'::regnamespace
ORDER BY 1, 2;

\echo
\echo == 4. Indexes (every report query must scan whole tables if only primary keys exist)
SELECT tablename AS table_name, indexname AS index_name, indexdef AS definition
FROM pg_indexes
WHERE schemaname = 'clinical'
ORDER BY 1, 2;

\echo
\echo == 5. Summary
SELECT (SELECT count(*) FROM pg_constraint WHERE connamespace = 'clinical'::regnamespace AND contype = 'f') AS foreign_keys,
       (SELECT count(*) FROM pg_indexes WHERE schemaname = 'clinical')                                    AS indexes,
       (SELECT count(*) FROM pg_constraint WHERE connamespace = 'clinical'::regnamespace AND contype = 'p') AS primary_keys;
