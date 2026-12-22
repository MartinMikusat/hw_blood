# W5 probe — `blood lsp` JSON-RPC, `lint --fix`, `test --last/--failed/--list`, `--store-branch`

Binary: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)` (macOS arm64, on PATH)
Scratch project: `blood new proj` in a `mktemp -d` dir. Every command wrapped in `timeout 15`.
All findings below were reproduced at least twice; exit codes captured directly from `blood`
(not from a pipeline).

Scratch template used throughout:

```blood
namespace proj

pub fn greet() -> str {
    "hello from proj\n"
}

pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out(greet())?
}

test "greets" {
    assert greet() == "hello from proj\n"
}
```

---

## F1 (HIGH) — `blood lsp` advertises `hoverProvider` / `definitionProvider` / `documentSymbolProvider` / `workspaceSymbolProvider`, but all four are dead: they always return `null` / `[]`

`initialize` result:

```json
{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"positionEncoding":"utf-16",
 "textDocumentSync":{"openClose":true,"change":1,"save":{"includeText":false}},
 "hoverProvider":true,"definitionProvider":true,"documentSymbolProvider":true,
 "workspaceSymbolProvider":true,"foldingRangeProvider":true},
 "serverInfo":{"name":"blood","version":"0.0.19"}}}
```

### 1a. hover — 0 hits over 182 positions, including the definition site itself

Repro (real LSP framing over stdin, full-parse sync `didOpen` of the valid file above):

```python
send({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":0,
      "rootUri":"file://<proj>","capabilities":{}}})
send({"jsonrpc":"2.0","method":"initialized","params":{}})
send({"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{
      "uri":"file://<proj>/main.blood","languageId":"blood","version":1,"text":SRC}}})
# then sweep:
for ln in range(13):
    for ch in range(0, 40, 3):
        hover(ln, ch); definition(ln, ch)
```

Result (`main.blood`, 13 lines):

```
hover tried=182 hits=0
definition hits=0
```

Spot checks at the exact token positions (0-based `line,character`):

```
hover@def greet(2,8):    OK {"jsonrpc":"2.0","id":2,"result":null}
hover@call greet(7,31):  OK {"jsonrpc":"2.0","id":4,"result":null}
hover@def main(6,8):     OK {"jsonrpc":"2.0","id":6,"result":null}
hover@assert call(11,11):OK {"jsonrpc":"2.0","id":8,"result":null}
  def@def greet:         OK {"jsonrpc":"2.0","id":3,"result":null}
  def@call greet:        OK {"jsonrpc":"2.0","id":5,"result":null}
```

Not a timing/indexing race: after a 4 s settle before the first hover, still `result: null`
on `(2,7)` and `(2,8)`. Not a position-encoding issue either (`positionEncoding: "utf-16"`,
ASCII source, columns 0–39 covered). Every request is answered (`id` matches, no error) with
a null result, so a client shows an empty hover popup and "go to definition" silently does
nothing on 100 % of symbols, including across two functions in the same file.

### 1b. documentSymbol / workspaceSymbol — advertised, return empty lists

```
request textDocument/documentSymbol on main.blood (3 top-level defs + 1 test):
OK {"jsonrpc":"2.0","id":10,"result":[]}

request workspace/symbol {"query":"greet"}:
OK {"jsonrpc":"2.0","id":366,"result":[]}
```

`textDocument/foldingRange` on the same file *does* work, so the document is parsed and
positions are known:

```
OK {"jsonrpc":"2.0","id":367,"result":[{"startLine":2,"endLine":4},
 {"startLine":6,"endLine":8},{"startLine":10,"endLine":12}]}
