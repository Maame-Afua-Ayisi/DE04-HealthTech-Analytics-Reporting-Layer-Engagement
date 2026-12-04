-- ============================================================================
-- four_questions_star_schema.sql - the four questions against the star schema only
--
-- The four leadership questions, one section each. Every section starts with a
-- marker line "-- @question <key>": scripts/healthtech.py splits the file on
-- those markers so it can run and time each question on its own (same method
-- for every suite). Run the whole file in any SQL client to see all four answers.
--
-- No summary tables: facts, bridges and dimensions. Timed to decide what to pre-compute (ADR-004).
-- ============================================================================

-- @question q1_specialty_volume
-- ==========================================================================
-- Q1 straight from the star schema (no pre-computed mart). Used to decide what to pre-compute (ADR-004).
SELECT f.admission_month AS month, s.specialty_name, f.visit_type,
       count(*) AS encounters, count(DISTINCT f.master_patient_id) AS distinct_patients
FROM dw.fact_encounter f
JOIN dw.dim_specialty s USING (specialty_key)
GROUP BY 1, 2, 3
ORDER BY 1, 2, 3;

-- @question q2_dx_px_combinations
-- ==========================================================================
-- Q2 straight from the star schema: join the two bridges on the encounter.
-- Each bridge holds one row per encounter per code, so count(*) = encounters.
SELECT d.icd10_code, d.icd10_description, p.cpt_code, p.cpt_description, count(*) AS encounters
FROM dw.bridge_encounter_diagnosis bd
JOIN dw.bridge_encounter_procedure bp USING (encounter_id)
JOIN dw.dim_diagnosis d ON d.diagnosis_key = bd.diagnosis_key
JOIN dw.dim_procedure p ON p.procedure_key = bp.procedure_key
GROUP BY 1, 2, 3, 4
ORDER BY encounters DESC, 1, 3
LIMIT 25;

-- @question q3_readmissions
-- ==========================================================================
-- Q3 straight from the star schema: readmission flags are computed once per refresh on fact_encounter.
SELECT s.specialty_name,
       count(*) FILTER (WHERE f.is_readmission_index)                         AS index_discharges,
       count(*) FILTER (WHERE f.readmitted_30d)                               AS unplanned_readmissions,
       round(100.0 * count(*) FILTER (WHERE f.readmitted_30d)
             / nullif(count(*) FILTER (WHERE f.is_readmission_index), 0), 2)  AS readmission_rate_pct
FROM dw.fact_encounter f
JOIN dw.dim_specialty s USING (specialty_key)
WHERE f.discharge_date IS NOT NULL
GROUP BY s.specialty_name
ORDER BY readmission_rate_pct DESC NULLS LAST;

-- @question q4_revenue
-- ==========================================================================
-- Q4 straight from the star schema.
SELECT b.billed_month AS month, s.specialty_name, count(*) AS billing_records,
       sum(b.charge_amount) AS gross_charges, sum(b.paid_amount) AS collected
FROM dw.fact_billing b
JOIN dw.dim_specialty s USING (specialty_key)
GROUP BY 1, 2
ORDER BY 1, 2;
