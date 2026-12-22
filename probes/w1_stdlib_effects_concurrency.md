# W1 probe: stdlib / effects / concurrency — Blood v0.0.19

- Binary: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, macOS arm64.
- Method: throwaway package in `mktemp -d` (`/var/folders/41/1f90pdjd2kvcsbgbb6k_rqsc0000gn/T/tmp.q6SFAvfASm/proj`), `blood check` / `timeout 30 blood run` / `timeout 30 blood test` / `timeout 60 blood test --tsan -k pool`. No repo files outside this report were modified.
- Scope: `std.json`, `std.text` UTF-8, `std.num`, `std.bytes`, `Map`/`OrderedMap`/`SecureMap`, `defer`/`errdefer`, `MemFs`/`Clock.Test`/`Env.Test`/`Stdio.Capture`, tasks/`fork`/`race_ok`/`with_timeout`/channels/`Mutex`/`Atomic`.

## Findings (bugs / wrong results)

### F1. `with_timeout` hangs forever around a blocked `Channel.recv` — timeout never fires

The concurrency guide says cancellation "doesn't wake `Channel.recv` … (use `_timeout`)" and `with_timeout` "needs concurrent `Tasks` to cancel blocked work". In practice `with_timeout` around a blocked recv does not fail with `Timeout` at all: it hangs until externally killed. A timeout construct that silently hangs is a trap even if documented as a limitation — nothing at the call site warns.

Minimal repro (`main.blood` in scratch package):

```blood
namespace proj
fn slow_recv(ch: std.sync.Channel<u64>) -> u64 needs { std.tasks.Tasks } fails { std.sync.ChannelClosed } {
    ch.recv()?
}
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError, std.sync.ChannelClosed } {
    provide { std.tasks.PoolTasks } {
        let ch = std.sync.Channel.new<u64>(1)
        defer std.sync.Channel.release(move ch)
        let r = try { with_timeout(std.time.seconds(1)) { slow_recv(ch)? } } catch { std.tasks.Timeout { .. } => 77u64, _ => ? }
        std.sys.Stdio.write_out("timeout_result=${r}\n")?
    }
}
```

Command / output:

```
$ blood check        # ok: check, exit 0
$ timeout 10 blood run
run_exit:124         # killed by timeout(1); no output, "timeout_result=" never printed
```

Contrast: the identical shape around `std.tasks.sleep(std.time.seconds(30))` returns the `Timeout` arm within ~1s (see Passing, `with_timeout_sleep_pool`). Note also the checker dance this repro needed: a `std.sync.ChannelClosed` catch arm is rejected as `unreachable_catch_arm`, yet removing it makes `_ => ?` demand `ChannelClosed` in main's `fails` row — the two diagnostics disagree about whether that failure is reachable through `with_timeout`.

### F2. `std.num.parse_f64("1e999")` returns `inf` instead of failing; inconsistent with `std.json`

```blood
let pf = std.num.parse_f64("1e999") ?? -99.0   // => inf  (fallback NOT taken)
let f1 = std.json.decode<f64>("1e999") ?? -1.0 // => BAD (fallback taken)
```

Observed (probe2 run, exit 0):

```
parse_f64_overflow=inf
f64_1e999=-1.0
```

Overflow to infinity is defensible for a float parser, but silently succeeding while the JSON decoder rejects the same literal makes cross-library behavior unpredictable; at minimum it deserves a documented/tested stance. `parse_f64("1e-999")` gave `0.0` (underflow, no failure) in JSON too.

### F3. Lone UTF-16 surrogates in JSON strings are silently replaced with U+FFFD

```blood
std.json.decode<str>("\"\\uD83D\"")          // lone high surrogate
std.json.decode<str>("\"\\uDE00\"")          // lone low surrogate
std.json.decode<str>("\"\\uD83D\\u0041\"")   // high surrogate + 'A'
```

Observed (probe1 run, exit 0):

```
lone_high=� bytes=3
lone_low=� bytes=3
high_plus_A=�A bytes=4
```

All three decode "successfully" to U+FFFD (3 bytes) instead of failing `std.json.Bad`. Valid pairs work (`surrogate_pair=😀 bytes=4`), and `std.text.from_utf8_slice` correctly rejects surrogate/overlong byte sequences (see Passing) — so the leniency is specific to the JSON `\u` escape path. Data read from untrusted JSON is silently corrupted rather than rejected.

### F4. `std.json.format_pretty` rejects 5000-deep nesting with `Bad` — depth limit is undocumented

