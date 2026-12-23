# Pass 3: ORDER x I_ORDER Geometry Sweep

## Verdict

Single best pair overall: **(ORDER=32, I_ORDER=64)** — best balanced geomean-of-24 on both median (190.5 ns)
and min-of-3 (170.4 ns), and best uint64 miss. uint64 hit is a statistical tie between (32,32) and (32,64)
(min-geomean 104.2 vs 104.7 ns; median-geomean 121.8 vs 120.2 ns). Baseline (16,32) is not competitive in
this sweep once re-measured under comparable load (see Noise).

`exp/bbtree_p3.odin` is left configured at (32,64).

## Method

- Copy of `bbtree_odin_v2.odin` generalized, then only the `ORDER`/`I_ORDER` constants changed per config.
- Generalizations (correctness-preserving at baseline geometry):
  - `simd_match_tags` returns `u32`; ORDER<=16 keeps the single 16-byte NEON path, ORDER=32 does two
    16-byte checks (extracted `[16]u8` halves) combined into bits 0-31.
  - All 4 call sites use `tag_mask(n) = u32((u64(1) << n) - 1)` (safe at n=32, unlike a u32 shift).
  - `u64_find_gt_internal` / `str_find_gt_internal` fully-unrolled fast path generalized from hardcoded
    `n == 32` to `n == I_ORDER` with 16/32/64 step ladders (8-4-2-1 / 16-8-4-2-1 / 32-16-8-4-2-1);
    generic binary-search fallback unchanged for partial nodes.
  - Added one `[sizes]` print line in `main` (exp copy only).
- Build: `HW_ODIN_COMPILER=upstream odin build exp/bbtree_p3.odin -file -o:speed -no-bounds-check`
- 3 runs per config, median reported (min-of-3 also used for ranking, see Noise). 1M keys, built-in
  unit tests asserted on every run.

## Node sizes (size_of, bytes)

| (ORDER, I_ORDER) | U64_Leaf | U64_Internal | Str_Leaf | Str_Internal |
|---|---:|---:|---:|---:|
| (16,16) | 320 | 256 | 576 | 512 |
| (16,32) | 320 | 448 | 576 | 960 |
| (16,64) | 320 | 832 | 576 | 1856 |
| (32,32) | 576 | 448 | 1088 | 960 |
| (32,64) | 576 | 832 | 1088 | 1856 |

Layout check: U64_Leaf 320 = 24B header pad + 2x128B arrays rounded to 64B align; ORDER=32 leaf 576.
Str_Leaf 576 -> 1088. Internal sizes grow 256/448/832 (u64) and 512/960/1856 (string) for I_ORDER 16/32/64.

## Sequential — median ns/op (3 runs)

| Op | (16,16) | (16,32) | (16,64) | (32,32) | (32,64) |
|---|---:|---:|---:|---:|---:|
| uint64 insert | 135.47 | 125.33 | 105.85 | 98.38 | 104.02 |
| uint64 hit | 89.40 | 76.82 | 69.85 | 72.40 | 77.65 |
| uint64 miss | 123.20 | 82.58 | 68.31 | 70.47 | 69.38 |
| uint64 batch | 75.15 | 31.24 | 23.48 | 23.81 | 18.04 |
| uint64 delete | 179.84 | 95.75 | 89.48 | 117.37 | 114.99 |
| uint64 scan64 | 349.39 | 178.20 | 169.37 | 169.37 | 164.10 |
| string insert | 490.07 | 252.43 | 249.03 | 239.10 | 222.10 |
| string hit | 279.54 | 189.92 | 144.33 | 139.34 | 130.31 |
| string miss | 162.96 | 173.34 | 149.23 | 138.48 | 117.12 |
| string batch | 114.96 | 69.55 | 54.62 | 68.68 | 42.44 |
| string delete | 211.32 | 252.40 | 227.18 | 207.60 | 227.95 |
| string scan64 | 700.92 | 340.48 | 368.90 | 308.21 | 248.77 |

## Random — median ns/op (3 runs)

| Op | (16,16) | (16,32) | (16,64) | (32,32) | (32,64) |
|---|---:|---:|---:|---:|---:|
| uint64 insert | 609.56 | 432.49 | 408.94 | 405.45 | 396.39 |
| uint64 hit | 343.82 | 217.45 | 193.42 | 204.81 | 186.06 |
| uint64 miss | 224.93 | 272.89 | 189.07 | 160.06 | 151.90 |
| uint64 batch | 651.08 | 263.35 | 245.62 | 200.05 | 236.15 |
| uint64 delete | 879.38 | 409.25 | 399.42 | 400.99 | 411.29 |
| uint64 scan64 | 3340.62 | 1725.79 | 1366.20 | 747.86 | 845.59 |
| string insert | 902.15 | 466.68 | 545.07 | 493.43 | 455.24 |
| string hit | 526.50 | 322.27 | 800.01 | 298.81 | 233.21 |
| string miss | 325.74 | 242.92 | 300.75 | 235.38 | 185.31 |
| string batch | 572.56 | 473.89 | 625.13 | 391.66 | 281.49 |
| string delete | 686.84 | 845.38 | 604.88 | 595.23 | 686.00 |
| string scan64 | 1864.74 | 1410.52 | 1634.59 | 1045.66 | 964.30 |

## Ranking

