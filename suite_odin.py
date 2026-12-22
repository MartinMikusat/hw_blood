#!/usr/bin/env python3
"""Parity, timing, and peak-RSS harness comparing Odin CLI tools against Blood and baselines.

Stages (see PLAN.md):
  1. odu   vs bdu   vs du      on hw_asgard
  2. ojq   vs bjq   vs jq      on testdata/access.ndjson
  3. oawk  vs bawk  vs awk     on testdata/logs.csv
  4. ofd   vs bfd   vs fd      on hw_asgard
  5. ogrep vs bgrep vs rg      on hw_asgard + testdata/large.log.gz
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import random
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
DATA = ROOT / "testdata"
CORPUS = Path("/Users/martin/projects/hw_asgard")

ODIN_DIR = ROOT / "bin"
BLOOD_DIR = Path("/Users/martin/.local/bin")

STAGE_TOOLS = {
    1: ("odu", "bdu", "/usr/bin/du"),
    2: ("ojq", "bjq", "/opt/homebrew/bin/jq"),
    3: ("oawk", "bawk", "/usr/bin/awk"),
    4: ("ofd", "bfd", "/opt/homebrew/bin/fd"),
    5: ("ogrep", "bgrep", "/opt/homebrew/bin/rg"),
}

STAGE_LABEL = {
    1: "Stage 1 (odu)",
    2: "Stage 2 (ojq)",
    3: "Stage 3 (oawk)",
    4: "Stage 4 (ofd)",
    5: "Stage 5 (ogrep)",
}


def odin_bin(stage: int, bin_dir: Path | None = None) -> Path:
    return (bin_dir or ODIN_DIR) / STAGE_TOOLS[stage][0]


def blood_bin(stage: int) -> str:
    return str(BLOOD_DIR / STAGE_TOOLS[stage][1])


def base_bin(stage: int) -> str:
    return STAGE_TOOLS[stage][2]


def ensure_testdata(need_gz: bool = False) -> tuple[Path, Path, Path]:
    DATA.mkdir(exist_ok=True)
    ndjson = DATA / "access.ndjson"
    csv_path = DATA / "logs.csv"
    gz_path = DATA / "large.log.gz"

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

    if need_gz and not gz_path.exists():
        # Deterministic ~50 MB uncompressed log (~500k lines, ~1% ERROR), gzip level 6.
        tmp_path = DATA / "large.log.gz.tmp"
        rng = random.Random(42)
        levels = ["INFO", "WARN", "DEBUG", "TRACE"]
        services = ["auth", "billing", "search", "items", "gateway", "worker", "cache", "router"]
        messages = [
            "request completed", "cache miss", "retrying upstream", "connection reset",
            "token refreshed", "query executed",
        ]
        with open(tmp_path, "wb") as raw:
            with gzip.GzipFile(fileobj=raw, mode="wb", compresslevel=6, mtime=0) as gz:
                buf: list[str] = []
                for i in range(500_000):
                    level = "ERROR" if rng.random() < 0.01 else rng.choice(levels)
                    hh = (i // 3600) % 24
                    mm = (i // 60) % 60
                    ss = i % 60
                    line = (
                        f"2026-12-22T{hh:02d}:{mm:02d}:{ss:02d}Z {level:<5s} "
                        f"svc={rng.choice(services)} req={i:06d} "
                        f"latency={rng.randint(1, 900):4d}ms host=h{rng.randint(1, 9)} "
                        f"msg={rng.choice(messages)}\n"
                    )
                    buf.append(line)
                    if len(buf) >= 4096:
                        gz.write("".join(buf).encode("utf-8"))
                        buf.clear()
                if buf:
                    gz.write("".join(buf).encode("utf-8"))
        tmp_path.replace(gz_path)

    return ndjson, csv_path, gz_path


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
    return {"rc": p.returncode, "out": out, "ms": dt_ms, "rss": rss_mib}


def sha10(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:10]


def norm_lines(data: bytes, sort_lines: bool) -> bytes:
    if not sort_lines:
        return data
    lines = sorted(data.splitlines())
    return b"\n".join(lines) + (b"\n" if lines else b"")


def short_text(data: bytes, limit: int = 60) -> str:
    return data.decode("utf-8", errors="replace")[:limit]


def first_diff(a: bytes, b: bytes) -> str:
    la = a.splitlines()
    lb = b.splitlines()
    if len(la) != len(lb):
        head = f"lines {len(la)}!={len(lb)}"
    else:
        head = f"bytes {len(a)}!={len(b)}"
    for i, (x, y) in enumerate(zip(la, lb), 1):
        if x != y:
            return f"{head}; line {i}: {short_text(x)!r} vs {short_text(y)!r}"
    if a != b:
        return f"{head}; sha {sha10(a)}/{sha10(b)}"
    return head


def compare_triplet(o: dict, b: dict, ba: dict, sort_lines: bool) -> str:
    o_out = norm_lines(o["out"], sort_lines)
    b_out = norm_lines(b["out"], sort_lines)
    ba_out = norm_lines(ba["out"], sort_lines)
    parts: list[str] = []
    if o["rc"] != b["rc"]:
        parts.append(f"rc Odin/Blood {o['rc']}/{b['rc']}")
    if o["rc"] != ba["rc"]:
        parts.append(f"rc Odin/Base {o['rc']}/{ba['rc']}")
    if o_out != b_out:
        parts.append("Odin!=Blood: " + first_diff(o_out, b_out))
    if o_out != ba_out:
        parts.append("Odin!=Base: " + first_diff(o_out, ba_out))
    if not parts:
        return "MATCH"
    return "DIFF " + "; ".join(parts)


def median_or_none(values: list[float]):
    if not values:
        return None
    return sorted(values)[len(values) // 2]


def run_case(
    stage: int,
    case: str,
    odin_cmd: list[str],
    blood_cmd: list[str],
    base_cmd: list[str],
    cwd: Path | None = None,
    sort_lines: bool = True,
    runs: int = 5,
    parity_only: bool = False,
    parity_func=None,
) -> dict:
    o = run_once(odin_cmd, cwd)
    b = run_once(blood_cmd, cwd)
    ba = run_once(base_cmd, cwd)
    status = parity_func(o, b, ba) if parity_func is not None else compare_triplet(o, b, ba, sort_lines)

    res = {
        "stage": stage,
        "case": case,
        "parity": status,
        "odin_ms": None,
        "blood_ms": None,
        "base_ms": None,
        "odin_rss": None,
        "blood_rss": None,
        "base_rss": None,
        "vs_blood": None,
        "vs_base": None,
        "hf": None,
        "_odin_cmd": odin_cmd,
        "_blood_cmd": blood_cmd,
        "_base_cmd": base_cmd,
        "_cwd": cwd,
    }

    if not parity_only:
        o_t, o_r = [], []
        b_t, b_r = [], []
        ba_t, ba_r = [], []
        for _ in range(runs):
            ro = run_once(odin_cmd, cwd)
            rb = run_once(blood_cmd, cwd)
            rba = run_once(base_cmd, cwd)
            o_t.append(ro["ms"]); o_r.append(ro["rss"])
            b_t.append(rb["ms"]); b_r.append(rb["rss"])
            ba_t.append(rba["ms"]); ba_r.append(rba["rss"])
        res["odin_ms"] = median_or_none(o_t)
        res["blood_ms"] = median_or_none(b_t)
        res["base_ms"] = median_or_none(ba_t)
        res["odin_rss"] = median_or_none(o_r)
        res["blood_rss"] = median_or_none(b_r)
        res["base_rss"] = median_or_none(ba_r)
        if res["odin_ms"] and res["odin_ms"] > 0:
            res["vs_blood"] = res["blood_ms"] / res["odin_ms"]
            res["vs_base"] = res["base_ms"] / res["odin_ms"]
    return res


def print_result(r: dict):
    tag = "MATCH" if r["parity"] == "MATCH" else "DIFF"
    if r["odin_ms"] is None:
        print(f"  [{tag}] {r['case']}")
    else:
        print(
            f"  [{tag}] {r['case']:24s} "
            f"odin={r['odin_ms']:7.1f}ms ({r['odin_rss']:5.1f} MiB)  "
            f"blood={r['blood_ms']:7.1f}ms ({r['blood_rss']:5.1f} MiB)  "
            f"base={r['base_ms']:7.1f}ms ({r['base_rss']:5.1f} MiB)  "
            f"vsBlood={r['vs_blood']:.2f}x  vsBase={r['vs_base']:.2f}x"
        )
    if r["parity"] != "MATCH":
        print(f"      -> {r['parity']}")


# ---------------------------------------------------------------- Stage 1

def parse_json_total(out: bytes):
    try:
        obj = json.loads(out.decode("utf-8"))
        return int(obj["total_bytes"])
    except Exception:
        return None


def parse_du_total(out: bytes):
    try:
        parts = out.decode("utf-8", errors="replace").split()
        return int(parts[0]) * 1024
    except Exception:
        return None


def stage1_parity_checks(odu: str, bdu: str, du: str) -> tuple[str, bytes | None]:
    """Check total_bytes parity and -sk stdout parity; return (status, odu --no-tui stdout)."""
    odu_json = run_once([odu, "--json", "."], cwd=CORPUS)
    bdu_json = run_once([bdu, "--json", "."], cwd=CORPUS)
    du_sk = run_once([du, "-sk", "."], cwd=CORPUS)
    odu_sk = run_once([odu, "-sk", "."], cwd=CORPUS)
    ref_no_tui = run_once([odu, "--no-tui", "."], cwd=CORPUS)

    tot_o = parse_json_total(odu_json["out"]) if odu_json["rc"] == 0 else None
    tot_b = parse_json_total(bdu_json["out"]) if bdu_json["rc"] == 0 else None
    tot_d = parse_du_total(du_sk["out"]) if du_sk["rc"] == 0 else None

    parts: list[str] = []
    if tot_o is None or tot_b is None or tot_d is None:
        parts.append(f"parse fail odu={tot_o} bdu={tot_b} du={tot_d}")
    elif not (tot_o == tot_b == tot_d):
        parts.append(f"total_bytes odu={tot_o} bdu={tot_b} du={tot_d}")

    if odu_sk["rc"] != du_sk["rc"]:
        parts.append(f"-sk rc odu={odu_sk['rc']} du={du_sk['rc']}")
    if odu_sk["out"] != du_sk["out"]:
        parts.append("-sk stdout " + first_diff(odu_sk["out"], du_sk["out"]))

    status = "MATCH" if not parts else "DIFF " + "; ".join(parts)
    return status, ref_no_tui["out"] if ref_no_tui["rc"] == 0 else None


def run_stage1(runs: int, parity_only: bool, bin_dir: Path | None = None) -> list[dict]:
    odu, bdu, du = str(odin_bin(1, bin_dir)), blood_bin(1), base_bin(1)
    print("\n=== Stage 1: odu vs bdu vs du (hw_asgard) ===")
    parity_base, ref_no_tui = stage1_parity_checks(odu, bdu, du)
    print(f"  [{'MATCH' if parity_base == 'MATCH' else 'DIFF'}] total_bytes/-sk parity check")
    if parity_base != "MATCH":
        print(f"      -> {parity_base}")

    results: list[dict] = []

    # --json parity/bench: verify this run's own JSON total_bytes matches bdu and du
    def parity_json(ro, rb, rba):
        parts: list[str] = []
        if parity_base != "MATCH":
            parts.append(parity_base)
        if ro["rc"] != 0:
            parts.append(f"odu --json rc={ro['rc']}")
        tot_o = parse_json_total(ro["out"]) if ro["rc"] == 0 else None
        tot_b = parse_json_total(rb["out"]) if rb["rc"] == 0 else None
        tot_d = parse_du_total(rba["out"]) if rba["rc"] == 0 else None
        if tot_o is None or tot_b is None or tot_d is None or not (tot_o == tot_b == tot_d):
            parts.append(f"--json total_bytes odu={tot_o} bdu={tot_b} du={tot_d}")
        return "MATCH" if not parts else "DIFF " + "; ".join(parts)

    r = run_case(
        1, "--json total_bytes",
        [odu, "--json", "."], [bdu, "--json", "."], [du, "-sk", "."],
        cwd=CORPUS, sort_lines=False, runs=runs, parity_only=parity_only,
        parity_func=parity_json,
    )
    results.append(r)
    print_result(r)

    # --no-tui timing: verify this run's own rc and byte total against du -sk
    def parity_notui(ro, rb, rba):
        parts: list[str] = []
        if parity_base != "MATCH":
            parts.append(parity_base)
        if ro["rc"] != 0:
            parts.append(f"odu --no-tui rc={ro['rc']}")
        tot_d = parse_du_total(rba["out"]) if rba["rc"] == 0 else None
        try:
            tot_o = int(ro["out"].decode("utf-8", errors="replace").split()[0])
        except Exception:
            tot_o = None
        if tot_o is None or tot_d is None or tot_o != tot_d:
            parts.append(f"--no-tui bytes odu={tot_o} du={tot_d}")
        return "MATCH" if not parts else "DIFF " + "; ".join(parts)

    r = run_case(
        1, "--no-tui",
        [odu, "--no-tui", "."], [bdu, "--no-tui", "."], [du, "-sk", "."],
        cwd=CORPUS, sort_lines=False, runs=runs, parity_only=parity_only,
        parity_func=parity_notui,
    )
    results.append(r)
    print_result(r)

    # Stretch: --readdir --no-tui, verified back-to-back against du -sk
    def parity_readdir(ro, rb, rba):
        if ro["rc"] != 0:
            return f"DIFF odu --readdir rc={ro['rc']}"
        tot_d = parse_du_total(rba["out"]) if rba["rc"] == 0 else None
        try:
            tot_r = int(ro["out"].decode("utf-8", errors="replace").split()[0])
        except Exception:
            tot_r = None
        if tot_r is None or tot_d is None or tot_r != tot_d:
            return f"DIFF odu --readdir={tot_r} du={tot_d}"
        return "MATCH"

    r = run_case(
        1, "--readdir --no-tui",
        [odu, "--readdir", "--no-tui", "."], [bdu, "--no-tui", "."], [du, "-sk", "."],
        cwd=CORPUS, sort_lines=False, runs=runs, parity_only=parity_only,
        parity_func=parity_readdir,
    )
    results.append(r)
    print_result(r)
    return results


# ---------------------------------------------------------------- Stage 2

def run_stage2(ndjson: Path, runs: int, parity_only: bool, bin_dir: Path | None = None) -> list[dict]:
    ojq, bjq, jq = str(odin_bin(2, bin_dir)), blood_bin(2), base_bin(2)
    print("\n=== Stage 2: ojq vs bjq vs jq (150k NDJSON) ===")
    cases = [
        ("select+obj", ["-c", "select(.status >= 400) | {id: .user.id, path, ms}"]),
        ("-s length", ["-s", "length"]),
        ("group_by", ["-s", "group_by(.status) | map({s: .[0].status, n: length})"]),
        ("|= update", ["-c", ".ms |= (. * 2)"]),
    ]
    results = []
    for name, args in cases:
        r = run_case(
            2, name,
            [ojq] + args + [str(ndjson)],
            [bjq] + args + [str(ndjson)],
            [jq] + args + [str(ndjson)],
            cwd=None, sort_lines=False, runs=runs, parity_only=parity_only,
        )
        results.append(r)
        print_result(r)
    return results


# ---------------------------------------------------------------- Stage 3

def run_stage3(csv_path: Path, runs: int, parity_only: bool, bin_dir: Path | None = None) -> list[dict]:
    oawk, bawk, awk = str(odin_bin(3, bin_dir)), blood_bin(3), base_bin(3)
    print("\n=== Stage 3: oawk vs bawk vs awk (300k CSV) ===")
    cases = [
        ("sum col3", ["-F,", "{ s += $3 } END { print s }"], False),
        ("gsub", ["-F,", '{ gsub(/foo/, "qux", $4); print $4 }'], False),
        ("filter+count", ["-F,", '$2 == "gamma" && $3 > 5000 { c++ } END { print c }'], False),
        ("freq map", ["-F,", "{ a[$2]++ } END { for (k in a) print k, a[k] }"], True),
    ]
    results = []
    for name, args, sort_l in cases:
        r = run_case(
            3, name,
            [oawk] + args + [str(csv_path)],
            [bawk] + args + [str(csv_path)],
            [awk] + args + [str(csv_path)],
            cwd=None, sort_lines=sort_l, runs=runs, parity_only=parity_only,
        )
        results.append(r)
        print_result(r)
    return results


# ---------------------------------------------------------------- Stage 4

def run_stage4(runs: int, parity_only: bool, bin_dir: Path | None = None) -> list[dict]:
    ofd, bfd, fd = str(odin_bin(4, bin_dir)), blood_bin(4), base_bin(4)
    print("\n=== Stage 4: ofd vs bfd vs fd (hw_asgard) ===")
    cases = [
        ("default", [""]),
        ("-H -I", ["-H", "-I", ""]),
        ("-e odin", ["-e", "odin"]),
        ("-t l", ["-t", "l"]),
        ("-j 1", ["-j", "1", ""]),
    ]
    results = []
    for name, args in cases:
        r = run_case(
            4, name,
            [ofd] + args + ["."],
            [bfd] + args + ["."],
            [fd] + args + ["."],
            cwd=CORPUS, sort_lines=True, runs=runs, parity_only=parity_only,
        )
        results.append(r)
        print_result(r)
    return results


# ---------------------------------------------------------------- Stage 5

def run_stage5(gz_path: Path, runs: int, parity_only: bool, bin_dir: Path | None = None) -> list[dict]:
    ogrep, bgrep, rg = str(odin_bin(5, bin_dir)), blood_bin(5), base_bin(5)
    print("\n=== Stage 5: ogrep vs bgrep vs rg (hw_asgard + large.log.gz) ===")
    # (name, args, sort_lines)
    cases = [
        ("lit 'proc('", ["proc\\(", "."], True),
        ("-j1 lit 'proc('", ["-j", "1", "proc\\(", "."], True),
        ("-c 'error'", ["-c", "error", "."], True),
        ("-j1 -c 'error'", ["-j", "1", "-c", "error", "."], True),
        ("-l 'error'", ["-l", "error", "."], True),
        ("3-way alt", ["TODO|FIXME|HACK", "."], True),
        ("--files", ["--files", "."], True),
        ("-P lookahead", ["-P", "proc(?=\\()", "."], True),
        ("-P lookbehind", ["-P", "(?<=:: )proc", "."], True),
        ("-P backref", ["-P", "([a-z]{3})_\\1", "."], True),
        ("-j1 -P backref", ["-j", "1", "-P", "([a-z]{3})_\\1", "."], True),
        ("-z ERROR", ["-z", "ERROR", str(gz_path)], False),
    ]
    results = []
    for name, args, sort_l in cases:
        r = run_case(
            5, name,
            [ogrep] + args,
            [bgrep] + args,
            [rg] + args,
            cwd=CORPUS, sort_lines=sort_l, runs=runs, parity_only=parity_only,
        )
        results.append(r)
        print_result(r)
    return results


# ---------------------------------------------------------------- Hyperfine

def hyperfine_measure(cmd: list[str], cwd: Path | None):
    if shutil.which("hyperfine") is None:
        return None
    with tempfile.TemporaryDirectory() as td:
        jf = Path(td) / "hf.json"
        p = subprocess.run(
            ["hyperfine", "--warmup", "3", "--runs", "10", "--export-json", str(jf), shlex.join(cmd)],
            cwd=cwd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if p.returncode != 0 or not jf.exists():
            return None
        try:
            data = json.loads(jf.read_text(encoding="utf-8"))
            res = data["results"][0]
            return {"mean_ms": res["mean"] * 1000.0, "min_ms": res.get("min", 0.0) * 1000.0}
        except Exception:
            return None


def run_hyperfine(results: list[dict]):
    if shutil.which("hyperfine") is None:
        print("\nWARNING: hyperfine not found in PATH; skipping --hyperfine pass.")
        return
    print("\n=== Hyperfine pass (--warmup 3 --runs 10) ===")
    for r in results:
        if r["odin_ms"] is None:
            continue
        cwd = r["_cwd"]
        hf_o = hyperfine_measure(r["_odin_cmd"], cwd)
        hf_b = hyperfine_measure(r["_blood_cmd"], cwd)
        hf_ba = hyperfine_measure(r["_base_cmd"], cwd)
        if hf_o and hf_b and hf_ba:
            hf = {"odin": hf_o, "blood": hf_b, "base": hf_ba}
            r["hf"] = hf
            vs_b = hf_b["mean_ms"] / hf_o["mean_ms"] if hf_o["mean_ms"] > 0 else 0.0
            vs_ba = hf_ba["mean_ms"] / hf_o["mean_ms"] if hf_o["mean_ms"] > 0 else 0.0
            print(
                f"  {STAGE_LABEL[r['stage']]} {r['case']:24s} "
                f"odin={hf_o['mean_ms']:7.1f}ms  blood={hf_b['mean_ms']:7.1f}ms  "
                f"base={hf_ba['mean_ms']:7.1f}ms  vsBlood={vs_b:.2f}x  vsBase={vs_ba:.2f}x"
            )
        else:
            print(f"  {STAGE_LABEL[r['stage']]} {r['case']}: hyperfine failed/skipped")


# ---------------------------------------------------------------- Markdown

def md_escape(text: str, limit: int = 160) -> str:
    t = text.replace("|", "\\|").replace("\n", " ").replace("\r", " ")
    if len(t) > limit:
        t = t[: limit - 1] + "…"
    return t


def fmt_ms(v) -> str:
    return "—" if v is None else f"{v:.1f}"


def fmt_rss(v) -> str:
    return "—" if v is None else f"{v:.1f} MiB"


def fmt_ratio(v) -> str:
    return "—" if v is None else f"{v:.2f}×"


def write_markdown(path: Path, results: list[dict]):
    md = [
        "# Odin vs Blood vs Baseline CLI Benchmark Results",
        "",
        "| Stage | Case | Parity | Odin (ms) | Blood (ms) | Base (ms) | Odin RSS | Blood RSS | Base RSS | vs Blood | vs Base |",
        "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for r in results:
        md.append(
            "| {stage} | {case} | {parity} | {oms} | {bms} | {basems} | {orss} | {brss} | {barss} | {vsb} | {vsba} |".format(
                stage=STAGE_LABEL[r["stage"]],
                case=md_escape(r["case"], 80),
                parity=md_escape(r["parity"]),
                oms=fmt_ms(r["odin_ms"]),
                bms=fmt_ms(r["blood_ms"]),
                basems=fmt_ms(r["base_ms"]),
                orss=fmt_rss(r["odin_rss"]),
                brss=fmt_rss(r["blood_rss"]),
                barss=fmt_rss(r["base_rss"]),
                vsb=fmt_ratio(r["vs_blood"]),
                vsba=fmt_ratio(r["vs_base"]),
            )
        )

    hf_rows = [r for r in results if r.get("hf")]
    if hf_rows:
        md += [
            "",
            "## Hyperfine (mean ms; `hyperfine --warmup 3 --runs 10`)",
            "",
            "| Stage | Case | Odin (ms) | Blood (ms) | Base (ms) | vs Blood | vs Base |",
            "|---|---|---:|---:|---:|---:|---:|",
        ]
        for r in hf_rows:
            hf = r["hf"]
            o = hf["odin"]["mean_ms"]
            b = hf["blood"]["mean_ms"]
            ba = hf["base"]["mean_ms"]
            vs_b = b / o if o > 0 else None
            vs_ba = ba / o if o > 0 else None
            md.append(
                f"| {STAGE_LABEL[r['stage']]} | {md_escape(r['case'], 80)} | "
                f"{o:.1f} | {b:.1f} | {ba:.1f} | {fmt_ratio(vs_b)} | {fmt_ratio(vs_ba)} |"
            )

    path.write_text("\n".join(md) + "\n", encoding="utf-8")


# ---------------------------------------------------------------- CLI

def parse_stages(values: list[str]) -> tuple[list[int], set[int]]:
    requested: set[int] = set()
    explicit_all = False
    if not values:
        return [1, 2, 3, 4, 5], set()
    for raw in values:
        for part in raw.split(","):
            part = part.strip().lower()
            if not part:
                continue
            if part == "all":
                explicit_all = True
                requested.update({1, 2, 3, 4, 5})
            elif part in {"1", "2", "3", "4", "5"}:
                requested.add(int(part))
            else:
                raise SystemExit(f"invalid --stage value: {raw!r} (expected 1-5 or all)")
    if not requested:
        return [1, 2, 3, 4, 5], set()
    # "all" alone means default non-explicit selection; mixing explicit stages keeps them explicit.
    if explicit_all and len(values) == 1 and values[0].strip().lower() == "all":
        return [1, 2, 3, 4, 5], set()
    return [s for s in [1, 2, 3, 4, 5] if s in requested], requested


def main():
    ap = argparse.ArgumentParser(description="Odin vs Blood vs baseline parity/timing/RSS harness.")
    ap.add_argument("--stage", action="append", default=[], help="Stage 1-5, comma-separated or repeatable; default all")
    ap.add_argument("--runs", type=int, default=5, help="Median timing runs per command via /usr/bin/time -l (default 5)")
    ap.add_argument("--hyperfine", action="store_true", help="Also run hyperfine --warmup 3 --runs 10")
    ap.add_argument("--parity-only", action="store_true", help="Verify parity only; exit non-zero on any DIFF")
    ap.add_argument("--out", default=None, help="Markdown output path (default odin_results.md unless --parity-only)")
    ap.add_argument("--bin-dir", type=Path, default=None, help="Directory containing Odin binaries (default: ./bin)")
    args = ap.parse_args()

    bin_dir = args.bin_dir.resolve() if args.bin_dir is not None else ODIN_DIR
    stages, explicit = parse_stages(args.stage)
    need_gz = 5 in stages
    ndjson, csv_path, gz_path = ensure_testdata(need_gz=need_gz)
    print(
        f"Testdata: access.ndjson ({ndjson.stat().st_size / 1e6:.1f} MB), "
        f"logs.csv ({csv_path.stat().st_size / 1e6:.1f} MB)"
        + (f", large.log.gz ({gz_path.stat().st_size / 1e6:.1f} MB)" if need_gz else "")
    )

    results: list[dict] = []
    exit_code = 0
    for stage in stages:
        ob = odin_bin(stage, bin_dir)
        if not ob.exists():
            msg = f"missing Odin binary: {ob}"
            if stage in explicit:
                print(f"ERROR: Stage {stage} explicitly requested but {msg}")
                exit_code = 1
            else:
                print(f"SKIP Stage {stage}: {msg}")
            continue
        if not Path(blood_bin(stage)).exists():
            print(f"WARNING: Stage {stage} Blood binary missing: {blood_bin(stage)}")
        if not Path(base_bin(stage)).exists():
            print(f"WARNING: Stage {stage} baseline binary missing: {base_bin(stage)}")

        if stage == 1:
            results += run_stage1(args.runs, args.parity_only, bin_dir)
        elif stage == 2:
            results += run_stage2(ndjson, args.runs, args.parity_only, bin_dir)
        elif stage == 3:
            results += run_stage3(csv_path, args.runs, args.parity_only, bin_dir)
        elif stage == 4:
            results += run_stage4(args.runs, args.parity_only, bin_dir)
        elif stage == 5:
            results += run_stage5(gz_path, args.runs, args.parity_only, bin_dir)

    if args.hyperfine and not args.parity_only:
        run_hyperfine(results)

    if args.out is not None or not args.parity_only:
        out_path = Path(args.out if args.out is not None else "odin_results.md")
        if not out_path.is_absolute():
            out_path = ROOT / out_path
        write_markdown(out_path, results)
        print(f"\nSaved {out_path}")

    any_diff = any(r["parity"] != "MATCH" for r in results)
    if any_diff:
        print("Parity DIFF detected, exiting non-zero.")
        sys.exit(1)
    if exit_code:
        sys.exit(exit_code)


if __name__ == "__main__":
    main()
