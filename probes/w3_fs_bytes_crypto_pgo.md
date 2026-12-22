# W3 — Fs/TempDir/Env/Stdio, bytes, crypto/hash/enc, build modes (Blood v0.0.19)

- Binary: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, macOS arm64 (host, `blood --version` exit 0).
- Method: throwaway package under `mktemp -d` (`$TMPDIR/tmp.QS1Z0xTRlV/probe1`, created with `blood new probe1`); every `blood test/run/build` wrapped in `timeout 20`. Tests were added incrementally to `main.blood` in that package; `blood test [-k FILTER]` was the harness. Time expired before §4 builds and before TempDir could be wired up (see §1.3/§4) — those are marked UNTESTED, not passed.
- Overall first full run: `listed=0 picked=21 executed=18 passed=11 failed=7 skipped=0 refused=3`, exit 1. The 7 failures were: 3 designed OOB-trap tests (§2.2), `hash_vectors` (one Blake3 expected-value mismatch, §3.2), and 2 MemFs tests (§1.1). 3 refused were the reader `Option<()>` test (§2.3) and 2 TempDir tests (§1.3).

## Headline findings

1. **MemFs absolute paths do not alias relative paths, `..` is not folded, and `list("/")` returns empty** while `list(".")`, `//`, and `./` work (§1.1). All failures surface only as `std.sys.IoError (tag 1)` propagated by `?` — no kind, path, or line — which makes the failing call unidentifiable from the report alone.
2. **TempDir could not be exercised at all from a test**: every `provide` wiring for `Env`+`Fs` was refused (§1.3), so TempDir cleanup-on-`?` and `TempDir.join` escape checks remain unverified.
3. **`Bytes` OOB operations trap as documented, but the trap message is misleading**: `index 64 out of bounds for len 64` for a 2-byte buffer (64 is the capacity/internal buffer length, not the requested index) (§2.2).
4. **`Option<()>` has no `Eq` impl**, so `assert r.skip(1u64) == .None` is refused at check time (§2.3).
5. `"\xff\xff"` as a `str` literal is rejected with `hex escape must be ASCII` although the escape characters are ASCII; `b"\xff\xff"` works (§3.4).
6. SHA-256 (incl. streaming and empty update), hex, and base64 edge cases all passed their known vectors (§3.1, §3.3). One Blake3 expected value disagreed (§3.2, unverified which side is wrong).

## §1 std.sys.Fs / TempDir / Env.TestControl / Stdio.Capture

### 1.1 MemFs (`std.test.MemFs` owned, and `provide { std.sys.MemFs }` as `std.sys.Fs`)

Setup note (not a bug): `write("a/b.txt", …)` on a fresh MemFs fails with IoError until `make_dir_all("a")` is called first. All results below are after `make_dir_all`.

Verified PASS (isolated `memfs2_*` tests, `timeout 20 blood test -k memfs2`, exit 1 overall only due to the failures listed next; `picked=13 executed=12 passed=5 failed=8 cached=1` on the last memfs2 run):

- plain write/read `a/b.txt` == `"hi"` after `make_dir_all("a")`
- `a//b.txt` reads the same file (`//` collapsed)
- `./a/b.txt` reads the same file
- `list(".")` returns ≥1 entry after writing `a/b.txt`

Verified FAIL — each as `blood failure: test … returned error std.sys.IoError (tag 1), propagated by '?' or 'fail'`:

