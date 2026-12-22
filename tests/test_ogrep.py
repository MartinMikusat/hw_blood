#!/usr/bin/env python3
"""Exhaustive differential tests for ogrep vs ripgrep (/opt/homebrew/bin/rg).

All fixtures are isolated tempfile.TemporaryDirectory() trees. Most cases are
exact stdout+rc parity via harness check_parity; memory-safety regressions use
direct assertions against ogrep with rg as an independent oracle, so a bug
shared by both binaries cannot pass vacuously.
"""
from __future__ import annotations

import gzip
import io
import os
import tempfile
from pathlib import Path

from tests.harness import REFS, RunContext, Suite, TestResult, run_cmd

RG = REFS["rg"]

_RE_CONTENT = (
    b"foo bar baz\n"
    b"word WORDS sword wordy\n"
    b"aaa aa a\n"
    b"123 abc123 a1_\n"
    b"proc(x) proc ( y\n"
    b"a.b axb aXb\n"
    b"TODO fix FIXME HACK note\n"
    b"exact\n"
    b"foobarbar\n"
    b"aaaa\n"
    b"aab abb acb\n"
    b"under_score-dash\n"
    b"key=key key=other\n"
    b":: proc normal proc\n"
    b"abc_abc abc_abd ABC_abc\n"
    b"a11a a1b2\n"
)


def _write(path: Path, data: bytes) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def _gz_member(data: bytes) -> bytes:
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, mtime=0) as fh:
        fh.write(data)
    return buf.getvalue()


def _env_for(root: Path) -> dict[str, str]:
    # Isolate rg's global gitignore / config lookup from the host machine.
    env = dict(os.environ)
    env["HOME"] = str(root)
    env["XDG_CONFIG_HOME"] = str(root / "xdg-nonexistent")
    env["RIPGREP_CONFIG_PATH"] = ""
    return env


