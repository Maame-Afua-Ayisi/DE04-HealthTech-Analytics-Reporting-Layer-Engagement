# HealthTech Analytics: Reporting Layer

A separate PostgreSQL reporting layer that answers Dr. Efua Mensah's four leadership questions in milliseconds. Measured at 1.66 M encounters: under 10 ms cold and about 1 ms warm, against 1.0–7.8 s on the clinical schema. It never writes to the clinical database, refreshes every night, and runs a health check every morning.

| You want... | Go to |
|---|---|
| The one-page memo for Dr. Mensah | [docs/client_memo.md](docs/client_memo.md) |
| Data findings: reconciliation, findings ranked by risk (F-01 … F-18), readmission definition, what looked wrong but is not | [docs/data-diagnosis.md](docs/data-diagnosis.md) |
| Every timing, before and after, at every scale, plus bedside contention and refresh duration | [docs/measurement-report.md](docs/measurement-report.md) (generated) |
| The design: ERDs (crow's foot notation), grain, architecture | [docs/reporting-layer-design.md](docs/reporting-layer-design.md) and [docs/diagrams/](docs/diagrams/) |
| Provider department history: how much can be recovered | [ADR-003](docs/decisions/ADR-003-provider-history-scd2.md) |
| Decision records (ADR-001 to ADR-004) | [docs/decisions/](docs/decisions/) |
| The NoSQL evaluation | [docs/nosql-memo.md](docs/nosql-memo.md) |
| Operating it: schedule, failures, what to do | [docs/refresh-runbook.md](docs/refresh-runbook.md) |
| The improvement beyond the brief (refresh health monitor) | [docs/improvement.md](docs/improvement.md) |
| How the work was done, problems hit, open points | [docs/working-notes.md](docs/working-notes.md) |
| Raw outputs every document quotes | [evidence/](evidence/) |

---

## Quick start (Windows, PowerShell + Docker Desktop)

Prerequisites: **Docker Desktop** (running) and **Python 3.9+** (from python.org; tick "Add python.exe to PATH"). No local PostgreSQL is needed, because every database command runs inside the container.

```powershell
cd <project folder>                   # the folder that contains this README
.\scripts\healthtech.ps1 all
```

`healthtech.ps1` checks that Docker and Python are available, then hands the command to `scripts/healthtech.py`, where all the logic lives. `all` runs every step at the default scale (4×) and at three times it (12×). The reference run took about 25 minutes on a 2-CPU / 2 GB Docker allocation, most of it timing runs. It:

1. creates `.env` from `.env.example` with random passwords (first run only),
2. starts PostgreSQL 16 (`docker-compose.yml`) and creates three roles,
3. **diagnosis:** generates the scaled extract with `scale_up.py`, loads it with the delivered `M04_Resources/schema.sql` and `load.sql` (unchanged), fingerprints and describes the clinical schema, runs the integrity checks, answers the four questions as-is and times them,
4. **reporting layer:** builds the reporting database, runs the first refresh, answers the four questions again and times them with the same method,
5. **tests:** integrity, business rules, idempotency, atomic failure, read-only logins, untouched source, plus a cross-scale check,
6. writes `docs/measurement-report.md`.

If PowerShell blocks scripts ("running scripts is disabled on this system", common on managed work PCs), skip the wrapper and call Python directly, which needs no policy change:

```powershell
python scripts\healthtech.py all      # or: py -3 scripts\healthtech.py all
```

Every command in this README works the same way with `python scripts\healthtech.py` in place of `.\scripts\healthtech.ps1`.

macOS / Linux: `python3 scripts/healthtech.py all` (the same command works on any platform).

### Step by step

```powershell
.\scripts\healthtech.ps1 up                                    # start PostgreSQL, create the roles
.\scripts\healthtech.ps1 diagnose    --factor 4                   # load the clinical DB, as-is answers + timings, integrity checks
.\scripts\healthtech.ps1 build-layer --factor 4                   # create reporting_x4
.\scripts\healthtech.ps1 refresh     --factor 4                   # the nightly job: CALL etl.refresh()
.\scripts\healthtech.ps1 timings     --factor 4 --suite layer     # reporting-layer timings
.\scripts\healthtech.ps1 test        --factor 4                   # all tests -> evidence/04_tests_x4.txt
.\scripts\healthtech.ps1 health      --factor 4                   # OK / WARN / FAIL, exit code 0 / 1 / 2
.\scripts\healthtech.ps1 report                                   # docs/measurement-report.md
.\scripts\register_refresh_task.ps1 -Factor 4                     # schedule 02:00 refresh + 06:30 health check
```

More commands (`--help` lists them all):

```powershell
.\scripts\healthtech.ps1 contention --factor 12   # bedside read latency under each workload (~20 min)
.\scripts\healthtech.ps1 health-demo              # planted source faults vs the health check (on a copy)
.\scripts\healthtech.ps1 psql --db reporting_x4 --user reporting_analyst
.\scripts\healthtech.ps1 down                     # stop (add --volumes to delete the databases)
```

Connect any SQL client (DBeaver, pgAdmin, Power BI) to `localhost:5432`, database `reporting_x4`, user `reporting_analyst`. The password is in `.env`.

## Project layout

```
M04_Resources/            the clinical extract exactly as delivered (schema.sql, load.sql, data/*.csv)
docs/                     the written deliverables
  decisions/              ADR-001 grain + separate DB, ADR-002 bridges, ADR-003 provider history, ADR-004 summaries + refresh
  diagrams/               architecture.png (+ architecture.mmd, its Mermaid source) and the crow's foot ERDs
                          drawn in Lucidchart: erd_source.png, erd_reporting.png, erd_marts.png
  data-diagnosis.md       reconciliation, findings ranked by risk, looked-wrong-is-not-wrong, could not verify
  measurement-report.md   target, method, results, before / after, caveats (generated from evidence/)
  nosql-memo.md           storage recommendation
  working-notes.md        how the work was done, problems hit and how they were solved
  reporting-layer-design.md  architecture, ERDs, grain of every table
  refresh-runbook.md      schedule, failures, what to do
  improvement.md          the improvement beyond the brief (refresh health monitor)
  client_memo.md          one-page memo to Dr. Mensah
evidence/                 raw outputs, numbered by phase (see "Evidence" below)
scripts/
  healthtech.py           the orchestrator: every task, one tested Python file (standard library only)
  healthtech.ps1          Windows entry point: checks Docker + Python, then runs any healthtech.py command
  register_refresh_task.ps1  registers the 02:00 refresh and 06:30 health check in Task Scheduler
sql/
  00_create_roles.sql     read-only source login, ETL owner, read-only analyst
  diagnosis/              read-only work on the clinical DB, before anything is built
    00_*                  schema description, source fingerprint
    01_as_is_questions.sql  the four questions against the clinical schema as-is (one section each)
    02_integrity_checks*  the 39 data-quality checks (one definition, also used by every refresh)
    03_provider_history_evidence.sql
  reporting/
    ddl/                  01_foundation (superuser: extensions, link to the source, schemas),
                          02_reporting_schema (every table and view: etl, stg, dw, mart, DQ view)
    etl/                  extract + validate, provider history (SCD2), load, refresh, health monitor, grants
    questions/            four_questions_layer.sql (summary tables) and four_questions_star_schema.sql
                          (star schema only, the evidence for ADR-004); one section per question
    analysis/             readmission-definition waterfall; reconciliation with the as-is answers
    tests/                reporting_layer_tests.sql: SQL assertions (PASS / FAIL)
.env.example              central configuration (copied to .env on first run)
docker-compose.yml        PostgreSQL 16, 2 CPUs / 2 GB, default settings
scale_up.py               grows the sample: same structure, same problems, deterministic
```

`build/` (generated CSVs), `logs/` and `.env` are created on each machine and are git-ignored.

## Evidence

Every number in `docs/` comes from a file in `evidence/`, written by the commands above. Scale labels are `sample` (as delivered), `x4` (default) and `x12` (3×).

| Prefix | Phase | Files |
|---|---|---|
| `00_` | Source as delivered | `00_load_<scale>.txt` (load output), `00_schema.txt`, `00_source_fingerprint_<scale>_before/after.txt` |
| `01_` | The four questions as-is | `01_as_is_results_<scale>.txt`, `01_as_is_timings_<scale>.json` |
| `02_` | Diagnosis | `02_integrity_checks_<scale>.txt`, `02_provider_history_evidence_<scale>.txt`, `02_readmission_definition_<scale>.txt` |
| `03_` | Reporting layer | `03_layer_results_<scale>.txt` (answers + reconciliation), `03_layer_timings_<scale>.json` (layer + star schema) |
| `04_` | Tests | `04_tests_<scale>.txt`, `04_tests_cross_scale.txt` |
| `05_` | Operations | `05_health_check_<scale>.json`, `05_contention_x12.json`, `05_health_monitor_demo.txt` |

## How the pieces fit together

```
clinical_xN (as delivered, never modified)
   │  postgres_fdw, login clinical_reader (pg_read_all_data, read-only sessions)
   ▼
reporting_xN
   src.*   foreign tables
   stg.*   nightly snapshot (one consistent read)  ──► etl.v_dq_checks ──► etl.dq_result
   dw.*    star schema: fact_encounter, fact_billing, two bridges, SCD2 dim_provider, …
   mart.*  the four answers, pre-computed and reconciled at every refresh
   etl.*   run log, exclusions, reconciliation, health_check()
```

## Configuration

Everything configurable lives in **`.env`** (template: `.env.example`): image, port, CPU/RAM limits, database prefixes, role names and passwords, link host, default scale factor, upgrade date, readmission window, number of warm timing runs, latency budget and health thresholds. The code holds no hard-coded settings.

## Reproducibility notes

* `M04_Resources/` is kept byte-for-byte as delivered. Scaled data goes to `build/` and is regenerated on demand.
* Your timings will differ with hardware. The method (`docs/measurement-report.md`) stays the same.
* Re-running any step is safe: databases are dropped and rebuilt, and refreshes are idempotent.
* The PowerShell scripts are thin wrappers. All logic is in `scripts/healthtech.py`, which was run end to end. The two `.ps1` files themselves could not be executed in the environment where this was built (see `docs/working-notes.md`).
