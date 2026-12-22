# W8 — Breaking Blood v0.0.19's incremental test cache (`blood test` verdict cache)

Binary: `blood` on PATH (`/Users/martin/.local/bin/blood`). Every invocation below was
wrapped as `timeout 20 blood test …` in a throwaway `mktemp -d` package. Cache bypass
control: `BLOOD_NO_VERDICT_CACHE=1`. Passing runs print `ok listed=…`; the verdict-cache
hit markers are `executed=0 … cached=1`.

**Headline result: no false `cached`/`passed` verdict was confirmed.** Transitive-helper
edits, `--frozen` staleness, and mode switches (`--dev`/`--release`/`--guard`/`--engine`)
were all handled correctly in the runs that completed. Effectful tests (real
`std.sys.Host` Clock/Random) re-execute every run (`executed=1`, no `cached=` field), so
there is no stale verdict to replay for them — but the Clock parity probe is
inconclusive for the reason given in §5. §2 (constant / struct-default / enum-order /
trait-impl / refinement) and §3/§4 (Fs file edit, Env change) were **not** completed
before the time budget expired; their repros below are syntax-verified (the tests
compile and pass once) but the edit-then-rerun leg never ran. Do not cite them as
tested.

---

## 1. Transitive helper in another file — SOUND (cache correctly invalidated)

Repro (`$D` = fresh package dir; `package.blood`:
`Package { name: "app" version: "0.1.0" entry: "app.main" }`, plus a stub `main`):

```blood
// helper.blood
namespace app
pub fn hv() -> i64 { 1 }          // edited to { 2 } below

// mid.blood
namespace app
pub fn mv() -> i64 { hv() * 40 + 2 }

// main_tests.blood
namespace app
test "transitive" {
    assert mv() == 42
}
```

Commands and exact output (`timeout 20 blood test`, run in `$D`):

```
run1 (hv = 1):            EXIT=0  ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
run2 (unchanged):         EXIT=0  ok listed=0 picked=1 executed=0 passed=1 failed=0 skipped=0 refused=0 cached=1
# edit helper.blood: hv() -> i64 { 2 }   (mv() is now 82; test must fail)
run3 (after edit):        EXIT=1  listed=0 picked=1 executed=1 passed=0 failed=1 skipped=0 refused=0
                          fail cases=1: blood failure: assert failed in app:app.transitive#5070e4497107 (main_tests.blood:4)
run4 BLOOD_NO_VERDICT_CACHE=1 (control): EXIT=1  listed=0 picked=1 executed=1 passed=0 failed=1 skipped=0 refused=0
# restore hv() = 1:
run5:                     EXIT=0  ok listed=0 picked=1 executed=0 passed=1 failed=0 skipped=0 refused=0 cached=1
```

Verdict: the cache key includes transitive callees in other files. Editing
`helper.blood` invalidated the cached pass; restoring the original body hit the
original cached verdict (`cached=1`, `executed=0`). No bug.

## 2. Constant / struct default / enum order / trait impl / refinement — UNTESTED (repros syntax-verified only)

Each test below was compiled and observed passing/executing once (cold run), which
proves the repro syntax, but the crucial sequence *pass → cached rerun → edit →
rerun* did **not** complete within budget. A first full transcript attempt also
accidentally invoked bare `blood` (no `test` verb, exit 2) for these sections; those
runs are discarded as invalid and are not evidence either way.

Verified-once syntaxes:

```blood
// constant (executed+passed in a 9-test smoke run)
pub const LIMIT: i64 = 10
test "const" { assert LIMIT == 10 }        // edit leg: LIMIT 10 -> 11

// struct field default (executed+passed)
pub struct Row { pub n: i64 = 6 }
test "rowdefault" { let r = Row {}  assert r.n == 6 }   // edit leg: default 6 -> 7

// refinement (executed+passed)
pub type Small = i64 where self <= 10
test "refine" { let o = Small.check(7)  assert o.is_some() }  // edit leg: <= 10 -> <= 5

// trait impl (passed; dispatch needs explicit type arg)
pub struct Item { pub v: i64 }
pub trait Scorer { fn score(x: Item) -> i64 }
impl Scorer for Item { fn score(x: Item) -> i64 { 1 } }
test "traitimpl" { let it: Item = Item { v: 1 }  assert Scorer.score<Item>(it) == 1 }
// edit leg: impl body 1 -> 2.  Plain `it.score()` / `Scorer.score(it)` are refused:
//   "cannot infer the implementing type `Self` for this call"

// enum variant order via derive(Ord) (passed, then cached=1 on immediate rerun)
@derive(Copy, Eq, Ord)
pub enum E { A, B }
test "enumord" { assert E.A < E.B }        // edit leg: { B, A }
// Note: `E.A.to_u64()` is refused ("no method `.to_u64` on `app.E`"), hence the Ord probe.

// Ord derive from struct field declaration order (passed)
@derive(Copy, Eq, Ord)
pub struct P { pub a: i64, pub b: i64 }
test "ordfields" { let p1 = P { a: 1, b: 9 }  let p2 = P { a: 2, b: 0 }  assert p1 < p2 }
// edit leg: swap field declaration order to { b, a } (same test body)
```

