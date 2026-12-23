# Pass 8 — `scan64` prefetch hoist + unroll test

File under test: `exp/bbtree_p8.odin` (copy of `bbtree_odin_v2.odin`; only the two `scan64` procs + two scan-local helpers differ).
Build (base and every candidate):
`HW_ODIN_COMPILER=upstream odin build <file> -file -o:speed -no-bounds-check -define:ORDER=32 -define:I_ORDER=64`
Binaries: `exp/p8_base`, `exp/p8_new` (A), `exp/p8_newb` (B), `exp/p8_newc` (C, = saved file).
Host load during all sessions: **load average 29–44 on 10 cores** (concurrent passes) — noise caveat applies to every delta below; rounds were interleaved base,new,base,new,… per session.

## Variants tried

| Var | Sum loop | Prefetch of next leaf (hoisted before summing current) | Starting-position search |
| --- | --- | --- | --- |
| A | 4-way unroll `s0..s3` (+ full-leaf & single-leaf paths) | 3 per leaf: `tags[0]`, `vals[0]`, `vals[16]` (ORDER=32) | fixed-order `scan_*_find_ge` when `n == ORDER` |
| B | original scalar `sum +=` loop | 3 per leaf (as A) | fixed-order (as A) |
| C | original scalar `sum +=` loop | 1 per leaf: `vals[0]` only, locality 3 | fixed-order (as A) |

Notes: the single-leaf fast path (`pos + 64 <= n`) is unreachable at ORDER=32 (needs ORDER ≥ 64, which the SIMD tag helpers `#assert` against), so variant A carries it as dead code and B/C use the clean multi-leaf loop. Fixed-order search checks offsets 15,7,3,1,0,0 (ORDER=32) — identical sequence to the generic loop; it only fires when the starting leaf is full (`n == ORDER`), which is uncommon, and `*_descend` (internal-node search) was left untouched in all variants.

## Correctness — all exact, every run

- Unit tests: `[unit tests] PASSED (ORDER=32, I_ORDER=64, sizes: U64L=576 U64I=832 StrL=768 StrI=1216)` on all 19 runs (1 smoke + 18 A/B runs).
- Asserted per run (both suites): `misses == smisses == dels == sdels == 1000000`, `hits == bsum`, `shits == sbsum` — all OK, exit 0.
- Checksums identical to `results.md` on every run:
  Seq `ssum=3199995596689`, Rnd `ssum=3198988797714`, `hits=bsum=shits=sbsum=499999500000`.

## Timings — 3-round medians, scan64 only (ns/op)

### Variant A — 4-way unroll + 3 prefetches (rejected)

| suite | tree | base med | new med | Δ med | base rounds | new rounds |
| --- | --- | ---: | ---: | ---: | --- | --- |
| Seq | uint64 | 149.97 | 181.68 | +21.1% | 149.97, 164.59, 149.79 | 167.14, 181.68, 208.01 |
| Seq | string | 283.02 | 317.96 | +12.3% | 1016.58, 283.02, 263.84 | 317.96, 352.73, 248.72 |
| Rnd | uint64 | 949.11 | 1716.53 | +80.9% | 862.89, 1110.70, 949.11 | 1144.64, 1717.93, 1716.53 |
| Rnd | string | 1312.60 | 1195.89 | −8.9% | 1312.60, 1034.07, 4507.15 | 1195.89, 1007.12, 1294.86 |

Sum of median deltas: **+105.5%**. u64 regressed in all 6 paired rounds.

### Variant B — scalar sum + 3 prefetches (rejected)

| suite | tree | base med | new med | Δ med | base rounds | new rounds |
| --- | --- | ---: | ---: | ---: | --- | --- |
| Seq | uint64 | 159.92 | 173.64 | +8.6% | 159.92, 138.15, 203.76 | 156.91, 177.35, 173.64 |
| Seq | string | 204.02 | 363.46 | +78.1% | 204.02, 201.74, 248.36 | 378.84, 237.19, 363.46 |
| Rnd | uint64 | 1185.00 | 725.59 | −38.8% | 1531.30, 868.93, 1185.00 | 725.59, 692.52, 1716.30 |
| Rnd | string | 1111.37 | 921.15 | −17.1% | 1422.38, 1111.37, 1014.30 | 873.43, 1159.58, 921.15 |

Sum of median deltas: **+30.8%**. Seq string regressed in all 3 paired rounds (+86%, +17%, +46%).

### Variant C — scalar sum + 1 prefetch (`vals[0]`), saved to `exp/bbtree_p8.odin`

| suite | tree | base med | new med | Δ med | base rounds | new rounds |
| --- | --- | ---: | ---: | ---: | --- | --- |
| Seq | uint64 | 174.06 | 175.67 | +0.9% | 184.24, 174.06, 166.60 | 175.67, 182.85, 151.45 |
| Seq | string | 211.38 | 217.11 | +2.7% | 211.38, 211.63, 201.45 | 217.11, 257.46, 201.58 |
| Rnd | uint64 | 897.66 | 667.36 | −25.7% | 930.58, 897.66, 755.08 | 735.67, 667.36, 661.35 |
| Rnd | string | 968.42 | 920.66 | −4.9% | 968.42, 1126.73, 750.22 | 1377.17, 920.66, 711.41 |

Sum of median deltas: **−27.0%**. Rnd uint64 improved in all 3 paired rounds (−21%, −26%, −12%); Seq is flat within noise (paired Seq-u64: −5%, +5%, −9%; Seq-string: +3%, +22%, +0%); Rnd string paired is mixed (+42% outlier round, −18%, −5%).

## Findings

1. **4-way unroll (idea 2) rejected.** It regressed u64 in every paired round in both suites. Likely cause (inferred, not measured directly): the explicit `s0..s3` scalar form blocks LLVM's NEON auto-vectorization of the plain contiguous reduction loop, which the scalar form keeps.
2. **3 prefetches/leaf rejected.** Variant B kept the Seq regression (string +17…+86% paired) while gaining on Rnd — on already-resident Sequential leaves the extra `prfm`s are pure overhead.
3. **Single hoisted prefetch (variant C) is the keeper.** `nxt := leaf.next` is hoisted before the sum loop and `prefetch_read_data(&t.leaves[nxt].vals[0], 3)` issued only when the next leaf will actually be consumed (`nxt != NONE && avail < rem`). Sequential: flat. Random u64: −25.7% median. Random string: −4.9% median, noisy.
4. **Fixed-order starting search (idea 3)** is included scan-locally in all variants; it cannot be credited with any measured delta (fires only on full starting leaves, and `*_descend` dominates the search). It is also harmless: identical check sequence to the generic loop it replaces when `n == ORDER`.
5. **Noise verdict:** load average 29–44/10 cores throughout; Seq deltas for the saved variant are inside the noise band. The only consistent signal is Rnd-u64 (improved in 3/3 paired rounds for B and C, regressed in 3/3 for A). Re-measure on an idle host before quoting percentages.

## Files

- `exp/bbtree_p8.odin` — saved best variant (C): scalar sum loop + single hoisted `vals[0]` prefetch + scan-local fixed-order `scan_u64_find_ge` / `scan_str_find_ge`.
- `exp/p8_base`, `exp/p8_new`, `exp/p8_newb`, `exp/p8_newc` — binaries for the three A/B sessions.
- `bbtree_odin_v2.odin`, `results.md`, `LEDGER.md`, `FINDINGS.md`, `PLAN.md`, `odin/`, `odin_results.md` untouched; no commit, no push.
