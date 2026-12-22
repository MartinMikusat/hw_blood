#!/usr/bin/env python3
"""Exhaustive differential tests for `ojq` vs `/opt/homebrew/bin/jq`.

Every fast-plan family (select+construct, slurp-length, slurp-group_by,
field-update), the general evaluator, parallel >=1MiB file paths, malformed
rejection (exit 5), and seeded fuzzing. Each family is checked against jq
and, representatively, fast-vs-`--no-fast` via Suite.check_fast_vs_nofast.
Inputs are batched (many records per process) to stay fast and deterministic.
"""
from __future__ import annotations

import json
import random
import tempfile
from pathlib import Path

from tests.harness import REFS, RunContext, Suite, TestResult, run_cmd

JQ = REFS["jq"]
BIG = 1024 * 1024


def _blob(lines: list[bytes], trailing_nl: bool = True) -> bytes:
    data = b"\n".join(lines)
    return data + b"\n" if trailing_nl and lines else data


def _fuzz_line(rng: random.Random, i: int) -> bytes:
    """One tricky NDJSON record as raw bytes (token spellings preserved)."""
    status = rng.choice(["200", "400", "404", "500", "399", "0", "-1",
                         "200.0", "4e2", '"ok"', "null", "true", "500.5"])
    x = rng.choice(["0", "1", "-2", "2.5", "-2.25", "0.05", "0.005", "1.50",
                    "25.00", "1e2", "1.5e3", "1e-2", "1e20", "-0", "0.1",
                    "9999999999999999999", "-9999999999999999999",
                    "9223372036854775808", "null"])  # numeric/null: update-safe
    k = rng.choice(["0", "1", "-1", "1023", "200", "200.0", "2e2", "-0",
                    '"a"', r'"\u0061"', '"b"', '"z"', "true", "false",
                    "null", "[1]", "[1,2]", '{"a":1}', '{"b":2}'])
    path = rng.choice([
        "/ok", '/a"status":500', "/c\\", "héllo", "\U0001f600",
        'x"status":999', "p" * rng.choice([1, 20, 300])])
    pairs: list[tuple[str, str]] = [
        ("status", status),
        ("x", x),
        ("k", k),
        ("path", json.dumps(path, ensure_ascii=rng.choice([True, False]))),
        ("ms", rng.choice(["0", "5", "12.5", "1e2"])),
        ("user", '{"id":%d,"status":999}' % rng.randrange(10000)
         if rng.random() < 0.35 else '{"id":%d}' % rng.randrange(10000)),
    ]
    if i % 37 == 0:  # >24 top-level keys
        pairs += [(f"pad{j}", str(j)) for j in range(25)]
    if i % 53 == 0:  # long-ish line
        pairs.append(("long", json.dumps("q" * 5000)))
    if rng.random() < 0.18:  # duplicate keys: last wins in jq
        pairs.append(("status", rng.choice(["500", "200"])))
    if rng.random() < 0.12:  # duplicate x, last wins
        pairs.append(("x", rng.choice(["7", "-3", "0.5"])))
    pairs = [p for p in pairs if rng.random() > 0.08]  # missing fields
    rng.shuffle(pairs)  # key-order permutation
    return ("{" + ",".join(f'"{key}":{val}' for key, val in pairs) + "}").encode()


def _fuzz_blob(seed: int, n: int) -> bytes:
    rng = random.Random(seed)
    return _blob([_fuzz_line(rng, i) for i in range(n)])


def _big_blob(target: int, seed: int = 987654321) -> bytes:
    rng = random.Random(seed)
    lines: list[bytes] = []
    size = 0
    i = 0
    while size < target:
        line = _fuzz_line(rng, i)
        lines.append(line)
        size += len(line) + 1
        i += 1
    return _blob(lines)


def _pretty_big_blob() -> bytes:
    head = b'{"status":200,"x":1,"k":"head","path":"/h","ms":1,"user":{"id":1}}\n'
    obj = {"status": 500, "user": {"id": 9}, "path": "p", "ms": 3,
           "x": 2, "k": "big", "big": list(range(260000))}
    return head + json.dumps(obj, indent=1).encode() + b"\n"


