#!/usr/bin/env python3
"""Master test runner for all Odin CLI tools (odu, ojq, oawk, ofd, ogrep) and harness."""
from __future__ import annotations

import argparse
import importlib
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from tests.harness import RunContext, TestResult

ALL_TOOLS = ["odu", "ojq", "oawk", "ofd", "ogrep", "harness"]
BUILD_TOOLS = ["odu", "ojq", "oawk", "ofd", "ogrep"]


def build_tools(tools: list[str], compiler: str, mode: str, out_dir: Path) -> bool:
    out_dir.mkdir(parents=True, exist_ok=True)
    flags = ["-debug"] if mode == "debug" else ["-o:speed", "-no-bounds-check", "-disable-assert"]
    ok = True
    for name in tools:
        if name not in BUILD_TOOLS:
            continue
        src = ROOT / "odin" / name
        out_bin = out_dir / name
        env = os.environ.copy()
        if compiler == "asgard":
            cmd = ["hw-odin", "build", str(src), f"-out:{out_bin}"] + flags
        elif compiler == "asgard-head":
            cmd = ["/Users/martin/projects/hw_asgard/build/asgard-odin", "build", str(src), f"-out:{out_bin}"] + flags
        elif compiler == "llvm":
            env["HW_ODIN_COMPILER"] = "upstream"
            cmd = ["hw-odin", "build", str(src), f"-out:{out_bin}"] + flags
        else:
            print(f"ERROR: unknown compiler {compiler!r}", file=sys.stderr)
            return False
        t0 = time.perf_counter()
        p = subprocess.run(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        dt = time.perf_counter() - t0
        if p.returncode != 0:
            print(f"[BUILD FAIL] {name} ({compiler}/{mode}, {dt:.1f}s):", file=sys.stderr)
            print((p.stdout + p.stderr).decode(errors="replace"), file=sys.stderr)
            ok = False
        else:
            print(f"[BUILD OK]   {name} ({compiler}/{mode}, {dt:.1f}s)", flush=True)
    return ok


def run_cell(
    tools: list[str],
    bin_dir: Path,
    label: str,
    stress: bool,
    timeout: float,
    name_filter: str,
    verbose: bool,
) -> list[TestResult]:
    ctx = RunContext(
        bin_dir=bin_dir,
        stress=stress,
        timeout=timeout,
        name_filter=name_filter,
        verbose=verbose,
        label=label,
    )
    all_res: list[TestResult] = []
    for tool in tools:
        mod_name = f"tests.test_{tool}"
        try:
            mod = importlib.import_module(mod_name)
        except ModuleNotFoundError:
            print(f"[SKIP] {mod_name} not found", file=sys.stderr)
            continue
        t0 = time.perf_counter()
        res = mod.run_suite(ctx)
        dt = time.perf_counter() - t0
        passed = sum(1 for r in res if r.passed)
        failed = len(res) - passed
        status = "PASS" if failed == 0 else "FAIL"
        print(f"  [{status}] {label:14s} {tool:8s} {passed:3d}/{len(res):3d} passed ({dt:.2f}s)", flush=True)
        all_res.extend(res)
    return all_res


def main() -> int:
    ap = argparse.ArgumentParser(description="Validate Odin CLI tools and benchmark harness.")
    ap.add_argument("--tool", default="all", help="Comma-separated tools: odu,ojq,oawk,ofd,ogrep,harness or all")
    ap.add_argument("--mode", choices=["debug", "speed", "both"], default="both", help="Build mode(s) (default: both)")
    ap.add_argument("--compiler", choices=["asgard", "llvm", "both", "asgard-head"], default="asgard", help="Compiler(s)")
    ap.add_argument("--bin-dir", type=Path, default=None, help="Use prebuilt binaries from this directory (skips build)")
    ap.add_argument("--stress", action="store_true", help="Enable extended multi-MB, fuzz, and concurrency tests")
    ap.add_argument("--timeout", type=float, default=10.0, help="Per-command timeout seconds (default: 10)")
    ap.add_argument("--filter", default="", help="Substring filter on tool:test_name")
    ap.add_argument("-v", "--verbose", action="store_true", help="Print every test case result")
    args = ap.parse_args()

    if args.tool.strip().lower() == "all":
        tools = list(ALL_TOOLS)
    else:
        tools = [t.strip() for t in args.tool.split(",") if t.strip()]
        bad = [t for t in tools if t not in ALL_TOOLS]
        if bad:
            ap.error(f"unknown tool(s): {bad} (expected subset of {ALL_TOOLS})")

    cells: list[tuple[str, Path]] = []
    if args.bin_dir is not None:
        cells.append((args.bin_dir.name, args.bin_dir.resolve()))
    else:
        compilers = ["asgard", "llvm"] if args.compiler == "both" else [args.compiler]
        modes = ["debug", "speed"] if args.mode == "both" else [args.mode]
        for comp in compilers:
            for mode in modes:
                out_dir = ROOT / ".test-bins" / f"{comp}-{mode}"
                if not build_tools(tools, comp, mode, out_dir):
                    return 2
                cells.append((f"{comp}/{mode}", out_dir))

    grand_total = 0
    grand_passed = 0
    cell_summaries: list[tuple[str, int, int]] = []

    for label, bin_dir in cells:
        print(f"\n=== Running test suite ({label}) ===", flush=True)
        res = run_cell(tools, bin_dir, label, args.stress, args.timeout, args.filter, args.verbose)
        passed = sum(1 for r in res if r.passed)
        grand_total += len(res)
        grand_passed += passed
        cell_summaries.append((label, passed, len(res)))

    print("\n=== Summary ===")
    for label, p, tot in cell_summaries:
        print(f"  {label:16s}: {p}/{tot} passed ({tot - p} failed)")
    print(f"  TOTAL           : {grand_passed}/{grand_total} passed ({grand_total - grand_passed} failed)")
    return 0 if grand_passed == grand_total and grand_total > 0 else 1


if __name__ == "__main__":
    sys.exit(main())
