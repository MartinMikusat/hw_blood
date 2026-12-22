# w4 — std misc modules + bundled packages (Blood 0.0.19, macOS arm64)

`blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)` on PATH at `/Users/martin/.local/bin/blood`.
All probes ran in `mktemp -d` projects wrapped in `timeout 20`.

## Scope notes (what exists at all)

- `blood guide std` lists **no** `std.regex`, **no** `std.sort` (sorting lives in `std.slice`/`Vec.sort`),
  and `std.time` is only in `blood map` (not in the abbreviated `guide std` text).
  `blood map 'std.regex*'` → 0 matches (verified).
- `std.path` exposes `join / parent / normalize / relative` (`guide std`) plus a much larger
  `extension_in / file_name_in / *win*` surface in `blood map --docs std/path.blood`.

---

## 1. `std.time.seconds()` / `std.time.millis()` trap on overflow while `std.time.nanos()` saturates (inconsistent, undocumented)

`blood map 'std.time*' --docs` documents only the saturating behaviour on `nanos`:

```
pub fn std.time.nanos(ns: u64) -> std.time.Duration  // A `Duration` of `ns` nanoseconds, saturated at `std.i64.MAX` (about 292 years) so a `u64` count never wraps negative.
pub fn std.time.seconds(n: i64) -> std.time.Duration  // A `Duration` of `n` whole seconds (`n * 1_000_000_000` nanoseconds).
pub fn std.time.millis(n: i64) -> std.time.Duration  // A `Duration` of `n` milliseconds (`n * 1_000_000` nanoseconds).
```

So `nanos(u64::MAX)` is safe, but the two sibling constructors take an `i64` and multiply with no
check: they **trap `integer_overflow`** and kill the process.

Repro (`main.blood` in a `blood new` package):

```blood
namespace app

pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    let d = std.time.seconds(9223372036854775807i64)   // i64::MAX seconds
    std.sys.Stdio.write_out("${d.ns}\n")?
}
```

```
$ cd <tmp>/app && timeout 20 blood run; echo "EXITCODE=$?"
blood trap: integer_overflow in std.time.seconds at std/time.blood:4
backtrace:
  #0 std.time.seconds (0x10289a434)
  #1 app_app.main (0x102899630)
  #2 main (0x10289a8c4)
  #3 0x183fc4d78
EXITCODE=101
```

Same with `millis`:

```
$ timeout 20 blood run
blood trap: integer_overflow in std.time.millis at std/time.blood:4
backtrace:
  #0 std.time.millis (0x104ebe034)
  #1 app_app.t2.probe_43a65af6417862fb749a80fe2780b8880e6e75b80f77092 (0x104ebd680)
  ...
EXITCODE=101
```

Correct/checked cases in the same module (no bug, recorded as ground truth):

```
nanos(u64max).ns=9223372036854775807          // saturates as documented
between(Timestamp{ns:i64::MIN+1}, Timestamp{ns:i64::MAX}).ns=9223372036854775807
between(Timestamp{ns:i64::MAX}, Timestamp{ns:i64::MIN+1}).ns=-9223372036854775808
```

**Severity:** a duration computed from caller-supplied `i64` seconds/millis (config, JSON, CLI)
silently aborts the process instead of returning a `Duration` (or an `Overflow` failure as
`std.time.add` does). At minimum `seconds`/`millis` should saturate like `nanos`, or their docs
should say they trap. Related doc asymmetry: `std.time.add` *does* return `fails { std.Overflow }`.

---

## 2. `blood pkg add <pkg> --offline` fails for almost every bundled package (missing store objects), with ~68 lines of raw `git` errors

`verify` is the only package that installs. Everything else I tried fails identically:

```
$ cd $(mktemp -d) && blood new slot && cd slot
$ for p in csv semver color fuzzy diff uint regex; do timeout 15 blood pkg add $p --offline; echo "== $p exit=$?"; done
```

