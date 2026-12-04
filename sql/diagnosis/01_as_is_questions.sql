-- ============================================================================
-- 01_as_is_questions.sql - the four questions against the clinical schema AS-IS
--
-- The four leadership questions, one section each. Every section starts with a
-- marker line "-- @question <key>": scripts/healthtech.py splits the file on
-- those markers so it can run and time each question on its own (same method
-- for every suite). Run the whole file in any SQL client to see all four answers.
--
-- Baseline, before any reporting object exists. Read-only; run as clinical_reader.
-- ============================================================================

-- @question q1_specialty_volume
-- ==========================================================================
-- Q1 (baseline, clinical schema as-is): how busy is each specialty, month by month?
-- Encounter volume and distinct patients by visit type, per specialty, per month.
-- Written the way an analyst would against the source: the front end's
-- denormalised encounters.specialty_id, raw patient ids, no cleaning.
SELECT date_trunc('month', e.admission_date)::date AS month,
       s.specialty_name,
       e.visit_type,
       count(*)                     AS encounters,
       count(DISTINCT e.patient_id) AS distinct_patients
FROM clinical.encounters e
JOIN clinical.specialties s ON s.specialty_id = e.specialty_id
GROUP BY 1, 2, 3
ORDER BY 1, 2, 3;

-- @question q2_dx_px_combinations
-- ==========================================================================
-- Q2 (baseline, clinical schema as-is): which conditions and treatments go together?
-- Most common diagnosis + procedure combinations network-wide, counted as the
-- number of encounters in which both were recorded.
SELECT d.icd10_code,
       d.icd10_description,
       p.cpt_code,
       p.cpt_description,
       count(DISTINCT d.encounter_id) AS encounters
FROM clinical.diagnoses d
JOIN clinical.procedures p ON p.encounter_id = d.encounter_id
GROUP BY 1, 2, 3, 4
ORDER BY encounters DESC, 1, 3
LIMIT 25;

-- @question q3_readmissions
-- ==========================================================================
-- Q3 (baseline, clinical schema as-is): which specialties keep readmitting patients?
-- The brief's definition, literally: a discharge followed by a new encounter for
-- the same patient within 30 days. Every closed encounter is a discharge.
WITH discharges AS (
    SELECT encounter_id, patient_id, specialty_id, discharge_date
    FROM clinical.encounters
    WHERE discharge_date IS NOT NULL
),
readmitted AS (
    SELECT DISTINCT d.encounter_id
    FROM discharges d
    JOIN clinical.encounters n
      ON n.patient_id = d.patient_id
     AND n.encounter_id <> d.encounter_id
     AND n.admission_date BETWEEN d.discharge_date AND d.discharge_date + 30
)
SELECT s.specialty_name,
       count(*)                                               AS discharges,
       count(r.encounter_id)                                  AS readmissions,
       round(100.0 * count(r.encounter_id) / count(*), 2)    AS readmission_rate_pct
FROM discharges d
JOIN clinical.specialties s ON s.specialty_id = d.specialty_id
LEFT JOIN readmitted r ON r.encounter_id = d.encounter_id
GROUP BY s.specialty_name
ORDER BY readmission_rate_pct DESC;

-- @question q4_revenue
-- ==========================================================================
-- Q4 (baseline, clinical schema as-is): where does the money come from?
-- Revenue by specialty by month, from billing (gross charges and cash collected).
SELECT date_trunc('month', b.billed_at)::date AS month,
       s.specialty_name,
       count(*)              AS billing_records,
       sum(b.charge_amount)  AS gross_charges,
       sum(b.paid_amount)    AS collected
FROM clinical.billing b
JOIN clinical.encounters e  ON e.encounter_id = b.encounter_id
JOIN clinical.specialties s ON s.specialty_id = e.specialty_id
GROUP BY 1, 2
ORDER BY 1, 2;
