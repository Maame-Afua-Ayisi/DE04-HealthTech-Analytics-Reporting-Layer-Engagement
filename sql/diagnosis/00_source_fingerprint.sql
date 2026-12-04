-- Fingerprint of the clinical database: structure + content + write counters.
-- Read-only. Run before and after building / refreshing the reporting layer;
-- identical output proves the reporting layer never touched the source.
-- Output: one line per component, "component|value".
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\pset fieldsep '|'
SET default_transaction_read_only = on;

WITH structure AS (
    SELECT 'columns' AS part, string_agg(format('%s.%s:%s:%s:%s', c.relname, a.attname,
              format_type(a.atttypid, a.atttypmod), a.attnotnull, pg_get_expr(d.adbin, d.adrelid)),
              ',' ORDER BY c.relname, a.attnum) AS txt
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'clinical'
    JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
    LEFT JOIN pg_attrdef d ON d.adrelid = c.oid AND d.adnum = a.attnum
    UNION ALL
    SELECT 'relations', string_agg(format('%s:%s', c.relname, c.relkind), ',' ORDER BY c.relname)
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'clinical'
    UNION ALL
    SELECT 'indexes', coalesce(string_agg(pg_get_indexdef(i.indexrelid), ',' ORDER BY 1), '')
    FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'clinical'
    UNION ALL
    SELECT 'constraints', coalesce(string_agg(format('%s:%s', conname, pg_get_constraintdef(co.oid)), ',' ORDER BY conname), '')
    FROM pg_constraint co JOIN pg_namespace n ON n.oid = co.connamespace AND n.nspname = 'clinical'
    UNION ALL
    SELECT 'triggers', coalesce(string_agg(tgname, ',' ORDER BY tgname), '')
    FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'clinical'
    UNION ALL
    SELECT 'other_schemas', coalesce(string_agg(nspname, ',' ORDER BY nspname), '')
    FROM pg_namespace WHERE nspname NOT LIKE 'pg\_%' AND nspname NOT IN ('information_schema', 'public', 'clinical')
)
SELECT 'structure_md5', md5(string_agg(part || '=' || txt, ';' ORDER BY part)) FROM structure
UNION ALL
SELECT 'write_counters', string_agg(format('%s:ins=%s,upd=%s,del=%s', relname, n_tup_ins, n_tup_upd, n_tup_del), ' ' ORDER BY relname)
FROM pg_stat_user_tables WHERE schemaname = 'clinical';

-- Order-independent content checksums (sum of 60-bit slices of row md5s).
SELECT 'content:' || t, n || ' rows, checksum ' || s FROM (
    SELECT 'billing' t, count(*) n, sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) s FROM clinical.billing x
    UNION ALL SELECT 'departments', count(*), sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) FROM clinical.departments x
    UNION ALL SELECT 'diagnoses', count(*), sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) FROM clinical.diagnoses x
    UNION ALL SELECT 'encounters', count(*), sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) FROM clinical.encounters x
    UNION ALL SELECT 'patients', count(*), sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) FROM clinical.patients x
    UNION ALL SELECT 'procedures', count(*), sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) FROM clinical.procedures x
    UNION ALL SELECT 'providers', count(*), sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) FROM clinical.providers x
    UNION ALL SELECT 'specialties', count(*), sum(('x' || substr(md5(x::text), 1, 15))::bit(60)::bigint) FROM clinical.specialties x
) z ORDER BY 1;
