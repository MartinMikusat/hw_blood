#!/usr/bin/env python3
"""Differential validation suite for oawk against macOS BWK awk."""
from __future__ import annotations

import random
import tempfile
from pathlib import Path

from tests.harness import REFS, RunContext, Suite, TestResult, run_cmd


def _make_tricky_csv(target_bytes: int) -> bytes:
    second_vals = ["gamma", "beta", "alpha", "b", "gamma", "delta", "b", ""]
    third_vals = [
        "6000", " 6000 ", "5001abc", "-2.25", "1e3", "5000", "7000",
        "100.5", "", "0", "6000.0", "-1e30",
    ]
    fourth_vals = ["foo", "foobar", "a", "xfoo", "foo foo", "", "bar", "foo_bar"]
    long_tail = "foo" * 200
    rows: list[str] = []
    total = 0
    i = 0
    while total < target_bytes:
        r = i % 37
        if r == 0:
            line = "\n"
        elif r == 1:
            line = f"row{i},gamma\n"
        elif r == 2:
            line = f"row{i},gamma,{third_vals[i % len(third_vals)]},foo,{long_tail}\n"
        else:
            f1 = f"r{i}"
            f2 = second_vals[(i * 7 + 3) % len(second_vals)]
            f3 = third_vals[(i * 5 + 1) % len(third_vals)]
            f4 = fourth_vals[(i * 3 + 2) % len(fourth_vals)]
            line = f"{f1},{f2},{f3},{f4}\n"
        rows.append(line)
        total += len(line)
        i += 1
    return "".join(rows).encode()


def _make_random_csv(nrows: int, seed: int = 424242) -> bytes:
    rng = random.Random(seed)
    fields2 = ["gamma", "b", "beta", "alpha", "", " gamma", "gamma "]
    fields3 = [
        "6000", " 6000 ", "5001abc", "-2.25", "1e3", "5000", "0", "",
        "9000", "100.5", "-5", "6000.0",
    ]
    fields4 = ["foo", "foobar", "a", "xfoo", "foo foo", "", "bar", "f[o]+", "aaa", "foo_bar"]
    out: list[str] = []
    for i in range(nrows):
        nf = rng.choice([4, 4, 4, 4, 3, 2, 1, 0])
        if nf == 0:
            out.append("")
            continue
        fs = [f"r{i}", rng.choice(fields2), rng.choice(fields3), rng.choice(fields4)]
        out.append(",".join(fs[:nf]))
    return ("\n".join(out) + "\n").encode()


