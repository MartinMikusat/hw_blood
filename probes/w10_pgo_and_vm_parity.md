# W10 — PGO round-trip (macOS arm64) and `--engine vm` vs `--dev` vs `--release` numeric parity

- Tool: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)` (`timeout 20 blood -V`, exit 0)
- Host stated in task: macOS arm64. All probes ran in `mktemp -d` dirs, every command wrapped in `timeout 20`. No files outside this report were touched by the probe (throwaway packages lived under the mktemp dir).
- Verdict up front: **(1) PGO round-trip works end-to-end** (generate → run → merge → use → run), with one coverage warning on the `use` build and no errors. **(2) No value divergence found** across VM / native-dev / native-release for the 7 cases: the 6 non-trapping cases agree exactly, and `i64::MIN % -1` traps identically (`integer_overflow`) in all three — only the reporting surface differs (native binary trap exit 101 vs VM test failure exit 1).

## 1. Full PGO round-trip — SUCCEEDS (with warning on `use`)

### Repro program (`main.blood` in a fresh `blood new` package)

```blood
namespace app

pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    let acc: i64 = 0
    for i in 0..1000 {
        if i % 3 == 0 {
            acc = acc + i.to_i64()
        } else {
            acc = acc - 1
        }
    }
    std.sys.Stdio.write_out("$acc\n")?
}
```

Sanity: plain `timeout 20 blood run` → `166167`, exit 0.

### Commands and exact output

Toolchain check first:

```
$ timeout 20 which llvm-profdata
EXIT:1
$ timeout 20 xcrun -f llvm-profdata
/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/llvm-profdata
EXIT:0
```

So `llvm-profdata` is **not on PATH**; `xcrun llvm-profdata` is the route (Apple LLVM 21.0.0).

Generate build:

```
$ timeout 20 blood build --opt 3 --pgo generate=$PWD/pgo_gen -o $PWD/app_pgo_gen
ok: built app.main -> /private/var/folders/.../app/app_pgo_gen
BUILD_EXIT:0
```

Run the instrumented binary — prints the correct result and drops a `.profraw` in the generate dir:

```
$ timeout 20 ./app_pgo_gen
166167
RUN_EXIT:0
$ ls pgo_gen
default_3691520340112999187_0.profraw   (45056 bytes)
```

Merge:

```
$ timeout 20 xcrun llvm-profdata merge -o $PWD/app.profdata $PWD/pgo_gen/*.profraw
MERGE_EXIT:0
$ ls -lh app.profdata
-rw-r--r--  42K app.profdata
```

Use build — **succeeds, but prints a coverage warning** (the only blemish in the round-trip):

```
$ timeout 20 blood build --opt 3 --pgo use=$PWD/app.profdata -o $PWD/app_pgo_use
warning: pgo: 0 stale fn(s) [llvm discard bound: up to 0 count], 356 live fn(s) unprofiled across 21/32 unit(s) (coverage: provenance unknown)
  re-collect with --pgo=generate, merge with llvm-profdata, and pass --pgo=use
ok: built app.main -> /private/var/folders/.../app/app_pgo_use
BUILD2_EXIT:0
```

Run the PGO-optimized binary:

```
$ timeout 20 ./app_pgo_use
166167
RUN2_EXIT:0
```

Conclusion: clean round-trip, identical output (`166167`), zero stale functions — i.e. the profile matched the rebuilt binary. The warning is Blood-side bookkeeping (356 live fns unprofiled across 21/32 units, "provenance unknown"), not an LLVM profile-mismatch error. Note the filename embeds a hash, so a second run produces a second `.profraw` needing a glob merge (as done above).

Not tested: bare `--pgo generate` (default dir), `--pgo use=` with a stale/mismatched profdata, `--lto` combined with PGO, repeated-run merging.

## 2. Numeric edge cases: `--engine vm` vs `--dev` vs `--release` — NO DIVERGENCE

### Method (important footing)

- `--engine` exists **only on `blood test`**. `timeout 20 blood run --engine vm …` → `unknown flag '--engine'` + run usage. So the comparison is: `blood test --engine vm` vs native `blood run --dev` / `blood run --release` (same expressions via a printing program), cross-checked with pure-assert tests.
- VM lane refuses host effects: tests containing `dbg(…)` were refused with `refused app.<test>: host effects require native execution` (exit 2), and `--show-output` with `--engine vm` → `refused request: --engine vm cannot capture output; host effects require native execution` (exit 2). The VM runs below therefore use pure `assert`s encoding IEEE-754 / truncated-division expectations.

### Native printing program (dev and release identical)

```blood
namespace app

pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    let a: f64 = 0.0
    let b: f64 = -0.0
    std.sys.Stdio.write_out("0.0==-0.0: ${a == b}\n")?
    let nan: f64 = 0.0 / 0.0
    std.sys.Stdio.write_out("nan==nan: ${nan == nan}\n")?
    std.sys.Stdio.write_out("nan<1.0: ${nan < 1.0f64}\n")?
    std.sys.Stdio.write_out("1.0/0.0: ${1.0f64 / 0.0f64}\n")?
    std.sys.Stdio.write_out("-7%3: ${(-7i64) % 3i64}\n")?
    std.sys.Stdio.write_out("-7/3: ${(-7i64) / 3i64}\n")?
}
```

```
$ timeout 20 blood run --dev
0.0==-0.0: true
nan==nan: false
nan<1.0: false
1.0/0.0: inf
-7%3: -1
-7/3: -2
EXIT:0

$ timeout 20 blood run --release
0.0==-0.0: true
nan==nan: false
nan<1.0: false
1.0/0.0: inf
-7%3: -1
-7/3: -2
EXIT:0
```

(Float literals inside interpolation need suffixes: bare `1.0 / 0.0` is rejected `untyped_literal … suffix it (0.0f64)`; typed bindings `let x: f64 = 0.0` are fine.)

### VM lane (`blood test --engine vm`, pure asserts, one test per case)

```
$ timeout 20 blood test --engine vm -k zero_eq_negzero
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
EXIT:0
$ timeout 20 blood test --engine vm -k nan_eq_nan
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
EXIT:0
$ timeout 20 blood test --engine vm -k nan_lt_1
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
EXIT:0
$ timeout 20 blood test --engine vm -k one_div_zero
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
EXIT:0
$ timeout 20 blood test --engine vm -k neg7_mod_3
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
EXIT:0
$ timeout 20 blood test --engine vm -k neg7_div_3
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
EXIT:0
```

Asserts encoded: `0.0 == -0.0` is true; `(0.0/0.0) == itself` is false; `NaN < 1.0` is false; `1.0f64/0.0f64 > 1.0e308` (i.e. `inf`, no trap); `(-7i64) % 3i64 == -1`; `(-7i64) / 3i64 == -2` (truncation toward zero, remainder takes dividend's sign — same in all lanes).

### `i64::MIN % -1` — traps identically everywhere

Repro (MIN built as `-9223372036854775807i64 - 1i64`):

```blood
let m: i64 = -9223372036854775807i64 - 1i64
std.sys.Stdio.write_out("min: $m\n")?
let r: i64 = m % (-1i64)
std.sys.Stdio.write_out("min%-1: $r\n")?
```

Native dev:

```
$ timeout 20 blood run --dev
min: -9223372036854775808
blood trap: integer_overflow in app:app.main at main.blood:6
backtrace:
  #0 app_app.main (0x100bd16ec)
  #1 main (0x100bd1ea4)
  #2 0x183fc4d78
EXIT:101
```

Native release: identical except symbol-less frames (`#0 0x100bc8afc`), also exit 101.

VM test lane:

```
$ timeout 20 blood test --engine vm -k min_mod_neg1
query-v2 test scope=workspace
app.min_mod_neg1 (depth 0, Direct) vm
  fail cases=1: integer_overflow
  rerun: blood test app.min_mod_neg1 --engine vm
  stack:
  app:app.min_mod_neg1
    local0 = -9223372036854775808
  entry.report
    idx = 0
listed=0 picked=1 executed=1 passed=0 failed=1 skipped=0 refused=0
EXIT:1
```

So semantics agree (trap `integer_overflow`, never returns 0, never SIGFPE-crashes silently); only the surface differs — native binary aborts with a trap backtrace and exit 101, VM reports a test failure with exit 1.

### Summary table

| Case | `--dev` (native run) | `--release` (native run) | `--engine vm` (test) |
|---|---|---|---|
| `0.0 == -0.0` | `true` | `true` | `true` (assert passed) |
| `NaN == NaN` | `false` | `false` | `false` (assert passed) |
| `NaN < 1.0` | `false` | `false` | `false` (assert passed) |
| `1.0 / 0.0` | `inf`, exit 0 | `inf`, exit 0 | `> 1e308`, no trap |
| `(-7i64) % 3i64` | `-1` | `-1` | `-1` |
| `(-7i64) / 3i64` | `-2` | `-2` | `-2` |
| `i64::MIN % -1` | trap `integer_overflow`, exit 101 | trap `integer_overflow`, exit 101 | trap `integer_overflow`, test fail exit 1 |

## What remained untested (timebox hit)

- Per-case `blood test --dev -k …` / `--release -k …` native test-lane runs: the loop was started (`== --dev zero_eq_negzero ==`) and cancelled by the timebox before producing output. Native parity above rests on `blood run --dev/--release` printing programs instead — same expressions, different harness.
- `i64::MIN / -1` (division twin of the modulo case), `x % 0` and `x / 0` for integers, `-1.0f64 / 0.0`, `0.0f64 / 0.0` printing as `nan` vs `-nan`, f32 variants.
- VM values printed directly (impossible: `dbg`/host effects refused on VM lane — values verified via asserts only).
- PGO with `--lto`, mismatched/stale profdata handling, and whether the "356 live fn(s) unprofiled" warning also appears on a fully-inlined trivial program.
