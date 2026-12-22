# W2: derives, FFI, WebAssembly (blood 0.0.19 #54f5e63e, macOS arm64, node 26.9.0)

## Findings

### F1 (bug, high): wasm32-unknown-unknown build succeeds but any stdout write traps
```
namespace p
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out("hi\n")?
}
```
`blood build p.main --target wasm32-unknown-unknown -o a.wasm` -> `ok: built p.main -> a.wasm`, exit 0.
Node: `WebAssembly.instantiate(bytes, {})`, `e.__wasm_call_ctors(); e.main()` -> `unreachable` (RuntimeError).
Imports are `[]`; exports `memory,__wasm_call_ctors,main`.
Control: an empty `pub fn main() {}` returns 0. The `blood new` hello program (195033 bytes) and a
compute program (51039 bytes; loop, `requires`, `std.simd.i32x4`, string interpolation, Stdio) also trap.
The compute program prints `s=4950 l=6 f=4.5 é` natively. I did not isolate its non-printing parts on wasm.
Expected: a compile-time refusal, or a host import for output. `blood guide ffi` says to use this target
and mentions "even printing fails" only for wasip1.

### F2 (bug, medium): documented `@derive(abi.C)` is unbound
```
namespace f
@repr(C) @derive(abi.C, Copy)
pub struct Pt { x: i32 }
@export("f_one") pub fn one(p: Pt) -> i32 { p.x }
```
(package.blood has `ffi: Ffi { symbols: ["f_*"] }`; library package)
`blood check`:
```
[load] rejected unbound_name: abi.C is not bound; did you mean std.f32.E or std.f64.E? (lib.blood) at lib.blood:2:18
```
`blood build` exits 1 with the same message. This is the `blood guide ffi` example (`abi.C, bind.Pack` section).
Workaround: drop `abi.C`; `--emit-header` still emits the struct. The suggestion `std.f32.E` is noise.

### F3 (diagnostic/doc, low): `pack` into `Vec<u8>` or `Bytes` gives a type_mismatch with no types
With `@derive(bind.Pack) pub struct Q {..}`, `let out = Vec<u8>.new()` (or `std.bytes.Bytes.new()`), `q.pack(mut out)`:
```
[check] rejected type_mismatch (w.main) at main.blood:26:16 (expr 93)
26 |     q.pack(mut out)
```
No expected/found types. The signature needs `buf<u8>` (`std.buf.new<u8>()`); the guide only says `v.pack(mut out)`.

## Behavior to note (not counted as bugs)
- JSON: `Option<Option<u64>>` value `.Some(.None)` encodes as `null` and decodes as `.None`, so round-trip `==` is false (serde does the same).
- JSON: a lone surrogate `"\ud800"` is accepted and becomes U+FFFD (lenient; a strict parser would refuse).
- cdylib/staticlib: an overflow trap in `f_add(INT32_MAX,1)` returns to C and the process exits 0. The header documents a zero sentinel plus trap record. I did not read the trap record.
- A statically provable `requires` violation (`sum(2000)` with `requires n < 1000`) is refused at check time.

## Passed
- `@derive(std.Json)`: nested struct, enum (unit/struct payloads), Option, Vec, escapes, control char, non-BMP,
  i64 min, u64 max, f64 0.1 round-trip (equal once the `Some(None)` case is removed). Unknown fields ignored.
  Refused: missing field, trailing junk, trailing comma, leading zero, 1.5/1e2/overflow into i64, duplicate key,
  bad literal or array inside an unknown field. `-0` accepted.
- `@derive(std.SoA)`: push, swap_remove, iter give correct result.
- `@derive(bind.Pack)`: i64 min, u64 max, i8 min, str, Vec<u16>, Option<i32> round-trip equal (35 bytes).
- cdylib and staticlib + `--emit-header`: header compiles with `clang -Wall`; scalars, `[u8]`, `mut [u8]`,
  `(NULL,0)`, repr(C) struct by value/return all correct from C (`5 6 2 42 2 7 0`, both link modes).
- wasm `--emit cdylib`: instantiates with no imports; `f_add(2,3)=5`; overflow traps `unreachable` as expected.

## Not tested
CLI derive (time budget). `--emit dylib` hot reload.