A generated 5000-level `[[[[…]]]]` string (built via `Bytes.push_str` loop) passed to `format_pretty` returned the `Bad` fallback (`len=3 head=BAD`), exit 0, no crash/stack overflow — graceful. But no depth limit is documented, and where the cutoff sits (100? 1000?) was not established before time ran out: the follow-up depth-100 probe was bundled with a `SecureMap` case that failed wiring (F6), so depth-100 behavior is unverified. Worth pinning the limit in docs/tests.

### F5. `std.num.parse_u64("+42")` accepts a leading `+`

Observed (probe2, exit 0): `parse_u64_plus=42`, while `" 42"` is rejected (`parse_u64_space=999` fallback), overflow rejected, empty rejected. Accepting `+` is unusual for a strict decimal parser and inconsistent with the JSON number grammar (JSON probe: `leading_zero`, `trailing_garbage`, `neg_to_u64`, `i64under` all correctly `Bad`). Minor, but flagging because parsers disagree across stdlib.

### F6. `std.SecureMap.new` requires a `std.sys.Random` service that the std guide doesn't mention

```blood
let sm = std.SecureMap.new<str, u64>()
```

Rejected at check time (exit 1):

```
[check] rejected service_wiring: this call needs `std.sys.Random`, which the enclosing definition does not hold
  --> main.blood:11:14
   hint: add `needs { std.sys.Random }` after the return type, or wire it at a root with `provide { std.sys.Random }`
```

The error is helpful, but `blood guide std` lists `SecureMap` only via the traps guide ("hostile keys can make them crawl: use `std.SecureMap`") with no mention that constructing one needs `std.sys.Random` provided — in a test, which layer seeds it matters for reproducibility. SecureMap behavior itself is untested (see Untested).

### Minor/expected-but-noted

- Duplicate JSON object keys: last wins, silently. `{"a":1,"a":2}` → `len=1, val=2`. Common behavior, noted for completeness.
- `OrderedMap` has no `keys_view` and no `lookup` (both rejected `dot_call`); order can only be observed via `for_each`/`get_cloned`. Guide lists get/get_cloned/get_view/for_each, so this is by design, but it makes order assertions awkward.

## Passing (verified correct)

### JSON (probe1/probe2, `blood run` exit 0)

```
surrogate_pair=😀 bytes=4
e_acute=é bytes=2
nul_escape=bytes=1 empty=false
bad_hex=BAD            bad_escape_x=BAD
u64max=18446744073709551615   u64maxplus1=999 (Bad)
neg_to_u64=999 (Bad)   i64under=999 (Bad)
leading_zero=999 (Bad) trailing_garbage=999 (Bad) empty_input=999 (Bad)
tru_sentinel_true=true  (i.e. Bad fallback taken; no partial parse)
trailing_comma_vec_len=0 (Bad fallback; "[1,]" rejected)
nan_literal=-99.0 (Bad)  inf_literal=-99.0 (Bad)  single_quotes=BAD
invalid_utf8_in_json_string=BAD bytes=3
encode_ctrl="a\"b\\c\nd"   (escapes correct)
```

Big-int boundaries, malformed inputs, control escapes, invalid UTF-8 bytes via `decode_bytes` — all clean, no crashes.

### UTF-8 / text / num / Map / OrderedMap (probe2, exit 0)

```
utf8_chars_count=4 bytelen=8        ("aé😀b": 4 chars, 8 bytes)
boundary_1=true  boundary_2=false  floor_2=1  floor_4=3
from_utf8_invalid=BAD  from_utf8_overlong=BAD  from_utf8_surrogate_bytes=BAD
parse_u64_space=999  parse_u64_overflow=999  parse_u64_empty=999  parse_i64_negzero=0
map_overwrite_len=2  map_overwrite_val=3  map_keys_after_overwrite=a,b
map_keys_after_remove_reinsert=b,a len=2
orderedmap_after_remove_b=a=1 b=999 c=3 len=2
```

Slicing at a non-boundary traps cleanly instead of corrupting (isolated run):

```
$ timeout 30 blood run   # let bad: view str = s[0..1]  on "éx", after printing "before"
before
blood trap: utf8_boundary in proj:proj.main at main.blood:5
hint: slice at a character boundary (`s.get_view`, ...)
run_exit:101
```

### defer / errdefer (test suite, all pass)

`timeout 30 blood test` → `ok listed=0 picked=15 executed=12 passed=15 failed=0 refused=0`, exit 0. Verified:

