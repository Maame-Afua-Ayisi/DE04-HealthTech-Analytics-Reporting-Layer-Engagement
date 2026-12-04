# Data findings — HealthTech Analytics (Dr. Efua Mensah, Clinical Informatics)

## Summary

I profiled the clinical extract read-only, exactly as delivered, before building anything. Each problem has one SQL check in `sql/diagnosis/02_integrity_checks.sql` (39 checks; results in `evidence/02_integrity_checks_<scale>.txt`). **The same checks run on every nightly refresh**, so these findings stay monitored. Counts are at 4× (554,752 encounters, 162,080 patients, 546,448 bills). Rates are identical at every scale, because `scale_up.py` copies the sample.

| Question | As-is answer (4×) | After the fixes |
|---|---|---|
| Q1 volume | 554,752 encounters, 162,392 "patients" | 553,744 encounters; people de-duplicated; specialty from the treating provider |
| Q2 diagnosis × procedure | 37 "diagnosis codes" | 20 conditions; every pair had been split in two (e.g. `N39.0 + 99213`: 3,360 → 3,588) |
| Q3 readmissions | **24.86%**, Oncology worst (27.8%) | **6.52%**, Oncology **best** (5.16%) (F-01) |
| Q4 revenue | 1,061,096,828.04 | 1,057,450,626.88 (−0.34%); single specialty-months move by up to ~4% |

Two findings change a leadership decision: the readmission definition (F-01) and the overwritten department (F-02). The rest distort figures by 0.2–6%, or are clinical-record problems that I flag and refer rather than "clean".

## Reconciliation

Every source row is either loaded or recorded in `etl.excluded_record` with its reason (and amount, for bills). The refresh checks this before every commit (10 checks, all passed: `etl.reconciliation`, run 8 at 4×).

| Stage | Rows | Delta | Reason |
|---|---:|---:|---|
| Encounters: source → `fact_encounter` | 554,752 → 553,744 | −1,008 | Exact duplicates excluded (F-08) |
| → closed encounters (literal "discharges") | 551,484 | −2,260 | Still open (F-12) |
| → index discharges for readmission | 98,108 | −453,376 | Recommended definition (F-01) |
| Bills: source → `fact_billing` | 546,448 → 543,528 | −2,920 | 1,676 duplicates (3,480,459.32) + 1,244 orphans (2,544,710.24). The check flags 1,680 duplicates, but 4 are also orphans and are recorded once (F-07) |
| Gross charges: source → Q4 summary | 1,061,096,828.04 → 1,057,450,626.88 | −3,646,201.16 | −6,025,169.56 excluded, +2,378,968.40 from 564 minus-sign charges corrected (F-07) |
| Diagnosis rows → bridge rows | 1,022,448 → 1,014,048 | −8,400 | Repeats on the same encounter collapsed; Σ `source_rows` = 1,022,448 (F-05) |
| Procedure rows → bridge rows | 505,508 → 505,508 | 0 | — |
| Patient records → distinct people | 162,080 → 160,008 | −2,072 | Duplicates linked to a master record, not deleted (F-04) |

## Findings, ranked by risk

**Critical** = changes the answer to a question. **High** = materially distorts an answer or a regulatory-grade fact. **Medium** = visible at specialty-month level. **Low** = handled, cosmetic for these questions. Check names are in `02_integrity_checks.sql`.

### F-01: The readmission definition counts the wrong events — Severity: Critical
- **What it is:** Read literally, "discharged and readmitted within 30 days" counts every closed encounter as a discharge and any later visit as a readmission: clinic follow-ups, chemotherapy, planned returns, deaths, transfers, and windows that have not ended.
- **How I detected it:** A waterfall applying one refinement at a time (`sql/reporting/analysis/readmission_definition_waterfall.sql` → `evidence/02_readmission_definition_x4.txt`):

  | Step | Rate |
  |---|---:|
  | Brief, literally | 24.86% |
  | Inpatient stays only, and only an inpatient admission counts as a readmission | 8.86% |
  | + de-duplicated patients, excluding deaths, transfers, left against advice and invalid stays, dropping the last 30 days of data | 9.45% |
  | + not counting planned readmissions (**recommended**) | **6.52%** |
- **Scale:** 98,108 index discharges, 6,400 readmissions. 27,108 outpatient visits fall within 30 days of a discharge.
- **Effect on the client's number:** The rate falls to about a quarter, and **the specialty ranking reverses** (Oncology worst → best).
- **What I did about it:** The recommended definition is stored as flags on each stay, with the literal rate kept beside it. The window and exclusions are settings in `etl.config`, and four tests check the rules.
- **Residual risk:** It is leadership's call. My eight recommended choices await sign-off: inpatient only, inpatient readmission, de-duplicated patient, planned excluded, deaths / transfers / left-against-advice excluded, last 30 days dropped, attributed to the discharging specialty, day 0 counts.

