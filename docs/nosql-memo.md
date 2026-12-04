# Storage memo: should the reporting layer move to a document (MongoDB-style) database?

**To:** Dr. Efua Mensah, Head of Clinical Informatics · **From:** Data Engineering · **Date:** 4 December 2026

## Recommendation

**Keep the reporting layer on PostgreSQL.** Your four questions, and the ones that will follow them, cross patients, providers, encounters, diagnoses, procedures and bills at once. That is the work a relational database is built for, and the layer we built answers all four in under 10 ms. If one workload is worth trying in a document store later, it is a read-only "patient timeline" feed, not the leadership reports.

## What the data and the questions are like

The records are tightly connected: an encounter belongs to a patient and a provider, carries several diagnoses and procedures, and produces one or more bills. A provider belongs to a department, and that department changes over time. Every leadership question cuts across these connections in a different direction: by specialty, by month, by diagnosis–procedure pair, by readmission chain. Alongside the four known reports there will be questions nobody has asked yet. Q3 (readmissions) is the clearest example: it links each stay to the *next* stay of the same person, across records.

## Why that points to PostgreSQL

* **The access pattern is "slice many records many ways", not "fetch one thing by its key".** A document database is fastest when every question reads one document (for example one patient with everything nested inside). Nest encounters inside patients, and Q1/Q4 by specialty and month have to open every patient document. Nest them inside providers, and patients are split across documents, so Q3 can't follow a person's stays. No single nesting serves all four questions. In the star schema, each question is a filter and a group-by over one indexed table, and the pre-computed summaries make them instant (measured: 0.3–1.2 ms warm, under 10 ms cold at the default volume).
* **Correctness depends on joins and constraints.** The layer's value comes as much from what it refuses as from speed: duplicate patients linked, orphan bills set aside with their amount recorded, no two overlapping department periods for a provider (enforced by the database), every source row reconciled every night. In a document store these rules would live in application code, and the guarantee would be weaker.
* **You already run, back up and staff PostgreSQL.** The brief excludes new products this year. A second database technology means a second set of skills, backups, security reviews and on-call knowledge.

**What would have to be true for the other answer to be right:** if the main workload were "show me everything about *this one* patient or encounter, instantly, thousands of times a minute", with the records' shape varying a lot from one source system to the next and few questions crossing patients, a document store would be a serious contender. That is not the workload in the brief.

## Where a document or key-value store does fit

* **A patient timeline for the clinical front end:** one pre-assembled document per patient (demographics, every encounter with its diagnoses, procedures and bills, in order), read by patient id. That is one key lookup instead of six joins. It suits a document model well, and it is read-only and rebuilt nightly, so the lack of cross-document constraints costs little. (PostgreSQL's `jsonb` can serve the same thing from the reporting database. A pilot should compare the two.)
* **Raw interface messages:** if HealthTech starts receiving HL7 FHIR resources from partner clinics, landing them unchanged as JSON documents before they are mapped into tables is a reasonable use of a document store (or a `jsonb` landing table).

Neither is needed to meet the brief.

## What our recommendation costs you

The reporting layer is not free. It adds a second database with **15 reporting tables** (11 in the star schema, 4 pre-computed summaries), plus 7 control tables and a staging copy of the 8 source tables, a **nightly refresh at 02:00** that takes about 70 seconds at today's simulated volume and grows with it, and a **morning health check at 06:30**. It needs **one named owner** who understands the refresh and the data-quality rules well enough to act when the health check goes red, plus a second person trained as back-up. The runbook (`docs/refresh-runbook.md`) is written for them.

## What we could not verify

* We **did not build or test a document-database version**. The comparison above is reasoned from the access pattern, not measured.
* We measured at the default volume (554,752 encounters) and at three times that (1,664,256). **We have not tested ten times the volume**, many concurrent dashboard users, or your production hardware (we used 2 CPUs and 2 GB of RAM in a container).
* The patient-timeline workload is a suggestion. We have not confirmed that the clinical front-end team wants it.
