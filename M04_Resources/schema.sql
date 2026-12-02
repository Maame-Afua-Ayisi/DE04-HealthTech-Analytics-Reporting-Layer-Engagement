-- HealthTech Analytics — the clinical system's schema, as extracted from
-- production.
--
-- The clinical system's schema, reproduced as-is.

DROP SCHEMA IF EXISTS clinical CASCADE;
CREATE SCHEMA clinical;
SET search_path TO clinical, public;

CREATE TABLE specialties (
    specialty_id     integer PRIMARY KEY,
    specialty_name   text
);

CREATE TABLE departments (
    department_id    integer PRIMARY KEY,
    department_name  text,
    hospital_id      integer,
    hospital_name    text          -- hospital name repeated on every row
);

CREATE TABLE providers (
    provider_id      integer PRIMARY KEY,
    full_name        text,
    specialty_id     integer,      -- No foreign key.
    department_id    integer,      -- CURRENT department only. No history is kept.
    npi              text,
    active           boolean,
    hired_at         date
);

CREATE TABLE patients (
    patient_id       integer PRIMARY KEY,
    first_name       text,
    last_name        text,
    date_of_birth    date,
    sex              text,         -- Free text. Coded differently by different systems.
    city             text,
    region           text,
    registered_at    date
);

CREATE TABLE encounters (
    encounter_id           integer PRIMARY KEY,
    patient_id             integer,   -- No foreign key.
    provider_id            integer,   -- No foreign key.
    department_id          integer,   -- Added in a system upgrade partway through
                                      -- the extract window. Empty before that.
    visit_type             text,      -- outpatient | emergency | inpatient
    admission_date         date,
    discharge_date         date,      -- Empty where the encounter was never closed.
    admission_source       text,
    discharge_disposition  text,
    specialty_id           integer    -- Denormalised copy. Written by the front end.
);

CREATE TABLE diagnoses (
    diagnosis_id         integer PRIMARY KEY,
    encounter_id         integer,     -- No foreign key.
    icd10_code           text,        -- Entered by hand in more than one system.
    icd10_description    text,
    is_primary           boolean,
    diagnosed_at         date
);

CREATE TABLE procedures (
    procedure_id         integer PRIMARY KEY,
    encounter_id         integer,     -- No foreign key.
    cpt_code             text,
    cpt_description      text,
    performed_at         date,
    provider_id          integer
);

CREATE TABLE billing (
    billing_id           integer PRIMARY KEY,
    encounter_id         integer,     -- No foreign key.
    charge_amount        numeric(12,2),
    payer_type           text,
    billed_at            date,
    paid_amount          numeric(12,2),
    payment_status       text
);

-- No indexes beyond the primary keys. No foreign keys.