### F-02: Provider department history is overwritten — Severity: High
- **What it is:** `providers.department_id` holds only the current department, so past work moves with a transferred provider.
- **How I detected it:** `sql/diagnosis/03_provider_history_evidence.sql`, plus checks `PROV_DEPARTMENT_CHANGED` and `ENC_DEPARTMENT_NOT_PROVIDER_CURRENT`.
- **Scale:** 29 of 318 providers moved since July 2025, and 6.57% of encounters change department once history is used. Before 2025-07-01 encounters have no department at all (41.4%).
- **Effect on the client's number:** Every department report is wrong for transferred clinicians.
- **What I did about it:** An SCD Type 2 provider dimension built from encounter evidence and labelled with confidence ([ADR-003](decisions/ADR-003-provider-history-scd2.md)).
- **Residual risk:** About 20 of 318 providers are likely wrong for part of September 2024 to June 2025, and the data cannot say which.

### F-03: Encounters after the patient was recorded as deceased — Severity: High
- **What it is:** New encounters follow one whose disposition says "expired".
- **How I detected it:** `ENC_AFTER_PATIENT_EXPIRED`.
- **Scale:** 37,836 encounters (6.8%). 152 of 2,344 "expired" discharges are followed by an admission within 30 days.
- **Effect on the client's number:** It distorts mortality and readmission figures, and it is a clinical-safety and legal-record issue.
- **What I did about it:** Flagged. Expired stays never start a readmission episode. Referred to clinical records, not "cleaned".
- **Residual risk:** Mortality figures are unreliable until this is resolved.

### F-04: Duplicate patient registrations — Severity: High
- **What it is:** The same person registered twice.
- **How I detected it:** `PAT_DUPLICATE_RECORD`: same normalised name, city, region and registration date, with date of birth equal or day/month swapped.
- **Scale:** 2,072 records (1.28%), 384 of them with a swapped date of birth.
- **Effect on the client's number:** Inflates patient counts and breaks readmission chains (112 readmissions found once linked).
- **What I did about it:** `master_patient_id` links each duplicate to its master.
- **Residual risk:** Matching is rule-based, because there is no national identifier.

### F-05: ICD-10 codes in two formats, and repeated diagnoses — Severity: High
- **What it is:** `I63.9` and `I639` both appear, and the same diagnosis is entered twice on one encounter.
- **How I detected it:** `DX_CODE_WITHOUT_DOT`, `DX_DUPLICATE_IN_ENCOUNTER`.
- **Scale:** 60,456 rows (5.9%) without the dot: 37 spellings for 20 codes. 8,400 repeated rows.
- **Effect on the client's number:** Q2 splits every pair about 93/7.
- **What I did about it:** Codes normalised, original spellings kept, repeats collapsed and counted ([ADR-002](decisions/ADR-002-diagnosis-procedure-bridges.md)).
- **Residual risk:** A new spelling variant would be caught by the nightly check, not prevented.

### F-06: Payment status contradicts the amounts — Severity: High
- **What it is:** Bills marked "paid" with nothing paid, or "outstanding" with money received.
- **How I detected it:** `BILL_STATUS_CONTRADICTS_AMOUNTS`.
- **Scale:** 290,648 bills (53.2%).
- **Effect on the client's number:** Collections reports are wrong for half of all bills. Q4 uses the amounts, so it is not affected.
- **What I did about it:** Status derived from the amounts, with the source status kept.
- **Residual risk:** The amounts were not checked against the finance system.

### F-07: Duplicate, orphan and minus-sign bills — Severity: Medium
- **What it is:** Bills entered twice, bills for missing encounters, negative charges, and over-payments.
- **How I detected it:** `BILL_DUPLICATE_RECORD`, `BILL_ORPHAN_ENCOUNTER`, `BILL_NEGATIVE_CHARGE`, `BILL_PAID_EXCEEDS_CHARGE`.
- **Scale:** 1,680 duplicates, 1,244 orphans, 564 negative charges, 1,744 over-payments.
- **Effect on the client's number:** −0.34% overall; up to ~4% for one specialty-month (Paediatrics, Sept 2024: 4,455,972 → 4,272,913).
- **What I did about it:** Duplicates and orphans excluded with their amounts recorded. Signs corrected. Over-payments flagged.
- **Residual risk:** Orphan revenue cannot be attributed to a specialty.

### F-08: Duplicate encounter records — Severity: Medium
- **What it is:** Encounters identical except the id, none with children.
- **How I detected it:** `ENC_DUPLICATE_RECORD`.
- **Scale:** 1,008 (0.18%).
- **Effect on the client's number:** Slightly inflated volume.
- **What I did about it:** Excluded and recorded. The load is blocked above 5%.
- **Residual risk:** A near-duplicate differing in one column is not caught.

