# Architecture and ERDs

All ERDs use **crow's foot notation**: `||` exactly one, `|o` zero or one, `|{` one or more, `o{` zero or more. Drawn in Lucidchart. Columns, primary keys (PK), alternate keys (AK) and foreign keys (FK) follow the built schema (`sql/reporting/ddl/02_reporting_schema.sql`; the source as described in `evidence/00_schema.txt`).

![Data flow](diagrams/architecture.png)

## 1. Source system (as delivered)

![Source ERD, crow's foot notation](diagrams/erd_source.png)

The FK markers and lines show how the tables link **in practice**. The source database declares no foreign keys at all, so none of these links is enforced, and orphans were measured on four of them (encounters → patients, providers, departments; bills → encounters): in the data, the parent side of those links is really "zero or one".

What the source structure means for reporting:

* **No foreign keys.** Nothing stops an encounter from pointing to a patient who does not exist, or a bill from pointing to an encounter that does not exist. Both happen (see [data-diagnosis.md](data-diagnosis.md), F-07 and F-10).
* **No indexes beyond primary keys.** Every report question is a full scan of one or more large tables. The baseline measurements show how many MB each question reads from the clinical database on every run.
* **History is overwritten.** `providers.department_id` holds only today's department. `encounters.department_id` only exists from the system upgrade on (2025-07-01).
* **Denormalised copies that drift.** `encounters.specialty_id` is written by the front end and disagrees with the treating provider's specialty on about 1% of encounters. `departments.hospital_name` repeats on every row.

## 2. Reporting layer (delivered design)

![Reporting ERD, crow's foot notation](diagrams/erd_reporting.png)

Every line is a foreign key the database enforces. Each fact row has exactly one parent in each dimension (`||`), thanks to the unknown members (key −1); the one exception is `discharge_date_key`, which is empty for an encounter with no discharge date.

The four summary tables and the dimensions they are keyed on:

![Summary tables ERD, crow's foot notation](diagrams/erd_marts.png)

The keys are not enforced as foreign keys (the tables are emptied and refilled inside each load); the refresh reconciles them against the star schema before it commits.

| Table | Grain (one row = …) | Type |
|---|---|---|
| `dw.fact_encounter` | one distinct clinical encounter (exact duplicate records removed) | transaction fact |
| `dw.fact_billing` | one distinct billing record (duplicates and orphans removed) | transaction fact |
| `dw.bridge_encounter_diagnosis` | one encounter × one distinct (normalised) ICD-10 code | bridge |
| `dw.bridge_encounter_procedure` | one encounter × one distinct CPT code | bridge |
| `dw.dim_provider` | one provider × one period with unchanged department and specialty | SCD Type 2 |
| `dw.dim_patient` | one source patient record. Duplicates share `master_patient_id` | Type 1 |
| `dw.dim_specialty`, `dw.dim_department`, `dw.dim_diagnosis`, `dw.dim_procedure`, `dw.dim_date` | one member each | Type 1 / static |
| `mart.specialty_month_volume` | month × specialty × visit type (+ an `all` row) | Q1 aggregate |
| `mart.dx_px_combination` | diagnosis code × procedure code | Q2 aggregate |
| `mart.readmission_specialty_month` | index-discharge month × specialty (additive numerators and denominators) | Q3 aggregate |
| `mart.revenue_specialty_month` | billing month × specialty | Q4 aggregate |

Every dimension has an **unknown member (key −1)**. An encounter whose patient or provider does not exist is still counted, with its problem recorded in `dq_flags`.

## 3. Where things run

| Component | Where | Notes |
|---|---|---|
| Clinical database | `clinical_x4`, `clinical_x12` (schema `clinical`) | Loaded with the delivered `schema.sql` + `load.sql`. Stands in for a production replica. |
| Reporting database | `reporting_x4`, `reporting_x12` | Same PostgreSQL server ("existing infrastructure"), separate database. |
| Link between them | `postgres_fdw` server `clinical_src` | Login `clinical_reader`: built-in `pg_read_all_data` role, `default_transaction_read_only = on`, 30-min statement timeout. Nothing is granted, created or indexed inside the clinical DB. |
| Refresh | `CALL etl.refresh()` in the reporting DB | Triggered by `scripts\healthtech.ps1 refresh` (Task Scheduler 02:00) or cron. |
| Health check | `etl.health_check()` / `scripts\healthtech.ps1 health` | 06:30, exit code 0/1/2. |
| Analysts / BI | login `reporting_analyst` | Read-only sessions. Can read `dw`, `mart` and the health views only, not `stg` (patient names) or the source. |

### Why a separate database and not a separate schema

A separate **schema** inside the clinical database would put every reporting object, index, lock, vacuum and query inside the database that bedside systems use. A separate **database** on the same server meets "no new products" and "existing infrastructure" while keeping a hard boundary: the reporting layer cannot create anything in the clinical database, and the only way in is a read-only login. When HealthTech is ready, the FDW `host` setting in `.env` points at a streaming replica, which removes even the nightly read from the primary. Nothing else changes. Details in [ADR-001](decisions/ADR-001-fact-grain-one-row-per-encounter.md).
