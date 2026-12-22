# W6 — `std.text` / `std.sys.Process` / collections probe

Target: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, macOS arm64.
Every command run under `timeout 15` from a throwaway `mktemp -d` package.
Nothing here is a compiler ICE or hang; the findings are **two wrong-result bugs
in Unicode handling, one wrong-result bug in subprocess exit status, and one
whitespace-set inconsistency**. Everything else probed held up.

Repro scaffold used throughout (fresh `mktemp -d`, `package.blood` +
`main.blood`, then `blood run`):

```blood
Package {
    name: "p"
    version: "0.1.0"
    entry: "p.main"
}
```

---

## 1. `std.text.upper` does not case-map `ß` (returns the input unchanged)

`ß` (U+00DF) is not left alone by any mainstream case mapper: full uppercase is
`SS`; the simple 1:1 mapping in `UnicodeData.txt` is `ẞ` (U+1E9E). Blood returns
the input byte-for-byte, so `upper` is a no-op on the one character German
uppercasing is famous for.

```blood
namespace p
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out("1 upper(ß)=[${std.text.upper("ß")}] bytes=${std.text.len(std.text.upper("ß"))}\n")?
    std.sys.Stdio.write_out("5 upper(straße)=[${std.text.upper("straße")}]\n")?
}
```

```
$ timeout 15 blood run ; echo "EXIT=$?"
1 upper(ß)=[ß] bytes=2
5 upper(straße)=[STRAßE]
EXIT=0
```

Expected: `SS` / bytes=2 (full mapping) or `ẞ` / bytes=3 (simple mapping).
Got: `ß` / bytes=2, i.e. no mapping at all. `straße` → `STRAßE` (mixed
upper/lower inside one word), which is the visible symptom.

---

## 2. `std.text.lower` silently drops the combining dot of `İ` (lossy, wrong bytes)

`İ` (U+0130, `LATIN CAPITAL LETTER I WITH DOT ABOVE`) lowercases to the
two-codepoint sequence `i` + U+0307 (`i̇`, 3 bytes). Blood emits a bare `i`
(1 byte). The dot is dropped, so the result is neither the Unicode full mapping
nor the "unchanged on no simple mapping" behaviour — it is a *lossy* conversion
that silently destroys one codepoint.

```blood
namespace p
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out("2 lower(İ)=[${std.text.lower("İ")}] bytes=${std.text.len(std.text.lower("İ"))}\n")?
}
```

```
$ timeout 15 blood run ; echo "EXIT=$?"
2 lower(İ)=[i] bytes=1
EXIT=0
```

Expected (`str::to_lowercase` in Rust, `strings.ToLower` in Go): `i̇`, 3 bytes —
or, if only 1:1 simple mappings are ever done, `İ` unchanged. Returning `i` is a
round-trip-breaking change of the text.

Related, same run (correct for reference): `"ΣΣ".lower()` → `σσ`, `"ǅ".lower()` →
`ǆ`, `"SS".lower()` → `ss`. So only the multi-codepoint expansions are broken;
simple 1:1 mappings work.

---

## 3. `str.trim` treats FF as whitespace but **not VT** (U+000B)

`trim`/`trim_start`/`trim_end`/`trim_view` all trim exactly
`{U+0009 TAB, U+000A LF, U+000C FF, U+000D CR, U+0020 SPACE}`. Vertical tab
(U+000B) is missing, while form feed (U+000C) is present — so the set is neither
the C `isspace` set (which has both) nor Rust's `char::is_whitespace` set (which
has both) nor Go's `unicode.IsSpace` (which has both). A CSV/TSV-style feed
separated by `\v` will not trim.

Full table from `for i in 0..0x21 { "…x…".trim() }` (`Z` is the sentinel
payload, `len=3` means **not** trimmed, `len=1` means trimmed):

```
0:len=3 1:len=3 2:len=3 3:len=3 4:len=3 5:len=3 6:len=3 7:len=3 8:len=3
9:len=1 10:len=1 11:len=3 12:len=1 13:len=1 14:len=3 15:len=3 16..31:len=3
32:len=1
```

`st=`/`en=`/`mv=` columns (`trim_start`, `trim_end`, `trim_view`) were identical
for every codepoint, so all four entry points share the same set.

Minimal repro:

```blood
namespace p
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out("3 trim(VT)=[${"\u{000B}x\u{000B}".trim()}] bytes=${std.text.len("\u{000B}x\u{000B}".trim())}\n")?
    std.sys.Stdio.write_out("4 trim(FF)=[${"\u{000C}x\u{000C}".trim()}] bytes=${std.text.len("\u{000C}x\u{000C}".trim())}\n")?
}
```

