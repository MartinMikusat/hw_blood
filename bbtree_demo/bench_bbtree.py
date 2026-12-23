#!/usr/bin/env python3
"""Noise-controlled benchmark & comparison runner for bbtree_demo."""
import re
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent

BLOOD_REF = {
    ("uint64", "insert"): 143.22,
    ("uint64", "hit"): 59.00,
    ("uint64", "miss"): 43.84,
    ("uint64", "batch"): 34.30,
    ("uint64", "delete"): 117.68,
    ("uint64", "scan64"): 248.01,
    ("string", "insert"): 416.49,
    ("string", "hit"): 232.29,
    ("string", "miss"): 136.33,
    ("string", "batch"): 131.96,
    ("string", "delete"): 362.69,
    ("string", "scan64"): 566.60,
}

ORDER = [
    ("uint64", "insert"),
    ("uint64", "hit"),
    ("uint64", "miss"),
    ("uint64", "batch"),
    ("uint64", "delete"),
    ("uint64", "scan64"),
    ("string", "insert"),
    ("string", "hit"),
    ("string", "miss"),
    ("string", "batch"),
    ("string", "delete"),
    ("string", "scan64"),
]

LINE_RE = re.compile(r"^\s+(uint64|string)\s+(\w+)\s*:\s*([0-9.]+)\s+ns/op")
SEC_RE = re.compile(r"^===\s+(Sequential|Random)\b")
CHK_RE = re.compile(r"^\s+\[checks\]\s+(.*)$")


def run_binary(bin_path: Path, runs: int):
    data = {"Sequential": {k: [] for k in ORDER}, "Random": {k: [] for k in ORDER}}
    ref_checks = {}
    for r in range(runs):
        p = subprocess.run([str(bin_path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
        if p.returncode != 0:
            raise RuntimeError(f"{bin_path} exited {p.returncode}:\n{p.stderr}")
        sec = None
        for line in p.stdout.splitlines():
            ms = SEC_RE.match(line)
            if ms:
                sec = ms.group(1)
                continue
            mc = CHK_RE.match(line)
            if mc and sec:
                chk = mc.group(1).strip()
                # Enforce exact correctness invariants on every run
                kv = dict(re.findall(r"(\w+)=(\d+)", chk))
                if int(kv.get("dels", -1)) != 1000000 or int(kv.get("sdels", -1)) != 1000000:
                    raise AssertionError(f"Incomplete delete on {sec} run {r}: {chk}")
                if int(kv.get("misses", -1)) != 1000000 or int(kv.get("smisses", -1)) != 1000000:
                    raise AssertionError(f"Wrong miss count on {sec} run {r}: {chk}")
                if kv.get("hits") != kv.get("bsum") or kv.get("shits") != kv.get("sbsum"):
                    raise AssertionError(f"Batch/get mismatch on {sec} run {r}: {chk}")
                if sec not in ref_checks:
                    ref_checks[sec] = chk
                elif ref_checks[sec] != chk:
                    raise AssertionError(f"Checksum drift on {sec} run {r}: {chk} != {ref_checks[sec]}")
                continue
            ml = LINE_RE.match(line)
            if ml and sec:
                data[sec][(ml.group(1), ml.group(2))].append(float(ml.group(3)))
    return data, ref_checks


def main():
    runs = int(sys.argv[1]) if len(sys.argv) > 1 else 5
    bin_path = ROOT / (sys.argv[2] if len(sys.argv) > 2 else "bbtree_odin_v2_llvm")
    if not bin_path.exists():
        raise SystemExit(f"Missing binary: {bin_path}")

    print(f"Running {bin_path.name} x {runs} rounds (warmup skipped? no, all recorded)...")
    data, checks = run_binary(bin_path, runs)

    md = [f"# bbtree Odin Benchmark (`{bin_path.name}`, {runs} runs)", ""]
    for sec in ("Sequential", "Random"):
        md.append(f"## {sec} (1M keys)")
        md.append("")
        md.append(f"Checksums: `{checks.get(sec, 'missing')}`")
        md.append("")
        md.append("| Keys | Op | Median (ns) | Min (ns) | Blood v2 (ns) | Blood / Med |")
        md.append("| --- | --- | ---: | ---: | ---: | ---: |")
        print(f"\n=== {sec} ({runs} runs) ===")
        for key in ORDER:
            vals = data[sec][key]
            med = statistics.median(vals)
            mn = min(vals)
            ref = BLOOD_REF[key]
            ratio = ref / med if med > 0 else 0.0
            tag = "WIN " if ratio >= 1.0 else "miss"
            print(f"  [{tag}] {key[0]:6s} {key[1]:6s}: med={med:7.2f}  min={mn:7.2f}  blood={ref:6.2f}  {ratio:.2f}x")
            md.append(f"| `{key[0]}` | `{key[1]}` | {med:.2f} | {mn:.2f} | {ref:.2f} | {ratio:.2f}× |")
        md.append("")

    out_path = ROOT / "results.md"
    out_path.write_text("\n".join(md) + "\n", encoding="utf-8")
    print(f"\nSaved {out_path}")


if __name__ == "__main__":
    main()
