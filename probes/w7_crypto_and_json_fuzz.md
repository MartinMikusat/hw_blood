# W7 — Crypto & JSON fuzz probe (Blood 0.0.19)

- Binary: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, macOS arm64, on PATH.
- Method: throwaway project created with `mktemp -d` (`blood new $D/app`), every command wrapped in `timeout 15`. Oracles: Python `hashlib`/`hmac`, Node `crypto`, Python `json`. No crashes or hangs found in any probe; every failure below is either a clean `Bad`/`AeadError`/`Blake2bError` or a clean trap (exit 101).
- Discovery: `blood map --sig std.crypto*` (617→417 definitions; `std.crypto` is a namespace). Present: `hmac_sha{1,256,384,512}`, `sha{1,256,384,512}`, `blake2b/blake2s`, `aes_gcm_seal/open` (16/32-byte keys), `chacha20_poly1305_{seal,open}`, `ct_eq/ct_eq_fixed`, `hkdf_*`, `argon2*`, `ed25519_*`. Blake3 is **not** in `std.crypto`; it lives at `std.hash.blake3` (see §2).

## Findings (real defects / differentials)

### F1. Lone UTF-16 surrogates silently become U+FFFD instead of a parse error

`std.json.Value.parse_bytes` accepts `"\ud800"` and `"\udc00"` and `encode` re-emits U+FFFD (`ef bf bd`). This is silent data corruption: the input was an escape for a lone surrogate, the output is a different character, and no `Bad` is raised. A valid surrogate pair works correctly. (RFC 8259 §8.2 leaves lone-surrogate handling unpredictable, but lossy replacement with no error is the worst option; Python rejects at UTF-8 encode time instead of silently changing data.)

Minimal repro (probe helpers `hex_of`/`out` omitted; full probe shape in §4):

```blood
let lone = std.bytes.of_str("\"\\ud800\"")
let msg2 = try { let v = std.json.Value.parse_bytes(lone.view_of())?; "OK enc=${std.json.encode(v)}" }
           catch { std.json.Bad { at, expected, found, .. } => "BAD at=${at} expected=${expected} found=${found}" }
out("LONE_HIGH ${msg2}")?
```

Command: `timeout 15 blood run` → exit `0`, exact output:

```text
LONE_HIGH OK enc="�"
```

Byte-level confirmation from the escape probe (hex of re-encoded output):

```text
ESC_LONE_HIGH encHex=22efbfbd22 encLen=5
ESC_LONE_LOW encHex=22efbfbd22 encLen=5
ESC_SURROGATE_PAIR encHex=22f09f988022 encLen=6
```

Contrast — proper pair parses to 😀 (`f0 9f 98 80`), bad hex correctly fails:

```text
ESC_BADHEX encHex=50415253455f4641494c encLen=10
```

