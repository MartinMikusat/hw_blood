# Odin vs Blood vs Baseline CLI Benchmark Results

Built with `./build_all.sh` (`asgard` channel `hw-odin`, `-o:speed -no-bounds-check -disable-assert`) on Apple M4 (10-core: 4 P + 6 E, macOS arm64) at commit `3f4ea81`. All **29/29 parity checks** (`MATCH` against both Blood and system baselines), **8/8 `--no-fast` checks**, and **126/126 adversarial edge + review-regression checks** (42 cases × 3 compilers) passed.

## Timed Suite (`suite_odin.py --runs 5`; median ms and peak RSS)

| Stage | Case | Parity | Odin (ms) | Blood (ms) | Base (ms) | Odin RSS | Blood RSS | Base RSS | vs Blood | vs Base |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Stage 1 (odu) | --json total_bytes | MATCH | 196.7 | 235.6 | 1715.1 | 3.5 MiB | 9.1 MiB | 2.2 MiB | 1.20× | 8.72× |
| Stage 1 (odu) | --no-tui | MATCH | 265.6 | 391.3 | 2503.7 | 3.5 MiB | 9.1 MiB | 2.2 MiB | 1.47× | 9.43× |
| Stage 1 (odu) | --readdir --no-tui | MATCH | 336.7 | 364.5 | 2744.9 | 3.0 MiB | 9.1 MiB | 2.2 MiB | 1.08× | 8.15× |
| Stage 2 (ojq) | select+obj | MATCH | 27.6 | 57.1 | 713.9 | 3.5 MiB | 3.1 MiB | 3.1 MiB | 2.07× | 25.90× |
| Stage 2 (ojq) | -s length | MATCH | 17.5 | 36.7 | 477.3 | 2.2 MiB | 2.9 MiB | 217.3 MiB | 2.10× | 27.27× |
| Stage 2 (ojq) | group_by | MATCH | 19.4 | 1279.3 | 1167.7 | 2.3 MiB | 870.5 MiB | 232.2 MiB | 65.96× | 60.20× |
| Stage 2 (ojq) | \|= update | MATCH | 36.6 | 303.1 | 2202.0 | 3.6 MiB | 3.3 MiB | 3.2 MiB | 8.29× | 60.24× |
| Stage 3 (oawk) | sum col3 | MATCH | 19.9 | 31.2 | 443.4 | 2.2 MiB | 2.9 MiB | 1.3 MiB | 1.57× | 22.28× |
| Stage 3 (oawk) | gsub | MATCH | 26.5 | 122.6 | 636.7 | 3.4 MiB | 3.0 MiB | 1.4 MiB | 4.64× | 24.07× |
| Stage 3 (oawk) | filter+count | MATCH | 20.5 | 31.9 | 441.9 | 2.3 MiB | 2.9 MiB | 1.3 MiB | 1.56× | 21.57× |
| Stage 3 (oawk) | freq map | MATCH | 26.1 | 37.7 | 742.7 | 2.5 MiB | 2.9 MiB | 1.4 MiB | 1.44× | 28.42× |
| Stage 4 (ofd) | default | MATCH | 25.3 | 28.0 | 39.7 | 4.2 MiB | 6.3 MiB | 19.9 MiB | 1.10× | 1.57× |
| Stage 4 (ofd) | -H -I | MATCH | 203.3 | 235.7 | 273.5 | 5.0 MiB | 6.8 MiB | 20.2 MiB | 1.16× | 1.35× |
| Stage 4 (ofd) | -e odin | MATCH | 24.5 | 25.2 | 43.1 | 4.2 MiB | 6.5 MiB | 19.8 MiB | 1.03× | 1.76× |
| Stage 4 (ofd) | -t l | MATCH | 21.9 | 22.6 | 34.4 | 3.9 MiB | 6.0 MiB | 18.5 MiB | 1.03× | 1.57× |
| Stage 4 (ofd) | -j 1 | MATCH | 38.0 | 34.8 | 70.9 | 2.5 MiB | 3.7 MiB | 13.4 MiB | 0.92× | 1.86× |
| Stage 5 (ogrep) | lit 'proc(' | MATCH | 111.4 | 108.2 | 239.6 | 9.9 MiB | 9.1 MiB | 13.0 MiB | 0.97× | 2.15× |
| Stage 5 (ogrep) | -j1 lit 'proc(' | MATCH | 391.5 | 437.9 | 691.7 | 3.6 MiB | 5.4 MiB | 5.8 MiB | 1.12× | 1.77× |
| Stage 5 (ogrep) | -c 'error' | MATCH | 91.0 | 95.4 | 115.3 | 8.5 MiB | 7.8 MiB | 13.3 MiB | 1.05× | 1.27× |
| Stage 5 (ogrep) | -j1 -c 'error' | MATCH | 392.7 | 478.7 | 554.1 | 3.5 MiB | 4.9 MiB | 5.7 MiB | 1.22× | 1.41× |
| Stage 5 (ogrep) | -l 'error' | MATCH | 110.2 | 101.4 | 116.8 | 8.6 MiB | 7.3 MiB | 12.1 MiB | 0.92× | 1.06× |
| Stage 5 (ogrep) | 3-way alt | MATCH | 125.4 | 182.3 | 144.2 | 8.3 MiB | 8.1 MiB | 13.0 MiB | 1.45× | 1.15× |
| Stage 5 (ogrep) | --files | MATCH | 24.8 | 26.7 | 36.2 | 4.2 MiB | 6.1 MiB | 15.2 MiB | 1.07× | 1.46× |
| Stage 5 (ogrep) | -P lookahead | MATCH | 102.3 | 102.0 | 213.7 | 9.8 MiB | 9.0 MiB | 13.8 MiB | 1.00× | 2.09× |
| Stage 5 (ogrep) | -P lookbehind | MATCH | 104.7 | 111.4 | 237.5 | 10.2 MiB | 8.9 MiB | 13.8 MiB | 1.06× | 2.27× |
| Stage 5 (ogrep) | -P backref | MATCH | 105.2 | 150.6 | 140.1 | 8.7 MiB | 8.7 MiB | 14.4 MiB | 1.43× | 1.33× |
| Stage 5 (ogrep) | -j1 -P backref | MATCH | 501.6 | 1045.4 | 1038.0 | 3.4 MiB | 5.3 MiB | 6.0 MiB | 2.08× | 2.07× |
| Stage 5 (ogrep) | -z ERROR | MATCH | 48.4 | 147.6 | 88.6 | 2.2 MiB | 4.3 MiB | 5.2 MiB | 3.05× | 1.83× |

