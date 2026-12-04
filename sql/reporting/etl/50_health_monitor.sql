-- IMPROVEMENT BEYOND THE BRIEF: refresh health monitor.
--
-- One question, answered before anyone opens a report: "can I trust the
-- numbers on screen today?"   SELECT * FROM etl.health_check();
--
-- Returns one row per check with OK / WARN / FAIL and a plain-English detail,
-- and an 'overall' row. scripts/healthtech.py health turns it into an exit code
-- (0 / 1 / 2) for Windows Task Scheduler or cron to alert on.
\set ON_ERROR_STOP on

CREATE VIEW etl.v_refresh_history AS
SELECT r.run_id, r.started_at, r.finished_at, r.status, r.triggered_by, r.source_db,
       round(extract(epoch FROM r.finished_at - r.started_at)::numeric, 1) AS seconds,
       r.data_horizon, r.failed_step, r.error_message,
       (r.rows_extracted ->> 'encounters')::bigint AS source_encounters,
       (r.rows_loaded ->> 'fact_encounter')::bigint AS loaded_encounters,
       (SELECT count(*) FROM etl.dq_result d WHERE d.run_id = r.run_id AND d.status = 'warn') AS dq_warnings,
       (SELECT count(*) FROM etl.dq_result d WHERE d.run_id = r.run_id AND d.status = 'fail') AS dq_failures
FROM etl.run_log r;
COMMENT ON VIEW etl.v_refresh_history IS 'Every refresh attempt with duration, outcome and data-quality counts.';

-- Problems whose rate moved noticeably since the previous successful refresh.
CREATE VIEW etl.v_dq_drift AS
WITH ok AS (
    SELECT run_id, row_number() OVER (ORDER BY run_id DESC) AS rn
    FROM etl.run_log WHERE status = 'succeeded'
)
SELECT cur.check_code, cur.entity, prev.pct AS previous_pct, cur.pct AS current_pct,
       round(cur.pct - prev.pct, 4) AS change_pct_points, cur.description
FROM etl.dq_result cur
JOIN ok c ON c.run_id = cur.run_id AND c.rn = 1
JOIN ok p ON p.rn = 2
JOIN etl.dq_result prev ON prev.run_id = p.run_id AND prev.check_code = cur.check_code
WHERE abs(cur.pct - prev.pct) >= 0.1                                  -- at least 0.1 percentage points
  AND abs(cur.pct - prev.pct) >= 0.25 * greatest(prev.pct, 0.0001);   -- and at least a 25% relative change

CREATE FUNCTION etl.health_check(p_max_refresh_age_hours numeric DEFAULT 26,
                                 p_max_data_lag_days integer DEFAULT 3)
RETURNS TABLE (check_name text, status text, detail text)
LANGUAGE plpgsql STABLE AS $$
#variable_conflict use_column
DECLARE
    last_run  etl.run_log;
    last_ok   etl.run_log;
    prev_ok   etl.run_log;
    n         bigint;
    txt       text;
    worst     int := 0;
    lvl       int;
