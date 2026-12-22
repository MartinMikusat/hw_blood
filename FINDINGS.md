# Blood Evaluation Findings

Environment: macOS arm64 (`Darwin`), Blood `v0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`.
Baselines: `ripgrep 15.2.0 (+pcre2)`, `fd`, `/usr/bin/du`, `jq`, `/usr/bin/awk` (macOS One True AWK), Apple `clang 21.0.0`.
Primary repo corpus: `/Users/martin/projects/hw_asgard` (~7,935 tracked / ~103,830 total files).
Total worker reports: 23 files in [probes/](probes/) (all reproduced independently with minimal repros and exit codes).

## Executive Summary (45-Minute Autonomous Bug Hunt)

- **Strengths that genuinely hold up:** Blood's **ownership/borrow checker** rejected every adversarial aliasing/escape probe with zero crashes or soundness holes; **incremental test caching** never returned a false cached pass (host-effect tests always re-run, transitive/refinement edits invalidate properly); **crypto primitives** (SHA-256, Blake3, HMAC-SHA256, SHA-512, Blake2b, AES-GCM, ChaCha20-Poly1305) matched RFC/Python/Node oracles; **`@overflow(wrap)`** hits C parity on Collatz; and the **CLI tools** (`bgrep`, `bfd`, `bdu`, `bjq`, `bawk`) beat their baselines on most workloads with strong parity.
- **Highest-severity bugs found:**
  1. **Silent hang:** `with_timeout(1s)` around blocked `Channel.recv` hangs indefinitely (`exit 124`) ([w1_stdlib_effects_concurrency.md](probes/w1_stdlib_effects_concurrency.md)).
  2. **Silent hang:** Deterministic fibers (`Tasks.Deterministic` + `SimClock`) hang forever under native `blood run` (`exit 124`) with no check/run refusal ([w2_concurrency_simd_json.md](probes/w2_concurrency_simd_json.md)).
  3. **Wasm trap:** `wasm32-unknown-unknown` builds succeed (`ok`, imports `[]`) even when writing to stdout (including `blood new hello`), then trap `unreachable` in Node ([w2_derives_ffi_wasm.md](probes/w2_derives_ffi_wasm.md)).
  4. **Silent signal loss:** Subprocess exit status drops `SIGKILL`/`SIGTERM`/`SIGSEGV` and reports `code(1)` on macOS ([w6_text_collections_process.md](probes/w6_text_collections_process.md)).
  5. **Solve-time failure after `check` OK:** Generic recursive enum `enum Tree<T> { Leaf, Node(Box<Tree<T>>) }` passes `blood check`, then fails `blood test` (`rc=2`) with `[solve] unsupported link: generic_in_concrete` ([w3_generics_traits_match.md](probes/w3_generics_traits_match.md)).
  6. **Broken tooling promises:** `blood lsp` advertises 4 providers that return `null`/`[]` (0/182 hover/def hits); `blood lint --fix` is a silent no-op; `blood test --last` exits `0` on failure ([w5_blood_lsp_and_diagnostics.md](probes/w5_blood_lsp_and_diagnostics.md)); `blood bench` fails if package is named `b` ([w3_cli_derive_pkg_bench.md](probes/w3_cli_derive_pkg_bench.md)); `blood pkg add <pkg> --offline` fails for nearly every bundled package except `verify` ([w4_std_misc_and_packages.md](probes/w4_std_misc_and_packages.md)); `blood guide std` has 4 wrong names and `blood guide ffi`'s `@derive(abi.C)` is unbound ([w7_net_io_fs_live.md](probes/w7_net_io_fs_live.md), [w8_docs_examples_audit.md](probes/w8_docs_examples_audit.md)).
  7. **CLI tool real bugs:** `bjq` misses 37+ `jq` builtins, hard-caps JSON at 128 levels (from `std.json`), and hits **870 MiB RSS** on `group_by`; `bdu --json` drops stdout on `chmod 000` and ignores `-L` symlink cycles; `bfd -g '['` silently exits `0`, `-x` times out at 5k files, `-X` duplicates fixed args at 4096; `bawk` lacks hex coercion and uses codepoint instead of byte semantics ([w1_cli_tools_deep_bugs.md](probes/w1_cli_tools_deep_bugs.md)).
  8. **Blood vs C codegen nuance:** Explicit SIMD beats *auto-vectorized* C (1.50×), but loses to **explicit NEON C** (1.47× slower) because `std.simd.u8x32` lacks `eq`/`eq_mask`; scalar Collatz trails C by 1.38× unless `@overflow(wrap)` is added; cold compiles are 10–18× slower than `clang` ([w5_blood_codegen_vs_c.md](probes/w5_blood_codegen_vs_c.md), [w6_codegen_wrap_neon.md](probes/w6_codegen_wrap_neon.md)).

---

## 1. Real Bugs, Gaps & Regressions Found

