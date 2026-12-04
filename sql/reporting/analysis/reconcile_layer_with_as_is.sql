-- Why the reporting layer's answers differ from the baseline (raw) answers.
\pset footer off
\echo Q1: encounters and patients, raw vs reporting layer
SELECT (SELECT count(*) FROM stg.encounters) AS raw_encounters,
       (SELECT count(*) FROM dw.fact_encounter) AS layer_encounters,
       (SELECT count(*) FROM etl.excluded_record WHERE source_table = 'encounters') AS duplicate_encounters_removed,
       (SELECT count(DISTINCT patient_id) FROM stg.encounters) AS raw_distinct_patient_ids,
       (SELECT count(DISTINCT master_patient_id) FROM dw.fact_encounter) AS layer_distinct_patients,
       (SELECT count(*) FROM dw.fact_encounter WHERE specialty_key <> recorded_specialty_key) AS encounters_moved_to_provider_specialty;

\echo Q2: combinations, raw vs layer
SELECT (SELECT count(DISTINCT icd10_code) FROM stg.diagnoses) AS raw_distinct_codes,
       (SELECT count(*) FROM dw.dim_diagnosis) AS layer_distinct_codes,
       (SELECT count(*) FROM stg.diagnoses) - (SELECT count(*) FROM dw.bridge_encounter_diagnosis) AS duplicate_diagnosis_rows_collapsed;

\echo Q4: revenue, raw vs layer
SELECT (SELECT sum(charge_amount) FROM stg.billing) AS raw_gross_charges,
       (SELECT sum(charge_amount) FROM dw.fact_billing) AS layer_gross_charges,
       (SELECT sum(amount) FROM etl.excluded_record WHERE source_table = 'billing' AND reason = 'duplicate_record') AS duplicates_removed,
       (SELECT sum(amount) FROM etl.excluded_record WHERE source_table = 'billing' AND reason = 'orphan_encounter') AS unattributable_orphans,
       (SELECT 2 * sum(abs(charge_amount_source)) FROM dw.fact_billing WHERE charge_amount_source < 0) AS sign_corrections_added;

\echo Provider department history: versions by evidence type
SELECT history_source, confidence, count(*) AS versions, count(DISTINCT provider_id) AS providers,
       min(valid_from) AS earliest_from, max(CASE WHEN valid_to < DATE '9999-12-31' THEN valid_to END) AS latest_to
FROM dw.dim_provider WHERE provider_id > 0 GROUP BY 1, 2 ORDER BY 1, 2;

\echo Encounters by how their department was determined
SELECT department_source, count(*) AS encounters, round(100.0 * count(*) / sum(count(*)) OVER (), 1) AS pct
FROM dw.fact_encounter GROUP BY 1 ORDER BY 1;

\echo Encounters whose department changes when history is used instead of the provider's current department
SELECT count(*) AS encounters_reattributed,
       round(100.0 * count(*) / (SELECT count(*) FROM dw.fact_encounter), 2) AS pct_of_all
FROM dw.fact_encounter f
JOIN dw.dim_provider v ON v.provider_key = f.provider_key
JOIN dw.dim_provider c ON c.provider_id = v.provider_id AND c.is_current
WHERE f.department_key <> c.department_key;
