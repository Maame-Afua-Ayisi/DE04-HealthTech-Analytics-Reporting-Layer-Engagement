# Query latency and refresh duration report

*Generated from `evidence/` by `python scripts/healthtech.py report` on 2026-12-04. Do not edit by hand: re-run the command instead.*

## Target

* **Leadership questions:** each of the four questions answers within **1.00 s**, including the cold run. It is applied at every scale measured; the commitment is at x12 (1,664,256 encounters, three times the default scale). Setting: `LATENCY_BUDGET_MS` in `.env`.
* **Nightly refresh:** finishes before the 06:30 health check when started at 02:00 (a 4.5-hour window).
* **Bedside reads on the clinical database:** no fixed number was set. The aim is that reporting no longer slows them; the contention scenarios below measure it.

## Method

* **Hardware / container:** PostgreSQL 16.16 (Debian 16.16-1.pgdg13+1) in Docker, limited to 2 CPUs and 2 GB RAM (`docker-compose.yml`), `shm_size` 256 MB, default settings (effective_cache_size=5242888kB, max_parallel_workers_per_gather=2, shared_buffers=163848kB, work_mem=4096kB).
* **What was timed, from which event to which event:** each question's SQL file run through psql with `\timing`, from the client sending the query to the last row received (result discarded). As-is SQL: `sql/diagnosis/01_as_is_questions.sql`; star schema: `sql/reporting/questions/four_questions_star_schema.sql`; reporting layer: `sql/reporting/questions/four_questions_layer.sql` (one section per question, timed separately). The refresh is timed by the database itself, from the `etl.run_log` row being written to the run being marked succeeded (`finished_at - started_at`), over every successful run in `etl.run_log` (initial, test and contention runs: each is a full refresh). Contention: bedside-style reads on the clinical database every 0.2 s while each workload runs (`scripts/healthtech.py contention`).
* **Runs, warm or cold, and which figure is reported:** per question, PostgreSQL is restarted and the OS page cache dropped, then 1 cold run and 5 warm runs in one session. **Median** = median of the 5 warm runs. **p95** and **Worst** are over all 6 runs (cold included), so Worst is normally the cold run. **Target met?** compares Worst with the target, so the cold run must also fit. `EXPLAIN (ANALYZE, BUFFERS)` adds the data read and temporary files written.
* **How to reproduce:** `python scripts/healthtech.py timings --factor 4 --suite all` (and `--factor 12`), `python scripts/healthtech.py contention --factor 12`, then `python scripts/healthtech.py report`. On Windows, the same commands through `.\scripts\healthtech.ps1`.

## Results

