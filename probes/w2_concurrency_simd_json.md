# W2 probe: concurrency / SIMD / JSON — Blood v0.0.19

- Binary: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, macOS arm64. All `blood run`/`blood test` wrapped `timeout 15`.
- Method: throwaway package in `mktemp -d`, rewritten per case. Results appended incrementally; see Findings.

## Findings (in progress)

### J1. JSON nesting depth cutoff is exactly 128 (all three APIs agree)
`Value.parse_bytes`, `format_pretty`, `Cursor.skip_value` on `"["*n + "]"*n`:
```
depth n=10 parse=true pretty=true cursor=true
depth n=100 parse=true pretty=true cursor=true
depth n=127 parse=true pretty=true cursor=true
depth n=128 parse=true pretty=true cursor=true
depth n=129 parse=false pretty=false cursor=false
depth n=200 parse=false pretty=false cursor=false
depth n=500 parse=false pretty=false cursor=false
depth n=1000 parse=false pretty=false cursor=false
```
Command `timeout 15 blood run`, exit 0. No crash/stack overflow at 1000 — graceful `Bad`. Undocumented in `blood guide std` (no depth mention); cutoff is 128 inclusive.

### J2. int64/float bounds, `-0`, `1e309` — all correct
```
i64max=9223372036854775807 i64max+1_as_i64=-999 i64min=-9223372036854775808 i64min-1=-999
922808_as_u64=9223372036854775808 neg0_i=0 neg0_f=-0.0 neg0_enc=-0.0 neg0f2=-0.0
1e309=-999.0 enc=-999.0 1e308=1e308 u64max=18446744073709551615 u64max+1=999
```
`9223372036854775808` correctly `Bad` as i64 but valid as u64; `-0` preserves sign in f64 (`-0.0`, re-encodes `-0.0`) and as i64 is `0`; `1e309` is `Bad` (vs `std.num.parse_f64` giving `inf`, W1 F2).

### J3. Trailing garbage, raw NUL/control in strings — correctly rejected
```
trail 1x=-999 '1 2'=-999 '1 '=1 ' 1'=1 '1\n2'=-999
value_trail {}x=BAD '{} {}'=BAD [1]extra=BAD
nul_in_str=BAD   ctrl01_in_str=BAD   escaped_nul_u0000=bytes=1
```
Adjacent whitespace is fine (JSON-legal); raw `0x00`/`0x01` inside a string literal (built via `Bytes.push_byte`, `decode_bytes<str>`) are `Bad`, while escaped `\u0000` decodes to a 1-byte string.

### J4. duplicate keys — `Value` keeps both, `get` returns last
```
dup_obj keys_len=2 vals_len=2 enc={"a":1,"a":2}
dup_get_a=2
```
Matches doc on `std.json.Value` ("duplicates included"). Note typed-struct decode last-wins per W1.

### J5 (checker friction). Named `std.json.Bad { .. }` catch arm rejected as unreachable for parse APIs
`try { Value.parse_bytes(...)? } catch { std.json.Bad { .. } => false, _ => false }` →
`[check] rejected unreachable_catch_arm: this catch arm names a failure the body cannot raise` (exit 1), for `parse_bytes`, `format_pretty`, `Cursor.skip_value` alike. Only `_ => false` compiles. Either the checker proves `Bad` elsewhere or the pattern spelling is wrong for this error; the sigs say `fails { std.json.Bad }`.

### J6. `provide { std.sys.Random }` (bare service) is rejected
```
[check] unsupported construct: provide (proj.main) at src/main.blood:27:15
```
Working form is `provide { std.sys.Random.Live }` (a layer). Bare-name provide presumably only works for bundles/single-service layers per effects guide; task wording suggested the bare service — worth a clearer diagnostic.

### S1/S2. SecureMap (with `provide { std.sys.Random.Live }`) and Map/OrderedMap re-insertion — correct
```
secure len=2 alpha=10 beta=2
secure removed_alpha=10 len=1 contains_alpha=false
secure reinsert len=2 alpha=42
secure100 len=100 mismatches=0
map removed_b=2 len=3 keys=a,c,b   (re-inserted key goes to end)
omap removed_b=2 len=3  omap[0]=a:1 omap[1]=c:3 omap[2]=b:22
```
100-entry SecureMap round-trip (u64 keys) exact; overwrite keeps len. `SecureMap.new` fails with `IoError` sig — with `.Live` it runs; note `get` needs `??` fallback or fail row (used `get_cloned ... ?? 999u64`).

### S3. SIMD valid: unaligned load, load_tail padding, wrapping/saturating arithmetic — correct
```
simd_unaligned3 lane0=3 lane31=34
simd_tail38 lane0=38 lane1=39 lane2=238 lane31=238   (0xEE pad)
simd_tail_at_end lane0=238 lane31=238
simd_wrap_add=44 (200+100 mod 256) wrap_sub=156 sat_add=255 sat_sub=0
simd_reduce_add_splat200=0 (200*32 mod 256)  splat1=32
```
All via `timeout 15 blood run`, exit 0.

