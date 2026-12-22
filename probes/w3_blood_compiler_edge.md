# W3: Blood compiler & toolchain edge cases (blood 0.0.19 #54f5e63e, macOS arm64)

All invocations wrapped in `timeout 20` (builds/tests `timeout 30–60`), throwaway dirs via `mktemp -d`.
No crash (exit 101/SIGSEGV/panic) or hang was observed in the cases below.

## Findings

### F1 (bug, medium): direct recursive struct accepted without `Box`/`Vec`
```
namespace rec
pub struct S { s: S }
pub fn main() { }
```
`blood run rec.blood` -> exit 0, no diagnostics. `blood check` on the same package -> `ok: check`.
The language guide says "Recursive structs use `Vec`/`Box`". A direct self-containing struct has
infinite size and should be rejected (compare mutually recursive `type A = B` which is refused).
Only the unused-struct case was run; constructing/using a value was not completed before the time limit.

### F2 (minor CLI, low): `blood build FILE.blood` rejects a script path
```
blood build main.blood
```
exit 1, stderr:
```
error: expected exactly one build entry: main.blood
```
`blood run main.blood` works. `blood build <pkg>.<entry>` (e.g. `blood build numtest.main`) works.
The build usage says `[ENTRY]`; a `.blood` path is accepted by `run` but not `build`, with a
confusing "exactly one build entry" message.

### F3 (behavior note, low): `blood test --engine vm --show-output` refuses unconditionally
```
blood test --engine vm --show-output
```
exit 2:
```
query-v2 test scope=workspace
refused request: --engine vm cannot capture output; host effects require native execution
```
The package's test itself used only `assert` (no stdout), but the package `main` imported
`std.sys.Stdio`. Not isolated whether the refusal is per-package `main` or always for `--show-output`.

### F4 (behavior note, low): `blood cache` with no subcommand
```
blood cache
```
exit 2:
```
cache requires prune
usage: blood cache prune [--max-gb N] [--dry-run]
```
`blood cache --help` exits 0 and prints the same usage. `blood cache prune --dry-run --json` works (exit 0).

### F5 (behavior note, low): `blood new` accepts dotted package name
```
blood new /tmp/x --name foo.blood
```
exit 0: `created Blood package 'foo.blood' in ...`; `blood test` and `blood run` in it both exit 0.
Validation allows `.` in package names, so this is consistent with the validator but a package name
ending in `.blood` is surprising. `class` and `main` are also accepted as package names and build/run.
Rejected cleanly: `a-b`, `a b`, `fn`, `test`, `std`, empty, `123` (exit 2).
Path `my-proj` -> package name sanitized to `my_proj`, exit 0; path with space `my proj` -> exit 2.

### F6 (behavior note, low): `blood run --engine vm` / `blood build --engine vm` are unknown flags
Both print `unknown flag '--engine'` plus usage; `--engine` exists only on `blood test`.

## Passed / no divergence observed

- Parser/lexer: invalid UTF-8 (`invalid UTF-8 at byte 37`, exit 1); NUL byte (`script contains a NUL byte`, exit 2); 500 nested parens, 2000 nested blocks, 500 nested `if`, 500-deep `Option<...>` (`nesting exceeds maximum parser depth`, exit 1); 1000-char identifier rejected (`expected an unescaped identifier (1 to 128 bytes)`, exit 1); unclosed string and unclosed `${` (`unterminated_string`, exit 1); `/*` rejected with clear "no block comments" message (exit 1); 5000-term `1 + 1 + ...` rejected by resolve depth limit (exit 1); mutual `type A = B`/`type B = A` rejected cleanly.
- Typechecker: duplicate match arms (`1 => ..., 1 => ...`) and duplicate bool arms rejected as `unreachable_match_arm`; overlapping guarded arms (`n if n > 0` twice) accepted (exit 0); diamond trait ambiguity reported as `dot_call: ambiguous dot call .f; qualify the call with one of: ...`; trait with `Self` receiver checks (`ok: check`); impl with mismatched parameter type gives `type_mismatch`; generic read-param move rejected with `moved_read_param`.
- Scale: enum with 300 variants + 300-arm match and struct with 200 fields both pass `blood check` and `blood run` (exit 0).
- JSON: `blood --json check` (success and type error), `blood --format=json check`, `blood --json build` on error, `blood --json lint` all emit a single JSON object on stdout, empty stderr, exit 0/1 matching status. `blood --json run` exits 2 with `{"ok":false,"error":"bad_operand",...}`. `blood --json check` outside a project exits 2 with JSON `no_project`. `blood guide --json` and `blood guide list --json` exit 0 with valid JSON.
- Frozen: `blood --frozen guide` exits 2 with `guide: --frozen cannot be used with guide because it does not use a frozen store`; `blood --frozen check` in an empty dir exits 2 with `no_project`.
- Codegen consistency: one combined test (wrapping u64 add/sub/mul/bitwise/shift, popcount loop, Collatz loop, guarded match with negatives/zero/42/thresholds, stateful `loop` break value, string interpolation with UTF-8 and expressions) produced identical output across `blood run --dev`, `blood build --release --lto full`, `blood build --opt 3`, `blood test --engine vm`, and `blood test --engine native`:
  `w=18432855184945662821 b=32 c=524 cl=876543210 l=338350 i=a=-42 b=1000 s=héllo sum=-37 expr=3001`
  All five exit 0; test assertions passed on both engines. No divergence found.

## Not completed (time limit)
- Using/constructing the recursive struct from F1 (potential codegen crash/hang).
- `blood lsp` smoke (initialize/EOF) — not run.
- `blood toolchain list --json`, `blood new` against existing paths, `blood --frozen` with a fresh package (no accepted head), invalid UTF-8/NUL inside `package.blood`, trait impl missing a declared method (only mismatched-signature impl tested), negative shift / shift >= width / float NaN and negative division edge cases in codegen.
