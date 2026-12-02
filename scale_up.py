#!/usr/bin/env python3
"""Grow the HealthTech sample CSVs to a size where a slow design shows.

Each copy of the data gets its own patients, encounters, diagnoses, procedures
and billing rows (IDs shifted by copy * STRIDE). Providers, departments and
specialties are shared across copies (a few hundred providers, as in the brief).

Rows are copied verbatim, so every kind of mess in the sample (nulls, bad
codes, free-text sex, orphans, duplicates, open encounters) is reproduced at
scale. Foreign keys are shifted by the same stride as the table they point to,
so an orphan stays an orphan and a valid link stays valid.

Usage:
    python scale_up.py                 # default factor (4)  -> scaled_x4/
    python scale_up.py --factor 12     # 3x the default      -> scaled_x12/
Then: cd scaled_x4 && psql "$DATABASE_URL" -f schema.sql -f load.sql
"""
import argparse, csv, os, shutil, sys
import pandas as pd

DEFAULT_FACTOR = 4
STRIDE = 10_000_000          # larger than any ID in the sample (max ~8.2M)

# table -> (columns to shift, shared?)
SHIFT = {
    "patients":   ["patient_id"],
    "encounters": ["encounter_id", "patient_id"],
    "diagnoses":  ["diagnosis_id", "encounter_id"],
    "procedures": ["procedure_id", "encounter_id"],
    "billing":    ["billing_id", "encounter_id"],
}
SHARED = ["specialties", "departments", "providers"]


def read(path):
    return pd.read_csv(path, dtype=str, keep_default_na=False)


def shift(df, cols, offset):
    out = df.copy()
    for c in cols:
        num = pd.to_numeric(out[c], errors="coerce")   # blank/garbage stays as-is
        ok = num.notna()
        out.loc[ok, c] = (num[ok].astype("int64") + offset).astype(str)
    return out


def write(df, path, first):
    df.to_csv(path, mode="w" if first else "a", header=first, index=False,
              quoting=csv.QUOTE_MINIMAL, lineterminator="\r\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--factor", type=int, default=DEFAULT_FACTOR,
                    help=f"number of copies of the sample (default {DEFAULT_FACTOR})")
    ap.add_argument("--src", default="M04_Resources/data")
    ap.add_argument("--out", default=None, help="default: scaled_x<factor>")
    a = ap.parse_args()
    if a.factor < 1:
        sys.exit("factor must be >= 1")
    out = a.out or f"scaled_x{a.factor}"
    os.makedirs(f"{out}/data", exist_ok=True)
    for f in ("schema.sql", "load.sql"):          # so load.sql's data/ paths just work
        shutil.copy(os.path.join(os.path.dirname(a.src.rstrip("/")), f), out)

    for t in SHARED:
        read(f"{a.src}/{t}.csv").to_csv(f"{out}/data/{t}.csv", index=False,
                                        lineterminator="\r\n")

    for t, cols in SHIFT.items():
        df = read(f"{a.src}/{t}.csv")
        mx = max(pd.to_numeric(df[c], errors="coerce").max() for c in cols)
        assert mx < STRIDE, f"{t}: ids exceed STRIDE, raise it"
        for k in range(a.factor):
            write(shift(df, cols, k * STRIDE), f"{out}/data/{t}.csv", first=(k == 0))
        print(f"{t}: {len(df):,} rows x {a.factor} = {len(df) * a.factor:,}")
    print(f"Wrote {out}/ . Load with: cd {out} && psql \"$DATABASE_URL\" -v ON_ERROR_STOP=1 -f schema.sql -f load.sql")


if __name__ == "__main__":
    main()
