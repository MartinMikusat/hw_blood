# W10 — workspace capability bypass, linear values on early exit, `--guard` vs default

Date: 2026-12-22 · Host: macOS arm64 · `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`
Projects under `mktemp -d` (`/tmp/w10.NecRTP`, `/tmp/w10lin.XOsr06`, `/tmp/w10g.WpDnaG`); every command wrapped in `timeout 15`.

## TL;DR

1. **Dependency declarations: still bypassed (confirms w3 §2). Capabilities: still enforced at the *caller*.** `app1` with **no `deps` entry at all** calls `lib1`, `blood check` → `ok: check` (exit 0), `blood run app1.main` → exit 0. But `app1`'s own `caps` *are* checked: `caps: [.Stdio]` + `needs { std.sys.Fs }` is refused (exit 1). **NEW:** the *provider* package's own `caps` are not enforced against its own source — `lib1` declares `caps: []` and still uses `std.sys.Fs`; `blood check lib1` → `ok: check`.
2. **Linear values: no leak.** `blood check` catches the unconsumed `std.sync.Channel<u64>` on **both** exit shapes — early `?` propagation *and* early `return` — with `linear_not_consumed` (exit 1). No gap found here.
3. **`--guard` vs default: no verdict or message difference on the three probes.** Underflow (`0u64 - 1u64`), `Vec` index OOB, and `@budget(max_steps:)` all fail identically in both modes (`integer_overflow`, `bounds_check`, `step_budget_exceeded`); default `--dev` already traps. `--guard` only changes the `guard=on` header, the per-test `guarded` label and the backtrace shape.

## 1. Workspace capability bypass — partly real, partly not

Workspace: `Workspace { members: ["lib1", "app1"] }`.

`lib1/package.blood` — **declares that it may use nothing**:
```blood
Package { name: "lib1"  version: "0.1.0"  caps: [] }
```
`lib1/lib.blood` — but it reads a file:
```blood
namespace lib1
pub fn read_cfg() -> str needs { std.sys.Fs } fails { std.sys.IoError, Malformed } {
    std.sys.Fs.read_text("/etc/passwd")?
}
```
`app1/package.blood` — **no `deps` entry for `lib1`**:
```blood
Package { name: "app1"  version: "0.1.0"  entry: "app1.main"  caps: [.Stdio, .Fs] }
```
`app1/main.blood`:
```blood
namespace app1
pub fn main() needs { std.sys.Fs } fails { std.sys.IoError, Malformed } {
    let s = lib1.read_cfg()?
    std.sys.Fs.write("/tmp/w10out.txt", std.bytes.of_str(s))?
}
```

```
$ rm -rf .blood lib1/.blood app1/.blood && blood check   # exit 0
ok: check
$ blood run app1.main                                     # exit 0
$ wc -c /tmp/w10out.txt
    9350 /tmp/w10out.txt
```

So: an undeclared member is callable **and runs**, and a member whose `caps: []` denies `.Fs` happily performs `std.sys.Fs` I/O and passes the result to a consumer. `blood guide packages` says "For a workspace dependency, your `caps` and its `Dep.caps` must both cover what it declares and passes on" — with no `Dep` there is nothing to cover, and the provider's own `caps` gate nothing.

### What *is* enforced (so this is not "capabilities are off")

The entry package's own capability budget is still checked. Two variants, both `exit 1`:

`app1` `caps: [.Stdio]`, `main` `needs { std.sys.Stdio }` calling `lib1.read_cfg()`:
```
[check] rejected service_wiring: this call needs `std.sys.Fs`, which the enclosing definition does not hold — write `needs { std.sys.Fs }` on it, or provide it at the root (app1.main) at app1/main.blood:4:13 (expr 2)
```
`app1` `caps: [.Stdio]`, `main` `needs { std.sys.Stdio, std.sys.Fs }`:
```
[check] rejected service_wiring: cannot provide `std.sys.Fs`: package does not declare capability `.Fs` (app1.main) at app1/main.blood:4:5 (expr 0)
  hint: add the missing capability to `caps: [...]` in `package.blood`, or provide only the needed layers
```

