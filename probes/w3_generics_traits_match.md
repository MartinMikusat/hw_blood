# W3 — Generics/traits, recursive enums & match, loops & string interpolation

Tool under test: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, macOS arm64.
All probes run in `mktemp -d` scratch packages (`package.blood` + `main.blood`), each run wrapped in `timeout 20`.
Nothing in this dir is part of the repo build; repros are self-contained copies of the scratch files.

Scratch root used: `/var/folders/.../T/tmp.V1aSG1PbD6` (throwaway). Below, each probe shows the full package so it can be re-created.

---

## 1. HIGH — Generic recursive enum passes `blood check`, then `blood test`/`build` fails with raw internal `[solve] unsupported link` (exit 2)

The guide promises recursion both ways: *"Recursive structs use `Vec`/`Box`; enums can recurse."* A **generic** enum that recurses through `Box` of its own instantiation type-checks, then dies in the solver with an internal, unmapped error message and no source-level explanation.

Repro `y1`:

```blood
# package.blood
Package { name: "y1", version: "0.1.0", entry: "y1.main" }
```

```blood
namespace y1

pub enum Tree<T> { Leaf, Node(Box<Tree<T>>) }

fn h(t: Tree<u64>) -> u64 {
    match t {
        .Leaf => 0
        .Node(k) => 1 + h(k.get())
    }
}

test "generic recursive no payload" {
    let t: Tree<u64> = Tree.Leaf
    assert h(t) == 0
}
```

```
$ cd y1 && timeout 20 blood check; echo "check EXIT=$?"
ok: check
check EXIT=0

$ cd y1 && timeout 20 blood test; echo "test EXIT=$?"
query-v2 test scope=workspace
y1.generic recursive no payload (depth 0, Direct) unprepared
refused y1.generic recursive no payload: [solve] unsupported link: generic_in_concrete (std.Box.get)
[solve] unsupported link: generic_in_concrete (y1.generic recursive no payload) (in main.blood:12:1)
[solve] unsupported link: generic_in_concrete (y1.h) (in main.blood:5:1)
listed=0 picked=1 executed=0 passed=0 failed=0 skipped=0 refused=1
test EXIT=2
```

Notes:
- `blood check` says *ok* (exit `0`) — the failure only appears at solve/link time, so the "check is green" signal is actively misleading here.
- The only text a user gets is `[solve] unsupported link: generic_in_concrete`, which is an internal phase tag, not a Blood diagnostic code (`type_mismatch`, `trait_impl`, …). It names `std.Box.get` and the `fn`s, but never the enum declaration that is unsupported.
- `blood build` in the same package fails too, but with an unrelated message because there is no `pub fn main`:
  ```
  $ cd y1 && timeout 20 blood build; echo "build EXIT=$?"
  error: expected exactly one build entry: y1.main
  build EXIT=1
  ```

Narrowing (both work, so the bug is specific to *self-instantiation* through `Box`, not generics + `Box` in general):

```blood
# y3: Box of a generic-instantiated, non-recursive enum -> OK (exit 0)
pub enum P<T> { A(T), B }
test "..." { let b: Box<P<u64>> = Box.new(P.A(1)); assert b.get() is .A }

# y4: Box of a generic struct -> OK (exit 0)
pub struct S<T> { v: T }
test "..." { let b = Box.new(S { v: 1u64 }); assert b.get().v == 1 }
```

A second, related rough edge in the same feature: with the recursive generic enum the `Box.new(...)` call site gets a `type_argument` error whose span covers the whole `let` initializer:

```blood
# x2
pub enum L<T> { Nil, Cons(T, Box<L<T>>) }
fn len(l: L<u64>) -> u64 { match l { .Nil => 0, .Cons(_, rest) => 1 + len(rest.get()) } }
test "..." { let l = L.Cons(1, Box.new(L.Cons(2, Box.new(L.Nil)))); assert len(l) == 2 }
```

```
$ cd x2 && timeout 20 blood check; echo "EXIT=$?"
[check] rejected type_argument: this target takes 1 type argument, but 0 were written — name the type arguments, or annotate the value's type; the call's type arguments are missing or ambiguous: write them at the call (`f<u64>(x)`), or annotate the value's type (x2.generic recursive enum) at main.blood:13:49 (expr 7)
  --> main.blood:13:49
   |
13 |     let l = L.Cons(1, Box.new(L.Cons(2, Box.new(L.Nil))))
error: 1 definition(s) refused
EXIT=1
```

