# W1 Verify / Fuzz / Refinements Probe — Blood 0.0.19

Environment: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)` on macOS arm64.
All repros were created in `mktemp -d` packages and run with `timeout`.

## Confirmed finding 1 — `@budget` traps become VM "gap/refused" (exit 2), not failed tests

Native (`--dev`, `--release`) enforces `max_heap_allocs` and `max_steps` and reports the documented trap names. On `--engine vm`, the same tests stop with an internal VM trap number and are reported as `gap` / `refused`, so the test command exits `2` instead of `1` and the documented trap name is lost.

Minimal package (`package.blood` has `name: "probe2"`, `entry: "probe2.main"`):

```blood
namespace probe2

@budget(max_heap_allocs: 0)
fn alloc_vec(n: u64) -> Vec<u64> {
    let v = Vec.new()
    let i: u64 = 0
    while i < n { v.push(i); i += 1 }
    v
}

@budget(max_steps: 20)
fn spin(n: u64) -> u64 {
    let i: u64 = 0
    while i < n { i += 1 }
    i
}

test "heap budget fires" {
    let v = alloc_vec(4)
    assert v.len() == 4
}

test "step budget fires" {
    let x = spin(100)
    assert x == 100
}
```

Commands and exact output:

```text
$ timeout 40 blood test 'probe2.heap budget fires' --engine vm
query-v2 test scope=reaching
probe2.heap budget fires (depth 0, Direct) vm
  gap cases=1 seed=0: the VM stopped without a verdict (trap 10)
refused probe2.heap budget fires: the VM stopped without a verdict (trap 10)
listed=0 picked=1 executed=1 passed=0 failed=0 skipped=0 refused=1
EXIT=2
```

```text
$ timeout 40 blood test 'probe2.step budget fires' --engine vm
query-v2 test scope=reaching
probe2.step budget fires (depth 0, Direct) vm
  gap cases=1 seed=0: the VM stopped without a verdict (trap 7)
refused probe2.step budget fires: the VM stopped without a verdict (trap 7)
listed=0 picked=1 executed=1 passed=0 failed=0 skipped=0 refused=1
EXIT=2
```

Native comparison (`--dev` and `--release` both exit `1`):

```text
$ timeout 40 blood test --dev
probe2.heap budget fires (depth 0, Direct) native
  fail cases=1: blood trap: heap_budget_exceeded in std.Vec.push#f03217... at std/vec.blood:3
probe2.step budget fires (depth 0, Direct) native
  fail cases=1: blood trap: step_budget_exceeded in probe2:probe2.spin at main.blood:21
EXIT=1
```

`@budget(max_buffer_copies: 0)` on a function taking/copying `[u8; 4]` did not fire on any of dev/release/vm, but that copy may not be classified as a buffer copy; not reported as a bug without a reliable trigger.

## Confirmed finding 2 — Niche packing is missing for signed refinements and non-contiguous refinements

This is a packing/layout gap, not an unsoundness hole in the cases tested. Unsigned contiguous refinements pack (`Option<Month>` and `Option<Band>` are 1 byte); signed refinements always take 2 bytes, and `!=`/non-contiguous predicates take 2 bytes.

Minimal repro:

```blood
namespace niche
type SmallI = i8 where self >= -5 && self <= 5
type NonFive = u8 where self != 5

test "signed refined option size" {
    assert std.mem.size_of<Option<SmallI>>() == 1
}

test "hole refined option size" {
    assert std.mem.size_of<Option<NonFive>>() == 1
}
```

```text
$ timeout 40 blood test --dev
niche.hole refined option size (depth 0, Direct) native
  fail cases=1: blood failure: assert failed in niche:niche.hole refined option size#d3c896317f11 (main.blood:10)
2 != 1

niche.signed refined option size (depth 0, Direct) native
  fail cases=1: blood failure: assert failed in niche:niche.signed refined option size#e75da1bdbdc3 (main.blood:6)
2 != 1

listed=0 picked=2 executed=2 passed=0 failed=2 skipped=0 refused=0
EXIT=1
```

Additional size results from a wider probe:
- `Option<Month>` = 1 (`u8 where self >= 1 && self <= 12`)
- `Option<Band>` = 1 (`u8 where self >= 5 && self <= 10`)
- `Option<NonZero>` = 1 (`u8 where self != 0`)
- `Option<NonMax>` = 1 (`u8 where self < 255`)
- `Option<Full>` = 2 (`u8 where self <= 255`, expected: no unused byte)
- `Option<SmallI>` = 2 (`i8 where self >= -5 && self <= 5`)
- `Option<Pos>` = 2 (`i8 where self >= 0`)
- `Option<Neg>` = 2 (`i8 where self < 0`)
- `Option<NonFive>` = 2 (`u8 where self != 5`)
- `Option<Either>` = 2 (`u8 where self == 5 || self == 10`)
- `Option<Even>` = 2 (`u8 where self % 2 == 0`)

## Verified behavior (no bug found)

- Refined-value construction is enforced at runtime in `--dev`, `--release`, and `--engine vm`. `Month(x)` with `x: u8 = 13` traps at the construction line; the good case `Month(1)` passes. Note: the trap code is `assertion_failed`, not a distinct refinement-specific code (diagnostic oddity, not a soundness hole).
- Static refinement checks reject out-of-range literals, struct literals, arithmetic results assigned to refined fields, and bad narrowing guards (`||`). Good `&&` narrowing works.
- `@overflow(wrap)` wraps `+` and masks shift counts in dev, release, and VM; unannotated `u8` addition still traps `integer_overflow` in all three.
- `requires` and `ensures` fire correctly in native dev, native release, and VM (`requires_violation` / `ensures_violation`).
- Tape-seeded fuzz (`test "..." (seed: u64, mut t: std.Tape)`) works with `--fuzz 100`, `--fuzz 1s`, and shrinks deterministically. `bool` and `i64` failures shrank and `bt1_` tokens replayed to the same failure with `--replay ... --engine vm`.
- `--seeds 0:3` and `--replay` tokens for `verify.property` tests worked when the package had `test_deps: [Dep { name: "verify", source: .Blood }]` and `blood pkg lock --offline`.
- `--fuzz` on non-tape tests skips them with `seed only; use --seeds START:COUNT` (seeded) or `not a seeded test` (unseeded). `--trace` works on plain and tape-seeded VM tests; it refuses `verify.property` tests as `host effects require native execution`.
- `uint_span` requires `u64` bounds; passing `u8` bounds is rejected as a type mismatch.
