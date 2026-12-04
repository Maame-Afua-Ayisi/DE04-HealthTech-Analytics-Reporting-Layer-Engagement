# ADR-004: Pre-compute the four answers as summary tables, rebuilt nightly in one atomic, reconciled refresh

- **Status:** Accepted
- **Date:** 2026-12-04
- **Decision owner:** Reporting-layer data engineer (author); refresh ownership to be assigned by Dr. Efua Mensah
- **Related:** [refresh-runbook.md](../refresh-runbook.md), [measurement-report.md](../measurement-report.md)

## Context

The target is 1 s per question, cold, at 12× (`LATENCY_BUDGET_MS`). Measured at 12× (cold / warm median):

| Question | Clinical schema as-is | Indexed star schema | Summary table |
|---|---|---|---|
| Q1 volume | 3,566 / 3,517 ms | **2,565 / 2,434 ms** | 6.8 / 1.0 ms |
| Q2 diagnosis × procedure | 7,768 / 7,276 ms | **3,837 / 3,519 ms** | 4.9 / 0.3 ms |
| Q3 readmissions | 3,272 / 3,048 ms | 496 / 308 ms | 6.1 / 0.3 ms |
| Q4 revenue | 1,069 / 999 ms | 435 / 375 ms | 4.6 / 0.6 ms |

Q1 must sort every encounter to count distinct patients, and Q2 joins two large bridges. No index removes either cost. The source also has no `updated_at` columns or change log, so a safe incremental load is impossible without touching it.

## Decision

I keep the indexed star schema as the source of truth and add four summary tables, one per question. One procedure, `CALL etl.refresh()`, runs at 02:00 and does the following:
1. Takes a lock so two refreshes never overlap, and logs the run.
2. Extracts all eight tables in one consistent snapshot.
3. Runs the 39 data-quality checks; blocking rules stop the load.
4. Rebuilds facts and summaries in one transaction that commits only if 10 reconciliation checks pass.

## Alternatives considered

### Alternative A: Star schema and indexes only
- **How it would work:** Dashboards query the facts directly.
- **Why it is attractive:** No extra tables to keep in step.
- **Why rejected:** Q1 and Q2 miss the budget at 12× (2.6 s and 3.8 s cold).

### Alternative B: Materialised views or an incremental load
- **How it would work:** Native view refreshes, or extracting only new rows.
- **Why it is attractive:** Less code, or less read on the source.
- **Why rejected:** Views cannot be checked inside the load transaction, so they could publish totals that disagree with the facts. Without `updated_at`, an incremental load misses updates and deletes.

## Consequences

- **What this buys:** Every question answers in under 10 ms cold and about 1 ms warm, at both scales. A failed refresh changes nothing (test `failed_refresh_is_atomic`), and running it twice gives identical results (`refresh_idempotent`).
- **What this costs:** A full re-read every night, taking 66.3–72.3 s at 4× and 197.9–226.8 s at 12×. A report started during the load (42.5–46.1 s at 4×, 127.2–143.7 s at 12×) waits until it commits. A new kind of cut needs a new summary or a star-schema query.
- **What it costs the client if I am wrong:** A summary that drifted from the facts would put a wrong number on a dashboard. That is why reconciliation runs before every commit, and why tests `q1..q4_mart_equals_star` re-derive every row.
- **What would make me revisit this:** Refresh time approaching the maintenance window (first move: read from a replica), or a requirement for intraday figures.

## What this survives

- A crash mid-load: everything rolls back, and yesterday's tables stay in place.
- A half-empty or replayed source: the volume guard and blocking rules stop the load, and the 06:30 health check reports FAIL (`evidence/05_health_monitor_demo.txt`).
- 3× growth: summary timings were flat between 4× and 12×.
