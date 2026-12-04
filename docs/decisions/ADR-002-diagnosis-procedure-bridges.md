# ADR-002: Link diagnoses and procedures to the encounter through two bridges, and report their pairs as co-occurrence

- **Status:** Accepted
- **Date:** 2026-12-04
- **Decision owner:** Reporting-layer data engineer (author)

## Context

Q2 asks which conditions and treatments go together. The source links diagnoses and procedures only to the encounter, never to each other, so a pair can only mean "recorded on the same visit". Two problems sit in the way. ICD-10 codes are typed two ways (`I63.9` / `I639`), giving 37 spellings for 20 conditions, so every pair splits in two. And the same diagnosis is sometimes entered twice on one encounter (2,100 rows in the sample).

## Decision

`dw.bridge_encounter_diagnosis` holds one row per encounter per normalised ICD-10 code, and `dw.bridge_encounter_procedure` one row per encounter per CPT code. Repeats are collapsed and counted. Pairs are pre-computed into `mart.dx_px_combination` (ADR-004).

## Alternatives considered

### Alternative A: One row per diagnosis × procedure
- **How it would work:** Store every pair of each encounter as a fact row.
- **Why it is attractive:** Q2 becomes a plain group-by.
- **Why rejected:** Rows explode (4 diagnoses × 3 procedures = 12 rows), and every other use then needs de-duplication.

### Alternative B: Arrays of codes on the encounter
- **How it would work:** `diagnosis_codes[]` and `procedure_codes[]` columns.
- **Why it is attractive:** Compact, and one table.
- **Why rejected:** The arrays cannot be joined to dimensions without unnesting, and BI tools handle them poorly.

## Consequences

- **What this buys:** Each bridge has one clean grain, so `count(*)` over the bridge join *is* the number of encounters. `dim_diagnosis.source_spellings` keeps every original spelling for traceability.
- **What this costs:** The bridge join is too slow to run live at 12× (3.8 s cold, 672 MB of temporary files), so it must be pre-computed.
- **What it costs the client if I am wrong:** If "recorded together" is read as "treated for", clinically odd pairs in this synthetic data could be mistaken for care patterns. The memo and column names say co-occurrence.
- **What would make me revisit this:** The source starting to record which diagnosis a procedure was for.

## What this survives

- Codes typed with or without the dot, and repeated entries.
- Lost rows: every refresh reconciles source diagnosis and procedure rows = bridged + excluded, and test `q2_mart_equals_star` re-derives every pair.
