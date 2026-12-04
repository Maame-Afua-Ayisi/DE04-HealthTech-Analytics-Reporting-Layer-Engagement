-- ============================================================================
-- reporting_layer_tests.sql - SQL assertions on the reporting layer
--
-- Every assertion prints one line: STATUS|test_name|detail (STATUS = PASS/FAIL).
-- scripts/healthtech.py (command "test") runs this file and records each line;
-- the tests that need a refresh, the logins or the source fingerprint are in
-- cmd_test() itself. Sections:
--   t01_model_integrity
--   t02_business_logic
--   t03_marts_match_star
--   t04_scd2_forward_tracking
-- ============================================================================
\set ON_ERROR_STOP on


-- ############################################################################
-- t01_model_integrity
-- ############################################################################
-- Structural integrity of the reporting layer. Output: STATUS|test|detail
SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'fact_encounter_grain_no_duplicate_encounters',
       n || ' encounters in the fact that were identified as duplicate records'
FROM (SELECT count(*) AS n FROM dw.fact_encounter f
      JOIN etl.excluded_record x ON x.source_table = 'encounters' AND x.source_id = f.encounter_id) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'fact_billing_grain_no_duplicate_bills',
       n || ' encounters with two identical billing records'
FROM (SELECT count(*) AS n FROM (SELECT 1 FROM dw.fact_billing
      GROUP BY encounter_id, charge_amount_source, payer_type, billed_date, paid_amount, payment_status_source
      HAVING count(*) > 1) z) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'provider_version_matches_encounter_date',
       n || ' encounters linked to a provider version not valid on the admission day (excluding flagged fallbacks)'
FROM (SELECT count(*) AS n FROM dw.fact_encounter f JOIN dw.dim_provider v USING (provider_key)
      WHERE f.provider_key <> -1 AND NOT (f.admission_date >= v.valid_from AND f.admission_date < v.valid_to)
        AND NOT 'provider_version_fallback' = ANY (f.dq_flags)) x;

SELECT CASE WHEN bad = 0 THEN 'PASS' ELSE 'FAIL' END, 'provider_history_one_current_version_each',
       bad || ' providers without exactly one current version (of ' || total || ')'
FROM (SELECT count(*) FILTER (WHERE n_cur <> 1) AS bad, count(*) AS total FROM (
        SELECT provider_id, count(*) FILTER (WHERE is_current) AS n_cur FROM dw.dim_provider
        WHERE provider_id > 0 GROUP BY provider_id) z) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'provider_history_contiguous_no_gaps',
       n || ' gaps between consecutive versions of a provider'
FROM (SELECT count(*) AS n FROM (
        SELECT valid_to, lead(valid_from) OVER (PARTITION BY provider_id ORDER BY valid_from) AS next_from
        FROM dw.dim_provider WHERE provider_id > 0) z WHERE next_from IS NOT NULL AND next_from <> valid_to) x;

SELECT CASE WHEN n = (SELECT count(*) FROM stg.providers) THEN 'PASS' ELSE 'FAIL' END, 'every_source_provider_has_history',
       n || ' of ' || (SELECT count(*) FROM stg.providers) || ' providers have versions'
FROM (SELECT count(DISTINCT provider_id) AS n FROM dw.dim_provider WHERE provider_id > 0) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'no_overlap_constraint_enforced',
       CASE WHEN n = 0 THEN 'exclusion constraint dim_provider_no_overlap present' ELSE 'missing' END
FROM (SELECT 1 - count(*) AS n FROM pg_constraint WHERE conname = 'dim_provider_no_overlap') x;

SELECT CASE WHEN bool_and(passed) THEN 'PASS' ELSE 'FAIL' END, 'reconciliation_last_run',
       count(*) FILTER (WHERE passed) || ' of ' || count(*) || ' reconciliation checks passed (run ' || max(run_id) || ')'
FROM etl.reconciliation WHERE run_id = (SELECT max(run_id) FROM etl.run_log WHERE status = 'succeeded');

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'no_patient_names_in_dw',
       n || ' name-like columns in schema dw'
FROM (SELECT count(*) AS n FROM information_schema.columns
      WHERE table_schema = 'dw' AND column_name IN ('first_name', 'last_name')) x;


-- ############################################################################
-- t02_business_logic
-- ############################################################################
-- Business rules. Output: STATUS|test|detail
-- Readmission flags recomputed by a different method (window function instead of lateral lookup).
WITH ip AS (
    SELECT encounter_id, master_patient_id, admission_date, discharge_date, is_readmission_index,
           readmitted_30d_any, discharge_disposition,
           -- the next inpatient admission on/after this discharge (overlapping stays skipped)
           (SELECT min(n.admission_date) FROM dw.fact_encounter n
             WHERE n.master_patient_id = f.master_patient_id AND n.visit_type = 'inpatient'
               AND n.encounter_id <> f.encounter_id AND n.admission_date >= f.discharge_date) AS next_adm
    FROM dw.fact_encounter f WHERE f.is_readmission_index
)
SELECT CASE WHEN mismatches = 0 THEN 'PASS' ELSE 'FAIL' END, 'readmission_flag_independent_recompute',
       mismatches || ' mismatches over ' || n || ' index discharges'
