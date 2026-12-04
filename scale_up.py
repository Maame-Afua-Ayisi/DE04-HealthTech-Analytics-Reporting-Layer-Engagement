#!/usr/bin/env python3
"""
scale_up.py - grow the HealthTech clinical extract to a size where a slow
design actually shows, keeping the same structure and the same kinds of
problems.

How it scales (deterministic "tiling")
--------------------------------------
The sample is copied FACTOR times. Copy k (k = 0 .. FACTOR-1) is the sample
with every transactional key shifted into its own id range:

    patients.patient_id        + k * 1,000,000
    encounters.encounter_id    + k * 10,000,000   (patient_id shifted as above)
    diagnoses / procedures / billing ids and encounter_id + k * 10,000,000

Reference tables (specialties, departments, providers) are NOT copied: the
network still has a few hundred providers, they just see more patients.

Because every foreign key is shifted by the same offset, everything that
makes the data "messy" is reproduced in every copy and in the same
proportion: orphan patient / provider / encounter references stay orphans,
duplicate patients stay duplicates of each other (and never of another
copy), duplicate encounters and billing rows are duplicated, the
department column is still empty before the system upgrade, provider
transfers still show up in the same months, ICD-10 codes are still typed
two ways, and so on. Dates are not changed.

To stop copies of the same person from looking like duplicates of each
other, copy k >= 1 gets a double-barrelled surname (e.g. "Mensah-Owusu"),
written in the same letter case and with the same stray whitespace as the
original, so the name-quality problems survive too.

A useful side effect: every count in the four reports grows by exactly
FACTOR and every rate stays identical. tests/ uses that as a correctness
check across scales.

Usage
-----
    python scale_up.py                 # factor from .env DEFAULT_SCALE_FACTOR (4)
    python scale_up.py --factor 12     # 3x the default
    python scale_up.py --factor 4 --src M04_Resources/data --out build/scale_x4/data

Only the Python standard library is used.
"""
from __future__ import annotations

import argparse
import csv
import json
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent

PATIENT_OFFSET = 1_000_000
TXN_OFFSET = 10_000_000

# Surnames used to build double-barrelled names for copies k >= 1.
SURNAME_POOL = [
    "Owusu", "Mensah", "Boateng", "Asante", "Osei", "Agyeman", "Darko",
    "Ofori", "Antwi", "Sarpong", "Larbi", "Bonsu", "Amoah", "Frimpong",
    "Yeboah", "Appiah", "Bediako", "Quaye", "Tetteh", "Nkansah",
]

REFERENCE_TABLES = ["specialties", "departments", "providers"]

# table -> (id column, {column: offset kind})
TXN_TABLES = {
    "encounters": ("encounter_id", {"encounter_id": "txn", "patient_id": "patient"}),
    "diagnoses": ("diagnosis_id", {"diagnosis_id": "txn", "encounter_id": "txn"}),
    "procedures": ("procedure_id", {"procedure_id": "txn", "encounter_id": "txn"}),
    "billing": ("billing_id", {"billing_id": "txn", "encounter_id": "txn"}),
}


def read_env_default_factor() -> int:
    """DEFAULT_SCALE_FACTOR from .env (or .env.example), falling back to 4."""
    for name in (".env", ".env.example"):
        p = ROOT / name
        if p.exists():
            for line in p.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if line.startswith("DEFAULT_SCALE_FACTOR="):
                    try:
                        return int(line.split("=", 1)[1].strip())
                    except ValueError:
                        pass
    return 4


