#!/usr/bin/env python3
"""Shared differential testing harness for Odin CLI tools vs ground-truth baselines."""
from __future__ import annotations

import hashlib
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

ROOT = Path(__file__).resolve().parent.parent

REFS = {
    "du": "/usr/bin/du",
    "jq": "/opt/homebrew/bin/jq",
    "awk": "/usr/bin/awk",
    "fd": "/opt/homebrew/bin/fd",
    "rg": "/opt/homebrew/bin/rg",
}

BLOOD = {
    "bdu": "/Users/martin/.local/bin/bdu",
    "bjq": "/Users/martin/.local/bin/bjq",
    "bawk": "/Users/martin/.local/bin/bawk",
    "bfd": "/Users/martin/.local/bin/bfd",
    "bgrep": "/Users/martin/.local/bin/bgrep",
}


@dataclass
class RunContext:
    bin_dir: Path
    stress: bool = False
    timeout: float = 10.0
    name_filter: str = ""
    verbose: bool = False
    label: str = ""

    def tool_bin(self, name: str) -> str:
        return str(self.bin_dir / name)


@dataclass
class TestResult:
    tool: str
    name: str
    passed: bool
    detail: str = ""
    duration_ms: float = 0.0


def norm_lines(data: bytes, sort_lines: bool) -> bytes:
    if not sort_lines:
        return data
    lines = sorted(data.splitlines())
    return b"\n".join(lines) + (b"\n" if lines else b"")


def short_repr(data: bytes, limit: int = 120) -> str:
    if len(data) <= limit:
        return repr(data)
    return repr(data[:limit]) + f"... ({len(data)} bytes)"


def first_diff(a: bytes, b: bytes) -> str:
    la = a.splitlines()
    lb = b.splitlines()
    if len(la) != len(lb):
        head = f"lines {len(la)}!={len(lb)}"
    else:
        head = f"bytes {len(a)}!={len(b)}"
    for i, (x, y) in enumerate(zip(la, lb), 1):
        if x != y:
            return f"{head}; line {i}: got {short_repr(x, 80)} vs want {short_repr(y, 80)}"
    if a != b:
        sa = hashlib.sha256(a).hexdigest()[:10]
        sb = hashlib.sha256(b).hexdigest()[:10]
        return f"{head}; sha {sa}!={sb}"
    return head


def run_cmd(
    cmd: list[str],
    cwd: Path | None = None,
    stdin: bytes | None = None,
    timeout: float = 10.0,
    env: dict[str, str] | None = None,
) -> tuple[int, bytes, bytes]:
    try:
        p = subprocess.run(
            cmd,
            cwd=cwd,
            input=stdin if stdin is not None else b"",
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
            env=env,
        )
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -999, b"", f"TIMEOUT after {timeout:.1f}s".encode()
    except FileNotFoundError as e:
        return -998, b"", f"NOT FOUND: {e}".encode()