| Variant | Minimal repro | Result |
|---|---|---|
| Absolute read | `make_dir_all("a")?; write("a/b.txt","hi")?; read_text("/a/b.txt")?` | IoError tag 1 — `/a/b.txt` ≠ `a/b.txt` |
| Absolute write | `write("/abs.txt","a")?` | IoError tag 1 |
| Absolute write then relative | `write("/abs.txt","a")?` then `read_text("abs.txt")` | IoError tag 1 at the write |
| `..` inside | `write("a/b.txt",…)?; read_text("a/x/../b.txt")?` | IoError tag 1 (`x` does not exist; whether `..` is unfolded lexically or resolved against the tree could not be distinguished) |
| Escape | `write("../escape.txt","esc")?` | IoError tag 1 (kind/path not reported; rejection itself may be intended) |
| Empty path | `write("", "empty")?` | IoError tag 1 |
| Root listing | `write("a/b.txt",…)?; list("/")?.len()` | `0`, assertion `0 < 1` failed at `main.blood:420` — `list("/")` is empty while `list(".")` works |
| Combined root variants | `write("b.txt","hi")?` then `./b.txt`, `/b.txt`, `x/../b.txt` reads in one test | IoError tag 1 somewhere in the sequence (isolated `./` passes, so the culprit is `/b.txt` or `x/../b.txt`) |

Exact output (representative, `timeout 20 blood test -k memfs2`, exit 1):

```
probe1.memfs2_abs_read (depth 0, Direct) native
  fail cases=1: blood failure: test probe1.memfs2_abs_read returned error std.sys.IoError (tag 1), propagated by '?' or 'fail'

probe1.memfs2_list_root (depth 0, Direct) native
  fail cases=1: blood failure: assert failed in probe1:probe1.memfs2_list_root#5bfae6befacc (main.blood:420)
0 < 1
```

The two big tests (`memfs_owned_path_normalization`, `memfs_provide_fs_paths` via `provide { std.sys.MemFs }` + `std.sys.Fs`/`std.sys.write_text`) also failed with the same opaque `IoError (tag 1)`; the failing call inside them could only be identified by splitting into the isolated tests above. **Diagnostic gap:** a `?`-propagated IoError in a test reports neither kind, path, nor source line.

### 1.2 `std.path.normalize` / `std.path.join` — PASS

`timeout 20 blood test` first full run (passed test `path_normalize_edges`): `""→"."`, `"/"→"/"`, `"//"→"/"`, `"/a//b/"→"/a/b"`, `"/a/b/../c/"→"/a/c"`, `"a/../../b"→"../b"`, `"../../b"→"../../b"`, `"./a"→"a"`, `"a/."→"a"`, `"/../a"→"/a"`; `join("","x")=="x"`, `join("/a","/b")=="/b"`, `join("/a/","b")=="/a/b"`, `join("/a","")=="/a"`. No mismatch found. (Note the contrast with §1.1: the lexical normalizer folds `..` and collapses `//`, but MemFs path resolution does not behave the same way for absolute or `..` paths.)

### 1.3 TempDir — UNTESTED (could not be wired in a test)

Intended probes (basic create/write/close; `join("")`, `join("../escape")`, `join("/abs")`, `join("a/../b")` rejection; and cleanup on a `?` early return from a helper holding a TempDir) were written but **all refused before execution**, exit 2 each time:

1. `provide { std.sys.Env.Test } { … TempDir.new()? … }`:
   ```
   refused probe1.tempdir_basic_close: [check] rejected service_wiring: this call needs `std.sys.Fs`, which the enclosing definition does not hold … at main.blood:329:17
   329 |         let t = std.test.TempDir.new()?
   ```
2. `provide { std.sys.Env.Test, std.sys.Fs } { … }`: `[check] unsupported construct: provide … at main.blood:328:33`, exit 2.
3. Nested `provide { std.sys.Env.Test } { provide { std.sys.Fs } { … } }`: `[check] unsupported construct: provide … at main.blood:328:46`, exit 2.
4. `provide { std.sys.Fs } { … }` alone: `[check] unsupported construct: provide … at main.blood:328:15`, exit 2. (Contrast: `provide { std.sys.MemFs }` in the §1.1 test was accepted and executed.)

So there is no verified evidence either way on: TempDir removal on `?` early return (leak vs `close_quiet` on scope exit), `close` after manual removal, `keep`, or `join` escape rejection (the stdlib source shown by `blood show std.test.TempDir.join` claims `""`/NUL/absolute/`..` fail `Invalid`, but that was not executed). This is a test-wiring gap worth following up: how is a test supposed to provide both `Env.Test` and the live `Fs`?

