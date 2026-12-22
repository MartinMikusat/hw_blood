# W9 — Blood CLI scale stress (adversarial inputs vs baselines)

Date: 2026-12-22 · Host: macOS arm64, Apple M4 · Tools: `bjq 0.1.1`, `bawk 0.1.1`, `bgrep 0.1.7`, `bdu 0.1.1` (`~/.local/bin/`)
Baselines: `jq 1.8.2`, `rg 15.2.0` (`/opt/homebrew/bin/`), `/usr/bin/awk`, `/usr/bin/du` (BSD)

Method: inputs generated under `mktemp -d` (`/tmp/w9stress.L0PkkN`, retained with `run.py`/`run2.py`/`results2.json`); every run wrapped in `/usr/bin/timeout 15`; peak RSS from `/usr/bin/time -l` (`<n>  maximum resident set size`, bytes → MiB) around the timeout wrapper; wall time from Python `time.time()` around the subprocess; 3 repetitions per command, medians reported. stdout compared byte-for-byte between Blood tool and baseline. Known `bjq group_by` 870 MiB bug intentionally not retested.

## TL;DR

- **No crashes, hangs, OOMs, or timeouts in any of the 4 tests.** Every run exited 0 well under the 15 s cap (worst median 0.311 s).
- **One NEW parity bug:** `bdu -s` (bare) reports KiB instead of BSD `du`'s default 512-byte blocks — exactly **2× too small** (160000 vs 80000). `-s -k`, `-s -m`, `-c -s -k` all match `du`.
- Blood tools were faster on wall-clock in tests 1, 2, 4 and at parity in test 3, at 1.1–2.8× the (small) baseline RSS.

## Results

| # | Test | Baseline wall / RSS | Blood wall / RSS | stdout equal | rc |
|---|------|--------------------|------------------|--------------|----|
| 1a | `keys \| length`, 100k-key object | jq 0.311 s / 25.2 MiB | bjq 0.066 s / 27.0 MiB | yes (`100000`) | 0/0 |
| 1b | `del(.k0)`, 100k-key object | jq 0.284 s / 27.4 MiB | bjq 0.147 s / 40.9 MiB | yes (1,877,772 B, 100,001 lines) | 0/0 |
| 2 | 100k rows, 20k-key map, delete half, `END` count | awk 0.163 s / 3.4 MiB | bawk 0.054 s / 6.8 MiB | yes (`10000`) | 0/0 |
| 3 | 2000-branch alternation on 5 MiB text | rg 0.050 s / 7.9 MiB | bgrep 0.060 s / 14.8 MiB | yes (5,242,922 B, 64,854 lines) | 0/0 |
| 4a | `du -s -k`, 20k×1-byte files / 200 dirs | du 0.228 s / 1.4 MiB | bdu 0.191 s / 4.0 MiB | yes (`80000`) | 0/0 |
| 4b | `du -s` (bare), same tree | du 0.251 s / 1.4 MiB → `160000` | bdu 0.237 s / 4.0 MiB → `80000` | **no (2× off)** | 0/0 |

Wall ratios (Blood ÷ baseline): 1a 0.21×, 1b 0.52×, 2 0.33×, 3 1.20×, 4a 0.84×. RSS ratios: 1a 1.07×, 1b 1.49×, 2 2.03×, 3 1.87×, 4 2.80×. Absolute Blood RSS stayed ≤ 40.9 MiB everywhere — no pathological allocation at these scales. (Sub-0.1 s medians carry ±0.1 s timer noise; treat test-3/test-4 wall deltas as parity.)

## Adversarial inputs

1. **bjq:** single JSON object `{"k0":0,…,"k99999":99999}` (1,477,781 B). Filters `keys | length` and `del(.k0)`. Both outputs byte-identical to jq; `del(.k0)` RSS 40.9 MiB vs jq 27.4 MiB is the largest Blood overhead seen, still unremarkable.
2. **bawk:** 100,000 rows `key<i%20000> val<i>` (1,733,340 B), program `{a[$1]=$2} END { for (i=0;i<20000;i+=2) delete a["key"i]; n=0; for (k in a) n++; print n }` — 20,000 unique keys inserted (each overwritten 5×), half deleted, remaining count printed. Both print `10000`; bawk 3× faster, 2× RSS of `/usr/bin/awk`.
3. **bgrep:** pattern `w0|w1|…|w1999` (10,889 chars, 2,000 branches) against 5,242,922 B / 64,854-line text where every line matches. Both tools emit the entire file byte-identically (5,242,922 B); ~0.05–0.06 s, no regex-compile blowup, no quadratic scan. bgrep RSS 14.8 MiB vs rg 7.9 MiB.
4. **bdu:** 200 subdirs × 100 files × 1 byte (`x`), 20,000 files / 201 dirs. `stat`: 1 B file, 8×512 B blocks, 4096 B cluster ⇒ true disk total 81,920,000 B = 80,000 KiB = 160,000×512 B. `-s -k` parity exact; bare `-s` diverges (below). `bdu` with no flags prints its human ranked report (by design, not `du`-compatible) and reported the same tree as `total=78.1 MiB (disk; apparent=19.5 KiB) files=20000 dirs=201 errors=0` in 0.086 s single-shot.

## NEW finding: `bdu -s` uses KiB where BSD `du -s` uses 512-byte blocks

Verified three ways (full tree ×3 reps, single subdir, arithmetic):

```
$ du -s    manyfiles        # 160000
$ du -s -k manyfiles        #  80000
$ bdu -s   manyfiles        #  80000   <- same as -k
$ bdu -s -k manyfiles       #  80000
$ du -s    manyfiles/sub000 #    800   (100 files × 8 blocks × 512 B / 512)
$ bdu -s   manyfiles/sub000 #    400
```

`bdu --help` documents `-s, --summarize  print one total line per path (du-style)` and `-k  print 1K blocks (du-style)`, but never states that bare `-s` implies `-k`; BSD/POSIX `du` default unit is 512 B. Any script parsing `du -s` output (or substituting `bdu -s`) silently gets half the correct total. Variants checked and **matching**: `-s -m` (79 = 79), `-c -s -k` (80000 + `total` line, both). `-s -b`: BSD `du` rejects `-b` (usage error); `bdu` accepts it (20000 apparent bytes, GNU-style extension) — noted, not counted as a defect.

Suggested fix: make bare `bdu -s` emit 512-byte blocks like `du` (i.e. `-k` value ×2), or document/test the divergence as intentional.

## Caveats

- One machine (M4), warm page cache for tests 1–3 (files ≪ RAM); test 4 is syscall-bound, so its wall mainly measures traversal.
- RSS via `time -l` around `timeout` reports the waited child's `ru_maxrss`; cross-checked on jq directly (25.9 MiB direct vs 25.2 MiB wrapped) — close enough that cross-tool comparisons stand, absolute values ±10%.
- Scales are as specified in the task (100k keys/rows, 2,000 branches/5 MiB, 20k files); nothing here probes 10× beyond them.
