# Pass 2 — Eliminate zero-init memcpys on insert/split + copy() shifts

Base: `bbtree_odin_v2.odin` (unmodified). Candidate: `exp/bbtree_p2.odin`.
Build (both): `HW_ODIN_COMPILER=upstream odin build <file> -file -o:speed -no-bounds-check`
(`exp/p2_base`, `exp/p2_new`). Rounds: 3 interleaved (base,new) pairs, same session.

## Correctness (all rounds, both binaries)

- `[unit tests] PASSED (u64 + string edge cases)` — every run.
- Sequential checksum (exact, all 6 runs):
  `hits=384857117200 misses=1000000 bsum=384865173420 ssum=3200740290180 dels=773323 | shits=384857117200 smisses=1000000 sbsum=384865173420 sssum=3200740290180 sdels=773323`
- Random checksum (exact, all 6 runs):
  `hits=494952029610 misses=1000000 bsum=494950407214 ssum=3201061570934 dels=989456 | shits=494952029610 smisses=1000000 sbsum=494950407214 sssum=3201061570934 sdels=989456`

## Changes in exp/bbtree_p2.odin

1. `dyn_bump` (new, `base:runtime` `Raw_Dynamic_Array`): bumps `len` in place when
   `len < cap` (capacity is pre-reserved in `*_tree_init`), returns previous index.
   Callers fall back to `append(..., T{})` only when capacity is exhausted (never in
   the 1M-key bench; needed for inserts beyond `cap_keys`). No whole-element
   zero-init + copy from stack: only fields that matter are written in place
   (`next`, `len`, `is_leaf_child`, active key/child slots). Slots at/after `len`
   are never read (searches are bounded by `len`; tag masks are `& ((1<<len)-1)`).
   - Replaces `append(&t.leaves, U64_Leaf{})` / `Str_Leaf{}` on leaf split.
   - Replaces `append(&t.internals, U64_Internal{})` / `Str_Internal{}` on internal split.
   - Replaces new-root `r := U64_Internal{...}; append(&t.internals, r)` (and Str twin):
     bump, then fill `keys[0]`, `children[0..1]`, `len`, `is_leaf_child` in place.
   - Replaces first-leaf `append(&t.leaves, U64_Leaf{next=NONE})` in both inits.
   Note: builtin `non_zero_append(&arr, elem)` was rejected — it still assigns the
   full element value (`([^]E)(arr.data)[arr.len] = arg` in `base/runtime/core_builtin.odin`),
   so a `T{}` argument is still a whole-struct copy; the raw bump writes nothing extra.
2. `copy()` shifts (builtin memmove) replacing scalar shift loops:
   - Leaf insert (non-full): `copy(tags/keys/vals[pos+1:n+1], …[pos:n])` (u64: 3 arrays; str: 4 incl. prefixes), guarded `pos < n`.
   - Leaf delete: `copy(…[pos:n-1], …[pos+1:n])`, guarded `pos+1 < n`.
   - Internal insert (non-full): `copy(keys[ppos+1:pn+1], keys[ppos:pn])` + children shifted by one; Str twin adds prefixes.
   - Split temp build + left/right distribution: `copy(tt/tk/tv[:pos], …)`, tail copies, and `copy(left/right.…[:n], tt[…])`; internal split temp/distribution likewise (`ik/ic`, `ip/ik/ic`).
   Untouched: `u64_descend/get/batch_get/scan64`, `str_*` read paths, arena append, search procs.

Sizes eliminated per split (zero-init + stack copy avoided): `U64_Leaf` 288B,
`U64_Internal` ~400B, `Str_Leaf` ~416B, `Str_Internal` ~640B (struct sizes incl. padding/alignment),
plus the new-root whole-struct copy. Leaf splits occur ~1 per 8 inserts at ORDER=16.

## Results — 3-round median (min), ns/op

Machine was heavily contended during measurement (concurrent passes): individual
rounds vary up to ~4x, so medians/mins below are indicative, not tight. Interleaving
base/new per round limits drift bias.

### Sequential (1M keys)

| Op | Base median (min) | P2 median (min) | Median Δ |
| --- | ---: | ---: | ---: |
| uint64 insert | 119.71 (106.42) | 131.74 (99.33) | +10.0% (noise) |
| uint64 delete | 128.75 (104.09) | 121.19 (94.61) | −5.9% |
| string insert | 290.12 (262.84) | 259.39 (251.68) | −10.6% |
| string delete | 220.52 (210.29) | 216.19 (207.82) | −2.0% |

Raw rounds — base u64 ins 119.71/106.42/258.13, del 104.09/158.26/128.75;
str ins 262.84/290.12/549.76, del 210.29/220.52/237.48.
P2 u64 ins 273.17/99.33/131.74, del 348.67/94.61/121.19;
str ins 1072.62/251.68/259.39, del 304.85/207.82/216.19.

### Random (1M keys)

| Op | Base median (min) | P2 median (min) | Median Δ |
| --- | ---: | ---: | ---: |
| uint64 insert | 496.52 (378.90) | 440.53 (407.29) | −11.3% |
| uint64 delete | 553.20 (405.64) | 430.26 (346.00) | −22.2% |
| string insert | 537.33 (471.12) | 510.45 (454.96) | −5.0% |
| string delete | 669.36 (583.14) | 627.97 (605.66) | −6.2% |

Raw rounds — base u64 ins 378.90/496.52/718.63, del 1228.56/405.64/553.20;
str ins 2166.05/471.12/537.33, del 1439.19/583.14/669.36.
P2 u64 ins 440.53/407.29/559.10, del 430.26/1468.89/346.00;
str ins 592.73/454.96/510.45, del 627.97/1468.89/605.66.

## Verdict

- Correctness: exact (unit tests + both checksum lines, all 6 runs).
- Timing: no statistically clean win under the current contention — most
  insert/delete medians move a few % either way, mins mostly improve slightly.
  This is expected: the removed zeroing touches freshly-reserved, cache-hot slots
  at ~1/8 insert rate, and `copy()` on ≤16-element ranges inlines to moves
  comparable to the original scalar loops at `-o:speed`. The structural win
  (audit-flagged whole-node memcpys on every split removed; verified by
  construction — no `append(..., T{})` remains on split/root paths except the
  never-taken-in-bench capacity fallback) should be re-measured on a quiet machine
  before counting it, and the `copy()` shifts should be kept or dropped based on
  that quiet re-run, not this one.
- No other files modified; no commit/push performed.
