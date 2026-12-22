# W6 probe: `@overflow(wrap)` vs C on Collatz, and Blood `u8x32` vs explicit NEON

Follow-up to [w5_blood_codegen_vs_c.md](w5_blood_codegen_vs_c.md) B1/B2 only. Machine: Apple M4, macOS arm64. `blood 0.0.19`, Apple clang 21.0.0. Builds: Blood `blood build --opt 3 --lto full`; C `clang -O3 -mcpu=native`. All sources/binaries in a `mktemp -d` dir; every run wrapped in `timeout 30`. Timing: median of 5 runs, interleaved round-robin (C, Blood, Blood-wrap per round for B1; Blood, NEON per round for B2), wall via Python `perf_counter` around the child. Outputs verified identical to w5 before timing (`collatz_sum=1242695900`, `comma_count=1310720`).

## Verdict

Yes on both counts, in opposite directions: `@overflow(wrap)` essentially closes the Collatz gap (parity with C within noise, ~1.6–1.9× faster than plain Blood in every paired round), while explicit NEON reverses the SIMD result — hand-written `uint8x16_t` C is 1.47× faster than Blood `std.simd.u8x32` on the same buffer, erasing w5's 1.5× Blood win over auto-vectorized scalar C.

## Results

| Workload | Output (identical) | C median | Blood median | Blood+wrap median | Ratio |
|---|---|---|---|---|---|
| 1. Collatz 20× 1..500k | `collatz_sum=1242695900` | C 2922 ms | plain 5714 ms | wrap 3070 ms | C 1.96× plain; C 0.95× wrap (parity) |
| 2. `','` count, 32 MiB ×10 | `comma_count=1310720` | NEON 59.8 ms | `u8x32` 87.6 ms | — | NEON 1.47× Blood |

Run-by-run walls (ms), in round order:

- B1 C: [13110, 2397, 2982, 2857, 2922] (min 2397); Blood plain: [6580, 5714, 5833, 5028, 4372] (min 4372); Blood wrap: [4035, 3682, 2590, 3070, 2311] (min 2311).
- B1 paired plain/wrap ratios per round: 1.63, 1.55, 2.25, 1.64, 1.89 — wrap won all 5 rounds. Paired C/wrap ratios: 3.25 (first-round outlier), 0.65, 1.15, 0.93, 1.26 — i.e. wrap ≈ C, alternating wins. Median-of-medians C/wrap = 0.95.
- B2 Blood `u8x32`: [87.6, 102.1, 85.6, 99.4, 81.5]; explicit NEON: [135.1, 59.8, 106.4, 56.9, 55.9]. Minima (55.9 vs 81.5 ms) give the same 1.46× NEON margin as the medians.

Throughput (1,242,695,900 Collatz steps; 320 MiB scanned + 32 MiB fill per B2 process):

- B1: C 425M steps/s, Blood plain 217M steps/s, Blood wrap 405M steps/s.
- B2: NEON 5.35 GiB/s scanned, Blood `u8x32` 3.65 GiB/s (each includes its own fill, outside the repeated scan core).

Binary size: `coll_c` 33,432 B; Blood plain 118,198 B; Blood wrap 118,198 B (identical size — wrap changes check instructions, not code size); `neon_c` 33,512 B; Blood SIMD 134,790 B. Peak RSS (B2 only, clean per-child `wait4`): Blood 33.7 MiB, NEON 33.7 MiB.

Compile time (single timed build): C 0.24 s (Collatz) / 0.70 s (NEON); Blood 3.27 s (plain) / 3.59 s (wrap) / 2.63 s (SIMD).

## Code summary

### B1a. Collatz, plain vs `@overflow(wrap)` (only difference: the attribute line on `main`)

Blood (from w5, verbatim loop): `for r in 0..20u64 { for n in 1..=500000u64 { let x = n; while x != 1u64 { if x % 2u64 == 0u64 { x = x / 2u64 } else { x = 3u64 * x + 1u64 }; total = total + 1u64 } } }`. The wrap variant is the identical body with `@overflow(wrap)` directly above `pub fn main()`. C baseline is the identical loop in `uint64_t` (`clang -O3 -mcpu=native`). Effect: removing the per-iteration overflow checks on `3*x+1`, `total+1` (and loop arithmetic) takes Blood from 1.96× behind C to parity (C/wrap 0.95× by median-of-medians, 1.15× by median paired ratio — both within this session's noise, see Caveats). This confirms w5's hypothesis: the B1 deficit was overflow-check overhead, not general codegen quality. Caveat on semantics: wrap only matches C where values would overflow; Collatz values here never overflow, so no output difference is expected or seen.

### B1b. (reference) w5 numbers

w5 (uncontended): C 2088 ms, Blood plain 2881 ms (C 1.38×). This session's absolute times are inflated (see Caveats); the within-session paired comparisons are the reliable signal.

### B2. Explicit NEON vs Blood `std.simd.u8x32`, same 32 MiB buffer

Both fill 32 MiB with `b=7; b+=31` (wrapping), giving exactly 131,072 commas per pass, and count over 10 passes. Blood side is w5's arithmetic equality (no `eq` intrinsic for `u8x32`): `nz = sat_add(sat_sub(v,needle), sat_sub(needle,v))`, `eq = sat_sub(one, min(nz,one))`, `total += reduce_add(eq)` per 32-byte vector (fill helper carries its own `@overflow(wrap)`; `main` is unannotated, matching w5). C side is explicit NEON, 2× unrolled on `uint8x16_t`:

```c
uint8x16_t v0 = vld1q_u8(buf + i), v1 = vld1q_u8(buf + i + 16);
uint8x16_t e0 = vandq_u8(vceqq_u8(v0, needle), one);
uint8x16_t e1 = vandq_u8(vceqq_u8(v1, needle), one);
cnt0 += vaddvq_u8(e0); cnt1 += vaddvq_u8(e1);
```

`llvm-objdump -d` on `neon_c` confirms real NEON in the hot loop (`cmeq.16b` ×2, `addv.8b/8h` reductions), not scalarization. NEON wins 1.47×: one `cmeq`+`and`+`addv` chain per 16 bytes with a true compare intrinsic beats Blood's 5-op saturating-arithmetic equality sequence per 32 bytes, despite processing half-width vectors. Against w5's auto-vectorized scalar C (112.4 ms), Blood `u8x32` still wins (87.6 ms here) — the w5 win was over auto-vectorization, not over hand-written NEON.

## Caveats

- This session ran under heavy machine contention (load average ~36 from parallel probes/builds on the same M4): absolute times are inflated vs w5 (C Collatz 2922 vs 2088 ms) and individual rounds spike (one 13.1 s C round). Conclusions rest on interleaved/paired rounds and minima, which agree with the medians; treat the Collatz C-vs-wrap result as "parity within noise", not a precise ratio.
- Single machine (M4), single build configuration each. B2 RSS was measured once per binary (clean `wait4`); B1 RSS not re-measured (w5: 1.7 MiB both sides).
- The Blood B2 fill (`Vec.push` loop) differs mechanically from C's `malloc`+indexed fill, but fill is outside the repeated core in both and identical in values/counts.
