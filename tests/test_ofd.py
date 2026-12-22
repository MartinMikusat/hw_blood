#!/usr/bin/env python3
"""Differential validation tests for ofd against fd."""
from __future__ import annotations

import os
import re
import tempfile
from pathlib import Path

from tests.harness import REFS, RunContext, Suite, TestResult, norm_lines, run_cmd, short_repr

FD = REFS["fd"]


def _touch(path: Path, content: str = "") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _make_env(home: Path) -> dict[str, str]:
    env = os.environ.copy()
    env["HOME"] = str(home)
    env["XDG_CONFIG_HOME"] = str(home / ".config")
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    return env


def _out_set(data: bytes) -> set[str]:
    return {
        ln[2:] if ln.startswith("./") else ln
        for ln in data.decode("utf-8").splitlines()
        if ln
    }


def _assert_empty(out: bytes) -> None:
    assert out == b"", f"expected empty output, got {short_repr(out)}"


def run_suite(ctx: RunContext) -> list[TestResult]:
    s = Suite("ofd", ctx)

    def parity(name: str, args: list[str], cwd: Path, env: dict[str, str]) -> None:
        s.check_parity(
            name,
            args,
            [FD] + args,
            cwd=cwd,
            sort_lines=True,
            env=env,
            exact_rc=False,
        )

    def both_fail(name: str, args: list[str], cwd: Path, env: dict[str, str]) -> None:
        def fn() -> None:
            o_rc, o_out, o_err = s.run_tool(args, cwd=cwd, env=env)
            r_rc, r_out, _r_err = run_cmd([FD] + args, cwd=cwd, env=env)
            assert r_rc != 0, f"reference fd unexpectedly succeeded for {args}"
            assert o_rc != 0, f"ofd expected non-zero rc for {args}, got 0 (stdout={short_repr(o_out)})"
            assert o_err.strip(), f"ofd expected stderr for {args}, got empty"
            assert o_out == r_out, f"stdout mismatch on error: {short_repr(o_out)} vs {short_repr(r_out)}"

        s.check(name, fn)

    def ofd_check(name: str, args: list[str], cwd: Path, env: dict[str, str], pred) -> None:
        def fn() -> None:
            rc, out, err = s.run_tool(args, cwd=cwd, env=env)
            assert rc == 0, f"ofd rc={rc} stderr={short_repr(err)}"
            pred(out)

        s.check(name, fn)

    with tempfile.TemporaryDirectory() as td:
        base = Path(td)
        home = base / "home"
        home.mkdir()
        env = _make_env(home)

        # --- .gitignore & ignore precedence matrix ---
        repo = base / "repo"
        (repo / ".git" / "info").mkdir(parents=True)
        _touch(repo / ".git" / "HEAD", "ref: refs/heads/main\n")
        _touch(repo / ".git" / "info" / "exclude", "excluded.txt\n")
        _touch(
            repo / ".gitignore",
            "*.log\n"
            "foo?\n"
            "[ab].txt\n"
            "!keep.log\n"
            "/rootonly.txt\n"
            "build/\n"
            "# comment line\n"
            "\\#hash.txt\n"
            "\\!bang.txt\n"
            "spacey.txt   \n"
            "a/**/b.txt\n"
            "**/README.md\n"
            "foo/**\n",
        )
        for rel in [
            "a.log", "keep.log", "foo1", "foo12", "a.txt", "b.txt", "c.txt",
            "rootonly.txt", "sub/rootonly.txt",
            "build/inside.txt", "sub/build",
            "#hash.txt", "!bang.txt", "spacey.txt",
            "a/b.txt", "a/x/y/b.txt",
            "README.md", "sub/README.md",
            "foo/bar.txt",
            "sub/nested.log", "sub/important.log",
            "excluded.txt",
            "ignored_by_ignore.txt", "ignored_by_fdignore.txt",
            "sub/x.tmp",
        ]:
            _touch(repo / rel, "x")
        _touch(repo / ".ignore", "ignored_by_ignore.txt\n")
        _touch(repo / ".fdignore", "ignored_by_fdignore.txt\n")
        _touch(repo / "sub" / ".gitignore", "!nested.log\n*.tmp\n")

        parity("gitignore_default_files", ["-t", "f"], repo, env)
        ofd_check(
            "gitignore_default_assertions",
            ["-t", "f"],
            repo,
            env,
            lambda out: _assert_eq(
                _out_set(out),
                {"keep.log", "foo12", "c.txt", "sub/rootonly.txt", "sub/build", "sub/nested.log"},
            ),
        )
        parity("gitignore_default_all", [], repo, env)
        parity("gitignore_no_ignore", ["-t", "f", "-I"], repo, env)
        parity("gitignore_hidden", ["-t", "f", "-H"], repo, env)
        parity("gitignore_hidden_no_ignore", ["-t", "f", "-H", "-I"], repo, env)
        parity("gitignore_nested_negation", ["-t", "f", "nested"], repo, env)
        parity("gitignore_info_exclude", ["-t", "f", "excluded"], repo, env)
        parity("gitignore_dot_ignore", ["-t", "f", "ignored_by"], repo, env)
        parity("gitignore_dot_ignore_no_ignore", ["-t", "f", "-I", "ignored_by"], repo, env)

        crlf = base / "crlf"
        (crlf / ".git").mkdir(parents=True)
        (crlf / ".gitignore").write_bytes(b"crlf.txt\r\n*.tmp\r\n")
        for rel in ["crlf.txt", "a.tmp", "keep.txt"]:
            _touch(crlf / rel, "x")
        parity("gitignore_crlf", ["-t", "f"], crlf, env)
        ofd_check(
            "gitignore_crlf_assertions",
            ["-t", "f"],
            crlf,
            env,
            lambda out: _assert_eq(_out_set(out), {"keep.txt"}),
        )

        nogit = base / "nogit"
        nogit.mkdir()
        _touch(nogit / ".gitignore", "*.log\n!keep.log\n")
        for rel in ["a.log", "keep.log", "normal.txt"]:
            _touch(nogit / rel, "x")
        parity("gitignore_non_git_dir", ["-t", "f"], nogit, env)
        ofd_check(
            "gitignore_non_git_visible",
            ["-t", "f"],
            nogit,
            env,
            lambda out: _assert_eq(_out_set(out), {"a.log", "keep.log", "normal.txt"}),
        )

        hidden = base / "hidden"
        (hidden / ".git").mkdir(parents=True)
        _touch(hidden / ".git" / "config", "[core]\n")
        _touch(hidden / ".gitignore", "ignored.txt\n")
        for rel in [".hidden", ".hidden_dir/inside.txt", "ignored.txt", "visible.txt"]:
            _touch(hidden / rel, "x")
        parity("hidden_default", [], hidden, env)
        parity("hidden_dash_H", ["-H"], hidden, env)
        parity("hidden_dash_I", ["-I"], hidden, env)
        parity("hidden_dash_H_I", ["-H", "-I"], hidden, env)
        ofd_check(
            "hidden_default_assertions",
            ["-t", "f"],
            hidden,
            env,
            lambda out: _assert_eq(_out_set(out), {"visible.txt"}),
        )
        ofd_check(
            "hidden_dash_H_includes_git",
            ["-t", "f", "-H"],
            hidden,
            env,
            lambda out: _assert_true(
                {".hidden", ".git/config", "visible.txt"} <= _out_set(out),
                f"-H output missing hidden/.git entries: {sorted(_out_set(out))}",
            ),
        )
        ofd_check(
            "hidden_dash_I_keeps_hidden_skipped",
            ["-t", "f", "-I"],
            hidden,
            env,
            lambda out: _assert_eq(_out_set(out), {"ignored.txt", "visible.txt"}),
        )
        ofd_check(
            "hidden_dash_H_I_includes_everything",
            ["-t", "f", "-H", "-I"],
            hidden,
            env,
            lambda out: _assert_true(
                {".hidden", ".hidden_dir/inside.txt", ".git/config", "ignored.txt", "visible.txt"}
                <= _out_set(out),
                f"-H -I output incomplete: {sorted(_out_set(out))}",
            ),
        )

        # --- Extensions (-e) ---
        ext = base / "ext"
        for rel in ["a.odin", "Upper.ODIN", "b.rs", "x.tar.gz", ".odin", "c.txt"]:
            _touch(ext / rel, "x")
        empty = base / "empty"
        empty.mkdir()
        parity("ext_single", ["-t", "f", "-e", "odin"], ext, env)
        ofd_check(
            "ext_single_assertions",
            ["-t", "f", "-e", "odin"],
            ext,
            env,
            lambda out: _assert_eq(_out_set(out), {"a.odin", "Upper.ODIN"}),
        )
        parity("ext_leading_dot", ["-t", "f", "-e", ".odin"], ext, env)
        parity("ext_multiple", ["-t", "f", "-e", "odin", "-e", "rs"], ext, env)
        parity("ext_compound", ["-t", "f", "-e", "tar.gz"], ext, env)
        parity("ext_dotfile_hidden", ["-t", "f", "-H", "-e", "odin"], ext, env)
        parity("ext_empty_dir", ["-t", "f", "-e", "odin"], empty, env)

        # --- File types (-t) ---
        types = base / "types"
        _touch(types / "regular.txt", "data")
        _touch(types / "empty.txt", "")
        _touch(types / "exec.sh", "#!/bin/sh\n")
        os.chmod(types / "exec.sh", 0o755)
        (types / "subdir").mkdir(parents=True)
        _touch(types / "subdir" / "nested.txt", "x")
        (types / "empty_dir").mkdir()
        os.symlink("regular.txt", types / "link_valid")
        os.symlink("missing-target", types / "link_broken")
        parity("type_files", ["-t", "f"], types, env)
        parity("type_dirs", ["-t", "d"], types, env)
        parity("type_symlinks", ["-t", "l"], types, env)
        ofd_check(
            "type_symlinks_assertions",
            ["-t", "l"],
            types,
            env,
            lambda out: _assert_eq(_out_set(out), {"link_valid", "link_broken"}),
        )
        parity("type_exec", ["-t", "x"], types, env)
        ofd_check(
            "type_exec_assertions",
            ["-t", "x"],
            types,
            env,
            lambda out: _assert_true("exec.sh" in _out_set(out), f"exec.sh missing: {sorted(_out_set(out))}"),
        )
        parity("type_empty", ["-t", "e"], types, env)
        ofd_check(
            "type_empty_assertions",
            ["-t", "e"],
            types,
            env,
            lambda out: _assert_true(
                {"empty.txt", "empty_dir/"} <= _out_set(out),
                f"empty entries missing: {sorted(_out_set(out))}",
            ),
        )
        parity("type_multi_file_link", ["-t", "f", "-t", "l"], types, env)
        both_fail("type_invalid", ["-t", "bogus"], types, env)

        # --- Patterns, regex, glob, full-path, case ---
        pat = base / "pat"
        for rel in [
            "foo.txt", "Foo.txt", "FOO.txt", "bar.txt", "foo",
            "aa", "aa{2}", "x1", "x22", "a.txt", "b.txt", "ab.txt",
            "a|b.txt", "x.odin", "sub/a.txt",
        ]:
            _touch(pat / rel, "x")
        parity("pattern_empty", ["-t", "f", ""], pat, env)
        parity("pattern_substring_smartcase", ["-t", "f", "foo"], pat, env)
        parity("pattern_uppercase_sensitive", ["-t", "f", "Foo"], pat, env)
        parity("pattern_ignore_case", ["-t", "f", "-i", "Foo"], pat, env)
        parity("pattern_case_sensitive", ["-t", "f", "-s", "foo"], pat, env)
        parity("pattern_fixed_strings", ["-t", "f", "-F", "a|b"], pat, env)
        ofd_check(
            "pattern_fixed_assert",
            ["-t", "f", "-F", "a|b"],
            pat,
            env,
            lambda out: _assert_eq(_out_set(out), {"a|b.txt"}),
        )
        parity("pattern_regex_alternation", ["-t", "f", "a|b"], pat, env)
        parity("pattern_regex_class", ["-t", "f", "[0-9]+"], pat, env)
        parity("pattern_regex_anchor", ["-t", "f", "^foo$"], pat, env)
        parity("pattern_brace_quantifier", ["-t", "f", "^a{2}$"], pat, env)
        ofd_check(
            "pattern_brace_quantifier_assert",
            ["-t", "f", "^a{2}$"],
            pat,
            env,
            lambda out: _assert_eq(_out_set(out), {"aa"}),
        )
        both_fail("pattern_malformed_unopened", ["-t", "f", "a)b"], pat, env)
        both_fail("pattern_malformed_class", ["-t", "f", "[abc"], pat, env)
        parity("glob_basic", ["-t", "f", "-g", "*.odin"], pat, env)
        both_fail("glob_malformed", ["-t", "f", "-g", "["], pat, env)
        parity("glob_path_separator_no_fullpath", ["-t", "f", "-g", "sub/*.txt"], pat, env)
        parity("glob_path_separator_fullpath", ["-t", "f", "-g", "sub/*.txt", "-p"], pat, env)
        parity("fullpath_relative_anchor", ["-p", "^a\\.txt$"], pat, env)
        parity("fullpath_relative_sub", ["-p", "sub/a\\.txt$"], pat, env)
        parity("fullpath_abs_anchor", ["-p", "^a\\.txt$", str(pat)], base, env)
        parity("fullpath_abs_full", ["-p", re.escape(str(pat)) + "/a\\.txt$", str(pat)], base, env)

        # --- Depth (-d), Exclude (-E), Threads (-j), Roots ---
        depth = base / "depth"
        for rel in ["root.txt", "d1/a.txt", "d1/d2/b.txt", "d1/d2/d3/c.txt"]:
            _touch(depth / rel, "x")
        parity("depth_zero", ["-t", "f", "-d", "0"], depth, env)
        ofd_check("depth_zero_empty", ["-t", "f", "-d", "0"], depth, env, _assert_empty)
        parity("depth_one", ["-t", "f", "-d", "1"], depth, env)
        parity("depth_two", ["-t", "f", "-d", "2"], depth, env)
        both_fail("depth_invalid", ["-d", "abc"], depth, env)

        excl = base / "excl"
        for rel in ["a.log", "b.txt", "README.md", "sub/README.md", "build/x.txt", "other/build/y.txt"]:
            _touch(excl / rel, "x")
        parity("exclude_glob", ["-t", "f", "-E", "*.log"], excl, env)
        parity("exclude_doublestar_zero", ["-t", "f", "-E", "**/README.md"], excl, env)
        ofd_check(
            "exclude_doublestar_assert",
            ["-t", "f", "-E", "**/README.md"],
            excl,
            env,
            lambda out: _assert_true(
                "README.md" not in _out_set(out) and "sub/README.md" not in _out_set(out),
                f"README.md not excluded: {sorted(_out_set(out))}",
            ),
        )
        parity("exclude_basename", ["-t", "f", "-E", "build"], excl, env)

        wide = base / "wide"
        wide.mkdir()
        for i in range(60):
            d = wide / f"d{i:02d}"
            d.mkdir()
            for j in range(7):
                (d / f"f{j:02d}.txt").write_text("x", encoding="utf-8")
        for i in range(20):
            (wide / f"top{i:02d}.txt").write_text("x", encoding="utf-8")
        parity("threads_j1", ["-t", "f", "-j", "1"], wide, env)
        parity("threads_j4", ["-t", "f", "-j", "4"], wide, env)
        parity("threads_default", ["-t", "f"], wide, env)

        def threads_equal() -> None:
            rc1, o1, _ = s.run_tool(["-t", "f", "-j", "1"], cwd=wide, env=env)
            rc4, o4, _ = s.run_tool(["-t", "f", "-j", "4"], cwd=wide, env=env)
            rc0, o0, _ = s.run_tool(["-t", "f"], cwd=wide, env=env)
            assert rc1 == rc4 == rc0 == 0, f"rcs {rc1},{rc4},{rc0}"
            a, b, c = norm_lines(o1, True), norm_lines(o4, True), norm_lines(o0, True)
            assert a == b == c, f"thread outputs differ: {len(a)} vs {len(b)} vs {len(c)}"
            assert len(o1.splitlines()) == 440, f"expected 440 files, got {len(o1.splitlines())}"

        s.check("threads_identical_sorted", threads_equal)

        roots = base / "roots"
        for rel in ["tree1/a.txt", "tree1/sub/b.txt", "tree2/c.txt"]:
            _touch(roots / rel, "x")
        (roots / "empty").mkdir(parents=True)
        special = roots / "special"
        for rel in ["hello world.txt", "café.odin", "-dash.txt", "normal.txt"]:
            _touch(special / rel, "x")
        parity("roots_multiple_relative", ["-t", "f", ".", "tree1", "tree2"], roots, env)
        parity("roots_relative_non_dot", ["-t", "f", ".", "tree1/sub"], roots, env)
        parity("roots_absolute", ["-t", "f", ".", str(roots / "tree2")], roots, env)
        parity("roots_trailing_slash_relative", ["-t", "f", ".", "tree1/"], roots, env)
        parity("roots_trailing_slash_absolute", ["-t", "f", ".", str(roots / "tree1") + "/"], roots, env)
        parity("roots_empty_dir", ["-t", "f", ".", "empty"], roots, env)
        ofd_check("roots_empty_dir_assert", ["-t", "f", ".", "empty"], roots, env, _assert_empty)
        parity("special_names_walk", ["-t", "f", "."], special, env)
        ofd_check(
            "special_names_assert",
            ["-t", "f", "."],
            special,
            env,
            lambda out: _assert_true(
                {"hello world.txt", "café.odin", "-dash.txt", "normal.txt"} <= _out_set(out),
                f"special names missing: {sorted(_out_set(out))}",
            ),
        )
        parity("special_utf8_pattern", ["-t", "f", "café"], special, env)
        parity("special_dash_terminator", ["-t", "f", "--", "-dash"], special, env)
        ofd_check(
            "special_dash_terminator_assert",
            ["-t", "f", "--", "-dash"],
            special,
            env,
            lambda out: _assert_eq(_out_set(out), {"-dash.txt"}),
        )

        # --- CLI error handling ---
        both_fail("error_nonexistent_root", ["-t", "f", ".", str(base / "no-such-dir")], roots, env)
        for flag in ["-e", "-t", "-d", "-j", "-E"]:
            both_fail(f"error_missing_value_{flag.lstrip('-')}", [flag], roots, env)
        both_fail("error_unknown_flag", ["--definitely-unknown-flag"], roots, env)

    return s.results


def _assert_eq(got, want) -> None:
    assert got == want, f"got {sorted(got)} vs want {sorted(want)}"


def _assert_true(cond: bool, msg: str) -> None:
    assert cond, msg