class Suite:
    def __init__(self, tool: str, ctx: RunContext):
        self.tool = tool
        self.ctx = ctx
        self.results: list[TestResult] = []

    def _should_run(self, name: str) -> bool:
        if not self.ctx.name_filter:
            return True
        full = f"{self.tool}:{name}"
        return self.ctx.name_filter.lower() in full.lower()

    def _record(self, name: str, passed: bool, detail: str, dt_ms: float) -> None:
        self.results.append(TestResult(self.tool, name, passed, detail, dt_ms))
        if self.ctx.verbose or not passed:
            tag = "PASS" if passed else "FAIL"
            prefix = f"[{self.ctx.label}] " if self.ctx.label else ""
            msg = f"  {prefix}[{tag}] {self.tool}/{name} ({dt_ms:.1f}ms)"
            if detail and not passed:
                msg += f"\n      {detail}"
            print(msg, flush=True)

    def run_tool(
        self,
        args: list[str],
        cwd: Path | None = None,
        stdin: bytes | None = None,
        timeout: float | None = None,
        env: dict[str, str] | None = None,
    ) -> tuple[int, bytes, bytes]:
        return run_cmd(
            [self.ctx.tool_bin(self.tool)] + args,
            cwd=cwd,
            stdin=stdin,
            timeout=timeout if timeout is not None else self.ctx.timeout,
            env=env,
        )

    def check(self, name: str, fn: Callable[[], None]) -> None:
        if not self._should_run(name):
            return
        t0 = time.perf_counter()
        try:
            fn()
            self._record(name, True, "", (time.perf_counter() - t0) * 1000.0)
        except AssertionError as e:
            self._record(name, False, str(e), (time.perf_counter() - t0) * 1000.0)
        except Exception as e:
            self._record(name, False, f"{type(e).__name__}: {e}", (time.perf_counter() - t0) * 1000.0)

    def check_parity(
        self,
        name: str,
        odin_args: list[str],
        ref_cmd: list[str],
        cwd: Path | None = None,
        stdin: bytes | None = None,
        sort_lines: bool = False,
        check_rc: bool = True,
        exact_rc: bool = True,
        check_stdout: bool = True,
        timeout: float | None = None,
        normalizer: Callable[[bytes], bytes] | None = None,
        env: dict[str, str] | None = None,
    ) -> None:
        if not self._should_run(name):
            return
        t0 = time.perf_counter()
        tout = timeout if timeout is not None else self.ctx.timeout
        o_rc, o_out, o_err = self.run_tool(odin_args, cwd=cwd, stdin=stdin, timeout=tout, env=env)
        r_rc, r_out, r_err = run_cmd(ref_cmd, cwd=cwd, stdin=stdin, timeout=tout, env=env)
        dt_ms = (time.perf_counter() - t0) * 1000.0

        errs: list[str] = []
        if o_rc == -999:
            errs.append(f"odin TIMED OUT after {tout:.1f}s")
        elif r_rc == -999:
            errs.append(f"ref TIMED OUT after {tout:.1f}s")
        else:
            if check_rc:
                if exact_rc and o_rc != r_rc:
                    errs.append(f"rc got {o_rc} != want {r_rc}")
                elif not exact_rc and (o_rc == 0) != (r_rc == 0):
                    errs.append(f"rc zero-ness got {o_rc} vs want {r_rc}")
            if check_stdout:
                oa = normalizer(o_out) if normalizer else o_out
                rb = normalizer(r_out) if normalizer else r_out
                oa = norm_lines(oa, sort_lines)
                rb = norm_lines(rb, sort_lines)
                if oa != rb:
                    errs.append("stdout " + first_diff(oa, rb))
        if errs:
            detail = "; ".join(errs)
            if o_err:
                detail += f" | odin_stderr={short_repr(o_err, 120)}"
            if r_err and o_rc != r_rc:
                detail += f" | ref_stderr={short_repr(r_err, 120)}"
            self._record(name, False, detail, dt_ms)
        else:
            self._record(name, True, "", dt_ms)

    def check_fast_vs_nofast(
        self,
        name: str,
        args: list[str],
        cwd: Path | None = None,
        stdin: bytes | None = None,
        sort_lines: bool = False,
        timeout: float | None = None,
    ) -> None:
        if not self._should_run(name):
            return
        t0 = time.perf_counter()
        tout = timeout if timeout is not None else self.ctx.timeout
        f_rc, f_out, f_err = self.run_tool(args, cwd=cwd, stdin=stdin, timeout=tout)
        n_rc, n_out, n_err = self.run_tool(["--no-fast"] + args, cwd=cwd, stdin=stdin, timeout=tout)
        dt_ms = (time.perf_counter() - t0) * 1000.0

        errs: list[str] = []
        if f_rc != n_rc:
            errs.append(f"rc fast={f_rc} != no-fast={n_rc}")
        fa = norm_lines(f_out, sort_lines)
        na = norm_lines(n_out, sort_lines)
        if fa != na:
            errs.append("stdout fast vs no-fast: " + first_diff(fa, na))
        if errs:
            detail = "; ".join(errs)
            if f_err or n_err:
                detail += f" | fast_err={short_repr(f_err, 80)} nofast_err={short_repr(n_err, 80)}"
            self._record(name, False, detail, dt_ms)
        else:
            self._record(name, True, "", dt_ms)
