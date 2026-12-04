-- ============================================================================
-- 02_reporting_schema.sql - every table and view of the reporting database
--
-- Runs as the ETL owner, after 01_foundation.sql (which runs as superuser and
-- creates the extensions, the link to the clinical database and the schemas).
-- Sections, in dependency order:
--   1. ETL control tables (schema etl)
--   2. Staging snapshot (schema stg)
--   3. Star schema (schema dw)
--   4. Summary tables (schema mart)
--   5. Data-quality view over the staging snapshot
-- Variables: upgrade_date, readmission_window_days
-- ============================================================================
\set ON_ERROR_STOP on


-- ############################################################################
-- 1. ETL control tables (schema etl)
-- ############################################################################
-- ETL control tables: configuration, run log, step log, data-quality rules and
-- results, excluded (quarantined) source records, reconciliation results.
-- Variables: upgrade_date, readmission_window_days

CREATE TABLE etl.config (
    key         text PRIMARY KEY,
    value       text NOT NULL,
    description text NOT NULL
);
INSERT INTO etl.config VALUES
  ('system_upgrade_date', :'upgrade_date',
   'First day encounters.department_id was populated. Before it, department comes from reconstructed provider history. Verified against the data on every refresh (check ENC_DEPARTMENT_MISSING_AFTER_UPGRADE).'),
  ('readmission_window_days', :'readmission_window_days',
   'A readmission is an unplanned inpatient admission within this many days of an eligible inpatient discharge.'),
  ('readmission_excluded_dispositions', 'expired,transferred,against_advice',
   'Discharge dispositions that cannot start a readmission episode (death, transfer to another facility, left against medical advice).'),
  ('readmission_planned_disposition', 'planned_readmission',
   'Discharge disposition marking that the next admission was planned (e.g. chemotherapy cycle, staged surgery).'),
  ('min_encounter_ratio_vs_last_run', '0.80',
   'Refresh aborts before loading if the source has fewer than this share of the encounters seen in the last successful run.');

CREATE TABLE etl.run_log (
    run_id          integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    started_at      timestamptz NOT NULL DEFAULT clock_timestamp(),
    finished_at     timestamptz,
    status          text NOT NULL DEFAULT 'running'
                    CHECK (status IN ('running', 'succeeded', 'failed')),
    triggered_by    text NOT NULL,
    source_db       text,
    data_horizon    date,          -- newest admission date in the source
    upgrade_date    date,
    rows_extracted  jsonb,
    rows_loaded     jsonb,
    failed_step     text,
    error_message   text
);
COMMENT ON TABLE etl.run_log IS 'One row per refresh attempt, written and committed before any work starts so failures are always visible.';

CREATE TABLE etl.run_step (
    run_id      integer NOT NULL REFERENCES etl.run_log,
    step        text NOT NULL,
    started_at  timestamptz NOT NULL,
    finished_at timestamptz NOT NULL,
    seconds     numeric GENERATED ALWAYS AS (round(extract(epoch FROM finished_at - started_at)::numeric, 2)) STORED,
    detail      text,
    PRIMARY KEY (run_id, step)
);

CREATE TABLE etl.dq_rule (
    check_code   text PRIMARY KEY,
    severity     text NOT NULL CHECK (severity IN ('info', 'warn', 'error')),
    warn_pct     numeric,          -- above this share: WARN
    fail_pct     numeric,          -- above this share: FAIL (blocks the load if severity = error)
    handling     text NOT NULL     -- what the load does with affected rows
);

CREATE TABLE etl.dq_result (
    run_id       integer NOT NULL REFERENCES etl.run_log,
    check_code   text NOT NULL,
    entity       text NOT NULL,
    affected     bigint NOT NULL,
    base         bigint NOT NULL,
    pct          numeric NOT NULL,
    severity     text NOT NULL,
    status       text NOT NULL CHECK (status IN ('pass', 'warn', 'fail', 'info')),
    description  text NOT NULL,
    PRIMARY KEY (run_id, check_code)
);

CREATE TABLE etl.excluded_record (
    run_id        integer NOT NULL REFERENCES etl.run_log,
    source_table  text NOT NULL,
    source_id     bigint NOT NULL,
    reason        text NOT NULL,
    kept_id       bigint,            -- for duplicates: the record that was kept
    amount        numeric(14,2),     -- for billing: money that is not in the revenue figures
    PRIMARY KEY (run_id, source_table, source_id)
);
COMMENT ON TABLE etl.excluded_record IS 'Source rows deliberately left out of the facts, with the reason. Nothing is dropped silently. Holds the latest successful run only.';