### 1.4 `Env.TestControl` — PASS

Test `env_testcontrol` + `env_test_fresh_provide` passed in the first full run. Verified: `set` then `var == .Some("one")`; overwrite replaces (`"two"`, `var_count()==1`); invalid setters silently ignored without modifying entries — `set("",…)`, `set("W3_BAD=NAME",…)`, `set("W3_NUL","a\0b")` leave `var_count()==1` and `var(...)==.None`; empty value is stored (`var("W3_EMPTY")==.Some("")`, count 2); `unset` removes and is idempotent; `push_arg("arg0"/"arg1")` → `Env.arg(0/1)` match, `arg(2)==.None`; `clear_args()` resets; a fresh `provide { std.sys.Env.Test }` in a second test starts empty (`var_count()==0`). `set_hostname("myhost")` was called but only asserted `var("HOSTNAME")==.None` — there is no probed getter, so hostname behavior is **unverified**.

### 1.5 `Stdio.Capture` — PASS

Tests `stdio_capture_interleave` + `stdio_capture_fresh` passed. Verified: interleaved `write_out("out1")`, `eprintln("err1")`, `write_out("out2")`, `eprintln("err2")` give `stdout_text()=="out1out2"` and `stderr_text()=="err1\nerr2\n"` (streams kept separate, per-stream order preserved, no merging); `clear_stdout()` empties stdout only, `clear_stderr()` empties stderr only; `feed_text("indata")` → `stdin_left()==6`, `read_in` returns 6 then 0 at EOF; feed/write/feed interleave yields stdout `"mid"` and stdin `"ab"`; a fresh provide starts with both streams empty and `stdin_left()==0`.

## §2 std.bytes

### 2.1 Push/pull round-trips, growth/shrink/clear — PASS

- `bytes_push_roundtrip`: `push_u16_le/be(0x1234)`, `push_u32_le/be(0x01020304)`, `push_u64_le/be(0x0102030405060708)` produce hex `34121234040302010102030408070605040302010102030405060708` (28 bytes) and `std.bytes.Reader` reads back the identical values via `u16_le/u16_be/u32_le/u32_be/u64_le/u64_be`; subsequent `u8()==.None`, `remaining()==0`.
- `bytes_growth_shrink_clear`: `Bytes.with_capacity(4)` has `len()==0`; 1000×`push_byte` → len 1000; `resize(3, 90)` → `414141`; `resize(5, 90)` fills with `0x5a` → `4141415a5a`; `truncate(100)` is a no-op past len (len stays 5); `clear()` → empty and reusable (`push_str("hi")`, `to_str()=="hi"`); `Bytes.zeroed(4)` → `00000000`; `consume(4)` → empty; `consume(2)` on `"abcdef"` → `"cdef"`.
- `bytes_slice_mut_ok_and_put`: `slice_mut(1,3)` len 2, `slice_mut(0,len)` and `slice_mut(len,len)` (empty) work; `put_u32_le(0, 0x44434241)` → `41424344`; `put_u16_be(0, 0x1234)` → `12344344`.

### 2.2 OOB traps fire, but message is misleading — FINDING (low)

Designed-trap tests (`slice_mut(0,3)` on len 2; `put_u32_le(1,7)` on len 2; `consume(3)` on len 2) each failed the test with a trap, exit 1. `timeout 20 blood test -k bytes` → `picked=6 executed=4 passed=3 failed=3 skipped=0 refused=0 cached=2`. Exact output:

```
probe1.bytes_slice_mut_oob_traps (depth 0, Direct) native
  fail cases=1: blood trap: bounds_check in std.bytes.Bytes.slice_mut at std/bytes.blood:7: index 64 out of bounds for len 64
```

