# W9 — self-profile / toolchain / daemon / --all-errors / --guard

Binary: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, macOS arm64, on PATH.
All probes ran in `mktemp -d` throwaway packages, every command wrapped in `timeout 15`.

## Summary (ranked)

| # | Area | Verdict | Severity |
|---|------|---------|----------|
| 1 | `--all-errors` | **No-op.** Default and `--all-errors` are byte-identical; only the *first* error per file is ever reported (1 of 5). | high |
| 2 | `blood check PATH` | **PATH argument is ignored.** Checking one file reports diagnostics from every file in the package. | high |
| 3 | `blood toolchain use <ver>` | **No validation.** Accepts a nonexistent version, writes `toolchain: "9.9.9"` into `package.blood`, and bricks every later command in that package (all try to download it). `toolchain default` *does* validate. | high |
| 4 | `--self-profile-json` | Emits the profile JSON **plus** human diagnostics/status text on the same stdout stream → not parseable JSON. | medium |
| 5 | load vs check stage | When any sibling file fails to *load*, type errors in other files are silently swallowed (no diagnostic at all). | medium |
| 6 | `--self-profile` table | A stage literally named `stage` appears (largest bucket, 49% wall) — unnamed internal stage leaks into the report. | low |
| 7 | diagnostics rendering | Code frame has no closing `  |` line and no `^^^` caret under the column, so every `--> file:L:C` frame visually truncates. | low |
| 8 | `toolchain list` | `no toolchains installed` even though the running compiler exists (implicit toolchain not listed). | low |
| 9 | `test` summary | `listed=0` while `picked=2 executed=2` — contradictory counters. | low |
| 10 | `daemon start/status/stop` | **Clean.** Works, no stray process left behind. | ok |
| 11 | `--self-profile-trace FILE` | **Clean.** Valid JSON trace; bad path degrades to a warning. | ok |
| 12 | `test --guard` vs default | **No observable difference** on a passing `std.Vec` test (identical stdout, identical exit). | inconclusive |

---

## 1. `--all-errors` reports exactly one error — identical to default

Repro (`/tmp/.../r/a.blood`, package `r`, `main.blood` removed):

```blood
namespace r

pub fn f1() -> i64 {
    let a: i64 = "s1"
    let b: i64 = "s2"
    let c: i64 = "s3"
    let d: i64 = "s4"
    let e: i64 = "s5"
    0
}
```

```
$ blood check ; echo EXIT=$?
[check] rejected type_mismatch: expected `i64`, found `str` (r.f1) at a.blood:4:18 (expr 1)
 --> a.blood:4:18
  |
4 |     let a: i64 = "s1"
error: 1 definition(s) refused
EXIT=1

$ blood check --all-errors ; echo EXIT=$?
<byte-identical to the above; grep -c rejected = 1>
EXIT=1
```

Same result with 5 unbound names in one file (`nope_a`..`nope_e`): only `nope_a` is reported
(`[load] rejected unbound_name: nope_a ...`), `grep -c rejected` = 1, default vs `--all-errors`
byte-identical (`diff` clean).

**Finding:** the flag is accepted everywhere (`blood check -h` lists it under `global:`) but has no
effect; the compiler is fail-fast per file (and per stage). A user asking for all errors gets one.

Also note the summary line is inconsistent between stages: `error: 1 definition(s) refused` is printed
for `[check]`-stage errors but **not** for `[load]`-stage errors (unbound name / duplicate definition).

## 2. `blood check <PATH>` ignores the path

Package `p` with `b.blood` (unbound `nope_one`), `c.blood` (unbound `unknown_name`), `a.blood` (a
type mismatch `let a: i64 = "str"`):

```
$ blood check      > /tmp/o1 2>&1 ; echo EXIT=$?      # EXIT=1, 8 lines
$ blood check a.blood > /tmp/o2 2>&1 ; echo EXIT=$?   # EXIT=1
$ diff -q /tmp/o1 /tmp/o2 && echo SAME_AS_PKG
SAME_AS_PKG
```

`blood check a.blood` prints the diagnostics for `b.blood` and `c.blood` and nothing about
`a.blood`. `check -h` advertises `usage: blood check [PATH|SYM...]`, so the filter is documented
but not applied (at least for file paths).

## 3. `blood toolchain use` accepts a nonexistent version and bricks the package

