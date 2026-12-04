# Refresh runbook

## Schedule

| Time (server local) | Job | Command | Success means |
|---|---|---|---|
| **02:00** daily | Refresh | `.\scripts\healthtech.ps1 refresh --factor 4` → `CALL etl.refresh('scheduled')` | exit code 0, `etl.run_log.status = 'succeeded'` |
| **06:30** daily | Health check | `.\scripts\healthtech.ps1 health --factor 4` → `etl.health_check()` | exit code 0 (OK). 1 = WARN, 2 = FAIL |

Register both on Windows with `.\scripts\register_refresh_task.ps1 -Factor 4` (Task Scheduler, start-when-available, 2-hour limit). On Linux, use cron with the same two commands. The health result is also written to `logs/health_reporting_x4.json` (and `evidence/05_health_check_x4.json`) for any monitoring tool.

Why 02:00: it is the lowest clinical activity window, and the refresh reads every clinical table once. Why 06:30: it leaves 4.5 hours for a retry before the 08:00 leadership day starts.

## What a refresh does (measured durations)

| Step | What | 4× (554,752 encounters) | 12× |
|---|---|---|---|
| extract | Consistent snapshot of the 8 source tables into `stg` | 10.6–12.3 s | 30.5–37.2 s |
| validate | 39 data-quality checks, block rules, volume guard | 12.3–13.6 s | 37.2–43.9 s |
| load | Dimensions, SCD2 merge, facts, bridges, marts, reconciliation (one transaction) | 42.5–46.1 s | 127.2–143.7 s |
| **total** | | **66.3–72.3 s** | **197.9–226.8 s** |

## Morning check: reading `health`

```
Reporting layer health (reporting_x4): WARN
  [OK  ] last_refresh         run 4 succeeded at ...
  [OK  ] refresh_age          ...
  [WARN] source_data_lag      newest encounter in the source is ... days old
  ...
```

| Check | FAIL / WARN means | Do this |
|---|---|---|
| `last_refresh` FAIL | The last run failed. Yesterday's numbers are still being served | Read `SELECT * FROM etl.v_refresh_history ORDER BY run_id DESC LIMIT 5;` for `failed_step` and `error_message`, then the table below |
| `refresh_age` WARN/FAIL | No successful refresh in 26 h (`HEALTH_MAX_REFRESH_AGE_HOURS`) | Check the scheduled task ran (Task Scheduler history). Docker Desktop running? |
| `source_data_lag` WARN | The newest encounter in the source is older than 3 days (`HEALTH_MAX_DATA_LAG_DAYS`) | The source stopped receiving data, or the FDW points at a stale copy. In the delivered extract this is always WARN, because the extract ends 2026-08-31 |
| `data_quality_rules` WARN/FAIL | A rule crossed its threshold | `SELECT * FROM etl.dq_result WHERE run_id = (SELECT max(run_id) FROM etl.run_log) AND status <> 'pass';` |
| `data_quality_drift` WARN | A check's rate moved sharply against the previous run | `SELECT * FROM etl.v_dq_drift;`. Ask the source system owner what changed |
| `source_volume` WARN | Encounter volume dropped against the previous run | Confirm with the clinical DBA before re-running |
| `reconciliation` FAIL | Loaded rows did not add up | Should be impossible: the load rolls back instead. Investigate as a bug |

## When a refresh fails

The failed run **changes nothing**. The load is one transaction, and analysts keep yesterday's tables (proved by the test `failed_refresh_is_atomic`).

| `failed_step` | Typical cause | Action |
|---|---|---|
| `extract` | Clinical DB unreachable, password changed, statement timeout (30 min) | Fix the connection (`.env`, `FDW_SOURCE_HOST`), then re-run `.\scripts\healthtech.ps1 refresh --factor 4` |
| `validate` (message starts `data-quality rules blocked the load`) | An `error` rule above `fail_pct`, or volume < 80% of last run | **Do not override blindly.** Check the failing rule in `etl.dq_result`. If the change is real and accepted, raise the threshold in `etl.dq_rule` (or `min_encounter_ratio_vs_last_run` in `etl.config`), record why, re-run |
| `load` | Reconciliation mismatch, constraint violation, disk full | Read the error. Fix, re-run. Nothing to clean up |
| `another refresh is already running` | Two triggers overlapped | Wait. The advisory lock protects the data |

Re-running is always safe. The refresh is idempotent (test `refresh_idempotent`: identical checksum after a second run).

## Everyday SQL

```sql
SELECT * FROM etl.v_refresh_history ORDER BY run_id DESC LIMIT 10;    -- runs, durations, status
SELECT * FROM etl.v_health;                          -- the health check as a view
SELECT * FROM etl.reconciliation WHERE run_id = (SELECT max(run_id) FROM etl.run_log);
SELECT reason, count(*), sum(amount) FROM etl.excluded_record GROUP BY 1;   -- what cleaning removed
```

## Changing the rules

* Readmission window, excluded dispositions, upgrade date and volume guard live in `etl.config` (seeded from `.env`).
* Data-quality thresholds and handling live in `etl.dq_rule`.
* Both take effect at the next refresh. Re-run the tests afterwards: `.\scripts\healthtech.ps1 test --factor 4`.
