#!/usr/bin/env python3
"""Measurement template: 1 cold run + N warm runs, report the median of the warm runs.

    python bench.py q1_baseline.sql --scale 4 --warm 5
    python bench.py q1_baseline.sql --scale 4 --cold   # restarts the container first

Cold run = first run after `docker compose restart db` (empties Postgres' buffer
cache; the OS cache may still be warm, so say so in your write-up).
Needs: pip install "psycopg[binary]"   and DATABASE_URL in the environment.
"""
import argparse, os, statistics, subprocess, time
import psycopg

ap = argparse.ArgumentParser()
ap.add_argument("sqlfile"); ap.add_argument("--scale", required=True, help="scale factor, written beside every timing")
ap.add_argument("--warm", type=int, default=5)
ap.add_argument("--cold", action="store_true", help="restart the db container before the cold run")
a = ap.parse_args()
sql = open(a.sqlfile).read()

if a.cold:
    subprocess.run(["docker", "compose", "restart", "db"], check=True)
    time.sleep(8)

def run():
    with psycopg.connect(os.environ["DATABASE_URL"]) as c:
        t = time.perf_counter(); c.execute(sql).fetchall(); return (time.perf_counter() - t) * 1000

cold = run()
warm = [run() for _ in range(a.warm)]
print(f"{a.sqlfile} | scale x{a.scale} | cold {cold:,.0f} ms | warm median {statistics.median(warm):,.0f} ms "
      f"(runs: {', '.join(f'{w:,.0f}' for w in warm)})")