def run_suite(ctx: RunContext) -> list[TestResult]:
    s = Suite("oawk", ctx)
    awk = REFS["awk"]

    with tempfile.TemporaryDirectory(prefix="oawk-tests-") as td:
        tmp = Path(td)

        def w(name: str, data: bytes | str) -> Path:
            p = tmp / name
            if isinstance(data, str):
                data = data.encode()
            p.write_bytes(data)
            return p

        def p(
            name: str,
            args: list[str],
            *,
            cwd: Path | None = None,
            stdin: bytes | None = None,
            sort_lines: bool = False,
            exact_rc: bool = True,
            check_stdout: bool = True,
            timeout: float | None = None,
        ) -> None:
            s.check_parity(
                name,
                args,
                [awk] + args,
                cwd=cwd,
                stdin=stdin,
                sort_lines=sort_lines,
                exact_rc=exact_rc,
                check_stdout=check_stdout,
                timeout=timeout,
            )

        def pf(
            name: str,
            args: list[str],
            *,
            cwd: Path | None = None,
            stdin: bytes | None = None,
            sort_lines: bool = False,
            timeout: float | None = None,
        ) -> None:
            p(name, args, cwd=cwd, stdin=stdin, sort_lines=sort_lines, timeout=timeout)
            s.check_fast_vs_nofast(
                name + "_fast_nofast",
                args,
                cwd=cwd,
                stdin=stdin,
                sort_lines=sort_lines,
                timeout=timeout,
            )

        # --- Fixtures -------------------------------------------------------
        nums = w("nums.txt", (
            "a 1 100.5\n"
            "b 2 -2.25\n"
            "c 3 1e3\n"
            "d 4  6000 \n"
            "e 5 5001abc\n"
            "f 6\n"
            "g 7 \n"
            "h 8 0\n"
            "i 9 -7.5\n"
            "j 10 10000000000000000\n"
            "k 11 1e30\n"
            "l 12 12345678901234567890\n"
            "m 13 -1e30\n"
            "\n"
            "n 14 9007199254740993\n"
        ))
        nums_csv = w("nums_csv.txt", (
            "a, 6000 ,x\n"
            "b,5001abc,y\n"
            "c,,z\n"
            "d\n"
            "e,   ,w\n"
            "f,-2.25,v\n"
            "\n"
            "g,1e3,u\n"
        ))
        bigsum = w("bigsum.txt", (
            "a 0 9007199254740993\n"
            "b 0 1\n"
            "c 0 1\n"
            "d 0 100000000000000000000\n"
            "e 0 1e30\n"
            "f 0 -1e30\n"
        ))
        filter_txt = w("filter.txt", (
            "1 alpha 100 foo\n"
            "2 gamma 6000 foo\n"
            "3 gamma 5001abc foo\n"
            "4 beta 6000 foo\n"
            "5 gamma  6000  foo\n"
            "6 gamma 1e3 foo\n"
            "7 gamma -5 foo\n"
            "8 gamma 7000\n"
            "9 delta 9000 foo\n"
            "10 gamma 5000 foo\n"
        ))
        filter_prefix = w("filter_prefix.txt", (
            "1 gamma  6000  foo\n"
            "2 gamma 5001abc foo\n"
            "3 gamma 1e3 foo\n"
            "4 gamma -2.25 foo\n"
            "5 gamma 0 foo\n"
            "6 gamma 6000.0 foo\n"
            "7 gamma 5000.0001 foo\n"
            "8 gamma 6000extra foo\n"
        ))
        filter_missing = w("filter_missing.txt", (
            "1 gamma 6000 foo\n"
            "2 gamma\n"
            "3\n"
            "4 delta 9000 foo\n"
            "5 gamma 7000 foo\n"
            "\n"
        ))
        filter_b = w("filter_b.txt", (
            "1 b 10 foo\n"
            "2 b 6000 foo\n"
            "3 a 6000 foo\n"
            "4 b -1 foo\n"
        ))
        strnum = w("strnum.txt", (
            "a 10\n"
            "b 2\n"
            "c 10abc\n"
            "d 2.5\n"
            "e 0\n"
        ))
        freq_txt = w("freq.txt", (
            "1 a\n"
            "2 b\n"
            "3 a\n"
            "4 \n"
            "5 c c\n"
            "6 a\n"
            "7 z\n"
        ))
        freq_empty_keys = w("freq_empty_keys.txt", (
            "x,,y\n"
            ",a,\n"
            ",,\n"
            "\n"
        ))
        freq_keys_space = w("freq_keys_space.txt", (
            "1,key one,x\n"
            "2,key two,y\n"
            "3,key one,z\n"
            "4,,empty\n"
            "5,key  one,double space\n"
        ))
        freq_short = w("freq_short.txt", (
            "1 a\n"
            "2 ab\n"
            "3 abc\n"
            "4 abcd\n"
            "5 abcde\n"
            "6 abcdef\n"
            "7 abcdefg\n"
            "8 abcdefgh\n"
            "9 a\n"
            "10 ab\n"
        ))
        freq_high = w("freq_high.txt", "".join(f"{i} k{i:05d}\n" for i in range(2200)))
        gsub_txt = w("gsub.txt", (
            "x y z foo\n"
            "x y z foobar\n"
            "x y z a\n"
            "x y z fooo\n"
            "x y z foo foo\n"
            "x y z foo_bar_foo\n"
            "x y z\n"
            "x y z \n"
        ))
        gsub_empty = w("gsub_empty.txt", "aa\nba\n")
        gsub_overlap = w("gsub_overlap.txt", "aaa\naaaa\n")
        gsub_long = w("gsub_long.txt", b"a b c " + b"foo" * 50000 + b"\n")
        whitespace = w("whitespace.txt", b"  a   b \t c  \n")
        fs_regex = w("fs_regex.txt", "ab12cd34ef\n")
        crlf = w("crlf.txt", b"a b\r\nc d\r\n")
        no_nl = w("no_nl.txt", b"a b\nc d")
        empty = w("empty.txt", b"")
        csv_simple = w("csv_simple.txt", "a,b,c\nx,y,z\n")
        csv_emptyline = w("csv_emptyline.txt", "a,b\n\nc,d\n")
        multi1 = w("multi1.txt", "a 1\nb 2\n")
        multi2 = w("multi2.txt", "c 3\nd 4\n")
        long_line = w("long_line.txt", b"a" * 160000 + b" " + b"b" * 10 + b"\n")

        big_data = _make_tricky_csv(1_310_000)
        assert len(big_data) >= 1_258_292, f"big fixture too small: {len(big_data)}"
        big_csv = w("big.csv", big_data)

        # --- 1. Fast plan family: sum --------------------------------------
        pf("sum_small_file", ["{ s += $3 } END { print s }", str(nums)])
        pf("sum_small_file_alt", ["{ s = s + $1 } END { print s }", str(nums)])
        pf("sum_stdin", ["{ s += $3 } END { print s }"], stdin=nums.read_bytes())
        pf("sum_big_csv", ["-F,", "{ s += $3 } END { print s }", str(big_csv)])
        pf("sum_empty_file", ["{ s += $3 } END { print s }", str(empty)])
        pf("sum_empty_stdin", ["{ s += $3 } END { print s }"], stdin=b"")
        pf("sum_float_seed", ["-v", "s=1.5", "{ s += $3 } END { print s }", str(nums)])
        pf("sum_prefix_ws_csv", ["-F,", "{ s += $2 } END { print s }", str(nums_csv)])
        pf("sum_big_double_default", ["{ s += $3 } END { print s }", str(bigsum)])
        pf("sum_big_double_ofmt", ['BEGIN { OFMT="%.17g" } { s += $3 } END { print s }', str(bigsum)])

        # --- 1. Fast plan family: filter+count -----------------------------
        pf("filter_small", ['$2 == "gamma" && $3 > 5000 { c++ } END { print c }', str(filter_txt)])
        pf("filter_big_csv", ["-F,", '$2 == "gamma" && $3 > 5000 { c++ } END { print c }', str(big_csv)])
        pf("filter_stdin", ['$2 == "gamma" && $3 > 5000 { c++ } END { print c }'], stdin=filter_txt.read_bytes())
        pf("filter_empty_file", ['$2 == "gamma" && $3 > 5000 { c++ } END { print c }', str(empty)])
        pf("filter_empty_stdin", ['$2 == "gamma" && $3 > 5000 { c++ } END { print c }'], stdin=b"")
        pf("filter_prefix_numbers", ['$2 == "gamma" && $3 > 5000 { c++ } END { print c }', str(filter_prefix)])
        pf("filter_missing_fields", ['$2 == "gamma" && $3 > 5000 { c++ } END { print c }', str(filter_missing)])
        pf("filter_duplicate_pred", ['$2 == "b" && $2 == "b" { c++ } END { print c }', str(filter_b)])
        pf("filter_float_delta", ['$2 == "b" { c += 1.5 } END { print c }', str(filter_b)])
        pf("filter_string_lit", ['$2 == "gamma" && $3 > "5000" { c++ } END { print c }', str(filter_txt)])
        pf("filter_strnum_gt_num", ['$2 > 2 { c++ } END { print c }', str(strnum)])
        pf("filter_strnum_gt_str", ['$2 > "2" { c++ } END { print c }', str(strnum)])
        op_names = {"==": "eq", "!=": "ne", "<": "lt", "<=": "le", ">": "gt", ">=": "ge"}
        for op, tag in op_names.items():
            pf(
                f"filter_op_{tag}",
                [f'$2 == "gamma" && $3 {op} 5000 {{ c++ }} END {{ print c }}', str(filter_txt)],
            )
        p("filter_string_vs_numeric_begin", ['BEGIN { print ("10" > "2"), (10 > 2) }'])

        # --- 1. Fast plan family: freq map ---------------------------------
        freq_prog = "{ a[$2]++ } END { for (k in a) print k, a[k] }"
        pf("freq_small", [freq_prog, str(freq_txt)], sort_lines=True)
        pf("freq_big_csv", ["-F,", freq_prog, str(big_csv)], sort_lines=True)
        pf("freq_stdin", [freq_prog], stdin=freq_txt.read_bytes(), sort_lines=True)
        pf("freq_empty_keys", ["-F,", freq_prog, str(freq_empty_keys)], sort_lines=True)
        pf("freq_keys_with_spaces", ["-F,", freq_prog, str(freq_keys_space)], sort_lines=True)
        pf("freq_high_cardinality", [freq_prog, str(freq_high)], sort_lines=True)
        pf("freq_prepopulated", ['BEGIN { a["z"] = 2 } ' + freq_prog, str(freq_txt)], sort_lines=True)
        pf("freq_short_keys", [freq_prog, str(freq_short)], sort_lines=True)
        pf("freq_empty_file", [freq_prog, str(empty)], sort_lines=True)

        # --- 1. Fast plan family: gsub -------------------------------------
        gsub_prog = '{ gsub(/foo/, "qux", $4); print $4 }'
        pf("gsub_small", [gsub_prog, str(gsub_txt)])
        pf("gsub_big_csv", ["-F,", gsub_prog, str(big_csv)])
        pf("gsub_stdin", [gsub_prog], stdin=gsub_txt.read_bytes())
        pf("gsub_needle_a", ['{ gsub(/a/, "xyz", $4); print $4 }', str(gsub_txt)])
        pf("gsub_needle_foobar", ['{ gsub(/foobar/, "x", $4); print $4 }', str(gsub_txt)])
        pf("gsub_needle_empty_repl", ['{ gsub(/foo/, "", $4); print $4 }', str(gsub_txt)])
        pf("gsub_ampersand", ['{ gsub(/foo/, "[&]", $4); print $4 }', str(gsub_txt)])
        pf("gsub_bs_ampersand", [r'{ gsub(/foo/, "\\&", $4); print $4 }', str(gsub_txt)])
        pf("gsub_bs_q", [r'{ gsub(/foo/, "\\q", $4); print $4 }', str(gsub_txt)])
        pf("gsub_bs_only", [r'{ gsub(/foo/, "\\", $4); print $4 }', str(gsub_txt)])
        pf("gsub_regex_class", ['{ gsub(/f[o]+/, "X", $4); print $4 }', str(gsub_txt)])
        pf("gsub_empty_match", ['{ n = gsub(/a*/, "-"); print n, $0 }', str(gsub_empty)])
        pf("gsub_overlap", ['{ gsub(/aa/, "X", $1); print $1 }', str(gsub_overlap)])
        pf("gsub_dollar0", ['{ gsub(/foo/, "qux"); print }', str(gsub_txt)])
        pf("gsub_field0_both", ['{ gsub(/foo/, "qux", $4); print $0 "|" $4 }', str(gsub_txt)])
        pf(
            "gsub_end_state",
            ['{ gsub(/foo/, "qux", $4); print $4 } END { print NR, NF, $0 }', str(gsub_txt)],
        )
        pf("gsub_overlong", [gsub_prog, str(gsub_long)])

        # --- 2. General AWK semantics & regressions ------------------------
        p("general_uninitialized", ['BEGIN { print x; print (x==""); print length(x) }'])
        p("general_bare_regex", ['/foo/ { print }', str(gsub_txt)])
        p("general_bare_regex_neg", ['!/foo/ { print }', str(gsub_txt)])
        p("general_ofs_rebuild_comma", ["-F,", '{ $1="x"; print }', str(csv_simple)])
        p("general_ofs_rebuild_begin", ["-F,", 'BEGIN { OFS=":" } { $1="x"; print }', str(csv_simple)])
        p("general_assign_dollar0", ['BEGIN { $0 = "c d"; print $1, NF }'])
        p("general_assign_extend_field", ['{ $5 = "z"; print NF, $0 }', str(multi1)])
        p("general_default_whitespace_fs", ['{ print NF; print $1 "|" $2 "|" $3 }', str(whitespace)])
        p("general_fs_comma_empty_line", ["-F,", '{ print NR, NF }', str(csv_emptyline)])
        p("general_fs_begin_print", ["-F,", 'BEGIN { print FS }'])
        p("general_v_fs_space", ["-v", "FS= ", '{ print NF, $1, $2 }', str(whitespace)])
        p("general_fs_regex", ["-F[0-9]", '{ print NF, $1, $2, $3, $4, $5 }', str(fs_regex)])
        p("general_arithmetic", ['BEGIN { print 1+2*3, (1+2)*3, 7-2, 8/4, 5%2, -3+1 }'])
        p("general_float_modulo", ['BEGIN { print 5 % 0.3 }'])
        p("general_compound_assign", ['BEGIN { x=10; x+=2; x-=3; x*=4; x/=2; x%=7; print x }'])
        p("general_inc_dec", ['BEGIN { x=5; print x++, x, ++x, x--, x, --x }'])
        p("general_precedence", ['BEGIN { print 2+3*4, 10-2-3, 20/5/2, (1+2)*3, (2+3 == 5) }'])
        p(
            "general_if_else_semicolon",
            ['BEGIN { x=2; if (x>1) print "big"; else print "small"; if (x<1) print "a"; else print "b" }'],
        )
        p(
            "general_while_break_continue",
            ['BEGIN { i=0; s=0; while (i<10) { i++; if (i%2==0) continue; if (i>7) break; s+=i } print i, s }'],
        )
        p("general_for_in", ['BEGIN { a["x"]=1; a["y"]=2; for (k in a) print k, a[k] }'], sort_lines=True)
        p(
            "general_next",
            ['NR == 2 { next } { print NR, $1 } END { print "end", NR }', str(multi1), str(multi2)],
        )
        p(
            "general_builtins_str",
            ['BEGIN { s="Hello World"; print length(s), substr(s,7,5), substr(s,7), substr(s,1,0), index(s,"World"), tolower(s), toupper(s) }'],
        )
        p(
            "general_split_clears_array",
            ['BEGIN { a["old"]=1; n=split("x y z", a); print n; for (k in a) print k, a[k] }'],
            sort_lines=True,
        )
        p("general_split_sep", ['BEGIN { n=split("a:b:c", a, ":"); print n, a[1], a[2], a[3] }'])
        p(
            "general_sub_gsub_tilde",
            ['BEGIN { s="foo bar foo"; n=sub(/foo/,"X",s); print n, s; m=gsub(/foo/,"Y",s); print m, s; print ("abc" ~ /b/), ("abc" !~ /z/) }'],
        )
        p(
            "general_regex_alt_group",
            ['BEGIN { print ("ab" ~ /a|b/), ("cd" ~ /a|b/), ("abab" ~ /(ab)+/), ("xyz" ~ /(ab)+/) }'],
        )
        p("general_concat", ['{ print $1 $2 }', str(multi1)])
        p("general_exit3_begin", ['BEGIN { print "bye"; exit 3 }'])
        p("general_exit3_main_end", ['{ print; if (NR == 2) exit 3 } END { print "end" }', str(multi1), str(multi2)])
        p("general_ofmt", ['BEGIN { OFMT="%.2f"; print 3.14159, 2, 100 }'])
        p("general_crlf", ['{ print NR, NF, length($0), length($2) }', str(crlf)])
        p("general_no_trailing_newline", ['{ print NR, $0 }', str(no_nl)])
        p("general_empty_file", ['{ print } END { print NR, NF }', str(empty)])
        p("general_very_long_line", ['{ print length($0), NF }', str(long_line)])
        p("general_multiple_files", ['{ print NR, $1 } END { print NR }', str(multi1), str(multi2)])
        p("general_stdin_no_files", ['{ print NR, $1 }'], stdin=b"a 1\nb 2\n")
        p("general_stdin_dash", ['{ print NR, $1 }', "-"], stdin=b"a 1\nb 2\n")

        # --- 3. CLI & error handling ---------------------------------------
        p("cli_F_attached", ["-F,", '{ print $1 "|" $2 }', str(csv_simple)])
        p("cli_F_separate", ["-F", ",", '{ print $1 "|" $2 }', str(csv_simple)])
        p("cli_v_separate", ["-v", "k=val", 'BEGIN { print k }'])
        p("cli_v_attached", ["-vk=val", 'BEGIN { print k }'])
        progfile = w("prog.awk", '{ print $1 }\n')
        p("cli_f_progfile", ["-f", str(progfile), str(multi1)])
        p("cli_double_dash_program", ["--", '{ print $1 }', str(multi1)])
        p("cli_double_dash_dash_F", ["--", "-F"], exact_rc=False)
        p("cli_missing_file_nonzero", ['{ print }', str(tmp / "does-not-exist.txt")], exact_rc=False)

        def test_missing_second():
            args = ['{ print $1 }', str(multi1), str(tmp / "missing-2.txt")]
            o_rc, o_out, o_err = s.run_tool(args)
            r_rc, r_out, r_err = run_cmd([awk] + args)
            assert o_rc != 0, f"oawk rc={o_rc} expected nonzero"
            assert r_rc != 0, f"awk rc={r_rc} expected nonzero"
            assert (o_out == r_out) or (o_rc == r_rc), (
                f"oawk rc={o_rc} out={o_out!r} err={o_err!r}; "
                f"awk rc={r_rc} out={r_out!r} err={r_err!r}"
            )

        s.check("cli_missing_second_file", test_missing_second)

        p("cli_directory_input_parity", ['{ print $1 }', str(tmp)])
        p("cli_parse_error_nonzero", ["BEGIN {"], exact_rc=False)

        # --- 4. Seeded randomized CSV differential -------------------------
        nrows = 5000 if ctx.stress else 500
        rnd_csv = w("random.csv", _make_random_csv(nrows))
        pf("random_sum", ["-F,", "{ s += $3 } END { print s }", str(rnd_csv)])
        pf("random_filter", ["-F,", '$2 == "gamma" && $3 > 5000 { c++ } END { print c }', str(rnd_csv)])
        pf("random_freq", ["-F,", freq_prog, str(rnd_csv)], sort_lines=True)
        pf("random_gsub", ["-F,", gsub_prog, str(rnd_csv)])

    return s.results