FROM (SELECT count(*) AS n,
             count(*) FILTER (WHERE readmitted_30d_any IS DISTINCT FROM coalesce(next_adm - discharge_date <= 30, false)) AS mismatches
      FROM ip) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'readmissions_are_inpatient_within_window',
       n || ' flagged readmissions that are not an inpatient admission 0-30 days after discharge'
FROM (SELECT count(*) AS n FROM dw.fact_encounter f JOIN dw.fact_encounter r ON r.encounter_id = f.readmission_encounter_id
      WHERE f.readmitted_30d_any AND (r.visit_type <> 'inpatient' OR f.days_to_readmission NOT BETWEEN 0 AND 30)) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'planned_readmissions_not_counted',
       n || ' unplanned readmissions flagged on a planned-readmission discharge'
FROM (SELECT count(*) AS n FROM dw.fact_encounter WHERE readmitted_30d AND discharge_disposition = 'planned_readmission') x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'censored_discharges_not_index',
       n || ' index discharges inside the last 30 days of data'
FROM (SELECT count(*) AS n FROM dw.fact_encounter, (SELECT max(admission_date) AS h FROM dw.fact_encounter) m
      WHERE is_readmission_index AND discharge_date > m.h - 30) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'excluded_dispositions_not_index',
       n || ' index discharges with disposition expired / transferred / against_advice'
FROM (SELECT count(*) AS n FROM dw.fact_encounter WHERE is_readmission_index
        AND discharge_disposition IN ('expired', 'transferred', 'against_advice')) x;

-- Patient matching on known cases from the sample (ids exist at every scale).
SELECT CASE WHEN master_patient_id = 709163 THEN 'PASS' ELSE 'FAIL' END, 'duplicate_patient_swapped_dob_linked',
       'patient 740071 (DOB 1981-09-12) -> master ' || master_patient_id || ' (709163, DOB 1981-12-09)'
FROM dw.dim_patient WHERE patient_id = 740071;
SELECT CASE WHEN count(DISTINCT master_patient_id) = 2 THEN 'PASS' ELSE 'FAIL' END, 'same_name_dob_different_people_kept_apart',
       'patients 722394 and 721534 (same name and DOB, different city/region/registration): ' || count(DISTINCT master_patient_id) || ' masters'
FROM dw.dim_patient WHERE patient_id IN (722394, 721534);

-- Provider department history on a known mover (provider 3001: Oncology Korle -> Oncology Ridge).
SELECT CASE WHEN d1.department_id = 220 AND d2.department_id = 208 THEN 'PASS' ELSE 'FAIL' END,
       'provider_history_reports_past_department',
       'provider 3001 on 2025-09-01: dept ' || d1.department_id || ' (expected 220); on 2026-07-01: dept ' || d2.department_id || ' (expected 208, current)'
FROM dw.dim_provider v1 JOIN dw.dim_department d1 ON d1.department_key = v1.department_key,
     dw.dim_provider v2 JOIN dw.dim_department d2 ON d2.department_key = v2.department_key
WHERE v1.provider_id = 3001 AND DATE '2025-09-01' >= v1.valid_from AND DATE '2025-09-01' < v1.valid_to
  AND v2.provider_id = 3001 AND DATE '2026-07-01' >= v2.valid_from AND DATE '2026-07-01' < v2.valid_to;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'pre_upgrade_history_labelled_as_assumption',
       n || ' versions ending on/before the upgrade that are not labelled carried_back_assumption'
FROM (SELECT count(*) AS n FROM dw.dim_provider
      WHERE provider_id > 0 AND valid_to <= etl.config_value('system_upgrade_date')::date
        AND history_source <> 'carried_back_assumption') x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'icd10_codes_normalised',
       n || ' dotless ICD-10 codes left in dim_diagnosis'
FROM (SELECT count(*) AS n FROM dw.dim_diagnosis WHERE position('.' IN icd10_code) = 0 AND length(icd10_code) > 3) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'no_negative_revenue',
       n || ' negative charge amounts in fact_billing'
FROM (SELECT count(*) AS n FROM dw.fact_billing WHERE charge_amount < 0) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'sex_mapped_to_three_values',
       n || ' patients with a sex other than F/M/U'
FROM (SELECT count(*) AS n FROM dw.dim_patient WHERE sex NOT IN ('F', 'M', 'U')) x;


