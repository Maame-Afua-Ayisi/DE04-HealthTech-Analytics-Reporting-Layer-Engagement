# ADR-001: The central fact holds one row per distinct encounter, in a star schema in a separate reporting database

- **Status:** Accepted
- **Date:** 2026-12-04
- **Decision owner:** Reporting-layer data engineer (author); scope approved by Dr. Efua Mensah

## Context

Three of the four questions count encounters or patients; the fourth sums billing. An encounter has 0–6 diagnoses, 0–3 procedures and 0–2 bills, so joining them in one table double-counts. The extract also holds 252 exact duplicate encounters out of 138,688 (none with diagnoses or bills). Reports currently scan the clinical database, which has no indexes beyond primary keys, and that slows bedside work: at 12×, with four analysts running, a patient-list lookup went from 42 ms to 283 ms median. The clinical database must never be touched.

## Decision

`dw.fact_encounter` holds one row per distinct encounter, and `dw.fact_billing` holds one row per distinct bill. Seven dimensions surround them, each with an "unknown" member (key −1). It all lives in a separate database on the same server, which reads the clinical database only through a read-only link.

## Alternatives considered

### Alternative A: One row per diagnosis or per bill
- **How it would work:** Make the child record the central fact.
- **Why it is attractive:** Q2 or Q4 becomes a single-table query.
- **Why rejected:** Every visit count would need `count(DISTINCT)`. Encounters without a bill (2,806 in the sample) disappear, and encounters with two bills count twice.

### Alternative B: Indexes or a new schema inside the clinical database
- **How it would work:** Build the reporting tables and indexes where the data already is.
- **Why it is attractive:** Cheapest option, with no link between databases.
- **Why rejected:** It breaks "never touched": every index slows bedside writes, and reports would still compete with bedside reads.

## Consequences

- **What this buys:** `count(*)` is the visit count, and no query joins two one-to-many tables. At 12×, with the same four analysts on the reporting layer, bedside lookups stayed near idle speed (47 ms median). Test `clinical_source_untouched` shows the source is identical after every build, refresh and benchmark.
- **What this costs:** Diagnoses, procedures and bills need their own tables (ADR-002). The layer shares the server's CPU, and the nightly read raised bedside p95 from 49 to 97 ms while it ran (12×).
- **What it costs the client if I am wrong:** A wrong grain means wrong volumes on every dashboard, and changing it later means rewriting the load and every summary.
- **What would make me revisit this:** A question below the visit level (such as ward transfers), or budget for a replica, which needs only a one-setting change (`FDW_SOURCE_HOST`).

## What this survives

- Duplicate encounters: excluded and recorded. Every refresh reconciles source encounters = fact rows + excluded rows.
- References to missing patients or providers: they land on the unknown member and are counted, not dropped.
- A mistyped front-end specialty (1.0% of encounters disagree with the treating provider): specialty comes from the provider, and the recorded value is kept and flagged.
- 3× growth: measured at 12×.
