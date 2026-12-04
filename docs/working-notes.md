# Working notes

These notes record how the work was done, in the order it was done. They cover what was decided along the way, the problems hit and how each was solved, and what is still open. They are for whoever maintains the layer next, and for a reviewer who wants to know how the numbers in the other documents came about.

## 1. Order of work

The order follows the lab guidance: measure before designing, diagnose before fixing, declare the grain before writing DDL, and build correctly before optimising.

| Step | What | Where the output is |
|---|---|---|
| 1 | Load the delivered extract unchanged and describe the schema: 8 tables, primary keys only, **no foreign keys, no other indexes** | `evidence/00_load_*`, `evidence/00_schema.txt` |
| 2 | Fingerprint the clinical DB (structure, content checksums, write counters), before anything else touches the server | `evidence/00_source_fingerprint_*_before.txt` |
| 3 | Answer the four questions against the schema as-is and time them | `sql/diagnosis/01_as_is_questions.sql`, `evidence/01_as_is_*` |
| 4 | Profile the data: 39 checks, provider-history evidence, readmission-definition waterfall | `evidence/02_*`, [data-diagnosis.md](data-diagnosis.md) |
| 5 | Declare the grain ("one row = one distinct encounter") and write it into the table comment | [ADR-001](decisions/ADR-001-fact-grain-one-row-per-encounter.md) |
| 6 | Build the reporting DB, the refresh, the tests | `sql/reporting/` |
| 7 | Time the same four questions against the layer, with the same method, at both scales | `evidence/03_*`, [measurement-report.md](measurement-report.md) |
| 8 | Contention experiment, health-monitor demonstration | `evidence/05_*` |
| 9 | Write up: ADRs, memos, runbook | `docs/` |

## 2. Environment