| package | exit | last line |
|---|---|---|
| `csv`    | 1 | `error: unable to read sha1 file of stream_tests.blood (0ee531a1dfb478e9041f11543746ccdada0…` |
| `semver` | 1 | `error: unable to read sha1 file of version.blood (20ecaa8787e459453a8241389dae889279481f37…` |
| `color`  | 1 | `error: unable to read sha1 file of primaries.blood (4923267ed121006a1d8fd047c755cf25836f2b…` |
| `fuzzy`  | 1 | `error: unable to read sha1 file of fuzzy_tests.blood (f8a05e75996abd8506f06e8f244ffb787d0b…` |
| `diff`   | 1 | `error: unable to read sha1 file of test/abi.c (73c07c0b77e1be16f21d8f7b72a22da961f98d42)` |
| `uint`   | 1 | `error: unable to read sha1 file of uint_tests.blood (cc2449ca719e444cdd3450f3a5812e7ab73a0…` |
| `regex`  | 1 | `error: unable to read sha1 file of v018_regex_fix_tests.blood (dceeef292e9beb006608035ed7e8eb0cf7423cc4)` |

Full `regex` run (68 lines, abridged at the edges):

```
$ blood pkg add regex --offline; echo "EXITCODE=$?"
pkg: /usr/bin/git: error: unable to read sha1 file of README.md (a60272c3007f54ab3f64160c73c3dcd51327b15d)
error: unable to read sha1 file of aho.blood (6417ec4b6bcdc057d0a7e92bc60d9a399b81dfdf)
error: unable to read sha1 file of compile_options_tests.blood (0fcd7567de9eb9ff4a45fde002ba77c8bb8ace2a)
error: unable to read sha1 file of engine/literal.blood (679d4c72b1672be5d77015327100d204fee3a00d)
...
error: unable to read sha1 file of v018_regex_fix_tests.blood (dceeef292e9beb006608035ed7e8eb0cf7423cc4)
EXITCODE=1
  (68 lines total, all "unable to read sha1 file ...", no summary line, no "try X" hint)
```

Observations:

1. **The bundled/offline package store is incomplete**: `blood pkg add --offline` needs git objects
   that are not present, so only `verify` (blob `2d107f137191`) resolves. `blood pkg add verify --offline`
   succeeds (`pkg: added verify` / `+ verify 0.1.0 (2d107f137191)`, exit 0) in the same directory,
   proving the command itself works.
2. **The error is a raw `git` dump**, one line per missing object, prefixed `pkg: /usr/bin/git: error: …`,
   with no "package X could not be installed because the offline store is missing objects" summary and
   no non-zero-line failure count. Exit code `1`.