```
$ timeout 15 blood run ; echo "EXIT=$?"
3 trim(VT)=[<VT>x<VT>] bytes=3     # U+000B still present
4 trim(FF)=[x] bytes=1             # U+000C removed
EXIT=0
```

### 3b. (same family, lower severity) `trim` is ASCII-only; NBSP / U+200B / U+3000 / U+FEFF are kept

```blood
std.text.len("\u{00A0}x\u{00A0}".trim())   # 5 bytes  (NBSP kept)
std.text.len("\u{200B}x\u{200B}".trim())   # 7 bytes  (ZWSP kept)
std.text.len("\u{3000}x\u{3000}".trim())   # 7 bytes  (ideographic space kept)
std.text.len("\u{FEFF}x\u{FEFF}".trim())   # 7 bytes  (BOM kept)
```

Rust `str::trim` and Go `strings.TrimSpace` both strip NBSP and U+3000. If
ASCII-only `trim` is the documented contract this is fine, but then VT (U+000B)
being skipped while FF (U+000C) is stripped is still a bug — the ASCII set itself
is inconsistent.

---

## 4. Subprocess exit status: **every** signal death is reported as `code(1)`

`std.sys.Exit` is `{ Code { code: u8 } Signal { number: u8 } Unknown }`, and
`std.sys.wait_exit(bits)` exists, but on macOS `std.sys.Process.run_status`
never produces `Signal`. A child killed by SIGKILL, SIGTERM or SIGSEGV all come
back as `.Code { code: 1 }`, indistinguishable from a plain `exit 1`.

```blood
namespace p

fn p(s: str) needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out(s)?
}

pub fn main() needs { std.sys.Stdio, std.sys.Process } fails { std.sys.IoError } {
    let r1 = std.sys.Process.run_status(std.sys.command("true"))?
    p("true    -> ${std.text.show(r1.status)}\n")?
    let r2 = std.sys.Process.run_status(std.sys.command("false"))?
    p("false   -> ${std.text.show(r2.status)}\n")?

    let c4 = std.sys.command("sh")
    std.sys.arg(mut c4, "-c")
    std.sys.arg(mut c4, "kill -9 $$")
    let r4 = std.sys.Process.run_status(c4)?
    p("sigkill -> ${std.text.show(r4.status)}\n")?

    let c5 = std.sys.command("sh")
    std.sys.arg(mut c5, "-c")
    std.sys.arg(mut c5, "kill -TERM $$")
    let r5 = std.sys.Process.run_status(c5)?
    p("sigterm -> ${std.text.show(r5.status)}\n")?

    let c6 = std.sys.command("sh")
    std.sys.arg(mut c6, "-c")
    std.sys.arg(mut c6, "kill -SEGV $$")
    let r6 = std.sys.Process.run_status(c6)?
    p("sigsegv -> ${std.text.show(r6.status)}\n")?

    let c7 = std.sys.command("sh")
    std.sys.arg(mut c7, "-c")
    std.sys.arg(mut c7, "exit 42")
    let r7 = std.sys.Process.run_status(c7)?
    p("exit42  -> ${std.text.show(r7.status)}\n")?
}
```

```
$ timeout 15 blood run ; echo "EXIT=$?"
true    -> code(0)
false   -> code(1)
sigkill -> code(1)
sigterm -> code(1)
sigsegv -> code(1)
exit42  -> code(42)
EXIT=0
```

Expected: `signal(9)`, `signal(15)`, `signal(11)`. `exit255` → `code(255)` was
also correct, so only the `WIFSIGNALED` branch is lost. This makes a
crash-vs-exit-1 distinction impossible from Blood code, which is the whole point
of the `Signal` variant.

Likely place: the macOS `wait4` status decode path feeding `std.sys.wait_exit`
loses the low 7 bits (or the `WIFEXITED` test is treated as always-true), so the
raw status is mapped to `code(status & 0xff)` instead of checking
`status & 0x7f == 0`.

---

## 5. Spawn failure of a nonexistent binary surfaces as `IoError`, not as an `Output` (by design, but note the asymmetry)

```blood
try {
    let r = std.sys.Process.run_status(std.sys.command("/nonexistent/xyz"))?
    ...
} catch { std.sys.IoError { .. } => ... }
```

```
missing -> IoError            # std.sys.IoError { kind: NotFound, path: /nonexistent/xyz }
```

Uncaught, `blood run` prints and stops:

```
$ timeout 15 blood run
blood failure: { kind: NotFound, path: /nonexistent/xyz }
```