CREATE TABLE etl.reconciliation (
    run_id     integer NOT NULL REFERENCES etl.run_log,
    check_name text NOT NULL,
    expected   numeric NOT NULL,
    actual     numeric NOT NULL,
    passed     boolean GENERATED ALWAYS AS (expected = actual) STORED,
    PRIMARY KEY (run_id, check_name)
);

-- Data-quality rules. Thresholds are set a few times above the rates found in
-- the diagnosis, so a sudden jump in a known problem stops the load (error) or
-- raises a warning (warn) instead of silently changing leadership numbers.
INSERT INTO etl.dq_rule (check_code, severity, warn_pct, fail_pct, handling) VALUES
 ('PAT_DUPLICATE_RECORD',               'warn',  2,    10,   'Linked to the surviving record (master_patient_id) for distinct-patient counts and readmissions'),
 ('PAT_SAME_NAME_DOB_NOT_DUPLICATE',    'info',  NULL, NULL, 'Kept as different people'),
 ('PAT_SEX_NONSTANDARD',                'info',  NULL, NULL, 'Mapped to F / M / U (1 = male, 2 = female per ISO/IEC 5218); source value kept'),
 ('PAT_SEX_UNKNOWN',                    'warn',  25,   50,   'Kept as U'),
 ('PAT_DOB_IMPLAUSIBLE',                'warn',  1,    5,    'Date of birth set to unknown in dim_patient; source value kept'),
 ('PAT_DOB_AFTER_REGISTRATION',         'warn',  6,    20,   'Flagged only'),
 ('PAT_NAME_FORMAT',                    'info',  NULL, NULL, 'Names are not loaded into the reporting layer'),
 ('PAT_CITY_REGION_MISMATCH',           'info',  NULL, NULL, 'Both kept as recorded; geography not used for reporting until fixed at source'),
 ('PROV_SAME_NAME_DIFFERENT_NPI',       'info',  NULL, NULL, 'Kept as different people (NPI is the identifier)'),
 ('PROV_INACTIVE_STILL_SEEING_PATIENTS','warn',  10,   NULL, 'Flagged only'),
 ('PROV_DEPARTMENT_CHANGED',            'info',  NULL, NULL, 'Becomes provider department history (dim_provider versions)'),
 ('ENC_DUPLICATE_RECORD',               'error', 1,    5,    'Excluded; recorded in etl.excluded_record with the id kept'),
 ('ENC_ORPHAN_PATIENT',                 'error', 0.5,  5,    'Loaded with the unknown patient; counted by their source patient id'),
 ('ENC_ORPHAN_PROVIDER',                'error', 1,    5,    'Loaded with the unknown provider; specialty taken from the encounter record'),
 ('ENC_DEPARTMENT_MISSING_BEFORE_UPGRADE','info',NULL, NULL, 'Department taken from reconstructed provider history (flag department_inferred)'),
 ('ENC_DEPARTMENT_MISSING_AFTER_UPGRADE','error',1,    5,    'Department taken from provider history; a rise means the source stopped recording it'),
 ('ENC_DEPARTMENT_NOT_PROVIDER_CURRENT','info',  NULL, NULL, 'Evidence used to reconstruct provider department history'),
 ('ENC_SPECIALTY_DISAGREES_WITH_PROVIDER','warn',3,    10,   'Specialty attributed from the treating provider; recorded value kept'),
 ('ENC_DISCHARGE_BEFORE_ADMISSION',     'warn',  0.5,  5,    'Kept for volumes; no length of stay; cannot start a readmission episode'),
 ('ENC_OPEN_STALE',                     'warn',  1,    5,    'Kept for volumes; cannot start a readmission episode'),
 ('ENC_OPEN_RECENT',                    'info',  NULL, NULL, 'Expected (patients still in hospital)'),
 ('ENC_AFTER_PATIENT_EXPIRED',          'warn',  10,   25,   'Flagged; expired discharges still excluded from readmission index'),
 ('ENC_BEFORE_BIRTH',                   'warn',  0.5,  5,    'Flagged only'),
 ('ENC_OUTPATIENT_FOLLOWUP_AFTER_DISCHARGE','info',NULL,NULL,'Not counted as readmissions (only inpatient admissions are)'),
 ('ENC_NO_DIAGNOSIS',                   'warn',  5,    15,   'Kept; absent from diagnosis-procedure combinations'),
 ('ENC_NO_BILLING',                     'warn',  5,    15,   'Kept; no revenue'),
 ('DX_CODE_WITHOUT_DOT',                'info',  NULL, NULL, 'Normalised to the dotted ICD-10 form'),
 ('DX_DUPLICATE_IN_ENCOUNTER',          'warn',  2,    10,   'Collapsed to one row per encounter and diagnosis'),
 ('DX_MULTIPLE_PRIMARY',                'warn',  3,    10,   'All kept as primary (flag multiple_primary_dx)'),
 ('DX_NO_PRIMARY',                      'warn',  1,    10,   'Kept'),
 ('DX_DATED_AFTER_DISCHARGE',           'warn',  1,    5,    'Flagged only'),
 ('PX_DATED_AFTER_DISCHARGE',           'warn',  1,    5,    'Flagged only'),
 ('PX_BY_OTHER_PROVIDER',               'info',  NULL, NULL, 'Normal'),
 ('BILL_DUPLICATE_RECORD',              'error', 1,    5,    'Excluded; amount recorded in etl.excluded_record'),
 ('BILL_ORPHAN_ENCOUNTER',              'error', 1,    5,    'Excluded from specialty revenue; amount recorded in etl.excluded_record'),
 ('BILL_NEGATIVE_CHARGE',               'warn',  0.5,  5,    'Sign corrected (absolute value), flag negative_charge_sign_corrected; source value kept'),
 ('BILL_PAID_EXCEEDS_CHARGE',           'warn',  1,    5,    'Flagged; payment status derived from amounts'),
 ('BILL_STATUS_CONTRADICTS_AMOUNTS',    'info',  NULL, NULL, 'Source status kept but not used; status derived from amounts'),
 ('DEPT_SPECIALTY_ABSENT_AT_HOSPITAL',  'info',  NULL, NULL, 'Expected');


