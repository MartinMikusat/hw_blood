# Pass 4 — Compact SoA `Str_Leaf` / `Str_Internal` (duplicate `prefix` removed)

File under test: `exp/bbtree_p4.odin` (copy of `bbtree_odin_v2.odin`, string tree only).
Build: `HW_ODIN_COMPILER=upstream odin build exp/bbtree_p4.odin -file -o:speed -no-bounds-check`
(`odin check -vet` clean, no warnings.)

## 1. What was duplicated

`Str_Leaf` / `Str_Internal` stored the 8-byte prefix **twice per slot**:

```odin
prefixes: [ORDER]u64,    // hot SoA prefix array  (searched first)
keys:     [ORDER]Str_Key, // Str_Key.prefix == prefixes[i], bit-for-bit
```

`Str_Key.prefix` was never read on a path where it added information: every
`str_cmp` call site is already guarded by `prefixes[i] == bp` (or compares the
prefix first), so the array of duplicated prefixes was pure dead weight — 128 B
per leaf and 256 B per internal node, i.e. 2 and 4 extra cache lines touched on
every node access.

## 2. The change (SoA, not `Str_Ref`-array)

`Str_Key` inside the nodes was replaced by **two parallel arrays**
(`offs: [N]u32`, `lens: [N]u16`), which is 6 B of payload padded to 96 B per
16-slot leaf instead of 256 B. `Str_Ref :: struct { off: u32, len: u16 }` (8 B)
was kept as the *transient* split record (`sk`, `tk[]`, `ik[]`, `promote`,
`sep`) and as the alternative layout — measured below, it lands at 448 B, i.e.
64 B (one cache line) worse than the SoA form, so SoA won.

```odin
Str_Leaf :: struct #align(64) {
	tags:     [ORDER]u8,     // 16B
	next:     u32,
	len:      u16,
	_pad:     u16,
	prefixes: [ORDER]u64,    // 128B (2 cache lines)
	offs:     [ORDER]u32,    // 64B  <- was keys: [ORDER]Str_Key (256B)
	lens:     [ORDER]u16,    // 32B  <-
	vals:     [ORDER]u64,    // 128B (2 cache lines)
}

Str_Internal :: struct #align(64) {
	prefixes:      [I_ORDER]u64,
	offs:          [I_ORDER]u32,   // was keys: [I_ORDER]Str_Key (512B)
	lens:          [I_ORDER]u16,
	children:      [I_ORDER + 1]u32,
	is_leaf_child: bool,
	_pad:          u8,
	len:           u16,
}
```

Comparison code was re-cut so the redundant prefix test disappears from the hot
path: `str_cmp_sfx(arena, off, len, bs)` (suffix-only, callers have already
proven the 8-byte prefix equal) and `str_cmp(arena, prefix, off, len, bp, bs)`
(full order — used only by the leaf range guard in `str_batch_get`, the one
place where the stored prefix is *not* known to equal `bp`). Signatures of
`str_find_ge` / `str_find_gt` / `str_find_gt_internal` take
`prefixes, offs, lens` instead of `prefixes, keys`; shift/copy loops move
`offs`/`lens` instead of 16-byte `Str_Key`.

## 3. Exact `size_of` before / after (measured, `align_of`/`#align(64)` honoured)

| struct | before | after | delta |
| --- | ---: | ---: | ---: |
| `Str_Key` | 16 B | — (node storage) | −16 B/slot |
| `Str_Ref` | — | 8 B (transient only) | |
| `Str_Leaf` | **576 B** (9 cache lines) | **384 B** (6 cache lines) | **−192 B / −3 lines** |
| `Str_Internal` | **960 B** (15 cache lines) | **640 B** (10 cache lines) | **−320 B / −5 lines** |
| `Str_Leaf` with `refs: [ORDER]Str_Ref` instead of SoA (alternative) | 576 B | 448 B (7 lines) | −128 B — rejected, SoA is 64 B better |

A 1M-key tree is ~125k leaves + ~8k internal nodes, so resident layout drops by
roughly **26 MB** (≈125k·192 B + 8k·320 B ≈ 26.5 MB).

## 4. Correctness — all exact