### `bjq` v0.1.1
- **Missing `jq` type-filter builtins (`rc=3`):** `numbers`, `strings`, `objects`, `arrays`, `booleans`, `nulls`, and `scalars` all fail with `compile error: a name that is not a builtin`. `values`, `..`, and `def` work; workaround is `select(type == "number")`.
- **30+ other missing `jq` builtins (`rc=3`):** `recurse`, `flatten`, `paths`, `path`, `getpath`, `setpath`, `delpaths`, `any`, `all`, `with_entries`, `pick`, `env`, `nan`, `infinite`, `isnan`, `tostream`, `fromstream`, `builtins`, `input`, `inputs`, `halt`, `halt_error`, `strptime`, `gmtime`, `mktime`, `now`, `pow`, `hypot`, `fma`, `drem`, `ldexp`, `debug`, `input_filename`, plus `label`/`break`. (Detail: [probes/w1_cli_tools_deep_bugs.md](probes/w1_cli_tools_deep_bugs.md).)
- **Parser & semantic bugs:** `split/2` fails to parse (`unexpected end of query`, `rc=3`); `limit(1.5; .[])` truncates instead of counting down (`1` vs `1\n2`); **hard 128-level JSON nesting limit** (depth 129 fails `invalid JSON` vs `jq` 5,000+); `ltrimstr`/`rtrimstr` silently accept non-strings; `tonumber` accepts surrounding whitespace (`" 12 "`); `combinations(-1)` errors instead of returning `[]`; `-0` prints `-0` instead of `0`. Missing flags: `--stream`, `--indent`, `--tab`, `-a/--ascii-output`, `--seq`.
- **Memory & speed regression on `group_by`:** On 150k NDJSON (`testdata/access.ndjson`, 15.9 MB), `bjq group_by` spiked to **870.2 MiB RSS** (3.7× more RAM than `jq`'s 232.5 MiB) and only achieved **1.40×** speedup (787.8 ms vs 1,100.3 ms; marketing claims 3.9×).

### `bdu` v0.1.1
- **Unreadable directory drops stdout under `--json`:** With a `chmod 000` subdirectory (`./noaccess`), `bdu --json .` exits `1` and writes **nothing to stdout** (`bdu: cannot access './noaccess': Permission denied`). `/usr/bin/du -sk .` logs the error to stderr, still prints the partial total, and exits `1`.
- **Symlink cycle under `-L` silently succeeds (`rc=0`, `errors=0`):** `du -k -s -L` reports the cycle and exits `1`.
- **`-L` under-counts dereferenced targets:** `bdu -s -L` deduplicates the inode (`8` vs `du`'s `16`). Broken symlink under `-L` exits `1` vs `du`'s `0`. Export `-o -` omits `dsize` on symlink entries.
- **Bare `bdu -s` is 2× off vs macOS `/usr/bin/du -s`:** On 20k 1-byte files, `bdu -s` reports `80000` (KiB) while BSD `du -s` defaults to 512-byte blocks (`160000`). `-s -k`, `-s -m`, and `-c -s -k` match. (Detail: [probes/w9_cli_scale_stress.md](probes/w9_cli_scale_stress.md).)

### `bfd` v0.1.2
- **Malformed `-g` glob silently exits `0`** (`bfd -g '[' .` produces no error; `fd` exits `1`).
- **`-x` is ~5.5× slower than `fd` and times out at 5,000 files** (`1,000` files: `8.39 s` vs `1.53 s`; `-j 1`: `9.38 s`; `5,000` files: `timeout 20` killed, `rc=124`).
- **`-X` splits at 4,096 results and duplicates fixed args** (`bfd -X echo {} . | wc -w` = `5002` vs `fd` `5001`).
- **`--color always` emits no ANSI codes.** Missing flags (`rc=2`): `--owner`, `--hyperlink`, `--format`, `--search-path`, `--ignore-file`.

### `bawk` v0.1.1
- **No hex/float-literal string coercion:** `"0x10"+0` = `0` (vs `/usr/bin/awk` `16`); `"inf"+0`/`"nan"+0` = `0`.
- **UTF-8 codepoint semantics instead of POSIX bytes** for `length`, `index`, `substr`, `printf "%c"`, and `RSTART`/`RLENGTH` after multibyte text.
- **Other diffs:** retains NUL bytes inside records; negative `%x`/`%u` formats as 64-bit unsigned (vs `0`); unknown `printf "%z"` aborts `rc=2` with no output; accepts chained `1<2<3`. (Deep recursion fails cleanly `rc=2` where macOS `awk` SIGSEGVs `139`.)

### `bgrep` v0.1.7
- **45 missing `--long` flags** (104 vs `rg`'s 149): mostly `--no-*` negation pairs plus documented omissions (`--pre`, `--pre-glob`, `--generate`, `--debug`, `--trace`, `--dfa-size-limit`, `--regex-size-limit`, `--stop-on-nonmatch`, `--colors`, `--hostname-bin`, `--pcre2-version`).
- **`-T rs` strictness mismatch:** `bgrep` accepts `-T rs` as an alias for Rust (`rc=0`); `rg` rejects it (`rc=2`, expects `rust`).
- **`-P` recursion `(?R)`:** cleanly refused (`rc=2`, `an unknown group prefix is refused`), matching documented limits.
- **Performance regressions vs `rg 15.2.0`:**
  - `hw_asgard` `-P` backref (`([a-z]{3})_\1`): **0.85×** parallel (125.1 ms vs 106.5 ms) and **0.76×** with `-j 1` (734.1 ms vs 557.8 ms). Does not match the claimed 39.7×.
  - `hw_asgard` `-U` multiline (`if .*\n.*return`): **0.59×** (292.1 ms vs 172.2 ms).
  - 94.4 MB single file anchored `^2026.*ERROR`: **0.94×** (105.8 ms vs 99.0 ms).
  - `hw_asgard` `-P` lookbehind (`(?<=return )true`): large outlier variance (`116.8 ± 142.0 ms`, max `863.8 ms`, min `57.1 ms` vs `rg` min `100.3 ms`).

### Blood compiler / VM (`v0.0.19`)
- **Host effects not supported on VM engine:** `blood test --engine vm` passed 5/7 probes and refused the 2 `provide { std.sys.MemFs / std.sim.SimDisk }` tests (`host effects require native execution`, exit `2`). Both pass on default native and `--guard` runs.
- **`@budget` traps on `--engine vm` misreported as `gap`/`refused` (exit `2`):** `heap_budget_exceeded` reports `trap 10` and `step_budget_exceeded` reports `trap 7` (`the VM stopped without a verdict`), exiting `2` instead of failing with exit `1` like native `--dev`/`--release`. (Detail: [probes/w1_verify_fuzz_refinements.md](probes/w1_verify_fuzz_refinements.md).)
- **Deterministic fibers (`Tasks.Deterministic` + `SimClock`) hang forever under native `blood run`:** Three shapes all printed `before` then timed out (`EXIT:124` at `timeout 15`); neither `blood check` nor `blood run` rejects the VM-only layer. (Detail: [probes/w2_concurrency_simd_json.md](probes/w2_concurrency_simd_json.md).)
- **`std.json` hard depth cutoff is exactly 128** across `Value.parse_bytes`, `format_pretty`, and `Cursor.skip_value` (129+ returns `Bad`, no crash) — this explains `bjq`'s 128-level limit too.
- **`std.simd` load/lane OOB verified clean:** Unaligned loads, `load_tail` padding, wrapping/saturating arithmetic all work; every OOB case traps cleanly (`exit 101`).
- **`std.SecureMap` wiring:** Working provider is `provide { std.sys.Random.Live }`, not the bare service.
- **`blood lint` & `blood map` falsely mark private `fn`s as `pub`:** In `lang_probe/main.blood`, only `main` is `pub fn`, yet `blood map .` reports `defs=8 pub=8` and `blood lint` exits `1` warning that all 6 private helpers "`is public and tested, but no production code reaches it`".
- **`blood show` prints a bogus semicolon** on `namespace lang_probe;` when the source file has none.
- **Niche packing gaps for refinements:** Only unsigned contiguous predicates (`Month`, `Band`, `NonZero`, `NonMax`) pack `Option<T>` into 1 byte. Signed refinements (`i8 where self >= -5 && self <= 5`, `i8 >= 0`, `i8 < 0`) and non-contiguous/hole unsigned refinements (`u8 != 5`, `u8 == 5 || 10`, `u8 % 2 == 0`) all take **2 bytes**.
- **VM `--trace` refuses `verify.property` tests** with `host effects require native execution`.
- **Binary sizes verified:** `hello` Wasm `3.1 KB`; `lang_probe` `--dev` `4.3 MB`, `--opt 3` `133 KB`, `--opt 3 --lto full` `99 KB`.
- **CLI tooling latency on tiny 8-def package:** `blood map .` took 7.3 s and `blood show --callers quarter` took 5.0 s (scans all 3,922 `std` defs). `--emit ir` refuses to combine with `--opt`.
- **Diagnostic / ergonomics gaps** (detail: [probes/w1_ownership_gaps.md](probes/w1_ownership_gaps.md)):
  - Passing a capturing closure literal to `fn(u64) -> u64` fails with a misleading message telling you to pass a closure literal directly (which you already did) instead of saying `fn(..)` cannot capture.
  - Writing `fails { ... }` before `needs { ... }` gives only `syntax_error: expected braced item body` with no mention of clause order.
  - `block_expand` refusal on escaping local inside a callback doesn't name the escaping local or target container.
  - `std.Vec.take(mut v, i)` leaves `std.Default` in the slot and keeps `len` (documented, but easy to miss).
- **Stdlib, effects & concurrency bugs** (detail: [probes/w1_stdlib_effects_concurrency.md](probes/w1_stdlib_effects_concurrency.md)):
  - **`with_timeout(1s)` hangs forever on a blocked `Channel.recv`** (killed by `timeout 10`, exit `124`, no output) instead of failing with `Timeout`; same shape around `sleep` works.
  - **Contradictory catch diagnostic with `with_timeout`:** a `std.sync.ChannelClosed` catch arm is rejected as `unreachable_catch_arm`, yet removing it makes `_ => ?` demand `ChannelClosed` in the enclosing `fails` row.
  - **Lone UTF-16 surrogates in JSON strings silently decode to `U+FFFD`** (`\uD83D`, `\uDE00`, `\uD83D\u0041`) instead of returning `std.json.Bad`. (`std.text.from_utf8_slice` rejects surrogate bytes properly.)
  - **`std.num.parse_f64("1e999")` returns `inf`** instead of failing, inconsistent with `std.json.decode<f64>("1e999")` (which rejects it as `Bad`).
  - **`std.num.parse_u64("+42")` accepts a leading `+`** (unlike JSON and strict decimal parsers).
  - **`std.SecureMap.new` requires `std.sys.Random`**, not mentioned in `blood guide std` or `blood guide traps`.
  - **`std.json.format_pretty` rejects 5,000-deep nesting gracefully (`Bad`)**, but the depth cutoff is undocumented.
- **Derives, FFI & WebAssembly bugs** (detail: [probes/w2_derives_ffi_wasm.md](probes/w2_derives_ffi_wasm.md)):
  - **HIGH — `wasm32-unknown-unknown` stdout write builds `ok`, then traps `unreachable` in Node:** Any program calling `std.sys.Stdio.write_out` (including the default `blood new` `hello` program) compiles with exit `0` and imports `[]`, then traps `RuntimeError: unreachable` when `e.main()` runs in Node 26.9.0. Empty `main` and `--emit cdylib` Wasm work.
  - **MEDIUM — Documented `@derive(abi.C)` is unbound:** The example from `blood guide ffi` fails `blood check` and `blood build` with `unbound_name: abi.C is not bound; did you mean std.f32.E or std.f64.E?`. Dropping `abi.C` lets `--emit-header` succeed.
  - **LOW — `bind.Pack` `pack()` diagnostic omits types:** Passing `Vec<u8>` or `Bytes` to `q.pack(mut out)` fails with `type_mismatch` showing no expected/found types (requires `buf<u8>` from `std.buf.new<u8>()`, undocumented in guide).
  - Note: `@derive(std.Json)`, `@derive(std.SoA)`, `@derive(bind.Pack)`, and native C interop (`cdylib`/`staticlib` + `--emit-header`) all passed.
- **CLI derive, workspace & `blood bench`/`profile` bugs** (detail: [probes/w3_cli_derive_pkg_bench.md](probes/w3_cli_derive_pkg_bench.md)):
  - **HIGH — `blood bench` fails to compile for a package named `b`:** The generated driver's local `b` (`std.perf.Bencher`) shadows the package namespace (`b.bench_work(mut b)` → `no method .bench_work on std.perf.Bencher`). Renaming the package passes.
  - **HIGH (check intent) — Undeclared workspace deps & two-way package cycle allowed:** `app1` can call `lib2.greet()` without listing `lib2` in `deps` (even after `blood pkg remove lib1`), allowing a two-way cycle `lib1 ↔ lib2` that `blood pkg add` rejects when declared.
  - **MEDIUM — `@derive(cli.Command)` short flag `-n=-3` keeps `=` in value:** Rejected as `invalid value '=-3' for '--num <NUM>'` (also `-vn=3`); `--num=-3` and `-n -3` work.
  - **LOW — Cross-package `priv fn` error:** Calling `lib1.secret()` from `app1` reports `unbound_name: lib1.secret is not bound; did you mean std.crypto.Secret?` instead of a privacy error.
  - **LOW — UX quirks:** Repeated bool flag (`-v -v`) accepted; `help <subcommand>` unrecognized; `blood profile --fn` gives no inlining hint when `NOT_FOUND`.
- **Generics, traits, recursive enums & match bugs** (detail: [probes/w3_generics_traits_match.md](probes/w3_generics_traits_match.md)):
  - **HIGH — Generic recursive enums pass `blood check` then break at solve time:** `pub enum Tree<T> { Leaf, Node(Box<Tree<T>>) }` gives `ok: check` (`rc=0`), then `blood test` exits `2` with raw internal text `[solve] unsupported link: generic_in_concrete (std.Box.get)` (non-recursive generic `Box<Enum<u64>>` and `Box<Struct<u64>>` work).
  - **MEDIUM — Refined-type literal coercion missing in tuples and generic method args:** `direct(1)`, `Date { m: 1 }`, `[Month; 3]`, and `Wrap.M(3)` all pass, while `bucket((1, 5))` fails `type_mismatch: expected (Month, u8), found (u8, u8)` and `Vec.new<Month>().push(4)` fails `expected Month, found u8`.
  - **LOW — Misleading unreachable-arm diagnostic on refinements:** `0 => "zero"` as the *first* arm of a `Month` match says "an earlier `match` arm already covers this one... move it above the arm that swallows it".
  - **LOW — `"$v.len()"` silently produces `"[1].len()"`** with no warning suggesting `${v.len()}`.
  - **INFO — No associated types in traits** (`expected fn, found type`).
- **Compiler & toolchain edge cases** (detail: [probes/w3_blood_compiler_edge.md](probes/w3_blood_compiler_edge.md)):
  - **LOW — Direct recursive struct slips past `check` only when unused:** `pub struct S { s: S }` passes `blood check` / `blood run` when unused, but calling `std.mem.size_of<S>()` cleanly rejects it with `[contract] unsupported_type: it holds itself by value, so its size is infinite`. Notably, `pub struct S { s: Option<S> }` compiles and runs with `size_of<S>() == 8`.
  - **LOW — `blood lsp` exits `1` silently on immediate EOF.**
  - **Verified clean:** `1u64 << 64u64` traps `shift_out_of_bounds` (`exit 101`); under `@overflow(wrap)` it masks to `1`.
  - **LOW — `blood build FILE.blood` rejects script paths** with `expected exactly one build entry: main.blood` (whereas `blood run main.blood` accepts them).
  - **LOW — `blood test --engine vm --show-output` refuses unconditionally** (`--engine vm cannot capture output; host effects require native execution`, exit `2`).
  - **LOW — `blood new --name foo.blood` accepts dotted package names** (`class` and `main` also accepted; `a-b`, `fn`, `test`, `std`, `123` rejected cleanly).
  - **Build modes verified on macOS arm64:** `--opt s` (`99 KB`), `--opt z` (`99 KB`), `--symbols` (`137 KB`), and `--pgo generate=/tmp/blood_pgo` (emits `default_*.profraw`, 39 KB) all succeed cleanly.
- **`std.sys.MemFs`, `TempDir`, `std.bytes` & `std.enc`** (detail: [probes/w3_fs_bytes_crypto_pgo.md](probes/w3_fs_bytes_crypto_pgo.md)):
  - **`MemFs` path normalization:** Absolute paths don't alias relative ones (`IoError tag 1`), `..` isn't folded, and `list("/")` returns empty while `list(".")` works. `?`-propagated `IoError` in tests reports only `tag 1` with no kind, path, or source line.
  - **`TempDir` test wiring:** Cannot combine `provide { std.sys.Env.Test }` with live `std.sys.Fs` (`unsupported construct: provide`, exit `2`).
  - **Misleading `Bytes` OOB trap message:** `slice_mut(0,3)` / `put_u32_le(1,7)` / `consume(3)` on a 2-byte buffer trap with `index 64 out of bounds for len 64` (internal capacity, not requested index/len).
  - **`Option<()>` has no `Eq` impl** (`assert r.skip(1u64) == .None` refused with `trait_impl`).
  - **`"\xff\xff"` in a `str` literal** says `hex escape must be ASCII` (works with `b"\xff\xff"`).
  - SHA-256 (incl. streaming), hex, and base64 edge cases all passed. (Blood's `blake3("abc")` matched the official vector `6437b3ac…5bd9d85`.)
- **`std.time`, `std.path`, `verify` & bundled packages** (detail: [probes/w4_std_misc_and_packages.md](probes/w4_std_misc_and_packages.md)):
  - **HIGH — `blood pkg add <pkg> --offline` fails for nearly every bundled package:** `csv`, `semver`, `color`, `fuzzy`, `diff`, `uint`, and `regex` all exit `1` with ~68 lines of raw `git` `unable to read sha1 file ...` errors and no summary; only `verify` installs offline from the shipped store.
  - **MEDIUM — `std.time.seconds(i64::MAX)` / `millis(i64::MAX)` trap `integer_overflow` (`exit 101`)**, while `nanos(u64::MAX)` saturates and `add` returns `fails { std.Overflow }`.
  - **LOW — `std.path.parent("a")` returns `""`** (also `"a/"`, `".."`); `join(".", "..") == "./.."`.
  - **LOW — `verify` ergonomics:** Missing `mut` on a trait-impl out-param gives a location-less `type_mismatch` pointing at the `impl` line; `ProofStats`/`Proof` lack `std.Show`. Model checking itself works accurately (4 states / 8 edges / deadlock detection).
  - **Verified clean:** `std.sort` / `sort_f64` (NaN, ±0.0, duplicates, 1000-equal, stability), `f64`/`f32` `Show` shortest round-trip.
- **`blood lsp`, `lint --fix`, `test --last` & `--store-branch`** (detail: [probes/w5_blood_lsp_and_diagnostics.md](probes/w5_blood_lsp_and_diagnostics.md)):
  - **HIGH — `blood lsp` advertises 4 providers that return nothing:** `hoverProvider`, `definitionProvider`, `documentSymbolProvider`, and `workspaceSymbolProvider` are all `true`, yet hover/definition returned `null` on **0/182 positions** (even after 4 s settle), and `documentSymbol`/`workspace/symbol` returned `[]` (`foldingRange` works). `completion`/`references`/`formatting` are unadvertised (`-32601`).
  - **HIGH — `blood lint --fix` is a silent no-op:** Exits `1` with byte-identical output and zero edits on `unused_local`/`shadowed_param` (`--json` reports `"fixable":false`, so the TTY `| fix:` hint misleads).
  - **MEDIUM — `blood test --last` exits `0` on a failed run:** Prints `failed=1` and JSON `"ok":false,"exit_code":1`, yet process exit code is **`0`**. Also drifts toward replaying the narrowest scope.
  - **MEDIUM — `--store-branch` lacks isolation and validation:** `alpha`/`beta` return the same run id + timestamp; `test --store-branch X` always refuses; `check --store-branch X` dies with `this store belongs to another branch` (`exit 2`) with no name validation.
  - **MEDIUM — LSP `publishDiagnostics`** republishes unopened `bad.blood` on every `didChange` of `main.blood`; first publish omits `version`.
  - **LOW — `test "..." { assert 1 == 2 }`** refused as `untyped_literal` with generic `let n: u64 = 0` advice.
- **Blood `--opt 3 --lto full` vs C (`clang -O3 -mcpu=native`) on Apple M4** (detail: [probes/w5_blood_codegen_vs_c.md](probes/w5_blood_codegen_vs_c.md)):
  - **Scalar Collatz (20× 1..500k):** Blood plain **2,881 ms** vs C **2,088 ms** (C **1.38× faster**). Follow-up under load ([probes/w6_codegen_wrap_neon.md](probes/w6_codegen_wrap_neon.md)): **`@overflow(wrap)` closes the gap to C parity** (interleaved medians: C `2,922 ms`, Blood wrap `3,070 ms`, Blood plain `5,714 ms` — 1.55–2.25× faster than plain).
  - **SIMD byte scan (`','`, 32 MiB × 10):** Blood `std.simd.u8x32` **74.9 ms** (4.70 GiB/s) vs C auto-vectorized **112.4 ms** (3.13 GiB/s) (**Blood 1.50× faster**). Against **explicit NEON** C (`vceqq_u8`/`vandq_u8`/`vaddvq_u8`, 2× unrolled): **NEON 59.8 ms vs Blood 87.6 ms (NEON 1.47× faster)** — Blood's `std.simd.u8x32` lacks an `eq`/`eq_mask` intrinsic so lane equality had to be emulated with `sat_add`/`sat_sub`/`min`.
  - **JSON parse/sum (2 MiB NDJSON × 5):** Blood `std.json` DOM **71.8 ms** (146 MB/s) vs hand-written C field scanner **30.1 ms** (348 MB/s) — asymmetric comparison.
  - **Binary size & compile time:** Blood stripped binaries are **3.5–5.5× larger** (`118–185 KB` vs `33–34 KB`); cold builds are **10–18× slower** (`1.95–3.90 s` vs `0.20–0.33 s`).
- **`std.text`, subprocesses & collections** (detail: [probes/w6_text_collections_process.md](probes/w6_text_collections_process.md)):
  - **HIGH — Subprocess exit status loses signals on macOS:** `SIGKILL`, `SIGTERM`, and `SIGSEGV` all report `code(1)`; `std.sys.Exit.Signal` is never produced, making crashes indistinguishable from `exit 1`.
  - **MEDIUM — `std.text.lower("İ")` → `"i"`** (silently drops `U+0307`) and **`std.text.upper("ß")` → `"ß"`** (`upper("straße")` = `"STRAßE"`).
  - **MEDIUM — `trim` strips `U+000C` (FF) but not `U+000B` (VT)** across `trim`/`trim_start`/`trim_end`/`trim_view`.
  - **LOW — Subprocess API asymmetries:** `run_status` + `std.sys.timeout` raises `IoError{TimedOut}` instead of populating `Output.timed_out`/`elapsed_ms`; spawn failures raise `IoError` instead of `spawn: Option<IoError>`.
  - **Verified clean:** No pipe deadlock (512 KiB interleaved, 8 MiB stdout+stderr); empty-needle `split`/`replace`/`count`/`find` terminate cleanly; `VecDeque`, `Vec`, `Set`, `std.OrderedMap` edge cases all exact.
- **Live `std.sys.Fs`, `blood guide std` & API discovery** (detail: [probes/w7_net_io_fs_live.md](probes/w7_net_io_fs_live.md)):
  - **HIGH — `blood guide std` contains 4 wrong names:** Verified compiler rejections for `std.sys.make_dir_all` (really `std.sys.Fs.make_dir_all`), `Fs.write_text` (really free fn `std.sys.write_text`), `std.show` (`std.text.show`), and `std.num.Overflow` (`std.Overflow`). Also lists only 8 of `std.sys.Fs`'s 52 methods.
  - **HIGH — API discovery is broken for large services/enums:** `dot_call` truncates at 6 of 52 methods; `blood show std.sys.OpenHow --sig` prints 1 line with zero variants; `blood map std.sys.OpenHow` prints only a doc comment.
  - **MEDIUM — Linear `Fd` with `?` friction:** Early `?` skips close (`linear_not_consumed`), and `defer close(...)` itself needs `?? ()`.
  - **INFO:** `std.net` and `std.fmt` do not exist in `std` (`std.os` sockets require `std.os.Libc`); `blood map --sig 'std/net*'` silently exits `0` with no matches. (`std.sys.Fs.write_atomic` *does* exist—verified in `lang_probe/`.)
  - **Verified clean:** Live `Fs.remove_tree` on symlink deletes link only; `list` on file/nonexistent returns `IoError`; 5 MB write/read round-trip; `read_at` past EOF returns 0; `truncate` shrink/grow; `stat` on broken symlink; `parse_i64`/`parse_u64`/`parse_f64` boundary cases.
- **`std.crypto` & differential JSON fuzz** (detail: [probes/w7_crypto_and_json_fuzz.md](probes/w7_crypto_and_json_fuzz.md)):
  - **Verified clean:** HMAC-SHA256 (RFC 4231), SHA-512, Blake2b, AES-GCM, and ChaCha20-Poly1305 (RFC 8439) all matched Python/Node/RFC oracles; wrong lengths/bad tags fail cleanly leaving sentinel buffers untouched.
  - **JSON quirks:** `NaN`/`±Inf` encode silently as `null`; `decode<f64>("1e9999")` fails while `Value` preserves the raw text; BOM prefix rejected; lone surrogates still become `U+FFFD`.
- **Built-in `blood guide` examples audit** (detail: [probes/w8_docs_examples_audit.md](probes/w8_docs_examples_audit.md)):
  - **7/10 runnable snippets pass, 3/10 fail `blood check` (`rc=1`):** `guide testing` L47–52 (`verify` unbound + `zigzag_encode`/`zigzag_decode` don't exist; only `std/bind/scalars.blood: zigzag`), `guide testing` L6–7 (missing `greet`/`round_trip` stubs), and `guide ffi` L28–32 (`abi.C` unbound). `guide ownership` and `guide concurrency` contain zero code fences.
- **Incremental test cache verification** (detail: [probes/w8_incremental_cache_bugs.md](probes/w8_incremental_cache_bugs.md) + coordinator check):
  - **Zero false cached passes found:** Transitive helper edits (`helper.blood` → `mid.blood` → test), refinement predicate edits (`self <= 10` → `self <= 5`), external `data.txt` edits via `std.sys.Fs`, and `BLOOD_IC_FLAG=2` env changes all invalidated properly and failed (`rc=1`). Host-effect tests are never cached (`executed=2` on unchanged runs); `--frozen` refuses stale heads (`rc=2`); mode switches (`--release`/`--guard`/`--engine vm|native`) all re-execute.
- **`--all-errors`, `check PATH`, `toolchain use` & `--self-profile-json`** (detail: [probes/w9_self_profile_and_daemon.md](probes/w9_self_profile_and_daemon.md)):
  - **HIGH — `--all-errors` is a silent no-op:** Reports **1 of 5** errors (`type_mismatch` and `unbound_name`), byte-identical to default.
  - **HIGH — `blood check PATH` ignores `PATH`:** `blood check a.blood` prints diagnostics for `b.blood`/`c.blood` and nothing for `a.blood`.
  - **HIGH — `blood toolchain use 9.9.9` bricks the package:** Exits `0` and writes `toolchain: "9.9.9"` into `package.blood`; every later command (including `daemon stop`) exits `2` trying to download `v9.9.9/SHA256SUMS.txt` (`toolchain default 9.9.9` properly rejects).
  - **MEDIUM — `--self-profile-json` on `build` emits invalid JSON** (human diagnostics appended after JSON object on stdout).
  - **MEDIUM — Load error hides type errors in sibling files.**
  - **LOW:** `--self-profile` table includes an unnamed stage literally called `stage` (49.3% of wall); `toolchain list` claims "no toolchains installed"; `test` prints `listed=0 picked=2`. (`--self-profile-trace` and `daemon start/status/stop` work cleanly.)
- **Workspace `caps`, linear `?` exit & `--guard`** (detail: [probes/w10_linear_and_guard_gaps.md](probes/w10_linear_and_guard_gaps.md)):
  - **HIGH — Provider `caps: []` gates nothing in a workspace:** `lib1` declares `caps: []` yet performs real `std.sys.Fs` I/O (`blood check lib1` = `ok: check`). Caller's `caps` *is* enforced (`cannot provide 'std.sys.Fs'`).
  - **LOW — Bad enum variant misreported as `unsupported closure`:** `std.sys.OpenHow.read_only` triggers `unsupported closure: a closure is second-class...`.
  - **LOW — `blood test --guard --fuzz 5`** prints `--fuzz requires the VM` yet exits **`0`**.
  - **Verified clean:** Unconsumed linear `Channel<u64>` on early `?` / `return` is properly rejected (`linear_not_consumed`, pointing to both lines). `--guard` matches default `--dev` traps (`integer_overflow`, `bounds_check`, `step_budget_exceeded`).
- **Full PGO round-trip & VM vs native numeric parity** (detail: [probes/w10_pgo_and_vm_parity.md](probes/w10_pgo_and_vm_parity.md)):
  - **Verified clean:** Full `--pgo generate` → `xcrun llvm-profdata merge` → `--pgo use` round-trip succeeds cleanly on macOS arm64 (prints coverage warning `"356 live fn(s) unprofiled"`).
  - **Verified clean:** Zero numeric divergence across `--engine vm`, `--dev`, and `--release` on `0.0 == -0.0`, `NaN == NaN`, `NaN < 1.0`, `1.0 / 0.0`, `(-7) % 3`, `(-7) / 3`, and `i64::MIN % -1` (`integer_overflow` trap in all three lanes).
- **Baseline availability note:** `bawk` comparisons here are against macOS One True AWK (`/usr/bin/awk`), not `mawk` or `gawk`.

---

## 2. Verified Parity Summary

| Tool | Parity checks | Result |
| --- | --- | --- |
| `bgrep` v0.1.7 vs `rg 15.2.0` | Core + edge cases (`hw_asgard` & synthetic) | **50/50 exact** (excl. timing fields in `--json`/`--stats`); difficult suite **27/29** (`-T rs`, `(?R)` diffs) |
| `bfd` v0.1.2 vs `fd` | Core (`hw_asgard`) + edge cases | **23/23 exact** (5 core + 18 edge cases incl. `-t x/e/l`, `-S`, `--changed-within`, `-x`, `-L` loop) |
| `bdu` v0.1.1 vs `/usr/bin/du` | `hw_asgard`, hardlinks, sparse, loops, empty, single/multi | **Exact** on readable trees (hardlink dedup matches `du`); drops stdout on unreadable subdir |
| `bjq` v0.1.1 vs `jq` | Streaming/slurp + 25 language features | **28/29 exact** on non-type-filter tests (incl. >2^53 int precision, Unicode surrogates, `try/catch`, `reduce`, `@csv`/`@tsv`/`@uri`/`@base64`, `while`, `def`, regex `test()`/`capture()`); missing `numbers`/`strings`/`objects`/`arrays`/`booleans`/`nulls`/`scalars` |
| `bawk` v0.1.1 vs `/usr/bin/awk` | 4 CSV workloads + 20 POSIX features | **24/24 exact** (incl. `printf`, regex `FS`, `RS=""`, `sub`/`gsub`/`match`/`split`, `delete`, `"cmd" \| getline`, custom functions, `NF` decrement, div-by-zero) |

---

## 3. Verified Performance Highlights

Full raw tables: [cli_results.md](cli_results.md), [bench_bgrep.md](bench_bgrep.md), [bench_bgrep_j1.md](bench_bgrep_j1.md).

- **`bgrep` v0.1.7:**
  - `hw_asgard` parallel: 1.10×–2.26× faster on literal `proc(`, `-c`, `-l`, 3-way alt, `--files`, `-P` lookahead; **31–58% lower peak RSS** (`6.5–8.9 MiB` vs `13.7–15.5 MiB`).
  - `hw_asgard` `-j 1`: 1.34×–2.51× faster per core on literal `proc(`, `-c`, `--files`.
  - 94.4 MB single file: rare literal **12.6 ms** (~7.5 GB/s, **2.21×** vs `rg`), `-f 10,000` **7.17×** (36.1 ms vs 259.0 ms), `-P` neg lookahead/lookbehind/backref **4.70–4.99×**.
  - ~50 MB uncompressed across 20 `.gz` files (`-z ERROR`): 64.6 ms / 4.8 MiB RSS vs `rg` 76.9 ms / 7.0 MiB RSS.
- **`bfd` v0.1.2:** 1.33×–2.07× faster (`-j 1`: 1.85×), ~1/3 RSS (`3.7–7.0 MiB` vs `13.0–21.3 MiB`).
- **`bdu` v0.1.1:** 5.65× faster than `/usr/bin/du` (`155.2 ms` vs `877.2 ms`), `9.0 MiB` vs `2.1 MiB` RSS.
- **`bjq` v0.1.1:** `select+obj` **18.32×**, `-s length` **13.01×** (2.9 MiB vs 217.2 MiB RSS = **75× less RAM**), `|= update` **7.69×**, `group_by` **1.40×** (**870.2 MiB RSS**).
- **`bawk` v0.1.1:** 4.93×–15.10× faster than macOS One True AWK (`26.2–105.1 ms` vs `396.4–551.8 ms`), `2.8–3.0 MiB` vs `1.3–1.4 MiB` RSS.

---

## 4. Blood Language Probes (`lang_probe/`)

- Passed **7/7** on `blood test` and `blood test --guard`:
  - Refinement type `Month = u8 where self >= 1 && self <= 12`: `Option<Month>` packs into **1 byte** (vs 2 for `Option<u8>`), exhaustive `match` without fallback arm.
  - Typed effects + deterministic fault injection (`provide { std.sim.SimDisk, std.sys.SimFs, std.sys.Clock.Fixed }` with `eio_at: 2`).
  - Zero-lifetime `view str` borrowing, `std.simd.u8x32`, `@overflow(wrap)`, `@budget(max_heap_allocs: 0)`.
- Negative compile/runtime probes verified:
  - `live_view` compile error on mutating `Vec` while holding a `view` from `get_view(0)`, via a slice `view_of()`, or through a `struct` holding a `view` field (`Holder { s: elem }`).
  - `view_escapes` compile error on returning a `view [u64]` from a local `Vec` and on conditional `if flag { x } else { local }` returning a local `str` borrow.
  - `aliased_call_arguments` compile error on `add_both(mut v, mut v)`.
  - `call_aliases` compile error on `clear_and_read(mut v, x)` when `x` borrows `v`.
  - `use_after_move` compile error on reading `v.len()` after `consume(move v)`.
  - `service_wiring` compile error on calling `std.sys.Clock.now()` without `needs { std.sys.Clock }`.
  - Runtime traps: `bounds_check` (`v[99]`), `integer_overflow` (`250u8 + 10u8` and `i64::MIN / -1` even under `@overflow(wrap)`), and `division_by_zero` (even under `@overflow(wrap)`).
  - **Not yet tested:** `provide { std.mem.Arena }` view escape (`s.view_of()` is not a method on `str`; needs direct return) and `Vec<view [u64]>` escape (`type_mismatch` on `view [u64]` vs `[u64]`).

### Incremental Check / Test / Build Latency (`lang_probe`, 7 tests)

| Action | Wall time | Notes |
| --- | ---: | --- |
| Warm `blood check` | 12.5 ms | `ok: check` |
| Comment-edit `blood check` | 29.8 ms | `ok: check` |
| Native `blood test` (uncached) | 1,436.3 ms | `executed=7`, `passed=7` |
| Comment-edit `blood test` | 205.2 ms | `executed=2`, `cached=5` (even a trailing comment re-ran 2 of 7 tests) |
| Warm `blood build` | 729.1 ms | Built `lang_probe` binary |