-- ############################################################################
-- 2. Staging snapshot (schema stg)
-- ############################################################################
-- Staging: a same-shaped snapshot of each clinical table, refreshed at the
-- start of every run. UNLOGGED because it is rebuilt from the source each time
-- (faster, no WAL); if the server crashes it is simply re-extracted.

CREATE UNLOGGED TABLE stg.specialties (LIKE src.specialties);
CREATE UNLOGGED TABLE stg.departments (LIKE src.departments);
CREATE UNLOGGED TABLE stg.providers   (LIKE src.providers);
CREATE UNLOGGED TABLE stg.patients    (LIKE src.patients);
CREATE UNLOGGED TABLE stg.encounters  (LIKE src.encounters);
CREATE UNLOGGED TABLE stg.diagnoses   (LIKE src.diagnoses);
CREATE UNLOGGED TABLE stg.procedures  (LIKE src.procedures);
CREATE UNLOGGED TABLE stg.billing     (LIKE src.billing);

-- Indexes that make validation and transformation fast. The clinical source
-- has none of these, and we may not add them there.
CREATE INDEX ON stg.encounters (encounter_id);
CREATE INDEX ON stg.encounters (patient_id, admission_date);
CREATE INDEX ON stg.encounters (provider_id, admission_date);
CREATE INDEX ON stg.diagnoses  (encounter_id);
CREATE INDEX ON stg.procedures (encounter_id);
CREATE INDEX ON stg.billing    (encounter_id);
CREATE INDEX ON stg.patients   (patient_id);
CREATE INDEX ON stg.providers  (provider_id);


-- ############################################################################
-- 3. Star schema (schema dw)
-- ############################################################################
-- Dimensional model (star schema). Grain of every table is stated in its COMMENT.
-- Unknown members use key -1 so facts never lose rows because of bad references.