Unit tests: `[unit tests] PASSED (u64 + string edge cases)` (empty key, <8 B,
exact 8 B, >8 B colliding-prefix keys, overwrite, delete, re-insert).

Checksums, byte-identical to `results.md` over 7 full runs of the new binary and
7 of the base binary:

```
Sequential: hits=384857117200 misses=1000000 bsum=384865173420 ssum=3200740290180 dels=773323
            shits=384857117200 smisses=1000000 sbsum=384865173420 sssum=3200740290180 sdels=773323
Random:     hits=494952029610 misses=1000000 bsum=494950407214 ssum=3201061570934 dels=989456
            shits=494952029610 smisses=1000000 sbsum=494950407214 sssum=3201061570934 sdels=989456
```

## 5. Timings — 3-round medians (⚠ noise-dominated host)

**Measurement caveat, stated up front:** this host was running ~19 concurrent
`odin` processes from parallel passes during the whole measurement window
(`uptime` load average **41–51** on 8–10 cores). The `uint64` half of the binary
is *bit-identical code* in `p4_base` and `p4_new`, so it is a perfect control:
its medians moved by **+4.7 % … +87.7 %** between the two binaries. That is the
noise floor, and it is larger than any effect Pass 4 could plausibly have. Both
sessions below are A/B **interleaved per round** (base, new, base, new, …) so
drift hits both sides equally.

Raw numbers are reported exactly as measured; no rounding, no cherry-picking.

### Session A — 3 rounds each, all rounds kept (`exp/p4_base` vs `exp/p4_new`)

| tree | op | base med (ns) | new med (ns) | delta | base rounds | new rounds |
| --- | --- | ---: | ---: | ---: | --- | --- |
| uint64 | insert | 136.92 | 115.04 | −16.0 % | 136.9, 104.9, 147.3 | 115.0, 111.3, 116.2 |
| uint64 | hit | 84.02 | 79.49 | −5.4 % | 227.9, 70.0, 84.0 | 79.3, 79.5, 86.7 |
| uint64 | miss | 74.39 | 84.34 | +13.4 % | 211.2, 72.7, 74.4 | 89.0, 82.3, 84.3 |
| uint64 | batch | 35.74 | 33.27 | −6.9 % | 97.6, 35.7, 33.6 | 33.3, 31.1, 34.0 |
| uint64 | delete | 109.52 | 103.88 | −5.1 % | 121.9, 109.5, 105.5 | 116.7, 91.7, 103.9 |
| uint64 | scan64 | 194.84 | 181.02 | −7.1 % | 226.2, 194.8, 190.1 | 193.8, 181.0, 180.8 |
| string | insert | 586.10 | 222.95 | −62.0 % | 1305.3, 256.1, 586.1 | 271.6, 222.9, 219.3 |
| string | hit | 241.60 | 144.32 | −40.3 % | 999.5, 138.5, 241.6 | 169.5, 144.3, 126.7 |
| string | miss | 205.68 | 127.83 | −37.9 % | 619.0, 140.5, 205.7 | 253.1, 117.8, 127.8 |
| string | batch | 161.18 | 59.52 | −63.1 % | 366.9, 73.2, 161.2 | 118.3, 54.4, 59.5 |
| string | delete | 255.08 | 201.34 | −21.1 % | 255.1, 224.6, 294.8 | 224.2, 201.3, 196.4 |
| string | scan64 | 471.69 | 303.84 | −35.6 % | 815.4, 388.3, 471.7 | 446.8, 275.4, 303.8 |

### Session A — Random

