# Pass 9 — Path-free `insert` fast path & SIMD `delete`

File under test: `exp/bbtree_p9.odin` (worker `vb-20261223-000901-d25d0a75`, `vibe`).
Note: The worker timed out at its 300s wall limit during its final 3-way timing comparison under host load `28–44`. This summary records the exact code state left in `exp/bbtree_p9.odin` and what was integrated into Pass 10 (`bbtree_odin_v2.odin`).

## Changes tested in `exp/bbtree_p9.odin`

1. **Path-free non-splitting `u64_insert` / `str_insert`:**
   - Descends via `u64_descend` without allocating/writing `path: [16]u32`, falling back to `u64_insert_split` (re-descending with `path`) when `n == ORDER`.
   - **Worker observation:** insert showed a consistent regression versus the single-descent baseline (likely from extra re-descent overhead on split-heavy 1M-key loads and call/inlining changes).
   - **Integration decision:** **rejected** — `bbtree_odin_v2.odin` keeps the original single-descent `u64_insert` and `str_insert`.

2. **SIMD tag match in `u64_delete` (and mirrored in `str_delete`):**
   - Replaces the leaf binary search (`u64_find_ge` / `str_find_ge`) with `simd_match_tags(&leaf.tags, tag) & tag_mask(n)` followed by a trailing-zero loop checking `leaf.keys[i] == key` (or `prefixes[i] == bp && str_cmp_sfx(...) == 0`).
   - Preserves the existing `copy()` shift guarded by `pos + 1 < n`.
   - **Worker observation:** reported as a clear delete win in two independent A/B runs before wall timeout.
   - **Integration decision:** **kept** — integrated into both `u64_delete` and `str_delete` in `bbtree_odin_v2.odin`.

## Verification (Pass 10)

All 10 rounds of `python3 bench_bbtree.py 10 bbtree_odin_v2_llvm` (with SIMD tag match in both `u64_delete` and `str_delete`) passed:
- `[unit tests] PASSED` (including the `I_ORDER` upper-bound regression test).
- `dels == 1_000_000`, `sdels == 1_000_000`, `misses == 1_000_000`, `smisses == 1_000_000`, `hits == bsum == 499_999_500_000`, `shits == sbsum == 499_999_500_000`.
- Pass 10 Sequential delete: `uint64` med `125.42 ns` / min `81.57 ns` (beats Blood `117.68 ns` on min); `string` med `232.47 ns` / min `172.58 ns` (`1.56×` faster than Blood `362.69 ns`).