-- ------------------------------------------------------------------ dim_date
CREATE TABLE dw.dim_date (
    date_key     integer PRIMARY KEY,            -- yyyymmdd
    full_date    date NOT NULL UNIQUE,
    year         smallint NOT NULL,
    quarter      smallint NOT NULL,
    month        smallint NOT NULL,
    month_name   text NOT NULL,
    month_start  date NOT NULL,
    iso_week     smallint NOT NULL,
    day_of_week  smallint NOT NULL,             -- 1 = Monday
    is_weekend   boolean NOT NULL
);
COMMENT ON TABLE dw.dim_date IS 'Grain: one row per calendar day, 2010-01-01 to 2035-12-31.';
INSERT INTO dw.dim_date
SELECT to_char(d, 'YYYYMMDD')::int, d, extract(year FROM d), extract(quarter FROM d),
       extract(month FROM d), to_char(d, 'FMMonth'), date_trunc('month', d)::date,
       extract(week FROM d), extract(isodow FROM d), extract(isodow FROM d) IN (6, 7)
FROM generate_series(DATE '2010-01-01', DATE '2035-12-31', interval '1 day') AS g(d);

-- ------------------------------------------------------------- dim_specialty
CREATE TABLE dw.dim_specialty (
    specialty_key  smallint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    specialty_id   integer UNIQUE,               -- source key
    specialty_name text NOT NULL
);
COMMENT ON TABLE dw.dim_specialty IS 'Grain: one row per clinical specialty (Type 1). Key -1 = unknown.';
INSERT INTO dw.dim_specialty (specialty_key, specialty_id, specialty_name) VALUES (-1, NULL, 'Unknown');

-- ------------------------------------------------------------ dim_department
CREATE TABLE dw.dim_department (
    department_key  integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    department_id   integer UNIQUE,
    department_name text NOT NULL,
    hospital_id     integer,
    hospital_name   text NOT NULL,
    specialty_key   smallint NOT NULL REFERENCES dw.dim_specialty
);
COMMENT ON TABLE dw.dim_department IS 'Grain: one row per department of one hospital (Type 1). Hospital folded in (only three). Key -1 = unknown.';
INSERT INTO dw.dim_department (department_key, department_id, department_name, hospital_id, hospital_name, specialty_key)
VALUES (-1, NULL, 'Unknown', NULL, 'Unknown', -1);

-- -------------------------------------------------------------- dim_provider
-- Slowly changing dimension, Type 2: a new version (new provider_key) every
-- time a provider's department or specialty changes. Facts point to the
-- version valid on the day of the encounter, so reports about the past show
-- where the provider was AT THE TIME.
CREATE TABLE dw.dim_provider (
    provider_key    integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    provider_id     integer NOT NULL,             -- source key (repeats across versions)
    full_name       text NOT NULL,
    npi             text,
    specialty_key   smallint NOT NULL REFERENCES dw.dim_specialty,
    department_key  integer NOT NULL REFERENCES dw.dim_department,
    active          boolean,
    hired_at        date,
    valid_from      date NOT NULL,
    valid_to        date NOT NULL DEFAULT DATE '9999-12-31',   -- exclusive
    is_current      boolean NOT NULL,
    history_source  text NOT NULL CHECK (history_source IN (
                        'observed_in_encounters',    -- department seen on the encounters themselves
                        'carried_back_assumption',   -- before the upgrade: assumed unchanged, no evidence
                        'master_snapshot',           -- detected by comparing nightly snapshots (from go-live on)
                        'master_snapshot_only',      -- no encounter evidence at all
                        'unknown_member')),
    confidence      text NOT NULL CHECK (confidence IN ('high', 'medium', 'low')),
    evidence_note   text,
    created_run_id  integer,
    CHECK (valid_from < valid_to),
    -- The database itself refuses two versions of one provider that overlap in time.
    CONSTRAINT dim_provider_no_overlap EXCLUDE USING gist (
        provider_id WITH =, daterange(valid_from, valid_to) WITH &&)
);
CREATE UNIQUE INDEX dim_provider_one_current ON dw.dim_provider (provider_id) WHERE is_current;
CREATE INDEX dim_provider_lookup ON dw.dim_provider (provider_id, valid_from, valid_to);
COMMENT ON TABLE dw.dim_provider IS 'Grain: one row per provider per period with an unchanged department and specialty (SCD Type 2). provider_key -1 = unknown provider.';
INSERT INTO dw.dim_provider (provider_key, provider_id, full_name, specialty_key, department_key,
                             valid_from, is_current, history_source, confidence)
VALUES (-1, -1, 'Unknown provider', -1, -1, DATE '1900-01-01', true, 'unknown_member', 'low');

