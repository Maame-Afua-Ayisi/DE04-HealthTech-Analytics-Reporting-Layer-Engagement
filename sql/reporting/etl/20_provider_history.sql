-- Provider department history (SCD Type 2).
--
-- bootstrap_provider_history: runs once, on the first load. Reconstructs as
--   much history as the source allows:
--   * From the system upgrade on, every encounter records its department.
--     For each provider we find the single change date that best explains the
--     departments seen on their encounters (fewest encounters contradicting
--     it). The share of encounters it explains is stored as evidence.
--   * Before the upgrade nothing records a department. The department seen at
--     the upgrade is carried back to the hire date and labelled as an
--     ASSUMPTION ('carried_back_assumption', confidence medium).
-- merge_provider_history: runs on every later refresh. Compares the nightly
--   snapshot of providers with the current version and opens a new version
--   when department or specialty changed. This is the "from now on" tracking.
\set ON_ERROR_STOP on

CREATE FUNCTION etl.bootstrap_provider_history(p_run integer, p_upgrade date) RETURNS integer
LANGUAGE plpgsql SET client_min_messages = warning AS $$
DECLARE n integer;
BEGIN
    DROP TABLE IF EXISTS t_prov_fit;
    CREATE TEMP TABLE t_prov_fit ON COMMIT DROP AS
    WITH cur AS (
        SELECT pr.provider_id, pr.department_id AS cur_dept
        FROM stg.providers pr
    ),
    obs AS (            -- departments recorded on encounters since the upgrade
        SELECT e.provider_id, e.admission_date AS d, e.department_id
        FROM stg.encounters e
        WHERE e.department_id IS NOT NULL AND e.admission_date >= p_upgrade
    ),
    daily AS (
        SELECT o.provider_id, o.d,
               count(*) FILTER (WHERE o.department_id =  c.cur_dept) AS n_cur,
               count(*) FILTER (WHERE o.department_id <> c.cur_dept) AS n_other
        FROM obs o JOIN cur c USING (provider_id)
        GROUP BY o.provider_id, o.d
    ),
    scored AS (         -- errors if the provider moved into the current department on day d
        SELECT provider_id, d, n_cur,
               coalesce(sum(n_cur) OVER (PARTITION BY provider_id ORDER BY d
                        ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
             + sum(n_other) OVER (PARTITION BY provider_id ORDER BY d DESC
                        ROWS UNBOUNDED PRECEDING)                            AS errors,
               sum(n_cur + n_other) OVER (PARTITION BY provider_id)         AS n_obs,
               sum(n_other) OVER (PARTITION BY provider_id)                 AS n_other_total
        FROM daily
    ),
    best AS (
        SELECT DISTINCT ON (provider_id) provider_id, d AS change_date, errors, n_obs, n_other_total
        FROM scored
        WHERE n_cur > 0
        ORDER BY provider_id, errors, d
    ),
    old_dept AS (       -- most frequent other department before the change
        SELECT DISTINCT ON (o.provider_id) o.provider_id, o.department_id AS old_dept
        FROM obs o JOIN best b USING (provider_id) JOIN cur c USING (provider_id)
        WHERE o.d < b.change_date AND o.department_id <> c.cur_dept
        GROUP BY o.provider_id, o.department_id
        ORDER BY o.provider_id, count(*) DESC, o.department_id
    ),
    n_depts AS (
        SELECT provider_id, count(DISTINCT department_id) AS n_dept FROM obs GROUP BY provider_id
    )
    SELECT c.provider_id, c.cur_dept,
           b.change_date, b.errors, b.n_obs, coalesce(b.n_other_total, 0) AS n_other_total,
           od.old_dept, coalesce(nd.n_dept, 0) AS n_dept,
           CASE WHEN b.n_obs > 0 THEN round(1 - b.errors::numeric / b.n_obs, 4) END AS fit_share
    FROM cur c
    LEFT JOIN best b     USING (provider_id)
    LEFT JOIN old_dept od USING (provider_id)
    LEFT JOIN n_depts nd USING (provider_id);

    -- Movers whose change date falls after the upgrade and who have an old department.
    -- Everyone else: one department since the upgrade.
    INSERT INTO dw.dim_provider (provider_id, full_name, npi, specialty_key, department_key, active, hired_at,
                                 valid_from, valid_to, is_current, history_source, confidence, evidence_note, created_run_id)
    SELECT v.provider_id, btrim(pr.full_name), pr.npi, coalesce(s.specialty_key, -1), coalesce(dd.department_key, -1),
           pr.active, pr.hired_at, v.valid_from, v.valid_to, v.valid_to = DATE '9999-12-31',
           v.history_source, v.confidence, v.note, p_run
    FROM (
        -- 1. mover, before the upgrade: assumed to be in the department first seen at the upgrade
        SELECT f.provider_id, f.old_dept AS dept, least(coalesce(pr.hired_at, DATE '1900-01-01'), p_upgrade - 1) AS valid_from,
               p_upgrade AS valid_to, 'carried_back_assumption' AS history_source, 'medium' AS confidence,
               'No department recorded anywhere before the upgrade; department seen on the first post-upgrade encounters carried back.' AS note
        FROM t_prov_fit f JOIN stg.providers pr USING (provider_id)
        WHERE f.n_other_total > 0 AND f.change_date > p_upgrade AND f.old_dept IS NOT NULL
          AND coalesce(pr.hired_at, DATE '1900-01-01') < p_upgrade
        UNION ALL
        -- 2. mover, observed in the old department from the upgrade until the change date
        SELECT f.provider_id, f.old_dept, greatest(p_upgrade, coalesce(pr.hired_at, p_upgrade)), f.change_date, 'observed_in_encounters',
               CASE WHEN f.fit_share >= 0.95 THEN 'high' ELSE 'medium' END,
               format('Change date %s explains %s%% of %s post-upgrade encounters; %s department(s) seen.',
                      f.change_date, round(100 * f.fit_share, 1), f.n_obs, f.n_dept)
        FROM t_prov_fit f JOIN stg.providers pr USING (provider_id)
        WHERE f.n_other_total > 0 AND f.change_date > p_upgrade AND f.old_dept IS NOT NULL
        UNION ALL
        -- 3. mover, current department from the change date
        SELECT f.provider_id, f.cur_dept, f.change_date, DATE '9999-12-31', 'observed_in_encounters',
               CASE WHEN f.fit_share >= 0.95 THEN 'high' ELSE 'medium' END,
               format('Moved into the current department on %s (best-fitting change date).', f.change_date)
        FROM t_prov_fit f
        WHERE f.n_other_total > 0 AND f.change_date > p_upgrade AND f.old_dept IS NOT NULL
        UNION ALL
        -- 4. non-mover, before the upgrade: assumed unchanged
        SELECT f.provider_id, f.cur_dept, least(coalesce(pr.hired_at, DATE '1900-01-01'), p_upgrade - 1), p_upgrade,
               'carried_back_assumption', 'medium',
               'No department recorded anywhere before the upgrade; current department carried back.'
        FROM t_prov_fit f JOIN stg.providers pr USING (provider_id)
        WHERE f.n_obs > 0 AND NOT (f.n_other_total > 0 AND f.change_date > p_upgrade AND f.old_dept IS NOT NULL)
          AND coalesce(pr.hired_at, DATE '1900-01-01') < p_upgrade
        UNION ALL
        -- 5. non-mover, observed since the upgrade (or since hire)
        SELECT f.provider_id, f.cur_dept, greatest(p_upgrade, coalesce(pr.hired_at, p_upgrade)), DATE '9999-12-31',
               'observed_in_encounters',
               CASE WHEN f.fit_share >= 0.95 THEN 'high' ELSE 'medium' END,
               format('One department on %s%% of %s post-upgrade encounters.', round(100 * f.fit_share, 1), f.n_obs)
        FROM t_prov_fit f JOIN stg.providers pr USING (provider_id)
        WHERE f.n_obs > 0 AND NOT (f.n_other_total > 0 AND f.change_date > p_upgrade AND f.old_dept IS NOT NULL)
        UNION ALL
        -- 6. no encounters since the upgrade: only the master record
        SELECT f.provider_id, f.cur_dept, coalesce(pr.hired_at, DATE '1900-01-01'), DATE '9999-12-31',
               'master_snapshot_only', 'low', 'No encounters since the upgrade: department from the provider master only.'
        FROM t_prov_fit f JOIN stg.providers pr USING (provider_id)
        WHERE coalesce(f.n_obs, 0) = 0
    ) v
    JOIN stg.providers pr USING (provider_id)
    LEFT JOIN dw.dim_specialty  s  ON s.specialty_id  = pr.specialty_id
    LEFT JOIN dw.dim_department dd ON dd.department_id = v.dept;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

-- Forward tracking: one call per refresh. p_as_of = the date the change was observed.
CREATE FUNCTION etl.merge_provider_history(p_run integer, p_as_of date) RETURNS integer
LANGUAGE plpgsql SET client_min_messages = warning AS $$
DECLARE n_changed integer; n_new integer;
BEGIN
    DROP TABLE IF EXISTS t_prov_snap;
    CREATE TEMP TABLE t_prov_snap ON COMMIT DROP AS
    SELECT pr.provider_id, btrim(pr.full_name) AS full_name, pr.npi, pr.active, pr.hired_at,
           coalesce(s.specialty_key, -1) AS specialty_key, coalesce(dd.department_key, -1) AS department_key
    FROM stg.providers pr
    LEFT JOIN dw.dim_specialty  s  ON s.specialty_id  = pr.specialty_id
    LEFT JOIN dw.dim_department dd ON dd.department_id = pr.department_id;

    -- Type 1 attributes: corrected on every version.
    UPDATE dw.dim_provider d
    SET full_name = s.full_name, npi = s.npi, active = s.active, hired_at = s.hired_at
    FROM t_prov_snap s
    WHERE d.provider_id = s.provider_id
      AND (d.full_name, d.npi, d.active, d.hired_at) IS DISTINCT FROM (s.full_name, s.npi, s.active, s.hired_at);

    -- Type 2 attributes changed: close the current version, open a new one.
    DROP TABLE IF EXISTS t_prov_changed;
    CREATE TEMP TABLE t_prov_changed ON COMMIT DROP AS
    SELECT d.provider_key, s.*
    FROM dw.dim_provider d JOIN t_prov_snap s USING (provider_id)
    WHERE d.is_current
      AND (d.department_key, d.specialty_key) IS DISTINCT FROM (s.department_key, s.specialty_key);

    -- A change seen on the same day a version started just corrects that version.
    UPDATE dw.dim_provider d
    SET department_key = c.department_key, specialty_key = c.specialty_key,
        history_source = 'master_snapshot', confidence = 'high',
        evidence_note = format('Corrected by snapshot of %s (run %s).', p_as_of, p_run)
    FROM t_prov_changed c
    WHERE d.provider_key = c.provider_key AND d.valid_from >= p_as_of;

    UPDATE dw.dim_provider d
    SET valid_to = p_as_of, is_current = false
    FROM t_prov_changed c
    WHERE d.provider_key = c.provider_key AND d.valid_from < p_as_of;

    INSERT INTO dw.dim_provider (provider_id, full_name, npi, specialty_key, department_key, active, hired_at,
                                 valid_from, is_current, history_source, confidence, evidence_note, created_run_id)
    SELECT c.provider_id, c.full_name, c.npi, c.specialty_key, c.department_key, c.active, c.hired_at,
           p_as_of, true, 'master_snapshot', 'high',
           format('Department/specialty change detected by the snapshot of %s (run %s).', p_as_of, p_run), p_run
    FROM t_prov_changed c
    JOIN dw.dim_provider d ON d.provider_key = c.provider_key
    WHERE d.valid_to = p_as_of;          -- the version just closed
    GET DIAGNOSTICS n_changed = ROW_COUNT;

    -- Providers never seen before.
    INSERT INTO dw.dim_provider (provider_id, full_name, npi, specialty_key, department_key, active, hired_at,
                                 valid_from, is_current, history_source, confidence, evidence_note, created_run_id)
    SELECT s.provider_id, s.full_name, s.npi, s.specialty_key, s.department_key, s.active, s.hired_at,
           coalesce(s.hired_at, p_as_of), true, 'master_snapshot', 'high',
           format('New provider first seen in the snapshot of %s (run %s).', p_as_of, p_run), p_run
    FROM t_prov_snap s
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_provider d WHERE d.provider_id = s.provider_id);
    GET DIAGNOSTICS n_new = ROW_COUNT;

    RETURN n_changed + n_new;
END $$;