3. `--offline` still execs `/usr/bin/git` (so "offline" isn't git-free), and a
   `.blood/pkg-mutation.lock` file is left behind in the project (it is also left behind after a
   *successful* add, so it is cosmetic rather than a stale-lock deadlock — a following
   `blood pkg add verify --offline` still succeeds, exit 0, no hang).
4. **Consequence for verification work:** `std.regex` does not exist, and the `regex` package cannot be
   installed in this environment, so empty-pattern / invalid-pattern / catastrophic-backtracking
   behaviour is **untestable offline** in 0.0.19. Same for `http`, `sql`, `csv`, etc.

---

## 3. `verify` `Model<S,A>` exploration: correct results (2-state and 3-action models)

Working model (this compiles and is the ground truth): 4 states / 8 edges, invariant at `s == 3`,
deadlock flag on.

```blood
namespace vapp

pub enum Act { Inc, Dec, Reset }
pub struct M {}

impl verify.Model<u64, Act> for M {
    fn init(_m: M, mut out: Vec<u64>) { out.push(0u64) }
    fn actions(_m: M, s: u64, mut out: Vec<Act>) {
        if s < 3u64 {
            out.push(Act.Inc)
            out.push(Act.Reset)
            if s > 0u64 { out.push(Act.Dec) }
        }
    }
    fn step(_m: M, s: u64, a: Act) -> Option<u64> {
        match a {
            Act.Inc => .Some(s + 1u64),
            Act.Dec => if s > 0u64 { .Some(s - 1u64) } else { .None },
            Act.Reset => .Some(0u64),
        }
    }
    fn check(_m: M, s: u64, mut broken: Vec<verify.FailureId>) {
        if s == 3u64 {
            broken.push(verify.FailureId.invariant("step", verify.FailureKind.Custom("s-is-3")))
        }
    }
}

pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    let sp = verify.spec<M, u64, Act>(M {})
    let found = sp.try_explore(verify.ExploreOptions { name: "toggle", deadlock: true })
    std.sys.Stdio.write_out("states=${found.space.states_len()} edges=${found.space.generated_edges()} exhausted=${found.space.is_exhausted()}\n")?
    match found.verdict {
        verify.Proof.Violated { detail, .. } => { std.sys.Stdio.write_out("VIOLATED ${detail}\n")? }
        verify.Proof.Proved { .. } => { std.sys.Stdio.write_out("proved\n")? }
        verify.Proof.Bounded { states, edges, depth, .. } => { std.sys.Stdio.write_out("bounded ${states} ${edges} ${depth}\n")? }
        verify.Proof.Sampled { .. } => { std.sys.Stdio.write_out("sampled\n")? }
        verify.Proof.Unknown { detail, .. } => { std.sys.Stdio.write_out("unknown ${detail}\n")? }
    }
}
```

```
$ cd <tmp>/vapp && timeout 20 blood run; echo "EXITCODE=$?"
states=4 edges=8 exhausted=false
VIOLATED toggle breaks step custom:s-is-3 after 3 steps
EXITCODE=0
```

Deadlock path (2 states, one legal action from `false` only):

```
deadlock-walk states=2 exhausted=false
VIOLATED dl state deadlock :: dl has no legal action after 1 steps
```

Both verdicts, the state/edge counts, and the shortest witness depth are right. Only nit:
`after 1 steps` should be `1 step`.

---

## 4. `verify.Model` impl with a non-`mut` out-param gives a location-less `type_mismatch` (needed bisection to debug)

The trait is declared as:

```blood
fn init(m: Self, mut out: Vec<S>);
fn actions(m: Self, s: S, mut out: Vec<A>);
fn check(_m: Self, _s: S, mut _broken: Vec<FailureId>) {}
```

Writing the impl without `mut` on `out` / `broken` (the natural thing, since `let` bindings and dot
receivers do not need `mut`) fails with a diagnostic that names no line, no parameter, and no
line-col span — just the impl's first line:

```blood
    fn init(_m: M, out: Vec<u64>) { out.push(0u64) }                 // <-- no `mut`
    fn actions(_m: M, s: u64, out: Vec<Act>) { out.push(Act.Inc) }   // <-- no `mut`
```

```
$ timeout 20 blood run; echo "EXITCODE=$?"
[check] rejected type_mismatch: two types in one place disagree: annotate the binding (`let n: u64 = 0`), or convert at the edge (`.to_u64()`, `.to_owned()`) (vapp.verify_Model_u64_Act_for_M) (in main.blood:7:1)
error: 1 definition(s) refused
EXITCODE=1
```

`main.blood:7:1` is just the `impl` line; there is no `-->` snippet and the hint talks about
annotating a `let`, which is unrelated. I found the cause only by bisecting the impl body (adding
`mut` to `out`, then to `broken`, one at a time). An "impl parameter `out` must be `mut` to match
trait `Model.init`" style diagnostic would fix it. Note the same class of mistake is caught well
elsewhere (`unreachable_catch_arm`, `dot_call`, `invalid_operator` all print `-->` snippets), so this
is a gap in one specific check.

## 5. `verify.FailureId` cannot be built with a struct literal — correct (private field), but the error text points at the wrong rule

`Model.check` needs `FailureId` values, and the docs describe the `Custom` kind for user invariants.
The obvious literal is refused:

```blood
broken.push(verify.FailureId { suite: .None, op: "s".clone(), kind: verify.FailureKind.Custom("s-is-3"), num: 0i64, depth: 0u64 })
```

```
[check] rejected privacy_violation: priv struct literal (vapp.verify_Model_u64_Act_for_M) at main.blood:27:25 (expr 26)
error: 1 definition(s) refused
EXITCODE=1
```

This is *correct* behaviour (the public path is `verify.FailureId.invariant(op, kind)` /
`verify.FailureId.in_suite(suite, op, kind)`, both verified working: `verify.FailureId.text(f())` →
`s custom:x`), but nothing in `blood guide packages`/`blood map verify.Model` mentions the
constructors next to `Model.check`, and the diagnostic suggests no alternative. Low severity,
documentation gap.

## 6. `verify.ProofStats` has no `std.Show` impl

`ProofStats` is public and is the payload of the `Proof.Proved` verdict, but it cannot be printed:

```
$ timeout 20 blood run
[check] rejected trait_impl: no impl of `std.Show` for `verify.ProofStats` (vapp.main) at main.blood:37:42 (expr 45)
  hint: add `@derive(std.Show)` on `verify.ProofStats`, or write `impl std.Show for verify.ProofStats { ... }`
error: 1 definition(s) refused
EXITCODE=1
```

Same for `verify.Proof<A>` itself (`no impl of std.Show for this type` when you write
`std.text.show(found.verdict)`). Every other user-facing verify type I touched (`FailureId`,
`FailureKind`) *does* have `Show`/`text()`, and `FailureKind` even ships `impl std.Show`, so the
missing derive on `ProofStats`/`Proof` looks like an oversight rather than a design choice. You have
to destructure the variants by hand to print a summary.

---

## 7. `std.path` — `parent()` returns `""` for a single-component relative path (invalid path, inconsistent with `normalize`)

`std.path.normalize` documents `""` → `"."`; `parent` documents only `NotFound` "when empty or at a
root". It returns the **empty string** for `"a"`, `"a/"` and `".."` — a value the module itself
treats as "not a path".

```blood
fn par(s: str) -> str { try { std.path.parent(s)? } catch { e => "<ERR>" } }
```

```
$ timeout 20 blood run
join(a,b)|a/b
join(a/,b)|a/b
join(a,/b)|/b
join(,b)|b
join(a,)|a
join(,)|                  <-- join("","") is "" (normalize("") is ".")
join(.,..)|./..           <-- keeps a "." component; no cleaning at all
join(a//b,)|a//b          <-- duplicate slashes kept
norm(a//b)|a/b
norm(a/./b)|a/b
norm(a/b/..)|a
norm(a/../../b)|../b
norm(..)|..
norm(empty)|.
norm(/)|/
norm(//)|/
norm(a/)|a
norm(/..)|/
norm(/../a)|/a
rel(/,/a/b)|a/b
rel(/a,/a/b/c)|b/c
rel(/a/b,/a/c)|../c
rel(/a,/a)|.
parent(empty)|<ERR>       (NotFound, documented)
parent(/a/b)|/a
parent(a)|                <-- "" not "."
parent(/)|<ERR>           (documented: root)
parent(a/)|               <-- ""
parent(..)|               <-- ""
parent(/a)|/
```

`normalize`, `relative` and `join` all match their docs (and `norm` folds `/..` → `/` sensibly). The
`parent("a") == ""` case is the questionable one: feeding the result to any `std.sys.Fs` call yields
`NotFound`/`ENOENT` instead of the expected current directory, and it is inconsistent with
`normalize("") == "."` inside the same module. Go's `filepath.Dir("a")` is `"."` (same for `".."`).

`join` also never normalizes (`join(".", "..") == "./.."`, `join("a//b", "") == "a//b"`) even though
it *does* trim trailing slashes at the seam (`join("a/", "b") == "a/b"`), so it is half-cleaning; the
doc sentence is only "Joins `base` and `child` under `flavor`", so this is a documentation/expectation
gap rather than a proven wrong result.

---

## 8. Sorting / slicing edge cases — all correct

Ran against `Vec.sort()`, `Vec.sort_by`, `std.slice.sort_f64`, `std.slice.sort_f64_stable`,
`std.slice.sort_f32`, `std.slice.binary_search_by`, `Vec.slice`:

```
sort(empty) len=0
sort(1)=7
sort(1000x3) first=3 last=3 len=1000
sort(reverse257) first=0 last=256
sort(2,1,2,1,2)=1,1,2,2,2
sort_f64=-5.0,-0.0,1.0,3.0,inf,NaN,NaN           // -0.0 before +0.0, NaN last, equal NaNs kept
sort_f64_stable=-0.0,0.0,1.0,inf                 // stability preserved
sort_str len=4 first=[]                          // "" sorts first
sort_by(all Equal) first=0 last=63               // stable under an all-Equal comparator
sort_f32=-1.0,3.0,NaN
Vec.slice(0,0) on empty len=0
binary_search(empty)=NotFound
map.get(missing)=NotFound
map.lookup(missing)=true
```

No wrong results, no crashes, no hangs. (`std.slice.sort_f64` restoring exact bits, including NaN
payloads and signed zeros, could not be checked bit-for-bit because I found no public `to_bits` in
`blood map 'std.num*'`; ordering and preservation of duplicate NaNs were correct.)

## 9. `Vec<f64>.sort_f64()` does not exist, and the `dot_call` error says nothing useful

`Vec.sort()` exists (`guide std`), `std.slice.sort_f64` exists, but there is no `Vec.sort_f64` /
`Vec.sort_f32` / `Vec.sort_f64_stable`:

```
$ timeout 20 blood run
[check] rejected dot_call: sort_f64 (app.main) at main.blood:54:5 (expr 190)
  --> main.blood:54:5
   |
54 |     fv.sort_f64()
error: 1 definition(s) refused
EXITCODE=1
```

The message is the bare method name: no "no method `sort_f64` on `Vec<f64>`", no nearby-candidate list
(contrast `invalid_operator`, which suggests exact fixes), and the workaround is non-obvious
(`std.slice.sort_f64(mut fv.items.slice_mut(0, fv.len()))`). A "did you mean `std.slice.sort_f64`"
would be cheap here.

---

## 10. Float formatting (`$f64` / `$f32`) — correct shortest round-trip

```
0.0 => 0.0
-0.0 => -0.0
0.1+0.2 => 0.30000000000000004
1/3 => 0.3333333333333333
nan => NaN
inf => inf
-inf => -inf
1e300 => 1e300
1e-300 => 1e-300
5e-324 => 5e-324
1e16 => 1e16
1e17 => 1e17
123456789012345678 => 1.2345678901234568e17
100.0 => 100.0
0.5 => 0.5
parse_f64 nan => NaN
parse_f64 inf => inf
parse_f64 -0.0 => -0.0
parse_f64 1e400 => inf
parse_f64 1e-400 => 0.0
parse_f64 .5 => 0.5
parse_f64 5. => 5.0
f32 0.1 => 0.1
f32 nan => NaN
f32 inf => inf
f32 16777217 => 16777216.0
f32 1/3 => 0.33333334
```

All shortest-round-trip, `NaN`/`inf` spelling matches Rust. One thing to double check (not proven a
bug, just untested): `parse_f64("-1e-400")` was not probed, so signed-zero preservation on underflow
is unverified — `1e-400` → `0.0` is correct.

---

## 11. Small ergonomic/kill notes hit while writing the probes (no fix required, but they cost time)

- `str` has no `+`: `"a" + b` → `invalid_operator` with a good hint (`"${a}${b}"`), yet every one of my
  first attempts tripped it; the hint does not fire for the compound case
  `std.text.join(...) + "\n"`, which only says `type_mismatch (app.main) at main.blood:43:43` with no
  reason at all (verified: `[check] rejected type_mismatch (app.main) at main.blood:43:43 (expr 200)`).
- `blood run` in two processes of the same package: the loser dies with
  `error: source was superseded by a newer owner (pid 24905, build)`, exit `2`. Not a hang, but a
  bare "error:" with no hint that another `blood` process owns the build.
- `let mut out = …` → `old_syntax: let mut was removed; write let instead` (good), but
  `mut fv.sort_f64()` → `syntax_error: mut is an ownership keyword; use r#mut to name it` — the
  parser sees call-site `mut` in a statement position before it knows the method is unknown, which
  hides the real error (see §9).
- Backtrace symbol names include a hash suffix (`app_app.t2.probe_43a65af6417862fb…`) which makes
  trap backtraces hard to read for private helpers.

---

## Summary table

| # | Area | Kind | Verified |
|---|---|---|---|
| 1 | `std.time.seconds/millis` overflow | **trap / exit 101**, inconsistent with `nanos`, undocumented | yes |
| 2 | `blood pkg add --offline` for csv/semver/color/fuzzy/diff/uint/regex | **broken**: missing store objects, 68 lines of raw git errors, exit 1 | yes |
| 3 | `verify` `Model` BFS exploration | correct (states/edges/verdict/witness) | yes |
| 4 | `verify.Model` impl out-param without `mut` | location-less `type_mismatch`, needed bisection | yes |
| 5 | `verify.FailureId` literal | privacy_violation (correct) but no constructor hint | yes |
| 6 | `verify.ProofStats` / `Proof` | no `std.Show` → cannot print a verdict | yes |
| 7 | `std.path.parent("a")` | returns `""` instead of `"."` (inconsistent with `normalize`) | yes |
| 8 | sort/slice/binary_search edges | correct | yes |
| 9 | `Vec.sort_f64()` | missing method, useless `dot_call: sort_f64` error | yes |
| 10 | f64/f32 formatting | correct shortest round-trip | yes |
| 11 | misc diagnostics | minor | yes |

No hangs. No compiler crashes. No segfaults — the only hard abort was the `std.time` integer trap
(§1), which is `<stdlib>` source (`std/time.blood:4`) and exits 101 with a backtrace.
