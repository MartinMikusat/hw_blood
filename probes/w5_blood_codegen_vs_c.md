# W5 probe: Blood v0.0.19 codegen vs C — general compiled code

- Machine: Apple M4, macOS arm64. `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, Apple clang 21.0.0.
- Builds: Blood `blood build --opt 3 --lto full`; C `clang -O3 -mcpu=native`. All sources and binaries in a `mktemp -d` dir; every run wrapped in `timeout 30`.
- Timing: median of 5 runs, wall clock via Python `perf_counter` around the child process (includes ~1–3 ms exec overhead, same for both). Peak RSS from `getrusage(RUSAGE_CHILDREN).ru_maxrss` (bytes on macOS; an initial `/usr/bin/time -l` pass under a `timeout` wrapper measured the wrapper, not the child, and was discarded).
- Each workload repeats its core loop several times inside one process so the median is well above timer noise; buffer/data generation happens once, outside the repeated core, in both implementations equally.

## Verdict

"Stupidly fast" holds for explicit SIMD (Blood wins, 1.5×), but not for general scalar code: the tight integer loop is 1.38× slower than C and JSON parsing is 2.4× slower than a hand-written C field scanner. Output checksums match exactly on all three workloads.

## Results

| Workload | Output (identical) | C median | Blood median | Ratio | C RSS | Blood RSS |
|---|---|---|---|---|---|---|
| 1. Collatz sum, 20× 1..500k | `collatz_sum=1242695900` | 2088 ms | 2881 ms | C 1.38× faster | 1.7 MiB | 1.7 MiB |
| 2. `','` count, 32 MiB ×10 scans | `comma_count=1310720` | 112.4 ms | 74.9 ms | Blood 1.50× faster | 33.7 MiB | 33.8 MiB |
| 3. NDJSON sum, 2 MiB ×5 parses | `json_sum=251940600 lines=100880 bytes=2097156` | 30.1 ms | 71.8 ms | C 2.39× faster | 3.7 MiB | 3.8 MiB |

Run-by-run walls (ms): B1 C [2088, 2110, 2129, 2059, 1990], Blood [3075, 2867, 2705, 2881, 2903]; B2 C [109, 122, 114, 112, 112], Blood [75, 74, 75, 77, 75]; B3 C [31, 30, 29, 31, 30], Blood [74, 74, 72, 64, 70].

Effective throughput (includes each side's data generation, which is outside the repeated core):

- B1: 1,242,695,900 Collatz steps — C 595M steps/s, Blood 431M steps/s.
- B2: 352 MiB touched (32 MiB fill + 320 MiB scanned) — C 3.13 GiB/s, Blood 4.70 GiB/s.
- B3: 10.49 MB parsed (5 × 2,097,156 B) — C 348 MB/s, Blood 146 MB/s.

Binary size (as built; `strip` changed nothing material, ±16 B — no debug info is emitted by default):

| | B1 | B2 | B3 |
|---|---|---|---|
| C stripped | 33,432 B | 33,528 B | 33,576 B |
| Blood stripped | 118,211 B | 134,787 B | 184,531 B |

Blood binaries are 3.5–5.5× larger: a fixed runtime is statically linked into every binary, and B3 additionally pulls in the JSON parser.

Compile time (single timed build each, `/usr/bin/time -p` real; Blood figures are first builds in a cold package dir):

| | B1 | B2 | B3 |
|---|---|---|---|
| C (`clang -O3 -mcpu=native`) | 0.23 s | 0.33 s | 0.20 s |
| Blood (`--opt 3 --lto full`) | 1.95 s | 3.90 s | 3.64 s |

Blood codegen is roughly 10–18× slower to compile than clang on these toy programs. Part of the Blood time is package sync/check overhead that a single-file C compile does not have; the gap is still an order of magnitude.

## Workloads (minimal code summary)

All three print one line; the strings above matched byte-for-byte between implementations (verified in a single run before benchmarking, and the output of every timed run was identical).

### B1. Tight integer loop (Collatz)

Blood: `for r in 0..20u64 { for n in 1..=500000u64 { let x = n; while x != 1u64 { if x % 2u64 == 0u64 { x = x / 2u64 } else { x = 3u64 * x + 1u64 }; total = total + 1u64 } } }`, printed via `Stdio.write_out("collatz_sum=$total\n")`. C: the identical loop in `uint64_t`. Blood trails by 38% — consistent with the perf guide's statement that release builds retain overflow checks (the guide explicitly tells users to compare against `rustc -O -C overflow-checks=yes` on that basis), plus a runtime `%`/division per step in both. No `@overflow(wrap)` was used, matching C's wrap-anyway `uint64_t` semantics only by luck of range (values here never overflow).

### B2. SIMD byte scan

Both fill a 32 MiB buffer with the same deterministic pattern (`b = 7; b += 31` wrapping, so `','` occurs exactly 131,072 times per pass) and count `','` over 10 passes.

Blood (`std.simd.u8x32`): there is no equality/compare intrinsic for `u8x32` (no `eq`/`eq_mask` in the namespace; `==` dispatches through `std.Eq` to `bool`), so equality is computed arithmetically per 32-byte vector:

```blood
let v = std.simd.u8x32.load_slice(buf, i)
let nz = std.simd.u8x32.sat_add(std.simd.u8x32.sat_sub(v, needle), std.simd.u8x32.sat_sub(needle, v))
let eq = std.simd.u8x32.sat_sub(one, std.simd.u8x32.min(nz, one))  // 1 where equal, else 0
total = total + std.simd.u8x32.reduce_add(eq).to_u64()
```

C: plain scalar loop `cnt += (buf[i]==',')`, relying on `-O3 -mcpu=native` auto-vectorization to NEON. Blood's explicit 32-byte vectors beat clang's auto-vectorized reduction loop by 1.5× on this machine — the one clear win. (A hand-written NEON C version might close the gap; the C side here is the "just write the loop" baseline the task specified.)

### B3. JSON parse and sum

Both generate the same 2 MiB NDJSON buffer in memory (`{"id":<i>,"v":<(i*37)%1000>}\n`, 100,880 lines, 2,097,156 bytes) and sum the `v` field over 5 full parses.

Blood: per line, `std.json.Value.parse_bytes(buf.view_range(at, end))?`, then `doc.get_view("v")` → `as_i64()`. (Note: `buf[at..end]` is rejected — `parse_bytes` wants `[u8]`, and a `Bytes` slice needs `view_range`.)

C: no JSON library is linked; a ~15-line single-pass scanner finds `"v":` and accumulates the integer digits. This asymmetry matters: the C side is a specialized field extractor, not a general JSON parser — it does no validation, no allocation, and no DOM. Blood parses every value into a `Value` tree per line. The 2.4× gap is therefore "general-purpose stdlib JSON vs hand-rolled scanner", not "Blood parser vs C parser" (there is no standard C JSON parser to compare against). RSS is a wash (3.8 vs 3.7 MiB): the DOM is tiny per line and freed continuously.

## Caveats

- Single machine (M4), single build configuration each, toy-sized programs. No PGO, no `--dev`, no debug info.
- B1's Blood deficit plausibly shrinks with `@overflow(wrap)` on `main`, but that changes semantics vs C only where overflow would trap; it was not tried (budget).
- B2's C baseline is auto-vectorization, not explicit NEON intrinsics; against explicit NEON the Blood margin would likely shrink or vanish.
- B3 compares a full JSON parser against a field scanner (see above); treat the 2.4× as an upper bound on parser overhead, not a like-for-like parser shootout.
- Compile times are single samples; Blood's include package sync and typecheck, C's do not.
