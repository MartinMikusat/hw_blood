#!/usr/bin/env python3
"""Differential validation tests for odu against du (and bdu where relevant).

Every fixture lives inside an isolated ``tempfile.TemporaryDirectory()`` so the
suite is deterministic, hermetic and fast in the default (non-stress) mode.
"""
from __future__ import annotations

import json
import os
import stat
import tempfile
from contextlib import contextmanager
from pathlib import Path

from tests.harness import BLOOD, REFS, RunContext, Suite, TestResult, first_diff, run_cmd, short_repr

DU = REFS["du"]
BDU = BLOOD["bdu"]

# Fields emitted by `odu --json` (print_result in odin/odu/main.odin).
NUM_FIELDS = (
    "total_bytes",
    "disk_bytes",
    "apparent_bytes",
    "file_count",
    "symlink_count",
    "dir_count",
)


# ---------------------------------------------------------------------------
# fixture helpers
# ---------------------------------------------------------------------------
def _mkfile(path: Path, size: int = 0) -> Path:
    """Create ``path`` (and parents) holding ``size`` bytes."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as f:
        if size > 0:
            f.write(b"x" * size)
    return path


@contextmanager
def _locked(path: Path):
    """chmod ``path`` to 0o000 for the duration of the block, always restoring."""
    old = stat.S_IMODE(path.stat().st_mode)
    os.chmod(path, 0o000)
    try:
        yield
    finally:
        os.chmod(path, old)


def _kb(out: bytes) -> int:
    """First integer (KiB) of a `du -sk` / `odu -sk` line."""
    toks = out.decode("utf-8", errors="replace").split()
    assert toks, f"cannot parse KiB total from empty output: {short_repr(out)}"
    try:
        return int(toks[0])
    except ValueError:
        raise AssertionError(f"cannot parse KiB total: {short_repr(out)}") from None


def _json_obj(out: bytes, what: str) -> dict:
    assert out.strip(), f"{what}: empty stdout"
    try:
        obj = json.loads(out.decode("utf-8"))
    except Exception as e:  # noqa: BLE001 - any decode/parse failure is a test failure
        raise AssertionError(f"{what}: invalid JSON ({e}): {short_repr(out)}") from None
    assert isinstance(obj, dict), f"{what}: JSON root is {type(obj).__name__}, want object"
    return obj


def _fields(out: bytes, what: str) -> dict:
    obj = _json_obj(out, what)
    missing = [f for f in NUM_FIELDS if f not in obj]
    assert not missing, f"{what}: missing field(s) {missing}: {short_repr(out)}"
    return obj


def run_suite(ctx: RunContext) -> list[TestResult]:
    s = Suite("odu", ctx)
    tmo = ctx.timeout

    # --- local command helpers -------------------------------------------
    def du_sk(cwd: Path, *args: str):
        return run_cmd([DU, "-sk", *args], cwd=cwd, timeout=tmo)

    def bdu_json(cwd: Path, *args: str):
        return run_cmd([BDU, "--json", *args], cwd=cwd, timeout=tmo)

    def sk_parity(name: str, cwd: Path, *args: str) -> None:
        """Exact stdout + exact rc parity for `odu -sk ARGS` vs `du -sk ARGS`."""
        s.check_parity(name, ["-sk", *args], [DU, "-sk", *args], cwd=cwd)

    def json_vs_du(name: str, cwd: Path, *args: str) -> None:
        """`--json` parses and total_bytes == du -sk total * 1024."""

        def fn() -> None:
            o_rc, o_out, o_err = s.run_tool(["--json", *args], cwd=cwd)
            r_rc, r_out, r_err = du_sk(cwd, *args)
            assert o_rc == 0, f"odu --json rc={o_rc} stderr={short_repr(o_err)}"
            assert r_rc == 0, f"du -sk rc={r_rc} stderr={short_repr(r_err)}"
            obj = _fields(o_out, "odu --json")
            want = _kb(r_out) * 1024
            assert obj["total_bytes"] == want, (
                f"total_bytes {obj['total_bytes']} != du {_kb(r_out)} KiB * 1024 = {want}"
            )

        s.check(name, fn)

    def no_tui_vs_json(name: str, cwd: Path) -> None:
        """`--no-tui` rc==0 and its byte count == `--json` total_bytes."""

        def fn() -> None:
            rc_t, out_t, err_t = s.run_tool(["--no-tui", "."], cwd=cwd, timeout=tmo)
            rc_j, out_j, err_j = s.run_tool(["--json", "."], cwd=cwd, timeout=tmo)
            assert rc_t == 0, f"odu --no-tui rc={rc_t} stderr={short_repr(err_t)}"
            assert rc_j == 0, f"odu --json rc={rc_j} stderr={short_repr(err_j)}"
            obj = _fields(out_j, "odu --json")
            got = _kb(out_t)
            assert got == obj["total_bytes"], (
                f"--no-tui count {got} != --json total_bytes {obj['total_bytes']}: "
                f"{short_repr(out_t)}"
            )

        s.check(name, fn)

    def mt_determinism(name: str, cwd: Path, joins: tuple[int, ...] = (1, 4, 8)) -> None:
        """-j1 / -j4 / -j8 must be byte-identical and match du -sk."""

        def fn() -> None:
            outs: dict[int, bytes] = {}
            for j in joins:
                rc, out, err = s.run_tool(["-sk", f"-j{j}", "."], cwd=cwd, timeout=tmo)
                assert rc == 0, f"odu -j{j} rc={rc} stderr={short_repr(err)}"
                outs[j] = out
            r_rc, r_out, r_err = du_sk(cwd, ".")
            assert r_rc == 0, f"du -sk rc={r_rc} stderr={short_repr(r_err)}"
            base = outs[joins[0]]
            for j, out in outs.items():
                assert out == base, f"-j{j} vs -j{joins[0]}: " + first_diff(out, base)
            assert base == r_out, f"odu -j{joins[0]} vs du -sk: " + first_diff(base, r_out)

        s.check(name, fn)

    def expect_nonzero(name: str, args: list[str], cwd: Path, why: str) -> None:
        def fn() -> None:
            rc, out, err = s.run_tool(args, cwd=cwd, timeout=tmo)
            assert rc != 0, f"{why}: expected non-zero rc, got {rc} (stdout={short_repr(out)})"
            assert err.strip(), f"{why}: expected non-empty stderr (stdout={short_repr(out)})"

        s.check(name, fn)

    # ===================================================================
    with tempfile.TemporaryDirectory() as td:
        base = Path(td)

        # ---------------- 1. basic directory trees ----------------------
        empty = base / "empty_dir"
        empty.mkdir()
        sk_parity("basic/empty_dir", empty)
        json_vs_du("basic/empty_dir_json", empty)
        no_tui_vs_json("basic/empty_dir_no_tui", empty)

        nested = base / "nested"
        _mkfile(nested / "top.txt", 400)
        _mkfile(nested / "a" / "one.txt", 1200)
        _mkfile(nested / "a" / "b" / "two.txt", 2400)
        _mkfile(nested / "a" / "b" / "c" / "three.txt", 4800)
        _mkfile(nested / "a" / "d" / "four.txt", 90)
        sk_parity("basic/nested_dirs", nested)
        json_vs_du("basic/nested_dirs_json", nested)
        no_tui_vs_json("basic/nested_dirs_no_tui", nested)

        sizes = base / "sizes"
        _mkfile(sizes / "empty.bin", 0)
        _mkfile(sizes / "small.bin", 1)
        _mkfile(sizes / "medium.bin", 8 * 1024 + 7)
        _mkfile(sizes / "dir" / "also_empty.bin", 0)
        _mkfile(sizes / "dir" / "odd.bin", 4097)
        sk_parity("basic/sizes_small_medium_empty", sizes)
        json_vs_du("basic/sizes_json", sizes)

        dots = base / "dotfiles"
        _mkfile(dots / ".hidden", 700)
        _mkfile(dots / ".git" / "config", 130)
        _mkfile(dots / ".git" / "objects" / ".keep", 0)
        _mkfile(dots / "visible.txt", 250)
        sk_parity("basic/dotfiles", dots)
        json_vs_du("basic/dotfiles_json", dots)

        # single file argument (not a directory)
        single = _mkfile(base / "single.bin", 6144)
        sk_parity("basic/single_file_arg", base, single.name)
        json_vs_du("basic/single_file_arg_json", base, single.name)
        sk_parity("basic/empty_file_arg", sizes, "empty.bin")

        # symlink handed in as the root argument: lstat semantics, no follow
        link_root = base / "link_root"
        link_root.mkdir()
        real = _mkfile(link_root / "real.bin", 10240)
        os.symlink(real.name, link_root / "alias.bin")

        def symlink_root_arg() -> None:
            rc, out, err = s.run_tool(["-sk", "alias.bin"], cwd=link_root, timeout=tmo)
            r_rc, r_out, r_err = du_sk(link_root, "alias.bin")
            assert rc == r_rc, f"rc got {rc} != want {r_rc} (stderr={short_repr(err)})"
            assert out == r_out, "stdout " + first_diff(out, r_out)
            rc_j, out_j, _err_j = s.run_tool(["--json", "alias.bin"], cwd=link_root, timeout=tmo)
            assert rc_j == 0, "odu --json symlink root failed"
            obj = _fields(out_j, "odu --json symlink root")
            assert obj["symlink_count"] == 1, f"symlink_count {obj['symlink_count']} != 1"
            assert obj["file_count"] == 0, f"file_count {obj['file_count']} != 0 (followed link?)"
            assert obj["total_bytes"] == _kb(r_out) * 1024, (
                f"total_bytes {obj['total_bytes']} != du {_kb(r_out)} KiB * 1024"
            )

        s.check("basic/symlink_root_arg_lstat", symlink_root_arg)

        # ---------------- 2. hardlinks ----------------------------------
        hl_same = base / "hl_same"
        src = _mkfile(hl_same / "orig.bin", 20 * 1024)
        os.link(src, hl_same / "copy1.bin")
        _mkfile(hl_same / "other.bin", 512)
        sk_parity("hardlinks/same_dir", hl_same)
        json_vs_du("hardlinks/same_dir_json", hl_same)

        hl_x = base / "hl_cross"
        xsrc = _mkfile(hl_x / "x" / "obj.bin", 12 * 1024)
        (hl_x / "y").mkdir(parents=True)
        os.link(xsrc, hl_x / "y" / "obj.bin")
        _mkfile(hl_x / "y" / "extra.bin", 300)
        sk_parity("hardlinks/across_siblings", hl_x)
        json_vs_du("hardlinks/across_siblings_json", hl_x)

        hl_n = base / "hl_nested"
        nsrc = _mkfile(hl_n / "a" / "deep.bin", 9 * 1024)
        (hl_n / "a" / "b" / "c").mkdir(parents=True)
        os.link(nsrc, hl_n / "a" / "b" / "c" / "deep.bin")
        os.link(nsrc, hl_n / "a" / "b" / "deep.bin")
        _mkfile(hl_n / "a" / "b" / "sibling.bin", 777)
        sk_parity("hardlinks/nested_cross_dirs", hl_n)
        json_vs_du("hardlinks/nested_cross_dirs_json", hl_n)

        hl3 = base / "hl_three"
        tsrc = _mkfile(hl3 / "t0.bin", 6 * 1024)
        os.link(tsrc, hl3 / "t1.bin")
        os.link(tsrc, hl3 / "t2.bin")
        sk_parity("hardlinks/three_links", hl3)
        json_vs_du("hardlinks/three_links_json", hl3)
        mt_determinism("hardlinks/three_links_mt", hl3)

        # > 32 links: exercises the open-addressing hardlink hash-table sizing
        hl_many = base / "hl_many"
        msrc = _mkfile(hl_many / "inode0.bin", 4096)
        for i in range(1, 40):
            os.link(msrc, hl_many / f"inode{i:02d}.bin")
        sk_parity("hardlinks/many_links_40", hl_many)
        json_vs_du("hardlinks/many_links_40_json", hl_many)
        mt_determinism("hardlinks/many_links_40_mt", hl_many)

        # hardlinked directories of links, spread over threads
        hl_spread = base / "hl_spread"
        ssrc = _mkfile(hl_spread / "shared" / "seed.bin", 8192)
        os.link(ssrc, hl_spread / "shared" / "seed2.bin")
        for d in range(12):
            sub = hl_spread / f"d{d:02d}"
            sub.mkdir(parents=True)
            # one link per directory to the same inode
            os.link(ssrc, sub / "seed.bin")
            _mkfile(sub / "own.bin", 100 * (d + 1))
        sk_parity("hardlinks/spread_across_dirs", hl_spread)
        json_vs_du("hardlinks/spread_across_dirs_json", hl_spread)
        mt_determinism("hardlinks/spread_across_dirs_mt", hl_spread, joins=(1, 2, 4, 8))

        if ctx.stress:
            hl_big = base / "hl_big"
            bsrc = _mkfile(hl_big / "seed.bin", 4096)
            for i in range(1, 256):
                os.link(bsrc, hl_big / f"l{i:03d}.bin")
            sk_parity("hardlinks/many_links_256", hl_big)
            mt_determinism("hardlinks/many_links_256_mt", hl_big)

        # separated `-j 4` form (value consumed as a distinct argv entry)
        def separate_j_flag() -> None:
            rc_a, out_a, err_a = s.run_tool(["-sk", "-j", "1", "."], cwd=hl_spread, timeout=tmo)
            rc_b, out_b, err_b = s.run_tool(["-sk", "-j", "4", "."], cwd=hl_spread, timeout=tmo)
            assert rc_a == 0, f"-j 1 rc={rc_a} stderr={short_repr(err_a)}"
            assert rc_b == 0, f"-j 4 rc={rc_b} stderr={short_repr(err_b)}"
            assert out_a == out_b, "-j 1 vs -j 4: " + first_diff(out_a, out_b)
            r_rc, r_out, _ = du_sk(hl_spread, ".")
            assert out_a == r_out, "-j 1 vs du -sk: " + first_diff(out_a, r_out)

        s.check("hardlinks/threads_separated_form", separate_j_flag)

        # ---------------- 3. symlinks -----------------------------------
        sl = base / "symlinks"
        target = _mkfile(sl / "target.bin", 16 * 1024)
        os.symlink("target.bin", sl / "to_file.bin")
        os.symlink("missing_is_here", sl / "broken.bin")
        os.symlink("..", sl / "to_parent")
        os.symlink("self_loop", sl / "self_loop")
        _mkfile(sl / "data" / "inner.bin", 2048)
        sk_parity("symlinks/mixed_tree", sl)
        json_vs_du("symlinks/mixed_tree_json", sl)
        mt_determinism("symlinks/mixed_tree_mt", sl)

        def symlink_semantics() -> None:
            rc, out, err = s.run_tool(["--json", "."], cwd=sl, timeout=tmo)
            assert rc == 0, f"odu --json rc={rc} stderr={short_repr(err)}"
            obj = _fields(out, "odu --json symlinks")
            # to_file, broken, to_parent, self_loop
            assert obj["symlink_count"] == 4, (
                f"symlink_count {obj['symlink_count']} != 4 (followed a symlink?)"
            )
            assert obj["file_count"] == 2, (
                f"file_count {obj['file_count']} != 2 (target.bin + inner.bin)"
            )
            assert obj["dir_count"] == 2, (
                f"dir_count {obj['dir_count']} != 2 ('.', 'data'; the '..' link is NOT followed)"
            )

        s.check("symlinks/not_followed_counts", symlink_semantics)

        # loop safety: symlink to parent must terminate quickly and match du
        loop_root = base / "symlink_loop"
        _mkfile(loop_root / "sub" / "leaf.bin", 5000)
        os.symlink("..", loop_root / "sub" / "up")
        os.symlink(".", loop_root / "sub" / "here")

        def loop_safety() -> None:
            rc, out, err = s.run_tool(["-sk", "."], cwd=loop_root, timeout=min(tmo, 5.0))
            assert rc == 0, f"odu rc={rc} on symlink loop stderr={short_repr(err)}"
            r_rc, r_out, _ = du_sk(loop_root, ".")
            assert r_rc == 0, f"du rc={r_rc} on symlink loop"
            assert out == r_out, "stdout " + first_diff(out, r_out)

        s.check("symlinks/parent_dir_loop_terminates", loop_safety)

        broken = base / "symlink_broken"
        broken.mkdir()
        os.symlink("/definitely/not/a/real/path", broken / "dangling")
        _mkfile(broken / "ok.bin", 1000)
        sk_parity("symlinks/broken_link_matches_du", broken)
        json_vs_du("symlinks/broken_link_json", broken)

        # ---------------- 4. backend parity (bulk vs --readdir) ---------
        backend = base / "backend"
        _mkfile(backend / "a.bin", 3000)
        _mkfile(backend / "b" / "c.bin", 1500)
        _mkfile(backend / ".dot" / "d.bin", 700)
        _mkfile(backend / "b" / "e" / "f.bin", 0)
        _mkfile(backend / "hard_a.bin", 2048)
        os.link(backend / "hard_a.bin", backend / "b" / "hard_b.bin")
        os.symlink("a.bin", backend / "sl.bin")

        def backend_parity(name: str, mode: list[str], *args: str) -> None:
            def fn() -> None:
                rc_a, out_a, err_a = s.run_tool([*mode, *args], cwd=backend, timeout=tmo)
                rc_r, out_r, err_r = s.run_tool(["--readdir", *mode, *args], cwd=backend, timeout=tmo)
                assert rc_a == 0, f"default backend rc={rc_a} stderr={short_repr(err_a)}"
                assert rc_r == 0, f"--readdir backend rc={rc_r} stderr={short_repr(err_r)}"
                assert out_a == out_r, "--readdir vs bulk: " + first_diff(out_r, out_a)

            s.check(name, fn)

        backend_parity("backend/readdir_sk", ["-sk"], ".")
        backend_parity("backend/readdir_no_tui", ["--no-tui"], ".")
        backend_parity("backend/readdir_json_bytes", ["--json"], ".")
        backend_parity("backend/readdir_default_mode", [], ".")

        def backend_json_fields() -> None:
            rc_a, out_a, err_a = s.run_tool(["--json", "."], cwd=backend, timeout=tmo)
            rc_r, out_r, err_r = s.run_tool(["--readdir", "--json", "."], cwd=backend, timeout=tmo)
            assert rc_a == 0, f"bulk --json rc={rc_a} stderr={short_repr(err_a)}"
            assert rc_r == 0, f"readdir --json rc={rc_r} stderr={short_repr(err_r)}"
            a = _fields(out_a, "bulk --json")
            b = _fields(out_r, "readdir --json")
            diffs = [f"{f}: {a[f]} != {b[f]}" for f in NUM_FIELDS if a[f] != b[f]]
            assert not diffs, "readdir vs bulk numeric fields differ: " + "; ".join(diffs)
            assert a["root"] == b["root"], f"root: {a['root']!r} != {b['root']!r}"

        s.check("backend/readdir_json_all_fields", backend_json_fields)

        # ---------------- 5. output formats & escaping ------------------
        def json_vs_bdu() -> None:
            rc_o, out_o, err_o = s.run_tool(["--json", "."], cwd=nested, timeout=tmo)
            assert rc_o == 0, f"odu --json rc={rc_o} stderr={short_repr(err_o)}"
            o = _fields(out_o, "odu --json")
            rc_b, out_b, err_b = bdu_json(nested, ".")
            if rc_b != 0:
                raise AssertionError(f"bdu --json rc={rc_b} stderr={short_repr(err_b)}")
            b = _json_obj(out_b, "bdu --json")
            assert "total_bytes" in b, f"bdu --json missing total_bytes: {short_repr(out_b)}"
            assert o["total_bytes"] == b["total_bytes"], (
                f"total_bytes odu={o['total_bytes']} != bdu={b['total_bytes']}"
            )

        s.check("format/json_total_vs_bdu", json_vs_bdu)

        def json_fields_vs_du() -> None:
            rc_o, out_o, err_o = s.run_tool(["--json", "."], cwd=backend, timeout=tmo)
            assert rc_o == 0, f"odu --json rc={rc_o} stderr={short_repr(err_o)}"
            o = _fields(out_o, "odu --json")
            r_rc, r_out, r_err = du_sk(backend, ".")
            assert r_rc == 0, f"du -sk rc={r_rc} stderr={short_repr(r_err)}"
            assert o["disk_bytes"] == _kb(r_out) * 1024, (
                f"disk_bytes {o['disk_bytes']} != du {_kb(r_out)} KiB * 1024"
            )
            assert o["total_bytes"] == o["disk_bytes"], (
                f"total_bytes {o['total_bytes']} != disk_bytes {o['disk_bytes']}"
            )
            # a.bin, b/c.bin, .dot/d.bin, b/e/f.bin, hard_a.bin + b/hard_b.bin (2 links)
            assert o["file_count"] == 6, f"file_count {o['file_count']} != 6"
            assert o["symlink_count"] == 1, f"symlink_count {o['symlink_count']} != 1"
            assert o["dir_count"] == 4, f"dir_count {o['dir_count']} != 4"
            assert o["apparent_bytes"] > 0, f"apparent_bytes {o['apparent_bytes']} <= 0"
            assert o["root"] == ".", f"root {o['root']!r} != '.'"

        s.check("format/json_all_fields_vs_du", json_fields_vs_du)

        # special characters in the reported root string
        def special_root(name: str) -> None:
            d = base / name
            _mkfile(d / "inner.bin", 700)

            def fn() -> None:
                rc, out, err = s.run_tool(["--json", name], cwd=base, timeout=tmo)
                assert rc == 0, f"odu --json {name!r} rc={rc} stderr={short_repr(err)}"
                obj = _json_obj(out, f"odu --json root={name!r}")
                assert obj.get("root") == name, (
                    f"root round-trip failed: {obj.get('root')!r} != {name!r} "
                    f"(raw={short_repr(out)})"
                )

            s.check(f"escape/json_root_{name.replace('/', '_')[:24]}", fn)

        special_root('quo"te dir')
        special_root("back\\slash dir")
        special_root("spa ced dir")
        special_root("tab\tchar dir")
        special_root("café_日本語")

        def special_sk_parity() -> None:
            errs: list[str] = []
            for name in ('quo"te dir', "back\\slash dir", "spa ced dir", "café_日本語"):
                rc, out, serr = s.run_tool(["-sk", name], cwd=base, timeout=tmo)
                r_rc, r_out, rerr = du_sk(base, name)
                if rc != r_rc:
                    errs.append(f"{name!r}: rc {rc} != {r_rc} (stderr={short_repr(serr)})")
                elif out != r_out:
                    errs.append(f"{name!r}: " + first_diff(out, r_out))
                if r_rc != 0:
                    errs.append(f"{name!r}: du rejected the fixture ({short_repr(rerr)})")
            assert not errs, "; ".join(errs)

        s.check("escape/sk_parity_special_names", special_sk_parity)

        # ---------------- 6. error handling & CLI flags -----------------
        expect_nonzero("error/nonexistent_path", ["-sk", "no_such_path_xyz"], base,
                       "non-existent path")
        expect_nonzero("error/nonexistent_path_json", ["--json", "no_such_path_xyz"], base,
                       "non-existent path (--json)")

        def nonexistent_parity() -> None:
            rc, _out, err = s.run_tool(["-sk", "no_such_path_xyz"], cwd=base, timeout=tmo)
            r_rc, _r_out, r_err = du_sk(base, "no_such_path_xyz")
            assert r_rc != 0, "du unexpectedly succeeded on a missing path"
            assert (rc == 0) == (r_rc == 0), f"rc zero-ness got {rc} want non-zero"
            assert err.strip(), "odu wrote no diagnostic to stderr"
            assert r_err.strip(), "du wrote no diagnostic to stderr"

        s.check("error/nonexistent_rc_zero_ness", nonexistent_parity)

        locked_root = base / "locked_root"
        _mkfile(locked_root / "inside.bin", 2048)

        def unreadable_root() -> None:
            with _locked(locked_root):
                rc, out, err = s.run_tool(["-sk", locked_root.name], cwd=base, timeout=tmo)
                r_rc, r_out, r_err = du_sk(base, locked_root.name)
            assert r_rc != 0, f"du unexpectedly read a 0o000 dir (stdout={short_repr(r_out)})"
            assert rc != 0, (
                f"odu must fail on an unreadable root (du rc={r_rc}), got rc=0 "
                f"(stdout={short_repr(out)})"
            )
            assert err.strip(), f"odu must report an error on stderr (stdout={short_repr(out)})"

        s.check("error/unreadable_root", unreadable_root)

        has_locked = base / "has_locked"
        _mkfile(has_locked / "sibling_a.bin", 3000)
        locked_sub = has_locked / "locked_sub"
        locked_sub.mkdir()
        _mkfile(locked_sub / "hidden.bin", 5000)
        _mkfile(has_locked / "sibling_b.bin", 1000)

        def unreadable_subdir() -> None:
            with _locked(locked_sub):
                rc, out, err = s.run_tool(["-sk", "."], cwd=has_locked, timeout=tmo)
                rc_j, out_j, err_j = s.run_tool(["--json", "."], cwd=has_locked, timeout=tmo)
                r_rc, r_out, r_err = du_sk(has_locked, ".")
            problems: list[str] = []
            if r_rc == 0:
                problems.append("du unexpectedly read the 0o000 subdirectory")
            if out != r_out:
                problems.append("stdout " + first_diff(out, r_out))
            if rc == 0:
                problems.append(f"odu rc=0 but du rc={r_rc} (stderr={short_repr(err)})")
            if not err.strip():
                problems.append("odu wrote no diagnostic to stderr")
            if rc_j == 0:
                problems.append(
                    f"odu --json rc=0 on unreadable subdir (stderr={short_repr(err_j)})"
                )
            assert not problems, "; ".join(problems)
            # readable siblings are still accounted for
            obj = _fields(out_j, "odu --json unreadable subdir")
            assert obj["total_bytes"] > 0, "readable siblings not counted at all"
            assert obj["file_count"] >= 2, (
                f"file_count {obj['file_count']} < 2: readable siblings dropped"
            )

        s.check("error/unreadable_subdir", unreadable_subdir)

        # multiple path arguments
        multi = base / "multi"
        _mkfile(multi / "dir1" / "a.bin", 1200)
        _mkfile(multi / "dir1" / "b" / "b.bin", 300)
        _mkfile(multi / "dir2" / "c.bin", 2500)
        _mkfile(multi / "dir3" / "d" / "e.bin", 40)

        def multiple_paths() -> None:
            args = ["-sk", "dir1", "dir2"]
            rc, out, err = s.run_tool(args, cwd=multi, timeout=tmo)
            r_rc, r_out, r_err = du_sk(multi, "dir1", "dir2")
            assert r_rc == 0, f"du -sk dir1 dir2 rc={r_rc} stderr={short_repr(r_err)}"
            assert out == r_out, "stdout " + first_diff(out, r_out)
            assert rc == r_rc, f"rc got {rc} != want {r_rc} (stderr={short_repr(err)})"

        s.check("args/multiple_paths", multiple_paths)

        def multiple_paths_three() -> None:
            args = ["-sk", "dir1", "dir2", "dir3"]
            rc, out, err = s.run_tool(args, cwd=multi, timeout=tmo)
            r_rc, r_out, _r_err = du_sk(multi, "dir1", "dir2", "dir3")
            assert r_rc == 0, f"du -sk on three dirs rc={r_rc}"
            assert out == r_out, "stdout " + first_diff(out, r_out)
            assert rc == r_rc, f"rc got {rc} != want {r_rc} (stderr={short_repr(err)})"

        s.check("args/multiple_paths_three", multiple_paths_three)

        # `--` separator before a directory whose name starts with '-'
        weird = base / "weird"
        _mkfile(weird / "-weird_dir" / "f.bin", 900)

        def dashdash_separator() -> None:
            rc, out, err = s.run_tool(["-sk", "--", "-weird_dir"], cwd=weird, timeout=tmo)
            r_rc, r_out, r_err = du_sk(weird, "--", "-weird_dir")
            assert r_rc == 0, f"du -sk -- -weird_dir rc={r_rc} stderr={short_repr(r_err)}"
            assert rc == r_rc, f"rc got {rc} != want {r_rc} (stderr={short_repr(err)})"
            assert out == r_out, "stdout " + first_diff(out, r_out)

        s.check("args/dashdash_weird_dir", dashdash_separator)

        expect_nonzero("args/unknown_flag", ["--bogus-flag", "-sk", "."], nested,
                       "unknown flag")
        expect_nonzero("args/invalid_j_value", ["-j", "abc", "-sk", "."], nested,
                       "invalid -j value")
        expect_nonzero("args/invalid_j_attached", ["-jxyz", "-sk", "."], nested,
                       "invalid attached -j value")
        expect_nonzero("args/missing_j_value", ["-sk", ".", "-j"], nested,
                       "missing -j value")

        # ---------------- 7. deep & wide trees --------------------------
        deep = base / "deep"
        cur = deep
        for _ in range(90):  # > MAX_DFS_DEPTH (64) in odin/odu/main.odin
            cur = cur / "d"
            cur.mkdir(parents=True)
        _mkfile(cur / "leaf.bin", 4096)
        sk_parity("tree/deep_90_dirs", deep)
        json_vs_du("tree/deep_90_dirs_json", deep)

        wide = base / "wide"
        for i in range(300):
            _mkfile(wide / f"f{i:03d}.bin", 64 + (i % 17))
        for j in range(80):
            sub = wide / f"sub{j:02d}"
            _mkfile(sub / "a.bin", 1024)
            _mkfile(sub / "b.bin", 128)
        sk_parity("tree/wide_300_files_80_dirs", wide)
        mt_determinism("tree/wide_mt_j1_j8", wide, joins=(1, 8))
        json_vs_du("tree/wide_json", wide)

        def wide_json_threads() -> None:
            rc_1, out_1, err_1 = s.run_tool(["--json", "-j1", "."], cwd=wide, timeout=tmo)
            rc_8, out_8, err_8 = s.run_tool(["--json", "-j8", "."], cwd=wide, timeout=tmo)
            assert rc_1 == 0, f"-j1 --json rc={rc_1} stderr={short_repr(err_1)}"
            assert rc_8 == 0, f"-j8 --json rc={rc_8} stderr={short_repr(err_8)}"
            a = _fields(out_1, "odu --json -j1")
            b = _fields(out_8, "odu --json -j8")
            diffs = [f"{f}: {a[f]} != {b[f]}" for f in NUM_FIELDS if a[f] != b[f]]
            assert not diffs, "-j1 vs -j8 --json field drift: " + "; ".join(diffs)

        s.check("tree/wide_json_thread_determinism", wide_json_threads)

    return s.results
