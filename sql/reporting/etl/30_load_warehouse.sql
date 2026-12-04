-- LOAD: transform the validated snapshot into the star schema and marts.
-- Runs as ONE transaction (one sub-transaction of the refresh procedure):
-- either every table is replaced and reconciles, or nothing changes and the
-- previous night's numbers stay in place.
\set ON_ERROR_STOP on

CREATE FUNCTION etl.load_warehouse(p_run integer, p_fail_step text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql
SET work_mem = '128MB'                 -- session-level for the ETL job only; server stays at defaults
SET maintenance_work_mem = '256MB'
SET client_min_messages = warning
AS $$
DECLARE
    v_upgrade   date := etl.config_value('system_upgrade_date')::date;
    v_window    integer := etl.config_value('readmission_window_days')::integer;
    v_excluded  text[] := string_to_array(etl.config_value('readmission_excluded_dispositions'), ',');
    v_planned   text := etl.config_value('readmission_planned_disposition');
    v_horizon   date;
    v_as_of     date := current_date;
    v_prov      integer;
    v_failed    text;
    v_loaded    jsonb;
BEGIN
    SELECT max(admission_date) INTO v_horizon FROM stg.encounters;
    UPDATE etl.run_log SET data_horizon = v_horizon, upgrade_date = v_upgrade WHERE run_id = p_run;

    -- ============================================================ dimensions
    INSERT INTO dw.dim_specialty (specialty_id, specialty_name)
    SELECT specialty_id, btrim(specialty_name) FROM stg.specialties
    ON CONFLICT (specialty_id) DO UPDATE SET specialty_name = EXCLUDED.specialty_name
    WHERE dim_specialty.specialty_name IS DISTINCT FROM EXCLUDED.specialty_name;

    INSERT INTO dw.dim_department (department_id, department_name, hospital_id, hospital_name, specialty_key)
    SELECT d.department_id, btrim(d.department_name), d.hospital_id, btrim(d.hospital_name), coalesce(s.specialty_key, -1)
    FROM stg.departments d LEFT JOIN dw.dim_specialty s ON s.specialty_name = btrim(d.department_name)
    ON CONFLICT (department_id) DO UPDATE
    SET department_name = EXCLUDED.department_name, hospital_id = EXCLUDED.hospital_id,
        hospital_name = EXCLUDED.hospital_name, specialty_key = EXCLUDED.specialty_key
    WHERE (dim_department.department_name, dim_department.hospital_id, dim_department.hospital_name, dim_department.specialty_key)
          IS DISTINCT FROM (EXCLUDED.department_name, EXCLUDED.hospital_id, EXCLUDED.hospital_name, EXCLUDED.specialty_key);

    INSERT INTO dw.dim_diagnosis (icd10_code, icd10_description, icd10_chapter, source_spellings)
    SELECT code, mode() WITHIN GROUP (ORDER BY btrim(icd10_description)), left(code, 1),
           array_agg(DISTINCT btrim(icd10_code) ORDER BY btrim(icd10_code))
    FROM (SELECT etl.normalize_icd10(icd10_code) AS code, icd10_code, icd10_description FROM stg.diagnoses) d
    GROUP BY code
    ON CONFLICT (icd10_code) DO UPDATE
    SET icd10_description = EXCLUDED.icd10_description, source_spellings = EXCLUDED.source_spellings
    WHERE (dim_diagnosis.icd10_description, dim_diagnosis.source_spellings)
          IS DISTINCT FROM (EXCLUDED.icd10_description, EXCLUDED.source_spellings);

    INSERT INTO dw.dim_procedure (cpt_code, cpt_description)
    SELECT btrim(cpt_code), mode() WITHIN GROUP (ORDER BY btrim(cpt_description))
    FROM stg.procedures GROUP BY btrim(cpt_code)
    ON CONFLICT (cpt_code) DO UPDATE SET cpt_description = EXCLUDED.cpt_description
    WHERE dim_procedure.cpt_description IS DISTINCT FROM EXCLUDED.cpt_description;

    -- Patients (Type 1). Duplicate registrations share master_patient_id:
    -- same name ignoring case/spaces, same city, region and registration date,
    -- and the same date of birth or the same with day and month swapped.
    INSERT INTO dw.dim_patient (patient_id, master_patient_id, is_duplicate_record, sex, sex_source,
                                date_of_birth, date_of_birth_source, birth_year, dob_flag,
                                city, region, registered_at, updated_run_id)
    SELECT patient_id, master_patient_id, patient_id <> master_patient_id,
           etl.normalize_sex(sex), sex,
           CASE WHEN NOT implausible THEN date_of_birth END, date_of_birth,
           CASE WHEN NOT implausible THEN extract(year FROM date_of_birth)::smallint END,
           CASE WHEN implausible THEN 'implausible' WHEN date_of_birth > registered_at THEN 'after_registration' END,
           btrim(city), btrim(region), registered_at, p_run
    FROM (
        SELECT p.*,
               min(patient_id) OVER (PARTITION BY lower(btrim(first_name)), lower(btrim(last_name)), city, region,
                                     registered_at, least(date_of_birth, coalesce(dob_swapped, date_of_birth))) AS master_patient_id,
               (date_of_birth > v_horizon OR date_of_birth < v_horizon - interval '120 years') AS implausible
        FROM (SELECT s.*,
                     CASE WHEN extract(day FROM date_of_birth) <= 12
                          THEN make_date(extract(year FROM date_of_birth)::int, extract(day FROM date_of_birth)::int,
                                         extract(month FROM date_of_birth)::int) END AS dob_swapped
              FROM stg.patients s) p
    ) z
    ON CONFLICT (patient_id) DO UPDATE
    SET master_patient_id = EXCLUDED.master_patient_id, is_duplicate_record = EXCLUDED.is_duplicate_record,
        sex = EXCLUDED.sex, sex_source = EXCLUDED.sex_source, date_of_birth = EXCLUDED.date_of_birth,
        date_of_birth_source = EXCLUDED.date_of_birth_source, birth_year = EXCLUDED.birth_year,
        dob_flag = EXCLUDED.dob_flag, city = EXCLUDED.city, region = EXCLUDED.region,
        registered_at = EXCLUDED.registered_at, updated_run_id = EXCLUDED.updated_run_id
    WHERE (dim_patient.master_patient_id, dim_patient.sex, dim_patient.sex_source, dim_patient.date_of_birth_source,
           dim_patient.city, dim_patient.region, dim_patient.registered_at)
          IS DISTINCT FROM (EXCLUDED.master_patient_id, EXCLUDED.sex, EXCLUDED.sex_source, EXCLUDED.date_of_birth_source,
           EXCLUDED.city, EXCLUDED.region, EXCLUDED.registered_at);

    -- Providers (Type 2): reconstruct history on the first load, then track changes.
    IF NOT EXISTS (SELECT 1 FROM dw.dim_provider WHERE provider_id > 0) THEN
        v_prov := etl.bootstrap_provider_history(p_run, v_upgrade);
    END IF;
    v_prov := etl.merge_provider_history(p_run, v_as_of);

    -- ================================================================= facts
    PERFORM etl.suspend_constraints(ARRAY['dw.fact_encounter', 'dw.fact_billing', 'dw.bridge_encounter_diagnosis',
                                          'dw.bridge_encounter_procedure']::regclass[]);
    TRUNCATE dw.bridge_encounter_diagnosis, dw.bridge_encounter_procedure, dw.fact_billing, dw.fact_encounter;
    DELETE FROM etl.excluded_record;

    -- Exact duplicate encounters: keep the lowest id, map the others onto it.
    DROP TABLE IF EXISTS t_enc;
    CREATE TEMP TABLE t_enc ON COMMIT DROP AS
    SELECT e.*,
           first_value(e.encounter_id) OVER w AS kept_id
    FROM stg.encounters e
    WINDOW w AS (PARTITION BY e.patient_id, e.provider_id, e.department_id, e.visit_type, e.admission_date,
                 e.discharge_date, e.admission_source, e.discharge_disposition, e.specialty_id ORDER BY e.encounter_id);
    CREATE INDEX ON t_enc (encounter_id);
    ANALYZE t_enc;

    INSERT INTO etl.excluded_record (run_id, source_table, source_id, reason, kept_id)
    SELECT p_run, 'encounters', encounter_id, 'duplicate_record', kept_id
    FROM t_enc WHERE encounter_id <> kept_id;

    -- Diagnoses / procedures per encounter (mapped onto the kept encounter, codes normalised).
    DROP TABLE IF EXISTS t_dx;
    CREATE TEMP TABLE t_dx ON COMMIT DROP AS
    SELECT te.kept_id AS encounter_id, k.diagnosis_key, bool_or(d.is_primary) AS is_primary,
           min(d.diagnosed_at) AS first_diagnosed_at, count(*)::smallint AS source_rows
    FROM stg.diagnoses d
    JOIN t_enc te ON te.encounter_id = d.encounter_id
    JOIN dw.dim_diagnosis k ON k.icd10_code = etl.normalize_icd10(d.icd10_code)
    GROUP BY te.kept_id, k.diagnosis_key;

    DROP TABLE IF EXISTS t_px;
    CREATE TEMP TABLE t_px ON COMMIT DROP AS
    SELECT te.kept_id AS encounter_id, k.procedure_key, count(*)::smallint AS times_performed,
           min(p.performed_at) AS first_performed_at
    FROM stg.procedures p
    JOIN t_enc te ON te.encounter_id = p.encounter_id
    JOIN dw.dim_procedure k ON k.cpt_code = btrim(p.cpt_code)
    GROUP BY te.kept_id, k.procedure_key;

    INSERT INTO etl.excluded_record (run_id, source_table, source_id, reason)
    SELECT p_run, 'diagnoses', d.diagnosis_id, 'orphan_encounter' FROM stg.diagnoses d
    WHERE NOT EXISTS (SELECT 1 FROM t_enc te WHERE te.encounter_id = d.encounter_id)
    UNION ALL
    SELECT p_run, 'procedures', p.procedure_id, 'orphan_encounter' FROM stg.procedures p
    WHERE NOT EXISTS (SELECT 1 FROM t_enc te WHERE te.encounter_id = p.encounter_id);

    -- One row per distinct encounter, with every key resolved.
    DROP TABLE IF EXISTS t_fact;
    CREATE TEMP TABLE t_fact ON COMMIT DROP AS
    SELECT x.*,
           bool_or(x.discharge_disposition = 'expired') OVER (
               PARTITION BY x.master_patient_id ORDER BY x.admission_date, x.encounter_id
               ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS after_recorded_death,
           CASE WHEN x.visit_type <> 'inpatient'                THEN 'not_inpatient'
                WHEN x.discharge_date IS NULL                   THEN 'not_discharged'
                WHEN x.discharge_date < x.admission_date        THEN 'discharge_before_admission'
                WHEN x.discharge_disposition = ANY (v_excluded) THEN 'disposition_' || x.discharge_disposition
                WHEN x.discharge_date > v_horizon - v_window    THEN 'incomplete_followup_window'
           END AS index_exclusion_reason
    FROM (
        SELECT e.encounter_id,
               coalesce(p.patient_key, -1)                         AS patient_key,
               e.patient_id                                        AS source_patient_id,
               coalesce(p.master_patient_id, e.patient_id)         AS master_patient_id,
               coalesce(v.provider_key, vf.provider_key, -1)       AS provider_key,
               v.provider_key IS NULL AND vf.provider_key IS NOT NULL AS provider_version_fallback,
               e.provider_id                                       AS source_provider_id,
               coalesce(v.specialty_key, vf.specialty_key, rs.specialty_key, -1) AS specialty_key,
               CASE WHEN coalesce(v.provider_key, vf.provider_key) IS NOT NULL THEN 'provider'
                    WHEN rs.specialty_key IS NOT NULL THEN 'encounter_record' ELSE 'unknown' END AS specialty_source,
               coalesce(rs.specialty_key, -1)                      AS recorded_specialty_key,
               coalesce(dd.department_key, v.department_key, vf.department_key, -1) AS department_key,
               CASE WHEN dd.department_key IS NOT NULL THEN 'recorded'
                    WHEN coalesce(v.provider_key, vf.provider_key) IS NOT NULL THEN 'provider_history' ELSE 'unknown' END AS department_source,
               e.visit_type, e.admission_date,
               to_char(e.admission_date, 'YYYYMMDD')::int          AS admission_date_key,
               date_trunc('month', e.admission_date)::date         AS admission_month,
               e.discharge_date,
               to_char(e.discharge_date, 'YYYYMMDD')::int          AS discharge_date_key,
               date_trunc('month', e.discharge_date)::date         AS discharge_month,
               CASE WHEN e.discharge_date >= e.admission_date THEN e.discharge_date - e.admission_date END AS length_of_stay_days,
               e.admission_source, e.discharge_disposition,
               coalesce(dx.n, 0)::smallint                         AS diagnosis_count,
               coalesce(px.n, 0)::smallint                         AS procedure_count,
               coalesce(dx.n_primary, 0)                           AS n_primary_dx,
               coalesce(p.is_duplicate_record, false)              AS duplicate_patient_record,
               e.admission_date < p.date_of_birth_source           AS before_birth
        FROM t_enc e
        LEFT JOIN dw.dim_patient    p  ON p.patient_id = e.patient_id
        LEFT JOIN dw.dim_provider   v  ON v.provider_id = e.provider_id
                                      AND e.admission_date >= v.valid_from AND e.admission_date < v.valid_to
        -- fallback: an encounter dated before a provider's first version uses that first version (flagged)
        LEFT JOIN (SELECT DISTINCT ON (provider_id) provider_id, provider_key, specialty_key, department_key
                   FROM dw.dim_provider ORDER BY provider_id, valid_from) vf
               ON vf.provider_id = e.provider_id AND v.provider_key IS NULL
        LEFT JOIN dw.dim_specialty  rs ON rs.specialty_id = e.specialty_id
        LEFT JOIN dw.dim_department dd ON dd.department_id = e.department_id
        LEFT JOIN (SELECT encounter_id, count(*) AS n, count(*) FILTER (WHERE is_primary) AS n_primary
                   FROM t_dx GROUP BY encounter_id) dx ON dx.encounter_id = e.encounter_id
        LEFT JOIN (SELECT encounter_id, count(*) AS n FROM t_px GROUP BY encounter_id) px ON px.encounter_id = e.encounter_id
        WHERE e.encounter_id = e.kept_id
    ) x;
    CREATE INDEX ON t_fact (master_patient_id, admission_date) WHERE visit_type = 'inpatient';
    CREATE INDEX ON t_fact (source_patient_id, admission_date);
    ANALYZE t_fact;

    INSERT INTO dw.fact_encounter
    SELECT f.encounter_id, f.patient_key, f.source_patient_id, f.master_patient_id, f.provider_key,
           f.source_provider_id, f.specialty_key, f.specialty_source, f.recorded_specialty_key,
           f.department_key, f.department_source, f.visit_type, f.admission_date, f.admission_date_key,
           f.admission_month, f.discharge_date, f.discharge_date_key, f.discharge_month,
           f.length_of_stay_days, f.admission_source, f.discharge_disposition,
           f.diagnosis_count, f.procedure_count,
           f.index_exclusion_reason IS NULL                                     AS is_readmission_index,
           f.index_exclusion_reason,
           CASE WHEN f.index_exclusion_reason IS NULL
                THEN r.encounter_id IS NOT NULL AND f.discharge_disposition IS DISTINCT FROM v_planned END AS readmitted_30d,
           CASE WHEN f.index_exclusion_reason IS NULL THEN r.encounter_id IS NOT NULL END AS readmitted_30d_any,
           r.encounter_id,
           r.admission_date - f.discharge_date,
           CASE WHEN f.discharge_date IS NOT NULL THEN EXISTS (
                SELECT 1 FROM t_fact n
                WHERE n.source_patient_id = f.source_patient_id AND n.encounter_id <> f.encounter_id
                  AND n.admission_date BETWEEN f.discharge_date AND f.discharge_date + v_window) END,
           array_remove(ARRAY[
               CASE WHEN f.patient_key = -1                         THEN 'orphan_patient' END,
               CASE WHEN f.duplicate_patient_record                 THEN 'duplicate_patient_record' END,
               CASE WHEN f.provider_key = -1                        THEN 'orphan_provider' END,
               CASE WHEN f.provider_version_fallback                THEN 'provider_version_fallback' END,
               CASE WHEN f.recorded_specialty_key <> f.specialty_key THEN 'specialty_record_differs' END,
               CASE WHEN f.department_source = 'provider_history'   THEN 'department_inferred' END,
               CASE WHEN f.discharge_date < f.admission_date        THEN 'discharge_before_admission' END,
               CASE WHEN f.discharge_date IS NULL AND f.admission_date < v_horizon - 30 THEN 'open_stale' END,
               CASE WHEN f.after_recorded_death                     THEN 'after_recorded_death' END,
               CASE WHEN f.diagnosis_count = 0                      THEN 'no_diagnosis' END,
               CASE WHEN f.n_primary_dx > 1                         THEN 'multiple_primary_dx' END,
               CASE WHEN f.before_birth                             THEN 'before_birth' END
           ], NULL),
           p_run
    FROM t_fact f
    LEFT JOIN LATERAL (
        SELECT n.encounter_id, n.admission_date
        FROM t_fact n
        WHERE f.index_exclusion_reason IS NULL
          AND n.master_patient_id = f.master_patient_id
          AND n.visit_type = 'inpatient'
          AND n.encounter_id <> f.encounter_id
          AND n.admission_date >= f.discharge_date
          AND n.admission_date <= f.discharge_date + v_window
        ORDER BY n.admission_date, n.encounter_id
        LIMIT 1
    ) r ON true;

    IF p_fail_step = 'load' THEN
        RAISE EXCEPTION 'injected failure in load after fact_encounter was rebuilt (test of atomic refresh)';
    END IF;

    INSERT INTO dw.bridge_encounter_diagnosis SELECT * FROM t_dx;
    INSERT INTO dw.bridge_encounter_procedure SELECT encounter_id, procedure_key, times_performed, first_performed_at FROM t_px;

    -- Billing: drop exact duplicates and records whose encounter does not exist.
    DROP TABLE IF EXISTS t_bill;
    CREATE TEMP TABLE t_bill ON COMMIT DROP AS
    SELECT b.*, te.kept_id AS fact_encounter_id,
           first_value(b.billing_id) OVER (PARTITION BY b.encounter_id, b.charge_amount, b.payer_type, b.billed_at,
                                           b.paid_amount, b.payment_status ORDER BY b.billing_id) AS kept_billing_id
    FROM stg.billing b
    LEFT JOIN t_enc te ON te.encounter_id = b.encounter_id;

    INSERT INTO etl.excluded_record (run_id, source_table, source_id, reason, kept_id, amount)
    SELECT p_run, 'billing', billing_id,
           CASE WHEN fact_encounter_id IS NULL THEN 'orphan_encounter' ELSE 'duplicate_record' END,
           CASE WHEN fact_encounter_id IS NOT NULL THEN kept_billing_id END, charge_amount
    FROM t_bill
    WHERE fact_encounter_id IS NULL OR billing_id <> kept_billing_id;

    INSERT INTO dw.fact_billing
    SELECT b.billing_id, b.fact_encounter_id, f.patient_key, f.provider_key, f.specialty_key, f.department_key,
           f.visit_type, b.billed_at, to_char(b.billed_at, 'YYYYMMDD')::int, date_trunc('month', b.billed_at)::date,
           b.payer_type, abs(b.charge_amount), b.charge_amount, b.paid_amount, b.payment_status,
           CASE WHEN b.paid_amount <= 0 THEN 'unpaid'
                WHEN b.paid_amount < abs(b.charge_amount) THEN 'partially_paid'
                WHEN b.paid_amount = abs(b.charge_amount) THEN 'paid_in_full'
                ELSE 'overpaid' END,
           array_remove(ARRAY[
               CASE WHEN b.charge_amount < 0 THEN 'negative_charge_sign_corrected' END,
               CASE WHEN b.paid_amount > abs(b.charge_amount) THEN 'paid_exceeds_charge' END,
               CASE WHEN b.charge_amount > 0 AND (
                        (b.payment_status = 'paid' AND b.paid_amount < b.charge_amount)
                     OR (b.payment_status = 'outstanding' AND b.paid_amount > 0)
                     OR (b.payment_status = 'partially_paid' AND (b.paid_amount = 0 OR b.paid_amount >= b.charge_amount)))
                    THEN 'status_contradicts_amounts' END
           ], NULL),
           p_run
    FROM t_bill b
    JOIN dw.fact_encounter f ON f.encounter_id = b.fact_encounter_id
    WHERE b.billing_id = b.kept_billing_id;

    -- Foreign keys and indexes back on: every key is validated before commit.
    PERFORM etl.restore_constraints();

    -- ================================================================= marts
    TRUNCATE mart.specialty_month_volume, mart.dx_px_combination, mart.readmission_specialty_month,
             mart.revenue_specialty_month;

    INSERT INTO mart.specialty_month_volume
    SELECT f.admission_month, f.specialty_key, s.specialty_name, coalesce(f.visit_type, 'all'),
           count(*), count(DISTINCT f.master_patient_id)
    FROM dw.fact_encounter f JOIN dw.dim_specialty s USING (specialty_key)
    GROUP BY GROUPING SETS ((f.admission_month, f.specialty_key, s.specialty_name, f.visit_type),
                            (f.admission_month, f.specialty_key, s.specialty_name));

    INSERT INTO mart.dx_px_combination
    SELECT bd.diagnosis_key, bp.procedure_key, d.icd10_code, d.icd10_description, p.cpt_code, p.cpt_description,
           count(*), count(*) FILTER (WHERE bd.is_primary), count(DISTINCT f.master_patient_id)
    FROM dw.bridge_encounter_diagnosis bd
    JOIN dw.bridge_encounter_procedure bp USING (encounter_id)
    JOIN dw.fact_encounter f USING (encounter_id)
    JOIN dw.dim_diagnosis d ON d.diagnosis_key = bd.diagnosis_key
    JOIN dw.dim_procedure p ON p.procedure_key = bp.procedure_key
    GROUP BY bd.diagnosis_key, bp.procedure_key, d.icd10_code, d.icd10_description, p.cpt_code, p.cpt_description;

    INSERT INTO mart.readmission_specialty_month
    SELECT f.discharge_month, f.specialty_key, s.specialty_name,
           count(*) FILTER (WHERE f.is_readmission_index),
           count(*) FILTER (WHERE f.readmitted_30d),
           count(*) FILTER (WHERE f.readmitted_30d_any),
           count(*),
           count(*) FILTER (WHERE f.literal_readmit_30d)
    FROM dw.fact_encounter f JOIN dw.dim_specialty s USING (specialty_key)
    WHERE f.discharge_date IS NOT NULL
    GROUP BY f.discharge_month, f.specialty_key, s.specialty_name;

    INSERT INTO mart.revenue_specialty_month
    SELECT b.billed_month, b.specialty_key, s.specialty_name, count(*), sum(b.charge_amount), sum(b.paid_amount)
    FROM dw.fact_billing b JOIN dw.dim_specialty s USING (specialty_key)
    GROUP BY b.billed_month, b.specialty_key, s.specialty_name;

    -- ======================================================== reconciliation
    -- Every source row is either in the facts or in etl.excluded_record, and
    -- the marts add up to the facts. Any mismatch rolls the whole load back.
    INSERT INTO etl.reconciliation (run_id, check_name, expected, actual)
    SELECT p_run, 'encounters: source = loaded + excluded duplicates',
           (SELECT count(*) FROM stg.encounters),
           (SELECT count(*) FROM dw.fact_encounter)
         + (SELECT count(*) FROM etl.excluded_record WHERE source_table = 'encounters')
    UNION ALL
    SELECT p_run, 'billing rows: source = loaded + excluded',
           (SELECT count(*) FROM stg.billing),
           (SELECT count(*) FROM dw.fact_billing) + (SELECT count(*) FROM etl.excluded_record WHERE source_table = 'billing')
    UNION ALL
    SELECT p_run, 'billing amount: source = loaded + excluded (as recorded)',
           (SELECT coalesce(sum(charge_amount), 0) FROM stg.billing),
           (SELECT coalesce(sum(charge_amount_source), 0) FROM dw.fact_billing)
         + (SELECT coalesce(sum(amount), 0) FROM etl.excluded_record WHERE source_table = 'billing')
    UNION ALL
    SELECT p_run, 'diagnosis rows: source = bridged + excluded',
           (SELECT count(*) FROM stg.diagnoses),
           (SELECT coalesce(sum(source_rows), 0) FROM dw.bridge_encounter_diagnosis)
         + (SELECT count(*) FROM etl.excluded_record WHERE source_table = 'diagnoses')
    UNION ALL
    SELECT p_run, 'procedure rows: source = bridged + excluded',
           (SELECT count(*) FROM stg.procedures),
           (SELECT coalesce(sum(times_performed), 0) FROM dw.bridge_encounter_procedure)
         + (SELECT count(*) FROM etl.excluded_record WHERE source_table = 'procedures')
    UNION ALL
    SELECT p_run, 'Q1 mart: encounters by visit type = fact rows',
           (SELECT count(*) FROM dw.fact_encounter),
           (SELECT coalesce(sum(encounters), 0) FROM mart.specialty_month_volume WHERE visit_type <> 'all')
    UNION ALL
    SELECT p_run, 'Q1 mart: all-visit-type rows = fact rows',
           (SELECT count(*) FROM dw.fact_encounter),
           (SELECT coalesce(sum(encounters), 0) FROM mart.specialty_month_volume WHERE visit_type = 'all')
    UNION ALL
    SELECT p_run, 'Q3 mart: index discharges = fact index rows',
           (SELECT count(*) FROM dw.fact_encounter WHERE is_readmission_index),
           (SELECT coalesce(sum(index_discharges), 0) FROM mart.readmission_specialty_month)
    UNION ALL
    SELECT p_run, 'Q4 mart: gross charges = fact_billing',
           (SELECT coalesce(sum(charge_amount), 0) FROM dw.fact_billing),
           (SELECT coalesce(sum(gross_charges), 0) FROM mart.revenue_specialty_month)
    UNION ALL
    SELECT p_run, 'known providers resolved to a history version',
           (SELECT count(*) FROM t_fact f WHERE EXISTS (SELECT 1 FROM stg.providers p WHERE p.provider_id = f.source_provider_id)),
           (SELECT count(*) FROM t_fact WHERE provider_key <> -1);

    SELECT string_agg(check_name || ' (expected ' || expected || ', got ' || actual || ')', '; ')
      INTO v_failed
    FROM etl.reconciliation WHERE run_id = p_run AND NOT passed;
    IF v_failed IS NOT NULL THEN
        RAISE EXCEPTION 'reconciliation failed: %', v_failed;
    END IF;

    ANALYZE dw.fact_encounter, dw.fact_billing, dw.bridge_encounter_diagnosis, dw.bridge_encounter_procedure,
            dw.dim_patient, dw.dim_provider, mart.specialty_month_volume, mart.dx_px_combination,
            mart.readmission_specialty_month, mart.revenue_specialty_month;

    v_loaded := jsonb_build_object(
        'fact_encounter', (SELECT count(*) FROM dw.fact_encounter),
        'fact_billing', (SELECT count(*) FROM dw.fact_billing),
        'bridge_encounter_diagnosis', (SELECT count(*) FROM dw.bridge_encounter_diagnosis),
        'bridge_encounter_procedure', (SELECT count(*) FROM dw.bridge_encounter_procedure),
        'dim_patient', (SELECT count(*) FROM dw.dim_patient),
        'dim_provider_versions', (SELECT count(*) FROM dw.dim_provider),
        'excluded_records', (SELECT count(*) FROM etl.excluded_record));
    UPDATE etl.run_log SET rows_loaded = v_loaded WHERE run_id = p_run;
    RETURN v_loaded::text;
END $$;