| Scenario | Runs | Median | p95 | Worst | Target met? |
|---|---:|---:|---:|---:|:---:|
| sample · Q1 Specialty volume by month · clinical schema as-is | 1 cold + 5 warm | 286.2 ms | 312.3 ms | 316.6 ms | yes |
| sample · Q2 Diagnosis-procedure combinations · clinical schema as-is | 1 cold + 5 warm | 925.3 ms | 1.07 s | 1.07 s | **no** |
| sample · Q3 Readmission rate by specialty · clinical schema as-is | 1 cold + 5 warm | 291.8 ms | 355.4 ms | 369.1 ms | yes |
| sample · Q4 Revenue by specialty by month · clinical schema as-is | 1 cold + 5 warm | 98.0 ms | 147.9 ms | 156.3 ms | yes |
| sample · Q1 Specialty volume by month · star schema only | 1 cold + 5 warm | 246.0 ms | 338.6 ms | 345.4 ms | yes |
| sample · Q2 Diagnosis-procedure combinations · star schema only | 1 cold + 5 warm | 359.5 ms | 394.4 ms | 404.6 ms | yes |
| sample · Q3 Readmission rate by specialty · star schema only | 1 cold + 5 warm | 25.9 ms | 58.6 ms | 67.5 ms | yes |
| sample · Q4 Revenue by specialty by month · star schema only | 1 cold + 5 warm | 52.8 ms | 84.6 ms | 94.5 ms | yes |
| sample · Q1 Specialty volume by month · reporting layer | 1 cold + 5 warm | 1.2 ms | 8.7 ms | 10.6 ms | yes |
| sample · Q2 Diagnosis-procedure combinations · reporting layer | 1 cold + 5 warm | 0.4 ms | 10.3 ms | 13.1 ms | yes |
| sample · Q3 Readmission rate by specialty · reporting layer | 1 cold + 5 warm | 0.4 ms | 7.7 ms | 9.7 ms | yes |
| sample · Q4 Revenue by specialty by month · reporting layer | 1 cold + 5 warm | 0.8 ms | 4.7 ms | 5.8 ms | yes |
| x4 · Q1 Specialty volume by month · clinical schema as-is | 1 cold + 5 warm | 1.08 s | 1.23 s | 1.28 s | **no** |
| x4 · Q2 Diagnosis-procedure combinations · clinical schema as-is | 1 cold + 5 warm | 2.35 s | 2.39 s | 2.40 s | **no** |
| x4 · Q3 Readmission rate by specialty · clinical schema as-is | 1 cold + 5 warm | 965.9 ms | 1.12 s | 1.14 s | **no** |
| x4 · Q4 Revenue by specialty by month · clinical schema as-is | 1 cold + 5 warm | 396.1 ms | 465.8 ms | 475.1 ms | yes |
| x4 · Q1 Specialty volume by month · star schema only | 1 cold + 5 warm | 890.4 ms | 1.06 s | 1.10 s | **no** |
| x4 · Q2 Diagnosis-procedure combinations · star schema only | 1 cold + 5 warm | 1.24 s | 1.34 s | 1.37 s | **no** |
| x4 · Q3 Readmission rate by specialty · star schema only | 1 cold + 5 warm | 104.5 ms | 159.0 ms | 171.3 ms | yes |
| x4 · Q4 Revenue by specialty by month · star schema only | 1 cold + 5 warm | 108.6 ms | 174.9 ms | 186.4 ms | yes |
| x4 · Q1 Specialty volume by month · reporting layer | 1 cold + 5 warm | 1.2 ms | 8.6 ms | 9.1 ms | yes |
| x4 · Q2 Diagnosis-procedure combinations · reporting layer | 1 cold + 5 warm | 0.3 ms | 5.0 ms | 6.3 ms | yes |
| x4 · Q3 Readmission rate by specialty · reporting layer | 1 cold + 5 warm | 0.3 ms | 6.2 ms | 7.8 ms | yes |
| x4 · Q4 Revenue by specialty by month · reporting layer | 1 cold + 5 warm | 0.6 ms | 4.1 ms | 4.9 ms | yes |
| x12 · Q1 Specialty volume by month · clinical schema as-is | 1 cold + 5 warm | 3.52 s | 3.58 s | 3.58 s | **no** |
| x12 · Q2 Diagnosis-procedure combinations · clinical schema as-is | 1 cold + 5 warm | 7.28 s | 7.75 s | 7.77 s | **no** |
| x12 · Q3 Readmission rate by specialty · clinical schema as-is | 1 cold + 5 warm | 3.05 s | 3.32 s | 3.33 s | **no** |
| x12 · Q4 Revenue by specialty by month · clinical schema as-is | 1 cold + 5 warm | 999.4 ms | 1.11 s | 1.13 s | **no** |
| x12 · Q1 Specialty volume by month · star schema only | 1 cold + 5 warm | 2.43 s | 2.56 s | 2.57 s | **no** |
| x12 · Q2 Diagnosis-procedure combinations · star schema only | 1 cold + 5 warm | 3.52 s | 3.78 s | 3.84 s | **no** |
| x12 · Q3 Readmission rate by specialty · star schema only | 1 cold + 5 warm | 307.6 ms | 463.9 ms | 495.7 ms | yes |
| x12 · Q4 Revenue by specialty by month · star schema only | 1 cold + 5 warm | 375.0 ms | 435.4 ms | 435.4 ms | yes |
| x12 · Q1 Specialty volume by month · reporting layer | 1 cold + 5 warm | 1.0 ms | 5.5 ms | 6.8 ms | yes |
| x12 · Q2 Diagnosis-procedure combinations · reporting layer | 1 cold + 5 warm | 0.3 ms | 4.0 ms | 4.9 ms | yes |
| x12 · Q3 Readmission rate by specialty · reporting layer | 1 cold + 5 warm | 0.3 ms | 5.0 ms | 6.1 ms | yes |
| x12 · Q4 Revenue by specialty by month · reporting layer | 1 cold + 5 warm | 0.6 ms | 3.8 ms | 4.6 ms | yes |
| sample · nightly refresh (extract, validate, load) | 3 | 18.6 s | 19.1 s | 19.2 s | yes |
| x4 · nightly refresh (extract, validate, load) | 6 | 70.6 s | 72.3 s | 72.3 s | yes |
| x12 · nightly refresh (extract, validate, load) | 7 | 215.0 s | 225.2 s | 226.8 s | yes |
| x12 · bedside read: list one patient's encounters · idle server | 60 | 42.1 ms | 48.7 ms | 54.4 ms | no target set |
| x12 · bedside read: open one encounter · idle server | 60 | 0.74 ms | 1.09 ms | 2.45 ms | no target set |
| x12 · bedside read: list one patient's encounters · 4 analysts on the clinical DB (today) | 60 | 282.5 ms | 507.5 ms | 535.8 ms | no target set |
| x12 · bedside read: open one encounter · 4 analysts on the clinical DB (today) | 60 | 0.62 ms | 58.26 ms | 598.02 ms | no target set |
| x12 · bedside read: list one patient's encounters · 4 analysts on the reporting layer (proposed) | 60 | 46.6 ms | 56.3 ms | 62.1 ms | no target set |
| x12 · bedside read: open one encounter · 4 analysts on the reporting layer (proposed) | 60 | 0.75 ms | 1.57 ms | 2.45 ms | no target set |
| x12 · bedside read: list one patient's encounters · nightly refresh running (02:00 window) | 60 | 51.4 ms | 97.4 ms | 104.2 ms | no target set |
| x12 · bedside read: open one encounter · nightly refresh running (02:00 window) | 60 | 0.8 ms | 1.15 ms | 3.52 ms | no target set |