```
$ blood toolchain default 9.9.9 ; echo EXIT=$?
blood: toolchain 9.9.9 is not installed; run `blood toolchain install 9.9.9`
EXIT=2                                  # <- default DOES validate

$ blood toolchain use 9.9.9 ; echo EXIT=$?
pinned toolchain 9.9.9 in /private/tmp/bloodw9.2iZUpI/demo/package.blood
EXIT=0                                  # <- use does NOT validate
```

`package.blood` now contains `toolchain: "9.9.9"`, and **every** subsequent command in that package
fails after trying to hit the network:

```
$ blood check main.blood ; echo EXIT=$?
blood: toolchain 9.9.9 pinned by ./package.blood; auto-installing (set BLOOD_TOOLCHAIN_AUTO=0 or BLOOD_TOOLCHAIN=local to skip)
blood: downloading toolchain 9.9.9 (macos-arm64) from anomalyco/blood...
blood: could not download 'SHA256SUMS.txt' from release v9.9.9 of anomalyco/blood (tried curl and gh release download)
EXIT=2
```

`blood daemon start|status|stop` in the same package fail identically (exit 2) — the pin is checked
before any verb logic. A single typo in `toolchain use` is thus a persistent, repo-committed footgun
with no `--force`/confirmation and no rollback hint. (Recovery requires deleting the `toolchain:` key
or `BLOOD_TOOLCHAIN=local`.)

Read-only paths are fine:

```
$ blood toolchain list ; echo EXIT=$?        -> "no toolchains installed" EXIT=0
$ blood toolchain list --json                -> {"ok":true,"verb":"toolchain","code":0,"output":"no toolchains installed\n"} EXIT=0
$ blood toolchain use                        -> usage: blood toolchain use <ver>   EXIT=2
$ blood toolchain -h                         -> EXIT=0
```

Minor: `toolchain list` reports `no toolchains installed` although a working 0.0.19 store/toolchain
plainly exists — the ambient toolchain is not enumerated.

## 4. `--self-profile-json` output is not valid JSON on `build`

```
$ blood build --self-profile-json > /tmp/a4 2>&1 ; echo EXIT=$?
EXIT=1
$ python3 -c "import json;json.loads(open('/tmp/a4','rb').read())"
stdout NOT pure json: Extra data: line 2 column 1 (char 1808)
```

The stream is `{"profile":1,...}\n` immediately followed by the normal human diagnostics
(`[load] rejected unbound_name: ...`). Anything piping `--self-profile-json` into `jq`/`json.loads`
fails. On a *passing* `check` the JSON happened to be the only content, so the bug only shows up
when the verb also prints diagnostics/status (i.e. any failing build/check).

## 5. Load-stage failure hides type errors in other files

Package `a.blood` (`let a: i64 = "str"`) alone → correct diagnostic:

```
$ blood check ; echo EXIT=$?
[check] rejected type_mismatch: expected `i64`, found `str` (q.f1) at a.blood:4:18 (expr 1)
 --> a.blood:4:18
  |
4 |     let a: i64 = "str"
error: 1 definition(s) refused
EXIT=1
```

Same `a.blood` next to two files with unbound names → `a.blood` is never mentioned (see §2 output).
So a load error anywhere in the package suppresses the whole check stage, and the type error is not
merely reordered — it disappears entirely.

## 6–7. `--self-profile` cosmetics

```
$ blood check --self-profile ; echo EXIT=$?
profile: wall 283.715 ms, stages 283.592 ms, 19 calls in 17 stages, unattributed 0.122 ms
asks: 0 hit, 1 fresh, 0 stale
rss: discover +4.0M -> read +160K -> stage +45.9M -> receipt_read +0K -> checkout_publish +14.2M ...
stage                   ms      %    calls     avg ms     max ms   hits/misses       MiB    rss +/-  rss peak
stage              140.108   49.3        1    140.108    140.108             -         -     +45.9M     56.6M
store_commit        30.362   10.7 ...
...
ok: check
EXIT=0
```

The single largest bucket is a stage literally named `stage` (49.3% of wall) — an unnamed internal
phase leaks into both the text table and the JSON (`{"stage":"stage",...}`). Also note `1 fresh`
cache ask in a package that had just been checked, and the diagnostic code frames above never close
the frame (no trailing `  |` and no caret line under the column).

## 8. `--self-profile-trace FILE` — clean