def run_suite(ctx: RunContext) -> list[TestResult]:
    s = Suite("ogrep", ctx)

    def parity(name: str, args: list[str], **kw) -> None:
        ref_args = kw.pop("ref_args", args)
        s.check_parity(name, args, [RG] + ref_args, **kw)

    def ogrep(args: list[str], **kw) -> tuple[int, bytes, bytes]:
        return s.run_tool(args, **kw)

    # ------------------------------------------------------------------
    # 1. Memory-safety & SIMD boundary regressions
    # ------------------------------------------------------------------
    def test_stale_buffer_eof():
        # A worker reuses its buffer across files. If the matcher probes
        # past the short file's EOF it can match stale bytes left by the
        # previous (long) file. The truncated file must NEVER match.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _write(root / "1_long.txt", b"#@" + b"a" * 200 + b"\n")
            trunc_f = root / "2_trunc.txt"
            for plen in (2, 5, 16, 17, 32, 64):
                pat = "#@" + "a" * (plen - 2)
                for tlen in (plen - 1, plen - 8):
                    if tlen < 1:
                        continue
                    if tlen == 1:
                        body = b"#"
                    else:
                        body = b"#@" + b"a" * (tlen - 2)
                    trunc_f.write_bytes(body + b"\n")
                    # Explicit order: long file searched first, same worker.
                    rc, out, err = ogrep(
                        ["-j", "1", "-F", "-l", pat, "1_long.txt", "2_trunc.txt"],
                        cwd=root,
                    )
                    lines = sorted(out.splitlines())
                    assert rc == 0, f"len={plen} tlen={tlen} rc={rc} err={err!r}"
                    assert lines == [b"1_long.txt"], (
                        f"STALE BUFFER len={plen} tlen={tlen} pat={pat!r} "
                        f"matched {lines!r} (trunc file must never match)"
                    )
                    assert b"2_trunc" not in out, f"stale-buffer match len={plen} tlen={tlen}: {out!r}"
                # Canonical spec case, also via directory walk + rg oracle.
                trunc_f.write_bytes(b"#@" + b"a" * 22 + b"\n")
                for cmd in (
                    [ctx.tool_bin("ogrep"), "-j", "1", "-F", "-l", "#@" + "a" * 30, "."],
                    [RG, "-j", "1", "-F", "-l", "#@" + "a" * 30, "."],
                ):
                    rc, out, err = run_cmd(cmd, cwd=root, timeout=5.0)
                    assert rc == 0, f"{cmd[0]} canonical rc={rc} err={err!r}"
                    assert sorted(out.splitlines()) == [b"./1_long.txt"], (
                        f"{cmd[0]} canonical stale-buffer: {out!r}"
                    )

    s.check("stale_buffer_eof_regression", test_stale_buffer_eof)

    def test_alignment_sweep():
        # Every needle start offset 0..64 from BOF and every needle-end
        # distance 0..64 from EOF (incl. no trailing newline), plus around
        # LF/CRLF. Batched as one -l directory walk per pattern size; the
        # expected match set is ALL files, checked against both binaries.
        patterns = [b"Q", b"QR", b"error", b"proc(", b"0123456789abcdef", b"N" * 40]
        for pat in patterns:
            with tempfile.TemporaryDirectory() as td:
                root = Path(td)
                names: list[str] = []
                for off in range(65):
                    nm = f"s{off:02d}.txt"
                    _write(root / nm, b"x" * off + pat + b"\n")
                    names.append(nm)
                for dist in range(65):  # bytes between needle-end and EOF
                    nm = f"e{dist:02d}.txt"
                    trail = b"" if dist == 0 else b"z" * (dist - 1) + b"\n"
                    _write(root / nm, b"y" * 200 + pat + trail)
                    names.append(nm)
                extra = {
                    "nl_after.txt": b"ab\n" + pat + b"cd\n",
                    "nl_before.txt": pat + b"\nxy\n",
                    "crlf_after.txt": b"ab\r\n" + pat + b"cd\r\n",
                    "crlf_before.txt": pat + b"\r\nxy\r\n",
                }
                for nm, data in extra.items():
                    _write(root / nm, data)
                    names.append(nm)
                want = sorted(("./" + n).encode() for n in names)
                args = ["-j", "1", "-F", "-l", pat.decode("ascii"), "."]
                for label, cmd in (("ogrep", [ctx.tool_bin("ogrep")] + args), ("rg", [RG] + args)):
                    rc, out, err = run_cmd(cmd, cwd=root, timeout=5.0)
                    got = sorted(out.splitlines())
                    assert rc == 0, f"pat={pat!r} {label} rc={rc} err={err!r}"
                    assert got == want, (
                        f"pat={pat!r} {label} alignment sweep mismatch: "
                        f"missing={sorted(set(want) - set(got))!r} extra={sorted(set(got) - set(want))!r}"
                    )

    s.check("alignment_sweep_0_64", test_alignment_sweep)

    def test_overlapping_and_counts():
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _write(root / "a.txt", b"aaaa\naa aa aa\nbb\n")
            for args in (["aa", "a.txt"], ["-c", "aa", "a.txt"], ["-F", "-c", "aa", "a.txt"]):
                rc_o, out_o, _ = ogrep(args, cwd=root)
                rc_r, out_r, _ = run_cmd([RG] + args, cwd=root)
                assert (rc_o, out_o) == (rc_r, out_r), f"args={args} ogrep=({rc_o},{out_o!r}) rg=({rc_r},{out_r!r})"

    s.check("overlapping_matches_and_count", test_overlapping_and_counts)

    # Empty pattern / empty file / missing trailing newline / CRLF / long line
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "re.txt", _RE_CONTENT)
        _write(root / "empty.txt", b"")
        _write(root / "nonl.txt", b"first needle\nlast needle")
        _write(root / "crlf.txt", b"bar\r\nfoo\r\nbar baz\r\n")
        parity("empty_pattern_nonempty", ["", "re.txt"], cwd=root)
        parity("empty_pattern_empty_file", ["", "empty.txt"], cwd=root)
        parity("empty_file_no_match", ["needle", "empty.txt"], cwd=root)
        parity("crlf_dollar_no_cr", [r"bar$", "crlf.txt"], cwd=root)
        parity("crlf_dollar_with_cr", [r"bar\r$", "crlf.txt"], cwd=root)
        parity("crlf_anchor", [r"^foo$", "crlf.txt"], cwd=root)
        parity("crlf_anchor_with_cr", [r"^foo\r$", "crlf.txt"], cwd=root)

        def test_missing_trailing_newline():
            rc, out, err = ogrep(["needle", "nonl.txt"], cwd=root)
            assert rc == 0, f"rc={rc} err={err!r}"
            assert out == b"first needle\nlast needle\n", f"out={out!r} (must emit trailing LF)"

        s.check("missing_trailing_newline", test_missing_trailing_newline)

        big = b"x" * (210 * 1024) + b"NEEDLE" + b"y" * 1000 + b"\nno\n"
        _write(root / "big.txt", big)
        parity("very_long_line_210k", ["NEEDLE", "big.txt"], cwd=root)
        parity("very_long_line_count", ["-c", "NEEDLE", "big.txt"], cwd=root)

    # '.' must not match '\n' (no cross-line match without multiline)
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "dot.txt", b"a\nb\naxb\na b\n")
        parity("dot_not_newline", [r"a.b", "dot.txt"], cwd=root)
        parity("dot_star_not_newline", [r"a.*b", "dot.txt"], cwd=root)

    # ------------------------------------------------------------------
    # 2. Regex & alternation engine (parity vs rg on shared fixture)
    # ------------------------------------------------------------------
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "re.txt", _RE_CONTENT)
        alt_cases = [
            ("alt_2way", "TODO|FIXME"),
            ("alt_3way", "TODO|FIXME|HACK"),
            ("alt_8way", "TODO|FIXME|HACK|XXX|YYY|ZZZ|AAA|BBB"),
            ("alt_10way_gt8_fallback", "TODO|FIXME|HACK|XXX|YYY|ZZZ|AAA|BBB|CCC|DDD"),
            ("alt_group_plus", "(foo|bar)+"),
        ]
        for nm, pat in alt_cases:
            parity(nm, [pat, "re.txt"], cwd=root)
        regex_cases = [
            ("anchor_caret", r"^foo"),
            ("anchor_dollar", r"baz$"),
            ("anchor_exact", r"^exact$"),
            ("anchor_word_boundary", r"\bword\b"),
            ("quant_star", r"a*"),
            ("quant_plus", r"a+"),
            ("quant_question", r"ba?r"),
            ("quant_lazy_star", r"a+?"),
            ("quant_lazy_plus", r"fo+?"),
            ("quant_exact_2", r"a{2}"),
            ("quant_range_2_4", r"a{2,4}"),
            ("quant_min_3", r"a{3,}"),
            ("class_lower", r"[a-z]"),
            ("class_not_digit", r"[^0-9]"),
            ("class_digit", r"\d"),
            ("class_word", r"\w+"),
            ("class_space", r"\s"),
            ("class_not_digit2", r"\D"),
            ("class_not_word", r"\W"),
            ("class_not_space", r"\S"),
            ("escape_paren", r"proc\("),
            ("escape_dot", r"a\.b"),
        ]
        for nm, pat in regex_cases:
            parity(nm, [pat, "re.txt"], cwd=root)

    # Invalid patterns: both must exit 2 with empty stdout.
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "re.txt", _RE_CONTENT)
        _write(root / "ab.txt", b"a\nb\n")
        for nm, pat in [
            ("invalid_quant_range", r"a{2,1}"),
            ("invalid_class_range", r"[z-a]"),
            ("invalid_unclosed_group", r"(foo"),
            ("invalid_unclosed_class", r"[a-z"),
        ]:
            parity(nm, [pat, "re.txt"], cwd=root)
        # Literal backslash-n in pattern must not match across lines.
        parity("invalid_literal_newline_escape", [r"a\nb", "ab.txt"], cwd=root)

    # Catastrophic-backtracking safety: strict 2s timeout, parity with rg.
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "evil1.txt", b"a" * 30 + b"b\n")
        _write(root / "evil2.txt", b"a" * 50000 + b"\n")
        parity("catastrophic_nested_plus", [r"(a+)+$", "evil1.txt"], cwd=root, timeout=2.0)
        parity("catastrophic_alt_star", [r"(a|b)*x", "evil2.txt"], cwd=root, timeout=2.0)

    # ------------------------------------------------------------------
    # 3. PCRE (-P) engine
    # ------------------------------------------------------------------
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "pcre.txt", _RE_CONTENT)
        pcre_cases = [
            ("pcre_lookahead_pos", ["-P", r"proc(?=\()"]),
            ("pcre_lookahead_neg", ["-P", r"proc(?!\()"]),
            ("pcre_lookbehind_pos", ["-P", r"(?<=:: )proc"]),
            ("pcre_lookbehind_neg", ["-P", r"(?<!:: )proc"]),
            ("pcre_backref_word", ["-P", r"([a-z]{3})_\1"]),
            ("pcre_backref_eq", ["-P", r"(\w+)=\1"]),
            ("pcre_backref_multi", ["-P", r"([a-z])([0-9])\2\1"]),
            ("pcre_backref_case_insensitive", ["-i", "-P", r"([a-z]{3})_\1"]),
            ("pcre_varlen_lookbehind", ["-P", r"(?<=a+)b"]),
        ]
        for nm, pre in pcre_cases:
            parity(nm, pre + ["pcre.txt"], cwd=root)

        def test_pcre_thread_determinism():
            for i in range(4):
                _write(root / f"t{i}.txt", b"abc_abc proc(x\nno\nabc_abd\n")
            outs = []
            for j in ("1", "4"):
                rc, out, err = ogrep(["-j", j, "-P", r"([a-z]{3})_\1|proc(?=\()", "."], cwd=root)
                assert rc == 0, f"-j{j} rc={rc} err={err!r}"
                outs.append(sorted(out.splitlines()))
            assert outs[0] == outs[1], f"-j1={outs[0]!r} != -j4={outs[1]!r}"

        s.check("pcre_j1_vs_j4_determinism", test_pcre_thread_determinism)
        parity("pcre_j4_dir", ["-j", "4", "-P", r"proc(?=\()", "."], cwd=root, sort_lines=True)

    # ------------------------------------------------------------------
    # 4. Gzip (-z)
    # ------------------------------------------------------------------
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        plain = b"alpha\nneedle here\nomega\n"
        _write(root / "single.gz", _gz_member(plain))
        _write(root / "multi.gz", _gz_member(b"alpha\n") + _gz_member(b"needle member2\nomega\n"))
        _write(root / "data.bin", _gz_member(plain))  # gzip magic, no .gz name
        _write(root / "plain.gz", plain)  # plain text named .gz: magic fallback
        _write(root / "plain.txt", plain)
        parity("gz_single_member", ["-z", "needle", "single.gz"], cwd=root)
        parity("gz_multi_member", ["-z", "needle", "multi.gz"], cwd=root)
        parity("gz_missing_file", ["-z", "needle", "missing.gz"], cwd=root)

        # ogrep -z uses zlib magic detection (handles gzip without .gz suffix and plain text named .gz)
        def test_gz_magic_and_plain_fallback():
            rc, out, err = ogrep(["-z", "needle", "data.bin"], cwd=root)
            assert rc == 0 and out == b"needle here\n", f"data.bin rc={rc} out={out!r} err={err!r}"
            rc2, out2, err2 = ogrep(["-z", "needle", "plain.gz"], cwd=root)
            assert rc2 == 0 and out2 == b"needle here\n", f"plain.gz rc={rc2} out={out2!r} err={err2!r}"

        s.check("gz_magic_and_plain_fallback", test_gz_magic_and_plain_fallback)
        # Directory walk with only real .gz + plain .txt matches rg -z exactly
        with tempfile.TemporaryDirectory() as td_gz:
            gr = Path(td_gz)
            _write(gr / "single.gz", _gz_member(plain))
            _write(gr / "multi.gz", _gz_member(b"alpha\n") + _gz_member(b"needle member2\nomega\n"))
            _write(gr / "plain.txt", plain)
            parity("gz_dir_walk_parity", ["-z", "-j", "1", "needle", "."], cwd=gr, sort_lines=True)
        parity("gz_count", ["-z", "-c", "needle", "multi.gz"], cwd=root)
        # Decompressed stream crossing 64KiB and 256KiB read boundaries,
        # with the needle straddling the 64KiB boundary inside a long line
        # and a second long line carried across the 256KiB chunk.
        big_plain = (
            b"a" * 65530 + b"NEEDLE" + b"b" * 100 + b"\n"
            + b"c" * 262100 + b"NEEDLE" + b"d" * 100 + b"\n"
            + b"tail NEEDLE\n"
        )
        _write(root / "big.gz", _gz_member(big_plain))
        parity("gz_chunk_boundary_carry", ["-z", "NEEDLE", "big.gz"], cwd=root)

    # ------------------------------------------------------------------
    # 5. Directory walk, ignore rules, binary files
    # ------------------------------------------------------------------
    def build_ignore_fixture(root: Path, *, git: bool) -> None:
        if git:
            (root / ".git").mkdir(parents=True, exist_ok=True)
        _write(root / ".gitignore", b"ignored.txt\n*.log\n!keep.log\nbuild/\na/**/b\n")
        _write(root / "sub/.gitignore", b"subignored.txt\n")
        n = b"needle\n"
        for rel in (
            "visible.txt", "ignored.txt", "x.log", "keep.log", "build/out.txt",
            "build.txt", "a/b", "a/x/b", "a/x/y/b", "a/c.txt",
            "sub/ok.txt", "sub/subignored.txt",
        ):
            _write(root / rel, n)

    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        build_ignore_fixture(root, git=True)
        env = _env_for(root)
        parity("gitignore_in_git_repo", ["-j", "1", "needle", "."], cwd=root, sort_lines=True, env=env)
        parity("no_ignore_flag", ["--no-ignore", "-j", "1", "needle", "."], cwd=root, sort_lines=True, env=env)

        def test_files_respects_gitignore():
            def norm(data: bytes) -> list[str]:
                return sorted(
                    ln.decode().removeprefix("./") for ln in data.splitlines() if ln
                )

            rc_o, out_o, err_o = ogrep(["--files", "."], cwd=root, env=env)
            rc_r, out_r, _ = run_cmd([RG, "--files", "."], cwd=root, env=env)
            assert rc_o == rc_r == 0, f"rc ogrep={rc_o} rg={rc_r} err={err_o!r}"
            assert norm(out_o) == norm(out_r), f"ogrep={norm(out_o)!r} rg={norm(out_r)!r}"

        s.check("files_flag_respects_gitignore", test_files_respects_gitignore)

    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        build_ignore_fixture(root, git=False)
        # .gitignore must NOT be applied outside a git repository (like rg).
        parity("gitignore_outside_git_repo", ["-j", "1", "needle", "."], cwd=root, sort_lines=True, env=_env_for(root))

    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / ".git/config", b"needle in git config\n")
        _write(root / ".git/hooks/sample", b"needle in git hook\n")
        _write(root / ".hidden.txt", b"needle hidden file\n")
        _write(root / ".hdir/inner.txt", b"needle hidden dir\n")
        _write(root / "visible.txt", b"needle visible\n")
        env = _env_for(root)
        parity("hidden_default_skips_dotfiles", ["-j", "1", "needle", "."], cwd=root, sort_lines=True, env=env)
        # --hidden includes dotfiles but must still skip .git/ (like rg).
        parity("hidden_flag_skips_git_dir", ["--hidden", "-j", "1", "needle", "."], cwd=root, sort_lines=True, env=env)

    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        # A directory literally named .gitignore must not cause exit 2.
        _write(root / ".gitignore/inside.txt", b"needle inside\n")
        _write(root / "visible.txt", b"needle visible\n")
        parity("gitignore_as_directory_name", ["--hidden", "-j", "1", "needle", "."], cwd=root, sort_lines=True, env=_env_for(root))

    def test_binary_files():
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _write(root / "bin_early.dat", b"\x00needle early\nneedle\n")
            _write(root / "bin_9000.dat", b"a" * 9000 + b"\x00\nneedle late\n")
            _write(root / "text.txt", b"needle text\n")
            # Without -a: binary files skipped in directory walk.
            rc, out, err = ogrep(["-j", "1", "needle", "."], cwd=root)
            assert rc == 0, f"rc={rc} err={err!r}"
            assert sorted(out.splitlines()) == [b"./text.txt:needle text"], (
                f"binary files must be skipped without -a: {out[:200]!r}"
            )
            # With -a: binary files are searched as text.
            rc, out, err = ogrep(["-a", "-j", "1", "needle", "."], cwd=root)
            assert rc == 0, f"-a rc={rc} err={err!r}"
            assert b"bin_early.dat" in out and b"bin_9000.dat" in out, f"-a must match binaries: {out[:200]!r}"

    s.check("binary_skip_and_text_flag", test_binary_files)

    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "bin.dat", b"\x00needle\n")
        parity("binary_text_flag_parity", ["-a", "needle", "bin.dat"], cwd=root)

    # ------------------------------------------------------------------
    # Flags, filename prefixing, stdin, exit codes
    # ------------------------------------------------------------------
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _write(root / "one.txt", b"Needle one\nneedle two\nno\n")
        _write(root / "two.txt", b"needle in two\ncat concatenate\n")
        _write(root / "sub/three.txt", b"needle three\n")
        parity("flag_count_single", ["-c", "needle", "one.txt"], cwd=root)
        parity("flag_count_multi", ["-c", "needle", "one.txt", "two.txt"], cwd=root, sort_lines=True)
        parity("flag_files_with_matches", ["-l", "needle", "one.txt", "two.txt"], cwd=root, sort_lines=True)
        parity("flag_ignore_case", ["-i", "NEEDLE", "one.txt"], cwd=root)
        parity("flag_fixed_string", ["-F", "needle two", "one.txt"], cwd=root)
        parity("flag_fixed_metachars", ["-F", "n.*e", "one.txt"], cwd=root)
        parity("flag_with_filename_single", ["-H", "needle", "one.txt"], cwd=root)
        # Note: in rg, -h is --help; --no-filename is the rg equivalent of grep -h.
        parity(
            "flag_no_filename_multi",
            ["-h", "needle", "one.txt", "two.txt"],
            ref_args=["--no-filename", "needle", "one.txt", "two.txt"],
            cwd=root,
            sort_lines=True,
        )
        # Last flag wins, both orders.
        parity(
            "flag_last_wins_h_then_H",
            ["-h", "-H", "needle", "one.txt", "two.txt"],
            ref_args=["--no-filename", "-H", "needle", "one.txt", "two.txt"],
            cwd=root,
            sort_lines=True,
        )
        parity(
            "flag_last_wins_H_then_h",
            ["-H", "-h", "needle", "one.txt", "two.txt"],
            ref_args=["-H", "--no-filename", "needle", "one.txt", "two.txt"],
            cwd=root,
            sort_lines=True,
        )
        parity("flag_line_number", ["-n", "needle", "one.txt"], cwd=root)
        parity("flag_invert", ["-v", "needle", "one.txt"], cwd=root)
        parity("flag_word", ["-w", "cat", "two.txt"], cwd=root)
        parity("flag_j1_dir", ["-j", "1", "needle", "."], cwd=root, sort_lines=True)
        parity("flag_j4_dir", ["-j", "4", "needle", "."], cwd=root, sort_lines=True)
        parity("prefix_single_file", ["needle", "one.txt"], cwd=root)
        parity("prefix_multi_file", ["needle", "one.txt", "two.txt"], cwd=root, sort_lines=True)
        parity("prefix_directory", ["-j", "1", "needle", "."], cwd=root, sort_lines=True)
        parity("dashdash_pattern", ["--", "-needle", "one.txt"], cwd=root)
        _write(root / "-dash.txt", b"needle dashfile\n")
        parity("dashdash_path", ["needle", "--", "-dash.txt"], cwd=root)

        def test_j1_vs_j4_determinism():
            outs = []
            for j in ("1", "4"):
                rc, out, err = ogrep(["-j", j, "needle", "."], cwd=root)
                assert rc == 0, f"-j{j} rc={rc} err={err!r}"
                outs.append(sorted(out.splitlines()))
            assert outs[0] == outs[1] and outs[0], f"-j1={outs[0]!r} -j4={outs[1]!r}"

        s.check("j1_vs_j4_determinism", test_j1_vs_j4_determinism)

        # Exit codes: 0 match / 1 no match / 2 errors (rg parity).
        parity("exit0_on_match", ["needle", "one.txt"], cwd=root)
        parity("exit1_on_no_match", ["absent-xyz", "one.txt"], cwd=root)
        parity("exit2_missing_path", ["needle", "missing.txt"], cwd=root)
        parity("exit2_unknown_flag", ["--bogus-flag-xyz", "needle", "one.txt"], cwd=root)
        parity("exit2_unknown_short_flag", ["-9", "needle", "one.txt"], cwd=root)

    # Stdin: implicit (piped, no path) and explicit '-'.
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)  # empty cwd: ogrep must not fall back to searching '.'
        stdin_data = b"hello needle\nno match here\nneedle again\n"
        parity("stdin_implicit", ["needle"], cwd=root, stdin=stdin_data)
        parity("stdin_dash_path", ["needle", "-"], cwd=root, stdin=stdin_data)
        parity("stdin_no_match_exit1", ["absent-xyz"], cwd=root, stdin=stdin_data)

    return s.results
