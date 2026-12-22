#!/usr/bin/env python3
"""Parity, timing, and peak-RSS harness for Blood CLI tools (bfd, bdu, bjq, bawk)."""
from __future__ import annotations
import hashlib
import json
import os
import random
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
DATA = ROOT / "testdata"
CORPUS = Path("/Users/martin/projects/hw_asgard")

BIN = {
    "bfd": "/Users/martin/.local/bin/bfd",
    "fd": "/opt/homebrew/bin/fd",
    "bdu": "/Users/martin/.local/bin/bdu",
    "du": "/usr/bin/du",
    "bjq": "/Users/martin/.local/bin/bjq",
    "jq": "/opt/homebrew/bin/jq",
    "bawk": "/Users/martin/.local/bin/bawk",
    "awk": "/usr/bin/awk",
}


def ensure_testdata() -> tuple[Path, Path]:
    DATA.mkdir(exist_ok=True)
    ndjson = DATA / "access.ndjson"
    csv_path = DATA / "logs.csv"
    if not ndjson.exists():
        rng = random.Random(42)
        paths = ["/api/v1/items", "/api/v1/users", "/api/v2/search", "/health", "/login"]
        statuses = [200, 200, 200, 201, 204, 301, 400, 404, 500, 503]
        with ndjson.open("w", encoding="utf-8") as f:
            for i in range(150_000):
                rec = {
                    "ts": f"2026-12-22T22:{(i // 60) % 60:02d}:{i % 60:02d}Z",
                    "status": rng.choice(statuses),
                    "path": rng.choice(paths),
                    "ms": round(rng.uniform(0.5, 250.0), 2),
                    "user": {"id": rng.randint(1, 500), "tier": rng.choice(["free", "pro", "ent"])},
                }
                f.write(json.dumps(rec, separators=(",", ":")) + "\n")
    if not csv_path.exists():
        rng = random.Random(42)
        cats = ["alpha", "beta", "gamma", "delta", "epsilon"]
        with csv_path.open("w", encoding="utf-8") as f:
            for i in range(300_000):
                f.write(
                    f"row_{i},{rng.choice(cats)},{rng.randint(1, 10000)},foo_bar_baz_{i % 17}\n"
                )
    return ndjson, csv_path