def surname_suffix(k: int) -> str:
    """Unique suffix for copy k >= 1 (unique up to len(pool)**2 copies)."""
    n = len(SURNAME_POOL)
    i = k - 1
    s = SURNAME_POOL[i % n]
    if i >= n:
        s += "-" + SURNAME_POOL[(i // n) % n]
    return s


def barrel(last_name: str, k: int) -> str:
    """'Mensah' -> 'Mensah-Owusu', keeping case style and stray whitespace."""
    if k == 0 or last_name == "":
        return last_name
    core = last_name.strip()
    lead = last_name[: len(last_name) - len(last_name.lstrip())]
    trail = last_name[len(last_name.rstrip()):]
    suffix = surname_suffix(k)
    if core.isupper():
        suffix = suffix.upper()
    elif core.islower():
        suffix = suffix.lower()
    return f"{lead}{core}-{suffix}{trail}"


def shift(value: str, offset: int) -> str:
    """Shift an integer key; empty strings (SQL NULL) stay empty."""
    if value == "":
        return value
    return str(int(value) + offset)


def copy_reference(src: Path, out: Path, table: str) -> int:
    data = (src / f"{table}.csv").read_bytes()
    (out / f"{table}.csv").write_bytes(data)
    return max(data.count(b"\n") - 1, 0)


def scale_patients(src: Path, out: Path, factor: int) -> int:
    with open(src / "patients.csv", newline="", encoding="utf-8") as f:
        reader = csv.reader(f)
        header = next(reader)
        rows = list(reader)
    pid = header.index("patient_id")
    ln = header.index("last_name")
    n = 0
    with open(out / "patients.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(header)
        for k in range(factor):
            off = k * PATIENT_OFFSET
            for r in rows:
                r2 = list(r)
                r2[pid] = shift(r[pid], off)
                r2[ln] = barrel(r[ln], k)
                w.writerow(r2)
                n += 1
    return n


def scale_txn(src: Path, out: Path, table: str, factor: int) -> int:
    _, cols = TXN_TABLES[table]
    with open(src / f"{table}.csv", newline="", encoding="utf-8") as f:
        reader = csv.reader(f)
        header = next(reader)
        rows = list(reader)
    idx = {header.index(c): kind for c, kind in cols.items()}
    n = 0
    with open(out / f"{table}.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(header)
        for k in range(factor):
            offs = {"txn": k * TXN_OFFSET, "patient": k * PATIENT_OFFSET}
            for r in rows:
                if k:
                    r = list(r)
                    for i, kind in idx.items():
                        r[i] = shift(r[i], offs[kind])
                w.writerow(r)
                n += 1
    return n


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--factor", type=int, default=None,
                    help="scale factor (default: DEFAULT_SCALE_FACTOR in .env, else 4)")
    ap.add_argument("--src", type=Path, default=ROOT / "M04_Resources" / "data")
    ap.add_argument("--out", type=Path, default=None,
                    help="output folder (default build/scale_x<factor>/data)")
    ap.add_argument("--force", action="store_true", help="regenerate even if present")
    args = ap.parse_args(argv)

    factor = args.factor or read_env_default_factor()
    if factor < 1 or factor > 99:
        ap.error("factor must be between 1 and 99")
    out = args.out or (ROOT / "build" / f"scale_x{factor}" / "data")
    manifest_path = out / "manifest.json"
    if manifest_path.exists() and not args.force:
        print(f"[scale_up] {out} already generated (use --force to redo)")
        return 0
    out.mkdir(parents=True, exist_ok=True)

    t0 = time.time()
    counts: dict[str, int] = {}
    for t in REFERENCE_TABLES:
        counts[t] = copy_reference(args.src, out, t)
    counts["patients"] = scale_patients(args.src, out, factor)
    for t in TXN_TABLES:
        counts[t] = scale_txn(args.src, out, t, factor)
        print(f"[scale_up] {t:<12} {counts[t]:>10,} rows")

    manifest = {
        "factor": factor,
        "source": str(args.src.relative_to(ROOT) if args.src.is_relative_to(ROOT) else args.src),
        "method": "deterministic tiling; see scale_up.py docstring",
        "row_counts": counts,
        "seconds": round(time.time() - t0, 1),
    }
    manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    print(f"[scale_up] factor {factor} written to {out} in {manifest['seconds']}s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