To finish §2, for each: `timeout 20 blood test` (expect `executed=1 passed=1`), again
(expect `executed=0 cached=1`), apply the edit leg, rerun — a bug is
`EXIT=0 … executed=0 passed=1 cached=1`; sound behaviour is `EXIT=1 executed=1 failed=1`,
confirmed by the `BLOOD_NO_VERDICT_CACHE=1` control.

## 3. External file via `std.sys.Fs` — UNTESTED (setup verified, edit leg not run)

Wiring that works (bare `provide { std.sys.Fs }` inside a test is refused with
`unsupported construct: provide`; the working form needs the `std.sys.Host` bundle):

```blood
test "fs" {
    provide { std.sys.Host } {
        let s = std.sys.Fs.read_text("data.txt")?
        assert s == "hello"
    }
}
```

With `data.txt` containing exactly `hello` this test executed and passed
(`picked=4 executed=3 passed=2 failed=1 refused=1` in a mixed smoke run where `fs`
and `env` passed). The attack — edit only `data.txt` (`hello` → `bye`), rerun
`timeout 20 blood test` with no `.blood` change — **was not run to completion**.
Whether `std.sys.Host`-effectful tests are excluded from the verdict cache (as
Clock/Random appear to be, §5) or keyed without file contents is therefore unknown.
This is the highest-value unfinished probe: if Fs tests *are* verdict-cached, this
is a textbook false-pass.

## 4. Env var via `std.sys.Env` — UNTESTED (same caveat)

```blood
test "env" {
    provide { std.sys.Host } {
        let v = std.sys.Env.var("FOO")
        assert v == Option.Some("1")
    }
}
```

Verified: passes with `FOO=1 timeout 20 blood test`. Not run: immediate rerun, then
`FOO=2 timeout 20 blood test` (bug signature: `EXIT=0 … passed=1 cached=1`), plus the
`FOO=2 BLOOD_NO_VERDICT_CACHE=1 …` control (expected `EXIT=1 failed=1`).

## 5. Clock / Random inside a test — NO FALSE CACHE OBSERVED; Clock leg inconclusive

```blood
test "clock" {
    provide { std.sys.Host } {
        let t = std.sys.Clock.now()
        assert t % 2u64 == 0u64
    }
}
test "rand" {
    provide { std.sys.Host } {
        let b = std.sys.Random.bytes(8u64)?
        assert b[0u64] % 2u8 == 0u8
    }
}
```

(`std.sys.Random.bytes` is the only Random op — `next_u64` is refused:
"available: `bytes`"; it raises `std.os.Errno`, hence the `?`.)

Random (each run is an independent coin flip; `BLOOD_NO_VERDICT_CACHE=1` loop):

```
nocache tries: EXIT=1, EXIT=1, EXIT=1, EXIT=0   (each: listed=0 picked=1 executed=1 passed≤1 failed≤1 … refused=0)
cached run immediately after the PASS:  EXIT=1  executed=1 passed=0 failed=1   <- re-executed, fresh verdict
nocache fail-search:                    EXIT=1  executed=1 passed=0 failed=1
cached run after that:                  EXIT=0  ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0
```

No run ever shows `cached=` for these tests and every run shows `executed=1`:
effectful (Host) tests are excluded from the verdict cache, for Random at least
conclusively (a cached pass replayed after a fresh fail would have shown
`executed=0 cached=1`).