- `defer_on_question_fail`: on `inner_fail()?` early return from `defer_on_fail`, log is exactly `["e1", "d2", "d1"]` — `errdefer` runs, defers run in reverse registration order.
- `defer_on_ok_no_errdefer`: success path runs only `defer` (`["d1"]`), `errdefer` skipped.
- `defer_on_explicit_return`: `return 9u64` runs the defer.

### Effects isolation (same suite)

- `MemFs`: write+read works inside `provide { std.sys.MemFs }`; a second `provide` in the same test and a separate test both see `exists("a.txt") == false`. No state bleeding.
- `Clock.Test`: fresh `reading() == 0`, `advance(nanos(100))` → `100`, second provide resets to `0`.
- `Stdio.Capture`: `write_out("hello")` readable via `CaptureControl.stdout_text()`; fresh provide starts empty; `feed_text("in")` + `read_in` returns 2 bytes. No cross-provide leakage.
- `Env.Test`: unset var is `None`. (Control setters not exercised — see Untested.)

### Concurrency (same suite; `timeout 60 blood test --tsan -k pool` → `passed=7`, exit 0)

- `fork_join_pool`: `Task.join_ok` returns 42.
- `atomic_counter_pool`: 4 forked tasks × 1000 `fetch_add(SeqCst)` = exactly 4000.
- `mutex_counter_pool`: 2 tasks × 500 `Mutex.with` increments = exactly 1000.
- `par_map_order_pool`: 50 items, output order preserved (`out[49] == 98`).
- `with_timeout_sleep_pool`: `with_timeout(1s)` around 30s `sleep` → `Timeout` arm (77) within the test timeout. (Contrast F1 for blocked recv.)
- `race_ok_first_success_pool`: `race_ok { slow1()?, 2u64 }` → `2` (fast success wins; slow arm's `Cancelled` doesn't poison the result).
- `channel_send_recv_pool`: bounded channel, forked sender (`try_send` ×2 + `close`), main receives 11 then 22 in FIFO order, `Channel.release` consumes the handle.
- No TSan reports on the pooled tests.
- `Mutex` re-entry traps, does not deadlock (isolated run, exit 101):

```
before
blood blame: caller std.sync.mutex_lock_slow_inner#e6829bdf2676 (expr 6)
blood trap: requires_violation in std.sync.mutex_trap_deadlock at std/sync/mutex.blood:2
run_exit:101
```

## Untested (ran out of budget)

- `std.SecureMap` runtime behavior (blocked by F6 wiring; never got a run).
- JSON nesting depth cutoff between 100 and 5000 (F4); `decode` of deeply nested *typed* values (only `format_pretty` probed); `std.json.Value`/`Cursor` APIs; `encode_pretty_into` output limits (`max_output`).
- `SimDisk` effect (named in task; never reached — `blood guide std`/`effects` don't surface an obvious handle in the time available).
- `Env.TestControl` setters, `Clock.Test` `sleep`/`set_step`/`reset` semantics, `Stdio.Capture` stderr/`feed` interleavings, `TempDir`.
- `std.simd` (only mentioned in perf guide; no API exercised), `std.bytes` `slice_mut` out-of-bounds trap, `push_u*_le/be` round-trips.
- `defer` on trap paths (guide says traps skip defers — not re-verified), `defer` that itself fails during unwinding, `errdefer` in layers (`layer` cleanup registration).
- Concurrency: deterministic fibers (`Tasks.Deterministic`/`SimClock`), `race` (non-ok) sibling-cancellation side effects, `all {}` failure cancellation, blocked `Channel.send` under `with_timeout` (expected same hang class as F1, unverified), `Semaphore`/`Latch`/`WaitFlag`, `scope(max_concurrency=…)` slot starvation, `par_for_chunks_mut` with `chunk_len == 0` (guide says traps), `CancelSource` wakeups.
- Hash-flooding resistance: `Map` vs `SecureMap` with colliding keys (guide warns `Map` is unseeded).
- `blood test --fuzz` / seeded replay on the probe suite.

## Notes on method

Several checker frictions were hit repeatedly and are worth knowing even though most are by design: linear values (`Mutex`, `Channel`, `Task`) must be consumed on *every* exit path including `?`-returns, which forces `??` fallbacks or `defer release(...)` patterns (see F1 repro); `?` is rejected inside `fork` arms (`jump_out_of_defer`), so forked bodies need helper fns or `try_send`. No crashes, stack overflows, or sanitizer findings were observed in any probe; every failure above is a wrong-result, a documented-but-silent hang, or a docs/wiring gap.

