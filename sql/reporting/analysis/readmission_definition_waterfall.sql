-- How each hole in the brief's readmission definition moves the number.
-- Runs on the reporting layer (fact_encounter), network-wide.
\pset footer off
CREATE TEMP TABLE ip AS
SELECT encounter_id, source_patient_id, master_patient_id, admission_date
FROM dw.fact_encounter WHERE visit_type = 'inpatient';
CREATE INDEX ON ip (source_patient_id, admission_date);
CREATE INDEX ON ip (master_patient_id, admission_date);
ANALYZE ip;

CREATE TEMP TABLE flags AS
SELECT f.encounter_id, f.visit_type, f.discharge_date, f.index_exclusion_reason, f.is_readmission_index,
       f.literal_readmit_30d, f.readmitted_30d_any, f.readmitted_30d,
       EXISTS (SELECT 1 FROM ip n WHERE n.source_patient_id = f.source_patient_id AND n.encounter_id <> f.encounter_id
                 AND n.admission_date BETWEEN f.discharge_date AND f.discharge_date + 30) AS ip_readmit_raw_id,
       EXISTS (SELECT 1 FROM ip n WHERE n.master_patient_id = f.master_patient_id AND n.encounter_id <> f.encounter_id
                 AND n.admission_date BETWEEN f.discharge_date AND f.discharge_date + 30) AS ip_readmit_master
FROM dw.fact_encounter f
WHERE f.discharge_date IS NOT NULL;

WITH steps AS (
    SELECT 1 AS step, 'Brief, literally: every closed encounter; any new encounter within 30 days (same patient id)' AS definition,
           count(*) AS discharges, count(*) FILTER (WHERE literal_readmit_30d) AS readmissions
    FROM flags
    UNION ALL
    SELECT 2, 'Only inpatient stays are discharges (outpatient and emergency visits are not admissions)',
           count(*) FILTER (WHERE visit_type = 'inpatient'),
           count(*) FILTER (WHERE visit_type = 'inpatient' AND literal_readmit_30d)
    FROM flags
    UNION ALL
    SELECT 3, '... and only a new inpatient admission counts (follow-up clinic visits do not)',
           count(*) FILTER (WHERE visit_type = 'inpatient'),
           count(*) FILTER (WHERE visit_type = 'inpatient' AND ip_readmit_raw_id)
    FROM flags
    UNION ALL
    SELECT 4, '... using the de-duplicated patient (same person registered twice is one patient)',
           count(*) FILTER (WHERE visit_type = 'inpatient'),
           count(*) FILTER (WHERE visit_type = 'inpatient' AND ip_readmit_master)
    FROM flags
    UNION ALL
    SELECT 5, '... excluding stays that cannot start an episode (invalid dates, died, transferred out, left against advice)',
           count(*) FILTER (WHERE index_exclusion_reason IS NULL OR index_exclusion_reason = 'incomplete_followup_window'),
           count(*) FILTER (WHERE (index_exclusion_reason IS NULL OR index_exclusion_reason = 'incomplete_followup_window')
                              AND ip_readmit_master)
    FROM flags
    UNION ALL
    SELECT 6, '... dropping discharges in the last 30 days of the data (their 30 days have not happened yet)',
           count(*) FILTER (WHERE is_readmission_index), count(*) FILTER (WHERE readmitted_30d_any)
    FROM flags
    UNION ALL
    SELECT 7, '... not counting PLANNED readmissions (recommended definition)',
           count(*) FILTER (WHERE is_readmission_index), count(*) FILTER (WHERE readmitted_30d)
    FROM flags
)
SELECT step, definition, discharges, readmissions,
       round(100.0 * readmissions / nullif(discharges, 0), 2) AS rate_pct
FROM steps ORDER BY step;

\echo
\echo Index exclusions (why an inpatient stay does not start a readmission episode)
SELECT index_exclusion_reason, count(*) FROM dw.fact_encounter
WHERE visit_type = 'inpatient' AND index_exclusion_reason IS NOT NULL
GROUP BY 1 ORDER BY 2 DESC;

\echo
\echo Expired then seen again: index stays excluded as "died" but followed by an inpatient admission within 30 days
SELECT count(*) AS expired_inpatient_discharges,
       count(*) FILTER (WHERE EXISTS (SELECT 1 FROM ip n
                                      WHERE n.master_patient_id = i.master_patient_id
                                        AND n.encounter_id <> i.encounter_id
                                        AND n.admission_date BETWEEN i.discharge_date AND i.discharge_date + 30)) AS followed_by_admission
FROM dw.fact_encounter i
WHERE i.index_exclusion_reason = 'disposition_expired';
DROP TABLE ip;
DROP TABLE flags;