-- --------------------------------------------------------------- dim_patient
-- No names, no street-level data: the reporting layer does not need them, so
-- it does not hold them (names stay in stg, readable by the ETL role only).
CREATE TABLE dw.dim_patient (
    patient_key          integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    patient_id           integer NOT NULL UNIQUE,     -- source key
    master_patient_id    integer NOT NULL,            -- surviving id when the same person was registered twice
    is_duplicate_record  boolean NOT NULL,
    sex                  char(1) NOT NULL CHECK (sex IN ('F', 'M', 'U')),
    sex_source           text,                        -- value as recorded
    date_of_birth        date,                        -- NULL when implausible
    date_of_birth_source date,
    birth_year           smallint,
    dob_flag             text CHECK (dob_flag IN ('implausible', 'after_registration')),
    city                 text,
    region               text,
    registered_at        date,
    updated_run_id       integer
);
CREATE INDEX ON dw.dim_patient (master_patient_id);
COMMENT ON TABLE dw.dim_patient IS 'Grain: one row per source patient record (Type 1). Duplicate registrations keep their own row but share master_patient_id. patient_key -1 = unknown.';
INSERT INTO dw.dim_patient (patient_key, patient_id, master_patient_id, is_duplicate_record, sex)
VALUES (-1, -1, -1, false, 'U');

-- ------------------------------------------------------ dim_diagnosis / procedure
CREATE TABLE dw.dim_diagnosis (
    diagnosis_key     integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    icd10_code        text NOT NULL UNIQUE,          -- normalised: upper case, dotted
    icd10_description text NOT NULL,
    icd10_chapter     char(1) NOT NULL,
    source_spellings  text[] NOT NULL                -- e.g. {I63.9,I639}
);
COMMENT ON TABLE dw.dim_diagnosis IS 'Grain: one row per ICD-10 code after normalisation (I639 and I63.9 are one row).';

CREATE TABLE dw.dim_procedure (
    procedure_key   integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    cpt_code        text NOT NULL UNIQUE,
    cpt_description text NOT NULL
);
COMMENT ON TABLE dw.dim_procedure IS 'Grain: one row per CPT procedure code.';

-- ------------------------------------------------------------ fact_encounter
CREATE TABLE dw.fact_encounter (
    encounter_id            integer PRIMARY KEY,               -- degenerate dimension (source id)
    patient_key             integer NOT NULL REFERENCES dw.dim_patient,
    source_patient_id       integer NOT NULL,
    master_patient_id       integer NOT NULL,                  -- use for distinct patients / readmissions
    provider_key            integer NOT NULL REFERENCES dw.dim_provider,   -- version valid on admission day
    source_provider_id      integer NOT NULL,
    specialty_key           smallint NOT NULL REFERENCES dw.dim_specialty,  -- attributed specialty
    specialty_source        text NOT NULL CHECK (specialty_source IN ('provider', 'encounter_record', 'unknown')),
    recorded_specialty_key  smallint NOT NULL REFERENCES dw.dim_specialty,  -- front-end copy, as recorded
    department_key          integer NOT NULL REFERENCES dw.dim_department,
    department_source       text NOT NULL CHECK (department_source IN ('recorded', 'provider_history', 'unknown')),
    visit_type              text NOT NULL CHECK (visit_type IN ('outpatient', 'inpatient', 'emergency')),
    admission_date          date NOT NULL,
    admission_date_key      integer NOT NULL REFERENCES dw.dim_date,
    admission_month         date NOT NULL,
    discharge_date          date,
    discharge_date_key      integer REFERENCES dw.dim_date,
    discharge_month         date,
    length_of_stay_days     integer,                           -- NULL when open or discharge < admission
    admission_source        text,
    discharge_disposition   text,
    diagnosis_count         smallint NOT NULL,
    procedure_count         smallint NOT NULL,
    -- readmission measures (definition: docs/data-diagnosis.md, F-01)
    is_readmission_index    boolean NOT NULL,
    index_exclusion_reason  text,
    readmitted_30d          boolean,                           -- unplanned inpatient readmission (index rows only)
    readmitted_30d_any      boolean,                           -- including planned ones
    readmission_encounter_id integer,
    days_to_readmission     integer,
    literal_readmit_30d     boolean,                           -- brief's literal definition (any discharge, any encounter)
    dq_flags                text[] NOT NULL DEFAULT '{}',
    run_id                  integer NOT NULL
);
COMMENT ON TABLE dw.fact_encounter IS 'Grain: one row per distinct clinical encounter (one patient, one visit, one admission-to-discharge episode). Exact duplicate encounter records are excluded (see etl.excluded_record).';
CREATE INDEX fact_encounter_month_spec ON dw.fact_encounter (admission_month, specialty_key, visit_type) INCLUDE (master_patient_id);
CREATE INDEX fact_encounter_patient ON dw.fact_encounter (master_patient_id, admission_date);
CREATE INDEX fact_encounter_index ON dw.fact_encounter (specialty_key, discharge_month) WHERE is_readmission_index;
CREATE INDEX fact_encounter_provider ON dw.fact_encounter (provider_key);
CREATE INDEX fact_encounter_department ON dw.fact_encounter (department_key, admission_month);