-- ############################################################################
-- t03_marts_match_star
-- ############################################################################
-- The pre-computed marts give exactly the same answers as the star schema.
SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'q1_mart_equals_star', n || ' differing rows'
FROM (SELECT count(*) AS n FROM (
    (SELECT admission_month, specialty_key, visit_type, count(*)::int, count(DISTINCT master_patient_id)::int
       FROM dw.fact_encounter GROUP BY 1, 2, 3
     EXCEPT SELECT month, specialty_key, visit_type, encounters, distinct_patients FROM mart.specialty_month_volume WHERE visit_type <> 'all')
    UNION ALL
    (SELECT month, specialty_key, visit_type, encounters, distinct_patients FROM mart.specialty_month_volume WHERE visit_type <> 'all'
     EXCEPT SELECT admission_month, specialty_key, visit_type, count(*)::int, count(DISTINCT master_patient_id)::int
       FROM dw.fact_encounter GROUP BY 1, 2, 3)) z) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'q2_mart_equals_star', n || ' differing rows'
FROM (SELECT count(*) AS n FROM (
    (SELECT bd.diagnosis_key, bp.procedure_key, count(*)::int FROM dw.bridge_encounter_diagnosis bd
       JOIN dw.bridge_encounter_procedure bp USING (encounter_id) GROUP BY 1, 2
     EXCEPT SELECT diagnosis_key, procedure_key, encounters FROM mart.dx_px_combination)
    UNION ALL
    (SELECT diagnosis_key, procedure_key, encounters FROM mart.dx_px_combination
     EXCEPT SELECT bd.diagnosis_key, bp.procedure_key, count(*)::int FROM dw.bridge_encounter_diagnosis bd
       JOIN dw.bridge_encounter_procedure bp USING (encounter_id) GROUP BY 1, 2)) z) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'q3_mart_equals_star', n || ' specialties differ'
FROM (SELECT count(*) AS n FROM (
    SELECT specialty_key, count(*) FILTER (WHERE is_readmission_index) AS d, count(*) FILTER (WHERE readmitted_30d) AS r
    FROM dw.fact_encounter WHERE discharge_date IS NOT NULL GROUP BY 1
    EXCEPT
    SELECT specialty_key, sum(index_discharges), sum(readmissions_unplanned) FROM mart.readmission_specialty_month GROUP BY 1) z) x;

SELECT CASE WHEN n = 0 THEN 'PASS' ELSE 'FAIL' END, 'q4_mart_equals_star', n || ' differing rows'
FROM (SELECT count(*) AS n FROM (
    (SELECT billed_month, specialty_key, sum(charge_amount), sum(paid_amount) FROM dw.fact_billing GROUP BY 1, 2
     EXCEPT SELECT billed_month, specialty_key, gross_charges, collected FROM mart.revenue_specialty_month)
    UNION ALL
    (SELECT billed_month, specialty_key, gross_charges, collected FROM mart.revenue_specialty_month
     EXCEPT SELECT billed_month, specialty_key, sum(charge_amount), sum(paid_amount) FROM dw.fact_billing GROUP BY 1, 2)) z) x;


-- ############################################################################
-- t04_scd2_forward_tracking
-- ############################################################################
-- "From now on" tracking: a department change in tonight's snapshot opens a new
-- version and closes the old one; reports about earlier dates are unaffected.
-- Runs inside a transaction that is rolled back (only staging is touched, never the source).
BEGIN;
CREATE TEMP TABLE t_before AS
SELECT department_key FROM dw.dim_provider WHERE provider_id = 3002 AND is_current;

UPDATE stg.providers SET department_id = 214 WHERE provider_id = 3002;     -- Orthopaedics Ridge -> Korle
SELECT etl.merge_provider_history(-1, DATE '2027-01-15') AS changed \gset

SELECT CASE WHEN count(*) = 1 AND bool_and(v.valid_from = DATE '2027-01-15' AND d.department_id = 214
                                           AND v.history_source = 'master_snapshot')
            THEN 'PASS' ELSE 'FAIL' END,
       'scd2_new_version_opened',
       'current version for provider 3002: ' || string_agg(d.department_id || ' from ' || v.valid_from, ', ')
FROM dw.dim_provider v JOIN dw.dim_department d USING (department_key)
WHERE v.provider_id = 3002 AND v.is_current;

SELECT CASE WHEN count(*) = 1 THEN 'PASS' ELSE 'FAIL' END, 'scd2_old_version_closed',
       count(*) || ' version(s) of provider 3002 closed on 2027-01-15'
FROM dw.dim_provider WHERE provider_id = 3002 AND valid_to = DATE '2027-01-15' AND NOT is_current;

SELECT CASE WHEN d.department_key = (SELECT department_key FROM t_before) THEN 'PASS' ELSE 'FAIL' END,
       'scd2_past_dates_keep_old_department',
       'provider 3002 on 2026-08-01 still resolves to department_key ' || d.department_key
FROM dw.dim_provider d
WHERE d.provider_id = 3002 AND DATE '2026-08-01' >= d.valid_from AND DATE '2026-08-01' < d.valid_to;

SELECT etl.merge_provider_history(-1, DATE '2027-01-15') AS changed_again \gset
SELECT CASE WHEN :changed_again = 0 THEN 'PASS' ELSE 'FAIL' END, 'scd2_merge_idempotent',
       'second merge on the same snapshot changed ' || :changed_again || ' rows';
ROLLBACK;