* PostgreSQL 16 in Docker (`docker-compose.yml`), limited to 2 CPUs and 2 GB RAM with **default PostgreSQL settings**, to stand in for "modest existing infrastructure". `shm_size` is raised to 256 MB. That is a container setting (Docker's default 64 MB `/dev/shm` breaks parallel hash joins), not a database tuning.
* Scales: `sample` = the delivered extract (138,688 encounters). `x4` = default (554,752). `x12` = 3× the default (1,664,256). `scale_up.py` tiles the sample deterministically: ids are offset per copy, and copies get a double-barrelled surname, so the copies are new people with the same problems at the same rates. The cross-scale test (`evidence/04_tests_cross_scale.txt`) proves every count is exactly 3× from x4 to x12.
* All settings come from `.env`. The scripts create it from `.env.example` with random passwords.

## 3. Decisions taken along the way (and why)

| Decision | Reason | Recorded in |
|---|---|---|
| Separate *database*, not a schema in the clinical DB | Hard boundary: nothing can be created in the clinical DB. Same server, so no new infrastructure | ADR-001 |
| Read the source through `postgres_fdw` as a login holding only `pg_read_all_data` | No `GRANT` has to be run inside the clinical DB. Sessions are read-only by default | ADR-001, `sql/00_create_roles.sql` |
| One set of data-quality checks, used twice | The diagnosis and the nightly validation cannot drift apart | `sql/diagnosis/02_integrity_checks.sql` |
| Specialty = the treating provider's specialty | The front end's copy disagrees with the provider on 1% of encounters, randomly | ADR-001 |
| Readmission: recommended definition stored, literal one kept beside it | The literal brief gives 24.9%, the recommended definition 6.5%, and the specialty ranking flips. That is leadership's call, so both are visible | data-diagnosis.md F-01 |
| Provider history: SCD2 with `history_source` and `confidence` labels | Correct where there is evidence. A labelled assumption where there is none | ADR-003 |
| Patient de-duplication by name + city + region + registration date + DOB (also day/month swapped) | Catches the 518 planted duplicates in the sample. Keeps the 79 same-name-and-DOB pairs who live elsewhere apart | `sql/reporting/etl/30_load_warehouse.sql` |
| Nightly full rebuild, not incremental | The source has no `updated_at` columns and no change log | ADR-004 |
| Summary tables for all four questions | The star schema alone missed the 1 s budget for Q1 and Q2 at 12× | ADR-004 |
| Improvement = health monitor | The lab guidance: "a monitoring query that tells her the refresh failed before an analyst does is worth more than a second star schema" | improvement.md |

## 4. Problems hit and how they were solved

| Problem | Cause | Fix |
|---|---|---|
| `DISTINCT is not implemented for window functions` in a check | `count(DISTINCT …) OVER ()` is not supported by PostgreSQL | Rewrote it with `GROUP BY … HAVING count(DISTINCT …) > 1` |
| psql `\i` inside a `CREATE VIEW` did not work | `\i` is not expanded inside a statement | Read the file into a variable (`\set dq_sql \`cat file\``) and interpolate `:dq_sql` |
| `PROV_DEPARTMENT_CHANGED` counted 37 movers instead of 29 | It also counted orphan provider ids | Restricted the check to providers that exist |
| The data-quality query took 18 s with parallel workers, 4.5 s without | Many small scalar sub-queries. Parallel start-up cost dominates | `max_parallel_workers_per_gather = 0` for that query only (profile script and `etl.validate`) |
| Ambiguous column `status` in `etl.health_check()` | The OUT parameter and a table column have the same name | `#variable_conflict use_column` |
| The readmission waterfall ran for minutes | Correlated `EXISTS` over a materialised CTE | Rewritten with indexed temporary tables (about 4 s) |
| The load was slow (23.8 s at sample scale) | Foreign keys checked row by row during the bulk insert | `etl.suspend_constraints()` / `etl.restore_constraints()` around the load: 10.5 s. The constraints are re-validated before commit, so integrity is unchanged |
| An encounter could find no provider version | Its admission date was before the provider's first version | Fall back to the earliest version and flag `provider_version_fallback` |
| `NOTICE` noise in logs | `DROP TABLE IF EXISTS` on temporary tables | `SET client_min_messages = warning` on those functions |
| `No space left on device` in `/dev/shm` | Docker's default 64 MB shared memory | `shm_size: 256m` in `docker-compose.yml` |
| The Docker daemon stopped in the build sandbox (twice) | Environment, not code | Restarted the daemon. The data volume survived. The run was repeated |
| After a third daemon crash, 4 tests failed (staging empty, fingerprint different) | An unclean restart empties UNLOGGED staging tables and resets PostgreSQL's write counters; the content checksums were identical | `test` now refreshes first if staging is empty, and the fingerprint test reports reset counters as "not comparable" instead of a false failure. The sample scale was then rebuilt from scratch: 36/36 passed with counters compared |

## 5. Things to know about the numbers

* The four questions take **seconds** on the clinical schema here, not the forty minutes reported in production. We did not try to make the as-is numbers look worse. The case for the layer rests on the data each question reads (48–403 MB per run), the temporary files it writes, and the contention measurement (bedside lookups 6.7× slower while four analysts query the clinical DB).
* Cold timings restart PostgreSQL *and* drop the OS page cache. Each timing file records `os_cache_dropped` per query.
* Several common diagnosis–procedure pairs look clinically unlikely (heart failure with hip replacement). The extract is synthetic. The layer reports co-occurrence ("recorded on the same visit"), never "treated for".
* **What was re-run after the reorganisation into the current folder layout.** The whole pipeline at sample scale (`all --factors 1`). At x4 and x12: reload of the clinical DB (new `00_load_*` and `00_source_fingerprint_*` files), a refresh, the results, all tests and the health check. All passed. These files were produced before the reorganisation and only renamed: the x4 / x12 timing files (`01_as_is_timings_*`, `03_layer_timings_*`), the integrity checks, the provider-history evidence, `05_contention_x12.json` and `05_health_monitor_demo.txt`. The SQL that produced them has not changed, apart from comments and file paths. Because the data is deterministic, the count-based files would come out identical. Timings would vary by a few percent.

## 6. Open points

* **Not verified on Windows:** the PowerShell scripts could not be executed where this was built. They are thin wrappers around `scripts/healthtech.py`, which was run end to end. The first Windows run should be watched.
* **Not tested:** 10× volume, many concurrent dashboard users, production hardware, a real streaming replica as the source.
* **Needs a decision from Dr. Mensah:** the readmission definition, the owner of the refresh, HR transfer records for pre-July-2025 department history.
* **Referred to clinical records, not fixed:** encounters after a recorded death (6.8%), duplicate registrations (1.3%), city/region mismatch (90%).

## 7. How the client memo .docx is produced

`python scripts/healthtech.py memo-docx` runs pandoc on `docs/client_memo.md` with the Word style in `scripts/templates/memo_reference.docx` (narrow margins, 9.5 pt). It was checked to fit on one page by converting it to PDF.

## 8. Documentation format and diagrams

* The written deliverables follow the approved templates. The data-findings template is used for [data-diagnosis.md](data-diagnosis.md), which keeps the file name of the project layout. ADRs in `docs/decisions/ADR-00N-slug.md`, [client_memo.md](client_memo.md), [improvement.md](improvement.md) and the generated [measurement-report.md](measurement-report.md) (the `report` command writes the template's Target / Method / Results / Before-after / Caveats sections).
* The ERDs are in crow's foot notation and are drawn in Lucidchart from the live schema (`02_reporting_schema.sql` for the reporting layer, `00_describe_source_schema.sql` output for the source). The generator scripts and Lucidchart import files used while drafting were removed when the project was trimmed to its core files.
* While regenerating the measurement report, the refresh-duration ranges quoted in the ADRs and runbook were re-read from `etl.run_log` after the reload at x4 / x12 and corrected (now 66.3–72.3 s at 4× over 6 runs, 197.9–226.8 s at 12× over 7 runs).
* The ADRs were later reduced from six to four, one per topic the lab requires, and shortened. The separate-database decision is folded into ADR-001 (grain and star schema), and the nightly-refresh decision into ADR-004 (pre-computation). Old → new numbering: 1, 2 → 001; 3 → 002; 4 → 003; 5, 6 → 004.
* The SQL was later consolidated from 37 to 20 files: the four questions of each suite (as-is, star schema, reporting layer) are one file with a `-- @question <key>` section per question, which `healthtech.py` splits to time each one separately; the five table-creation files became `ddl/02_reporting_schema.sql`; the four test files became `tests/reporting_layer_tests.sql`. Each merged query was checked to be identical to the file it replaced, and the full sample pipeline was re-run afterwards.
* The project was then trimmed to its core files. The Windows wrappers became one entry point, `scripts/healthtech.ps1` (any command, e.g. `all`, `refresh`, `health`), plus `register_refresh_task.ps1` for the schedule; the ERD generators, the Lucidchart export and the macOS/Linux wrapper were removed (`python3 scripts/healthtech.py` works directly there). `provider-history-recoverability.md` was folded into ADR-003.