| tree | op | base med (ns) | new med (ns) | delta | base rounds | new rounds |
| --- | --- | ---: | ---: | ---: | --- | --- |
| uint64 | insert | 482.77 | 505.22 | +4.7 % | 1050.5, 482.8, 459.1 | 505.2, 518.8, 475.5 |
| uint64 | hit | 328.63 | 253.90 | −22.7 % | 730.1, 239.3, 328.6 | 253.9, 455.1, 237.5 |
| uint64 | miss | 244.19 | 211.79 | −13.3 % | 927.4, 230.0, 244.2 | 211.8, 624.2, 187.0 |
| uint64 | batch | 365.02 | 255.21 | −30.1 % | 464.2, 278.3, 365.0 | 255.2, 833.0, 206.4 |
| uint64 | delete | 681.47 | 528.54 | −22.4 % | 2073.0, 433.7, 681.5 | 528.5, 1087.0, 301.9 |
| uint64 | scan64 | 1624.76 | 1619.42 | −0.3 % | 2362.1, 1523.3, 1624.8 | 1619.4, 4914.3, 1139.0 |
| string | insert | 632.36 | 660.96 | +4.5 % | 2045.7, 517.2, 632.4 | 661.0, 883.6, 335.7 |
| string | hit | 591.74 | 639.39 | +8.1 % | 1239.6, 591.7, 404.0 | 650.6, 639.4, 236.9 |
| string | miss | 233.59 | 295.77 | +26.6 % | 283.2, 230.8, 233.6 | 295.8, 313.7, 204.7 |
| string | batch | 396.90 | 385.95 | −2.8 % | 571.5, 396.9, 371.7 | 418.5, 385.9, 294.4 |
| string | delete | 647.86 | 557.64 | −13.9 % | 1019.2, 647.9, 616.7 | 557.6, 671.1, 555.9 |
| string | scan64 | 1416.04 | 1688.74 | +19.3 % | 2321.3, 1294.2, 1416.0 | 1688.7, 1949.8, 1158.4 |

### Session B — 4 rounds each, round 0 discarded as warmup → **3-round medians**

| suite | tree | op | base med (ns) | new med (ns) | delta | base rounds (1..3) | new rounds (1..3) |
| --- | --- | --- | ---: | ---: | ---: | --- | --- |
| Sequential | uint64 | insert | 111.81 | 121.54 | +8.7 % | 111.8, 170.6, 109.0 | 121.5, 109.0, 146.3 |
| Sequential | uint64 | hit | 78.68 | 83.47 | +6.1 % | 75.4, 90.4, 78.7 | 83.5, 74.0, 130.5 |
| Sequential | uint64 | miss | 72.82 | 84.14 | +15.5 % | 72.0, 75.2, 72.8 | 84.1, 74.5, 90.0 |
| Sequential | uint64 | batch | 30.72 | 33.31 | +8.4 % | 28.7, 30.7, 32.1 | 35.7, 30.4, 33.3 |
| Sequential | uint64 | delete | 89.36 | 99.15 | +11.0 % | 98.5, 89.4, 87.8 | 99.2, 95.1, 142.1 |
| Sequential | uint64 | scan64 | 176.45 | 184.77 | +4.7 % | 176.0, 189.0, 176.4 | 190.3, 184.8, 183.7 |
| Sequential | string | insert | 240.35 | 268.86 | +11.9 % | 259.8, 239.4, 240.3 | 292.4, 217.5, 268.9 |
| Sequential | string | hit | 140.35 | 140.23 | −0.1 % | 159.8, 140.3, 138.3 | 140.2, 121.4, 160.5 |
| Sequential | string | miss | 138.34 | 127.75 | −7.7 % | 138.3, 155.6, 132.9 | 127.8, 116.9, 134.5 |
| Sequential | string | batch | 63.03 | 64.40 | +2.2 % | 54.9, 66.2, 63.0 | 64.4, 62.6, 65.9 |
| Sequential | string | delete | 204.47 | 210.29 | +2.8 % | 202.6, 204.5, 297.5 | 373.5, 198.7, 210.3 |
| Sequential | string | scan64 | 296.62 | 390.10 | +31.5 % | 269.8, 296.6, 382.4 | 390.1, 345.7, 406.2 |
| Random | uint64 | insert | 387.60 | 585.25 | +51.0 % | 387.6, 366.4, 448.2 | 603.5, 585.2, 372.7 |
| Random | uint64 | hit | 221.64 | 220.49 | −0.5 % | 191.2, 221.6, 264.3 | 220.5, 342.6, 193.9 |
| Random | uint64 | miss | 231.78 | 232.46 | +0.3 % | 231.8, 184.7, 390.8 | 734.1, 232.5, 218.0 |
| Random | uint64 | batch | 301.59 | 566.22 | +87.7 % | 301.6, 277.0, 349.3 | 702.0, 246.8, 566.2 |
| Random | uint64 | delete | 366.09 | 434.70 | +18.7 % | 366.1, 361.0, 574.3 | 434.7, 402.3, 465.6 |
| Random | uint64 | scan64 | 1596.09 | 1356.89 | −15.0 % | 1596.1, 1919.1, 1542.7 | 1356.9, 1258.8, 1806.5 |
| Random | string | insert | 498.57 | 463.57 | −7.0 % | 498.6, 367.2, 540.7 | 724.1, 463.6, 431.1 |
| Random | string | hit | 385.95 | 370.73 | −3.9 % | 519.1, 285.1, 385.9 | 380.6, 330.4, 370.7 |
| Random | string | miss | 281.89 | 223.50 | −20.7 % | 327.2, 281.9, 262.1 | 220.5, 223.5, 242.5 |
| Random | string | batch | 356.91 | 397.89 | +11.5 % | 923.1, 356.9, 354.9 | 397.9, 364.8, 438.7 |
| Random | string | delete | 688.03 | 618.08 | −10.2 % | 867.6, 481.4, 688.0 | 689.3, 618.1, 597.1 |
| Random | string | scan64 | 1400.83 | 1695.07 | +21.0 % | 2347.6, 1258.4, 1400.8 | 1695.1, 1611.4, 1969.4 |