### S4. SIMD OOB / zero-length / lane OOB — all clean traps (exit 101), no silent over-read
40-byte buffer, `u8x32` (needs 32 lanes), each case isolated (`timeout 15 blood run`):
```
oob_load  load_slice(at=39):  blood trap: bounds_check in proj:proj.main at src/main.blood:7   EXIT:101
oob_exact load_slice(at=8):   exact8 lane31=39 / after   EXIT:0
zero_len  load_slice(empty,0): blood trap: bounds_check at :8   EXIT:101
zero_tail load_tail(empty,0,0xEE): zero_tail lane0=238 / after   EXIT:0
lane32    lane(v,32):  blood trap: bounds_check: index 32 out of bounds for len 32   EXIT:101
lane999   lane(v,999): blood trap: bounds_check: index 999 out of bounds for len 32  EXIT:101
tail_beyond load_tail(at=41 > len 40): blood trap: requires_violation in std.simd.u8x32.load_tail at std/simd.blood:3  EXIT:101
load_bytes_oob load(at=39): blood trap: bounds_check at :7   EXIT:101
```
`load_tail` is the safe tail API (pads, allows at==len, requires at<=len via runtime `requires`); `load`/`load_slice` never silently read past the slice. Unaligned offset 3 and 5-style loads work (S3).

## Concurrency

### C1. `race` with a hanging branch — fast branch wins, hanging sibling cancelled (PoolTasks) — correct
Minimal repro (`src/main.blood`, throwaway package `entry: "proj.main"`):
```blood
namespace proj
fn slow() -> u64 needs { std.tasks.Tasks } fails { std.tasks.Cancelled } { std.tasks.sleep(std.time.seconds(30))?; 111u64 }
fn fast() -> u64 { 42u64 }
// in main, inside provide { std.tasks.PoolTasks }:
let r = try { race { slow()?, fast() } } catch { _ => 999u64 }
```
Command / output:
```
$ timeout 15 blood run
before
race_hang_result=42
after
EXIT:0
```
Returns immediately; the 30s `sleep` sibling does not block the result (PoolTasks width ≥ 2 presumably).

### C2. `race` where the fast branch fails — race fails at once, slow sibling cancelled — correct per guide, worth knowing
```blood
@derive(Copy) pub struct Boom { n: u64 }
fn failer() -> u64 fails { Boom } { fail Boom { n: 7u64 } }
fn slow_ok() -> u64 needs { std.tasks.Tasks } fails { std.tasks.Cancelled } { std.tasks.sleep(std.time.seconds(2))?; 111u64 }
// let r = try { race { failer()?, slow_ok()? } } catch { Boom { .. } => 555u64, _ => 999u64 }
```
```
$ timeout 15 blood run
before
race_fastfail_result=555
after
EXIT:0
```
`race` is first-completion-wins including failures (guide: "first value or typed failure, cancels siblings"); use `race_ok` if a fast failure should not poison slower successes. No hang.

### C3. `with_timeout` around `race` of two hanging branches — correct
```blood
let r = try { with_timeout(std.time.seconds(1)) { race { slow()?, slow()? } } } catch { std.tasks.Timeout { .. } => 777u64, _ => 999u64 }
```
```
$ timeout 15 blood run
before
race_both_hang_timeout=777
after
EXIT:0
```

### C4 (bug-class). Deterministic fibers hang forever under native `blood run` — checker accepts, runtime never returns
Repros (each `provide { std.tasks.Tasks.Deterministic, std.tasks.SimClock }` in `main`):
1. `with_timeout(1s) { slow()? }` (sleep 30s) then `race { slow()?, 42u64 }`:
   ```
   $ timeout 15 blood run
   before
   EXIT:124
   ```
   Hangs at the first statement; neither Timeout nor race fires.
2. `det_race_only`: `race { slow()?, 42u64 }` alone (same shape that returns `42` instantly on PoolTasks, C1):
   ```
   $ timeout 15 blood run
   before
   EXIT:124
   ```
3. `det_fork_sleep`: `scope { let t = fork { slow() ?? 999u64 }; let r = Task.join_ok(move t) }`:
   ```
   $ timeout 15 blood run
   before
   EXIT:124
   ```
