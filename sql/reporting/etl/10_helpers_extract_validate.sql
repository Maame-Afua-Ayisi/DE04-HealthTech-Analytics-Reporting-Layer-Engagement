-- ---------------------------------------------------------------------------
-- Helpers and the first two steps of the nightly refresh.
--
--   Helpers   etl.normalize_icd10   'I639' -> 'I63.9' (one spelling per code)
--             etl.normalize_sex     ten source spellings -> F / M / U
--             etl.config_value      reads a setting from etl.config
--             etl.suspend_constraints / etl.restore_constraints
--                                   drop FKs and indexes for the bulk load and
--                                   re-create (re-validate) them before commit
--   Step 1    etl.extract(run)      copies the 8 clinical tables into stg.* in one
--                                   consistent snapshot; returns row counts (jsonb)
--   Step 2    etl.validate(run)     runs the data-quality checks on stg.*, stores
--                                   every result, returns 'OK' or 'BLOCK: <reasons>'
--                                   (it reports instead of raising, so the results
--                                   are kept even when the load is blocked)
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on

-- ICD-10 codes are typed with and without the dot (I63.9 / I639).
CREATE FUNCTION etl.normalize_icd10(code text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE RETURN
    CASE WHEN code IS NULL THEN NULL
         WHEN position('.' IN btrim(code)) = 0 AND length(btrim(code)) > 3
         THEN upper(left(btrim(code), 3) || '.' || substr(btrim(code), 4))
         ELSE upper(btrim(code)) END;

-- Sex is coded differently by different source systems.
-- 1 / 2 follow ISO/IEC 5218 (1 = male, 2 = female). Anything else: unknown.
CREATE FUNCTION etl.normalize_sex(sex text) RETURNS char(1)
LANGUAGE sql IMMUTABLE PARALLEL SAFE RETURN
    CASE upper(btrim(coalesce(sex, '')))
         WHEN 'F' THEN 'F' WHEN 'FEMALE' THEN 'F' WHEN '2' THEN 'F'
         WHEN 'M' THEN 'M' WHEN 'MALE'   THEN 'M' WHEN '1' THEN 'M'
         ELSE 'U' END;

CREATE FUNCTION etl.config_value(p_key text) RETURNS text
LANGUAGE sql STABLE RETURN (SELECT value FROM etl.config WHERE key = p_key);

-- ---------------------------------------------------------------- EXTRACT
-- Copies every clinical table into stg in ONE transaction. postgres_fdw runs
-- all remote reads of a local transaction inside one REPEATABLE READ remote
-- transaction, so the eight tables are a consistent snapshot of the source
-- (no bill without its encounter because the encounter arrived a second later).
-- The clinical side only ever sees eight plain sequential reads.
CREATE FUNCTION etl.extract(p_run integer) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    t      text;
    n      bigint;
    counts jsonb := '{}';
BEGIN
    FOREACH t IN ARRAY ARRAY['specialties', 'departments', 'providers', 'patients',
                             'encounters', 'diagnoses', 'procedures', 'billing'] LOOP
        EXECUTE format('TRUNCATE stg.%I', t);
        EXECUTE format('INSERT INTO stg.%I SELECT * FROM src.%I', t, t);
        GET DIAGNOSTICS n = ROW_COUNT;
        EXECUTE format('ANALYZE stg.%I', t);
        counts := counts || jsonb_build_object(t, n);
    END LOOP;
    UPDATE etl.run_log SET rows_extracted = counts WHERE run_id = p_run;
    RETURN counts;
END $$;

-- --------------------------------------------------------------- VALIDATE
-- Runs every data-quality check on the snapshot and stores the result.
-- Returns 'OK' or 'BLOCK: <reasons>'. It does not raise, so the results are
-- committed and visible even when they stop the load.
CREATE FUNCTION etl.validate(p_run integer) RETURNS text
LANGUAGE plpgsql
SET max_parallel_workers_per_gather = 0      -- many small scalar sub-queries: serial is faster
SET work_mem = '64MB'
AS $$
DECLARE
    blockers   text;
    n_now      bigint;
    n_last     bigint;
    min_ratio  numeric := etl.config_value('min_encounter_ratio_vs_last_run')::numeric;
BEGIN
    INSERT INTO etl.dq_result (run_id, check_code, entity, affected, base, pct, severity, status, description)
    SELECT p_run, c.check_code, c.entity, c.affected, c.base,
           round(100.0 * c.affected / nullif(c.base, 0), 4),
           coalesce(r.severity, 'info'),
           CASE WHEN coalesce(r.severity, 'info') = 'info' THEN 'info'
                WHEN r.fail_pct IS NOT NULL AND 100.0 * c.affected / nullif(c.base, 0) > r.fail_pct THEN 'fail'
                WHEN r.warn_pct IS NOT NULL AND 100.0 * c.affected / nullif(c.base, 0) > r.warn_pct THEN 'warn'
                ELSE 'pass' END,
           c.description
    FROM etl.v_dq_checks c
    LEFT JOIN etl.dq_rule r USING (check_code);

    SELECT string_agg(format('%s %s%% > %s%%', d.check_code, round(d.pct, 2), r.fail_pct), '; ')
      INTO blockers
    FROM etl.dq_result d JOIN etl.dq_rule r USING (check_code)
    WHERE d.run_id = p_run AND d.status = 'fail' AND r.severity = 'error';

    -- Volume guard: a half-empty extract must never replace a good warehouse.
    SELECT count(*) INTO n_now FROM stg.encounters;
    SELECT (rows_extracted ->> 'encounters')::bigint INTO n_last
    FROM etl.run_log WHERE status = 'succeeded' ORDER BY run_id DESC LIMIT 1;
    IF n_now = 0 THEN
        blockers := concat_ws('; ', blockers, 'source has no encounters');
    ELSIF n_last IS NOT NULL AND n_now < n_last * min_ratio THEN
        blockers := concat_ws('; ', blockers,
            format('encounters dropped from %s to %s (below %s of last run)', n_last, n_now, min_ratio));
    END IF;

    RETURN CASE WHEN blockers IS NULL THEN 'OK' ELSE 'BLOCK: ' || blockers END;
END $$;

-- ------------------------------------------------- bulk-load helpers
-- Rebuilding a fact table row by row with foreign keys and secondary indexes
-- in place is slow (one integrity check per row per key). These helpers drop
-- them before the rebuild and re-create them afterwards, inside the same
-- transaction. Re-adding a foreign key validates every row in one pass, so
-- the guarantee at commit time is identical: the load commits only if every
-- key is valid.
CREATE FUNCTION etl.suspend_constraints(p_tables regclass[]) RETURNS integer
LANGUAGE plpgsql SET client_min_messages = warning AS $$
DECLARE r record; n integer := 0;
BEGIN
    DROP TABLE IF EXISTS t_suspended;
    CREATE TEMP TABLE t_suspended (seq serial, kind text, ddl text) ON COMMIT DROP;
    -- foreign keys owned by, or pointing at, the tables being rebuilt
    INSERT INTO t_suspended (kind, ddl)
    SELECT 'fk', format('ALTER TABLE %s ADD CONSTRAINT %I %s', c.conrelid::regclass, c.conname, pg_get_constraintdef(c.oid))
    FROM pg_constraint c WHERE c.contype = 'f' AND c.conrelid = ANY (p_tables);
    -- secondary indexes (primary keys and constraint indexes stay)
    INSERT INTO t_suspended (kind, ddl)
    SELECT 'ix', pg_get_indexdef(i.indexrelid)
    FROM pg_index i
    WHERE i.indrelid = ANY (p_tables) AND NOT i.indisprimary
      AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = i.indexrelid);

    FOR r IN SELECT c.conrelid::regclass AS tbl, c.conname FROM pg_constraint c
             WHERE c.contype = 'f' AND c.conrelid = ANY (p_tables) LOOP
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', r.tbl, r.conname);
        n := n + 1;
    END LOOP;
    FOR r IN SELECT i.indexrelid::regclass AS idx FROM pg_index i
             WHERE i.indrelid = ANY (p_tables) AND NOT i.indisprimary
               AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = i.indexrelid) LOOP
        EXECUTE format('DROP INDEX %s', r.idx);
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

CREATE FUNCTION etl.restore_constraints() RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE r record; n integer := 0;
BEGIN
    FOR r IN SELECT ddl FROM t_suspended ORDER BY kind DESC, seq LOOP   -- indexes ('ix') first, then keys ('fk')
        EXECUTE r.ddl;
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;
