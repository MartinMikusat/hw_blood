# Pass 1 — SIMD internal search and tag matching

**Keep Get-only as the experiment for a quieter rerun.** The saved source keeps the zero-mask shortcut for ordinary lookups and skips it in both batch loops. It retains scalar internal search. All four batch medians and minima fell versus this run's baseline. Get-only had the lowest Random uint64 batch median among the two tag variants. Removing the shortcut everywhere yielded a lower Random string batch median.

**Watch** — Get-only Random uint64 delete rose from 795.81 to 1070.53 ns/op and scan64 rose from 2354.36 to 2848.37 ns/op. Median whole-process cycles rose 3.1%. SIMD4 Random string batch rose from 721.20 to 812.65 ns/op even though the vector change only touches uint64. Baseline Sequential uint64 batch alone ranged from 56.27 to 153.37 ns/op. These swings prevent a reliable speedup or non-regression claim.

SIMD2 also lowered all four batch medians, but retired more instructions than baseline and used 9.5% more cycles. Neither vector width showed a consistent advantage over the scalar search.

## Method

I built each standalone file with `HW_ODIN_COMPILER=upstream odin build <source> -file -o:speed -no-bounds-check -out:<binary>` on arm64. Each process ran the original unit tests, then Sequential and Random with 1,000,000 keys each, the original seed and 100,000 scans. I kept all three completed samples per build at the benchmark's printed precision. I ran one benchmark process at a time. Other jobs shared the host.

| Build | Tag early return | Full uint64 internal search |
|---|---|---|
| Baseline | All lookups | Five scalar decisions |
| No-branch | Removed for both key types | Baseline |
| Get-only | Kept for single hits and misses, removed for both batches | Baseline |
| SIMD4 | Baseline | Three scalar decisions, then compare four contiguous lanes and select the final two decisions |
| SIMD2 | Baseline | Three scalar decisions, then compare both possible final probes together and select with the scalar midpoint |

The SIMD variants replace the last two dependent probes. They preserve the first three decisions, the partial-node fallback and the exact behavior on unsorted separators. A full-node population count would assume sorted separators. Disassembly showed 22 unsigned NEON vector comparisons for SIMD4 and 11 for SIMD2 across the inlined sites. I used upstream disassembly for code generation because Asgard's codegen audit invokes a different compiler. Asgard's isolated baseline analysis found no allocations in lookup or search, no copies of 32 bytes or more in copy-flow and no layout savings.

Run order was Baseline, No-branch, Get-only, SIMD4, Get-only, SIMD4, Baseline, No-branch, SIMD4, No-branch, Get-only, Baseline, then three SIMD2 runs. SIMD2 was added last and is especially sensitive to changes in system load.

## Correctness limit

The full-node scalar steps can advance by at most 16 + 8 + 4 + 2 + 1 = 31. For 32 sorted separators and a query equal to the last separator, upper bound should return child 32. Both SIMD variants preserve the original choice of child 31. The original suite also reports fewer than one million successful deletions and differing single and batch sums. Exact parity only establishes equivalent behavior on this workload. Correcting routing would require a separate baseline and new checksums.

## Sequential

Each cell gives the three-round median followed by the minimum in parentheses, in ns/op.

| Key | Operation | Baseline | No-branch | Get-only | SIMD4 | SIMD2 |
|---|---|---:|---:|---:|---:|---:|
| uint64 | insert | 317.35 (109.42) | 135.97 (108.13) | 131.06 (118.42) | 116.70 (108.71) | 115.56 (114.90) |
| uint64 | hit | 161.10 (87.81) | 150.82 (69.38) | 80.82 (76.30) | 81.73 (74.63) | 103.31 (80.55) |
| uint64 | miss | 228.42 (103.27) | 146.87 (105.22) | 82.18 (81.82) | 91.09 (82.94) | 86.19 (74.00) |
| uint64 | batch | 77.20 (56.27) | 49.09 (45.22) | 34.12 (30.80) | 33.01 (29.80) | 33.26 (28.77) |
| uint64 | delete | 188.37 (112.85) | 233.44 (111.46) | 146.36 (102.83) | 102.86 (99.42) | 102.63 (101.08) |
| uint64 | scan64 | 439.18 (289.32) | 292.49 (214.41) | 192.38 (178.81) | 192.98 (186.17) | 177.36 (176.35) |
| string | insert | 537.80 (317.44) | 501.17 (271.75) | 405.94 (257.84) | 296.47 (269.20) | 265.40 (253.22) |
| string | hit | 275.72 (196.56) | 250.90 (139.01) | 167.04 (164.36) | 189.61 (158.71) | 153.93 (150.64) |
| string | miss | 283.10 (157.53) | 184.30 (138.56) | 151.81 (145.89) | 145.81 (144.38) | 145.18 (136.38) |
| string | batch | 133.38 (78.19) | 77.98 (58.12) | 78.95 (54.71) | 69.11 (60.71) | 63.87 (61.19) |
| string | delete | 585.74 (438.55) | 236.26 (226.74) | 219.56 (219.53) | 217.97 (215.87) | 217.96 (208.53) |
| string | scan64 | 683.62 (419.81) | 393.17 (392.60) | 565.00 (308.81) | 394.85 (299.73) | 342.80 (322.95) |

