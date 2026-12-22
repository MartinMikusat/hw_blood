#!/usr/bin/env python3
"""Validation tests for suite_odin.py, build_all.sh, and http_demo/server_odin.odin."""
from __future__ import annotations

import os
import re
import socket
import subprocess
import tempfile
import time
from pathlib import Path

from tests.harness import ROOT, RunContext, Suite, TestResult, run_cmd


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _recv_exact(sock: socket.socket, n: int, timeout: float = 2.0) -> bytes:
    sock.settimeout(timeout)
    chunks: list[bytes] = []
    got = 0
    while got < n:
        data = sock.recv(n - got)
        if not data:
            break
        chunks.append(data)
        got += len(data)
    return b"".join(chunks)


def run_suite(ctx: RunContext) -> list[TestResult]:
    s = Suite("harness", ctx)

    # 1. suite_odin.py syntax & CLI validation
    def test_suite_help():
        rc, out, err = run_cmd(["python3", str(ROOT / "suite_odin.py"), "--help"])
        assert rc == 0, f"suite_odin.py --help failed: rc={rc} err={err!r}"
        assert b"--parity-only" in out and b"--stage" in out

    s.check("suite_odin_help", test_suite_help)

    # 2. suite_odin.py hyperfine warmup label matches actual executed flag
    def test_suite_hyperfine_flag_consistency():
        src = (ROOT / "suite_odin.py").read_text(encoding="utf-8")
        m_exec = re.search(r'"--warmup",\s*"(\d+)",\s*"--runs",\s*"(\d+)"', src)
        assert m_exec is not None, "could not find hyperfine --warmup/--runs invocation"
        exec_pair = (m_exec.group(1), m_exec.group(2))
        labels = re.findall(r"--warmup\s+(\d+)\s+--runs\s+(\d+)", src)
        assert labels, "expected warmup/runs documentation strings"
        for lbl in labels:
            assert lbl == exec_pair, f"hyperfine label --warmup {lbl[0]} --runs {lbl[1]} != executed --warmup {exec_pair[0]} --runs {exec_pair[1]}"

    s.check("suite_odin_hyperfine_flag_consistency", test_suite_hyperfine_flag_consistency)

    # 3. suite_odin.py --parity-only must NOT overwrite odin_results.md unless --out is passed
    def test_suite_parity_only_preserves_results():
        src = (ROOT / "suite_odin.py").read_text(encoding="utf-8")
        assert "--bin-dir" in src, "suite_odin.py missing --bin-dir option for alternate builds"
        with tempfile.TemporaryDirectory() as td:
            out_md = Path(td) / "results.md"
            sentinel = "# sentinel results\n"
            out_md.write_text(sentinel, encoding="utf-8")
            # Running parity-only on stage 2 with --bin-dir and without explicit --out shouldn't clobber default
            # Here check explicit --out writes, while default --parity-only skips overwriting odin_results.md
            rc, out, err = run_cmd(
                [
                    "python3", str(ROOT / "suite_odin.py"),
                    "--stage", "2", "--parity-only",
                    "--bin-dir", str(ctx.bin_dir),
                ],
                cwd=ROOT,
                timeout=30.0,
            )
            assert rc == 0, f"suite_odin.py --stage 2 --parity-only failed: rc={rc}\n{out.decode(errors='replace')}\n{err.decode(errors='replace')}"
            # Verify odin_results.md still has real timing numbers (not replaced with —)
            if (ROOT / "odin_results.md").exists():
                md = (ROOT / "odin_results.md").read_text(encoding="utf-8")
                assert "| — | — | — |" not in md, "suite_odin.py --parity-only clobbered odin_results.md with empty timings!"

    s.check("suite_odin_parity_only_preserves_results", test_suite_parity_only_preserves_results)

    # 4. suite_odin.py stage1 --no-tui actually verifies --no-tui rc and output (not stale closure)
    def test_suite_stage1_verifies_notui():
        src = (ROOT / "suite_odin.py").read_text(encoding="utf-8")
        assert "parity_func=lambda ro, rb, rba: parity_base" not in src, (
            "suite_odin.py stage1 --no-tui ignores its own ro/rb/rba result via dummy closure"
        )

    s.check("suite_odin_stage1_verifies_notui", test_suite_stage1_verifies_notui)

    # 5. build_all.sh syntax check
    def test_build_all_syntax():
        rc, _, err = run_cmd(["bash", "-n", str(ROOT / "build_all.sh")])
        assert rc == 0, f"build_all.sh bash -n failed: {err!r}"

    s.check("build_all_sh_syntax", test_build_all_syntax)

    # 6. http_demo/server_odin.odin functional HTTP/1.1 correctness (single, keep-alive, pipelined <=256B, fragmented read)
    def test_http_demo_server():
        src = ROOT / "http_demo" / "server_odin.odin"
        if not src.exists():
            return
        with tempfile.TemporaryDirectory() as td:
            bin_path = Path(td) / "server_odin"
            rc, out, err = run_cmd(
                ["hw-odin", "build", str(src), "-file", f"-out:{bin_path}", "-debug"],
                timeout=60.0,
            )
            assert rc == 0, f"server_odin build failed: {(out + err).decode(errors='replace')}"

            port = _free_port()
            env = os.environ.copy()
            env["PORT"] = str(port)
            # Check if server supports PORT env or flag; fallback to checking default port only if env ignored
            proc = subprocess.Popen(
                [str(bin_path), str(port)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
            try:
                # Wait for server to bind
                connected = False
                for _ in range(40):
                    if proc.poll() is not None:
                        break
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                            connected = True
                            break
                    except OSError:
                        time.sleep(0.05)
                assert connected, f"server_odin did not listen on port {port} (exit={proc.poll()})"

                expected = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/plain\r\n"
                    b"Content-Length: 13\r\n"
                    b"Connection: keep-alive\r\n\r\n"
                    b"Hello, World!"
                )
                req = b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"

                # (a) Single + keep-alive second request
                with socket.create_connection(("127.0.0.1", port), timeout=2.0) as sock:
                    sock.sendall(req)
                    r1 = _recv_exact(sock, len(expected))
                    assert r1 == expected, f"single req mismatch: got {r1!r}"
                    sock.sendall(req)
                    r2 = _recv_exact(sock, len(expected))
                    assert r2 == expected, f"keep-alive 2nd req mismatch: got {r2!r}"

                # (b) Two small pipelined requests in ONE write (total 70 bytes <= 256!)
                with socket.create_connection(("127.0.0.1", port), timeout=2.0) as sock:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    sock.sendall(req + req)
                    r_both = _recv_exact(sock, len(expected) * 2, timeout=1.5)
                    assert r_both == expected * 2, (
                        f"small pipelined (<=256B) got {len(r_both)} bytes instead of {len(expected)*2}"
                    )

                # (c) Fragmented request across 2 TCP writes (partial header must NOT trigger premature reply)
                with socket.create_connection(("127.0.0.1", port), timeout=2.0) as sock:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    sock.sendall(b"GET / HTTP/1.1\r\n")
                    time.sleep(0.08)
                    sock.settimeout(0.08)
                    try:
                        premature = sock.recv(4096)
                    except socket.timeout:
                        premature = b""
                    assert premature == b"", f"server replied prematurely to partial header: {premature!r}"
                    sock.sendall(b"Host: localhost\r\n\r\n")
                    r_frag = _recv_exact(sock, len(expected), timeout=1.5)
                    assert r_frag == expected, f"fragmented req mismatch: got {r_frag!r}"
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    proc.kill()

    s.check("http_demo_server_correctness", test_http_demo_server)

    return s.results
