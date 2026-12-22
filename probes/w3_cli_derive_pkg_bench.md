# w3: cli derive, workspaces, bench/profile (blood 0.0.19 #54f5e63e, macOS arm64)

All items below were run. Projects were temporary (`mktemp -d`) and are removed.

## 1. HIGH: `blood bench` fails when the package is named `b`
Repro: `blood new b`, then add to `main.blood` (namespace `b`):
```blood
pub fn bench_work(mut b: std.perf.Bencher) -> u64 {
    let acc: u64 = 0u64
    while b.step() { acc = acc.wrapping_add(1u64) }
    acc
}
```
`blood bench --samples 3 --warmup-ms 1 --min-ms 1` -> exit 1:
```
[check] rejected dot_call: no method `.bench_work` on `std.perf.Bencher` (__bb_run_case) at __blood_bench_driver/main.blood:13:23 (expr 10)
13 |         let ck: u64 = b.bench_work(mut b).black_box()
```
The generated driver's local `b` shadows package `b`. After renaming the package to `zz`, the same benchmarks pass.
Likely fix: give driver locals reserved names. Other driver local names may collide too (not tested).

## 2. HIGH (check intent): a workspace member is usable without being declared in `deps`
Workspace `members: ["lib1","lib2","app1"]`, `app1/package.blood` has no `deps`, `lib2` has `pub fn greet()`.
`app1/main.blood`:
```blood
namespace app1
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out(lib2.greet())?
}
```
`rm -rf .blood */.blood; blood check` -> exit 0 (`ok: check`); `blood run app1.main` -> exit 0, `hello from lib2`.
It also works right after `blood pkg remove lib1` for calls into `lib1`.

As a result, a two-way package cycle is accepted: `lib1.a()` calls `lib2.b()`, which calls `lib1.leaf1()`, with no deps.
`blood run app1.main` -> `1`, exit 0. With declared deps, `pkg add` rejects the same cycle.
`blood guide packages` describes deps and per-dependency caps but does not say members are implicitly visible.
Not tested: whether capability limits are also skipped for an undeclared member.

## 3. MEDIUM: short option with `=` keeps the `=` in the value
`@derive(cli.Command)` enum variant `Add { @cli.Command(short: "n", default: "5") num: i64, ... }`.
`./t add -n=-3` (also `-vn=3`) -> exit 2:
```
error: invalid value '=-3' for '--num <NUM>': expected a whole number
```
The error style follows clap, and clap reads `-n=3` as `3`. `-n -3`, `-n-2`-style attached values, `--num=-3` all work.

## 4. LOW: cross-package access to a `priv` fn reports "not bound" with an unrelated suggestion
`priv fn secret()` in `lib1`, call `lib1.secret()` from `app1`; `blood check` -> exit 1:
```
[load] rejected unbound_name: lib1.secret is not bound; did you mean std.crypto.Secret? (app1/main.blood) at app1/main.blood:2:25
```
Expected a privacy error (a `priv` field literal does give `privacy_violation`).

## 5. LOW / to judge
- `add -v -v` (bool flag) is accepted (exit 0), while a repeated `-n 1 -n 2` is rejected (exit 2). clap rejects both.
- `add --help` / `rm` help works, but `t help add` -> `unrecognized subcommand 'help'`, exit 2.
- `blood profile ENTRY --fn work --asm` on an inlined function says `NOT_FOUND`, exit 1, with no hint about inlining. `@inline(never)` makes it appear.
- `cli.run<Tool> { ... }?` with a closure body that uses `?` is refused (`operand of ? is a call that can fail...`). Without the trailing `?` it builds. Probably intended (non-local propagation); not investigated.

## Checked, behaved correctly
- cli: defaults, `--num -3`, `--num=-3`, `--`, hyphen-value tip, missing required arg, unknown flag/subcommand, range errors (u8/i8/i64), count flags, `Vec` repeats, `--help`, `-V`/`--version`, non-UTF-8 argv, duplicate short name rejected at compile time.
- pkg: `add` (unchanged on repeat), `remove`, `why`, `info`, missing-name errors, self-dep, declared cycle (manifest left unchanged), `--frozen` refusing stale or missing heads.
- bench: empty filter and `--samples 0` errors. profile: default, `--alloc`, `--json`, `--asm`: no crashes.

## Not covered (time budget)
Item 4 of the brief (generics, traits, exhaustiveness, loops, interpolation) was not tested.