Same `index 64 out of bounds for len 64` at `std/bytes.blood:7` for `put_u32_le` and `consume`. The trap is intentional (stdlib source for `slice_mut` deliberately does `b.data.get(b.data.len())` on the error path, and the internal buffer capacity is 64), but the reported index/len (64/64) do not correspond to the caller's requested range (e.g. `to=3`, len 2), so the message actively misdirects debugging. No crash/hang/silent corruption: all three correctly trap.

### 2.3 Reader OOB — PASS, with an `Option<()>` Eq gap — FINDING (low)

`Reader.u32_le()`/`take(3)` past end return `.None` and leave `pos()==0` (cursor unchanged); `take(0)` at EOF is `Some`. However, asserting `r.skip(1u64) == .None` was **refused**, exit 2 in the first full run:

```
refused probe1.reader_oob_none_cursor_stays: [check] rejected trait_impl: no impl of the required trait for `()` (probe1.reader_oob_none_cursor_stays) at main.blood:110:12 (expr 48)
   --> main.blood:110:12
110 |     assert r.skip(1u64) == .None
```

`Option<T>` equality works for `u8/u16/…` in the same test but not for `()`, forcing `is_some()` workarounds for `skip`-style APIs.

## §3 std.crypto / std.hash / std.enc

There is no `std.base64`; base64/hex live in `std.enc` (`std.enc.base64_str`, `base64_decode_vec`, `hex_str`, `hex_decode_vec`). `std.base64` name itself was not probed separately.

### 3.1 SHA-256 — PASS

`sha256_vectors` and `sha256_streaming_vs_oneshot_and_empty_update` passed: `sha256("abc")` = `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad`, `sha256("")` = `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`, the 56-byte `abcdbcde…` vector = `248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1` (cross-checked with `hashlib.sha256(b"abc")` = same `ba7816bf…`). Streaming `update("a")` + `update("")` + `update("bc")` then `finish()` equals the one-shot digest. `Sha256.finish_into` with wrong-length output (a `requires` clause) was **not** probed.

### 3.2 Blake3 / crc / fnv / xxh — PARTIAL, one unresolved mismatch

In `hash_vectors`, the first assertion passed: `blake3("")` = `af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262`. The next assertion failed, exit 1 (first full run):

```
probe1.hash_vectors (depth 0, Direct) native
  fail cases=1: blood failure: assert failed in probe1:probe1.hash_vectors#557e02526004 (main.blood:131)
"6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85" != "6437b3ac38465133ffb63b75273a8db54885e6d6e2b3d5a56da7a3cd9e9b5a6d2c2f74"
```

Blood's `blake3("abc")` = `6437b3ac…48c558465d79db03fd359c6cd5bd9d85`; the expected constant in the probe (from memory) = `…4885e6d6e2b3d5a56da7a3cd9e9b5a6d2c2f74`. No independent Blake3 tool was available on the host to arbitrate (`b3sum` not found; `python3 -c "import blake3"` → `ModuleNotFoundError`), and the empty-input vector matching suggests the probe constant, not the implementation, is likely wrong — **unresolved, requires a known-answer check**. Because the asserts after this line never ran, `crc32("123456789")`, `crc32("")`, `crc32c`, `fnv1a("")`/`("a")`, `xxh64("",0)`/`("abc",0)`, and the streaming `Xxh64`/`Fnv64` checks in that test are **UNTESTED**.

### 3.3 Hex and base64 — PASS

`hex_edges`: `hex_str("")==""`, `hex_str("abc")=="616263"`; decode `""→""`, `"00ff"` and uppercase `"00FF"` both → `00ff`; rejected as `Malformed` (caught, `"ERR"`): odd length `"0"`, `"zz"`, `"0g"`, leading/trailing space.