## Before / after

Before = the clinical schema as delivered; after = the reporting layer. Cold / warm median.

| Query / stage | Before | After | Change |
|---|---:|---:|---:|
| sample · Q1 Specialty volume by month | 290.2 ms / 286.2 ms | 10.6 ms / 1.2 ms | 27× / 238× faster |
| sample · Q1 Specialty volume by month: data read + temp files | 12.2 + 5.8 MB | 0.1 + 0.0 MB | 17.9 MB less |
| sample · Q2 Diagnosis-procedure combinations | 1.07 s / 925.3 ms | 13.1 ms / 0.4 ms | 82× / 2,313× faster |
| sample · Q2 Diagnosis-procedure combinations: data read + temp files | 33.8 + 37.5 MB | 0.3 + 0.0 MB | 71.0 MB less |
| sample · Q3 Readmission rate by specialty | 369.1 ms / 291.8 ms | 9.7 ms / 0.4 ms | 38× / 730× faster |
| sample · Q3 Readmission rate by specialty: data read + temp files | 24.3 + 7.6 MB | 0.0 + 0.0 MB | 31.9 MB less |
| sample · Q4 Revenue by specialty by month | 156.3 ms / 98.0 ms | 5.8 ms / 0.8 ms | 27× / 122× faster |
| sample · Q4 Revenue by specialty by month: data read + temp files | 22.4 + 0.0 MB | 0.1 + 0.0 MB | 22.3 MB less |
| x4 · Q1 Specialty volume by month | 1.28 s / 1.08 s | 9.1 ms / 1.2 ms | 140× / 897× faster |
| x4 · Q1 Specialty volume by month: data read + temp files | 47.7 + 23.4 MB | 0.1 + 0.0 MB | 71.0 MB less |
| x4 · Q2 Diagnosis-procedure combinations | 2.40 s / 2.35 s | 6.3 ms / 0.3 ms | 380× / 7,821× faster |
| x4 · Q2 Diagnosis-procedure combinations: data read + temp files | 135.7 + 198.7 MB | 0.3 + 0.0 MB | 334.1 MB less |
| x4 · Q3 Readmission rate by specialty | 1.14 s / 965.9 ms | 7.8 ms / 0.3 ms | 147× / 3,220× faster |
| x4 · Q3 Readmission rate by specialty: data read + temp files | 95.3 + 45.7 MB | 0.0 + 0.0 MB | 141.0 MB less |
| x4 · Q4 Revenue by specialty by month | 404.4 ms / 396.1 ms | 4.9 ms / 0.6 ms | 83× / 660× faster |
| x4 · Q4 Revenue by specialty by month: data read + temp files | 88.2 + 34.1 MB | 0.1 + 0.0 MB | 122.2 MB less |
| x12 · Q1 Specialty volume by month | 3.57 s / 3.52 s | 6.8 ms / 1.0 ms | 524× / 3,517× faster |
| x12 · Q1 Specialty volume by month: data read + temp files | 142.7 + 140.1 MB | 0.1 + 0.0 MB | 282.7 MB less |
| x12 · Q2 Diagnosis-procedure combinations | 7.77 s / 7.28 s | 4.9 ms / 0.3 ms | 1,585× / 24,254× faster |
| x12 · Q2 Diagnosis-procedure combinations: data read + temp files | 402.7 + 899.1 MB | 0.3 + 0.0 MB | 1,301.5 MB less |
| x12 · Q3 Readmission rate by specialty | 3.27 s / 3.05 s | 6.1 ms / 0.3 ms | 536× / 10,159× faster |
| x12 · Q3 Readmission rate by specialty: data read + temp files | 285.3 + 212.9 MB | 0.0 + 0.0 MB | 498.2 MB less |
| x12 · Q4 Revenue by specialty by month | 1.07 s / 999.4 ms | 4.6 ms / 0.6 ms | 232× / 1,666× faster |
| x12 · Q4 Revenue by specialty by month: data read + temp files | 263.7 + 110.9 MB | 0.1 + 0.0 MB | 374.5 MB less |
| x12 · bedside read while 4 analysts report: list one patient's encounters (median / p95) | 282.5 / 507.5 ms | 46.6 / 56.3 ms | 9.0× lower p95 |
| x12 · bedside read while 4 analysts report: open one encounter (median / p95) | 0.62 / 58.26 ms | 0.75 / 1.57 ms | 37.1× lower p95 |

