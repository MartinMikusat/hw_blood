# W8 — Blood v0.0.19: Documentation & Website Example Audit

Toolchain: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)` at `/Users/martin/.local/bin/blood`.
Method: every fenced/nominable snippet extracted from `blood guide <topic>`, dropped into a fresh
`mktemp -d` package (`package.blood` = `Package { name: "app" }`, code in `src/app.blood`), then
`timeout 20 blood check .` and `timeout 20 blood test --show-output`. Fragments that are not
standalone files (bare statements, bare declarations) were wrapped in the minimum enclosing item
the guide's own prose implies (a `fn` body, or a `test` root for `provide`-at-root snippets); each
wrapper is recorded below so the failure can be attributed correctly.

## Tally

| Guide | Runnable snippets | Pass | Fail |
|---|---|---|---|
| overview | 2 | 2 | 0 |
| language | 2 | 2 | 0 |
| ownership | 0 (prose only, no code blocks) | – | – |
| effects | 3 | 3 | 0 |
| testing | 2 | 0 | **2** |
| concurrency | 0 (prose only, no code blocks) | – | – |
| ffi | 1 (the `Quad` struct) | 0 | **1** |
| **Total** | **10** | **7** | **3** |

Bottom line: the core guides (overview, language, effects) are clean — every snippet compiles and
runs. **All 3 failures are in `blood guide testing` and `blood guide ffi`, and they are genuine
documentation defects, not wrapper artifacts**: the testing guide's examples reference symbols that
do not exist in this vintage (`greet`, `round_trip`, `verify`, `zigzag_encode`, `zigzag_decode`),
and the ffi guide's `@derive(abi.C, …)` names an unbound attribute target.

---

## PASSING snippets

### 1. overview — full package example (PASS)
`blood guide overview` lines 2–27, verbatim: `package.blood` + `src/app.blood`
(`Point`/`Shape`/`area`/`checked`/`test "shapes"`).

```
$ blood check .
ok: check                                        exit=0
$ blood test --show-output
app.shapes (depth 0, Direct) native
  pass cases=1
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0   exit=0
```

### 2. overview — CLI idiom one-liner (PASS)
`blood guide overview` line 42 (`provide { std.sys.Host } { let a = std.os.args() … }`), placed at a
root as the guide instructs ("provide … at root"), inside `test "cli idiom"`.

```
$ blood check .     ok: check                exit=0
$ blood test        app.cli idiom … pass cases=1, executed=1 passed=1   exit=0
```
Note (not a defect, a sharp edge): the same body inside a plain `fn` is rejected by design —
`[check] rejected service_wiring: std.sys.Host is the whole machine, and only a program root grants
it`, and when written as `fn f() -> str { … std.os.args() … }` you additionally get
`this call needs std.sys.Env, which the enclosing definition does not hold`. Correct behaviour; the
guide's "at root" wording is doing real work. Also confirmed `needs { … }` must precede
`fails { … }` — `-> str fails { … } needs { … }` is a hard `syntax_error: expected braced item body`.

### 3. language — type/declaration block (PASS)
`blood guide language` lines 8–11, verbatim as `src/app.blood` with `namespace shop.cart;`
(`struct Line { sku: str, qty: u64 = 1 }`, `@derive(Copy, Eq) pub enum Status`, `pub fn Line.total(l: Line) -> u64`).

```
$ blood check .     ok: check    exit=0
$ blood test        refused : no matching tests … picked=0   exit=2
```
(`exit=2` is only "no tests in a declarations-only file", per the guide's own "No matching test exits 2"; not a defect.) The `pub fn Line.total(l: Line)` explicit-receiver form and the `qty: u64 = 1` field default both check clean.

### 4. language — control-flow block (PASS)
`blood guide language` lines 27–34 (`for i in 0..n`, `for x in xs`, `for x in mut xs`,
`for x in move xs`, `loop (i: u64 = 0, acc: u64 = 0) { … continue(i + 1, acc + i) }`) wrapped in a fn
with a **local** `let xs: Vec<u64>`.

```
$ blood check .     ok: check    exit=0
$ blood test        app.loops … pass cases=1   exit=0
```
Caveat for docs accuracy: naming `xs` as a read-borrow **parameter** (`fn sum(xs: Vec<u64>)`) makes
`for x in mut xs` a hard error — `[check] rejected cannot_mutate_immutable_borrow: this parameter is
a read borrow, so it cannot be written through …`. That matches ownership law #1 (the very thing the
guide says elsewhere), but the snippet is presented without a context line, so it reads as if
`for x in mut xs` works on any `xs`. Same for `loop`-as-tail-expression: the `loop` must be in tail
position of the fn, which the snippet does not show.

### 5. effects — clock test (PASS)
`blood guide effects` lines 16–18, verbatim.
```
$ blood check .  ok: check   exit=0
$ blood test     app.clock … pass cases=1  exit=0
```

### 6. effects — `fails { TooBig }` + `?`/`??`/`try…catch` (PASS)
`blood guide effects` lines 28–37 verbatim, plus a one-line `test` calling `use(5u64)`.
```
$ blood check .  ok: check   exit=0
$ blood test     app.toobig … pass cases=1  exit=0
```
Both `try { checked(x)? } catch { TooBig { .. } => 100 }` and `(checked(x) ?? 100)` work as written.

### 7. effects — `write_line` with `needs { Fs } fails { IoError }` (PASS)
`blood guide effects` lines 49–53 verbatim, driven from `test "wl" { provide { std.sys.MemFs } { write_line("x.txt", "hi")? } }`.
```
$ blood check .  ok: check   exit=0
$ blood test     app.wl … pass cases=1  exit=0
```
Sharp edge (not a defect): under `provide { std.sys.MemFs }` an **absolute** path
(`write_line("/tmp/x.txt", …)`) fails at runtime with
`blood failure: test app.wl returned error std.sys.IoError (tag 1)`, and `defer … close_quiet(move fd)` correctly pairs with the `?` early return.

---

## FAILING snippets

### F-1. `blood guide testing` — "Tests and assertions" block (FAIL)
Snippet (`blood guide testing` lines 6–7), verbatim, `src/app.blood`:

```blood
test "greets" { assert greet("blood") == "hello, blood" }
test "rt" (seed: u64) { provide { std.sys.MemFs } { assert round_trip()? == "hi" } }
```

Command: `timeout 20 blood check .` → **exit 1** (and `blood test` → exit 2, `refused`)

```
[load] rejected unbound_name: greet (src/app.blood) at src/app.blood:2:24
 --> src/app.blood:2:24
  |