```
$ blood check --self-profile-trace /tmp/tr1.json ; echo EXIT=$?   -> EXIT=1 (package had errors)
$ head -c 150 /tmp/tr1.json
{"traceEvents":[{"name":"cli.start","cat":"cli","ph":"i","ts":22,"s":"t","pid":28620,"tid":1,"args":{"verb":"check"}},
{"name":"RSS (MiB)","cat":"memory","ph":"C","ts":25,...

$ blood build --self-profile-trace /tmp/tr2.json                -> 3608 bytes, Chromium-trace shape
python3 json.loads -> both files valid JSON
```

Bad destination degrades gracefully (errno path, no crash, real diagnostics still printed):

```
$ blood check --self-profile-trace /nonexistent/dir/tr.json ; echo EXIT=$?
warning: failed to write profile trace /nonexistent/dir/tr.json (errno 2)
[load] rejected unbound_name: ... 
EXIT=1
```

Note the warning does not change the exit code (still the package's own status) and is `warning:`
prefixed — good behaviour. Trace files are `-rw-------` (0600), fine.

## 9. `blood daemon` — clean, no stray process

```
$ blood daemon -h
usage: blood daemon start|stop|status|serve [--stdio]
EXIT=0

# outside a daemon
$ blood daemon status ; echo EXIT=$?   -> error: daemon is not running   EXIT=1
$ blood daemon stop   ; echo EXIT=$?   -> error: daemon is not running   EXIT=1

# clean throwaway package
$ blood daemon start  ; echo EXIT=$?   -> daemon started                 EXIT=0
$ blood daemon status ; echo EXIT=$?
pid=33418 uptime_ms=22 requests=0 slots=0 rss_bytes=3358720 sessions=0/0 caches=0/0 retained=0 discarded=0 evicted=0
EXIT=0
$ blood daemon stop   ; echo EXIT=$?   -> daemon stopped                 EXIT=0
$ blood daemon status ; echo EXIT=$?   -> error: daemon is not running   EXIT=1
$ pgrep -fl 'blood daemon'             -> (nothing)
```

No crash, no hang, no leftover process. Two nits: `status` prints a bare `key=value` line with no
verb prefix (hard to grep), and `status`/`stop` on a non-running daemon exit **1** rather than a
distinct "not running" code — scripts cannot tell "down" from "broken". `daemon start` reports
success (`daemon started`) without any pid, `status` afterwards shows `uptime_ms=22`.

## 10. `blood test --guard` vs default — no observable difference

```
# t.blood
namespace s

test "vec push" {
    let v: Vec<i64> = Vec.new()
    v.push(1)
    assert v.len() == 1
}

$ blood test          ; echo EXIT=$?  -> ok listed=0 picked=2 executed=2 passed=2 failed=0 skipped=0 refused=0  EXIT=0
$ blood test --guard  ; echo EXIT=$?  -> ok listed=0 picked=2 executed=2 passed=2 failed=0 skipped=0 refused=0  EXIT=0
$ diff /tmp/k1 /tmp/k2 && echo GUARD_IDENTICAL
GUARD_IDENTICAL
```

`--guard` is a no-op on this green test (no underflow is present, so nothing to catch); both
`--guard` and `--guard=underflow` forms are accepted (`test -h`).

Related oddity captured in the same run: **`listed=0` but `picked=2`** in the summary line — the
counters contradict each other on every `test` invocation.

**Inconclusive / not covered in budget:** a genuinely overflowing index (`v[5]` past `len`) with
`--guard` vs default, and `Arena`/`std.buf` variants — the guessed stdlib paths
(`std.buf.Vec`, `std.Vec`) were rejected (`std.buf.Vec is not bound; did you mean std.Vec?`), and the
correct prelude form is `Vec.new<T>()`. Also worth a follow-up: `blood test` on a file whose entry
symbol is absent exits 2 with `refused request:` while `blood build`/`run` say
`error: expected exactly one build entry: q.main` — inconsistent wording for the same condition.

---

### Environment note

Every command in this file was run under `timeout 15`. All projects lived in `mktemp -d` dirs
(`/tmp/bloodw9*`). The daemon started in §9 was stopped and verified gone (`pgrep` empty, `status`
exit 1). One throwaway package (`/tmp/bloodw9.2iZUpI/demo`) was intentionally left with a broken
`toolchain: "9.9.9"` pin to document §3; it is outside the repo and harmless.