def run_suite(ctx: RunContext) -> list[TestResult]:
    s = Suite("ojq", ctx)

    # --- local helpers -------------------------------------------------
    def P(name, args, data=None, sort=False, timeout=None):
        s.check_parity(name, args, [JQ] + args, stdin=data,
                       sort_lines=sort, timeout=timeout)

    def F(name, args, data=None, sort=False, timeout=None):
        s.check_fast_vs_nofast(name, args, stdin=data,
                                sort_lines=sort, timeout=timeout)

    def B(name, args, data=None, sort=False, timeout=None):
        """Parity vs jq AND fast-vs-no-fast cross-check."""
        P(name, args, data, sort, timeout)
        F(name + "__fast_vs_nofast", args, data, sort, timeout)

    def MAL(name, args, data=None, timeout=None):
        """Malformed JSON: ojq, ojq --no-fast and jq must all exit 5."""
        def fn(args=args, data=data):
            tout = timeout if timeout is not None else ctx.timeout
            o_rc, _, o_err = s.run_tool(args, stdin=data, timeout=tout)
            n_rc, _, n_err = s.run_tool(["--no-fast"] + args, stdin=data, timeout=tout)
            r_rc, _, r_err = run_cmd([JQ] + args, stdin=data, timeout=tout)
            assert o_rc == 5, f"ojq rc={o_rc} want 5 err={o_err!r} args={args}"
            assert n_rc == 5, f"ojq --no-fast rc={n_rc} want 5 err={n_err!r} args={args}"
            assert r_rc == 5, f"jq rc={r_rc} want 5 err={r_err!r} data={data!r}"
        s.check(name, fn)

    def BAD(name, args, data=None):
        """Error cases where only non-zero status (not exact rc) must match jq."""
        s.check_parity(name, args, [JQ] + args, stdin=data, exact_rc=False)

    SEL = ["-c", "select(.status >= 400) | {id: .user.id, path, ms}"]
    LEN = ["-c", "-s", "length"]
    GRP = ["-c", "-s", "group_by(.k) | map({s: .[0].k, n: length})"]
    UPD = ["-c", ".x |= (. * 2)"]

    # --- 1a. select + object construction ------------------------------
    sel_records = _blob([
        b'{"status":200,"user":{"id":1},"path":"/a","ms":5}',
        b'{"status":399,"user":{"id":2},"path":"/b","ms":6}',
        b'{"status":400,"user":{"id":3},"path":"/c","ms":7}',
        b'{"status":500,"user":{"id":4},"path":"/d","ms":8}',
        b'{"status":500,"path":"/no-user","ms":9}',
        b'{"user":{"id":6},"path":"/no-status","ms":10}',
        b'{"status":null,"user":{"id":7},"path":"/null","ms":11}',
        b'{"status":"500","user":{"id":8},"path":"/str","ms":12}',
        b'{"status":400.0,"user":{"id":9},"path":"/float","ms":13}',
        b'{"status":true,"user":null,"path":"/t","ms":14}',
        b'{}',
        b'{"status":501,"user":{"id":11,"name":"n"},"path":"/e","ms":15,"x":1}',
    ])
    B("fast_select_status_ge400", SEL, sel_records)

    # Every comparison operator x numeric / string / bool / null constants.
    cmp_input = _blob([
        b'{"v":4,"a":1}', b'{"v":5,"a":2}', b'{"v":6,"a":3}',
        b'{"v":null,"a":4}', b'{"v":true,"a":5}', b'{"v":false,"a":6}',
        b'{"v":"x","a":7}', b'{"a":8}', b'{"v":[1],"a":9}',
        b'{"v":{"k":1},"a":10}', b'{"v":4.5,"a":11}',
    ])
    for op in ["<", "<=", ">", ">=", "==", "!="]:
        P(f"select_op_v{op}5", ["-c", f"select(.v {op} 5) | {{v, a}}"], cmp_input)
    B("select_op_v_lt5_fvn", ["-c", "select(.v < 5) | {v, a}"], cmp_input)
    str_input = _blob([
        b'{"s":"ok","n":1}', b'{"s":"abc","n":2}', b'{"s":"m","n":3}',
        b'{"s":"zzz","n":4}', b'{"s":"","n":5}', b'{"n":6}', b'{"s":null,"n":7}',
    ])
    for op, const in [("==", '"ok"'), ("!=", '"ok"'), ("<", '"m"'),
                      ("<=", '"m"'), (">", '"m"'), (">=", '"abc"')]:
        P(f"select_str_s{op}{const}", ["-c", f"select(.s {op} {const}) | {{s, n}}"],
          str_input)
    bool_input = _blob([
        b'{"b":true,"n":1}', b'{"b":false,"n":2}', b'{"b":null,"n":3}',
        b'{"n":4}', b'{"b":0,"n":5}', b'{"b":1,"n":6}', b'{"b":"","n":7}',
    ])
    for op, const in [("==", "true"), ("!=", "true"), ("==", "false"),
                      ("==", "null"), ("!=", "null"), (">", "false"), ("<", "true")]:
        P(f"select_bool_b{op}{const}", ["-c", f"select(.b {op} {const}) | {{b, n}}"],
          bool_input)
    B("select_bool_eq_null_fvn", ["-c", "select(.b == null) | {b, n}"], bool_input)

    # 1..8 output fields, varied names and output key order permutations.
    wide = _blob([
        b'{"x":1,"f0":0,"f1":1,"f2":2,"f3":3,"f4":4,"f5":5,"f6":6,"f7":7}',
        b'{"f3":33,"x":2,"f0":10}', b'{"x":-1,"f0":99,"f1":99}',
        b'{"x":3}',
    ])
    for n in range(1, 9):
        fields = ",".join(f"f{i}: .f{i}" for i in range(n))
        P(f"select_output_{n}fields", ["-c", f"select(.x > 0) | {{{fields}}}"], wide)
    B("select_output_8fields_fvn",
      ["-c", "select(.x > 0) | {f7: .f7, f0: .f0, x, f3: .f3}"], wide)
    P("select_output_key_order_perm",
      ["-c", "select(.x > 0) | {b: .f1, a: .f0, x}"], wide)
    # Input key order permuted per-record must not change constructed output.
    permuted = _blob([
        b'{"ms":1,"path":"/p","user":{"id":1},"status":500}',
        b'{"user":{"id":2},"status":404,"ms":2,"path":"/q"}',
        b'{"path":"/r","status":200,"user":{"id":3},"ms":3}',
    ])
    B("select_input_key_order_perm", SEL, permuted)
    # Nested 2-level condition and output paths; varied key names.
    nested = _blob([
        b'{"a":{"b":1},"c":{"d":{"e":10}},"alpha":1}',
        b'{"a":{"b":2},"c":{"d":{"e":20}},"alpha":2}',
        b'{"a":{},"alpha":3}', b'{"alpha":4}',
        b'{"a":{"b":"x"},"c":null,"alpha":5}',
    ])
    B("select_nested2lvl", ["-c", "select(.a.b >= 2) | {v: .a.b, w: .c.d.e, alpha}"],
      nested)
    P("select_nested_str_key", ["-c", 'select(.a.b == "x") | {v: .a.b, alpha}'], nested)
    # Other output shapes: identity, bare select, array, nested path, scalar.
    P("select_identity_shape", ["-c", "select(.x > 0)"], wide)
    P("select_array_shape", ["-c", "select(.x > 0) | [.x, .f0]"], wide)
    P("select_nested_path_shape", ["-c", "select(.status >= 400) | .user.id"],
      sel_records)
    P("select_scalar_shape", ["-c", "select(.status >= 400) | .path"], sel_records)
    P("select_multiply_cond", ["-c", "select(.x * 2 > 3) | {x}"], wide)
    P("select_renamed_keys", ["-c", "select(.alpha >= 3) | {who: .alpha, beta: .a.b}"],
      nested)

    # --- 1b. `-s length` -------------------------------------------------
    len_cases: list[tuple[str, bytes]] = [
        ("empty", b""),
        ("blank_lines", b"\n\n  \n\t\n"),
        ("one_object", b'{"a":1}\n'),
        ("one_no_newline", b'{"a":1}'),
        ("many_objects", _blob([b'{"a":1}', b'{"b":2}', b'{}', b'{"c":[1,2]}'])),
        ("two_on_one_line_space", b'{"a":1} {"a":2}\n'),
        ("two_on_one_line_adjacent", b'{"a":1}{"a":2}\n'),
        ("three_on_one_line_mixed", b'{"a":1}{"a":2} {"a":3}\n{"a":4}{"a":5}\n'),
        ("pretty_multiline", b'{\n  "a": 1\n}\n{\n  "b": [\n    1,\n    2\n  ]\n}\n'),
        ("non_object_values", b'[1,2]\n"hi"\n42\ntrue\nnull\n'),
        ("non_object_same_line", b'[1,2] "hi" 42\n'),
        ("trailing_ws_blank", b'{"a":1}  \n\n{"a":2}\t\n   \n'),
        ("leading_ws_each_line", b'  {"a":1}\n\t{"a":2}\n'),
        ("crlf", b'{"a":1}\r\n{"a":2}\r\n'),
        ("crlf_two_on_line", b'{"a":1} {"a":2}\r\n'),
        ("no_trailing_newline_many", b'{"a":1}\n{"a":2}'),
        ("scalars_no_newline", b'42'),
        ("nested_same_line_objs", b'{"a":{"b":1}} {"a":{"b":2}}\n'),
        ("strings_with_braces", b'{"a":"}{"}\n{"a":"x\\\\"}\n'),
    ]
    for nm, data in len_cases:
        P(f"slurp_length_{nm}", LEN, data)
    B("slurp_length_two_on_line_fvn", LEN, b'{"a":1} {"a":2}\n{"a":3}\n')
    B("slurp_length_pretty_fvn", LEN, b'{\n "a": 1\n}\n{"b":2}\n')
    B("slurp_length_nonobject_fvn", LEN, b'[1,2]\n"hi"\n42\nnull\n')

    # --- 1c. `-s group_by(.k) | map({s: .[0].k, n: length})` -------------
    def grp_blob(tokens: list[bytes]) -> bytes:
        return _blob([b'{"k":' + t + b',"i":1}' for t in tokens])

    B("group_empty", GRP, b"")
    B("group_int_keys_0_1023", GRP,
      _blob([('{"k":%d}' % n).encode() for n in range(1023, -1, -1)]))
    P("group_int_keys_neg_large", GRP, grp_blob(
        [b"-5", b"0", b"9999999999", b"-9999999999", b"5", b"-5", b"0"]))
    P("group_float_repr_preservation", GRP, grp_blob(
        [b"200.0", b"200", b"200.00", b"2e2", b"2.0e2", b"201.5", b"201.50"]))
    P("group_minus_zero_vs_zero", GRP, grp_blob(
        [b"-0", b"0", b"-0.0", b"0.0", b"-0e2", b"1", b"-0"]))
    P("group_scientific_keys", GRP, grp_blob(
        [b"1e2", b"100", b"1.0e2", b"1e-2", b"0.01", b"1.5e3", b"1500"]))
    P("group_string_keys", GRP, grp_blob(
        [b'"b"', b'"a"', b'"b"', b'""', b'"aa"', b'"a"']))
    P("group_escaped_string_keys", GRP, _blob([
        rb'{"k":"a\"b"}', rb'{"k":"a\"b"}', rb'{"k":"c\\"}', rb'{"k":"c\\"}',
        rb'{"k":"x\ny"}', rb'{"k":"x\ny"}', rb'{"k":"\t"}']))
    P("group_unicode_escape_vs_literal", GRP, _blob([
        rb'{"k":"\u0061"}', b'{"k":"a"}', rb'{"k":"\u00e9"}',
        '{"k":"é"}'.encode(), rb'{"k":"\ud83d\ude00"}',
        '{"k":"\U0001f600"}'.encode(), rb'{"k":"\u0061"}']))
    P("group_bool_null_keys", GRP, grp_blob(
        [b"true", b"false", b"null", b"true", b"false", b"null", b"null"]))
    P("group_array_object_keys", GRP, grp_blob(
        [b"[1,2]", b"[1,2]", b"[2]", b'{"a":1}', b'{"a":1}', b'{"a":2}', b"[]", b"{}"]))
    # jq sort order: null < false < true < number < string < array < object
    P("group_mixed_type_sort_order", GRP, grp_blob([
        b'{"z":1}', b"[9]", b'"s"', b"42", b"true", b"null", b"false",
        b"-1", b'"a"', b"[1]", b"{}", b'{"a":1}', b"0", b"false", b"null"]))
    P("group_missing_k_is_null", GRP, _blob([
        b'{"i":1}', b'{"k":null}', b'{"k":1}', b'{"i":2}']))
    hi_rng = random.Random(424242)
    hi_keys = list(range(2100))
    hi_rng.shuffle(hi_keys)
    B("group_high_cardinality_2100", GRP,
      _blob([('{"k":%d}' % n).encode() for n in hi_keys] +
            [('{"k":%d}' % n).encode() for n in hi_keys[:50]]))
    P("group_by_nested_key", ["-c", "-s", "group_by(.a.b) | map({s: .[0].a.b, n: length})"],
      _blob([b'{"a":{"b":2}}', b'{"a":{"b":1}}', b'{"a":{"b":2}}', b'{"a":null}']))

    # --- 1d. field updates ------------------------------------------------
    upd_input = _blob([
        b'{"x":0.05,"i":1}', b'{"x":0.005,"i":2}', b'{"x":1.50,"i":3}',
        b'{"x":25.00,"i":4}', b'{"x":-2.25,"i":5}', b'{"x":0,"i":6}',
        b'{"x":-0,"i":7}', b'{"x":1e2,"i":8}', b'{"x":1e20,"i":9}',
        b'{"x":9999999999999999999,"i":10}', b'{"x":123456789.125,"i":11}',
        b'{"i":12}', b'{"x":null,"i":13}', b'{"x":2,"i":14}',
        b'{"x":0.1,"i":15}', b'{"x":1e-2,"i":16}', b'{"x":3.14159,"i":17}',
    ])
    for label, filt in [
        ("mul2", ".x |= (. * 2)"), ("two_mul", ".x |= (2 * .)"),
        ("add1", ".x |= (. + 1)"), ("sub_half", ".x |= (. - 0.5)"),
        ("div2", ".x |= (. / 2)"), ("mul3", ".x |= (. * 3)"),
        ("add_float", ".x |= (. + 0.25)"), ("div3", ".x |= (. / 3)"),
    ]:
        P(f"update_x_{label}", ["-c", filt], upd_input)
    B("update_mul2_fvn", UPD, upd_input)
    B("update_add1_fvn", ["-c", ".x |= (. + 1)"], upd_input)
    P("update_nested_field", ["-c", ".a.b |= (. * 2)"],
      _blob([b'{"a":{"b":1.5}}', b'{"a":{"b":0.05}}', b'{"a":{}}', b'{}', b'{"a":null}']))
    P("update_spaced_key", ["-c", '.["a b"] |= (. + 1)'],
      _blob([b'{"a b":1}', b'{"x":2}', b'{"a b":null}']))
    P("update_other_field_name", ["-c", ".total |= (. * 10)"],
      _blob([b'{"total":1.50}', b'{"total":0}']))
    P("update_status_add1", ["-c", ".status |= (. + 1)"], sel_records)

    # --- 2. Adversarial JSON across all 4 fast plans + general '.' -------
    adv_lines = [
        rb'{"status":200,"path":"/a\"status\":500","x":1,"k":"s1","user":{"id":1},"ms":5}',
        rb'{"status":500,"path":"/c\\","x":2,"k":"s2","user":{"id":2},"ms":6}',
        rb'{"path":"\"status\":500","status":200,"x":3,"k":"s3","user":{"id":3},"ms":7}',
        rb'{"user":{"status":999,"id":4},"status":200,"x":4,"k":"s4","path":"/d","ms":8}',
        rb'{"status":200,"x":5,"k":"s5","path":"/e","ms":9,"user":{"id":5,"status":999}}',
        rb'{"st\u0061tus":500,"x":6,"k":"s6","path":"/f","ms":10,"user":{"id":6}}',
        rb'{"status":500,"x":7,"k":"s7","path":"\ud83d\ude00","ms":11,"user":{"id":7},"\ud83d\ude00":1}',
        rb'{"status":200,"status":500,"x":8,"k":"s8","path":"/g","ms":12,"user":{"id":8}}',
        rb'{"status":500,"status":200,"x":9,"k":"s9","path":"/h","ms":13,"user":{"id":9}}',
        rb'{"status":500,"status":500,"x":1,"x":42,"k":"dupx","path":"/i","ms":14,"user":{"id":10}}',
        b'{"status":500,"x":1e2,"k":"sci1","path":"/j","ms":15,"user":{"id":11}}',
        b'{"status":500,"x":1.5e3,"k":"sci2","path":"/k","ms":16,"user":{"id":12}}',
        b'{"status":500,"x":1e-2,"k":"sci3","path":"/l","ms":17,"user":{"id":13}}',
        b'{"status":500,"x":1e20,"k":"sci4","path":"/m","ms":18,"user":{"id":14}}',
        b'{"status":500,"x":9999999999999999999,"k":"big1","path":"/n","ms":19,"user":{"id":15}}',
        b'{"status":500,"x":-9999999999999999999,"k":"big2","path":"/o","ms":20,"user":{"id":16}}',
        rb'{"status":500,"x":21,"k":"esc","path":"tab\tNL\nquote\"bs\\","ms":21,"user":{"id":17}}',
        rb'{"status":500,"x":22,"k":"slash","path":"a\/b","ms":22,"user":{"id":18}}',
        b'{"status":500,"x":23,"k":null,"path":"/p","ms":23,"user":{"id":19}}',
        b'{"status":500,"x":null,"k":"nullx","path":"/q","ms":24,"user":{"id":20}}',
        b'{"x":25,"k":"nostatus","path":"/r","ms":25,"user":{"id":21}}',
    ]
    adv_lines.append(
        b'{"status":500,"x":26,"k":"manykeys","path":"/s","ms":26,"user":{"id":22},' +
        b",".join(b'"k%d":%d' % (j, j) for j in range(28)) + b"}")  # >24 keys
    adv_lines.append(
        b'{"status":500,"x":27,"k":"nestedmany","path":"/t","ms":27,"user":{"id":23},'
        b'"nest":{' + b",".join(b'"n%d":%d' % (j, j) for j in range(20)) + b"}}")  # >16 nested
    adv_lines.append(b'{"status":500,"x":28,"k":"longline","path":"' +
                     b"a" * 70000 + b'","ms":28,"user":{"id":24}}')  # >64KiB line
    adv = _blob(adv_lines)
    for nm, args in [("dot", ["-c", "."]), ("select", SEL), ("length", LEN),
                     ("group", GRP), ("update_x", UPD),
                     ("update_status", ["-c", ".status |= (. + 1)"])]:
        P(f"adversarial_allplans_{nm}", args, adv)
    B("adversarial_dot_fvn", ["-c", "."], adv)
    B("adversarial_select_fvn", SEL, adv)
    # Same tricky corpus with CRLF, no trailing newline, padded whitespace.
    P("adversarial_crlf_select", SEL, adv.replace(b"\n", b"\r\n"))
    P("adversarial_crlf_dot", ["-c", "."], adv.replace(b"\n", b"\r\n"))
    P("adversarial_no_trailing_nl_select", SEL, adv.rstrip(b"\n"))
    P("adversarial_no_trailing_nl_length", LEN, adv.rstrip(b"\n"))
    ws_adv = _blob([b"  \t" + ln + b"  \t" for ln in adv_lines[:6]])
    B("adversarial_ws_padded_select", SEL, ws_adv)
    P("adversarial_ws_padded_update", UPD, ws_adv)
    # Pretty-printed (multi-line) form of the first adversarial records.
    pretty_adv = b""
    for ln in adv_lines[:3]:
        pretty_adv += json.dumps(json.loads(ln), indent=2).encode() + b"\n"
    P("adversarial_pretty_select", SEL, pretty_adv)
    P("adversarial_pretty_dot", ["-c", "."], pretty_adv)
    P("adversarial_pretty_update", UPD, pretty_adv)
    P("adversarial_pretty_length", LEN, pretty_adv)
    # >=19-digit integers in select(.x>0): i64-overflow tripwire for cond_keep.
    huge = _blob([
        b'{"x":9999999999999999999,"i":1}', b'{"x":-9999999999999999999,"i":2}',
        b'{"x":9223372036854775807,"i":3}', b'{"x":9223372036854775808,"i":4}',
        b'{"x":-9223372036854775808,"i":5}', b'{"x":-9223372036854775809,"i":6}',
        b'{"x":18446744073709551615,"i":7}', b'{"x":0,"i":8}',
        b'{"x":1e20,"i":9}', b'{"x":123456789012345678901234567890,"i":10}',
    ])
    for op in [">", "<", ">=", "<=", "=="]:
        const = "0" if op != "==" else "9999999999999999999"
        P(f"huge_int_select_x{op}{const}",
          ["-c", f"select(.x {op} {const}) | {{x, i}}"], huge)
    B("huge_int_select_gt0_fvn", ["-c", "select(.x > 0) | {x, i}"], huge)
    P("huge_int_dot", ["-c", "."], huge)
    P("huge_int_update_mul1", ["-c", ".x |= (. * 1)"], huge)
    P("huge_int_group", GRP, _blob([
        b'{"k":9999999999999999999}', b'{"k":-9999999999999999999}',
        b'{"k":9223372036854775808}', b'{"k":9999999999999999999}']))
    # Long output-key regression: plan_select prefix_buf[1024] OOB write.
    for klen in [100, 512, 1019, 1020, 1021, 1022, 1023, 1024, 1100, 2048]:
        key = "k" * klen
        filt = f'select(.x > 0) | {{"{key}": .y, "b": .z}}'
        data = _blob([b'{"x":1,"y":"yes","z":2}', b'{"x":-1,"y":"no","z":3}',
                      b'{"x":2,"z":4}'])
        if klen == 1020:
            B(f"long_output_key_len{klen}", ["-c", filt], data)
        else:
            P(f"long_output_key_len{klen}", ["-c", filt], data)
    # Long *input* key names (status-like key of 700 chars) + decoys.
    long_in = ("k" * 700).encode()
    P("long_input_key_select",
      ["-c", f'select(."{long_in.decode()}" > 0) | {{v: ."{long_in.decode()}"}}'],
      _blob([b'{"' + long_in + b'":5}', b'{"' + long_in + b'":-1}']))

    # --- 3. Malformed JSON: must exit 5 on EVERY fast plan ---------------
    MAL("malformed_bare_value_length", LEN, b'{"a":}\n')
    MAL("malformed_bare_value_dot", ["-c", "."], b'{"a":}\n')
    MAL("malformed_notjson_length", LEN, b"{not json}\n")
    MAL("malformed_notjson_dot", ["-c", "."], b"{not json}\n")
    mal_blobs: list[tuple[str, bytes]] = [
        ("bad_literal_tru", b'{"k":5,"x":1,"status":500,"bad":tru}\n'),
        ("bad_escape_q", b'{"k":1,"x":1,"status":500,"bad":"\\q","y":2}\n'),
        ("unterminated_string", b'{"k":1,"x":2,"status":500,"path":"abc}\n'),
        ("trailing_comma", b'{"k":1,"x":2,"status":500,}\n'),
        ("unclosed_brace", b'{"k":1,"x":2,"status":500\n'),
        ("trailing_comma_array", b'{"k":[1,2,],"x":1,"status":500}\n'),
        ("bad_null_literal", b'{"k":nul,"x":1,"status":500}\n'),
        ("single_quotes", b"{'k':1,'x':2,'status':500}\n"),
        ("missing_colon", b'{"k" 1,"x":2,"status":500}\n'),
        ("missing_comma", b'{"k":1 "x":2,"status":500}\n'),
        ("bare_word_value", b'{"k":hello,"x":2,"status":500}\n'),
        ("unclosed_array", b'{"k":[1,2,"x":1,"status":500}\n'),
        ("control_char_in_string", b'{"k":"a\x01b","x":2,"status":500}\n'),
    ]
    # Canonical plans exactly as the spec names them for the tru/\q/01 lines.
    plan_args: list[tuple[str, list[str]]] = [
        ("select", SEL), ("length", LEN), ("group", GRP), ("update", UPD),
        ("dot", ["-c", "."]),
    ]
    for bnm, data in mal_blobs:
        for pnm, args in plan_args:
            MAL(f"malformed_{bnm}_via_{pnm}", args, data)
    # Malformed on a later line after valid records (partial-output safety).
    MAL("malformed_second_line_select", SEL,
        b'{"status":500,"user":{"id":1},"path":"/a","ms":1}\n{"k":5,"bad":tru}\n')
    MAL("malformed_second_line_length", LEN,
        b'{"a":1}\n{"a":}\n')
    MAL("malformed_second_line_group", GRP,
        b'{"k":1}\n{"k":2,"bad":"\\q"}\n')
    MAL("malformed_second_line_update", UPD,
        b'{"x":1}\n{"x":2,"bad":tru}\n')
    MAL("malformed_no_trailing_newline", ["-c", ".x"], b'{"x":1')
    MAL("malformed_truncated_string_eof", ["-c", "."], b'{"x":"abc')

    # --- 4. Parallel >=1MiB regular-file (pread) paths -------------------
    filler = b'{"a":1,"x":2,"k":"f","status":200,"path":"/f","ms":1,"user":{"id":1}}\n'
    filler_reps = (1_220_000 // len(filler)) + 1
    with tempfile.TemporaryDirectory() as td:
        td_path = Path(td)

        def wf(name: str, data: bytes) -> str:
            p = td_path / name
            p.write_bytes(data)
            return str(p)

        # 4a. ~1.3MiB tricky NDJSON: all 4 fast plans, vs jq and fast/nofast.
        big_data = _big_blob(BIG + 320 * 1024)
        assert len(big_data) >= BIG, len(big_data)
        big_file = wf("big.ndjson", big_data)
        for nm, filt in [("select", SEL), ("length", LEN), ("group", GRP),
                         ("update", UPD), ("dot", ["-c", "."])]:
            B(f"parallel_big1mb_{nm}", filt + [big_file], timeout=30.0)

        # 4b. 1 NDJSON line + huge pretty multi-line object (mid-object split).
        pretty_file = wf("pretty_big.json", _pretty_big_blob())
        assert Path(pretty_file).stat().st_size >= BIG
        for nm, filt in [("select", SEL), ("update", UPD), ("length", LEN),
                         ("group", GRP)]:
            B(f"parallel_pretty_big_{nm}", filt + [pretty_file], timeout=30.0)

        # 4c. Two objects on one line near the end (parallel -s length bailout),
        # plus the adjacent-no-space variant.
        two_line = wf("two_on_line.ndjson",
                      filler * filler_reps + b'{"a":1} {"a":2}\n')
        adj_line = wf("adjacent.ndjson",
                      filler * filler_reps + b'{"a":1}{"a":2}\n')
        assert Path(two_line).stat().st_size >= BIG
        B("parallel_two_on_line_length", LEN + [two_line], timeout=30.0)
        B("parallel_adjacent_length", LEN + [adj_line], timeout=30.0)
        P("parallel_two_on_line_dot", ["-c", ".", two_line], timeout=30.0)
        P("parallel_two_on_line_select", SEL + [two_line], timeout=30.0)

        # 4d. Malformed line near the end of a >=1MiB file: must exit 5.
        bad_file = wf("bad_tail.ndjson",
                      filler * filler_reps + b'{"k":5,"x":1,"status":500,"bad":tru}\n')
        assert Path(bad_file).stat().st_size >= BIG
        for nm, filt in [("select", SEL), ("length", LEN), ("group", GRP),
                         ("update", UPD), ("dot", ["-c", "."])]:
            MAL(f"parallel_malformed_tail_{nm}", filt + [bad_file], timeout=30.0)
        bad2 = wf("bad_tail2.ndjson",
                  filler * filler_reps + b'{"k":1,"x":1,"bad":"\\q","y":2}\n')
        MAL("parallel_malformed_tail_escape_length", LEN + [bad2], timeout=30.0)
        MAL("parallel_malformed_tail_escape_select", SEL + [bad2], timeout=30.0)

        # 4e. Just under the threshold (stdin-sized file) as control.
        under = wf("under.ndjson", _big_blob(BIG - 128 * 1024, seed=777))
        B("parallel_under_threshold_select", SEL + [under], timeout=30.0)
        B("parallel_under_threshold_length", LEN + [under], timeout=30.0)

        # --- 5 (file-based parts). CLI file handling ---------------------
        f1 = wf("f1.ndjson", b'{"a":1}\n{"a":2}\n')
        f2 = wf("f2.ndjson", b'{"a":3}\n{"b":4}')  # no trailing newline in f2
        B("cli_multiple_files_dot", ["-c", ".", f1, f2])
        P("cli_multiple_files_length", LEN + [f1, f2])
        P("cli_multiple_files_slurp_dot", ["-c", "-s", ".", f1, f2])
        P("cli_dashdash_separator", ["-c", "--", ".", f1])
        P("cli_dashdash_select", ["-c", "--", "select(.a > 1) | {a}", f1, f2])
        empty_file = wf("empty.ndjson", b"")
        P("cli_empty_file_dot", ["-c", ".", empty_file])
        B("cli_empty_file_length", LEN + [empty_file])
        P("cli_empty_file_group", GRP + [empty_file])
        BAD("cli_missing_file", ["-c", ".", str(td_path / "nope.ndjson")])
        BAD("cli_missing_second_file", ["-c", ".", f1, str(td_path / "nope.ndjson")])
        BAD("cli_missing_file_select", SEL + [str(td_path / "nope.ndjson")])

    # --- 5. General evaluator & CLI (stdin) --------------------------------
    samples = _blob([
        b'{"a":{"b":42},"a b":7,"arr":[10,20,30]}',
        b'[1,2,3]', b'"hello"', b'42', b'null', b'{"x":1}',
    ])
    P("general_identity_pretty", ["."],
      b'{"a":1}\n[1,2]\n"x"\n42\nnull\ntrue\n')
    B("general_identity_compact", ["-c", "."], samples)
    obj_samples = _blob([
        b'{"a":{"b":42},"a b":7,"arr":[10,20,30]}',
        b'{"a":{"b":1},"arr":[]}', b'{"x":1}', b'{}',
    ])
    arr_samples = _blob([b'[10,20,30]', b'[]', b'["only"]'])
    P("general_field_nested", ["-c", ".a.b"], obj_samples)
    P("general_field_spaced_bracket", ["-c", '.["a b"]'], obj_samples)
    P("general_index0", ["-c", ".[0]"], arr_samples)
    P("general_index_neg1", ["-c", ".[-1]"], arr_samples)
    P("general_index_oob", ["-c", ".[99]"], arr_samples)
    P("general_iterate", ["-c", ".[]"], b'[10,20,30]\n{"a":1,"b":2}\n')
    P("general_optional_field", ["-c", ".missing"], obj_samples)
    P("general_optional_nested", ["-c", ".missing.deeper[3]"], obj_samples)
    P("general_array_construct", ["-c", "[.a.b, .arr[0], 99]"], obj_samples)
    P("general_object_construct", ["-c", "{v: .a.b, w: .arr[-1], z: null}"], obj_samples)
    P("general_object_shorthand", ["-c", "{a, arr}"], obj_samples)
    P("general_string_literal", ["-c", '"lit"'], samples)
    len_input = _blob([
        b'null', b'42', b'-3.5', b'"hello"', '"héllo\U0001f600"'.encode(),
        b'""', b'[1,2,3]', b'[]', b'{"a":1,"b":2}', b'{}', b'"\\u0061b"',
    ])
    B("general_length_values", ["-c", "length"], len_input)
    P("general_length_string_filter", ["-c", "select(length > 3)"], len_input)
    BAD("general_length_bool_error", ["-c", "length"], b"true\n")
    arith = _blob([b'{"a":6,"b":3}', b'{"a":1.5,"b":0.5}', b'{"a":0,"b":0}'])
    for nm, expr in [("add", ".a + .b"), ("sub", ".a - .b"), ("mul", ".a * .b"),
                     ("div", ".a / .b"), ("mod_like", ".a + .b * 2"),
                     ("paren", "(.a + .b) * 2"), ("neg", "-.a"),
                     ("add_null", ".a + null"), ("mul_null", ".a * null")]:
        P(f"general_arith_{nm}", ["-c", expr], arith)
    logic = _blob([b'{"a":true,"b":false}', b'{"a":false,"b":false}',
                   b'{"a":true,"b":true}', b'{"a":null,"b":true}'])
    P("general_and", ["-c", ".a and .b"], logic)
    P("general_or", ["-c", ".a or .b"], logic)
    P("general_not", ["-c", "not"], _blob([b"true", b"false", b"null", b"0", b'""']))
    P("general_compare_chain", ["-c", ".a < .b"], arith)
    P("general_map_array", ["-c", "map(. + 1)"], b"[1,2,3]\n[]\n[0.5]\n")
    P("general_map_objects", ["-c", "map(.x * 2)"],
      _blob([b'[{"x":1},{"x":2}]', b'[{"x":0.05}]']))
    P("general_map_slurp", ["-c", "-s", "map(.a)"], arith)
    P("general_select_generic", ["-c", "select(.a > 2)"], arith)
    P("general_raw_output_strings", ["-r", ".path"], sel_records)
    P("general_raw_output_dot", ["-r", "."], b'"hi"\n42\n"x\\ny"\n')
    P("general_raw_compact_bundled", ["-cr", ".path"], sel_records)
    P("general_slurp_compact_bundled", ["-sc", "length"], arith)
    P("general_compact_slurp_bundled", ["-cs", "."], arith)
    P("general_slurp_raw_bundled", ["-sr", ".[0].path"], sel_records)
    B("general_slurp_dot_fvn", ["-c", "-s", "."], arith)
    P("general_dash_stdin", ["-c", ".", "-"], samples)
    P("general_dash_stdin_select", SEL + ["-"], sel_records)
    P("general_empty_stdin_dot", ["-c", "."], b"")
    P("general_empty_stdin_select", SEL, b"")
    P("general_empty_stdin_length_slurp", LEN, b"")
    BAD("general_invalid_filter_open", ["-c", "select("], samples)
    BAD("general_invalid_filter_bracket", ["-c", ".["], samples)
    BAD("general_invalid_filter_garbage", ["-c", "@@@@"], samples)
    BAD("general_unknown_function", ["-c", "nosuchfn"], samples)
    BAD("general_div_zero", ["-c", ".a / 0"], _blob([b'{"a":1}']))

    # --- 6. Seeded randomized differential fuzzing -------------------------
    n_fuzz = 5000 if ctx.stress else 500
    fuzz = _fuzz_blob(20261223, n_fuzz)
    fuzz_queries: list[tuple[str, list[str]]] = [
        ("select", SEL),
        ("select_x_lt10", ["-c", "select(.x < 10) | {x, k, path}"]),
        ("length", LEN),
        ("group", GRP),
        ("update_mul2", UPD),
        ("update_add1", ["-c", ".x |= (. + 1)"]),
        ("dot", ["-c", "."]),
        ("general_construct", ["-c", "{s: .status, x: .x, k: .k, u: .user.id}"]),
        ("general_status", ["-c", ".status"]),
    ]
    for nm, args in fuzz_queries:
        P(f"fuzz{n_fuzz}_{nm}_vs_jq", args, fuzz, timeout=30.0)
    for nm, args in fuzz_queries[:5]:
        F(f"fuzz{n_fuzz}_{nm}_fast_vs_nofast", args, fuzz, timeout=30.0)
    # A second seed so a single unlucky draw cannot hide a family bug.
    fuzz2 = _fuzz_blob(13579, 300 if not ctx.stress else 1500)
    B("fuzz_second_seed_select", SEL, fuzz2, timeout=30.0)
    B("fuzz_second_seed_update", ["-c", ".x |= (. - 0.5)"], fuzz2, timeout=30.0)
    B("fuzz_second_seed_group", GRP, fuzz2, timeout=30.0)

    return s.results