### Verdict

- **Deps/capability cross-check between members: absent.** `caps` is only a local allow-list on the *entry* package; it is never reconciled against the capability that a called member needs, because the member is not a `Dep` and so has no `Dep.caps`. A `caps: []` library is therefore a fiction — nothing inside it is gated.
- Least-privilege for a workspace member is unenforceable today: the only way to keep `lib1` from doing I/O is not to call it.

## 2. Linear values on early exit — `blood check` catches it

`std.sync.Channel<T>` is documented linear (`std.sync.Channel.release(move ch)`). Note: `Channel.new` needs a type annotation, otherwise you get `type_mismatch: found std.sync.Channel<?0>; type variable ?1 is still open here`.

Repro (`p/lin.blood`):
```blood
namespace p

pub fn leak_q() -> u64 fails { std.Malformed, std.Overflow } {
    let ch: std.sync.Channel<u64> = std.sync.Channel.new(4u64)
    let n = std.num.parse_u64("zz")?          // early exit via `?`
    std.sync.Channel.release(move ch)
    n
}

pub fn leak_ret(flag: bool) -> u64 {
    let ch: std.sync.Channel<u64> = std.sync.Channel.new(4u64)
    if flag {
        return 1u64                            // early exit via `return`
    }
    std.sync.Channel.release(move ch)
    0u64
}
```
```
$ blood check     # exit 1
[access] rejected linear_not_consumed: linear value `ch` must be consumed before scope exit (p:p.leak_q) at lin.blood:5:13 (expr 5)
 --> lin.blood:5:13
  |
5 |     let n = std.num.parse_u64("zz")?
 at lin.blood:4:37 (expr 1): `ch` bound here
 --> lin.blood:4:37
  |
4 |     let ch: std.sync.Channel<u64> = std.sync.Channel.new(4u64)
  hint: consume `ch` on every exit path (e.g. `close(move ch)` or return it)
[access] rejected linear_not_consumed: linear value `ch` must be consumed before scope exit (p:p.leak_ret) at lin.blood:13:16 (expr 7)
  --> lin.blood:13:16
   |
13 |         return 1u64
 at lin.blood:11:37 (expr 1): `ch` bound here
  --> lin.blood:11:37
   |
11 |     let ch: std.sync.Channel<u64> = std.sync.Channel.new(4u64)
  hint: consume `ch` on every exit path (e.g. `close(move ch)` or return it)
error: 2 definition(s) refused
```
Both structured exits are covered, and the diagnostic points at the leaking exit (the `?` line, the `return` line) plus the binding site. **No gap.**

Not covered in this probe (out of time budget): `std.sys.Fs.open`/`std.os.Fd`, `std.r#test.TempDir`, `Vec.new_linear`. `Fs.open` needs an `OpenHow` variant name; passing the non-existent `std.sys.OpenHow.read_only` produced a **misleading diagnostic** (see below), which cost the remaining budget.

### Side finding (LOW, diagnostic): a bad variant name on a linear-type call is reported as `unsupported closure`

`std.sys.Fs.open("/etc/passwd", std.sys.OpenHow.read_only)` (no such variant) gives, exit 1:
```
[check] unsupported closure: a closure is second-class: pass a closure literal directly as a call argument
(such as `{ x => my_fn(x) }` or `{ (a) -> u64 => a + 1 }`) rather than storing a closure or passing a
generic/effectful/fallible named `fn` directly; ... (p.leak_q) at lin.blood:4:47 (expr 6)
 --> lin.blood:4:47
  |
4 |     let fd = std.sys.Fs.open("/etc/hostname", std.sys.OpenHow.read_only)?
```
The real error is an unknown path/variant (`std.sys.OpenHow` has `ReadNonBlock`, `ReadWriteCreate`, `Exists`, …), not a closure. An `unbound_name`/`dot_call`-style message would be actionable.

## 3. `blood test --guard` vs default