2 | test "greets" { assert greet("blood") == "hello, blood" }
[load] rejected unbound_name: round_trip (src/app.blood) at src/app.blood:3:60
 --> src/app.blood:3:60
  |
3 | test "rt" (seed: u64) { provide { std.sys.MemFs } { assert round_trip()? == "hi" } }
error: 1 definition(s) refused   (check_exit=1)
```
With two trivial stubs (`fn greet(name: str) -> str`, `fn round_trip() -> str fails { std.Malformed }`)
the same block is green: `ok listed=0 picked=2 executed=2 passed=2 failed=0` — so the syntax shown
(`test "name" (seed: u64)`, `provide` + `?` inside a test, 8 seeded cases 0..7) is **correct**; only
the undefined callee names make the block non-copy-pasteable. Doc fix: mark the block as
"assumes `greet`/`round_trip` exist" or inline their definitions.

### F-2. `blood guide testing` — `pkg/verify` property block (FAIL, 2 independent defects)
Snippet (`blood guide testing` lines 47–52), verbatim:

```blood
test "zigzag" {
    verify.property(seed: 494, trials: 200) { mut t =>
        let bits = t.draw<u64>()
        zigzag_decode(zigzag_encode(bits)) == bits
    }
}
```

Command: `timeout 20 blood check .` → **exit 1** (`blood test` → exit 2)

```
[load] rejected unbound_name: verify (src/app.blood) at src/app.blood:3:5
 --> src/app.blood:3:5
  |