Root-cause evidence from stdlib source (`blood show std.tasks.Tasks.Deterministic`): "Pure deterministic seeded scheduler layer; **runs in the BIR VM** with `TestPurity.Pure`, each fork a fiber"; `SimClock.sleep` parks "the fiber on the VM's clock". The testing guide says fiber tests need `--engine vm`, and `blood run --engine vm` is not a thing (`unknown flag '--engine'`, exit 2 — `blood run` usage lists only `--dev/--release/--symbols/--target`). So native `blood run` with a VM-only layer is accepted by `check` and then hangs with no diagnostic instead of refusing. Either `blood run`/`check` should reject `Tasks.Deterministic` outside the VM engine, or run should dispatch to VM. Severity: silent infinite hang in a plausible user program (guide presents Deterministic+SimClock as the way to get virtual time, without saying `run` can't do it).

### C5 (checker friction, runtime behaviour unverified). `Channel.close` waking a blocked `recv`, and `with_timeout` around blocked `Channel.send` on a full bounded channel — could not get past `check` in budget
Attempts (each `timeout 15 blood run`, exit 1 at check, never ran):
- Close-wakes-recv (`fork { do_recv(ch) }`, sleep, `Channel.close(ch)`, `Task.join`): first `unhandled_failure: proj.do_recv raises std.sync.ChannelClosed` at the `fork` site (fix: `do_recv(ch) ?? 999u64` inside fork — `?` in fork arms is rejected per W1). After adding `??`, next: `linear_not_consumed: linear value t must be consumed before scope exit` pointing at an intervening `out(...)?` — the `?` early-return path after `fork` makes the checker demand consumption on that path too, so the obvious close-then-join shape needs restructuring (join before any `?`, or `??` on every fallible call). Time ran out before a compiling shape was found; **whether `close` wakes a blocked `recv` at runtime is therefore untested here** (guide says it does: "`Channel.close(ch)` wakes waiters").
- `with_timeout(1s)` around `blocked_send` on a cap-1 channel pre-filled with `try_send(1u64)`: first `unhandled_failure: ChannelClosed` at the `with_timeout` call; after `blocked_send(...) ?? 999u64`, `[check] rejected unreachable_catch_arm` for the `std.tasks.Timeout { .. }` arm (same class as J5 — checker claims `with_timeout` body cannot raise `Timeout` once the inner failure is `??`-handled). After removing the named arm, a spurious `unsupported generics (proj.blocked_send)` appeared at the `ch.send(v)` site when the helper's return type was changed. **Runtime behaviour (expected hang per guide: cancellation "doesn't wake `Channel.send`") is unverified** — consistent with W1 F1's verified `with_timeout`-around-blocked-`recv` hang, but not independently confirmed for `send`.

### C6 (checker friction). `sleep` in `main` needs a `fails` row or `??`/try handling even with no real cancellation expected
`std.tasks.sleep(...)` as a bare statement in `main` (fails `{ IoError }`) → `unhandled_failure: std.tasks.sleep raises std.tasks.Cancelled` (exit 1). Same for the fork/close shape above. Minor; the diagnostics are good, but `main` bodies must use `try { sleep(...)? } catch { _ => 0u64 }` or similar.

## Untested (budget exhausted — do not treat as passing)

- `Mutex` contention under `--tsan`: test file was planned (PoolTasks, 4 forks × 250 `Mutex.with` increments, assert exact total) but never written/run. W1 verified pooled Mutex counting and a TSan-clean pool suite; contention-specific TSan under this probe is **unverified**.
- Deterministic fibers under the intended path (`blood test --engine vm` with `Tasks.Deterministic` + `SimClock`): never run — only the native-`run` hang (C4) is verified. Whether virtual time advances correctly in VM tests is untested here.
- `Channel.close` waking blocked `recv` at runtime, and `with_timeout` around blocked `Channel.send` (full bounded channel): blocked at `check` (C5); runtime semantics unverified.
- `Map`/`OrderedMap`/`SecureMap` mutation **during** iteration (`for_each` closure inserting/removing, `for k in m.keys_view()` with `m.insert` in body): never got a compiling probe; only re-insertion-after-removal order was verified (S1/S2). Borrow checker may reject these correctly, but that is unconfirmed, as is any runtime corruption if accepted.
- `std.simd.u8x32.store`/`store_slice` near end-of-slice: `store_slice(v, mut dst.view_of(), 5u64)` → `cannot_mutate_immutable_borrow`; `mut dst.slice_mut(...)` → `convention_mismatch` then `[lower] unsupported ownership` — no compiling store probe in budget. Load-side OOB is fully verified (S4); store-side OOB traps are **untested**.
- `std.json.decode_value_bytes(bytes, max_depth)` explicit-depth behaviour, `Cursor.next_doc` and typed-struct decode of deeply nested values (cutoff verified only for `Value.parse_bytes`/`format_pretty`/`Cursor.skip_value`, J1).
- SecureMap hash-flooding resistance vs `Map` with adversarial keys (only correctness round-trips verified, S1/S2).

## Summary

No crashes, stack overflows, silent over-reads, or wrong numeric results were observed in any executed probe: JSON depth/bounds/trailing/NUL handling, SecureMap/Map ordering, and SIMD arithmetic/OOB traps are all correct and mostly graceful (`Bad`/trap, exit 0/101). The one real defect class is **C4: deterministic (VM-only) fibers silently hang under native `blood run`** instead of being refused at check/run time. The rest is checker friction that repeatedly blocks the obvious spelling of correct programs (J5 named-`Bad` catch arms, C5 linear-`Task` consumption across `?` paths and `Timeout` reachability, C6 `sleep` fails row) and undocumented constants (J1: JSON depth 128).