Package `g`, `g_tests.blood`:
```blood
namespace g

test "underflow" {
    let a: u64 = 0u64
    let b: u64 = 1u64
    assert a - b == 0u64
}

test "buf_oob" {
    let v: Vec<u8> = Vec.new<u8>()
    v.push(1u8)
    assert v[3u8] == 0u8
}

test "budgeted" { assert g.burn() > 0u64 }
```
`main.blood` — a `@budget` on a private wrapper, as `blood guide perf` prescribes ("A budget stops inlining, so put it on a private test wrapper"):
```blood
namespace g

@budget(max_steps: 100)
pub fn burn() -> u64 {
    let x: u64 = 0u64
    loop (i: u64 = 0, acc: u64 = 0) {
        if i > 100000u64 { break acc }
        continue(i + 1u64, acc + i)
    }
}

pub fn main() { dbg("hi") }
```

```
$ blood test            # exit 1
query-v2 test scope=workspace
g.budgeted (depth 0, Direct) native
  fail cases=1: blood trap: step_budget_exceeded in g:g.burn at main.blood:3
g.buf_oob (depth 0, Direct) native
  fail cases=1: blood trap: bounds_check in g:g.buf_oob at g_tests.blood:12: index 3 out of bounds for len 1
g.underflow (depth 0, Direct) native
  fail cases=1: blood trap: integer_overflow in g:g.underflow at g_tests.blood:6
listed=0 picked=3 executed=3 passed=0 failed=3 skipped=0 refused=0

$ blood test --guard    # exit 1
query-v2 test scope=workspace guard=on
g.budgeted (depth 0, Direct) guarded
  fail cases=1: blood trap: step_budget_exceeded in g:g.burn at main.blood:3
g.buf_oob (depth 0, Direct) guarded
  fail cases=1: blood trap: bounds_check in g:g.buf_oob at g_tests.blood:12: index 3 out of bounds for len 1
g.underflow (depth 0, Direct) guarded
  fail cases=1: blood trap: integer_overflow in g:g.underflow at g_tests.blood:6
listed=0 picked=3 executed=3 passed=0 failed=3 skipped=0 refused=0
```

| Probe | default (`--dev`) | `--guard` |
|---|---|---|
| `0u64 - 1u64` | `integer_overflow`, exit 1 | `integer_overflow`, exit 1 |
| `Vec<u8>` index 3 of len 1 | `bounds_check: index 3 out of bounds for len 1`, exit 1 | identical |
| `@budget(max_steps: 100)` overrun | `step_budget_exceeded`, exit 1 | identical |
| header / label | `scope=workspace`, `(depth 0, Direct) native` | `scope=workspace guard=on`, `(depth 0, Direct) guarded` |

**No behavioural difference on these three.** Traps are on by default (contrary to the "guard = extra checks" reading of the name); `--guard` did not turn a pass into a fail or change a message. The observable differences are the `guard=on` header, the `guarded` label, and a shorter, un-inlined backtrace (`#0 g_g.burn → #1 entry.report → #2 main` instead of `#0 g_g.burn → #1 g_g.budgeted → #2 0x…` ×13). `--guard --fuzz 5` is rejected before running:
```
test: --fuzz requires the VM; use --engine vm
```
(exit 0 — the usage error does not set a non-zero status, a small CLI wart.)

### Notes on getting there (Blood 0.0.19 syntax traps hit while writing the repros)

- `let mut x` → `old_syntax: 'let mut' was removed; write 'let' instead`, exit 1.
- `fn f() -> R` must precede `needs`/`fails`; `fn f() needs { … } fails { … } -> R` is `syntax_error: expected braced item body`.
- A `loop` body must end every branch in `continue(..)`/`break` (`loop_fallthrough`).
- `@budget(...)` cannot sit between a `test "name"` and its block (`syntax_error: expected braced item body`); put it on a `fn`.
- `fail` is not usable as an identifier (`syntax_error: expected '{', found 'return'` at the *next* line) — the parameter name alone derails the parse.
