# Memo to Efua

**From:** Reporting-layer data engineer\
**Date:** 4 December 2026\
**Subject:** Your four leadership reports: built, measured, and the decisions I need from you

## What I found

- **Reports on the clinical system slow down bedside work.** On a small test server, with four analysts running your reports on the clinical database, looking up one patient's visits slowed from 42 to 283 milliseconds, and one simple lookup in twenty slowed from about 1 to 58 milliseconds or more. With the reports moved off it, bedside lookups stayed as fast as on an idle server. I could not reproduce your forty-minute timings on test hardware; the reports took 1 to 8 seconds each at three times today's volume.
- **The readmission definition changes the answer.** Read literally, "discharged and readmitted within 30 days" counts every follow-up clinic visit and chemotherapy session: **24.9%, with Oncology worst**. Counting only unplanned hospital readmissions after a genuine discharge gives **6.5%, with Oncology best** (5.2%).
- **Department history before July 2025 is lost.** The system keeps only each clinician's current department. From July 2025 history is reliable: 29 clinicians moved, and I know when. Before that I assume each clinician worked where I first see them. About 20 of 318 are probably wrong for part of that period, and the data cannot say which.
- **Records your clinical team should see:** 6.8% of visits are dated after a visit that recorded the patient as deceased, 1.3% of patients are registered twice, and payment status is wrong on 53% of bills.

## What I built

A separate reporting copy on your existing database server. It is refreshed, checked and reconciled every night at 02:00, and a health check at 06:30 says whether the numbers can be trusted that day. Nothing was added to or changed in the clinical system, and a before-and-after fingerprint confirms it.

| What you asked for | Status | Evidence |
|---|---|---|
| Busiest specialties by month | Met: under 0.01 s | Measurement report; duplicates removed and listed |
| Conditions and treatments seen together | Met: under 0.01 s | Code typing fixed; read as "recorded on the same visit", not "treated for" |
| Readmission rates by specialty | Met, pending your definition | Both rates kept side by side (Data findings, F-01) |
| Revenue by specialty and month | Met: under 0.01 s | Total moves 0.3%; single specialty-months up to 4% |
| Department history | Partly met | Reliable from July 2025; labelled assumption before |
| Clinical system untouched | Met | Fingerprint identical after every test |

## What I recommend

1. **Approve the readmission definition** (unplanned hospital readmissions after a genuine discharge).
2. **Name one owner and a trained back-up** for the 06:30 check. Written instructions are ready for them.
3. **Ask HR for clinician transfer records since 2024**, so the period before July 2025 can be corrected.
4. **Refer the deceased-patient and duplicate-registration records** to clinical records. I flag them; I do not correct them.

## What I could not stand behind

- Any department figure for a single clinician before July 2025.
- Mortality figures from this data until the deceased-patient records are resolved.
- Collections figures based on the recorded payment status.
- Performance beyond what I tested: three times today's simulated volume on a small test server. I have not tested ten times the volume, many simultaneous dashboard users or your production hardware.