That is reasonable (`run_status` is declared `fails { std.sys.IoError }`), but it
means `std.sys.Output` — which has `status`, `stdout`, `stderr`, `timed_out`,
`elapsed_ms` — cannot represent a failed spawn, while the sibling
`std.sys.BytesOutput` *can* (`spawn: Option<std.sys.IoError>`,
`truncated: bool`). The two output types are not interchangeable, which is a
papercut for code that tries to unify them.

---

## 6. `run_status` + `std.sys.timeout` raises `IoError{TimedOut}` instead of returning `Output{timed_out:true}`

`std.sys.Output` carries a `timed_out` field and an `elapsed_ms` field, but with
a `std.sys.timeout(...)` budget that expires the call fails instead of returning,
so `timed_out` is unreachable through this API.

```blood
let c3 = std.sys.command("sleep")
std.sys.arg(mut c3, "5")
std.sys.timeout(mut c3, 300000000u64)   // 300 ms
let r3 = std.sys.Process.run_status(c3)?
```

```
$ timeout 15 blood run
blood failure: { kind: TimedOut, path: sleep }
```

No hang and no orphaned `sleep` observed, so the kill+reap itself works; only the
reporting shape is surprising (the `timed_out`/`elapsed_ms` fields are dead for
this entry point).

---

## 7. Empty-needle behaviour: no crash, but `split("")` / `replace("")` are silent no-ops

Rust `str::split("")`, `str::matches("")`, `str::replace("", x)` and Go's
`strings.Split(s, "")` all define the empty-separator case (Rust: leading+
trailing empty plus each char; Go: runes). Blood returns the input unsplit and
`count` = 0, and `replace` is a no-op — self-consistent, but different from both
reference languages, and undocumented in `blood guide std`.

```blood
namespace p
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError, std.NotFound } {
    std.sys.Stdio.write_out("split=[${std.text.show("abc".split(""))}]\n")?
    std.sys.Stdio.write_out("replace=[${"abc".replace("", "-")}]\n")?
    std.sys.Stdio.write_out("count=${std.text.count("abc", "")}\n")?
    std.sys.Stdio.write_out("contains=${"abc".contains("")} starts=${"abc".starts_with("")} ends=${"abc".ends_with("")}\n")?
    std.sys.Stdio.write_out("find=${std.text.show("abc".find("")?)} rfind=${std.text.show(std.text.rfind("abc", "")?)}\n")?
}
```

```
$ timeout 15 blood run ; echo "EXIT=$?"
split=[abc]
replace=[abc]
count=0
contains=true starts=true ends=true
find=0 rfind=3
EXIT=0
```

No hang, no panic, no infinite loop (all four of `replace`/`split`/`count`/
`find_from` terminate immediately). Only `find`/`rfind` match Rust
(`0` / `len`).

---

## What was probed and behaved correctly (no finding)

### `std.text`

```
empty.split("")            -> []                     (no panic)
"a".split("")              -> [a]
"aébéc".split("é")         -> [a, b, c]              (multibyte sep splits whole codepoints)
"a::b::".split("::")       -> [a, b, ]               (trailing empty kept, Rust-compatible)
"a\nb\n".lines()           -> [a, b]
"".lines()                 -> []
"a\r\nb".lines()           -> [a, b]                 (CRLF stripped)
"aaa".replace("aa","b")    -> "ba"                   (non-overlapping, Rust-compatible)
"ab".replace("ab","abab")  -> "abab"                 (no self-recursion)
"aXbXc".replace("X","é")   -> "aébéc"                (multibyte replacement ok)
"héllo".strip_prefix("hé") -> "llo"                  (multibyte prefix, whole codepoint)
"hé".strip_prefix("hé")    -> ""                     (whole-string prefix)
"héllo".strip_suffix("lo") -> "hél"
"héllo".strip_prefix("h")  -> "éllo"                 (never slices mid-codepoint)
find_from("a", 10) on "abc"-> NotFound (no trap, no wraparound)
count("aaaa","aa")         -> 2                      (non-overlapping)
text.repeat("ab", 0)       -> "" len=0               (no overflow/alloc)
text.trim_matches("xyxhixy","xy") -> "hi"
```

`str[i..j]` at a non-boundary **traps cleanly** (exit 101, good diagnostic, no
UB):

```blood
let s = "héllo"
let t: view str = s[0u64..2u64]      // 0..2 splits é
```

```
$ timeout 15 blood run ; echo "EXIT=$?"
blood trap: utf8_boundary in p:p.main at main.blood:5
hint: slice at a character boundary (`s.get_view`, `s.is_char_boundary`, ...)
backtrace:
  #0 p_p.main (0x100fd566c)
  ...
EXIT=101
```