(`50415253455f4641494c` = ASCII `PARSE_FAIL`, the probe's sentinel.)

Python oracle for the same input (command `timeout 15 python3 -c ...json.loads...`):

```text
py lone surrogate: '\\ud800'
py lone surrogate utf8 encode fails: 'utf-8' codec can't encode character '\\ud800' in position 0: surrogates not allowed
```

### F2. Encoding NaN / ±Infinity as f64 silently emits `null`

```blood
let zz: f64 = 0.0
let oo: f64 = 1.0
let nanv: f64 = zz / zz
let infv: f64 = oo / zz
out("ENC_NAN=${std.json.encode(nanv)} ENC_INF=${std.json.encode(infv)}")?
```

Command: `timeout 15 blood run` → exit `0`:

```text
NAN_IS_NAN=true ENC_NAN=null
ENC_INF=null ENC_NINF=null
VALUE_FROM_NAN=null
VALUE_FROM_INF=null
```

Lossy: `decode<f64>(encode(x))` round-trip changes NaN/Inf to a failing/wrong value rather than erroring at encode time. Whether intended is undocumented in the signatures probed (`std.json.encode<T: std.Json>(T) -> str` cannot fail). At minimum it should be documented; arguably encode should trap/fail loudly. `Value.from_f64(NaN)` likewise collapses to `null`.

### F3. `decode<f64>("1e9999")` fails where `Value` preserves the text (and Python yields `inf`)

Clean failure (no trap), but inconsistent layers:

```text
HUGE_EXP encHex=316539393939 encLen=6
F_1E9999 decode_f64_encode=PARSE_FAIL
F_NEG1E9999 decode_f64_encode=PARSE_FAIL
VALUE_1E9999_ASF64=-999.0 ENC=1e9999
```

(`VALUE_1E9999_ASF64=-999.0` means `as_f64()` returned `None`, probe sentinel.) Python: `json.loads('1e9999')` → `inf`. Blood's `Value` keeps the exact number text `1e9999` (documented behavior), typed decode rejects it, `as_f64` returns `None`. Defensible, but a differential worth pinning down in docs/tests.

### F4. UTF-8 BOM prefix is rejected

```text
BOM BAD at=0 expected=a JSON value found=Token.Other
BOM_ARR enc=PARSE_FAIL
```

Command: `timeout 15 blood run` → exit `0` (error captured via `catch`, program itself succeeded). Input was bytes `EF BB BF 7B 7D` (`\xef\xbb\xbf{}`). Python `json.loads(b'\xef\xbb\xbf{}')` → `{}`. RFC 8259 says parsers MAY ignore a BOM; rejecting cleanly at offset 0 is acceptable but is a differential for files saved with BOM (common from Windows editors). Error location/message are exemplary.

### F5. `blood map --sig <nonexistent-file>` exits 0

```text
$ timeout 15 blood map --sig std/crypto/blake3.blood
skipped=0
EXIT:0
```

A nonexistent path silently succeeds with only `skipped=0` on stdout — easy to mistake for "file exists, no symbols". Compare `blood show std.crypto.blake3`, which correctly errors with exit 2:

```text
SHOW_BLAKE3_EXIT:2
error: not found: definition `std.crypto.blake3` — branch main has no such definition; did you mean: std.crypto.blake2s, std.crypto.blake2b, std.crypto.Blake2s, std.hash.blake3, std.hash.blake3_chunk_cv (and 3 more)?
```

## Verified-correct behavior (no defect)

### Crypto hashes — all match independent oracles

Command shape: `timeout 15 blood run` → exit `0`. Oracles: Python `hashlib`/`hmac` run under `timeout 15 python3 -c ...`.

```text
HMAC_TC1=b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7
HMAC_TC2=5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843
SHA512_ABC=ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f
SHA256_ABC=ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
BLAKE2B512_ABC=ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923
BLAKE2B512_EMPTY=786a02f742015903c6c6fd852552d272912f4740e15847618a86e217f71f5419d25e1031afee585313896444934eb04b903a685b1448b755d56f701afe9be2ce
```

- RFC 4231 TC1 (key = 20×`0x0b`, data `Hi There`) and TC2 (key `Jefe`) match exactly.
- SHA-512("abc"), SHA-256("abc"), Blake2b-512("abc") and Blake2b-512("") match Python `hashlib` byte-for-byte.
- Blake2b bad parameters fail cleanly (caught `Blake2bError`, sentinel empty Vec): out_len 0 → fail, out_len 65 → fail, key 65 bytes → fail:

```text
BLAKE2B_OUT0 len=0
BLAKE2B_OUT65 len=0
BLAKE2B_KEY65 len=0
```

### Blake3 — lives in `std.hash`, matches known vectors

```text
BLAKE3_EMPTY=af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262
BLAKE3_ABC=6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85
BLAKE3_10000=5f81f9e4ab67627b6b036d5d4e3bc40d9d3daa6fcc2b6dd07ab2bbf0a877da54
BLAKE3_STREAM_ABC=6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85
```

Empty and "abc" one-shot match canonical BLAKE3 vectors; streaming (`Blake3.new/update/finish`) equals one-shot for "abc". The 10,000-byte value was **not** checked against an independent oracle (see Untested).

### AES-GCM — matches Node `crypto` exactly; tampering and bad lengths fail cleanly

Node oracle (zero key/nonce): empty plaintext → `58e2fccefa7e3061367f1d57a4e7455a`; 16 zero bytes → `0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf`. Blood one-shot and `AesGcmKey.seal` both reproduce these. Incrementing key/nonce/plaintext (`00 01 …`) also matches Node for AES-128 and AES-256. Flipped tag byte → `BadTag`, flipped ciphertext byte → `BadTag`, wrong AAD → `BadTag`, truncated (15-byte) sealed → `BadTag`. Wrong key/nonce lengths → typed errors, output buffer untouched (sentinel `0xEE` preserved):

```text
AESGCM_FLIPPED_TAG BadTag openedLen=0 opened=
AESGCM_FLIPPED_CT BadTag openedLen=0
AESGCM_KEY15 InvalidKeyLength outLen=1 out=ee
AESGCM_KEY24 InvalidKeyLength outLen=0
AESGCM_NONCE11 InvalidNonceLength outLen=1
AESGCM_NONCE13 INL outLen=0
AESGCM_TRUNC15 BadTag openedLen=0
AESGCM_WRONG_AAD BadTag openedLen=0
AESGCM_SENTINEL seal=OK openFlip=BadTag openedLen=2 first=238
```

(Key-24 case had no sentinel prefill, hence `outLen=0`; key-15/nonce-11 cases prove `out` untouched on error.)

### ChaCha20-Poly1305 — matches RFC 8439 vector; tampering fails cleanly

RFC 8439 §A.5 test vector (key `80..9f`, nonce `070000004041424344454647`, AAD `50515253c0c1c2c3c4c5c6c7`) reproduced byte-for-byte, agreeing with Node `crypto`:

```text
CHACHA_RFC8439 OK d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8cb767119893d42fb3fb31870068d64ed10f0b2a1284fca06498743790c8e4302c7cced8851afea52114490ce6be61a2e9d7749342cc8cd84e2acaac2ee3defbc01c6287fc7e9627818b8f563bceb63a7517d181b5e37cc221f549c4ef
CHACHA_OPEN OK pt=Ladies and Gentlemen of the class of 99: If I could offer you only one tip for the future, sunscreen would be it.
CHACHA_FLIPPED_TAG BadTag outLen=1 out=ee
CHACHA_WRONG_AAD BadTag outLen=0
CHACHA_TRUNC15 BadTag outLen=0
```

Flipped tag leaves a sentinel-prefilled output buffer untouched (`outLen=1 out=ee`).

### Constant-time compare — functionally correct; precondition violations trap cleanly

```text
CT_EQ same=true diffLast=false diffLen=false emptyEmpty=true emptyNon=false nonEmptyRev=false
HMAC_VERIFY good=true badShort=false badLong=false
```

`ct_eq` handles empty-vs-nonempty in both orders without trapping. `ct_eq_fixed` with unequal lengths violates its `requires` and traps cleanly (exit 101, both debug and `--release`; identical trap, release backtrace is unsymbolicated — minor cosmetic issue):

```text
before
blood blame: caller app:app.main#d7894836b3fe (expr 16)
blood trap: requires_violation in std.crypto.ct_eq_fixed at std/crypto/ct.blood:5
EXIT:101
```

Same clean-trap pattern for `Blake2b.finish_into` with a 10-byte output buffer (needs 64):

```text
blood trap: requires_violation in std.crypto.Blake2b.finish_into at std/crypto/blake2b.blood:4
EXIT:101
```

No segfaults, no hangs, no silent corruption in any length-violation probe.

### JSON escapes, numbers, nesting, typed decode

Escape round-trips through `Value.parse_bytes` → `encode` (`\u0000`, `\/`, `\b\f\n\r\t`, `\u0041`) are exact or canonical (`\/` → `/`):

```text
ESC_NUL encHex=225c753030303022 encLen=8
ESC_SLASH encHex=222f22 encLen=3
ESC_ALL encHex=225c625c665c6e5c725c7422 encLen=12
ESC_U0041 encHex=224122 encLen=3
```

Number text is preserved exactly by `Value` (documented: "a number keeps its exact text"), including huge exponents/integers:

```text
NEG_ZERO encHex=2d302e30 encLen=4
SUBNORMAL_1E324 encHex=31652d333234 encLen=6
HUGE_INT encHex=3132333435363738393031323334353637383930313233343536373839303132333435363738393031323334353637383930 encLen=50
EXP_PLUS encHex=31452b3039 encLen=5
```

Invalid inputs all fail cleanly with `Bad` (sentinel `PARSE_FAIL`): whitespace-only, empty input, trailing garbage, leading zero `01`, `+1`, `.5`, `1.`, `1e`, `NaN`, `Infinity`, `-Infinity`, single quotes, unescaped tab inside string, bad hex `\u00g0`. Empty object/array round-trip. Duplicate keys are preserved in order (documented): `{"a":1,"a":2}` → `7b2261223a312c2261223a327d`.

Error quality is good — offsets and expectations are precise:

```text
BOM BAD at=0 expected=a JSON value found=Token.Other
DEPTH129 BAD at=128 expected=at most 128 levels of nesting found=Token.OpenList
TRAILING BAD at=3 expected=the end of the input found=Token.Other
WS_ONLY BAD at=3 expected=a JSON value found=Token.End
```

Nesting limit is 128 containers, counted across `[]` and `{}` alike (64 mixed `[{"a":…}]` levels = 128 containers passes; 65 fails). No stack overflow at depth 129 or 1000 — clean `Bad`:

```text
DEPTH127_ARR inLen=254 encEqIn=true encLen=254 fail=false
DEPTH128_ARR inLen=256 encEqIn=true encLen=256 fail=false
DEPTH129_ARR inLen=258 encEqIn=false encLen=10 fail=true
DEPTH1000_ARR inLen=2000 encEqIn=false encLen=10 fail=true
DEPTH64_MIXED inLen=513 encEqIn=true encLen=513 fail=false
DEPTH65_MIXED inLen=521 encEqIn=false encLen=10 fail=true
```

Typed decode boundaries are exact (overflow → clean `PARSE_FAIL`, never wraparound):

```text
F_NEG_ZERO decode_f64_encode=-0.0
F_1E324 decode_f64_encode=0.0
F_5E324 decode_f64_encode=5e-324
U64_MAX decode_u64_encode=18446744073709551615
U64_MAXPLUS1 decode_u64_encode=PARSE_FAIL
U64_FLOAT decode_u64_encode=PARSE_FAIL
I64_MIN decode_i64_encode=-9223372036854775808
I64_MINM1 decode_i64_encode=PARSE_FAIL
I64_FLOAT decode_i64_encode=PARSE_FAIL
ENC_F64_NEGZERO=-0.0
VALUE_U64OVER_ASU64=999999 ASF64=1.8446744073709552e19
```

Notes: `1e-324` → `0.0` and `2e-324` → `0.0` are correctly rounded (below half of min subnormal `4.94e-324`); `5e-324` round-trips. `-0.0` preserves sign through both `Value` and typed f64. `Value.as_f64()` on `1e-324` returns `Some(0.0)`, while `as_u64/as_i64` return `None` — consistent. One false alarm during probing (AES-GCM "mismatch") was a bug in my probe helper (`fillb` starting at 0 yields `00 01 02…`, not zeros); with corrected inputs Blood matched Node exactly.

## Untested (ran out of budget)

- BLAKE3 multi-chunk/tree hashing vs an independent oracle (10,000-byte input checked only for "does not crash"; no `b3sum`/`hashlib.blake3` available). Keyed/derive-key Blake3 modes untested.
- Blake2b keyed hashing correctness against a vector (only bad-length rejection tested); Blake2s entirely untested.
- HMAC with key longer than block size, HMAC-SHA384/512/1 vectors, HKDF, Argon2, Ed25519 — present in `std.crypto` but not exercised.
- AES-GCM/ChaCha seal with non-empty AAD and non-zero key/nonce vs Node (only zero/inc inputs cross-checked; AAD case was seal-empty-AAD then open-wrong-AAD). ChaCha with wrong key untested. `seal_into`/`open_into` fixed-buffer variants untested (only the `Bytes`-appending forms).
- Timing behavior of `ct_eq` (verified functionally only; no timing measurement possible in budget).
- Programmatically constructed `Value` nested deeper than 128 (encode/eq/drop recursion) — parser caps at 128, but hand-built values were not probed.
- Invalid UTF-8 bytes inside JSON strings, lone surrogates in object keys, `\ud800\ud800` (high followed by high), NUL via literal byte in input.
- Extremely long number strings (e.g. 10^6 digits) for parser quadratic behavior/hang; chunk-boundary streaming equivalence for SHA-512/Blake2b (only `update` streaming tested for Blake3 "abc").
- Depth exactly at limit through typed `decode<T>` (derived structs) rather than `Value`.
