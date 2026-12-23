# Pass 7 — batch_get leaf cursor (hint + next-leaf probe)

Date: 2026-12-23. Candidate: `exp/bbtree_p7.odin` (copy of `bbtree_odin_v2.odin`, only `u64_batch_get` / `str_batch_get` changed; base file untouched, nothing committed).
Build (both): `HW_ODIN_COMPILER=upstream odin build <file> -file -o:speed -no-bounds-check -define:ORDER=32 -define:I_ORDER=64` → `exp/p7_base`, `exp/p7_new`.
Load during runs: **38–44** (`load averages: 41.01 41.67 40.66` at start, `42.32 41.84 40.79` at end) — heavily loaded machine, treat Random deltas as noise-dominated (see caveat).

## Changes (`exp/bbtree_p7.odin`)

1. **Monotonic position hint (`last_pos`)** — checked first each iteration:
   - u64: `last_pos >= 0 && last_pos+1 < ln && leaf.keys[last_pos+1] == key` → add `leaf.vals[last_pos+1]`, `last_pos++`, `continue` (no SIMD, no tag hash, no range guard).
   - str: `leaf.prefixes[last_pos+1] == bp && str_cmp_sfx(...) == 0` → same skip.
   - `last_pos` is reset to `-1` on any leaf switch/descend and set to the found position on a SIMD hit (`-1` on miss), so it never points into the wrong leaf.
2. **Next-leaf probe (gated)** — inside the existing out-of-range branch only, and only when `last_pos == ln-1` (previous key was this leaf's last entry, i.e. a forward walk crossed the boundary) and `key` is past the leaf's last key and `leaf.next != NONE`: load `next` leaf and switch directly if `next.keys[0] <= key <= next.keys[next.len-1]` (str: `str_cmp` against first/last). Otherwise fall back to the original `*_descend` from root. The gate keeps Random (≈1/16 of iterations reaching the probe) from paying an extra leaf load on most iterations.
3. **First-entry fast path** — after a switch/descend, `leaf.keys[0] == key` (str: prefix + `str_cmp_sfx`) adds `vals[0]` without SIMD; sets `last_pos = 0` so the hint takes over from there.

## Results — 3 interleaved A/B rounds (median of 3), ns/op

All 6 runs (plus 1 sanity run per binary): unit tests PASSED, exit 0, and every `[checks]` line asserted `misses=1000000`, `smisses=1000000`, `dels=1000000`, `sdels=1000000`, `hits=499999500000 == bsum`, `shits=499999500000 == sbsum` (verified programmatically over both suites in all runs).

| suite / op | base r1 | base r2 | base r3 | base median | cand r1 | cand r2 | cand r3 | cand median | median Δ |
|---|---|---|---|---|---|---|---|---|---|
| Seq uint64 batch | 14.94 | 12.08 | 21.19 | 14.94 | 8.88 | 6.99 | 4.68 | 6.99 | **−53%** |
| Seq string batch | 29.95 | 27.55 | 31.68 | 29.95 | 8.51 | 10.13 | 12.86 | 10.13 | **−66%** |
| Rnd uint64 batch | 276.79 | 246.66 | 287.07 | 276.79 | 291.93 | 336.20 | 377.86 | 336.20 | +21% (noise, below) |
| Rnd string batch | 482.34 | 373.67 | 815.54 | 482.34 | 264.92 | 432.58 | 582.15 | 432.58 | −10% |

Paired per-round ratios (new/base): Seq u64 0.59 / 0.58 / 0.22; Seq str 0.28 / 0.37 / 0.41; Rnd u64 1.05 / 1.36 / 1.32; Rnd str 0.55 / 1.16 / 0.71. Sequential wins every round by a wide margin.

Supplementary round 4 (not in medians): base Seq u64 16.82, Seq str 26.89, Rnd u64 214.91, Rnd str 661.19; candidate 7.75, 39.62, 354.13, 469.16. That candidate run was globally slow — unchanged ops in the same run ran 1.2–1.8× slower than base (hit 1.52×, insert 1.80×) — yet Seq u64 batch still won at 0.46×.

## Random caveat (idea 3)

Random **string** batch shows no consistent regression (paired 0.55–1.16, median −10%). Random **u64** batch paired ratios were >1 in all rounds (raw median +21%), but under load 38–44 the unchanged operations in the same runs swing just as much (paired ratios 0.32–2.86 across insert/hit/miss/delete/scan), so a clean Random-u64 verdict is not obtainable on this machine right now. The gate (`last_pos == ln-1`) was specifically chosen to keep the Random fast path to one well-predicted hint branch plus the existing guard/descend; re-measure Random u64 on a quiet machine before integrating if Random batch matters more than Sequential.

## Verdict

**Keep.** Sequential batch_get — the sorted-contiguous case the cursor targets — improves ~2× (u64) to ~3× (string) in every paired round (medians 14.94→6.99 ns/op u64, 29.95→10.13 ns/op string), with all correctness checks green. Random string is neutral-to-better; Random u64 is unresolved under load, not proven clean.