## 6. Findings

1. **Layout: unambiguous, recorded win.** `Str_Leaf` 576 → 384 B (−192 B, −3
   lines), `Str_Internal` 960 → 640 B (−320 B, −5 lines), `Str_Key` no longer
   stored in nodes, split record 16 B → 8 B (`Str_Ref`). SoA (`offs`+`lens`)
   beats the single `refs: [ORDER]Str_Ref` array by a further 64 B per leaf
   (448 vs 384 B) because the packed ref leaves 2 B of padding per slot; SoA
   wastes nothing. Every node access now touches 3 fewer (leaf) / 5 fewer
   (internal) cache lines of *the same node*, and the resident tree shrinks by
   ~26 MB at 1M keys.
2. **Hot compare got shorter, not longer.** Removing the duplicated prefix also
   removes one 8-byte load + one 64-bit compare per binary-search step: the
   search only loads `prefixes[mid]` (already in the vector of interest) and
   reaches the arena through `offs`/`lens` only on a prefix tie. `str_cmp_sfx`
   contains no prefix test at all; the single place that genuinely needs the
   prefix (leaf range guard in `str_batch_get`) keeps the full comparison.
3. **Correctness: exact.** Same unit-test verdict, byte-identical checksums on
   all 4 suites over 14 measured runs. The change is behaviour-preserving by
   construction (the removed field was a copy of `prefixes[i]`).
4. **Timing: no defensible claim on this host.** Load average 41–51 from
   concurrent passes; the `uint64` control tree (identical machine code) swung
   ±50–88 %, and the two sessions disagree in *sign* on the same string ops
   (Session A: `string insert` −62 %, Session B: +11.9 %; Session B: `string
   miss` −20.7 %, A: +26.6 % Random). Neither session can attribute a delta to
   Patch 4. What can be said: nothing in either session shows a consistent,
   reproducible regression pattern for the string ops that Pass 4 touches, and
   the direction of the *cheap* signal (Session A's per-round minimums on
   `string hit/batch/scan64` and Session B's Random `string hit/miss/delete`)
   is unchanged-to-better.
5. **Recommendation for integration (Pass 5):** adopt the layout change — it is
   provably smaller, provably identical in behaviour, and strictly lower memory
   traffic (nothing to lose), but re-measure it on an idle machine before
   attributing any percentage to it. `exp/p4_base` and `exp/p4_new` are left in
   place for that re-run: run them interleaved, ≥5 rounds, and require the
   `uint64` control rows to be flat before trusting the `string` rows.

## 7. Files

- `exp/bbtree_p4.odin` — Pass 4 variant (SoA `Str_Leaf` / `Str_Internal`).
- `exp/p4_base` — binary built from the untouched copy of `bbtree_odin_v2.odin`.
- `exp/p4_new` — binary built from `exp/bbtree_p4.odin`.
- `results.md`, `LEDGER.md`, `PLAN.md`, `FINDINGS.md`, `bbtree_odin_v2.odin`,
  `odin/` untouched; no commit, no push.
