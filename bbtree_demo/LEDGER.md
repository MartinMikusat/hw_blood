# bbtree Optimization Ledger (10-Pass `/goal` — COMPLETE)

Target comparison: Blood v2 (`references/x_2135483518574575847.jpg`, `1M` keys, ns/op).
Final build: `bbtree_odin_v2.odin` (`ORDER=32, I_ORDER=64`), `HW_ODIN_COMPILER=upstream odin build ... -file -o:speed -no-bounds-check`, **10 rounds** via `bench_bbtree.py` (enforcing `dels=1M`, `sdels=1M`, `misses=1M`, `smisses=1M`, `hits==bsum`, `shits==sbsum`).

> **Correctness fix in Pass 5:** Pass 1 (`codex`) caught a real bug in the Pass 0 baseline — the unrolled 5-step `n==32` search in `*_find_gt_internal` could return at most `31` instead of `32`, leaving `children[32]` unreachable (`dels=773,323`). Pass 5 fixed this with an exact final probe + regression unit test + `bench_bbtree.py` assertions (`dels=1,000,000`, `sdels=1,000,000`, `hits=bsum=499,999,500,000`).

## Pass 0 (pre-fix baseline) vs Pass 10 Final (Sequential, 1M keys, ns/op)

Note: Pass 10 ran under host load averages `31.06 36.38 38.66` (other processes on machine).

| Keys | Op | Pass 0 med | Pass 10 med | Pass 10 min | Blood v2 | Blood / Med |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `uint64` | `insert` | 105.51 | **79.09** | 65.52 | 143.22 | **1.81×** |
| `uint64` | `hit` | 73.97 | 67.50 | **47.73** | 59.00 | 0.87× (min beats) |
| `uint64` | `miss` | 73.72 | 75.03 | 45.46 | 43.84 | 0.58× (min +1.6 ns) |
| `uint64` | `batch` | 29.06 | **3.98** | **2.06** | 34.30 | **8.63×** |
| `uint64` | `delete` | 88.10 | 125.42 | **81.57** | 117.68 | 0.94× (min beats) |
| `uint64` | `scan64` | 176.90 | **147.40** | 127.80 | 248.01 | **1.68×** |
| `string` | `insert` | 248.25 | **242.93** | 183.08 | 416.49 | **1.71×** |
| `string` | `hit` | 136.38 | **141.75** | 97.73 | 232.29 | **1.64×** |
| `string` | `miss` | 133.59 | **130.84** | 95.43 | 136.33 | **1.04×** |
| `string` | `batch` | 59.33 | **12.38** | **7.81** | 131.96 | **10.66×** |
| `string` | `delete` | 210.11 | **232.47** | 172.58 | 362.69 | **1.56×** |
| `string` | `scan64` | 330.79 | **341.18** | 198.39 | 566.60 | **1.66×** |

Random (10 runs, med / min ns/op): `uint64` `669.46/335.18`, `272.96/141.87`, `219.48/118.16`, `371.78/195.23`, `501.06/254.32`, `1528.83/729.76`; `string` `845.86/380.84`, `376.77/244.51`, `260.21/155.87`, `513.08/263.00`, `643.42/392.67`, `1425.32/836.60`.

## All 10 Passes

- **Pass 1 (Wave 1, `codex`, `exp/p1_simd_eytzinger.md`):** Caught the `n==I_ORDER` upper-bound bug (`dels=773,323` instead of `1M`). Split branchless `simd_match_tags_batch` for `batch_get` (kept early-out in `get`).
- **Pass 2 (Wave 1, `muse`, `exp/p2_nozero_insert_delete.md`):** Added `dyn_bump` raw-length bump on pre-reserved pools (eliminated whole-node zero-init `append(..., T{})` on split/root paths) and `copy()` shifts.
- **Pass 3 (Wave 1, `muse`, `exp/p3_order_sweep.md`):** Swept `(16,16), (16,32), (16,64), (32,32), (32,64)` with generalized `u32` tag masks. `(32,64)` won geomean-24 on both median (`190.5 ns`) and min (`170.4 ns`).
- **Pass 4 (Wave 1, `vibe`, `exp/p4_str_soa_compact.md`):** Eliminated duplicate `prefix` inside `Str_Key` with compact SoA (`offs` + `lens`) and suffix-only `str_cmp_sfx`. `Str_Leaf` `576→384 B` (−3 lines), `Str_Internal` `960→640 B` (−5 lines), ~26 MB smaller at 1M keys.
- **Pass 5 (Integration + Bug Fix):** Fixed `n==I_ORDER` upper-bound bug (exact final probe + regression unit test + `bench_bbtree.py` strict invariant assertions), integrated P1–P4 into `bbtree_odin_v2.odin` with `#config(ORDER)` / `#config(I_ORDER)`. Verified `dels=1M`, `sdels=1M`, `hits=bsum`, `shits=sbsum`.
- **Pass 6 (Wave 2, `codex`, `exp/p6_prefetch_asm.md`):** ARM64 disassembly check (`objdump`/`otool`), fixed 5-step probe for partially-filled `I_ORDER=64` internal nodes (`n` in `32..63`), integer `b += int(keys[b] <= key)`, and child `prefetch_read_data` in `u64_descend`. Cut Seq `u64 hit` `110.91→60.29 ns` (−45.6%) and `u64 miss` `85.73→58.47 ns` (−31.8%).
- **Pass 7 (Wave 2, `muse`, `exp/p7_batch_cursor.md`):** Monotonic `last_pos` hint (skips SIMD tag scan + hash on sorted runs), gated next-leaf probe (`last_pos == ln-1`), and first-entry fast path in both `batch_get` procs. Cut Seq `u64 batch` `14.94→6.99 ns` (−53%) and `str batch` `29.95→10.13 ns` (−66%) (Pass 10 combined: **`3.98 ns` / `12.38 ns`**!).
- **Pass 8 (Wave 2, `muse`, `exp/p8_scan64_unroll.md`):** Rejected manual 4-way unroll (blocked LLVM NEON auto-vectorization) and 3-prefetch overhead. Kept single hoisted `vals[0]` prefetch when `nxt != NONE && avail < rem` (`Rnd u64 scan64` −25.7% in 3/3 paired rounds).
- **Pass 9 (Wave 2, `vibe`, `exp/bbtree_p9.odin`):** Timed out during final 3-way timing table after finding insert re-descent regressed `insert` while **SIMD tag match in `delete`** improved delete. Integrated SIMD tag match into `u64_delete` and `str_delete`; kept original single-descent `insert`.
- **Pass 10 (Verification + Asgard Audit):** Re-ran all 6 `asgard` analyzers on `bbtree_demo/` and 10-round `bench_bbtree.py` on `bbtree_odin_v2_llvm`.
  - `copy_flow`: **0 findings ≥32B** in `bbtree_demo/`.
  - `layout`: **0 bytes wasted padding** in all `bbtree_odin_v2.odin` structs (only 2 legacy `bbtree_odin.odin` v1 structs: 16B total).
  - `allocator_flow`: **0 allocations** in all lookup/delete/scan64 paths.
  - `perf_audit`: **0 findings** in tree procs (only 4 `main()` test-harness buffers).
  - `audit`: **0 unused procs/consts** in `bbtree_odin_v2.odin`.
