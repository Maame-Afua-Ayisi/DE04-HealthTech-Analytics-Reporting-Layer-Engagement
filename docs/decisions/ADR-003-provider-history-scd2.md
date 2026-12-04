# ADR-003: Keep provider department history as an SCD Type 2 dimension, rebuilt from encounters and tracked nightly

- **Status:** Accepted
- **Date:** 2026-12-04
- **Decision owner:** Reporting-layer data engineer (author); the pre-upgrade assumption needs sign-off from Dr. Efua Mensah
- **Related:** [data-diagnosis.md](../data-diagnosis.md) (F-02); evidence in `evidence/02_provider_history_evidence_x4.txt`

## Context

`providers.department_id` holds only the current department, and a transfer overwrites it, so past work moves with the provider. Encounters record a department only from the system upgrade (2025-07-01). From then on, 29 of 318 providers appear in two departments, and one change date explains 92.8–100% of each one's encounters. Before the upgrade there is no department information anywhere (41.4% of encounters). Using history moves 6.57% of encounters to a different department.

## Decision

`dw.dim_provider` has one row per provider per period (`valid_from`, `valid_to`, `is_current`). It was bootstrapped once from encounter evidence, with the earliest observed department carried back before the upgrade as a labelled assumption. From then on the nightly refresh opens a new version whenever the source changes. Each encounter links to the version valid on its admission date.

## Alternatives considered

### Alternative A: Overwrite, as the source does (Type 1)
- **How it would work:** One row per provider with the current department.
- **Why it is attractive:** Simplest.
- **Why rejected:** It is exactly the problem leadership raised: wrong for 6.57% of encounters.

### Alternative B: Recorded department only, "unknown" before July 2025
- **How it would work:** No history inferred.
- **Why it is attractive:** No assumptions at all.
- **Why rejected:** 41% of encounters would have no department, which makes year-on-year comparison useless.

## Consequences

- **What this buys:** Correct departments from July 2025, and every future transfer recorded to the day. The database enforces integrity: an exclusion constraint prevents overlapping versions, and a unique index allows only one current version per provider. Each version is labelled with `history_source` and `confidence`:
  - 341 versions observed with high confidence.
  - 6 versions observed with medium confidence (3 providers).
  - 318 versions carried back as an assumption.
- **What this costs:** The pre-upgrade period is an assumption, and a transfer made and reversed between two nightly refreshes would be missed.
- **What it costs the client if I am wrong:** About 20 of 318 providers are likely in the wrong department for part of September 2024 to June 2025, and the data cannot say which. Analysts can filter to `confidence = 'high'`.
- **What would make me revisit this:** HR transfer records becoming available.

## Evidence and confidence

From `sql/diagnosis/03_provider_history_evidence.sql`, run read-only at 4× (providers are not multiplied by the scaling, so the counts hold at every scale).

| Period or question | Answer | Confidence | Why |
|---|---|---|---|
| Department of an encounter, July 2025 onwards | Recorded on the encounter | High | Every encounter from 2025-07-01 has one; none before (229,736 encounters, 41.4%) |
| When each of the 29 movers moved | One change date per provider | High for 26, medium for 3 (3299, 3001, 3195) | One date explains 97.0–100% of encounters for 26 providers, 92.8–94.9% for 3 |
| Contradicting records | Treated as noise | High | 444 (3.0%) of movers' old-period encounters carry the *new* department, never the reverse: back-filled edits, not back-and-forth moves |
| Department, September 2024 to June 2025 | Earliest observed department | Medium overall, low per provider | At the observed rate (29 of 318 in 14 months), about 20.6 moves happened unrecorded in the 10 pre-upgrade months |
| Recoverable from this database? | No | High | No audit table; `encounters.specialty_id`, procedures and billing carry no department |
| Recoverable at all? | Partially | — | From HR / rostering transfer records, loaded with `history_source = 'hr_record'` |

How to use it in reports: label pre-July-2025 department figures as estimated; for audits filter on `dim_provider.confidence = 'high'` or `fact_encounter.department_source = 'recorded'`. Specialty-level reports (Q1, Q3, Q4) are not affected: encounter specialty matches the provider's specialty 98.9% before and 99.0% after the upgrade, movers included.

## What this survives

- A transfer next month: the `scd2_*` tests in `sql/reporting/tests/reporting_layer_tests.sql` close the old version, open the new one, and keep earlier encounters in the old department.
- Running the merge twice: the second run changes 0 rows.
- A bug that would create overlapping versions: the database refuses it.