-- --------------------------------------------------- diagnosis / procedure bridges
CREATE TABLE dw.bridge_encounter_diagnosis (
    encounter_id       integer NOT NULL REFERENCES dw.fact_encounter,
    diagnosis_key      integer NOT NULL REFERENCES dw.dim_diagnosis,
    is_primary         boolean NOT NULL,
    first_diagnosed_at date,
    source_rows        smallint NOT NULL,     -- >1 when the same code was entered twice
    PRIMARY KEY (encounter_id, diagnosis_key)
);
CREATE INDEX ON dw.bridge_encounter_diagnosis (diagnosis_key);
COMMENT ON TABLE dw.bridge_encounter_diagnosis IS 'Grain: one row per encounter per distinct diagnosis code.';

CREATE TABLE dw.bridge_encounter_procedure (
    encounter_id       integer NOT NULL REFERENCES dw.fact_encounter,
    procedure_key      integer NOT NULL REFERENCES dw.dim_procedure,
    times_performed    smallint NOT NULL,
    first_performed_at date,
    PRIMARY KEY (encounter_id, procedure_key)
);
CREATE INDEX ON dw.bridge_encounter_procedure (procedure_key);
COMMENT ON TABLE dw.bridge_encounter_procedure IS 'Grain: one row per encounter per distinct procedure code.';

-- -------------------------------------------------------------- fact_billing
CREATE TABLE dw.fact_billing (
    billing_id             integer PRIMARY KEY,
    encounter_id           integer NOT NULL REFERENCES dw.fact_encounter,
    patient_key            integer NOT NULL REFERENCES dw.dim_patient,
    provider_key           integer NOT NULL REFERENCES dw.dim_provider,
    specialty_key          smallint NOT NULL REFERENCES dw.dim_specialty,
    department_key         integer NOT NULL REFERENCES dw.dim_department,
    visit_type             text NOT NULL,
    billed_date            date NOT NULL,
    billed_date_key        integer NOT NULL REFERENCES dw.dim_date,
    billed_month           date NOT NULL,
    payer_type             text,
    charge_amount          numeric(12,2) NOT NULL,       -- corrected (sign) amount used for revenue
    charge_amount_source   numeric(12,2) NOT NULL,       -- as recorded
    paid_amount            numeric(12,2) NOT NULL,
    payment_status_source  text,
    payment_status_derived text NOT NULL CHECK (payment_status_derived IN ('unpaid', 'partially_paid', 'paid_in_full', 'overpaid')),
    dq_flags               text[] NOT NULL DEFAULT '{}',
    run_id                 integer NOT NULL
);
COMMENT ON TABLE dw.fact_billing IS 'Grain: one row per distinct billing record (one charge raised against one encounter). Duplicate and orphan billing records are excluded (see etl.excluded_record).';
CREATE INDEX fact_billing_month_spec ON dw.fact_billing (billed_month, specialty_key) INCLUDE (charge_amount, paid_amount);
CREATE INDEX fact_billing_encounter ON dw.fact_billing (encounter_id);


-- ############################################################################
-- 4. Summary tables (schema mart)
-- ############################################################################
-- Pre-computed marts: the four leadership questions, answered at the end of
-- every refresh so a meeting only ever reads a few hundred small rows.
-- Each table stores ADDITIVE numbers only (counts and sums), except distinct
-- patients, which is stored at exactly the grain it is reported at.

