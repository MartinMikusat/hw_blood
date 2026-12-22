# Ownership / borrowing probes: blood 0.0.19 (#54f5e63e), macOS arm64

**Result: no crash, ICE, soundness hole, or dev/release disagreement found. Findings are ergonomics and diagnostics.**

Each probe is `namespace app;` + snippet + `pub fn main() {}` in its own package.
`check` exit 1 means refused. `test` was run default, `--release`, `--guard`; the sanitizers only on the `Vec.take` probe.

## Findings (not soundness bugs)

### 1. Capturing closure into an `fn(..)` parameter: misleading diagnostic
```blood
fn call(f: fn(u64) -> u64) -> u64 { f(1) }
test "t" { let x = 5u64; assert call({ a => a + x }) == 6 }
```
`blood check` exit 1:
`unsupported closure: a closure is second-class: pass a closure literal directly as a call argument (such as `{ x => my_fn(x) }` ...) rather than storing a closure ...`

The closure IS a literal passed directly. Non-capturing `{ a => a + 1 }` and `{ => 5u64 }` pass.
The same refusal hits `|| x`, `{ => x }` and `{ => assert x == 5 }`.
Likely expected: `fn(..)` is a non-capturing function type and the arrow types capture. This is an inference: `std.Vec.map` accepted a capturing closure, and `() -> ()` parameters got past this refusal to the borrow checks. A passing `(u64) -> u64` capture was not run.
The message should say "`fn(..)` cannot capture; write `(u64) -> u64`".

### 2. `fails` before `needs`: unhelpful syntax error
```blood
fn f(x: u64) fails { std.Malformed } needs { std.sys.Env, std.sys.Fs } { }
```
`blood check` exit 1: `[load] rejected syntax_error: expected braced item body (main.blood) at main.blood:3:38`.
The order rule is expected (`needs` then `fails`). The message does not name it.

### 3. `block_expand` refusal is hard to act on
```blood
fn mkstr(c: str) -> str { "${c}${c}${c}${c}${c}" }
test "t" { let out: Vec<view str> = Vec.new(); let v: Vec<u64> = Vec.new(); v.push(1)
  v.map({ x => { let t = mkstr("abcdefgh"); let tv: view str = t; out.push(tv); x } }); let j = mkstr("zzzzzzzz"); assert out[0] == mkstr("abcdefgh") }
```
(Run as a one-line test with `;`.) `blood check` exit 1:
`[access] rejected block_expand: a block that changes the caller's locals is blocked from expanding by the callee's callback escape ceiling (`from { ... }`)`.
The refusal is correct (`t` would escape), but the text does not name `t` or `out`.

### 4. Surprise, documented: `Vec.take` does not remove the element
`std.Vec.take(mut v, 0)?` leaves `std.Default` in the slot and keeps `len`.
A probe that assumed removal failed an assert the same way in default, `--release`, `--guard`, `--asan`, `--ubsan`, `--tsan`.
`blood show std.Vec.take` documents this. `blood guide ownership` lists it only as "Swap", which is easy to miss.

## Behaved as expected

| Probe | Outcome |
|---|---|
| Arena: return `Vec<i64>` / `str` from block; move heap `str` into outer `Vec<str>`, struct field | passes, contents intact after arena reuse (default, release, guard) |
| Arena / inner-block view stored in outer struct (direct or via `mut` param) | `view_escapes` |
| `Vec.take` / mutate with live view (local, struct in `Vec`) | `live_view` |
| `mem.take`, field reassign, `mut` + view of same value | `live_view` |
| Return self-referential struct (`n.v = n.owner; n`) | `live_view` |
| Mutate `Vec` inside `for x in v` (direct or via closure param) | `aliased_loop_source` |
| `mut v` plus closure capturing `v` or a view of it | `call_aliases` |
| Closure stores a local view in outer struct | `view_escapes` |
| `TempDir` use after `move` / not closed | `use_after_move` / `linear_not_consumed` |
| Index out of bounds with open `TempDir` | `bounds_check` trap |

## Not covered (time budget)
`--fuzz`, `Shared`/`Channel`/`fork` races (`--tsan` on real concurrency), linear values in `Vec.new_linear`, `?` exit with an open `TempDir`, `std.sys.MemFs`.