### F-09: The encounter's specialty disagrees with the provider's — Severity: Medium
- **What it is:** The front end's specialty copy is not the treating provider's specialty.
- **How I detected it:** `ENC_SPECIALTY_DISAGREES_WITH_PROVIDER`.
- **Scale:** 5,588 encounters (1.0%), randomly spread.
- **Effect on the client's number:** Moves activity between specialties.
- **What I did about it:** The provider's specialty is used; the recorded value is kept and flagged ([ADR-001](decisions/ADR-001-fact-grain-one-row-per-encounter.md)).
- **Residual risk:** Genuine cross-cover would be attributed to the provider's home specialty.

### F-10: References to missing patients or providers — Severity: Medium
- **What it is:** Encounters pointing to ids that do not exist.
- **How I detected it:** `ENC_ORPHAN_PATIENT`, `ENC_ORPHAN_PROVIDER`.
- **Scale:** 380 and 960 encounters.
- **Effect on the client's number:** Any inner join silently drops them.
- **What I did about it:** Linked to an "unknown" member so totals add up. The load is blocked above 5%.
- **Residual risk:** Their specialty comes from the encounter record.

### F-11: Impossible dates — Severity: Medium
- **What it is:** Discharge before admission, encounter before birth, implausible or late dates of birth, diagnoses or procedures after discharge.
- **How I detected it:** Six `*_BEFORE_*` / `*_AFTER_*` / `*_DOB_*` checks.
- **Scale:** 720 / 556 / 6,580 + 392 / 1,256 + 636 rows.
- **Effect on the client's number:** Negative stays and wrong ages.
- **What I did about it:** Flagged; invalid stays excluded from readmission; never silently fixed.
- **Residual risk:** Age analyses need a decision on these rows.

### F-12: Encounters never closed — Severity: Medium
- **What it is:** No discharge date.
- **How I detected it:** `ENC_OPEN_STALE`, `ENC_OPEN_RECENT`.
- **Scale:** 1,248 stale (open more than 30 days), 1,012 recent.
- **Effect on the client's number:** Stale ones understate discharges.
- **What I did about it:** Not counted as discharges; flagged and reported.
- **Residual risk:** Some may be real long stays.

### F-13 to F-18: Low-severity findings — Severity: Low

None of these changes the four answers. Each is flagged nightly; none is silently corrected.

| # | What it is (check) | Scale | Effect | What I did |
|---|---|---|---|---|
| F-13 | Several primary diagnoses (`DX_MULTIPLE_PRIMARY`) | 6,060 encounters | "Primary" reports double-count | `is_primary` kept; Q2 reports it separately |
| F-14 | City and region disagree (`PAT_CITY_REGION_MISMATCH`) | 90.0% of patients | Region unusable | Flagged; fix at registration |
| F-15 | Sex coded ten ways: `F M f m Female Male 1 2 U` and empty (`PAT_SEX_*`) | 67.3% non-standard | Breaks analysis by sex | Mapped to F / M / U; source kept |
| F-16 | Name formatting (`PAT_NAME_FORMAT`) | 1,520 | Hinders matching | Normalised for matching only; names stay in staging |
| F-17 | Inactive providers seeing patients (`PROV_INACTIVE_STILL_SEEING_PATIENTS`) | 12 of 318 | Credentialing question | Flagged and referred |
| F-18 | Department missing before the upgrade (`ENC_DEPARTMENT_MISSING_BEFORE_UPGRADE`) | 41.4% | Structural (F-02) | Taken from provider history, labelled |

## Looked wrong, is not wrong

| Apparent problem | Why it looks wrong | Why it is actually fine |
|---|---|---|
| 112 providers share a name with different NPIs | Duplicate providers | The NPI is unique, so they are different people |
| 316 patient pairs share name and date of birth | Duplicate registrations | They differ in city, region and registration, so they are kept apart (tested) |
| 27,108 outpatient visits within 30 days of discharge | High readmissions | Mostly scheduled follow-ups, which is good care (F-01) |
| 444 encounters show a provider's new department in the old period | Moving back and forth | One change date explains 92.8–100% of each mover's visits, so these look like back-filled entries |
| One hospital has no Oncology department | Missing reference data | Not every hospital offers every specialty |
| 1,012 recent encounters with no discharge | Incomplete records | Patients still in hospital |
| Odd pairs such as heart failure with hip replacement | Clinically unlikely | Co-occurrence, not "treated for", in synthetic data |

## Could not verify

- Departments before July 2025: only HR transfer records can confirm them (F-02).
- Whether "expired" is mis-keyed or the records are on the wrong patient: this needs chart review (F-03).
- Whether linked duplicates are the same people: there is no national identifier (F-04).
- Billing amounts against the finance system (F-06, F-07).
- The forty-minute production report times: here they took 0.4–7.8 s ([measurement-report.md](measurement-report.md)).
- Whether the patterns hold in live data: the extract is synthetic, and scaling copies it.
