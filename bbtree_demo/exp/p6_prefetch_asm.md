# Pass 6 — uint64 point lookup

Saved fixed probes with both prefetch hints. This combination lowered all four medians in three interleaved rounds after screening ended. Sequential improved in every pair. Random regressed in round two. High shared load and the slow third baseline make the effect size uncertain. The separate waves cannot isolate the contribution of prefetch. Sequential medians remain above the supplied Blood references of 59.00 and 43.84 ns/op.

| Round | Build | Seq hit | Seq miss | Random hit | Random miss | 1 min load |
|---|---|---:|---:|---:|---:|---:|
|1|Base|75.54|85.73|241.29|211.99|42.28|
|1|Saved|63.79|54.08|199.17|200.49|41.46|
|2|Base|110.91|79.15|235.21|207.88|40.78|
|2|Saved|58.00|58.47|390.78|255.51|42.32|
|3|Base|167.64|210.61|233.50|274.65|41.97|
|3|Saved|60.29|72.50|155.21|149.37|40.69|
|Median|Base|110.91|85.73|235.21|211.99||
|Median|Saved|60.29|58.47|199.17|200.49||
|Change|%|-45.64|-31.80|-15.32|-5.42||

## Method

Darwin arm64, upstream Odin dev-2026-12-nightly 709b1cf. Built the original and the experimental copy separately with `HW_ODIN_COMPILER=upstream odin build <file> -file -o:speed -no-bounds-check -define:ORDER=32 -define:I_ORDER=64 -out:<binary>`. All times are uint64 ns/op at printed precision. Each process ran unit tests and both million-key suites. Every suite passed the four million-count assertions (misses, smisses, dels, sdels). hits, bsum, shits and sbsum each equaled 499999500000. Initial uptime load averages were 48.86, 43.15, 41.02.

## Single-run screening

| Change | Seq hit | Seq miss | Random hit | Random miss |
|---|---:|---:|---:|---:|
| Base |91.60|84.93|174.77|188.63|
| Fixed probes + integer increments |80.87|80.72|1089.27|477.89|
| Integer increments only |78.89|82.23|307.15|405.40|
| Both prefetch sites only |79.42|76.98|240.82|197.66|
| Binary leaf via u64_find_ge |71.72|75.33|276.11|261.03|
| Explicit direct SIMD loads |72.74|74.07|424.10|334.43|
| Fixed probes + increments + both hints |65.71|55.38|193.91|175.63|

## Fixed probes without prefetch

This first interleaved comparison overlapped later screening builds and runs. Treat it as exploratory. Random miss median rose 29.22%.

| Round | Build | Seq hit | Seq miss | Random hit | Random miss | 1 min load |
|---|---|---:|---:|---:|---:|---:|
|1|Base|93.00|116.70|285.74|208.71|36.75|
|1|Fixed|54.14|60.72|188.94|142.34|40.78|
|2|Base|90.15|96.11|407.55|251.81|42.80|
|2|Fixed|60.57|68.74|278.92|790.78|41.98|
|3|Base|79.39|89.79|162.13|204.39|41.82|
|3|Fixed|49.47|55.34|217.74|269.69|41.52|
|Median|Base|90.15|96.11|285.74|208.71||
|Median|Fixed|54.14|60.72|217.74|269.69||

## ARM64 findings

All four requested procedures inline into run_suite. nm and otool -tvV show three costs in the baseline hit loop.

1. u64_find_gt_internal uses dependent loads with csel and cinc for full nodes. Partial nodes loop at 0x100014b84 with b.gt and a final bounds branch. Integer increments alone gave identical hit and miss instructions after address normalization. For n from 32 through 63, probe index n − 32 and advance by n − 31 on success. At most 31 separators remain to resolve. Steps 16, 8, 4, 2 and 1 use conditional selects and an increment without a loop. A separate rank model checked every possible result for each such n. Smaller nodes keep the loop and full nodes retain child 64.
2. u64_descend loads the child index and tests the leaf flag with cbnz. Each level depends on the preceding child. Locality 3 generated prfm pldl1keep for the selected internal or leaf address, with little lead time before demand.
3. simd_match_tags already loads both halves with ldp q1, q2 at 0x100014a28 and two cmeq.16b comparisons. Four scalar multiplies pack the mask. Only ORDER 16 has the helper early return. Explicit pointer casts produced identical normalized lookup instructions. u64_get branches on the live mask, then uses rbit and clz and checks the key for collisions. No tag array copies or probe spills were visible. The hit accumulator stores to the stack at 0x1000149fc.

Asgard grouped standalone files and flagged duplicate declarations. The file outline parsed successfully. Upstream single-file builds and executable assertions supplied validation.

