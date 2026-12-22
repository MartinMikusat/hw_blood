# Odin vs Blood CLI Benchmark Plan

Goal: build clean, byte-for-byte compatible Odin implementations of Blood's CLI showcase tools, starting with the smallest scope and escalating to parsing/compute and regex search. Every stage must match baseline output (`du`, `jq`, `awk`, `fd`, `rg`) **before** counting any timing win.

Benchmark baselines (from [cli_results.md](cli_results.md) and [bench_bgrep.md](bench_bgrep.md)):
- Corpus A (filesystem): `/Users/martin/projects/hw_asgard` (~7,935 git-tracked / ~103,830 total files)
- Corpus B (NDJSON): `testdata/access.ndjson` (150k records, 15.9 MB)
- Corpus C (CSV): `testdata/logs.csv` (300k rows, 10.8 MB)
- Harness: `/usr/bin/time -l` (peak RSS) + `hyperfine` (≥10 runs, warm cache, stdout piped)

---

## Stage 1 — `odu` vs `bdu` (filesystem syscalls + concurrency)
**Why first:** Smallest complete tool (~150–250 LOC), zero parser complexity, true apples-to-apples parity with `bdu` and `/usr/bin/du -sk`.

- **Target to beat:** `bdu --no-tui` at **155.2 ms / 9.0 MiB RSS** (vs `/usr/bin/du -sk` 877.2 ms / 2.1 MiB RSS).
- **Odin architecture:**
  - Single-file package under `odin/odu/`.
  - macOS `getattrlistbulk` to fetch `ATTR_CMN_NAME`, `ATTR_CMN_OBJTYPE`, `ATTR_CMN_FILEID`, and `ATTR_FILE_ALLOCSIZE` in one syscall per directory batch (eliminates per-file `lstat`).
  - Fixed-size worker pool with a bounded work-stealing/mutex+condvar directory queue and per-worker arena buffers.
  - Hardlink dedup via `dev` + `ino` flat open-addressed hash table (skip if `nlink <= 1` when fetched).
  - Flags: default total + `-sk` / `--json` (`{"total_bytes": ...}`).
- **Parity gate:** Exact `total_bytes` match against `bdu --json .` and `du -sk . * 1024` on `hw_asgard`.
- **Stretch:** Compare `getattrlistbulk` vs standard `readdir`+`lstat` to quantify how much of the win is the syscall vs Odin codegen.

## Stage 2 — `ojq` subset vs `bjq` (JSON parsing + memory layout)
**Why second:** Pure CPU + memory layout test with a massive exposed weakness (`bjq group_by` uses **870.2 MiB RSS** on a 15.9 MB file).

- **Targets to beat:**
  - `-s length`: **30.9 ms / 2.9 MiB RSS**
  - `select(.status >= 400) | {id: .user.id, path, ms}`: **49.9 ms / 3.1 MiB RSS**
  - `.ms |= (. * 2)`: **270.5 ms / 3.3 MiB RSS**
  - `group_by(.status) | map({s: .[0].status, n: length})`: **787.8 ms / 870.2 MiB RSS**
- **Odin architecture:**
  - Single package under `odin/ojq/`.
  - Streaming line-oriented NDJSON scanner (zero-copy slices over reusable read buffer or `mmap`).
  - Compact tagged `Value` or lazy field extractor for streaming queries; arena-backed storage for `-s` / `group_by`.
  - Phase 2a: Direct compiled queries (validates peak Odin ceiling vs `bjq`).
  - Phase 2b: Minimal filter AST/bytecode interpreter so the benchmark stays apples-to-apples with `bjq`.
- **Parity gate:** Exact SHA-256 match against `jq` and `bjq` on all 4 queries over `testdata/access.ndjson`.

## Stage 3 — `oawk` subset vs `bawk` (scanning + arithmetic + hash map)
**Why third:** Tight inner-loop throughput test (~410 MB/s baseline on `bawk sum col3`).

- **Targets to beat (300k CSV, 10.8 MB):**
  - `sum col3`: **26.2 ms / 2.8 MiB RSS**
  - `filter+count`: **36.4 ms / 2.9 MiB RSS**
  - `freq map`: **38.6 ms / 2.9 MiB RSS**
  - `gsub`: **105.1 ms / 3.0 MiB RSS**
- **Odin architecture:**
  - Package under `odin/oawk/`.
  - Chunked/mmap input with NEON/`#simd[16]u8` newline and delimiter scanning.
  - Branchless/fast `u64` integer parser for numeric fields; flat open-addressed string-interned map for `freq map`.
  - Phase 3a: Fixed-query baseline to measure hardware ceiling.
  - Phase 3b: Minimal AWK program parser + bytecode evaluator for apples-to-apples comparison.
- **Parity gate:** Exact SHA-256 match against `bawk` and `/usr/bin/awk` (sorted output for `freq map`).

## Stage 4 — `ofd` vs `bfd` (parallel walk + `.gitignore` + formatting)
**Why fourth:** Builds directly on Stage 1's `getattrlistbulk` walker, adding glob/extension/type filters and `.gitignore` rule evaluation.

- **Targets to beat (`hw_asgard`):**
  - `-j 1`: **22.6 ms / 3.7 MiB RSS**
  - `-H -I` (103k files): **153.6 ms / 7.0 MiB RSS**
  - default (7.9k files): **18.7 ms / 6.2 MiB RSS**
  - `-e odin` / `-t l`: **16.9 ms / 15.9 ms**
- **Odin architecture:**
  - Reuse Stage 1 walker under `odin/ofd/`.
  - Stack/arena-built relative path strings with single-syscall batched output writes.
  - Fast `.gitignore` matcher (hierarchical rule stack, literal/prefix/suffix/glob fast paths).
- **Parity gate:** Exact sorted SHA-256 match against `bfd` and `fd` on all 5 flags.

## Stage 5 — `ogrep` vs `bgrep` (SIMD search + regex + `-P`)
**Why last:** Largest surface area (literal SIMD, DFA regex, backrefs/lookaround, `.gz`, Unicode).

- **Targets to beat (`hw_asgard`):**
  - literal `proc(`: **79.2 ms** (`-j 1`: **506.9 ms**)
  - `-c 'error'`: **56.1 ms** (`-j 1`: **362.7 ms**)
  - `-l 'error'`: **62.1 ms**
  - `-P backref` (`([a-z]{3})_\1`): **125.1 ms** (`-j 1`: **734.1 ms**) — *already slower than `rg`!*
  - `-z ERROR` (50 MB `.gz`): **64.6 ms / 4.8 MiB RSS**
- **Odin architecture:**
  - Reuse Stage 4 walker under `odin/ogrep/`.
  - Start with literal `#simd` (`memmem`/two-byte anchor) + buffered output batching + `-c`/`-l`.
  - Add lazy DFA for alternations (`TODO|FIXME|HACK`), then targeted backtracking for `-P`.
- **Parity gate:** Exact sorted SHA-256 match against `bgrep` and `rg` across `hw_asgard`.

---

## Execution Rules
- Build Odin with `-o:speed` (verify parity on `-debug` too if needed).
- Extend `suite_cli.py` (or add `suite_odin.py`) so every stage outputs a side-by-side table: `Odin` vs `Blood` vs `Baseline` (ms, peak MiB RSS, SHA-256 parity).
- Keep each stage self-contained and commit/record findings before moving to the next.
- Separate "raw Odin ceiling" (fixed query) from "apples-to-apples" (parsed query/flags) wherever applicable so comparisons stay honest.