### `std.sys.Process` — no pipe deadlock at any size tested

`run_status` drains stdout and stderr concurrently. Confirmed:

| case | result |
|---|---|
| `dd bs=1024 count=512` → stdout (512 KiB) | `len=524288`, `code(0)`, 208 ms |
| 200 KB stdout **and** 200 KB stderr in one child | `out=200000 err=200000`, 84 ms |
| 8 MiB single stream to stdout | `len=8388608`, 933 ms |
| 8 MiB single stream to stderr | `len=8388608`, 1270 ms |
| `cat` with inherited stdin | `code(0)`, no hang |

```blood
let c = std.sys.command("sh")
std.sys.arg(mut c, "-c")
std.sys.arg(mut c, "dd if=/dev/zero bs=1048576 count=8 2>/dev/null | tr '\\0' 'O'")
let r = std.sys.Process.run_status(c)?
// 8MiB-stdout out=8388608 timed=false ms=933
```

`true` → `code(0)`, `false` → `code(1)`, `exit 42` → `code(42)`,
`exit 255` → `code(255)` — all correct. Only the signal path (§4) is wrong.

### Collections — every edge case correct

```
VecDeque (empty):  len=0 pop_front=None pop_back=None front=None back=None get(0)=None
VecDeque: push_front/push_back then get(0)/get(2)/get(3)  -> 0 / 2 / None
VecDeque: pop_front then pop_back                        -> 0 then 2, len=1
VecDeque: clear() -> len=0 (cap kept 8), pop_front=None
VecDeque: clear() then reuse -> push_back(7) -> len=1 front=7
VecDeque: 50x push_back, 30x pop_front, 40x push_back    -> len=60, [0]=30, [59]=139,
                                                            mismatched indices = []   (wrap-around order exact)
VecDeque: push_front(5) then push_front(4)               -> get(0)=4, get(1)=5
Vec.pop() on last element                                -> 1; on now-empty Vec -> NotFound (no trap/UB)
Vec.swap_remove(0) on the only element                   -> 9, len=0
Vec.insert(mut x, 0, 42) on [1,2,3]                      -> [42, 1, 2, 3] len=4
Vec.truncate(v, 100) on len-1 Vec                        -> len=1, [1]   (no grow, no trap)
Set.insert dup                                          -> true then false
Set.remove missing                                      -> false
Set.clear + reuse                                       -> len=1, contains(2)=true, contains(1)=false
OrderedMap.remove("b") from a,b,c                       -> Some(2), keys=[a, c], at_index(1)=(c, 3)
OrderedMap re-insert removed key "b"                    -> keys=[a, c, b]  (appended, order kept on remove)
OrderedMap.insert existing key "a"                      -> keys=[a, b]     (order preserved, value update to 9)
```

Empty-collection pops return `Option.None` rather than trapping — consistently
with `std.VecDeque.pop_*` returning `Option<T>`, and `std.Vec.pop` failing
`std.NotFound` rather than trapping. No `bounds_check`/`use_after_free`/
`double_free` traps were reachable from any of the above.

---

## Summary (ranked)

| # | Severity | Finding |
|---|---|---|
| 4 | **wrong result** | Any signal death (`SIGKILL`/`SIGTERM`/`SIGSEGV`) reports `code(1)`; `std.sys.Exit.Signal` is never produced on macOS. |
| 2 | **wrong result (lossy)** | `std.text.lower("İ")` → `"i"`, dropping U+0307. Not the Unicode mapping and not "unchanged". |
| 1 | **wrong result** | `std.text.upper("ß")` → `"ß"` (no-op) ⇒ `upper("straße")` = `"STRAßE"`. |
| 3 | **inconsistent** | `trim` strips U+000C but not U+000B — the ASCII whitespace set is missing vertical tab. |
| 3b | papercut | `trim` never strips NBSP / U+200B / U+3000 / U+FEFF (diverges from Rust & Go). |
| 6 | inconsistent API | `run_status` + `std.sys.timeout` raises `IoError{TimedOut}`; `Output.timed_out`/`elapsed_ms` unreachable. |
| 5 | inconsistent API | spawn failure raises `IoError` although `BytesOutput` models it as `spawn: Option<IoError>`; `Output` cannot. |
| 7 | undocumented | empty-needle `split`/`replace`/`count` are silent no-ops (differ from Rust and Go), self-consistent, no hang. |

No crash, hang, deadlock, OOM, trap-on-safe-input, or dev/release disagreement
was found in this pass other than the five items above.
