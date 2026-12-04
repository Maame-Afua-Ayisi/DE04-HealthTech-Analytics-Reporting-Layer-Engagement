# Improvement beyond the brief: a refresh health monitor that warns Dr. Mensah's team before an analyst notices

## The problem it solves

A reporting layer fails quietly. The nightly refresh can fail outright, or it can *succeed* on bad input: the clinical extract stops updating, an interface replays a day of encounters, or the front end starts writing an unknown provider id. In each case the dashboards still open and still show numbers. Without a monitor, the first person to notice is an analyst, or a board member asking why last month's figures have not moved, and by then the wrong numbers may already be in a report.

The lab guidance names this directly: *"a monitoring query that tells her the refresh failed before an analyst does is worth more than a second star schema."*

## What I built

A morning health check that reads the refresh's own control tables and reports OK / WARN / FAIL in plain language, with an exit code a scheduler or monitoring tool can act on.

| Part | Where |
|---|---|
| `etl.health_check(max_age_hours, max_lag_days)`: seven checks, each OK / WARN / FAIL with a plain-language detail | `sql/reporting/etl/50_health_monitor.sql` |
| `etl.v_health` (the checks plus an overall row), `etl.v_refresh_history`, `etl.v_dq_drift`, all readable by the analyst login | same file |
| `health` command: prints the result, writes `logs/health_<db>.json`, exits 0 / 1 / 2 so Task Scheduler (or any monitoring tool) shows a failed task | `scripts/healthtech.py` (`cmd_health`); scheduled by `scripts/register_refresh_task.ps1` |
| 06:30 scheduled task next to the 02:00 refresh | `scripts/register_refresh_task.ps1` |
| Thresholds in `.env` (`HEALTH_MAX_REFRESH_AGE_HOURS=26`, `HEALTH_MAX_DATA_LAG_DAYS=3`); rule thresholds in `etl.dq_rule` | |
| `health-demo` command: plants real failure modes in a throwaway copy of the source and checks the monitor's verdict | `scripts/healthtech.py` (`cmd_health_demo`) |

The seven checks:

| Check | Question it answers | WARN / FAIL when |
|---|---|---|
| `last_refresh` | Did last night's refresh work? | FAIL if it failed (with step, error and which older data is still served), or has run for over 2 h |
| `refresh_age` | Are the numbers recent? | FAIL if no successful refresh in 26 h |
| `source_data_lag` | Is the *source* still being updated? A refresh can succeed on a frozen extract | WARN if the newest encounter is older than 3 days |
| `data_quality_rules` | Did a known problem cross its threshold? | WARN with the rule names and rates |
| `data_quality_drift` | Did a known problem suddenly change? | WARN if a rate moved ≥ 0.1 points *and* ≥ 25% since the previous refresh |
| `source_volume` | Did the source shrink? | WARN if encounters fell by more than 2% |
| `reconciliation` | Do the reports add up to the source? | FAIL if any of the 10 reconciliation checks failed |

**Evidence that it works.**

1. **Planted faults** (`evidence/05_health_monitor_demo.txt`). They are planted in `clinical_healthdemo`, a throwaway copy of the sample, never in the clinical databases. Every scenario produced the expected verdict:

   | Scenario | What the refresh did | What the 06:30 check said | Numbers served to analysts |
   |---|---|---|---|
   | Clean source, two refreshes | Succeeded | Rules, drift and reconciliation OK. Overall WARN only because the delivered extract ends 2026-08-31 (`source_data_lag`) | 138,436 encounters / 264,362,656.72 gross charges |
   | Front end writes an unknown provider on 2% of encounters (silent: the load succeeds) | Succeeded | **WARN** `ENC_ORPHAN_PROVIDER 2.17%` above threshold. **Drift** `0.17% → 2.17%` | Loaded, and the analyst is warned the same morning |
   | Interface replays 6% of encounters | **Blocked** in validate: `ENC_DUPLICATE_RECORD 5.83% > 5%` | **FAIL**: *"Refresh 4 … failed in step "validate" … Reports still show the data from refresh 3"* | Unchanged (138,447 / 264,362,656.72), so no inflated volumes were published |
   | Source half-restored, 35% of encounters missing | **Blocked**: `BILL_ORPHAN_ENCOUNTER 35.15% > 5%` and volume guard (138,688 → 90,148, below 0.80 of the last run) | **FAIL**, with both reasons | Unchanged, so the one-third drop was not published |
   | Source repaired, next refresh | Succeeded | `last_refresh` OK again. Drift shows the orphan rate back at 0.17% | 138,436 / 264,362,656.72, identical to the clean run |

   (The served count moves by 11 in the orphan scenario because overwriting the provider id makes 11 duplicate encounters no longer identical to their originals, so they are no longer excluded. The drift line shows the source changed.)
2. **A failed refresh on the real layer.** At sample, 4× and 12× the test suite injects a failure inside the load after `fact_encounter` has been rebuilt. `failed_refresh_is_atomic` and `failed_refresh_flagged_by_health` (overall FAIL) both PASS, and the next refresh returns to OK (`evidence/04_tests_<scale>.txt`).
3. **Normal operation** (`evidence/05_health_check_<scale>.json`). Six checks are OK at every scale. `source_data_lag` is WARN because the delivered extract's newest encounter is 2026-08-31. That is a correct warning: on a live feed it would mean the source had stopped updating.

## What it is worth to Dr. Mensah

- **Fewer wrong numbers in front of leadership.** Each scenario above is a real failure mode of this source, and all of them already occur in the data at a low rate. The monitor catches them the same morning, and the refresh's blocking rules keep the worst ones out of the reports entirely.
- **Trust in the numbers.** Every morning by 06:30 there is a green or red line, so "I think the numbers are right" becomes something her team can check.
- **Plain words, not error codes.** It says which numbers to hold back, for example *"Reports still show the data from refresh 3"*, so a second person can act on a red morning using the runbook, without knowing the code.
- **The diagnosis keeps working.** The 39 checks behind the data findings run on every refresh, and the monitor surfaces the ones that crossed a threshold or suddenly moved.

## What it cost

| Cost | Measured |
|---|---|
| Run time of the check | 6–35 ms per run at 4× and 7–10 ms at 12× (six runs each via `SELECT count(*) FROM etl.v_health`, a new session per run; the first runs of a session are the slow ones). It reads small control tables, so the time does not grow with volume |
| Load on the clinical database | None. It reads only the reporting database's control tables |
| Code | 167 lines of SQL (139 excluding comments and blank lines), 35 lines of Python (`health_rows`, `cmd_health`), an 11-line PowerShell wrapper and a share of the 34-line scheduler script. The demonstration adds 66 lines of Python |
| Infrastructure | None new: the existing PostgreSQL server and Windows Task Scheduler |
| Ongoing upkeep | Thresholds may need tuning once live data arrives (they sit in `.env` and `etl.dq_rule`, not in code). Someone has to own the 06:30 result; who that is is an open decision for Dr. Mensah |
| Build effort | Not tracked separately from the rest of the layer |
