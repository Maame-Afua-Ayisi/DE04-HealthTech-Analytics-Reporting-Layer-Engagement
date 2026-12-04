-- ============================================================================
-- four_questions_layer.sql - the four questions against the reporting layer
--
-- The four leadership questions, one section each. Every section starts with a
-- marker line "-- @question <key>": scripts/healthtech.py splits the file on
-- those markers so it can run and time each question on its own (same method
-- for every suite). Run the whole file in any SQL client to see all four answers.
--
-- Reads the pre-computed summary tables (schema mart). Run as reporting_analyst.
-- ============================================================================

-- @question q1_specialty_volume
-- ==========================================================================
-- Q1 (reporting layer): encounters and distinct patients by specialty, month and visit type.
-- Reads the pre-computed mart; one row per month x specialty x visit type.
SELECT month, specialty_name, visit_type, encounters, distinct_patients
FROM mart.specialty_month_volume
WHERE visit_type <> 'all'
ORDER BY month, specialty_name, visit_type;

-- @question q2_dx_px_combinations
-- ==========================================================================
-- Q2 (reporting layer): most common diagnosis + procedure combinations network-wide.
SELECT icd10_code, diagnosis_description, cpt_code, procedure_description,
       encounters, encounters_primary_dx, distinct_patients
FROM mart.dx_px_combination
ORDER BY encounters DESC, icd10_code, cpt_code
LIMIT 25;

-- @question q3_readmissions
-- ==========================================================================
-- Q3 (reporting layer): 30-day unplanned readmission rate by specialty, whole history.
-- Shows the recommended definition next to the brief's literal one.
SELECT specialty_name,
       sum(index_discharges)                                                             AS index_discharges,
       sum(readmissions_unplanned)                                                       AS unplanned_readmissions,
       round(100.0 * sum(readmissions_unplanned) / nullif(sum(index_discharges), 0), 2)  AS readmission_rate_pct,
       round(100.0 * sum(literal_readmissions) / nullif(sum(literal_discharges), 0), 2)  AS literal_definition_rate_pct
FROM mart.readmission_specialty_month
GROUP BY specialty_name
ORDER BY readmission_rate_pct DESC NULLS LAST;

-- @question q4_revenue
-- ==========================================================================
-- Q4 (reporting layer): revenue by specialty by month (gross charges and cash collected).
SELECT billed_month AS month, specialty_name, billing_records, gross_charges, collected
FROM mart.revenue_specialty_month
ORDER BY billed_month, specialty_name;