Adding the annotations only moves the failure to finding 1's `generic_in_concrete`:

```
[solve] unsupported link: generic_in_concrete (std.Box.get)
[solve] unsupported link: generic_in_concrete (std.Box.new)
[solve] unsupported link: generic_in_concrete (std.buf.reserve)
[solve] unsupported link: generic_in_concrete (x2b.generic recursive enum annotated) (in main.blood:12:1)
[solve] unsupported link: generic_in_concrete (x2b.len) (in main.blood:5:1)
```

---

## 2. MEDIUM — Integer literals are NOT coerced to a refinement type inside tuple literals or generic method arguments (rejects valid code)

A refinement `Month = u8 where self >= 1 && self <= 12` accepts a bare literal in *most* positions but not in two very ordinary ones. `blood check` rejects code that the same compiler accepts one line over.

Works (exit `0`):

```blood
# t8b
type Month = u8 where self >= 1 && self <= 12
fn direct(m: Month) -> u8 { m }
test "literal coercion direct" { assert direct(1) == 1 }
```
```
$ cd t8b && timeout 20 blood check; echo "EXIT=$?"
ok: check
EXIT=0
```

Also works: struct field (`Date { m: 1, d: 5 }`, exit `0`), fixed array literal `fn arr(xs: [Month; 3])` + `arr([1, 2, 3])` (exit `0`), enum payload `Wrap.M(3)` where `enum Wrap { M(Month) }` (exit `0`).

Rejected #1 — literal inside a tuple literal:

```blood
# t8
type Month = u8 where self >= 1 && self <= 12
pub struct Date { m: Month, d: u8 }

fn bucket(t: (Month, u8)) -> str {
    match t {
        (1, _) => "jan"
        (2, _) => "feb"
        (_, 0) => "someday"
        (_, _) => "other"
    }
}

test "refined in tuple" { assert bucket((1, 5)) == "jan" }
```
```
$ cd t8 && timeout 20 blood check; echo "EXIT=$?"
[check] rejected type_mismatch: expected `(t8.Month, u8)`, found `(u8, u8)` (t8.refined in tuple) at main.blood:15:41 (expr 3)
  --> main.blood:15:41
   |
15 | test "refined in tuple" { assert bucket((1, 5)) == "jan" }
error: 1 definition(s) refused
EXIT=1
```

Rejected #2 — literal passed to a generic container method:

```blood
# c3
type Month = u8 where self >= 1 && self <= 12
test "Vec<Month> push literal" {
    let v = Vec.new<Month>()
    v.push(4)
    assert v.len() == 1
}
```
```
$ cd c3 && timeout 20 blood test; echo "EXIT=$?"
query-v2 test scope=workspace
c3.Vec<Month> push literal (depth 0, Direct) unprepared
refused c3.Vec<Month> push literal: [check] rejected type_mismatch: expected `c3.Month`, found `u8` (c3.Vec<Month> push literal) at main.blood:7:12 (expr 5)
 --> main.blood:7:12
  |
7 |     v.push(4)
listed=0 picked=1 executed=0 passed=0 failed=0 skipped=0 refused=1
EXIT=2
```

Impact: `(Month, u8)` tuples and `Vec<Month>`/`Option<Month>` payloads require `Month.check(1)`-style unwrapping or a redundant binding, while `direct(1)` and `Date { m: 1 }` are fine. The asymmetry is not documented anywhere in `blood guide language` / `blood guide ownership`. (Note the diagnostic itself is good: it names both types exactly.)

---

## 3. LOW — Out-of-domain literal arm on a refined type is reported as "an earlier arm already covers this one" — on the *first* arm

```blood
# r1
type Month = u8 where self >= 1 && self <= 12

fn q(m: Month) -> str {
    match m {
        0 => "zero"
        13 => "thirteen"
        1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 => "ok"
    }
}
```
```
$ cd r1 && timeout 20 blood check; echo "EXIT=$?"
[check] rejected unreachable_match_arm: an earlier `match` arm already covers this one: delete the arm, or move it above the arm that swallows it (r1.q) at main.blood:7:14 (expr 2)
 --> main.blood:7:14
  |
7 |         0 => "zero"
error: 1 definition(s) refused
EXIT=1
```