CREATE TABLE mart.specialty_month_volume (
    month              date NOT NULL,
    specialty_key      smallint NOT NULL,
    specialty_name     text NOT NULL,
    visit_type         text NOT NULL,          -- outpatient | inpatient | emergency | all
    encounters         integer NOT NULL,
    distinct_patients  integer NOT NULL,       -- not additive across rows: use the 'all' row for totals
    PRIMARY KEY (month, specialty_key, visit_type)
);
COMMENT ON TABLE mart.specialty_month_volume IS 'Q1. Grain: month x specialty x visit type, plus an ''all'' visit type row with the de-duplicated patient count.';

CREATE TABLE mart.dx_px_combination (
    diagnosis_key          integer NOT NULL,
    procedure_key          integer NOT NULL,
    icd10_code             text NOT NULL,
    diagnosis_description  text NOT NULL,
    cpt_code               text NOT NULL,
    procedure_description  text NOT NULL,
    encounters             integer NOT NULL,    -- encounters with both the diagnosis and the procedure
    encounters_primary_dx  integer NOT NULL,    -- ... where the diagnosis was the primary one
    distinct_patients      integer NOT NULL,
    PRIMARY KEY (diagnosis_key, procedure_key)
);
CREATE INDEX ON mart.dx_px_combination (encounters DESC);
COMMENT ON TABLE mart.dx_px_combination IS 'Q2. Grain: diagnosis code x procedure code, network-wide, whole history.';

CREATE TABLE mart.readmission_specialty_month (
    discharge_month         date NOT NULL,
    specialty_key           smallint NOT NULL,
    specialty_name          text NOT NULL,
    index_discharges        integer NOT NULL,   -- eligible inpatient discharges (denominator)
    readmissions_unplanned  integer NOT NULL,   -- numerator (recommended definition)
    readmissions_any        integer NOT NULL,   -- including planned readmissions
    literal_discharges      integer NOT NULL,   -- every closed encounter (brief''s literal wording)
    literal_readmissions    integer NOT NULL,   -- followed by any encounter within 30 days
    PRIMARY KEY (discharge_month, specialty_key)
);
COMMENT ON TABLE mart.readmission_specialty_month IS 'Q3. Grain: month of the index discharge x specialty of the index encounter. Numerators and denominators are additive, so any period can be summed and divided.';

CREATE TABLE mart.revenue_specialty_month (
    billed_month     date NOT NULL,
    specialty_key    smallint NOT NULL,
    specialty_name   text NOT NULL,
    billing_records  integer NOT NULL,
    gross_charges    numeric(14,2) NOT NULL,
    collected        numeric(14,2) NOT NULL,
    PRIMARY KEY (billed_month, specialty_key)
);
COMMENT ON TABLE mart.revenue_specialty_month IS 'Q4. Grain: billing month x specialty (of the encounter billed).';

-- Friendly views: what an analyst or a dashboard reads.
CREATE VIEW mart.v_q3_readmission_by_specialty AS
SELECT specialty_name,
       sum(index_discharges)                                                       AS index_discharges,
       sum(readmissions_unplanned)                                                 AS unplanned_readmissions,
       round(100.0 * sum(readmissions_unplanned) / nullif(sum(index_discharges), 0), 2) AS readmission_rate_pct,
       round(100.0 * sum(readmissions_any) / nullif(sum(index_discharges), 0), 2)       AS rate_incl_planned_pct,
       round(100.0 * sum(literal_readmissions) / nullif(sum(literal_discharges), 0), 2) AS literal_definition_rate_pct
FROM mart.readmission_specialty_month
GROUP BY specialty_name;
COMMENT ON VIEW mart.v_q3_readmission_by_specialty IS 'Q3 over the whole history. For a period, filter mart.readmission_specialty_month by discharge_month first.';


-- ############################################################################
-- 5. Data-quality view over the staging snapshot
-- ############################################################################
-- The same data-quality checks the diagnosis ran against the clinical schema,
-- now applied to the staging snapshot on every refresh.
-- The SELECT is read from sql/diagnosis/02_integrity_checks.sql (single source of truth).
\set dq_sql `cat /workspace/sql/diagnosis/02_integrity_checks.sql`

SET search_path = stg, public;
CREATE VIEW etl.v_dq_checks AS
:dq_sql
;
RESET search_path;
COMMENT ON VIEW etl.v_dq_checks IS 'Data-quality checks over the staging snapshot. Definition shared with sql/diagnosis/02_integrity_checks_report.sql.';