## Hyperfine (mean ms; `hyperfine --warmup 3 --runs 10`)

| Stage | Case | Odin (ms) | Blood (ms) | Base (ms) | vs Blood | vs Base |
|---|---|---:|---:|---:|---:|---:|
| Stage 1 (odu) | --json total_bytes | 195.5 | 189.1 | 1327.3 | 0.97× | 6.79× |
| Stage 1 (odu) | --no-tui | 190.7 | 210.6 | 1288.5 | 1.10× | 6.76× |
| Stage 1 (odu) | --readdir --no-tui | 224.6 | 168.0 | 1199.4 | 0.75× | 5.34× |
| Stage 2 (ojq) | select+obj | 13.9 | 46.3 | 914.8 | 3.33× | 65.82× |
| Stage 2 (ojq) | -s length | 6.5 | 34.0 | 521.7 | 5.26× | 80.76× |
| Stage 2 (ojq) | group_by | 8.5 | 813.5 | 1050.7 | 96.08× | 124.09× |
| Stage 2 (ojq) | \|= update | 15.4 | 220.0 | 2357.8 | 14.31× | 153.43× |
| Stage 3 (oawk) | sum col3 | 7.3 | 20.7 | 537.6 | 2.82× | 73.44× |
| Stage 3 (oawk) | gsub | 7.8 | 110.5 | 623.5 | 14.07× | 79.42× |
| Stage 3 (oawk) | filter+count | 9.8 | 18.7 | 422.6 | 1.91× | 43.28× |
| Stage 3 (oawk) | freq map | 6.6 | 22.8 | 419.7 | 3.46× | 63.53× |
| Stage 4 (ofd) | default | 12.4 | 12.8 | 22.6 | 1.03× | 1.81× |
| Stage 4 (ofd) | -H -I | 153.6 | 148.1 | 209.2 | 0.96× | 1.36× |
| Stage 4 (ofd) | -e odin | 11.3 | 12.9 | 47.6 | 1.14× | 4.21× |
| Stage 4 (ofd) | -t l | 7.8 | 28.0 | 9.3 | 3.59× | 1.19× |
| Stage 4 (ofd) | -j 1 | 15.2 | 19.2 | 51.5 | 1.26× | 3.39× |
| Stage 5 (ogrep) | lit 'proc(' | 78.1 | 86.6 | 147.1 | 1.11× | 1.88× |
| Stage 5 (ogrep) | -j1 lit 'proc(' | 368.4 | 369.9 | 609.0 | 1.00× | 1.65× |
| Stage 5 (ogrep) | -c 'error' | 94.0 | 113.9 | 92.6 | 1.21× | 0.99× |
| Stage 5 (ogrep) | -j1 -c 'error' | 280.8 | 289.0 | 556.5 | 1.03× | 1.98× |
| Stage 5 (ogrep) | -l 'error' | 89.3 | 93.0 | 133.3 | 1.04× | 1.49× |
| Stage 5 (ogrep) | 3-way alt | 94.8 | 88.9 | 106.9 | 0.94× | 1.13× |
| Stage 5 (ogrep) | --files | 20.6 | 23.2 | 25.3 | 1.13× | 1.23× |
| Stage 5 (ogrep) | -P lookahead | 93.6 | 92.7 | 182.6 | 0.99× | 1.95× |
| Stage 5 (ogrep) | -P lookbehind | 61.2 | 88.1 | 247.2 | 1.44× | 4.04× |
| Stage 5 (ogrep) | -P backref | 87.2 | 243.9 | 245.7 | 2.80× | 2.82× |
| Stage 5 (ogrep) | -j1 -P backref | 387.5 | 977.6 | 788.3 | 2.52× | 2.03× |
| Stage 5 (ogrep) | -z ERROR | 38.0 | 181.6 | 54.4 | 4.79× | 1.43× |

