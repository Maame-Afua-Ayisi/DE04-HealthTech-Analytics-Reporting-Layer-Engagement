-- Evidence for the provider department history question: how much of the past
-- can be recovered? Read-only, against the clinical schema as-is.
\set ON_ERROR_STOP on
SET default_transaction_read_only = on;
SET search_path = clinical;
\pset footer off

\echo '== E1. Where could department history live? Columns that tie a provider to a department, by table'
SELECT table_name, string_agg(column_name, ', ' ORDER BY ordinal_position) AS columns
FROM information_schema.columns
WHERE table_schema = 'clinical'
  AND table_name IN ('providers', 'encounters', 'procedures', 'billing', 'diagnoses', 'departments')
GROUP BY table_name ORDER BY table_name;

\echo '== E2. When is encounters.department_id populated? (by month)'
SELECT date_trunc('month', admission_date)::date AS month, count(*) AS encounters,
       count(*) FILTER (WHERE department_id IS NULL) AS without_department
FROM encounters GROUP BY 1 ORDER BY 1;

\echo '== E3. Share of the extract with and without a recorded department'
SELECT count(*) AS encounters,
       count(*) FILTER (WHERE department_id IS NULL) AS no_department,
       round(100.0 * count(*) FILTER (WHERE department_id IS NULL) / count(*), 1) AS pct_no_department,
       min(admission_date) FILTER (WHERE department_id IS NOT NULL) AS first_day_recorded,
       max(admission_date) FILTER (WHERE department_id IS NULL) AS last_day_missing
FROM encounters;

\echo '== E4. Providers seen in more than one department since the upgrade, with the best single change date'
WITH obs AS (
    SELECT e.provider_id, e.admission_date AS d, e.department_id, p.department_id AS cur
    FROM encounters e JOIN providers p USING (provider_id)
    WHERE e.department_id IS NOT NULL
),
movers AS (SELECT provider_id FROM obs GROUP BY 1 HAVING count(DISTINCT department_id) > 1),
daily AS (
    SELECT o.provider_id, o.d, count(*) FILTER (WHERE department_id = cur) AS n_cur,
           count(*) FILTER (WHERE department_id <> cur) AS n_other
    FROM obs o JOIN movers USING (provider_id) GROUP BY 1, 2
),
scored AS (
    SELECT provider_id, d, n_cur,
           coalesce(sum(n_cur) OVER (PARTITION BY provider_id ORDER BY d ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
         + sum(n_other) OVER (PARTITION BY provider_id ORDER BY d DESC ROWS UNBOUNDED PRECEDING) AS errors,
           sum(n_cur + n_other) OVER (PARTITION BY provider_id) AS n_obs
    FROM daily
),
best AS (
    SELECT DISTINCT ON (provider_id) provider_id, d AS change_date, errors, n_obs
    FROM scored WHERE n_cur > 0 ORDER BY provider_id, errors, d
)
SELECT b.provider_id, s.specialty_name AS provider_specialty,
       (SELECT string_agg(DISTINCT dd.department_name || ' @ ' || dd.hospital_name, ' -> ')
          FROM obs o JOIN departments dd ON dd.department_id = o.department_id
         WHERE o.provider_id = b.provider_id AND o.department_id <> o.cur) AS from_department,
       cd.department_name || ' @ ' || cd.hospital_name AS to_department_current,
       b.change_date, b.n_obs AS encounters_observed,
       b.errors AS encounters_contradicting,
       round(100.0 * (1 - b.errors::numeric / b.n_obs), 1) AS pct_explained
FROM best b
JOIN providers p USING (provider_id)
JOIN specialties s ON s.specialty_id = p.specialty_id
JOIN departments cd ON cd.department_id = p.department_id
ORDER BY b.change_date;

\echo '== E5. The contradicting encounters: which department do they carry?'
WITH obs AS (
    SELECT e.provider_id, e.admission_date AS d, e.department_id, p.department_id AS cur
    FROM encounters e JOIN providers p USING (provider_id) WHERE e.department_id IS NOT NULL
),
movers AS (SELECT provider_id FROM obs GROUP BY 1 HAVING count(DISTINCT department_id) > 1),
last_other AS (SELECT provider_id, max(d) AS last_other_day FROM obs WHERE department_id <> cur GROUP BY 1)
SELECT count(*) FILTER (WHERE o.d <= l.last_other_day AND o.department_id = o.cur) AS current_dept_inside_old_period,
       count(*) FILTER (WHERE o.d <= l.last_other_day AND o.department_id <> o.cur) AS old_dept_inside_old_period,
       round(100.0 * count(*) FILTER (WHERE o.d <= l.last_other_day AND o.department_id = o.cur)
             / nullif(count(*) FILTER (WHERE o.d <= l.last_other_day), 0), 1) AS pct_current_inside_old_period
FROM obs o JOIN movers USING (provider_id) JOIN last_other l USING (provider_id);

\echo '== E6. Does encounters.specialty_id reveal a department move? (movers whose departments belong to different specialties)'
WITH m AS (
    SELECT e.provider_id
    FROM encounters e JOIN providers p USING (provider_id)
    WHERE e.department_id IS NOT NULL
    GROUP BY 1 HAVING count(DISTINCT e.department_id) > 1
)
SELECT CASE WHEN e.department_id IS NULL THEN 'before upgrade' ELSE 'after upgrade' END AS period,
       count(*) AS encounters,
       round(100.0 * count(*) FILTER (WHERE e.specialty_id = p.specialty_id) / count(*), 1) AS pct_specialty_equals_provider_specialty,
       round(100.0 * count(*) FILTER (WHERE e.specialty_id = ds.specialty_id) / nullif(count(*) FILTER (WHERE e.department_id IS NOT NULL), 0), 1) AS pct_specialty_equals_department_specialty
FROM encounters e
JOIN m USING (provider_id)
JOIN providers p USING (provider_id)
LEFT JOIN departments d ON d.department_id = e.department_id
LEFT JOIN specialties ds ON ds.specialty_name = d.department_name
GROUP BY 1 ORDER BY 1 DESC;

\echo '== E7. Move rate observed after the upgrade (basis for estimating undetectable moves before it)'
WITH span AS (
    SELECT min(admission_date) FILTER (WHERE department_id IS NOT NULL) AS up_from,
           max(admission_date) AS up_to, min(admission_date) AS ext_from
    FROM encounters
),
movers AS (
    SELECT count(*) AS n FROM (
        SELECT e.provider_id FROM encounters e JOIN providers p USING (provider_id)
        WHERE e.department_id IS NOT NULL GROUP BY 1 HAVING count(DISTINCT e.department_id) > 1) z
)
SELECT (SELECT count(*) FROM providers) AS providers,
       movers.n AS providers_moved_after_upgrade,
       round(((up_to - up_from) + 1) / 30.44, 1) AS months_observed_after,
       round(((up_from - ext_from)) / 30.44, 1) AS months_before_upgrade_in_extract,
       round(100.0 * movers.n / (SELECT count(*) FROM providers), 1) AS pct_providers_moved,
       round(movers.n * ((up_from - ext_from) / 30.44) / (((up_to - up_from) + 1) / 30.44), 1) AS expected_moves_before_upgrade_same_rate
FROM span, movers;

\echo '== E8. Hire dates: is any provider hired inside the extract window? (bounds the history start)'
SELECT min(hired_at), max(hired_at),
       count(*) FILTER (WHERE hired_at >= (SELECT min(admission_date) FROM encounters)) AS hired_during_extract
FROM providers;