def run_once(cmd: list[str], cwd: Path | None = None, sort_lines: bool = False):
    t0 = time.perf_counter()
    p = subprocess.run(
        ["/usr/bin/time", "-l"] + cmd,
        cwd=cwd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    dt_ms = (time.perf_counter() - t0) * 1000.0
    m = re.search(r"(\d+)\s+maximum resident set size", p.stderr.decode(errors="replace"))
    rss_mib = int(m.group(1)) / (1024 * 1024) if m else -1.0
    out = p.stdout
    if sort_lines:
        lines = sorted(out.splitlines())
        out = b"\n".join(lines) + (b"\n" if lines else b"")
    return p.returncode, out, dt_ms, rss_mib


def bench_pair(name: str, cmd_a: list[str], cmd_b: list[str], cwd: Path | None = None, sort_lines: bool = False, runs: int = 5):
    # Warmup + parity check
    rc_a, out_a, _, _ = run_once(cmd_a, cwd=cwd, sort_lines=sort_lines)
    rc_b, out_b, _, _ = run_once(cmd_b, cwd=cwd, sort_lines=sort_lines)
    same = (rc_a == rc_b) and (out_a == out_b)
    if not same:
        sa = hashlib.sha256(out_a).hexdigest()[:10]
        sb = hashlib.sha256(out_b).hexdigest()[:10]
        detail = f"DIFF rc={rc_a}/{rc_b} bytes={len(out_a)}/{len(out_b)} sha={sa}/{sb}"
    else:
        detail = "MATCH"

    times_a, rss_a = [], []
    times_b, rss_b = [], []
    for _ in range(runs):
        _, _, t, r = run_once(cmd_a, cwd=cwd, sort_lines=False)
        times_a.append(t)
        rss_a.append(r)
        _, _, t, r = run_once(cmd_b, cwd=cwd, sort_lines=False)
        times_b.append(t)
        rss_b.append(r)

    times_a.sort()
    times_b.sort()
    med_a = times_a[len(times_a) // 2]
    med_b = times_b[len(times_b) // 2]
    med_ra = sorted(rss_a)[len(rss_a) // 2]
    med_rb = sorted(rss_b)[len(rss_b) // 2]
    speedup = med_b / med_a if med_a > 0 else 0.0
    return {
        "name": name,
        "status": detail,
        "med_a": med_a,
        "med_b": med_b,
        "rss_a": med_ra,
        "rss_b": med_rb,
        "speedup": speedup,
    }


def main():
    ndjson, csv_path = ensure_testdata()
    print(f"Generated/reused: access.ndjson ({ndjson.stat().st_size / 1e6:.1f} MB), logs.csv ({csv_path.stat().st_size / 1e6:.1f} MB)")

    results = []

    # 1. bfd vs fd on hw_asgard
    print("\n=== bfd vs fd (hw_asgard) ===")
    for label, extra in [
        ("bfd default", [""]),
        ("bfd -H -I", ["-H", "-I", ""]),
        ("bfd -e odin", ["-e", "odin"]),
        ("bfd -t l", ["-t", "l"]),
        ("bfd -j 1", ["-j", "1", ""]),
    ]:
        r = bench_pair(label, [BIN["bfd"]] + extra + ["."], [BIN["fd"]] + extra + ["."], cwd=CORPUS, sort_lines=True, runs=5)
        results.append(("bfd vs fd", r))
        print(f"  [{r['status'][:5]}] {label:16s}  blood={r['med_a']:6.1f} ms ({r['rss_a']:4.1f} MiB)  base={r['med_b']:6.1f} ms ({r['rss_b']:4.1f} MiB)  {r['speedup']:.2f}x")

    # 2. bdu vs /usr/bin/du on hw_asgard
    print("\n=== bdu vs /usr/bin/du (hw_asgard) ===")
    rc_bdu, out_bdu, _, _ = run_once([BIN["bdu"], "--json", "."], cwd=CORPUS)
    rc_du, out_du, _, _ = run_once([BIN["du"], "-sk", "."], cwd=CORPUS)
    bdu_total = json.loads(out_bdu).get("total_bytes") if rc_bdu == 0 else None
    du_total = int(out_du.decode().split()[0]) * 1024 if rc_du == 0 else None
    bdu_times, bdu_rss, du_times, du_rss = [], [], [], []
    for _ in range(5):
        _, _, t, rr = run_once([BIN["bdu"], "--no-tui", "."], cwd=CORPUS)
        bdu_times.append(t); bdu_rss.append(rr)
        _, _, t, rr = run_once([BIN["du"], "-sk", "."], cwd=CORPUS)
        du_times.append(t); du_rss.append(rr)
    med_bdu, med_du = sorted(bdu_times)[2], sorted(du_times)[2]
    med_bdu_r, med_du_r = sorted(bdu_rss)[2], sorted(du_rss)[2]
    bdu_status = "MATCH" if bdu_total == du_total else f"DIFF bdu={bdu_total} du={du_total}"
    print(f"  [{bdu_status}] bdu --no-tui  blood={med_bdu:6.1f} ms ({med_bdu_r:4.1f} MiB)  du={med_du:6.1f} ms ({med_du_r:4.1f} MiB)  {med_du/med_bdu:.2f}x")
    results.append(("bdu vs du", {
        "name": "bdu --no-tui",
        "status": bdu_status,
        "med_a": med_bdu,
        "med_b": med_du,
        "rss_a": med_bdu_r,
        "rss_b": med_du_r,
        "speedup": med_du / med_bdu if med_bdu > 0 else 0,
    }))

    # 3. bjq vs jq on access.ndjson
    print("\n=== bjq vs jq (150k NDJSON) ===")
    jq_cases = [
        ("bjq select+obj", ["-c", "select(.status >= 400) | {id: .user.id, path, ms}"]),
        ("bjq -s length", ["-s", "length"]),
        ("bjq group_by", ["-s", "group_by(.status) | map({s: .[0].status, n: length})"]),
        ("bjq |= update", ["-c", ".ms |= (. * 2)"]),
    ]
    for label, args in jq_cases:
        r = bench_pair(label, [BIN["bjq"]] + args + [str(ndjson)], [BIN["jq"]] + args + [str(ndjson)], runs=3)
        results.append(("bjq vs jq", r))
        print(f"  [{r['status'][:5]}] {label:16s}  blood={r['med_a']:6.1f} ms ({r['rss_a']:5.1f} MiB)  base={r['med_b']:6.1f} ms ({r['rss_b']:5.1f} MiB)  {r['speedup']:.2f}x  {'' if r['status']=='MATCH' else r['status']}")

    # 4. bawk vs /usr/bin/awk on logs.csv
    print("\n=== bawk vs /usr/bin/awk (300k CSV) ===")
    awk_cases = [
        ("bawk sum col3", ["-F,", "{ s += $3 } END { print s }"]),
        ("bawk gsub", ["-F,", "{ gsub(/foo/, \"qux\", $4); print $4 }"]),
        ("bawk filter+count", ["-F,", "$2 == \"gamma\" && $3 > 5000 { c++ } END { print c }"]),
        ("bawk freq map", ["-F,", "{ a[$2]++ } END { for (k in a) print k, a[k] }"]),
    ]
    for label, args in awk_cases:
        sort_l = "freq" in label
        r = bench_pair(label, [BIN["bawk"]] + args + [str(csv_path)], [BIN["awk"]] + args + [str(csv_path)], sort_lines=sort_l, runs=5)
        results.append(("bawk vs awk", r))
        print(f"  [{r['status'][:5]}] {label:16s}  blood={r['med_a']:6.1f} ms ({r['rss_a']:4.1f} MiB)  base={r['med_b']:6.1f} ms ({r['rss_b']:4.1f} MiB)  {r['speedup']:.2f}x  {'' if r['status']=='MATCH' else r['status']}")

    # Write markdown report
    md = [
        "# Blood CLI Tools Parity & Benchmark Results",
        "",
        "| Suite | Case | Parity | Blood (ms) | Baseline (ms) | Blood RSS (MiB) | Base RSS (MiB) | Speedup |",
        "|---|---|---|---:|---:|---:|---:|---:|",
    ]
    for suite, r in results:
        md.append(
            f"| {suite} | {r['name']} | {r['status']} | {r['med_a']:.1f} | {r['med_b']:.1f} | {r['rss_a']:.1f} | {r['rss_b']:.1f} | {r['speedup']:.2f}× |"
        )
    (ROOT / "cli_results.md").write_text("\n".join(md) + "\n", encoding="utf-8")
    print(f"\nSaved {ROOT / 'cli_results.md'}")


if __name__ == "__main__":
    main()