## 3-Compiler Comparison (`asgard` channel vs `asgard-head` vs upstream `llvm`)

All three compilers use identical flags (`-o:speed -no-bounds-check -disable-assert` via `./build_all.sh --compiler asgard|asgard-head|llvm`).

### Pure CPU-bound Workloads (`hyperfine -N --warmup 3 --runs 10`, median ms)

| Case | `asgard` channel | `asgard-head` | Upstream `llvm` | `head` vs `llvm` |
|---|---:|---:|---:|---:|
| `ojq select+obj` | 16.35 ms | **14.26 ms** | 14.35 ms | **1.01×** |
| `ojq -s length` | 10.77 ms | 10.52 ms | **9.42 ms** | 0.90× |
| `ojq group_by` | 14.03 ms | 12.76 ms | **11.91 ms** | 0.93× |
| `ojq \|= update` | 18.07 ms | **16.76 ms** | 17.41 ms | **1.04×** |
| `oawk sum col3` | 13.09 ms | **12.05 ms** | 13.04 ms | **1.08×** |
| `oawk gsub` | **12.49 ms** | 15.59 ms | 13.66 ms | 0.88× |
| `oawk filter+count` | **8.96 ms** | 10.09 ms | 10.82 ms | **1.07×** |
| `oawk freq map` | 8.81 ms | **7.89 ms** | 8.80 ms | **1.12×** |
| `ogrep -z ERROR` | 32.47 ms | **31.05 ms** | 32.57 ms | **1.05×** |