Clock: a no-cache PASS was observed, then a cached-mode run started at an odd epoch
second also passed — but with `executed=1 passed=1`, and the following no-cache run
failed (`EXIT=1 executed=1 failed=1`). Because the test genuinely executes each run
and each invocation takes >1s, the `now()` sample can straddle a second boundary;
the odd-second pass is explainable by real re-execution, **not** evidence of a stale
verdict. Treat Clock as *probably excluded like Random, not proven*. A conclusive
Clock probe needs a window test (e.g. assert `now() <= T0 + 30` with `T0` baked in at
write time, sleep past the window, rerun) — not run.

Also noted: verdict-cache hits are only visible as `cached=N` on the summary line;
a fully cached pass is `executed=0 … cached=1` (§1 run2). Failures are never
replayed from cache in any observation (the overflowing test in §6 re-executed and
re-failed on every run).

## 6. `--frozen`, `--dev`/`--release`/`--guard`/`--engine` switching — SOUND in completed runs

### `--frozen` stale-head refusal (verified)

In the §1 package, after restoring the passing `hv() = 1` and syncing (cached pass),
edit `helper.blood` to `{ 2 }` *without* syncing, then:

```
timeout 20 blood test --frozen
EXIT=2
refused request: --frozen checkout differs from the accepted head
listed=0 picked=0 executed=0 passed=0 failed=0 skipped=0 refused=1
```

A following plain `timeout 20 blood test` syncs and correctly fails:
`EXIT=1 listed=0 picked=1 executed=1 passed=0 failed=1 skipped=0 refused=0`.
No stale-head execution, no false pass.

### Mode/engine switching (verified)

Package with two tests: `ov` (`let x: u8 = 255; assert x + 1u8 == 0u8` — traps
`integer_overflow` in *every* mode tried, so it is mode-insensitive but still proves
re-execution) and `pure` (`assert 41u64 + 1u64 == 42u64`):

```
timeout 20 blood test                EXIT=1 listed=0 picked=2 executed=2 passed=1 failed=1 skipped=0 refused=0
timeout 20 blood test                EXIT=1 listed=0 picked=2 executed=1 passed=1 failed=1 skipped=0 refused=0 cached=1
timeout 20 blood test --release      EXIT=1 listed=0 picked=2 executed=2 passed=1 failed=1 skipped=0 refused=0
timeout 20 blood test                EXIT=1 listed=0 picked=2 executed=1 passed=1 failed=1 skipped=0 refused=0 cached=1
timeout 20 blood test --guard        EXIT=1 listed=0 picked=2 executed=2 passed=1 failed=1 skipped=0 refused=0
timeout 20 blood test --engine vm    EXIT=1 listed=0 picked=2 executed=2 passed=1 failed=1 skipped=0 refused=0
timeout 20 blood test --engine native EXIT=1 listed=0 picked=2 executed=2 passed=1 failed=1 skipped=0 refused=0
timeout 20 blood test                EXIT=1 listed=0 picked=2 executed=1 passed=1 failed=1 skipped=0 refused=0 cached=1
```

Every mode/engine switch re-executes (`executed=2`, no `cached=`); returning to
`--dev` reuses the dev verdict (`cached=1` for `pure`, `ov` still re-executes and
fails). Mode/engine are part of the cache key (or non-default modes bypass it) —
either way, no cross-mode stale pass. Caveat: no test with a genuinely
mode-dependent verdict was found (`u8` overflow traps under dev, release, guard,
vm and native alike), so this proves key separation, not verdict correctness under
a mode that changes semantics.

## What remains untested (next probes, in priority order)

1. **§3 Fs edit** and **§4 Env change** — the two attacks most likely to bite, since
   Host-effectful tests' cache treatment is only proven for Clock/Random.
2. **§2 edit legs** — constant, struct default, enum `Ord` order, trait impl body,
   struct-field `Ord` order, refinement predicate `<= 10` → `<= 5`. All repros above
   are paste-ready.
3. **Clock window test** (§5) to settle Clock exclusion conclusively.
4. Cold first-run latency: one cold `blood test` in a fresh package exceeded
   `timeout 20` (exit 124, no output) and only completed on retry once warm —
   worth a separate look, unrelated to cache correctness.

Method note: all projects were created under `mktemp -d`
(`/var/folders/…/T/tmp.XXXXXX`); nothing outside this file was modified; no
`git commit`/`git push` was run.