3 |     verify.property(seed: 494, trials: 200) { mut t =>
error: 1 definition(s) refused
```

Two separate defects:
1. **`verify` is not reachable.** With an empty package that checks clean, `blood map --sig 'verify.*'`,
   `--sig '*.property'` → `skipped=0` (no hits). The guide's own heading says `## pkg/verify`, i.e. it
   needs `blood pkg add verify` plus a `needs { verify }`-style import, but the snippet shows neither
   the dependency nor the import.
2. **`zigzag_encode` / `zigzag_decode` do not exist.** `blood map --sig '*zigzag_encode*'` → `skipped=0`;
   `blood map --sig '*.zigzag*'` finds exactly one symbol:
   `std/bind/scalars.blood:  pub fn zigzag(x: i64) -> u64`. There is no decode half and no
   `u64 -> i64` inverse, so the property (round-trip on `u64`) cannot be written with stdlib names as
   printed. `t.draw<u64>()` and the `{ mut t => … }` closure form are fine (`std.Tape.draw<T>` exists).

### F-3. `blood guide ffi` — `@derive(abi.C, Copy)` `Quad` struct (FAIL — one token; rest is good)
Snippet (`blood guide ffi` lines 28–32), verbatim:

```blood
@repr(C) @derive(abi.C, Copy)
pub struct Quad {
    rect: simd<f32, 4>
    color: u32
}
```

Command: `timeout 20 blood check .` → **exit 1**

```
[load] rejected unbound_name: abi.C is not bound; did you mean std.f32.E or std.f64.E? (src/app.blood) at src/app.blood:2:18
 --> src/app.blood:2:18
  |
2 | @repr(C) @derive(abi.C, Copy)
error: 1 definition(s) refused
```
This confirms the known `@derive(abi.C)` breakage, and localizes it precisely: it is **only** the
`abi.C` derive argument. The identical struct with `@repr(C) @derive(Copy)` and the `simd<f32, 4>`
field is `ok: check` (exit 0). Doc fix: drop `abi.C` from the derive list (or bind whatever the
intended spellings are — there is no `abi` namespace bound by default). The remaining `ffi` blocks
(lines 42–44, 54–55, 61–62) are `sh` command lines, not Blood code, so they are outside
`blood check`/`blood test` scope and were not executed.

---

## Guides with no runnable code

- **`blood guide ownership`** (55 lines, 0 code fences): entirely rules/prose/tables. Nothing to
  compile. Spot-checked its claims against snippets 4/7 above (read-borrow `mut` refusal, `defer`
  pairing, `.len()`), all consistent with observed compiler behaviour.
- **`blood guide concurrency`** (32 lines, 0 code fences): prose only — `scope`/`fork`/`all`/`race`,
  `par_map`, `Atomic`/`Mutex`/`Shared`, `Channel`. No snippet to run, so nothing was verified here;
  this guide is the weakest one for copy-paste verification, since every API is named only in prose
  (e.g. `let (a, b) = all { load(x)?, y + 3u64 }` is a syntactic claim with no test).

## Suggested doc fixes (smallest set)

1. `guide testing` L6–7: add the `greet`/`round_trip` definitions, or label the block illustrative.
2. `guide testing` L47–52: show `pkg add verify` + import, and replace `zigzag_encode`/`zigzag_decode`
   with the real `std` symbol (`zigzag(x: i64) -> u64`) plus a hand-written inverse.
3. `guide ffi` L28: remove `abi.C` from `@derive(...)`.
4. `guide language` L26–35: add the context line (owned local vs read-borrow param) and show `loop`
   in tail position.