Rejecting `0 =>` is correct (0 is outside `Month`'s predicate), but `0 => "zero"` is the **first** arm — there is no earlier arm — and the suggested fix ("move it above the arm that swallows it") is impossible to follow. A dedicated "value can never be `0` for `r1.Month`" message would be accurate.

Positive: genuine *exhaustiveness* of refined matches is correct in both directions — a complete `1..12` match needs no `_` arm (`lang_probe` still passes), and an incomplete one is caught:

```
# m4: type Pos = u8 where self >= 1;  match p { 1 => .. 2 => .. }
[check] rejected non_exhaustive_match: the `match` has no arm for a case: name the missing variant (...) (m4.f) at main.blood:6:5 (expr 0)   # EXIT=1
```

---

## 4. LOW — `"$expr.method()"` silently interpolates only the identifier; the rest becomes literal text (wrong output, no diagnostic)

`blood guide std` documents both `"$x"` and `"${e}"`. `$` takes just the identifier, so a dotted expression looks like it was interpolated but is not:

```blood
# s4
test "what does $v.len() produce" {
    let v = Vec.new<u64>()
    v.push(1)
    let s = "$v.len()"
    assert s == "1"
}
```
```
$ cd s4 && timeout 20 blood test; echo "EXIT=$?"
s4.what does $v.len() produce (depth 0, Direct) native
  fail cases=1: blood failure: assert failed in s4:s4.what does $v.len() produce#b42abbd8886d (main.blood:7)
"[1].len()" != "1"
listed=0 picked=1 executed=0 passed=0 failed=0 skipped=0 refused=0
EXIT=1
```

`"$v.len()"` compiled cleanly (no warning) because `$v` requires `std.Show` for `Vec<u64>`, which exists; the produced value is `"[1].len()"`. A nudge toward `"${v.len()}"` when `$ident` is immediately followed by `.`/`(` would prevent a whole class of silent wrong-output bugs.

---

## 5. INFO — No associated types in traits, and the message does not say so

`blood guide language` lists no associated types, but nothing rejects them explicitly either:

```blood
# t5
pub trait Iter {
    type Item
    fn next(mut me: Self) -> Option<Item>
}
```
```
$ cd t5 && timeout 20 blood check; echo "EXIT=$?"
[load] rejected syntax_error: expected `fn`, found `type` (main.blood) at main.blood:4:5
 --> main.blood:4:5
  |
4 |     type Item
EXIT=1
```

Compare the high-quality errors elsewhere (range patterns get *"Blood has no range patterns (`a..b`, `a..=b`): use an if guard"*). Associated types deserve the same explicit "Blood has no associated types; use a trait type parameter `trait Iter<T>`" treatment, plus a line in the `language` guide.

---

## 6. Verified-correct behaviour (probed, no bug)

Diamond / trait resolution:
- Diamond ambiguity is caught and the *repair works*: `impl Loud for Dog` + `impl Quiet for Dog` both with `fn speak` → `d.speak()` gives
  `[check] rejected dot_call: ambiguous dot call .speak; qualify the call with one of: t1.Loud.speak, t1.Quiet.speak (t1.diamond ambiguity) at main.blood:23:12 (expr 5)`, exit `1`; after writing `Loud.speak(d)` / `Quiet.speak(d)` the same package passes (`test EXIT=0`).
- Same ambiguity through a bound on a generic: `fn both<T: Loud + Quiet>(x: T) -> str { x.speak() }` → identical `ambiguous dot call .speak` diagnostic (exit `1`).
- Impl missing a trait method: `[contract] rejected type_mismatch: impl is missing required method `name` of trait `t2.Shape` (Shape_for_Sq)`, exit `1`.
- Calling an unimplemented trait method: `no impl of the required trait for `g3.Fish`` (wording is vague — it does not name `g3.Loud` — but it is a real rejection, exit `1`).
- Bound violation at a generic fn: `no impl of `std.Eq` for `g2.NoEq`` + hint `add @derive(std.Eq) ...`, exit `1`. Bound on a generic struct (`struct W<T: Eq>`) is likewise enforced at construction: `trait_impl: no impl of the required trait for t3.NoEq`.
- Wrong arity in a trait impl (`fn speak(me: Dog, extra: u64)`): `type_mismatch: op `speak` expects 1 parameter, found 2 (g4.Loud_for_Dog)`, exit `1`.
- Duplicate impl: `duplicate_definition: x3.Loud_for_Dog (first declared at main.blood:5:1, duplicate at main.blood:6:1)` with both spans quoted, exit `1`.
- Generic type parameter named like a struct (`pub struct T`, then `fn ident<T>(x: T) -> T`) does not confuse resolution; the only error raised is the legit `moved_read_param` on returning a read borrow.

Recursive enums / matching:
- Non-generic recursive enum through `Box` works end-to-end: `enum Tree { Leaf, Node(u64, Box<Tree>) }` + `kid.get()` recursion, `test EXIT=0`; `@derive(std.Show)` on the recursive enum also works (exit `0`, no runaway formatting).
- Infinitely sized enum is refused with a real explanation: `[contract] rejected unsupported_type: every variant holds the enum again, so no value of it can be built; add a variant that does not (E)`, exit `1`.
- Nested exhaustiveness through 40 levels of `Option<Option<...<u8>>>` checks in well under 20 s (`ok: check`); missing inner arm is caught: `non_exhaustive_match: no arm matches `None``, exit `1`.
- Exact duplicate arm and arm-after-wildcard both caught: `unreachable_match_arm: an earlier `match` arm already covers this one`, exit `1` (message is accurate in these two cases; see finding 3 for the case where it is not).
- Range patterns are rejected with a usable alternative: `syntax_error: Blood has no range patterns (`a..b`, `a..=b`): use an if guard: x if x >= a && x <= b`, exit `1`.

Loops:
- `loop (i: u64 = 0, acc: u64 = 0) { continue(i + 1) }` → `[load] rejected loop_arity_mismatch: `continue` passes a different number of values than the loop holds: pass every loop value in order, as in `loop (n: u64 = 0) { .. continue(n + 1) }`, exit `1`.
- `break` with no value in a `-> u64` loop → `type_mismatch: expected `u64`, found `()` (l2.f)`, exit `1`.
- `break "not a number"` in a `-> u64` loop, and mismatched `break` values in `if`/`else` arms → `loop_break_type_mismatch: expected `u64`, found `str``, exit `2`, exit `1`/`2` respectively.
- A `for x in 0..2 { continue }` nested inside a stateful `loop (i, acc)` targets the `for` and the outer `continue(i + 1, acc + i)` still type-checks and runs (`f(2) == 3`, exit `0`). No labelled `break` syntax exists; not needed for the above.

String interpolation:
- `${...}` handles nested quotes `${"in"}`, nested braces `${"}"}` / `${"{"}` (yields `}{`), block expressions `${ { let a = 1; a } }`, `if` expressions `${ if n > 1 { "big" } else { "small" } }`, indexing `${v[0]}`, and method calls `${v.len()}`.
- `$$` is the escape for a literal `$` (works: `"$$n"` → `$n`), and `\$` is rejected with the corrective hint: ``syntax_error: `\$` is not an escape: write `$$` for a literal `$` in a string (`"$$name"` is `$name`), or `'$'` as a character``, exit `1`.
- `$` followed by a non-identifier is literal and safe (`"cost $ 5"`, `"end$"`, `"$1"` all pass, exit `0`).
- Bad holes fail loudly: `"x=${}"` → `syntax_error: empty interpolation hole`; `"x=${n"` → `unterminated_string` (exit `1` each).
- Interpolating a type without `std.Show`: `trait_impl: no impl of `std.Show` for `i7.P`` + hint `add @derive(std.Show) on i7.P`, exit `1`/`2`.

---

## Summary table

| # | Severity | Area | Symptom | Exit |
| - | -------- | ---- | ------- | ---- |
| 1 | HIGH | generics + recursive enum | `enum Tree<T> { … Box<Tree<T>> }` passes `check`, then `test` refuses with internal `[solve] unsupported link: generic_in_concrete (std.Box.get)` | check `0`, test `2` |
| 2 | MEDIUM | refinements + literals | literal not coerced to `Month` inside `(Month, u8)` tuple literal or `Vec<Month>.push(4)`; works for params/fields/arrays/enum payloads | `1` / `2` |
| 3 | LOW | match on refinements | out-of-domain `0 =>` arm reported as "an earlier arm already covers this one" although it is the first arm | `1` |
| 4 | LOW | interpolation | `"$v.len()"` silently yields `"[1].len()"` (identifier-only `$`), no warning | `1` (runtime assert) |
| 5 | INFO | traits | no associated types; message is generic `expected `fn`, found `type`` unlike the explicit "Blood has no range patterns" style | `1` |