`base64_edges`: encode `""→""`, `"f"→"Zg=="`, `"fo"→"Zm8="`, `"foo"→"Zm9v"`, `"foob"→"Zm9vYg=="`, `b"\xff\xff"` → `"//8="` (Standard) / `"__8="` (Url), `"f"→"Zg"` (StandardNoPad); decode round-trips; strict-mode rejections: `"Zg"` (missing padding), `"Zg="`, `"Z==="`, `"Zm9v!"`, `"Zm9v\n"`, `"Zm 9v"`; `StandardNoPad` accepts `"Zg"` and rejects `"Zg=="`; Url accepts `"__8="` and rejects `"//8="`; `base64_encoded_len`: 0→0, 1→4 (Standard) / 2 (NoPad), 3→4 (NoPad).

### 3.4 `"\xff"` in a `str` literal — FINDING (low, possibly intended)

First compile of the suite was refused, exit 2:

```
[load] rejected syntax_error: hex escape must be ASCII (main.blood) at main.blood:164:32
164 |     assert std.enc.base64_str("\xff\xff", .Standard) == "//8="
```

The escape bytes are plain ASCII, so the diagnostic points at the wrong thing; using a byte literal `b"\xff\xff"` compiles and works. If `\x` escapes are intentionally bytes-only, the error should say so.

## §4 Build modes: --opt s/z, --pgo generate/use, --symbols — UNTESTED

No `blood build` was run before time expired, so there is no verified evidence on `--opt s`, `--opt z`, `--pgo generate`/`use`, or `--symbols` on macOS arm64. The only captured fact is the CLI surface from `blood build -h` (exit 0):

```
usage: blood build [ENTRY] [-o OUT] [--dev | --release] [--emit exe|dylib|cdylib|staticlib|ir] [--opt 0|1|2|3|s|z] [--lto off|thin|full] [--pgo off|generate[=DIR]|use=PATH] [--asan | --tsan | --ubsan] [--symbols] …
```

Whether `s`/`z` map to real size optimizations, whether PGO generate produces a profile that `use` accepts on arm64, and what `--symbols` emits all remain open. (The probe package's tests above ran only in the default test mode; `blood test` itself succeeded/failed per-test with no hangs — every invocation finished well within `timeout 20`.)

## Untested / gaps

- §4 entirely: `--opt s/z`, `--pgo generate/use`, `--symbols` (no builds run).
- TempDir (§1.3): cleanup on `?` early return, `close`/`close_quiet`/`keep`, `join` escapes — blocked by test `provide` wiring refusals.
- `hash_vectors` tail (§3.2): crc32/crc32c/fnv1a/xxh64 known vectors and streaming variants after the Blake3 mismatch line.
- Blake3("abc") arbitration vs an independent known-answer source.
- MemFs failure kinds: whether MemFs rejections are `NotFound` vs `Invalid` vs `Denied` (reports only show tag 1); `a/x/../b.txt` failure cause (nonexistent `x` vs no lexical `..` folding); behaviour of `std.sys.Fs` (live) with the same messy paths — only MemFs was probed for paths, plus `list("/")` entry names (only `.len()` asserted).
- `Sha256.finish_into`/`sha256_into` `requires out.len == 32` violation; AES-GCM/Argon2/Blake2b in `std.crypto` (out of quick-smoke scope, not probed).
- `Env.Test.set_hostname` effect (no getter probed); `Bytes` `put_u24_*`/`push_u24_*` (only u16/u32/u64 probed).
- No hangs or crashes were observed in any executed test; the only abnormal terminations were the intended `bounds_check` traps in §2.2.

## Reproduction

Package: `mktemp -d` → `timeout 20 blood new probe1`, tests appended to `probe1/main.blood` (`namespace probe1`; plain `let` locals — `mut x =` and `let mut` are both refused, see §3.4 note in report body: `mut` at statement start gives `` `mut` is an ownership keyword; use `r#mut` `` exit 2, `let mut` gives `` `let mut` was removed `` exit 2).

Commands (all `timeout 20`-wrapped): `blood test` (exit 1, summary above), `blood test -k memfs2` (exit 1), `blood test -k bytes` (exit 1), `blood test -k tempdir` (exit 2, refused).
