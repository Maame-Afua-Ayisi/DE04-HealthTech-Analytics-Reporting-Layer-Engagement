-- ---------------------------------------------------------------------------
-- Data-quality checks, written ONCE and used in two places:
--   * the diagnosis (sql/diagnosis/02_integrity_checks_report.sql) runs it against
--     the clinical schema as-is      -> SET search_path = clinical
--   * the reporting layer wraps it in the view etl.v_dq_checks over its
--     staging copy (sql/reporting/ddl/02_reporting_schema.sql, section 5) -> table names resolve to stg.*
-- Table names are therefore deliberately unqualified.
-- No trailing semicolon: the including script supplies it.
--
-- One row per check: check_code, entity, description, affected, base.
-- "affected" counts rows of "entity" that fail the check; "base" is the
-- population the percentage is taken over.
-- ---------------------------------------------------------------------------
WITH params AS (
    SELECT min(admission_date) FILTER (WHERE department_id IS NOT NULL) AS upgrade_date,
           max(admission_date)                                          AS horizon
    FROM encounters
),
pat AS (
    SELECT p.*,
           lower(btrim(first_name)) AS fn,
           lower(btrim(last_name))  AS lnm,
           CASE WHEN extract(day FROM date_of_birth) <= 12
                THEN make_date(extract(year FROM date_of_birth)::int,
                               extract(day FROM date_of_birth)::int,
                               extract(month FROM date_of_birth)::int) END AS dob_swapped
    FROM patients p
),
pat_match AS (
    SELECT patient_id,
           min(patient_id) OVER (PARTITION BY fn, lnm, city, region, registered_at,
                                 least(date_of_birth, coalesce(dob_swapped, date_of_birth))) AS master_patient_id
    FROM pat
),
enc_dup AS (
    SELECT encounter_id,
           row_number() OVER (PARTITION BY patient_id, provider_id, department_id, visit_type,
                              admission_date, discharge_date, admission_source,
                              discharge_disposition, specialty_id ORDER BY encounter_id) AS rn
    FROM encounters
),
bill_dup AS (
    SELECT billing_id,
           row_number() OVER (PARTITION BY encounter_id, charge_amount, payer_type, billed_at,
                              paid_amount, payment_status ORDER BY billing_id) AS rn
    FROM billing
),
enc_seq AS (
    SELECT e.patient_id, e.admission_date,
           bool_or(e.discharge_disposition = 'expired') OVER (
               PARTITION BY e.patient_id ORDER BY e.admission_date, e.encounter_id
               ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS after_expired
    FROM encounters e
),
dx_norm AS (
    SELECT d.*,
           CASE WHEN position('.' IN btrim(icd10_code)) = 0 AND length(btrim(icd10_code)) > 3
                THEN upper(left(btrim(icd10_code), 3) || '.' || substr(btrim(icd10_code), 4))
                ELSE upper(btrim(icd10_code)) END AS icd10_norm
    FROM diagnoses d
),
dx_enc AS (
    SELECT encounter_id,
           count(*) FILTER (WHERE is_primary) AS n_primary
    FROM diagnoses GROUP BY encounter_id
),
prov_post AS (
    SELECT provider_id, count(DISTINCT department_id) AS n_dept
    FROM encounters, params
    WHERE department_id IS NOT NULL AND admission_date >= params.upgrade_date
      AND provider_id IN (SELECT provider_id FROM providers)
    GROUP BY provider_id
),
city_region(city, region) AS (
    VALUES ('Accra', 'Greater Accra'), ('Tema', 'Greater Accra'), ('Kumasi', 'Ashanti'),
           ('Tamale', 'Northern'), ('Ho', 'Volta'), ('Takoradi', 'Western'),
           ('Cape Coast', 'Central')
),
inpatient_discharges AS (
    SELECT patient_id, discharge_date
    FROM encounters
    WHERE visit_type = 'inpatient' AND discharge_date IS NOT NULL
)
-- ---------------------------------------------------------------- patients
SELECT 'PAT_DUPLICATE_RECORD' AS check_code, 'patients' AS entity,
       'Same person registered twice: same name (ignoring case/spaces), city, region and registration date; date of birth equal or day/month swapped' AS description,
       (SELECT count(*) FROM pat_match WHERE patient_id <> master_patient_id) AS affected,
       (SELECT count(*) FROM patients) AS base
UNION ALL
SELECT 'PAT_SAME_NAME_DOB_NOT_DUPLICATE', 'patients',
       'Same name and date of birth but different city, region and registration date: looks like a duplicate, treated as different people',
       (SELECT coalesce(sum(n_rows), 0) FROM (SELECT count(*) AS n_rows FROM pat JOIN pat_match USING (patient_id)
                                              GROUP BY fn, lnm, date_of_birth
                                              HAVING count(DISTINCT master_patient_id) > 1) z),
       (SELECT count(*) FROM patients)
UNION ALL
SELECT 'PAT_SEX_NONSTANDARD', 'patients',
       'Sex not coded as F or M (lower case, Female/Male, 1/2, U or empty)',
       (SELECT count(*) FROM patients WHERE sex IS NULL OR sex NOT IN ('F', 'M')),
       (SELECT count(*) FROM patients)
UNION ALL
SELECT 'PAT_SEX_UNKNOWN', 'patients',
       'Sex genuinely unknown after mapping (U or empty)',
       (SELECT count(*) FROM patients WHERE sex IS NULL OR btrim(sex) IN ('', 'U', 'u')),
       (SELECT count(*) FROM patients)
UNION ALL
SELECT 'PAT_DOB_IMPLAUSIBLE', 'patients',
       'Date of birth after the newest encounter in the extract or more than 120 years before it',
       (SELECT count(*) FROM patients, params WHERE date_of_birth > params.horizon
                                              OR date_of_birth < params.horizon - interval '120 years'),
       (SELECT count(*) FROM patients)
UNION ALL
SELECT 'PAT_DOB_AFTER_REGISTRATION', 'patients',
       'Date of birth later than the registration date',
       (SELECT count(*) FROM patients WHERE date_of_birth > registered_at),
       (SELECT count(*) FROM patients)
UNION ALL
SELECT 'PAT_NAME_FORMAT', 'patients',
       'Name with leading/trailing spaces or not in Title Case (e.g. ADJOA)',
       (SELECT count(*) FROM patients WHERE first_name <> btrim(first_name) OR last_name <> btrim(last_name)
                                       OR btrim(first_name) <> initcap(btrim(first_name))
                                       OR btrim(last_name) <> initcap(btrim(last_name))),
       (SELECT count(*) FROM patients)
UNION ALL
SELECT 'PAT_CITY_REGION_MISMATCH', 'patients',
       'City is not in the recorded region (e.g. Kumasi recorded in Greater Accra)',
       (SELECT count(*) FROM patients p JOIN city_region cr ON cr.city = p.city WHERE cr.region <> p.region),
       (SELECT count(*) FROM patients)
-- ---------------------------------------------------------------- providers
UNION ALL
SELECT 'PROV_SAME_NAME_DIFFERENT_NPI', 'providers',
       'Two provider records share a name but have different NPIs: different people, not duplicates',
       (SELECT count(*) FROM (SELECT count(*) OVER (PARTITION BY full_name) AS n FROM providers) z WHERE n > 1),
       (SELECT count(*) FROM providers)
UNION ALL
SELECT 'PROV_INACTIVE_STILL_SEEING_PATIENTS', 'providers',
       'Flagged inactive but has encounters in the last 30 days of the extract',
       (SELECT count(*) FROM providers p, params WHERE NOT p.active AND EXISTS (
            SELECT 1 FROM encounters e WHERE e.provider_id = p.provider_id
                                         AND e.admission_date > params.horizon - 30)),
       (SELECT count(*) FROM providers)
UNION ALL
SELECT 'PROV_DEPARTMENT_CHANGED', 'providers',
       'Provider recorded in more than one department since the upgrade: department history exists but providers.department_id keeps only the latest',
       (SELECT count(*) FROM prov_post WHERE n_dept > 1),
       (SELECT count(*) FROM providers)
-- ---------------------------------------------------------------- encounters
UNION ALL
SELECT 'ENC_DUPLICATE_RECORD', 'encounters',
       'Encounter identical to another in every column except its id (no diagnoses, procedures or bills attached)',
       (SELECT count(*) FROM enc_dup WHERE rn > 1),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_ORPHAN_PATIENT', 'encounters',
       'Encounter points to a patient id that does not exist',
       (SELECT count(*) FROM encounters e WHERE NOT EXISTS (SELECT 1 FROM patients p WHERE p.patient_id = e.patient_id)),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_ORPHAN_PROVIDER', 'encounters',
       'Encounter points to a provider id that does not exist',
       (SELECT count(*) FROM encounters e WHERE NOT EXISTS (SELECT 1 FROM providers p WHERE p.provider_id = e.provider_id)),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_DEPARTMENT_MISSING_BEFORE_UPGRADE', 'encounters',
       'Department empty because the column did not exist before the system upgrade',
       (SELECT count(*) FROM encounters, params WHERE department_id IS NULL AND admission_date < params.upgrade_date),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_DEPARTMENT_MISSING_AFTER_UPGRADE', 'encounters',
       'Department empty on an encounter after the upgrade',
       (SELECT count(*) FROM encounters, params WHERE department_id IS NULL AND admission_date >= params.upgrade_date),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_DEPARTMENT_NOT_PROVIDER_CURRENT', 'encounters',
       'Encounter department differs from the provider''s current department (evidence of past transfers)',
       (SELECT count(*) FROM encounters e JOIN providers p USING (provider_id) WHERE e.department_id <> p.department_id),
       (SELECT count(*) FROM encounters WHERE department_id IS NOT NULL)
UNION ALL
SELECT 'ENC_SPECIALTY_DISAGREES_WITH_PROVIDER', 'encounters',
       'Front-end copy of specialty differs from the treating provider''s specialty',
       (SELECT count(*) FROM encounters e JOIN providers p USING (provider_id) WHERE e.specialty_id <> p.specialty_id),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_DISCHARGE_BEFORE_ADMISSION', 'encounters',
       'Discharge date earlier than admission date',
       (SELECT count(*) FROM encounters WHERE discharge_date < admission_date),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_OPEN_STALE', 'encounters',
       'Never closed (no discharge date) and admitted more than 30 days before the end of the extract',
       (SELECT count(*) FROM encounters, params WHERE discharge_date IS NULL AND admission_date < params.horizon - 30),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_OPEN_RECENT', 'encounters',
       'Not yet closed, admitted in the last 30 days of the extract (expected: still in hospital)',
       (SELECT count(*) FROM encounters, params WHERE discharge_date IS NULL AND admission_date >= params.horizon - 30),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_AFTER_PATIENT_EXPIRED', 'encounters',
       'Encounter for a patient after an earlier encounter recorded the patient as expired (died)',
       (SELECT count(*) FROM enc_seq WHERE after_expired),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_BEFORE_BIRTH', 'encounters',
       'Encounter admitted before the patient''s recorded date of birth',
       (SELECT count(*) FROM encounters e JOIN patients p USING (patient_id) WHERE e.admission_date < p.date_of_birth),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_OUTPATIENT_FOLLOWUP_AFTER_DISCHARGE', 'encounters',
       'Outpatient visit within 30 days of an inpatient discharge for the same patient: counts as a "readmission" under the literal definition',
       (SELECT count(*) FROM encounters e WHERE e.visit_type = 'outpatient' AND EXISTS (
            SELECT 1 FROM inpatient_discharges i WHERE i.patient_id = e.patient_id
              AND e.admission_date BETWEEN i.discharge_date AND i.discharge_date + 30)),
       (SELECT count(*) FROM encounters WHERE visit_type = 'outpatient')
UNION ALL
SELECT 'ENC_NO_DIAGNOSIS', 'encounters',
       'Encounter with no diagnosis recorded',
       (SELECT count(*) FROM encounters e WHERE NOT EXISTS (SELECT 1 FROM diagnoses d WHERE d.encounter_id = e.encounter_id)),
       (SELECT count(*) FROM encounters)
UNION ALL
SELECT 'ENC_NO_BILLING', 'encounters',
       'Encounter with no billing record',
       (SELECT count(*) FROM encounters e WHERE NOT EXISTS (SELECT 1 FROM billing b WHERE b.encounter_id = e.encounter_id)),
       (SELECT count(*) FROM encounters)
-- ---------------------------------------------------------------- diagnoses / procedures
UNION ALL
SELECT 'DX_CODE_WITHOUT_DOT', 'diagnoses',
       'ICD-10 code typed without its dot (I639 instead of I63.9): the same condition appears twice',
       (SELECT count(*) FROM diagnoses WHERE position('.' IN icd10_code) = 0 AND length(btrim(icd10_code)) > 3),
       (SELECT count(*) FROM diagnoses)
UNION ALL
SELECT 'DX_DUPLICATE_IN_ENCOUNTER', 'diagnoses',
       'Same diagnosis (after code normalisation) recorded more than once on one encounter',
       (SELECT coalesce(sum(n - 1), 0) FROM (SELECT count(*) AS n FROM dx_norm GROUP BY encounter_id, icd10_norm HAVING count(*) > 1) z),
       (SELECT count(*) FROM diagnoses)
UNION ALL
SELECT 'DX_MULTIPLE_PRIMARY', 'encounters',
       'Encounter with more than one primary diagnosis',
       (SELECT count(*) FROM dx_enc WHERE n_primary > 1),
       (SELECT count(*) FROM dx_enc)
UNION ALL
SELECT 'DX_NO_PRIMARY', 'encounters',
       'Encounter with diagnoses but none marked primary',
       (SELECT count(*) FROM dx_enc WHERE n_primary = 0),
       (SELECT count(*) FROM dx_enc)
UNION ALL
SELECT 'DX_DATED_AFTER_DISCHARGE', 'diagnoses',
       'Diagnosis dated after the encounter''s discharge',
       (SELECT count(*) FROM diagnoses d JOIN encounters e USING (encounter_id) WHERE d.diagnosed_at > e.discharge_date),
       (SELECT count(*) FROM diagnoses)
UNION ALL
SELECT 'PX_DATED_AFTER_DISCHARGE', 'procedures',
       'Procedure dated after the encounter''s discharge',
       (SELECT count(*) FROM procedures p JOIN encounters e USING (encounter_id) WHERE p.performed_at > e.discharge_date),
       (SELECT count(*) FROM procedures)
UNION ALL
SELECT 'PX_BY_OTHER_PROVIDER', 'procedures',
       'Procedure performed by a provider other than the encounter''s provider (normal in practice)',
       (SELECT count(*) FROM procedures p JOIN encounters e USING (encounter_id) WHERE p.provider_id <> e.provider_id),
       (SELECT count(*) FROM procedures)
-- ---------------------------------------------------------------- billing
UNION ALL
SELECT 'BILL_DUPLICATE_RECORD', 'billing',
       'Billing record identical to another for the same encounter except its id: revenue counted twice',
       (SELECT count(*) FROM bill_dup WHERE rn > 1),
       (SELECT count(*) FROM billing)
UNION ALL
SELECT 'BILL_ORPHAN_ENCOUNTER', 'billing',
       'Billing record for an encounter that does not exist: revenue cannot be attributed to a specialty',
       (SELECT count(*) FROM billing b WHERE NOT EXISTS (SELECT 1 FROM encounters e WHERE e.encounter_id = b.encounter_id)),
       (SELECT count(*) FROM billing)
UNION ALL
SELECT 'BILL_NEGATIVE_CHARGE', 'billing',
       'Negative charge amount with a positive payment and no matching original charge (sign entered wrongly)',
       (SELECT count(*) FROM billing WHERE charge_amount < 0),
       (SELECT count(*) FROM billing)
UNION ALL
SELECT 'BILL_PAID_EXCEEDS_CHARGE', 'billing',
       'Amount paid larger than the (positive) amount charged',
       (SELECT count(*) FROM billing WHERE charge_amount > 0 AND paid_amount > charge_amount),
       (SELECT count(*) FROM billing)
UNION ALL
SELECT 'BILL_STATUS_CONTRADICTS_AMOUNTS', 'billing',
       'Payment status contradicts the amounts (e.g. "paid" with nothing paid, "outstanding" with money received)',
       (SELECT count(*) FROM billing WHERE charge_amount > 0 AND (
               (payment_status = 'paid' AND paid_amount < charge_amount)
            OR (payment_status = 'outstanding' AND paid_amount > 0)
            OR (payment_status = 'partially_paid' AND (paid_amount = 0 OR paid_amount >= charge_amount)))),
       (SELECT count(*) FROM billing)
-- ---------------------------------------------------------------- reference data
UNION ALL
SELECT 'DEPT_SPECIALTY_ABSENT_AT_HOSPITAL', 'departments',
       'Hospital x specialty combinations with no department (e.g. no Oncology at one hospital): expected, not an error',
       (SELECT count(*) FROM (SELECT DISTINCT hospital_id FROM departments) h CROSS JOIN specialties s
         WHERE NOT EXISTS (SELECT 1 FROM departments d WHERE d.hospital_id = h.hospital_id AND d.department_name = s.specialty_name)),
       (SELECT count(*) FROM (SELECT DISTINCT hospital_id FROM departments) h CROSS JOIN specialties s)