BEGIN
    SELECT * INTO last_run FROM etl.run_log ORDER BY run_id DESC LIMIT 1;
    SELECT * INTO last_ok  FROM etl.run_log WHERE status = 'succeeded' ORDER BY run_id DESC LIMIT 1;
    SELECT * INTO prev_ok  FROM etl.run_log WHERE status = 'succeeded' AND run_id < coalesce(last_ok.run_id, 0)
    ORDER BY run_id DESC LIMIT 1;

    -- 1. Did the most recent refresh work?
    check_name := 'last_refresh';
    IF last_run.run_id IS NULL THEN
        status := 'FAIL'; detail := 'The reporting layer has never been refreshed.';
    ELSIF last_run.status = 'failed' THEN
        status := 'FAIL';
        detail := format('Refresh %s at %s failed in step "%s": %s. Reports still show the data from refresh %s (%s).',
                         last_run.run_id, to_char(last_run.started_at, 'YYYY-MM-DD HH24:MI'), last_run.failed_step,
                         left(last_run.error_message, 300), coalesce(last_ok.run_id::text, 'none'),
                         coalesce(to_char(last_ok.finished_at, 'YYYY-MM-DD HH24:MI'), 'never'));
    ELSIF last_run.status = 'running' AND last_run.started_at < now() - interval '2 hours' THEN
        status := 'FAIL'; detail := format('Refresh %s has been running since %s: probably stuck or killed.',
                                           last_run.run_id, to_char(last_run.started_at, 'YYYY-MM-DD HH24:MI'));
    ELSIF last_run.status = 'running' THEN
        status := 'OK'; detail := format('Refresh %s is running now (started %s).', last_run.run_id,
                                         to_char(last_run.started_at, 'HH24:MI'));
    ELSE
        status := 'OK'; detail := format('Refresh %s succeeded at %s in %s s.', last_run.run_id,
                                         to_char(last_run.finished_at, 'YYYY-MM-DD HH24:MI'),
                                         round(extract(epoch FROM last_run.finished_at - last_run.started_at)::numeric));
    END IF;
    RETURN NEXT;

    -- 2. Are the numbers recent enough?
    check_name := 'refresh_age';
    IF last_ok.run_id IS NULL THEN
        status := 'FAIL'; detail := 'No successful refresh yet.';
    ELSIF last_ok.finished_at < now() - make_interval(secs => p_max_refresh_age_hours * 3600) THEN
        status := 'FAIL'; detail := format('Last successful refresh was %s hours ago (limit %s).',
                                           round(extract(epoch FROM now() - last_ok.finished_at)::numeric / 3600, 1),
                                           p_max_refresh_age_hours);
    ELSE
        status := 'OK'; detail := format('Last successful refresh %s hours ago.',
                                         round(extract(epoch FROM now() - last_ok.finished_at)::numeric / 3600, 1));
    END IF;
    RETURN NEXT;

    -- 3. Is the SOURCE itself up to date? (a refresh can succeed on a stale extract)
    check_name := 'source_data_lag';
    IF last_ok.data_horizon IS NULL THEN
        status := 'WARN'; detail := 'Unknown: no successful refresh.';
    ELSIF current_date - last_ok.data_horizon > p_max_data_lag_days THEN
        status := 'WARN';
        detail := format('Newest encounter in the source is dated %s, %s days ago (limit %s). The refresh works, but the clinical extract feeding it may have stopped updating.',
                         last_ok.data_horizon, current_date - last_ok.data_horizon, p_max_data_lag_days);
    ELSE
        status := 'OK'; detail := format('Newest encounter %s.', last_ok.data_horizon);
    END IF;
    RETURN NEXT;

    -- 4. Did any data-quality rule cross its threshold in the last successful load?
    check_name := 'data_quality_rules';
    SELECT count(*), string_agg(format('%s %s%%', check_code, round(pct, 2)), ', ' ORDER BY check_code)
      INTO n, txt
    FROM etl.dq_result WHERE run_id = last_ok.run_id AND status IN ('warn', 'fail');
    IF last_ok.run_id IS NULL THEN
        status := 'WARN'; detail := 'No successful refresh.';
    ELSIF n > 0 THEN
        status := 'WARN'; detail := format('%s rule(s) above their warning threshold: %s.', n, txt);
    ELSE
        status := 'OK'; detail := 'All data-quality rules within thresholds.';
    END IF;
    RETURN NEXT;

    -- 5. Did a known problem suddenly get worse (or better) since the previous load?
    check_name := 'data_quality_drift';
    SELECT count(*), string_agg(format('%s %s%% -> %s%%', check_code, round(previous_pct, 2), round(current_pct, 2)), ', ')
      INTO n, txt FROM etl.v_dq_drift;
    IF prev_ok.run_id IS NULL THEN
        status := 'OK'; detail := 'Only one successful refresh so far: nothing to compare with.';
    ELSIF n > 0 THEN
        status := 'WARN'; detail := format('Changed since refresh %s: %s.', prev_ok.run_id, txt);
    ELSE
        status := 'OK'; detail := format('No data-quality rate moved materially since refresh %s.', prev_ok.run_id);
    END IF;
    RETURN NEXT;

    -- 6. Did the source shrink?
    check_name := 'source_volume';
    IF prev_ok.run_id IS NULL OR last_ok.run_id IS NULL THEN
        status := 'OK'; detail := format('%s encounters in the last load.', coalesce(last_ok.rows_extracted ->> 'encounters', '0'));
    ELSIF (last_ok.rows_extracted ->> 'encounters')::bigint < 0.98 * (prev_ok.rows_extracted ->> 'encounters')::bigint THEN
        status := 'WARN'; detail := format('Encounters in the source fell from %s to %s.',
                                           prev_ok.rows_extracted ->> 'encounters', last_ok.rows_extracted ->> 'encounters');
    ELSE
        status := 'OK'; detail := format('%s encounters (previous load %s).', last_ok.rows_extracted ->> 'encounters',
                                         prev_ok.rows_extracted ->> 'encounters');
    END IF;
    RETURN NEXT;

    -- 7. Do the reports add up?
    check_name := 'reconciliation';
    SELECT count(*) FILTER (WHERE NOT passed), count(*) INTO n, lvl FROM etl.reconciliation WHERE run_id = last_ok.run_id;
    IF last_ok.run_id IS NULL OR lvl = 0 THEN
        status := 'WARN'; detail := 'No reconciliation results.';
    ELSIF n > 0 THEN
        status := 'FAIL'; detail := format('%s of %s reconciliation checks failed.', n, lvl);
    ELSE
        status := 'OK'; detail := format('All %s reconciliation checks passed (every source row loaded or accounted for).', lvl);
    END IF;
    RETURN NEXT;
END $$;

-- Overall status = the worst individual status.
CREATE VIEW etl.v_health AS
SELECT check_name, status, detail FROM etl.health_check()
UNION ALL
SELECT 'overall',
       CASE max(CASE status WHEN 'FAIL' THEN 2 WHEN 'WARN' THEN 1 ELSE 0 END)
            WHEN 2 THEN 'FAIL' WHEN 1 THEN 'WARN' ELSE 'OK' END,
       'Worst of the checks above.'
FROM etl.health_check();