```

### 1c. no completion capability at all

`textDocument/completion` is neither advertised nor implemented:

```
OK {"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"method not found: textDocument/completion"}}
```

`textDocument/references` and `textDocument/formatting` are also `-32601`. Editor users get
hover + goto + outline, i.e. exactly the three things that return nothing, so the server is
net-useless today (`foldingRange` works).

Impact: `blood lsp` is the only advertised editor surface; the working part
(`publishDiagnostics`, see F2) is fine, but half the advertised capability set is a lie, so
clients enable UI that never resolves.

---

## F2 (MEDIUM) — diagnostics work (good), but the server pushes them for files the client never opened, on every unrelated change, and sometimes without a `version`

Syntax error and sema error are both reported correctly (`didOpen`/`didChange` full sync):

```
NOTE textDocument/publishDiagnostics {"uri":".../main.blood","version":2,"diagnostics":[
 {"range":{"start":{"line":14,"character":9},"end":{"line":14,"character":10}},
  "severity":1,"code":"syntax_error","source":"blood",
  "message":"rejected syntax_error: expected an unescaped identifier (1 to 128 bytes)"}]}

NOTE textDocument/publishDiagnostics {"uri":".../main.blood","version":2,"diagnostics":[
 {"range":{"start":{"line":14,"character":12},"end":{"line":14,"character":25}},
  "severity":1,"code":"unbound_name","source":"blood",
  "message":"rejected unbound_name: no_such_fn"}]}
```

Problems:

1. **Unsolicited diagnostics for never-opened files.** With a broken `bad.blood` present on
   disk, opening *only* `main.blood` immediately produces
   `publishDiagnostics` for `file:///.../bad.blood` — and the same URI is re-published after
   every `didChange` of `main.blood` (2 notifications per edit, one of them unrelated).
   A client that tracks only opened documents sees squiggles/gutter marks for a file it
   believes is closed.
2. **Inconsistent `version` field**: the first publish for `bad.blood` has no `version` key,
   later ones carry `"version":1`. LSP says a publish for a document should carry the
   version it corresponds to; a stale/mismatched entry makes clients drop or mis-order them.
3. No diagnostic is ever published *clearing* a file (opening a valid file produces no
   `diagnostics: []` for it), so a client that opened the file while broken keeps an old
   error if the final repaired publish is missed.

---

## F3 (LOW, working as intended — recorded so it is not re-reported) — framing / lifecycle errors are handled cleanly

* Message with no `Content-Length`: process exits **1**, stderr
  `blood lsp: frame error (FrameErrorKind.MissingContentLength): missing Content-Length header`, empty stdout.
* `Content-Length: -5`: exits **1**, stderr
  `blood lsp: frame error (FrameErrorKind.InvalidContentLength): Content-Length must be a non-negative integer`.
* Malformed JSON body: `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}`, server survives.
* Request before `initialize`: `{"id":1,"error":{"code":-32002,"message":"server not initialized"}}`, then `initialize` still succeeds.
* `exit` without prior `shutdown` → exit code **1** (LSP-spec correct); `shutdown` then `exit` → **0**; stdin EOF → **1**.
* Hover/definition/completion on a closed or never-opened URI → clean `result:null` / `-32601`, no crash.

No hangs observed anywhere in `blood lsp`; every request got a reply within the 15 s budget.

---

## F4 (HIGH) — `blood lint --fix` is a silent no-op: exits 1, prints the unchanged findings, and rewrites nothing

Repro:

```bash
cd proj && cat > lints.blood <<'EOF'
namespace proj

fn unused_let() -> i64 {
    let x: i64 = 5
    let y: i64 = 7
    y
}

fn unused_param(a: i64, b: i64) -> i64 {
    a
}

fn shadow(s: i64) -> i64 {
    let s: i64 = s + 1
    s
}
EOF
cp lints.blood lints.bak
blood lint --fix --dry-run; echo "dry=$?"     # 1
diff lints.blood lints.bak                    # identical
blood lint --fix; echo "fix=$?"               # 1
diff -u lints.bak lints.blood                 # EMPTY — file untouched
blood lint; echo "relint=$?"                  # 1 — same two findings again
```

Exact output (identical for `lint`, `lint --fix --dry-run` and `lint --fix`, byte for byte):

```
lints.blood:14:5: advice lint[shadowed_param] (proj.shadow): local binding `s` shadows parameter `s` in `proj.shadow` | fix: rename the local binding so parameter `s` remains unambiguous
lints.blood:4:5: warning lint[unused_local] (proj.unused_let): local binding `x` is never read | fix: remove the binding or prefix it with `_` (`_x`) if intentionally discarded
```

* `--fix` provides **no** feedback whatsoever that it did nothing: no `fixed 0`/`fixed N`
  line, no "not fixable" note, exit code stays 1 (same as without `--fix`), stdout identical
  to the plain lint run. There is no way for a script or user to tell a no-op `--fix` from a
  successful one except by diffing the tree.
* `--dry-run` prints no patch preview — again just the finding list — so it cannot answer
  "what would change?".
* It is not "honest but unhelpful" either: `--json` marks exactly these findings
  `"fixable":false` yet still prints a `| fix:` suggestion in the TTY output, and
  `blood lint -h` advertises `[--fix [--dry-run]]` with no note about which rules are
  auto-fixable:

```json
{"rule":"unused_local","tier":"correctness","severity":"warning",
 "message":"local binding `x` is never read",
 "suggestion":"remove the binding or prefix it with `_` (`_x`) if intentionally discarded",
 "fixable":false}
```

No form of lint finding tried produced a `"fixable":true` entry (`shadowed_param`,
`unused_local`), and no lint run ever modified a file. Verified against a clean file too:
`blood lint --fix` → `ok: 0 lint findings`, exit **0** (so exit 0 only means "no findings",
never "fixed").

---

## F5 (MEDIUM) — `blood test --last` exits 0 while replaying a run recorded as failed (`ok:false`, `exit_code:1` in its own JSON)

```bash
blood test ; echo $?          # 1  (one test fails)
blood test --last >/dev/null; echo $?
# 0   <-- should mirror the recorded verdict
```

Full output of the non-zero-recording run first:

```
query-v2 test scope=workspace
proj.also bad (depth 0, Direct) native
  fail cases=1: blood failure: assert failed in proj:proj.also bad#ef94c583e347 (failing.blood:8)
"a" != "b"

  rerun: blood test 'proj.also bad' --engine native
...
listed=0 picked=4 executed=1 passed=1 failed=1 skipped=0 refused=2 cached=1
# exit 1
```

Then the replay:

```
$ blood test --last; echo "EXIT=$?"
last test run #2 (2026-12-22T21:52:47.29614Z) mode=default scope=workspace
FAIL proj.also bad (fail, native): blood failure: assert failed in proj:proj.also bad#ef94c583e347 (failing.blood:8)
"a" != "b"

  rerun: blood test 'proj.also bad' --engine native
picked=4 executed=1 passed=1 failed=1 skipped=0 refused=2 cached=1
EXIT=0
```

The human-readable line literally says `failed=1`, the JSON for the same replay says
`"ok":false,"exit_code":1`, and the process still returns **0**:

```
$ blood test --last --json; echo "EXIT=$?"
{"schema_version":1,"seq":3,...,"failed_only":true,"ok":false,"exit_code":1,
 "picked":1,"executed":1,"cached":0,"passed":0,"failed":1,...
EXIT=0
```

So `blood test --last` cannot be used as a CI/editor gate: a green exit code can hide a
failed suite. (`.exit_code` in the payload is the value that *should* have been the process
status.)

Related, minor: sequential `blood test --last` invocations keep re-saving the replay as a new
run (`seq 2`, `seq 3`, …) and `--last` then replays the *replay*, so "last" drifts to the
narrowest scope (`scope=reaching`, `failed_only:true`) instead of the last full suite, with a
note `note: failed-only rerun (not a full suite run); run `blood test` to verify all tests`.
The note is only printed when the previous run happened to be failed-only, so in a normal
session `--last` silently stops meaning "the whole last suite".

---

## F6 (LOW) — `--last` / `--failed` / `--list` otherwise behave sensibly (no bug; recorded for completeness)

```bash
$ blood test --list            # EXIT=0
query-v2 test scope=workspace
proj.greets (depth 0, Direct) native
ok listed=1 picked=1 executed=0 passed=0 failed=0 skipped=0 refused=0

$ blood test --last            # first run ever, EXIT=2
error: no saved test run found; run `blood test` first

$ blood test --failed          # first run ever, EXIT=2
error: no saved test run found; run `blood test` first

$ blood test --failed          # last run had zero failures, EXIT=0
no failed tests in the last saved run (passed=1)

$ blood test --failed          # last run had failures, EXIT=1, scope shrinks to reaching
query-v2 test scope=reaching
proj.also bad (depth 0, Direct) native
  fail cases=1: ...
listed=0 picked=1 executed=1 passed=0 failed=1 skipped=0 refused=0
```

No hangs, no crash, no stack of stale state. Good messages for the empty-report case.

---

## F7 (MEDIUM) — `--store-branch` gives no isolation where it is readable, and is unusable where it matters; branch names are never validated

### 7a. Two different branch names read the *same* saved run (no isolation)

```bash
$ blood --store-branch alpha test --last
last test run #4 (2026-12-22T21:52:52.42581Z) mode=default scope=workspace
ok picked=1 executed=0 passed=1 failed=0 skipped=0 refused=0 cached=1
# EXIT=0

$ blood --store-branch beta test --last
last test run #4 (2026-12-22T21:52:52.42581Z) mode=default scope=workspace   <-- identical seq + timestamp
ok picked=1 executed=0 passed=1 failed=0 skipped=0 refused=0 cached=1
# EXIT=0
```

`alpha` and `beta` are different names yet return the identical run id and timestamp, i.e. the
test-report store is read from the same place regardless of `--store-branch`. A branch flag
that silently reads the default branch's data is worse than an error: an agent switching
branches sees another branch's verdicts.

### 7b. `blood test --store-branch` refuses, so a branch can never be populated with the verb that reads it

```bash
$ blood --store-branch alpha test; echo $?
query-v2 test scope=workspace
refused request: --store-branch requires a stored test snapshot; K2 tests a captured checkout
listed=0 picked=0 executed=0 passed=0 failed=0 skipped=0 refused=1
# EXIT=2
```

Same for `--db DIR --store-branch alpha test` (so it is not a "wrong store directory" issue).
Meanwhile `--last` (7a) happily reads. Net effect: `blood test --store-branch X` always fails,
but `blood test --store-branch X --last` succeeds and ignores X.

### 7c. `--store-branch` on other verbs fails with a cryptic, hint-less error — even for an empty name

```bash
$ blood check --store-branch alpha; echo $?
error: this store belongs to another branch
# EXIT=2
```

Same exact message, exit 2, for all of these (no validation of the value, no mention of which
branch the store belongs to, no hint how to create/switch one, and `blood --help-all` documents
only `--store-branch NAME`):

```
--store-branch ""        -> error: this store belongs to another branch   (EXIT=2)
--store-branch "  "      -> error: this store belongs to another branch   (EXIT=2)
--store-branch "a/b"     -> error: this store belongs to another branch   (EXIT=2)
--store-branch "a b"     -> error: this store belongs to another branch   (EXIT=2)
--store-branch "UPPER"   -> error: this store belongs to another branch   (EXIT=2)
--store-branch "master"  -> error: this store belongs to another branch   (EXIT=2)
```

An empty or whitespace-only branch name is accepted by the flag parser and routed into the
store as if it were a real branch; there is no "invalid branch name" path at all. Only a
leading `-` is caught, and by the flag parser rather than branch validation:

```
$ blood check --store-branch -x
flag '--store-branch' requires a value
usage: blood check [PATH|SYM...]
# EXIT=2
```

Also note `--store-branch` makes `check`/`lint` unusable out of the box on any freshly created
package (nothing in `blood new`, `blood guide`, or `--help-all` tells you how to create the
matching branch), so the flag is effectively a footgun: pass it and every verb dies with a
message that does not say what to do.

---

## F8 (LOW) — `assert 1 == 2` is refused as `untyped_literal`, so the most natural failing test cannot even be compiled

Discovered while writing a deliberately failing test (the `guide testing` way):

```blood
test "bad math" { assert 1 == 2 }
test "good"     { assert 1 == 1 }
```

```
refused proj.bad math: [check] rejected untyped_literal: the literal has no type from its slot:
annotate the binding (`let n: u64 = 0`), suffix it (`1u64`), or type the field or parameter it
fills (proj.bad math) at failing.blood:4:12 (expr 2)
refused proj.good: [check] rejected untyped_literal: the literal has no type from its slot: ...
listed=0 picked=4 executed=1 passed=1 failed=1 skipped=0 refused=2 cached=1
```

`assert "a" == "b"` compiles and fails at runtime, but the plain-integer form — the example a
new user types first — is a compile-time refusal with machinery-level advice
(`let n: u64 = 0`, "the field or parameter it fills") inside a test body that has neither.
The template from `blood new` (`assert greet() == "..."`) avoids the trap, so this only
surfaces when writing new tests.

`blood lint` on a similar construct shows the same class of error for `let`:

```blood
fn unused_let() -> i64 { let x = 5  let y: i64 = 7  y }
```
```
[check] rejected untyped_literal: type variable ?0 is still open here; its type came from the
slot type: annotate that type (proj.unused_let) at lints.blood:4:13 (expr 1)
error: 1 definition(s) refused
```

Not a crash, but it means "just run lint" fails on idiomatic-looking source with a message
about type variables.

---

## Summary table

| # | Area | Verdict | Severity |
|---|------|---------|----------|
| F1 | `blood lsp` hover / definition / documentSymbol / workspaceSymbol | advertised in `initialize`, always `null` / `[]` (0/182 hover + 0/182 definition hits) | HIGH |
| F1c | `blood lsp` completion | not advertised, `-32601`; references + formatting also `-32601` | MEDIUM |
| F2 | `blood lsp` diagnostics | correct for syntax + sema, but pushed for never-opened files, repeated per edit, missing `version` | MEDIUM |
| F3 | `blood lsp` framing/lifecycle | all edge cases handled cleanly, no hangs | OK |
| F4 | `blood lint --fix` | silent no-op: exit 1, no output change, file byte-identical, no "fixed N", `--dry-run` has no preview | HIGH |
| F5 | `blood test --last` | exits **0** replaying a run whose own JSON says `ok:false, exit_code:1`; also drifts to replayed replays | MEDIUM |
| F6 | `blood test --list/--failed` empty-state | correct exit codes (0/2) and messages | OK |
| F7a/b | `--store-branch` isolation | `alpha` and `beta` read the identical saved run; `test --store-branch` always refuses | MEDIUM |
| F7c | `--store-branch` validation | empty/whitespace/slash/space names accepted, all yield `error: this store belongs to another branch` with no hint | MEDIUM |
| F8 | `assert 1 == 2` | refused as `untyped_literal` with irrelevant advice | LOW |

No crash, panic, or hang was observed in any of the four areas; every misbehaviour above is a
silent wrong answer (false LSP capabilities, no-op `--fix`, exit code 0 on a failed replay,
non-isolated store branch) rather than a hard failure.

### Caveats

* `bad.blood` (a deliberately broken file) makes `blood check` and `blood lint` fail the whole
  package (exit 1) — expected, removed before the lint/`--fix` probes.
* `--last`/`--store-branch` probes share one store; the run sequence numbers in the excerpts
  (1 → 4) reflect that shared history, which is F7a.