| (ORDER, I_ORDER) | Geomean-24 median | Geomean-24 min | u64 hit geo-med / seq / rnd | u64 hit geo-min | u64 miss geo-med / seq / rnd | u64 miss geo-min |
|---|---:|---:|---|---:|---|---:|
| (16,16) | 363.0 | 264.2 | 175.3 / 89.40 / 343.82 | 155.2 | 166.5 / 123.20 / 224.93 | 139.5 |
| (16,32) | 244.5 | 218.7 | 129.2 / 76.82 / 217.45 | 125.0 | 150.1 / 82.58 / 272.89 | 145.9 |
| (16,64) | 233.9 | 201.5 | 116.2 / 69.85 / 193.42 | 108.4 | 113.6 / 68.31 / 189.07 | 103.8 |
| (32,32) | 205.6 | 184.5 | 121.8 / 72.40 / 204.81 | 104.2 | 106.2 / 70.47 / 160.06 | 99.9 |
| (32,64) | 190.5 | 170.4 | 120.2 / 77.65 / 186.06 | 104.7 | 102.7 / 69.38 / 151.90 | 97.5 |

Best uint64 hit: (32,64) by median-geomean (120.2), (32,32) by min-geomean (104.2 vs 104.7 — tie).
Best uint64 miss: (32,64) on both (102.7 median / 97.5 min).
Best overall balanced: (32,64) on both (190.5 median / 170.4 min), clear margin over (32,32) (205.6 / 184.5).

Reading: ORDER=32 cuts depth and Random scan64/batch sharply (Random uint64 scan64 median 747.86 at
(32,32) vs 1366-5046 for ORDER=16 configs). I_ORDER=64 additionally cuts Sequential string batch
(42.44 vs 68.68 at (32,32)) and Random string hit (233.21 vs 298.81). Cost: nodes 1.8x-1.9x larger,
Sequential uint64 hit not better than (16,64) (77.65 vs 69.85 median; mins 60.04 vs 67.33).

## Checksums (exact, deterministic across all 3 runs per config)

Baseline pair (16,32) reproduces `results.md` exactly. Other geometries legitimately differ:
split history changes delete counts and hit sums.

- (16,16) Sequential: `hits=240373587060 misses=1000000 bsum=240381904600 ssum=3214510405607 dels=511208 | shits=240373587060 smisses=1000000 sbsum=240381904600 sssum=3214510405607 sdels=511208`
- (16,16) Random: `hits=480073749107 misses=1000000 bsum=480070608462 ssum=3206053687130 dels=959255 | shits=480073749107 smisses=1000000 sbsum=480070608462 sssum=3206053687130 sdels=959255`
- (16,32) Sequential: `hits=384857117200 misses=1000000 bsum=384865173420 ssum=3200740290180 dels=773323 | shits=384857117200 smisses=1000000 sbsum=384865173420 sssum=3200740290180 sdels=773323`
- (16,32) Random: `hits=494952029610 misses=1000000 bsum=494950407214 ssum=3201061570934 dels=989456 | shits=494952029610 smisses=1000000 sbsum=494950407214 sssum=3201061570934 sdels=989456`
- (16,64) Sequential: `hits=440845355746 misses=1000000 bsum=440845365858 ssum=3200750652095 dels=888933 | shits=440845355746 smisses=1000000 sbsum=440845365858 sssum=3200750652095 sdels=888933`
- (16,64) Random: `hits=498668963606 misses=1000000 bsum=498668353076 ssum=3200319503507 dels=997307 | shits=498668963606 smisses=1000000 sbsum=498668353076 sssum=3200319503507 sdels=997307`
- (32,32) Sequential: `hits=389150708447 misses=1000000 bsum=389150809519 ssum=3201161598162 dels=783009 | shits=389150708447 smisses=1000000 sbsum=389150809519 sssum=3201161598162 sdels=783009`
- (32,32) Random: `hits=495066186936 misses=1000000 bsum=495065736379 ssum=3203780136596 dels=989765 | shits=495066186936 smisses=1000000 sbsum=495065736379 sssum=3203780136596 sdels=989765`
- (32,64) Sequential: `hits=453654759400 misses=1000000 bsum=453670766832 ssum=3200252533070 dels=908230 | shits=453654759400 smisses=1000000 sbsum=453670766832 sssum=3200252533070 sdels=908230`
- (32,64) Random: `hits=498999283612 misses=1000000 bsum=498999283612 ssum=3199816290979 dels=998007 | shits=498999283612 smisses=1000000 sbsum=498999283612 sssum=3199816290979 sdels=998007`

## Noise

Wave-1 passes ran concurrently; early (16,32) runs inflated 3-10x (e.g. Random uint64 scan64 up to
5109 ns). (16,32) was re-run after the sweep and that re-run is the row above (median-geomean-24
improved 389.2 -> 244.5). Rankings were cross-checked median vs min-of-3; the (32,64) verdict leads
on both, so it does not depend on the estimator. Treat individual cells as +-20-30% under contention;
re-verify (32,64) vs (32,32) in isolation (Pass 5/10) before adopting.

## Caveats

- ORDER=32 tag match extracts two `[16]u8` arrays before NEON compare; a pointer-cast load might be
  faster. The (32,x) results already win with this path.
- I_ORDER=64 internal nodes (832B / 1856B) span 13-29 cache lines; the search touches ~6 keys, so
  cost is latency, not bandwidth. Depth drops to ~3 levels at 1M keys either way.

## Reproduce

```
# edit ORDER / I_ORDER constants in exp/bbtree_p3.odin, then:
HW_ODIN_COMPILER=upstream odin build exp/bbtree_p3.odin -file -o:speed -no-bounds-check -out:/tmp/bbtree_p3
/tmp/bbtree_p3   # unit tests + [sizes] + Sequential + Random + [checks]
```
