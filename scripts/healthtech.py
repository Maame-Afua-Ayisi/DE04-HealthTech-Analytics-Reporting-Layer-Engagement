#!/usr/bin/env python3
"""
healthtech.py - the single, tested entry point for the HealthTech reporting layer.

On Windows, scripts/healthtech.ps1 checks Docker and Python and then calls this
file, so all platforms run exactly the same code. Requirements: Python 3.9+ (standard library only) and Docker
Desktop / Docker Engine with the compose plugin. Every database command runs
inside the PostgreSQL container, so no local psql installation is needed.

Typical use (factor 4 = the default scale, 12 = three times that):

    python scripts/healthtech.py all                     # everything, both scales
    python scripts/healthtech.py diagnose --factor 4     # load the clinical DB, answer the
                                                         # four questions as-is, profile the data
    python scripts/healthtech.py build-layer --factor 4  # create the reporting database
    python scripts/healthtech.py refresh --factor 4      # the nightly job
    python scripts/healthtech.py health --factor 4       # exit code 0 OK / 1 WARN / 2 FAIL
    python scripts/healthtech.py timings --factor 4 --suite layer
    python scripts/healthtech.py test --factor 4
    python scripts/healthtech.py report                  # docs/measurement-report.md

Where things go:
    evidence/   raw outputs every document quotes (numbered by project phase)
    docs/       the written deliverables (measurement-report.md is generated here)
    logs/       operational logs (refresh.log, health JSON for monitoring tools)

All settings come from .env, which is created from .env.example (with random
passwords) on the first run. Nothing is hard-coded here.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import secrets
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path
from typing import NamedTuple

# ============================================================================
# Project layout
# ============================================================================
ROOT = Path(__file__).resolve().parent.parent
EVIDENCE = ROOT / "evidence"
DOCS = ROOT / "docs"
LOGS = ROOT / "logs"
RESOURCES = "M04_Resources"          # the delivered schema.sql, load.sql and data/ (never modified)
WS = "/workspace"                    # the project folder as mounted (read-only) inside the container


class Question(NamedTuple):
    key: str      # file-name stem shared by every version of the query
    title: str    # human-readable name used in reports


QUESTIONS = [
    Question("q1_specialty_volume", "Q1 Specialty volume by month"),
    Question("q2_dx_px_combinations", "Q2 Diagnosis-procedure combinations"),
    Question("q3_readmissions", "Q3 Readmission rate by specialty"),
    Question("q4_revenue", "Q4 Revenue by specialty by month"),
]


class Suite(NamedTuple):
    """One way of answering the four questions, timed with the same method.

    All four questions of a suite live in ONE .sql file, one section per question,
    each starting with a marker line "-- @question <key>" (see QUESTIONS).
    """
    db_kind: str        # "clinical" or "reporting"
    path: str           # the suite's .sql file, relative to the project root
    evidence: str       # evidence file stem the timings are written to
    label: str          # name used in reports

    def query(self, q: Question) -> str:
        """The SQL of one question: the text between its marker and the next one."""
        sections, key = {}, None
        for line in (ROOT / self.path).read_text(encoding="utf-8").splitlines():
            marker = re.fullmatch(r"--\s*@question\s+(\w+)\s*", line.strip())
            if marker:
                key = marker.group(1)
                sections[key] = []
            elif key:
                sections[key].append(line)
        if q.key not in sections:
            sys.exit(f"no '-- @question {q.key}' section in {self.path}")
        return "\n".join(sections[q.key]).strip() + "\n"


SUITES = {
    "as_is": Suite("clinical", "sql/diagnosis/01_as_is_questions.sql", "01_as_is_timings",
                   "clinical schema as-is"),
    "star_schema": Suite("reporting", "sql/reporting/questions/four_questions_star_schema.sql", "03_layer_timings",
                         "star schema, no summary tables"),
    "layer": Suite("reporting", "sql/reporting/questions/four_questions_layer.sql", "03_layer_timings",
                   "reporting layer (summary tables)"),
}
# The --suite choices of the timings command and the suites each one runs.
TIMING_GROUPS = {"as-is": ["as_is"], "layer": ["layer", "star_schema"],
                 "all": ["as_is", "star_schema", "layer"]}

# Reporting-database build order. 01_foundation.sql runs first, as superuser
# (it creates the extensions and the link to the clinical database).
REPORTING_BUILD = [
    "sql/reporting/ddl/02_reporting_schema.sql",
    "sql/reporting/etl/10_helpers_extract_validate.sql",
    "sql/reporting/etl/20_provider_history.sql",
    "sql/reporting/etl/30_load_warehouse.sql",
    "sql/reporting/etl/40_refresh_procedure.sql",
    "sql/reporting/etl/50_health_monitor.sql",
]


# ============================================================================
# Configuration (.env) and small helpers
# ============================================================================
ENV: dict[str, str] = {}


def load_env() -> dict[str, str]:
    """Read .env; create it from .env.example with random passwords if it is missing."""
    env_path = ROOT / ".env"
    if not env_path.exists():
        example = (ROOT / ".env.example").read_text(encoding="utf-8")
        example = re.sub(r"=change_me\b", lambda _: "=" + secrets.token_urlsafe(18), example)
        env_path.write_text(example, encoding="utf-8")
        log(f"created .env from .env.example with random passwords ({env_path})")
    env: dict[str, str] = {}
    for line in env_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip().strip('"').strip("'")
    return env


def cfg(key: str) -> str:
    """One setting from .env; stop with a clear message if it is missing."""
    if key not in ENV:
        sys.exit(f"missing setting {key} in .env (compare with .env.example)")
    return ENV[key]


def log(msg: str) -> None:
    """Print a timestamped progress line."""
    print(f"[healthtech {dt.datetime.now():%H:%M:%S}] {msg}", flush=True)


def scale_label(factor: int) -> str:
    """Name used in evidence files: 'sample' for the delivered data, 'x4', 'x12', ..."""
    return "sample" if factor == 1 else f"x{factor}"


def db_names(factor: int) -> tuple[str, str]:
    """(clinical database, reporting database) for a scale factor, e.g. clinical_x4 / reporting_x4."""
    return f"{cfg('CLINICAL_DB_PREFIX')}_x{factor}", f"{cfg('REPORTING_DB_PREFIX')}_x{factor}"


def write_evidence(name: str, content: str) -> Path:
    """Write a file into evidence/ and return its path."""
    EVIDENCE.mkdir(exist_ok=True)
    path = EVIDENCE / name
    path.write_text(content, encoding="utf-8")
    log(f"evidence/{name} written")
    return path


def first_error(text: str) -> str:
    """The first 'ERROR' line of psql output (or its last line), for one-line reporting."""
    for line in text.splitlines():
        if line.startswith("ERROR"):
            return line[:160]
    return (text.strip().splitlines() or ["?"])[-1][:160]


# ============================================================================
# Docker / psql plumbing
# ============================================================================
def compose(*args: str, check: bool = True, capture: bool = False, input_text: str | None = None):
    """Run `docker compose <args>` from the project root."""
    return subprocess.run(["docker", "compose", *args], cwd=ROOT, check=check, text=True,
                          input=input_text, capture_output=capture, encoding="utf-8", errors="replace")


def psql(db: str, *, file: str | None = None, sql: str | None = None, user: str | None = None,
         variables: dict[str, str] | None = None, workdir: str | None = None,
         capture: bool = False, check: bool = True, tuples: bool = False, quiet: bool = True):
    """Run psql inside the db container over the local socket (so no password is needed).

    file      path inside the container (use f"{WS}/...")
    sql       a single statement, used when no file is given
    tuples    unaligned, '|'-separated rows without headers (easy to parse)
    """
    args = ["exec", "-T"]
    if workdir:
        args += ["-w", workdir]
    args += ["db", "psql", "-X", "-v", "ON_ERROR_STOP=1", "-U", user or cfg("POSTGRES_USER"), "-d", db]
    if quiet:
        args.append("-q")
    if tuples:
        args += ["-A", "-t", "-F", "|"]
    for key, value in (variables or {}).items():
        args += ["-v", f"{key}={value}"]
    if file:
        args += ["-f", file]
    elif sql is not None:
        args += ["-c", sql]
    return compose(*args, capture=capture, check=check)


def psql_value(db: str, sql: str, user: str | None = None) -> str:
    """A single value returned by a query."""
    return psql(db, sql=sql, user=user, capture=True, tuples=True).stdout.strip()


def wait_ready(timeout: int = 120) -> None:
    """Wait until PostgreSQL accepts queries (not just connections)."""
    started = time.time()
    while time.time() - started < timeout:
        ready = compose("exec", "-T", "db", "pg_isready", "-U", cfg("POSTGRES_USER"), "-d", "postgres",
                        check=False, capture=True)
        if ready.returncode == 0:
            # pg_isready can succeed during the image's temporary init server; confirm with a query.
            probe = compose("exec", "-T", "db", "psql", "-X", "-U", cfg("POSTGRES_USER"), "-d", "postgres",
                            "-tAc", "select 1", check=False, capture=True)
            if probe.returncode == 0 and probe.stdout.strip() == "1":
                return
        time.sleep(1)
    sys.exit("PostgreSQL did not become ready")


def db_exists(name: str) -> bool:
    """True if a database with this name exists on the server."""
    return psql_value("postgres", f"SELECT count(*) FROM pg_database WHERE datname = '{name}'") == "1"


# ============================================================================
# Phase 0 - infrastructure and the clinical source
# ============================================================================
def cmd_up(_args=None) -> None:
    """Start the PostgreSQL container and create the three roles."""
    log("starting PostgreSQL container")
    compose("up", "-d")
    wait_ready()
    psql("postgres", file=f"{WS}/sql/00_create_roles.sql", variables={
        "reader_user": cfg("CLINICAL_READER_USER"), "reader_pw": cfg("CLINICAL_READER_PASSWORD"),
        "etl_user": cfg("REPORTING_ETL_USER"), "etl_pw": cfg("REPORTING_ETL_PASSWORD"),
        "analyst_user": cfg("ANALYST_USER"), "analyst_pw": cfg("ANALYST_PASSWORD")})
    log(f"PostgreSQL {psql_value('postgres', 'SHOW server_version')} ready on localhost:{cfg('PG_PORT')}")


def cmd_down(args) -> None:
    """Stop the containers (--volumes also deletes the databases)."""
    compose("down", *(["-v"] if args.volumes else []))


def cmd_generate(args) -> None:
    """Grow the delivered sample with scale_up.py (factor 1 = the sample itself)."""
    if args.factor == 1:
        log(f"factor 1 = the sample as delivered ({RESOURCES}/data); nothing to generate")
        return
    sys.path.insert(0, str(ROOT))
    import scale_up  # noqa: E402  (lives in the project root)
    rc = scale_up.main(["--factor", str(args.factor)] + (["--force"] if getattr(args, "force", False) else []))
    if rc:
        sys.exit(rc)


def data_folder(factor: int) -> str:
    """Container folder holding data/*.csv for a scale (load.sql reads data/ relative to it)."""
    if factor == 1:
        return f"{WS}/{RESOURCES}"
    if not (ROOT / "build" / f"scale_x{factor}" / "data" / "manifest.json").exists():
        sys.exit(f"no data for factor {factor}: run  python scripts/healthtech.py generate --factor {factor}")
    return f"{WS}/build/scale_x{factor}"


def cmd_load_source(args) -> None:
    """(Re)create clinical_xN with the delivered schema.sql and load.sql, unchanged."""
    clinical, _ = db_names(args.factor)
    workdir = data_folder(args.factor)
    log(f"(re)creating {clinical} and loading the clinical extract (factor {args.factor})")
    psql("postgres", sql=f'DROP DATABASE IF EXISTS "{clinical}" WITH (FORCE)')
    psql("postgres", sql=f'CREATE DATABASE "{clinical}"')
    started = time.time()
    psql(clinical, file=f"{WS}/{RESOURCES}/schema.sql", workdir=workdir)
    out = psql(clinical, file=f"{WS}/{RESOURCES}/load.sql", workdir=workdir, capture=True, quiet=False)
    seconds = time.time() - started
    header = [f"Load of {clinical} (scale factor {args.factor}) on {dt.datetime.now():%Y-%m-%d %H:%M}",
              f"Data folder: {workdir.replace(WS + '/', '')}/data   (schema.sql and load.sql from {RESOURCES}/, unchanged)",
              f"Wall-clock time: {seconds:.0f} s", "", "Output of load.sql:", ""]
    write_evidence(f"00_load_{scale_label(args.factor)}.txt", "\n".join(header) + out.stdout)
    log(f"{clinical} loaded in {seconds:.0f}s")


def cmd_describe_schema(args) -> None:
    """Tables, columns, keys and indexes of the clinical schema (evidence/00_schema.txt)."""
    clinical, _ = db_names(args.factor)
    out = psql(clinical, file=f"{WS}/sql/diagnosis/00_describe_source_schema.sql",
               user=cfg("CLINICAL_READER_USER"), capture=True)
    write_evidence("00_schema.txt", f"Clinical schema as delivered (described from {clinical})\n\n" + out.stdout)


def cmd_fingerprint(args) -> Path:
    """Structure + content checksums + write counters of the clinical DB (before / after)."""
    clinical, _ = db_names(args.factor)
    out = psql(clinical, file=f"{WS}/sql/diagnosis/00_source_fingerprint.sql",
               user=cfg("CLINICAL_READER_USER"), capture=True).stdout
    return write_evidence(f"00_source_fingerprint_{scale_label(args.factor)}_{args.label}.txt", out)


# ============================================================================
# Phase 1-2 - diagnosis of the clinical schema as it is
# ============================================================================
def cmd_integrity_checks(args) -> None:
    """The 39 data-quality checks and the provider-history evidence, read-only."""
    clinical, _ = db_names(args.factor)
    reader, label = cfg("CLINICAL_READER_USER"), scale_label(args.factor)
    log(f"integrity checks on {clinical} (read-only)")
    out = psql(clinical, file=f"{WS}/sql/diagnosis/02_integrity_checks_report.sql", user=reader, capture=True)
    write_evidence(f"02_integrity_checks_{label}.txt", out.stdout)
    out = psql(clinical, file=f"{WS}/sql/diagnosis/03_provider_history_evidence.sql", user=reader, capture=True)
    write_evidence(f"02_provider_history_evidence_{label}.txt", out.stdout)


def run_questions(db: str, suite: Suite, factor: int) -> str:
    """Run the four questions of one suite and return their output, one section each."""
    sections = []
    for q in QUESTIONS:
        out = compose("exec", "-T", "db", "psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", "-U", cfg("POSTGRES_USER"),
                      "-d", db, capture=True, input_text=suite.query(q))
        sections.append(f"===== {q.title} ({suite.label}, {scale_label(factor)}) =====\n{out.stdout}")
    return "\n".join(sections)


def cmd_results(args) -> None:
    """Save the answers to the four questions as text.

    --part as-is : evidence/01_as_is_results_<scale>.txt (needs only the clinical DB)
    --part layer : evidence/02_readmission_definition_<scale>.txt and
                   evidence/03_layer_results_<scale>.txt (needs the reporting DB)
    """
    clinical, reporting = db_names(args.factor)
    label = scale_label(args.factor)
    if args.part in ("as-is", "all"):
        write_evidence(f"01_as_is_results_{label}.txt", run_questions(clinical, SUITES["as_is"], args.factor))
    if args.part in ("layer", "all"):
        waterfall = psql(reporting, file=f"{WS}/sql/reporting/analysis/readmission_definition_waterfall.sql",
                         capture=True).stdout
        write_evidence(f"02_readmission_definition_{label}.txt",
                       f"Readmission definition, step by step ({label})\n\n{waterfall}")
        answers = run_questions(reporting, SUITES["layer"], args.factor)
        reconcile = psql(reporting, file=f"{WS}/sql/reporting/analysis/reconcile_layer_with_as_is.sql",
                         capture=True).stdout
        write_evidence(f"03_layer_results_{label}.txt",
                       f"{answers}\n===== Reporting layer reconciled with the as-is answers ({label}) =====\n{reconcile}")


def cmd_diagnose(args) -> None:
    """Everything that must happen before the reporting layer exists."""
    cmd_generate(args)
    cmd_load_source(args)
    cmd_fingerprint(argparse.Namespace(factor=args.factor, label="before"))
    cmd_describe_schema(args)
    cmd_integrity_checks(args)
    cmd_results(argparse.Namespace(factor=args.factor, part="as-is"))
    if not getattr(args, "skip_timings", False):
        cmd_timings(argparse.Namespace(factor=args.factor, suite="as-is"))


# ============================================================================
# Phase 3 - the reporting layer
# ============================================================================
def build_layer(clinical: str, reporting: str) -> None:
    """(Re)create a reporting database fed from `clinical` and install every object in it."""
    etl = cfg("REPORTING_ETL_USER")
    log(f"(re)creating {reporting} (owner {etl}) and building the reporting layer")
    psql("postgres", sql=f'DROP DATABASE IF EXISTS "{reporting}" WITH (FORCE)')
    psql("postgres", sql=f'CREATE DATABASE "{reporting}" OWNER "{etl}"')
    # Foundation runs as superuser: extensions + the read-only link to the clinical DB.
    psql(reporting, file=f"{WS}/sql/reporting/ddl/01_foundation.sql", variables={
        "etl_user": etl, "reader_user": cfg("CLINICAL_READER_USER"),
        "reader_pw": cfg("CLINICAL_READER_PASSWORD"), "src_host": cfg("FDW_SOURCE_HOST"),
        "src_port": cfg("FDW_SOURCE_PORT"), "src_db": clinical, "fetch_size": cfg("FDW_FETCH_SIZE")})
    # Everything else is owned by the ETL role.
    for path in REPORTING_BUILD:
        psql(reporting, file=f"{WS}/{path}", user=etl, variables={
            "upgrade_date": cfg("SYSTEM_UPGRADE_DATE"),
            "readmission_window_days": cfg("READMISSION_WINDOW_DAYS")})
    psql(reporting, file=f"{WS}/sql/reporting/etl/90_grants.sql", user=etl,
         variables={"analyst_user": cfg("ANALYST_USER")})
    log(f"{reporting} built")


def cmd_build_layer(args) -> None:
    """Create the reporting database for one scale (drops and rebuilds it)."""
    clinical, reporting = db_names(args.factor)
    if not db_exists(clinical):
        sys.exit(f"{clinical} does not exist: run  diagnose  (or load-source) first")
    build_layer(clinical, reporting)


def cmd_refresh(args) -> int:
    """CALL etl.refresh() - the nightly job. Returns psql's exit code (0 = success)."""
    _, reporting = db_names(args.factor)
    inject = f", '{args.fail_step}'" if getattr(args, "fail_step", None) else ""
    log(f"refreshing {reporting}" + (f" (injected failure in {args.fail_step})" if inject else ""))
    started = time.time()
    result = psql(reporting, sql=f"CALL etl.refresh('{args.triggered_by}'{inject})",
                  user=cfg("REPORTING_ETL_USER"), check=False, capture=True)
    seconds = time.time() - started
    message = (result.stdout + result.stderr).strip()

    LOGS.mkdir(exist_ok=True)
    with open(LOGS / "refresh.log", "a", encoding="utf-8") as fh:
        fh.write(f"{dt.datetime.now().isoformat(timespec='seconds')} {reporting} rc={result.returncode} "
                 f"{seconds:.1f}s {message.replace(chr(10), ' ')}\n")

    if result.returncode == 0:
        steps = psql(reporting, sql="SELECT step, seconds FROM etl.run_step WHERE run_id = "
                     "(SELECT max(run_id) FROM etl.run_log) ORDER BY started_at",
                     capture=True, tuples=True).stdout.split()
        log(f"refresh succeeded in {seconds:.1f}s  (" + ", ".join(s.replace("|", " ") + "s" for s in steps) + ")")
    else:
        log(f"refresh FAILED after {seconds:.1f}s: {message}")
    return result.returncode


def health_rows(reporting: str) -> tuple[list[list[str]], int, str]:
    """Run etl.health_check(); return (rows, worst level 0-2, overall OK/WARN/FAIL)."""
    sql = (f"SELECT check_name, status, detail FROM etl.health_check("
           f"{cfg('HEALTH_MAX_REFRESH_AGE_HOURS')}, {cfg('HEALTH_MAX_DATA_LAG_DAYS')})")
    out = psql(reporting, sql=sql, user=cfg("ANALYST_USER"), capture=True, tuples=True).stdout
    rows = [line.split("|", 2) for line in out.splitlines() if line]
    level = {"OK": 0, "WARN": 1, "FAIL": 2}
    worst = max((level.get(r[1], 2) for r in rows), default=2)
    return rows, worst, {0: "OK", 1: "WARN", 2: "FAIL"}[worst]


def cmd_health(args) -> int:
    """The morning health check. Exit code 0 OK / 1 WARN / 2 FAIL (for Task Scheduler)."""
    _, reporting = db_names(args.factor)
    rows, worst, overall = health_rows(reporting)
    print(f"\nReporting layer health ({reporting}) at {dt.datetime.now():%Y-%m-%d %H:%M}: {overall}")
    for name, status, detail in rows:
        print(f"  [{status:<4}] {name:<20} {detail}")
    report = json.dumps({"checked_at": dt.datetime.now().isoformat(timespec="seconds"), "database": reporting,
                         "overall": overall,
                         "checks": [dict(zip(("check", "status", "detail"), r)) for r in rows]}, indent=2)
    LOGS.mkdir(exist_ok=True)
    (LOGS / f"health_{reporting}.json").write_text(report, encoding="utf-8")   # for monitoring tools
    write_evidence(f"05_health_check_{scale_label(args.factor)}.json", report)
    return worst


# ============================================================================
# Timings - one method for every suite (as-is, star schema, reporting layer)
# ============================================================================
TIME_RE = re.compile(r"^Time: ([0-9.]+) ms", re.M)


def restart_cold() -> bool:
    """Restart PostgreSQL (empties shared buffers) and drop the OS page cache.

    Dropping the page cache needs a privileged helper container. Returns False if
    that was not allowed (the timing is then recorded as 'os_cache_dropped: false').
    """
    compose("restart", "db", capture=True)
    dropped = subprocess.run(
        ["docker", "run", "--rm", "--privileged", cfg("POSTGRES_IMAGE"), "sh", "-c",
         "sync && echo 3 > /proc/sys/vm/drop_caches"], capture_output=True, text=True).returncode == 0
    wait_ready()
    return dropped


def timed_runs(db: str, sql: str, runs: int, user: str) -> list[float]:
    """Run a query `runs` times in ONE session and return psql's \\timing for each run (ms)."""
    body = sql
    script = "\\timing on\n\\o /dev/null\n" + "\n".join([body] * runs) + "\n"
    result = compose("exec", "-T", "db", "psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", "-U", user, "-d", db,
                     capture=True, input_text=script)
    times = [float(t) for t in TIME_RE.findall(result.stdout)]
    if len(times) != runs:
        sys.exit(f"expected {runs} timings, got {times}\n{result.stderr}")
    return times


def explain_buffers(db: str, sql: str, user: str) -> dict:
    """EXPLAIN (ANALYZE, BUFFERS): how much data the query reads and spills to temp files."""
    body = sql.strip().rstrip(";")
    body = "\n".join(line for line in body.splitlines() if not line.strip().startswith("--"))
    result = compose("exec", "-T", "db", "psql", "-X", "-q", "-A", "-t", "-U", user, "-d", db,
                     capture=True, input_text=f"EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) {body};\n")
    plan = json.loads(result.stdout)[0]
    top = plan["Plan"]
    blocks = top.get("Shared Hit Blocks", 0) + top.get("Shared Read Blocks", 0)
    return {"execution_ms": round(plan["Execution Time"], 1),
            "data_touched_mb": round(blocks * 8 / 1024, 1),
            "temp_written_mb": round(top.get("Temp Written Blocks", 0) * 8 / 1024, 1)}


def timing_meta(factor: int, clinical: str) -> dict:
    """Context recorded with every timing file: volume, server version, limits, settings."""
    settings = psql("postgres", capture=True, tuples=True, sql=(
        "SELECT name, setting || coalesce(unit, '') FROM pg_settings WHERE name IN "
        "('shared_buffers', 'work_mem', 'max_parallel_workers_per_gather', 'effective_cache_size')")).stdout
    return {"factor": factor,
            "encounters_in_source": int(psql_value(clinical, "SELECT count(*) FROM clinical.encounters")),
            "warm_runs": int(cfg("BENCH_WARM_RUNS")),
            "server": psql_value("postgres", "SHOW server_version"),
            "settings": dict(line.split("|") for line in settings.split()),
            "limits": {"cpus": cfg("DB_CPUS"), "memory": cfg("DB_MEMORY")},
            "measured_at": dt.datetime.now().isoformat(timespec="seconds")}


def cmd_timings(args) -> None:
    """Time the four questions: one cold run (after restart + OS cache drop), then N warm runs.

    --suite as-is : clinical schema as delivered  -> evidence/01_as_is_timings_<scale>.json
    --suite layer : reporting layer + star schema -> evidence/03_layer_timings_<scale>.json
    """
    clinical, reporting = db_names(args.factor)
    warm = int(cfg("BENCH_WARM_RUNS"))
    label = scale_label(args.factor)
    for suite_key in TIMING_GROUPS[args.suite]:
        suite = SUITES[suite_key]
        path = EVIDENCE / f"{suite.evidence}_{label}.json"
        results = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
        results["meta"] = timing_meta(args.factor, clinical)
        db, user = ((clinical, cfg("CLINICAL_READER_USER")) if suite.db_kind == "clinical"
                    else (reporting, cfg("ANALYST_USER")))
        results[suite_key] = {}
        for q in QUESTIONS:
            dropped = restart_cold()
            cold = timed_runs(db, suite.query(q), 1, user)[0]
            warms = timed_runs(db, suite.query(q), warm, user)
            entry = {"cold_ms": round(cold, 1), "warm_median_ms": round(statistics.median(warms), 1),
                     "warm_min_ms": round(min(warms), 1), "warm_max_ms": round(max(warms), 1),
                     "warm_runs_ms": [round(x, 1) for x in warms], "os_cache_dropped": dropped,
                     **explain_buffers(db, suite.query(q), user)}
            results[suite_key][q.key] = entry
            log(f"{label} {suite_key:<12} {q.key:<24} cold {cold:>9.1f} ms   warm median "
                f"{entry['warm_median_ms']:>9.1f} ms   reads {entry['data_touched_mb']} MB")
            EVIDENCE.mkdir(exist_ok=True)
            path.write_text(json.dumps(results, indent=2), encoding="utf-8")   # saved after every query
        log(f"evidence/{path.name} written")


# ============================================================================
# Contention - do reports on the clinical DB slow bedside reads?
# ============================================================================
def _probe_script(n: int, patient_ids: list[int], encounter_ids: list[int]) -> str:
    """Bedside-style reads, every 0.2 s: open one encounter by id; list one patient's encounters."""
    lines = ["\\timing on", "\\o /dev/null"]
    for i in range(n):
        lines.append(f"SELECT * FROM clinical.encounters WHERE encounter_id = {encounter_ids[i % len(encounter_ids)]};")
        lines.append(f"SELECT * FROM clinical.encounters WHERE patient_id = {patient_ids[i % len(patient_ids)]};")
        lines.append("SELECT pg_sleep(0.2);")
    return "\n".join(lines) + "\n"


def _analyst_session(db: str, user: str, queries: list[str]) -> subprocess.Popen:
    """One simulated analyst: re-runs the four questions back to back until killed."""
    body = "\n".join(queries)
    proc = subprocess.Popen(["docker", "compose", "exec", "-T", "db", "psql", "-X", "-q", "-U", user, "-d", db],
                            cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, text=True)
    proc.stdin.write("\\o /dev/null\n" + body * 200)   # far more work than the probe window needs
    proc.stdin.close()
    return proc


def cmd_contention(args) -> None:
    """Time bedside-style reads on the clinical DB while each reporting workload runs."""
    clinical, reporting = db_names(args.factor)
    reader, analyst = cfg("CLINICAL_READER_USER"), cfg("ANALYST_USER")
    sample = psql(clinical, user=reader, capture=True, tuples=True, sql=(
        "SELECT patient_id, encounter_id FROM clinical.encounters TABLESAMPLE SYSTEM (1) LIMIT 200")).stdout.split()
    patient_ids = [int(row.split("|")[0]) for row in sample]
    encounter_ids = [int(row.split("|")[1]) for row in sample]
    as_is_queries = [SUITES["as_is"].query(q) for q in QUESTIONS]
    layer_queries = [SUITES["layer"].query(q) for q in QUESTIONS]

    scenarios = [("idle server", None),
                 ("4 analysts on the clinical DB (today)", "as_is"),
                 ("4 analysts on the reporting layer (proposed)", "layer"),
                 ("nightly refresh running (02:00 window)", "refresh")]
    results = {}
    for name, workload in scenarios:
        restart_cold()
        compose("exec", "-T", "db", "psql", "-X", "-q", "-U", reader, "-d", clinical, capture=True,
                input_text=_probe_script(3, patient_ids, encounter_ids))   # warm the probe path once
        background: list[subprocess.Popen] = []
        if workload == "as_is":
            background = [_analyst_session(clinical, reader, as_is_queries) for _ in range(4)]
            time.sleep(2)
        elif workload == "layer":
            background = [_analyst_session(reporting, analyst, layer_queries) for _ in range(4)]
            time.sleep(2)
        elif workload == "refresh":
            background = [subprocess.Popen(["docker", "compose", "exec", "-T", "db", "psql", "-X", "-q", "-U",
                                            cfg("REPORTING_ETL_USER"), "-d", reporting, "-c",
                                            "CALL etl.refresh('contention_test')"], cwd=ROOT,
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)]
            time.sleep(1)

        probe = compose("exec", "-T", "db", "psql", "-X", "-q", "-U", reader, "-d", clinical, capture=True,
                        input_text=_probe_script(args.probes, patient_ids, encounter_ids))

        if workload == "refresh":
            background[0].wait()            # let the refresh finish cleanly
        else:
            for proc in background:
                if proc.poll() is None:
                    proc.kill()
            psql("postgres", capture=True, check=False, sql=(   # stop the analysts' server-side queries
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE pid <> pg_backend_pid() "
                "AND backend_type = 'client backend' AND state <> 'idle'"))

        times = [float(t) for t in TIME_RE.findall(probe.stdout)]
        open_one, patient_list = times[0::3], times[1::3]      # every third timing is the pg_sleep

        def pct(values: list[float], p: float) -> float:
            """Percentile p (0-100) of a list of timings."""
            return sorted(values)[min(len(values) - 1, int(round(p * (len(values) - 1))))]

        results[name] = {
            "open_one_encounter_ms": {"median": round(statistics.median(open_one), 2),
                                      "p95": round(pct(open_one, .95), 2), "max": round(max(open_one), 2)},
            "list_patient_encounters_ms": {"median": round(statistics.median(patient_list), 1),
                                           "p95": round(pct(patient_list, .95), 1),
                                           "max": round(max(patient_list), 1)},
            "probes": len(open_one)}
        r = results[name]
        log(f"{name:<46} open encounter median {r['open_one_encounter_ms']['median']} ms "
            f"p95 {r['open_one_encounter_ms']['p95']} | patient list median "
            f"{r['list_patient_encounters_ms']['median']} ms p95 {r['list_patient_encounters_ms']['p95']}")

    write_evidence(f"05_contention_{scale_label(args.factor)}.json", json.dumps(
        {"factor": args.factor, "measured_at": dt.datetime.now().isoformat(timespec="seconds"),
         "method": "bedside-style reads on the clinical DB (primary-key lookup of one encounter; one patient's "
                   "encounter list, which the source can only answer with a full scan) every 0.2 s, "
                   "measured with psql \\timing while each workload runs",
         "scenarios": results}, indent=2))


# ============================================================================
# Phase 4 - tests
# ============================================================================
MART_CHECKSUM_SQL = (
    "SELECT md5(string_agg(t, ',' ORDER BY t)) FROM ("
    "SELECT 'v' || x::text t FROM mart.specialty_month_volume x UNION ALL "
    "SELECT 'c' || (x.icd10_code, x.cpt_code, x.encounters, x.encounters_primary_dx, x.distinct_patients)::text "
    "FROM mart.dx_px_combination x UNION ALL "
    "SELECT 'r' || x::text FROM mart.readmission_specialty_month x UNION ALL "
    "SELECT 'm' || x::text FROM mart.revenue_specialty_month x UNION ALL "
    "SELECT 'p' || (provider_id, department_key, valid_from, valid_to)::text FROM dw.dim_provider) z")


def cmd_test(args) -> int:
    """All tests for one scale -> evidence/04_tests_<scale>.txt (format STATUS|test|detail)."""
    clinical, reporting = db_names(args.factor)
    etl, label = cfg("REPORTING_ETL_USER"), scale_label(args.factor)
    lines: list[str] = []

    def record(name: str, ok: bool, detail: str) -> None:
        """Store one test result and print it."""
        lines.append(f"{'PASS' if ok else 'FAIL'}|{name}|{detail}")
        log(f"{'PASS' if ok else 'FAIL'}  {name}: {detail}")

    def refresh(**kw) -> int:
        """Run one refresh of this scale (returns its exit code)."""
        return cmd_refresh(argparse.Namespace(factor=args.factor, fail_step=None, **kw))

    # The staging tables are UNLOGGED, so PostgreSQL empties them after an unclean
    # shutdown. Several assertions compare the warehouse with the last snapshot, so
    # refill staging with a normal refresh first if it is empty.
    if psql_value(reporting, "SELECT count(*) FROM stg.providers") == "0":
        log("staging is empty (server restarted uncleanly?): running a refresh before the tests")
        refresh(triggered_by="test_prepare")

    # 1. SQL assertions inside the reporting database (sql/reporting/tests/reporting_layer_tests.sql).
    out = psql(reporting, file=f"{WS}/sql/reporting/tests/reporting_layer_tests.sql", user=etl,
               capture=True, tuples=True, check=False)
    if out.returncode != 0:
        record("reporting_layer_tests.sql", False, out.stderr.strip()[:300])
    else:
        for line in out.stdout.splitlines():
            if line.count("|") >= 2:
                status, name, detail = line.split("|", 2)
                record(name, status == "PASS", detail)

    # 2. The refresh is idempotent: running it again gives identical summaries and history.
    before = psql_value(reporting, MART_CHECKSUM_SQL)
    rc = refresh(triggered_by="test_idempotency")
    after = psql_value(reporting, MART_CHECKSUM_SQL)
    record("refresh_idempotent", rc == 0 and before == after,
           f"mart + provider-history checksum before {before[:12]} / after second refresh {after[:12]}")

    # 3. A refresh that fails mid-load changes nothing, and the health check reports it.
    rc = cmd_refresh(argparse.Namespace(factor=args.factor, fail_step="load", triggered_by="test_failure"))
    after_fail = psql_value(reporting, MART_CHECKSUM_SQL)
    status = psql_value(reporting, "SELECT status FROM etl.run_log ORDER BY run_id DESC LIMIT 1")
    health = psql_value(reporting, "SELECT status FROM etl.v_health WHERE check_name = 'overall'")
    record("failed_refresh_is_atomic", rc != 0 and after_fail == before,
           f"injected failure mid-load: refresh rc={rc}, marts unchanged={after_fail == before}")
    record("failed_refresh_flagged_by_health", status == "failed" and health == "FAIL",
           f"last run status={status}, health overall={health}")
    refresh(triggered_by="test_restore")     # leave a clean, successful last run behind

    # 4. Logins: the extraction login cannot write; analysts cannot write or see patient names.
    attempt = psql(clinical, sql="CREATE TABLE clinical.should_fail(x int)", user=cfg("CLINICAL_READER_USER"),
                   check=False, capture=True)
    record("source_login_is_read_only", attempt.returncode != 0, first_error(attempt.stderr))
    attempt = psql(reporting, sql="DELETE FROM mart.revenue_specialty_month", user=cfg("ANALYST_USER"),
                   check=False, capture=True)
    record("analyst_login_is_read_only", attempt.returncode != 0, first_error(attempt.stderr))
    attempt = psql(reporting, sql="SELECT count(*) FROM stg.patients", user=cfg("ANALYST_USER"),
                   check=False, capture=True)
    record("analyst_cannot_read_patient_names", attempt.returncode != 0, first_error(attempt.stderr))

    # 5. The clinical database is byte-for-byte unchanged by everything above.
    before_file = EVIDENCE / f"00_source_fingerprint_{label}_before.txt"
    if before_file.exists():
        after_file = cmd_fingerprint(argparse.Namespace(factor=args.factor, label="after"))
        before = before_file.read_text(encoding="utf-8").splitlines()
        after = after_file.read_text(encoding="utf-8").splitlines()
        # Structure and content checksums must always match. The write counters must match
        # too, unless PostgreSQL reset them: an unclean restart zeroes every statistics
        # counter, so all-zero counters "after" cannot be compared and are reported as such.
        data_before = [line for line in before if not line.startswith("write_counters|")]
        data_after = [line for line in after if not line.startswith("write_counters|")]
        counters_after = next((line for line in after if line.startswith("write_counters|")), "")
        counters_reset = counters_after != "" and not re.search(r"(ins|upd|del)=[1-9]", counters_after)
        if before == after:
            record("clinical_source_untouched", True,
                   f"structure, content checksums and write counters identical to {before_file.name}")
        elif data_before == data_after and counters_reset:
            record("clinical_source_untouched", True,
                   f"structure and content checksums identical to {before_file.name}; write counters were "
                   "reset by a server restart, so they could not be compared this time")
        else:
            record("clinical_source_untouched", False, f"DIFFERENT from {before_file.name}")
    else:
        record("clinical_source_untouched", False, f"no {before_file.name}: run fingerprint --label before first")

    failed = sum(1 for line in lines if line.startswith("FAIL"))
    write_evidence(f"04_tests_{label}.txt", "\n".join(lines) + "\n")
    log(f"{len(lines) - failed} passed, {failed} failed")
    return 1 if failed else 0


def cmd_test_scale(args) -> int:
    """Cross-scale check: tiling multiplies every count by exactly the factor ratio."""
    low, high = args.factors
    ratio = high // low
    query = ("SELECT 'volume', sum(encounters) FROM mart.specialty_month_volume WHERE visit_type = 'all' UNION ALL "
             "SELECT 'patients', sum(distinct_patients) FROM mart.specialty_month_volume WHERE visit_type = 'all' UNION ALL "
             "SELECT 'index', sum(index_discharges) FROM mart.readmission_specialty_month UNION ALL "
             "SELECT 'readmits', sum(readmissions_unplanned) FROM mart.readmission_specialty_month UNION ALL "
             "SELECT 'combos', sum(encounters) FROM mart.dx_px_combination UNION ALL "
             "SELECT 'revenue', sum(gross_charges) FROM mart.revenue_specialty_month")

    def totals(factor: int) -> dict[str, str]:
        """Encounter, patient and revenue totals of one scale, used to compare scales."""
        out = psql(db_names(factor)[1], sql=query, capture=True, tuples=True).stdout
        return dict(line.split("|") for line in out.split())

    lo_totals, hi_totals = totals(low), totals(high)
    lines, all_ok = [], True
    for key, lo_value in lo_totals.items():
        ok = abs(float(hi_totals[key]) - ratio * float(lo_value)) < 0.005
        all_ok &= ok
        lines.append(f"{'PASS' if ok else 'FAIL'}|scale_{key}|{scale_label(low)}={lo_value} "
                     f"{scale_label(high)}={hi_totals[key]} (expected x{ratio})")
        log(lines[-1])
    write_evidence("04_tests_cross_scale.txt", "\n".join(lines) + "\n")
    return 0 if all_ok else 1


# ============================================================================
# The improvement - demonstrate the health monitor against planted source faults
# ============================================================================
# Faults are applied ONLY to a throwaway copy of the sample clinical DB
# (clinical_healthdemo), never to clinical_xN.
DEMO_SCENARIOS = [
    ("baseline", "Clean copy of the source, two normal refreshes", None),
    ("orphan_providers",
     "Front end starts writing an unknown provider id on 2% of encounters (silent: the load still succeeds)",
     "UPDATE clinical.encounters SET provider_id = 99999 WHERE encounter_id % 50 = 7"),
    ("duplicate_encounters",
     "Interface replays 6% of encounters as new records (above the 5% blocking threshold)",
     "INSERT INTO clinical.encounters SELECT encounter_id + 50000000, patient_id, provider_id, department_id, "
     "visit_type, admission_date, discharge_date, admission_source, discharge_disposition, specialty_id "
     "FROM clinical.encounters WHERE encounter_id % 50 IN (1, 2, 3)"),
    ("source_truncated",
     "Source copy half-restored: 35% of encounters missing (volume guard)",
     "DELETE FROM clinical.encounters WHERE encounter_id % 20 < 7"),
    ("restored", "Source repaired (fresh copy), next refresh", None),
]
# The checks that must show a given status in each scenario. source_data_lag is
# always WARN on the delivered extract (it ends 2026-08-31), so 'overall' is never OK.
DEMO_EXPECTED = {
    "baseline": {"last_refresh": "OK", "data_quality_rules": "OK", "data_quality_drift": "OK"},
    "orphan_providers": {"last_refresh": "OK", "data_quality_rules": "WARN", "data_quality_drift": "WARN"},
    "duplicate_encounters": {"last_refresh": "FAIL"},
    "source_truncated": {"last_refresh": "FAIL"},
    "restored": {"last_refresh": "OK", "reconciliation": "OK"},
}


def cmd_health_demo(_args=None) -> int:
    """Plant real source faults in a throwaway copy and check the health monitor's verdict for each."""
    template, _ = db_names(1)
    clinical = f"{cfg('CLINICAL_DB_PREFIX')}_healthdemo"
    reporting = f"{cfg('REPORTING_DB_PREFIX')}_healthdemo"
    etl = cfg("REPORTING_ETL_USER")
    if not db_exists(template):
        cmd_load_source(argparse.Namespace(factor=1))

    def fresh_copy() -> None:
        """Recreate the throwaway clinical copy from the clean template."""
        psql("postgres", sql=f'DROP DATABASE IF EXISTS "{clinical}" WITH (FORCE)')
        psql("postgres", sql=f'CREATE DATABASE "{clinical}" TEMPLATE "{template}"')

    def refresh(label: str) -> tuple[int, str]:
        """Run a refresh of the demo database; return (exit code, message)."""
        result = psql(reporting, sql=f"CALL etl.refresh('{label}')", user=etl, check=False, capture=True)
        return result.returncode, first_error(result.stdout + result.stderr) if result.returncode else "succeeded"

    def served_numbers() -> str:
        """What an analyst would see right now: total encounters and gross charges."""
        return psql_value(reporting, "SELECT sum(encounters) || ' encounters / ' || "
                          "(SELECT sum(gross_charges) FROM mart.revenue_specialty_month) || ' gross charges' "
                          "FROM mart.specialty_month_volume WHERE visit_type = 'all'")

    out = [f"Health monitor demonstration ({dt.datetime.now():%Y-%m-%d %H:%M}). Faults are planted in "
           f"{clinical}, a copy of {template}; the clinical databases themselves are not modified.\n"]
    log(f"health demo: building {clinical} / {reporting}")
    fresh_copy()
    build_layer(clinical, reporting)
    unexpected = 0
    for name, description, fault in DEMO_SCENARIOS:
        if name in ("duplicate_encounters", "source_truncated", "restored"):
            fresh_copy()                         # each blocking fault starts from a clean copy
        if fault:
            psql(clinical, sql=fault)
        before = served_numbers()
        rc, message = refresh(name)
        if name == "baseline":
            rc, message = refresh(name)          # a second run, so drift has something to compare with
        after = served_numbers()
        rows, _, overall = health_rows(reporting)
        got = {row[0]: row[1] for row in rows}
        ok = all(got.get(k) == v for k, v in DEMO_EXPECTED[name].items()) and (rc == 0 or before == after)
        unexpected += 0 if ok else 1
        log(f"health demo [{name}] refresh: {message[:110]}  -> health {overall}")

        out.append(f"=== {name}: {description}")
        if fault:
            out.append(f"    planted fault: {fault}")
        out.append(f"    refresh: {'OK' if rc == 0 else 'FAILED'} - {message}")
        out.append(f"    served numbers before: {before}")
        out.append(f"    served numbers after:  {after}" + ("   (unchanged: failed refresh rolled back)" if rc else ""))
        expected = ", ".join(f"{k}={v}" for k, v in DEMO_EXPECTED[name].items())
        out.append(f"    health overall: {overall}   expected {expected}: {'PASS' if ok else 'FAIL'}")
        out += [f"      [{status:<4}] {check:<20} {detail}" for check, status, detail in rows]
        out.append("")

    write_evidence("05_health_monitor_demo.txt", "\n".join(out))
    psql("postgres", sql=f'DROP DATABASE IF EXISTS "{reporting}" WITH (FORCE)')
    psql("postgres", sql=f'DROP DATABASE IF EXISTS "{clinical}" WITH (FORCE)')
    log("health demo: all scenarios as expected" if not unexpected else f"health demo: {unexpected} unexpected")
    return 1 if unexpected else 0


# ============================================================================
# Reporting - docs/measurement-report.md (generated from evidence/)
# ============================================================================
def fmt_ms(ms: float) -> str:
    """Format milliseconds as ms, s or min for the report."""
    if ms >= 60000:
        return f"{ms / 60000:.1f} min"
    if ms >= 1000:
        return f"{ms / 1000:.2f} s"
    return f"{ms:.1f} ms"


def scales_with_timings() -> list[int]:
    """Scale factors that have both timing files, in ascending order."""
    factors = []
    for path in EVIDENCE.glob("01_as_is_timings_*.json"):
        label = path.stem.rsplit("_", 1)[1]
        factor = 1 if label == "sample" else int(label[1:])
        if (EVIDENCE / f"03_layer_timings_{label}.json").exists():
            factors.append(factor)
    return sorted(factors)


def refresh_runs(factor: int) -> list[float]:
    """Durations (s) of every successful refresh of one reporting DB (initial, scheduled and test runs)."""
    _, reporting = db_names(factor)
    if not db_exists(reporting):
        return []
    out = psql(reporting, capture=True, tuples=True, sql=(
        "SELECT round(extract(epoch FROM finished_at - started_at)::numeric, 1) FROM etl.run_log "
        "WHERE status = 'succeeded' ORDER BY run_id")).stdout
    return [float(v) for v in out.split()]


def p95(values: list[float]) -> float:
    """95th percentile, linear interpolation between closest ranks (inclusive method)."""
    if len(values) == 1:
        return values[0]
    return statistics.quantiles(values, n=20, method="inclusive")[18]


def cmd_report(_args=None) -> None:
    """Write docs/measurement-report.md (the approved measurement-report template) from evidence/.

    Every figure comes from a file in evidence/ or from etl.run_log; nothing is typed in by hand.
    """
    budget = float(cfg("LATENCY_BUDGET_MS"))
    warm_runs = int(cfg("BENCH_WARM_RUNS"))
    factors = scales_with_timings()
    if not factors:
        sys.exit("no timing evidence yet: run the timings command first")
    timings = {}
    for factor in factors:
        label = scale_label(factor)
        as_is = json.loads((EVIDENCE / f"01_as_is_timings_{label}.json").read_text(encoding="utf-8"))
        layer = json.loads((EVIDENCE / f"03_layer_timings_{label}.json").read_text(encoding="utf-8"))
        timings[factor] = {"meta": as_is["meta"], "layer_meta": layer["meta"], "as_is": as_is.get("as_is", {}),
                           "star_schema": layer.get("star_schema", {}), "layer": layer.get("layer", {})}
    top = max(factors)
    meta = timings[top]["meta"]
    suite_names = {"as_is": "clinical schema as-is", "star_schema": "star schema only", "layer": "reporting layer"}

    md = ["# Query latency and refresh duration report", "",
          f"*Generated from `evidence/` by `python scripts/healthtech.py report` on {dt.date.today()}. "
          "Do not edit by hand: re-run the command instead.*", "",
          "## Target", "",
          f"* **Leadership questions:** each of the four questions answers within **{fmt_ms(budget)}**, "
          f"including the cold run. It is applied at every scale measured; the commitment is at {scale_label(top)} ({timings[top]['meta']['encounters_in_source']:,} encounters, "
          "three times the default scale). Setting: `LATENCY_BUDGET_MS` in `.env`.",
          "* **Nightly refresh:** finishes before the 06:30 health check when started at 02:00 (a 4.5-hour window).",
          "* **Bedside reads on the clinical database:** no fixed number was set. The aim is that reporting "
          "no longer slows them; the contention scenarios below measure it.", "",
          "## Method", "",
          f"* **Hardware / container:** PostgreSQL {meta['server']} in Docker, limited to {meta['limits']['cpus']} CPUs and "
          f"{meta['limits']['memory'].upper().replace('G', ' GB')} RAM (`docker-compose.yml`), `shm_size` 256 MB, default settings "
          f"({', '.join(f'{k}={v}' for k, v in meta['settings'].items())}).",
          "* **What was timed, from which event to which event:** each question's SQL file run through psql with "
          "`\\timing`, from the client sending the query to the last row received (result discarded). "
          "As-is SQL: `sql/diagnosis/01_as_is_questions.sql`; star schema: "
          "`sql/reporting/questions/four_questions_star_schema.sql`; reporting layer: "
          "`sql/reporting/questions/four_questions_layer.sql` (one section per question, timed separately). "
          "The refresh is timed by the database itself, from the `etl.run_log` row being written to the run being "
          "marked succeeded (`finished_at - started_at`), over every successful run in `etl.run_log` (initial, test and contention runs: each is a full refresh). Contention: bedside-style "
          "reads on the clinical database every 0.2 s while each workload runs (`scripts/healthtech.py contention`).",
          f"* **Runs, warm or cold, and which figure is reported:** per question, PostgreSQL is restarted and the OS page "
          f"cache dropped, then 1 cold run and {warm_runs} warm runs in one session. **Median** = median of the "
          f"{warm_runs} warm runs. **p95** and **Worst** are over all {warm_runs + 1} runs (cold included), so Worst is "
          "normally the cold run. **Target met?** compares Worst with the target, so the cold run must also fit. "
          "`EXPLAIN (ANALYZE, BUFFERS)` adds the data read and temporary files written.",
          "* **How to reproduce:** `python scripts/healthtech.py timings --factor 4 --suite all` (and `--factor 12`), "
          "`python scripts/healthtech.py contention --factor 12`, then `python scripts/healthtech.py report`. "
          "On Windows, the same commands through `.\\scripts\\healthtech.ps1`.", "",
          "## Results", "",
          "| Scenario | Runs | Median | p95 | Worst | Target met? |", "|---|---:|---:|---:|---:|:---:|"]
    for factor in factors:
        for suite in ("as_is", "star_schema", "layer"):
            for q in QUESTIONS:
                r = timings[factor][suite].get(q.key)
                if not r:
                    continue
                runs = [r["cold_ms"], *r["warm_runs_ms"]]
                worst = max(runs)
                md.append(f"| {scale_label(factor)} · {q.title} · {suite_names[suite]} | 1 cold + {len(r['warm_runs_ms'])} warm | "
                          f"{fmt_ms(r['warm_median_ms'])} | {fmt_ms(p95(runs))} | {fmt_ms(worst)} | "
                          f"{'yes' if worst <= budget else '**no**'} |")
    for factor in factors:
        runs = refresh_runs(factor)
        if runs:
            worst = max(runs)
            md.append(f"| {scale_label(factor)} · nightly refresh (extract, validate, load) | {len(runs)} | "
                      f"{statistics.median(runs):.1f} s | {p95(runs):.1f} s | {worst:.1f} s | "
                      f"{'yes' if worst <= 4.5 * 3600 else '**no**'} |")
    contention = {}
    for path in sorted(EVIDENCE.glob("05_contention_*.json")):
        data = json.loads(path.read_text(encoding="utf-8"))
        contention[data["factor"]] = data
        for name, sc in data["scenarios"].items():
            for key, what in (("list_patient_encounters_ms", "list one patient's encounters"),
                              ("open_one_encounter_ms", "open one encounter")):
                v = sc[key]
                md.append(f"| {scale_label(data['factor'])} · bedside read: {what} · {name} | {sc['probes']} | "
                          f"{v['median']} ms | {v['p95']} ms | {v['max']} ms | no target set |")
    md.append("")

    md += ["## Before / after", "",
           "Before = the clinical schema as delivered; after = the reporting layer. Cold / warm median.", "",
           "| Query / stage | Before | After | Change |", "|---|---:|---:|---:|"]
    for factor in factors:
        for q in QUESTIONS:
            b, a = timings[factor]["as_is"].get(q.key), timings[factor]["layer"].get(q.key)
            if not (b and a):
                continue
            md.append(f"| {scale_label(factor)} · {q.title} | {fmt_ms(b['cold_ms'])} / {fmt_ms(b['warm_median_ms'])} | "
                      f"{fmt_ms(a['cold_ms'])} / {fmt_ms(a['warm_median_ms'])} | "
                      f"{b['cold_ms'] / a['cold_ms']:,.0f}× / {b['warm_median_ms'] / a['warm_median_ms']:,.0f}× faster |")
            md.append(f"| {scale_label(factor)} · {q.title}: data read + temp files | "
                      f"{b['data_touched_mb']} + {b['temp_written_mb']} MB | {a['data_touched_mb']} + {a['temp_written_mb']} MB | "
                      f"{(b['data_touched_mb'] + b['temp_written_mb']) - (a['data_touched_mb'] + a['temp_written_mb']):,.1f} MB less |")
    for factor, data in contention.items():
        sc = data["scenarios"]
        before = next(v for k, v in sc.items() if "clinical" in k)
        after = next(v for k, v in sc.items() if "reporting layer" in k)
        for key, what in (("list_patient_encounters_ms", "list one patient's encounters"),
                          ("open_one_encounter_ms", "open one encounter")):
            b, a = before[key], after[key]
            md.append(f"| {scale_label(factor)} · bedside read while 4 analysts report: {what} (median / p95) | "
                      f"{b['median']} / {b['p95']} ms | {a['median']} / {a['p95']} ms | "
                      f"{b['p95'] / a['p95']:.1f}× lower p95 |")
    md.append("")

    test_files = sorted(EVIDENCE.glob("04_tests_*.txt"))
    tests = []
    for path in test_files:
        text = path.read_text(encoding="utf-8").splitlines()
        tests.append(f"`{path.name}` {sum(l.startswith('PASS') for l in text)} passed / "
                     f"{sum(l.startswith('FAIL') for l in text)} failed")
    md += ["## Caveats", "",
           f"* **Small test server.** {meta['limits']['cpus']} CPUs and {meta['limits']['memory'].upper().replace('G', ' GB')} RAM with default settings, "
           "standing in for modest existing infrastructure. Absolute times on production hardware will differ; "
           "the ratios and the data read per question are the more portable figures.",
           "* **The forty-minute production timings were not reproduced.** The as-is questions take seconds here. "
           "The case for the layer rests on the data each question reads, the temporary files it writes, and the "
           "contention scenarios, not on matching the production figure.",
           "* **Synthetic, tiled data.** `scale_up.py` copies the delivered sample, so the data's distribution is "
           "identical at every scale. Real growth may be less uniform.",
           f"* **Few runs.** p95 over {warm_runs + 1} runs is close to the worst run and is reported because the "
           "template asks for it; read it as a range, not a percentile of many observations. Contention p95s are "
           "over 60 probes per scenario.",
           "* **Client round-trip timing.** psql `\\timing` includes sending the result to the client inside the "
           "container; no network latency to a dashboard tool is included.",
           "* **Not tested:** ten times today's volume, many simultaneous dashboard users, production hardware, and "
           "analyst wait time while the nightly load holds its table locks (up to the load duration).",
           "* **Re-use of evidence after reorganising the folders.** The 4× and 12× timing files were produced "
           "before the project was reorganised and only renamed; the SQL that produced them changed only in "
           "comments and paths (see `docs/working-notes.md`).",
           "* **Correctness is tested separately from speed:** " + "; ".join(tests) + ".", ""]

    DOCS.mkdir(exist_ok=True)
    (DOCS / "measurement-report.md").write_text("\n".join(md), encoding="utf-8")
    log("docs/measurement-report.md written")


def cmd_memo_docx(_args=None) -> int:
    """Rebuild docs/client_memo.docx from its markdown (needs pandoc on PATH)."""
    if shutil.which("pandoc") is None:
        log("pandoc not found: install it from https://pandoc.org to rebuild the .docx")
        return 1
    subprocess.run(["pandoc", "docs/client_memo.md",
                    "--reference-doc=scripts/templates/memo_reference.docx",
                    "-o", "docs/client_memo.docx"], cwd=ROOT, check=True)
    log("docs/client_memo.docx written")
    return 0


def cmd_psql(args) -> None:
    """Interactive psql inside the container."""
    subprocess.run(["docker", "compose", "exec", "db", "psql", "-U", args.user or cfg("POSTGRES_USER"),
                    "-d", args.db], cwd=ROOT)


# ============================================================================
# Everything, end to end
# ============================================================================
def cmd_all(args) -> None:
    """Run every phase end to end for each scale (diagnose, build, refresh, time, test, report)."""
    default = int(cfg("DEFAULT_SCALE_FACTOR"))
    factors = args.factors or [default, 3 * default]
    cmd_up()
    failures = 0
    for factor in factors:
        base = argparse.Namespace(factor=factor, force=False, skip_timings=args.skip_timings)
        cmd_diagnose(base)                                                   # phases 0-2
        cmd_build_layer(base)                                                # phase 3
        if cmd_refresh(argparse.Namespace(factor=factor, fail_step=None, triggered_by="initial_load")) != 0:
            sys.exit("initial refresh failed")
        cmd_results(argparse.Namespace(factor=factor, part="layer"))
        if not args.skip_timings:
            cmd_timings(argparse.Namespace(factor=factor, suite="layer"))
        failures += cmd_test(base)                                           # phase 4
        cmd_health(base)
    if len(factors) == 2:
        failures += cmd_test_scale(argparse.Namespace(factors=factors))
    if not args.skip_timings:
        cmd_report()
    log("ALL DONE" + ("" if not failures else f" - {failures} test group(s) FAILED"))
    sys.exit(1 if failures else 0)


# ============================================================================
# Command line
# ============================================================================
def main() -> None:
    """Parse the command line and run the chosen command."""
    global ENV
    ENV = load_env()
    if shutil.which("docker") is None:
        sys.exit("docker not found on PATH (install Docker Desktop and make sure it is running)")
    parser = argparse.ArgumentParser(description="HealthTech reporting layer: every task, one entry point.")
    sub = parser.add_subparsers(dest="cmd", required=True, metavar="command")
    default_factor = int(ENV.get("DEFAULT_SCALE_FACTOR", "4"))

    def add(name, fn, help_text, factor=True):
        """Register one sub-command with the argument parser."""
        p = sub.add_parser(name, help=help_text, description=help_text)
        if factor:
            p.add_argument("--factor", type=int, default=default_factor,
                           help=f"scale factor (1 = delivered sample; default {default_factor})")
        p.set_defaults(fn=fn)
        return p

    # end to end
    p = add("all", cmd_all, "everything, end to end, at the default scale and 3x it", factor=False)
    p.add_argument("--factors", type=int, nargs="*", help="override the scales, e.g. --factors 1")
    p.add_argument("--skip-timings", action="store_true", help="skip the (slow) timing runs")
    # infrastructure
    add("up", cmd_up, "start PostgreSQL and create the roles", factor=False)
    p = add("down", cmd_down, "stop PostgreSQL", factor=False)
    p.add_argument("--volumes", action="store_true", help="also delete all databases")
    # diagnosis
    p = add("diagnose", cmd_diagnose, "load the clinical DB, describe it, answer the questions as-is, time them")
    p.add_argument("--skip-timings", action="store_true")
    p = add("generate", cmd_generate, "scale the sample with scale_up.py")
    p.add_argument("--force", action="store_true", help="regenerate even if the files exist")
    add("load-source", cmd_load_source, "create the clinical DB with the delivered schema.sql and load.sql")
    add("describe-schema", cmd_describe_schema, "tables, columns, keys and indexes of the clinical schema")
    p = add("fingerprint", cmd_fingerprint, "fingerprint the clinical DB (proves it is never changed)")
    p.add_argument("--label", default="before", choices=["before", "after"])
    add("integrity-checks", cmd_integrity_checks, "the 39 data-quality checks + provider-history evidence")
    p = add("results", cmd_results, "save the answers to the four questions as text")
    p.add_argument("--part", choices=["as-is", "layer", "all"], default="all")
    p = add("timings", cmd_timings, "time the four questions (cold + warm)")
    p.add_argument("--suite", choices=list(TIMING_GROUPS), default="all")
    # reporting layer
    add("build-layer", cmd_build_layer, "create the reporting database and everything in it")
    p = add("refresh", cmd_refresh, "the nightly refresh: extract, validate, load")
    p.add_argument("--fail-step", choices=["extract", "validate", "load"], help="tests only: inject a failure")
    p.add_argument("--triggered-by", default="scheduled")
    add("health", cmd_health, "morning health check (exit code 0 OK / 1 WARN / 2 FAIL)")
    # tests and measurements
    add("test", cmd_test, "all tests for one scale")
    p = add("test-scale", cmd_test_scale, "compare two scales (counts must scale exactly)", factor=False)
    p.add_argument("--factors", type=int, nargs=2, default=[default_factor, 3 * default_factor])
    p = add("contention", cmd_contention, "bedside read latency on the clinical DB under each workload")
    p.add_argument("--probes", type=int, default=60)
    add("health-demo", cmd_health_demo, "planted source faults vs the health check (on a copy)", factor=False)
    add("report", cmd_report, "write docs/measurement-report.md from evidence/", factor=False)
    add("memo-docx", cmd_memo_docx, "rebuild the client memo .docx (needs pandoc)", factor=False)
    # utilities
    p = add("psql", cmd_psql, "interactive psql inside the container", factor=False)
    p.add_argument("--db", default="postgres")
    p.add_argument("--user")

    args = parser.parse_args()
    rc = args.fn(args)
    if isinstance(rc, int):
        sys.exit(rc)


if __name__ == "__main__":
    main()