## Caveats

* **Small test server.** 2 CPUs and 2 GB RAM with default settings, standing in for modest existing infrastructure. Absolute times on production hardware will differ; the ratios and the data read per question are the more portable figures.
* **The forty-minute production timings were not reproduced.** The as-is questions take seconds here. The case for the layer rests on the data each question reads, the temporary files it writes, and the contention scenarios, not on matching the production figure.
* **Synthetic, tiled data.** `scale_up.py` copies the delivered sample, so the data's distribution is identical at every scale. Real growth may be less uniform.
* **Few runs.** p95 over 6 runs is close to the worst run and is reported because the template asks for it; read it as a range, not a percentile of many observations. Contention p95s are over 60 probes per scenario.
* **Client round-trip timing.** psql `\timing` includes sending the result to the client inside the container; no network latency to a dashboard tool is included.
* **Not tested:** ten times today's volume, many simultaneous dashboard users, production hardware, and analyst wait time while the nightly load holds its table locks (up to the load duration).
* **Re-use of evidence after reorganising the folders.** The 4× and 12× timing files were produced before the project was reorganised and only renamed; the SQL that produced them changed only in comments and paths (see `docs/working-notes.md`).
* **Correctness is tested separately from speed:** `04_tests_cross_scale.txt` 6 passed / 0 failed; `04_tests_sample.txt` 36 passed / 0 failed; `04_tests_x12.txt` 36 passed / 0 failed; `04_tests_x4.txt` 36 passed / 0 failed.