## Random

Each cell gives the three-round median followed by the minimum in parentheses, in ns/op.

| Key | Operation | Baseline | No-branch | Get-only | SIMD4 | SIMD2 |
|---|---|---:|---:|---:|---:|---:|
| uint64 | insert | 817.45 (554.87) | 815.30 (784.22) | 810.10 (451.11) | 502.81 (500.72) | 457.05 (407.90) |
| uint64 | hit | 532.65 (308.42) | 489.84 (413.17) | 266.61 (165.14) | 259.84 (221.33) | 275.64 (223.60) |
| uint64 | miss | 293.49 (278.13) | 291.24 (208.94) | 225.21 (173.41) | 283.77 (230.48) | 196.02 (186.15) |
| uint64 | batch | 854.08 (691.73) | 574.04 (354.19) | 284.56 (187.86) | 501.74 (489.08) | 386.76 (309.08) |
| uint64 | delete | 795.81 (687.67) | 783.18 (477.42) | 1070.53 (326.09) | 617.18 (464.16) | 877.18 (543.94) |
| uint64 | scan64 | 2354.36 (1377.66) | 8055.32 (2934.28) | 2848.37 (1038.01) | 2116.76 (1526.81) | 1795.15 (1641.31) |
| string | insert | 821.60 (738.72) | 674.48 (485.02) | 876.07 (751.18) | 629.99 (472.76) | 528.15 (429.69) |
| string | hit | 626.21 (360.20) | 480.03 (339.15) | 632.96 (578.67) | 388.83 (387.90) | 427.96 (310.38) |
| string | miss | 360.23 (328.06) | 279.57 (250.06) | 256.68 (225.74) | 407.89 (281.74) | 240.83 (227.76) |
| string | batch | 721.20 (512.45) | 446.14 (411.20) | 619.12 (346.69) | 812.65 (448.11) | 444.82 (412.01) |
| string | delete | 1380.38 (868.06) | 601.26 (576.19) | 864.74 (445.02) | 874.79 (761.57) | 600.86 (515.46) |
| string | scan64 | 2336.35 (2059.17) | 1683.32 (1582.44) | 1996.14 (1163.39) | 2511.71 (2010.34) | 1554.67 (1349.18) |

## Whole-process counters

Medians from macOS time -l for the single-threaded suite. IPC is the median of per-run ratios. Text sizes come from size -m.

| Build | Instructions | Cycles | IPC | Text bytes |
|---|---:|---:|---:|---:|
| Baseline | 12,976,788,379 | 10,644,333,029 | 1.214 | 192,144 |
| No-branch | 12,949,664,856 | 11,672,737,376 | 1.109 | 191,860 |
| Get-only | 12,928,272,127 | 10,972,299,856 | 1.178 | 192,112 |
| SIMD4 | 13,021,273,679 | 11,443,797,126 | 1.140 | 192,584 |
| SIMD2 | 13,000,522,717 | 11,650,485,703 | 1.116 | 192,640 |

## Verification

All 15 runs passed the original unit tests and matched both baseline checksum lines exactly.

```text
[unit tests] PASSED (u64 + string edge cases)
=== Sequential (ORDER=16, 1M keys) ===
  [checks] hits=384857117200 misses=1000000 bsum=384865173420 ssum=3200740290180 dels=773323 | shits=384857117200 smisses=1000000 sbsum=384865173420 sssum=3200740290180 sdels=773323
=== Random (ORDER=16, 1M keys) ===
  [checks] hits=494952029610 misses=1000000 bsum=494950407214 ssum=3201061570934 dels=989456 | shits=494952029610 smisses=1000000 sbsum=494950407214 sssum=3201061570934 sdels=989456
```

## Reproducing the alternatives

Apply each change separately to the original source. For No-branch, delete the three-line zero-mask return. Get-only is the saved experiment. For the vector variants, use the following independent diffs.

```diff
@@ -127,5 +127,7 @@
 		if keys[b + 3]  <= key { b += 4 }
-		if keys[b + 1]  <= key { b += 2 }
-		if keys[b]      <= key { b += 1 }
-		return b
+		// Compare the final four separators together. Preserve the scalar decision order.
+		v := simd.from_array((cast(^[4]u64)&keys[b])^)
+		le := simd.to_array(simd.lanes_le(v, (#simd[4]u64)(key)))
+		offset := 2 * int(le[1] != 0)
+		return b + offset + int((le[2] if offset != 0 else le[0]) != 0)
 	}
```

```diff
@@ -127,5 +127,7 @@
 		if keys[b + 3]  <= key { b += 4 }
-		if keys[b + 1]  <= key { b += 2 }
-		if keys[b]      <= key { b += 1 }
-		return b
+		// Compare both possible last probes while resolving the middle separator.
+		v := (#simd[2]u64){keys[b], keys[b + 2]}
+		le := simd.to_array(simd.lanes_le(v, (#simd[2]u64)(key)))
+		right := keys[b + 1] <= key
+		return b + 2 * int(right) + int((le[1] if right else le[0]) != 0)
 	}
```
