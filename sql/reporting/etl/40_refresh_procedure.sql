-- The refresh. One call does everything:   CALL etl.refresh('scheduled');
--
--   1. log the run (committed first, so even a crash leaves a trace)
--   2. extract   - consistent snapshot of the clinical DB into stg
--   3. validate  - data-quality checks; stops here if a blocking rule fails
--   4. load      - rebuild dimensions, facts, bridges, marts; reconcile; atomic
--   5. log success (or the failed step and the error)
--
-- Each step is its own transaction. A failure in any step leaves the
-- warehouse exactly as it was after the last successful refresh.
-- Idempotent: running it twice in a row gives identical tables.
-- p_fail_step is for tests only: it injects a failure into that step.
\set ON_ERROR_STOP on

CREATE PROCEDURE etl.refresh(p_triggered_by text DEFAULT 'manual', p_fail_step text DEFAULT NULL)
LANGUAGE plpgsql AS $$
DECLARE
    v_run    integer;
    v_step   text;
    v_detail text;
    v_err    text;
    v_t0     timestamptz;
    v_lock   bigint := hashtext('healthtech_reporting_refresh');
BEGIN
    IF NOT pg_try_advisory_lock(v_lock) THEN
        RAISE EXCEPTION 'another refresh is already running';
    END IF;

    INSERT INTO etl.run_log (triggered_by, source_db)
    VALUES (p_triggered_by,
            (SELECT option_value FROM pg_foreign_server fs, pg_options_to_table(fs.srvoptions)
             WHERE fs.srvname = 'clinical_src' AND option_name = 'dbname'))
    RETURNING run_id INTO v_run;
    COMMIT;

    FOREACH v_step IN ARRAY ARRAY['extract', 'validate', 'load'] LOOP
        v_err := NULL;
        BEGIN
            v_t0 := clock_timestamp();
            CASE v_step
                WHEN 'extract'  THEN v_detail := etl.extract(v_run)::text;
                WHEN 'validate' THEN v_detail := etl.validate(v_run);
                WHEN 'load'     THEN v_detail := etl.load_warehouse(v_run, p_fail_step);
            END CASE;
            IF p_fail_step = v_step AND v_step <> 'load' THEN
                RAISE EXCEPTION 'injected failure in % (test)', v_step;
            END IF;
            INSERT INTO etl.run_step (run_id, step, started_at, finished_at, detail)
            VALUES (v_run, v_step, v_t0, clock_timestamp(), v_detail);
        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
        END;

        -- Validation reports blocking problems without raising, so its results stay.
        IF v_err IS NULL AND v_step = 'validate' AND v_detail LIKE 'BLOCK:%' THEN
            v_err := 'data-quality rules blocked the load: ' || substr(v_detail, 8);
        END IF;

        IF v_err IS NOT NULL THEN
            UPDATE etl.run_log
            SET status = 'failed', finished_at = clock_timestamp(), failed_step = v_step, error_message = v_err
            WHERE run_id = v_run;
            COMMIT;
            PERFORM pg_advisory_unlock(v_lock);
            RAISE EXCEPTION 'refresh run % failed in step %: %', v_run, v_step, v_err;
        END IF;
        COMMIT;
    END LOOP;

    UPDATE etl.run_log SET status = 'succeeded', finished_at = clock_timestamp() WHERE run_id = v_run;
    COMMIT;
    PERFORM pg_advisory_unlock(v_lock);
    RAISE NOTICE 'refresh run % succeeded', v_run;
END $$;