### Full 29-Case Interleaved Hardware-Counter Summary (`base` → Final Wave H)

| Build | All-29 geomean ms | vs Baseline | All-29 geomean Minst | CPU-9 geomean ms | CPU-9 geomean Minst | Total binary size (5 tools) |
|---|---:|---:|---:|---:|---:|---:|
| Pre-opt baseline (`3d9989c`, `asgard`) | 88.08 ms | 1.00× | 777.3 M | 44.59 ms | 231.8 M | 1.56 MiB |
| Final `asgard` channel (`hw-odin`) | 66.57 ms | **1.32×** | 580.3 M | 23.18 ms | 122.9 M | 1.68 MiB |
| Final `asgard-head` | 66.97 ms | **1.32×** | 588.6 M | 23.45 ms | 121.3 M | 1.62 MiB |
| Final upstream `llvm` | 65.52 ms | **1.34×** | 564.6 M | 22.66 ms | 110.9 M | 1.20 MiB |

*Takeaway:* After factoring 0-call leaf chunk kernels and hoisting runtime SIMD splats, `asgard-head` matches or beats upstream LLVM on **6 of 9 pure-CPU workloads** (`hyperfine -N`) and beats LLVM on retired instructions for `ojq |= update` (`296.7M` vs `312.2M`) and `oawk gsub` (`75.0M` vs `76.5M`). Upstream LLVM keeps a ~8.5% instruction edge on `ojq -s length` and `oawk sum/filter/freq` (tracked in `hw_asgard/TODO.md`) and emits ~26% smaller binaries.

## Cumulative Optimization Summary (Waves A–H)

- **`ojq`:** 4-core P-core `pread` across all 4 fast plans; single-pass 0-call leaf kernels (`count_scan_chunk`, `group_chunk_leaf`, `update_mul2_chunk_leaf`, `select_chunk_leaf`); branchless SWAR quote prefix-XOR; hoisted `Simd_Vecs`; dual-condvar (`done_cond`) batched output keeping peak RSS `2.2–3.6 MiB` (`group_by` **96× vs Blood**, **378× less RAM**).
- **`oawk`:** 4-core P-core `pread` + batched `gsub` flush; 0-call leaf kernels (`sum_chunk_leaf`, `filter_chunk_leaf`, `freq_chunk_leaf`, `gsub_chunk_leaf`) with NEON `\n`/delimiter scanning, hoisted `nl_ch`, and register-resident accumulators (**2.3×–3.4× fewer instructions**; `gsub` **14× vs Blood**).
- **`ogrep`:** Cache-line `#align(128)` padding; 64 KiB single-read `HEAD` fast path; rarest-2-byte NEON anchors + leaf `mem_eq_raw`; literal lookaround fusion (`A(?=B)`, `(?<=A)B` → NEON); zero-mutex `-j1` + `.gitignore` literal/suffix/prefix classification (`--files` insts cut 50%); direct `fd` `zlib` `inflateInit2_` (`-z ERROR` **4.8× vs Blood**, RSS `-28%` to `2.2 MiB`).
- **`ofd`:** Cache-line padding (-69% lock wait); stack `raw_buf` + `openat` ignore loading; zero-copy single-chunk dirent fast path + bump `rel_arena`; O(1) single-extension & type short-circuits; fixed macOS `RLIMIT_NOFILE` (`7 → 8`), `{n,m}` quantifiers, and `**/` zero-dir globs (`3.9–5.0 MiB` RSS vs `6.0–6.8 MiB`).
- **`odu`:** Cache-line padding (-39% lock wait); `fdopendir` + `openat` DFS for `--readdir`; `alloc_bytes_non_zeroed`; pre-open atomic FD reservation + hard depth cap + `O_NOFOLLOW` + UTF-8 `--json` fix (`3.0–3.5 MiB` RSS vs `9.1 MiB`; 99.2% APFS kernel `sys`).
