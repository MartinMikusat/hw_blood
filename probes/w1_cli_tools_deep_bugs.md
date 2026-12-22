# W1 CLI tools deep bug probe (macOS arm64)

Date: 2026-12-22. Every command below was run with `timeout 10` (except the explicit
`-x` timing runs, which used `timeout 20/30`) and compared against the installed baseline.
Known issues listed in the task are not repeated.

Tools: `bgrep 0.1.7`, `bfd 0.1.2`, `bdu 0.1.1`, `bjq 0.1.1`, `bawk 0.1.1`
Baselines: `rg 15.2.0`, `fd 10.5.0`, `/usr/bin/du`, `jq 1.8.2`, `/usr/bin/awk`

## bjq

### 1. Many core jq builtins are missing (compile error rc=3)

All of these compile in jq 1.8.2 (rc=0) and fail in bjq with
`bjq: compile error: a name that is not a builtin` (rc=3):

```sh
bjq 'recurse' <<< '{"a":{"b":1}}'
bjq 'flatten' <<< '[[1,[2]],3]'
bjq 'paths' <<< '{"a":[1,2]}'
bjq 'path(.a[0])' <<< 'null'
bjq 'getpath(["a",1])' <<< '{"a":[1,2]}'
bjq 'setpath(["a",1]; 9)' <<< '{"a":[1,2]}'
bjq 'delpaths([["a",1]])' <<< '{"a":[1,2]}'
bjq 'any(.[]; .>2)' <<< '[1,2,3]'
bjq 'all(.[]; .>0)' <<< '[1,2,3]'
bjq 'with_entries(.value+=1)' <<< '{"a":1}'
bjq 'pick(.a)' <<< '{"a":1,"b":2}'
bjq 'env.PATH' <<< 'null'
bjq 'nan' <<< 'null'
bjq 'infinite' <<< 'null'
bjq 'isnan' <<< 'null'
bjq 'tostream' <<< '[1,[2]]'
bjq 'fromstream(tostream)' <<< '{"a":[1,2]}'
bjq 'builtins|type' <<< 'null'
bjq '[inputs]' <<< '1 2 3'
bjq 'input' <<< '1 2'
bjq 'halt' <<< 'null'
bjq 'halt_error' <<< 'null'
bjq 'strptime("%Y-%m-%d")' <<< '"2020-01-01"'
bjq 'gmtime' <<< '0'
bjq 'mktime' <<< '[1970,0,1,0,0,0,4,0]'
bjq 'now|type' <<< 'null'
bjq 'pow(2;10)' <<< 'null'
bjq 'hypot(3;4)' <<< 'null'
bjq 'fma(2;3;4)' <<< 'null'
bjq 'drem(10;3)' <<< 'null'
bjq 'ldexp(1;3)' <<< 'null'
bjq 'debug' <<< '1'
bjq 'input_filename' <<< '1'
```

All of the above were individually confirmed to return rc=3 in bjq. (`leaf_paths`
is also rejected by bjq, but jq 1.8.2 rejects it too, so it is not a bug.)

### 2. `label` / `break` unsupported

```sh
bjq 'label $out | .[] | if .==3 then break $out else . end' <<< '[1,2,3]'
# bjq: compile error: a name that is not a builtin (rc=3)
# jq: 1\n2 (rc=0)
```

### 3. `split/2` fails in the parser

```sh
bjq 'split("a";"i")' <<< '"a"'
# bjq: compile error: unexpected end of query (rc=3)
# jq: ["",""] (rc=0)
```

Also reproduces with `split("";"")` and `split("a";"g")`. One-argument `split` works.

### 4. `limit` with a fractional count emits the wrong number of outputs

```sh
bjq 'limit(1.5; .[])' <<< '[1,2,3]'   # bjq: 1        rc=0
                                        # jq:  1\n2     rc=0
bjq 'limit(2.5; .[])' <<< '[1,2,3]'   # bjq: 1\n2     rc=0
                                        # jq:  1\n2\n3  rc=0
bjq 'limit(0.5; .[])' <<< '[1,2,3]'   # bjq: (empty)  rc=0
                                        # jq:  1        rc=0
```

bjq truncates/floors the count; jq counts down by 1 each emission and therefore emits
one extra value for any positive fractional limit.

### 5. Valid JSON deeper than 128 levels is rejected

```sh
python3 -c "print('['*129+'1'+']'*129)" > /tmp/d129.json
bjq -c 'type' /tmp/d129.json
# bjq: parse error: invalid JSON (rc=5)
jq  -c 'type' /tmp/d129.json
# jq: "array" (rc=0)
```

Depth 128 succeeds in bjq; depth 129 fails. jq parses depth 5000 successfully (its own
limit is 10000). This is a hard 128-level parser limit in bjq.

### 6. `ltrimstr` / `rtrimstr` silently accept non-strings

```sh
bjq -c 'ltrimstr("x")' <<< '[1,2,3]'   # bjq: [1,2,3] rc=0
                                        # jq:  rc=5, "startswith() requires string inputs"
bjq -c 'rtrimstr("x")' <<< '[1,2,3]'   # bjq: [1,2,3] rc=0
                                        # jq:  rc=5, "endswith() requires string inputs"
bjq -c 'ltrimstr("x")' <<< '5'         # bjq: 5 rc=0
                                        # jq:  rc=5
```

### 7. `tonumber` accepts surrounding whitespace

```sh
bjq -c 'tonumber' <<< '" 12 "'   # bjq: 12  rc=0
                                 # jq:  error, string (" 12 ") cannot be parsed as a number (rc=5)
```

### 8. `combinations(-1)` errors instead of returning `[]`

```sh
bjq 'combinations(-1)' <<< '[1,2]'   # bjq: error: combinations needs a count (rc=5)
                                      # jq:  [] (rc=0)
```

### 9. `-0` literal prints `-0`

```sh
bjq -c '-0' <<< 'null' | od -c   # bjq: - 0 \n
jq  -c '-0' <<< 'null' | od -c   # jq:  0 \n
```

### 10. Missing CLI flags: `--stream`, `--indent`, `--tab`, `-a/--ascii-output`, `--seq`

```sh
bjq --stream '.a' <<< '{"a":[1,2]}'   # bjq: usage error (rc=2); jq: stream events (rc=0)
bjq --indent 4 '.' <<< '{"a":1}'      # bjq: usage error (rc=2); jq: indented output
bjq --tab '.' <<< '{"a":1}'           # bjq: usage error (rc=2); jq: tab-indented output
bjq -a '.' <<< '"é"'                  # bjq: usage error (rc=2); jq: "\u00e9"
```

## bawk

### 1. Hex strings are not coerced to numbers

```sh
bawk 'BEGIN{print ("0x10"+0), ("0x10"==16), int("0x10")}' </dev/null
# bawk: 0 0 0        rc=0
awk  'BEGIN{print ("0x10"+0), ("0x10"==16), int("0x10")}' </dev/null
# awk:  16 1 16      rc=0
```

Related: `"inf"+0` and `"nan"+0` are `0` in bawk, while `/usr/bin/awk` yields `inf`/`nan`.

### 2. String length/index/substr use UTF-8 code points instead of bytes

```sh
bawk 'BEGIN{print length("é"), index("éx","x"), "["substr("éx",2,1)"]"}' </dev/null
# bawk: 1 2 [x]
awk  'BEGIN{print length("é"), index("éx","x"), "["substr("éx",2,1)"]"}' </dev/null
# awk:  2 3 []
```

The whole family diverges from POSIX awk byte semantics: `length`, `index`, `substr`,
and `printf "%c"` (`printf "%c", 233` writes UTF-8 `é` in bawk vs the single byte 0xe9
in awk). This also changes `RSTART`/`RLENGTH` for regex matches after multibyte text.

### 3. NUL bytes inside a record are counted

```sh
printf 'a\0b\n' > /tmp/nul.txt
bawk '{print length($0), NF}' /tmp/nul.txt   # bawk: 3 1
awk  '{print length($0), NF}' /tmp/nul.txt   # awk:  1 1
```

`/usr/bin/awk` truncates the record at NUL; bawk retains and counts it.

### 4. Negative values with `%x` / `%u`

```sh
bawk 'BEGIN{printf "%d|%x|%u\n", -5, -1, -1}' </dev/null
# bawk: -5|ffffffffffffffff|18446744073709551615
awk  'BEGIN{printf "%d|%x|%u\n", -5, -1, -1}' </dev/null
# awk:  -5|0|0
```

Implementation-defined formatting, but a real output divergence for negative `%x`/`%u`.

### 5. `printf` with an unknown conversion aborts

```sh
bawk 'BEGIN{printf "%z\n", 1}' </dev/null
# bawk: warning: weird printf conversion; bad printf format (rc=2, no output)
awk  'BEGIN{printf "%z\n", 1}' </dev/null
# awk:  warning + output "%|1" (rc=0)
```

### 6. Chained comparisons accepted

```sh
bawk 'BEGIN{print (1<2<3)}' </dev/null   # bawk: 1 (rc=0)
awk  'BEGIN{print (1<2<3)}' </dev/null   # awk: syntax error (rc=2)
```

Not a crash, but bawk accepts a program the baseline rejects and assigns a value to it.

Robustness notes (no bug): bawk handled 800 KB and 5 MB single lines, 200k fields,
`getline` from file/variable, `fflush`, `system`, all math builtins, `SUBSEP`, delete in
`for (k in a)`, regex `RS`, dynamic regexes and regex backtracking identically to awk.
Deep recursion fails cleanly with rc=2 (`exceeded maximum call stack depth (1024)`)
where awk SIGSEGVs (139).

## bfd

### 1. Malformed glob is silently accepted with rc=0

```sh
cd /tmp/emptydir
bfd -g '[' .      # bfd: no output, no error, rc=0
fd  -g '[' .      # fd:  [fd error]: error parsing glob '[': unclosed character class; missing ']' (rc=1)
```

Same for `-g '**['`, `-g '[a-'`. A malformed regex pattern (without `-g`) correctly exits
2 in bfd, so only the glob path swallows the parse error.

### 2. `-x` is ~5.5x slower than fd and times out on 5000 files

```sh
# directory with 1000 empty files
time (cd /tmp/k1000 && bfd -x true .)   # bfd: 8.39s rc=0
time (cd /tmp/k1000 && fd  -x true .)   # fd:  1.53s rc=0
# bfd -j 1: 9.38s (no improvement)

# directory with 5000 empty files
timeout 20 bash -c 'cd /tmp/fivek && bfd -x true .'  # rc=124 (timeout)
timeout 20 bash -c 'cd /tmp/fivek && fd  -x true .'  # rc=0
```

`-x` appears effectively serial/slow per result; fd is far faster at the same task.

### 3. `-X` splits at 4096 results, duplicating fixed command arguments

With 5000 files and `-X echo {} .`, bfd invokes the command twice (batches of 4096 and
904), so the literal `.` argument is emitted twice: output has 5002 words vs 5001 for fd
(which runs one batch of 5000). For a command with a fixed non-placeholder argument, that
argument is repeated per batch:

```sh
cd /tmp/fivek
bfd -X echo {} . | wc -w   # 5002
fd  -X echo {} . | wc -w   # 5001
```

### 4. `--color always` produces no color

```sh
cd /tmp/clean   # contains a.txt, b.log
bfd --color always '' . | od -c   # bfd: plain paths, no ESC bytes
fd  --color always '' . | od -c   # fd:  contains ESC[38;5;81m ... ESC[0m
```

### 5. Missing fd flags (rejected with rc=2)

```sh
bfd --owner nobody .            # rc=2, unexpected argument '--owner'
bfd --hyperlink .               # rc=2
bfd --format '{}' .             # rc=2
bfd --search-path .             # rc=2
bfd --ignore-file /dev/null .   # rc=2
```

`--changed-before` works for both absolute dates and relative durations (matches fd for
`2021-01-01` and `1d`); on `bogus`, bfd exits 1 and fd exits 0 (fd only warns) — bfd's
behavior is arguably stricter, noted as a divergence only.

## bgrep

No new correctness/crash/hang bugs found beyond the known list.

Verified clean:
- Malformed regexes (`'['`, `'*'`, `'(?P<x>a)'`) exit 2 with an error like rg.
- `-f /dev/null` matches rg (no matches, rc=1).
- Corrupt `.gz`, corrupt `.zst`, plain text renamed `.gz` all exit 2 cleanly with a
  diagnostic; valid gz round-trip works.
- 12 MB single line matches and non-matching cases match rg (output size/rc identical).
- Regex corpus (word boundaries, Unicode classes, lookarounds, PCRE named groups,
  backrefs, `\Q...\E`, malformed classes) produced identical output/rc to rg.
- `--json` and `--stats` differ only in timing fields.
- Flag/output corpus (`-r`, `-o`, `-c`, `-n`, `-b`, context, `--vimgrep`, `--heading`,
  `--trim`, `--max-columns`, `-m`, `--type-not`, globs, smart case, `-w`, `-x`, `-F`,
  `-v`, `-z`) matched rg; only `--debug` is unsupported (rc=2 vs rg rc=0).

## bdu

### 1. Symlink cycle with `-L` is silently ignored (rc=0, errors=0)

```sh
mkdir -p /tmp/loop && ln -s . /tmp/loop/self
bdu -s -L /tmp/loop
# bdu: 0\t/tmp/loop   (rc=0, summary errors=0)
du -k -s -L /tmp/loop
# du:  du: Cyclical symlink from /tmp/loop/self to ... (rc=1)
```

bdu neither reports the cycle nor increments `errors`; it reports a clean successful
zero-size scan.

### 2. `-L` totals under-count symlink targets compared with `du -L`

```sh
mkdir -p /tmp/sym
python3 -c "open('/tmp/sym/f','wb').write(b'x'*5000)"
ln -s f /tmp/sym/s
du  -k -s -L /tmp/sym   # 16
bdu -s -L /tmp/sym      # 8
```

Same 4 KiB gap on the larger test tree (`du -k -s -L` = 196 vs `bdu -s -L` = 192).
bdu deduplicates the inode reached through the symlink; `du -L` counts the dereferenced
path as an additional entry. `-l` and non-`-L` totals match du exactly.

### 3. Broken symlink under `-L` exits 1 where du exits 0

```sh
mkdir -p /tmp/broken && ln -s /nonexistent /tmp/broken/bad
bdu -s -L /tmp/broken   # rc=1, error printed
du  -k -s -L /tmp/broken  # rc=0, 0
```

Lower priority (bdu is stricter), recorded as a divergence.

### 4. Export omits `dsize` for symlink entries

In `bdu -o - <dir>`, regular files have `asize` and `dsize`, while symlink entries have
only `asize`, `mtime`, `notreg`, `symlink`:

```json
{"name":"link.txt","asize":8,"mtime":1797975553,"notreg":true,"symlink":true}
```

Regular files: `{"name":"leaf.txt","asize":3,"dsize":4096,"mtime":...}`. Strict ncdu
consumers expect `dsize` for size accounting; round-trip through bdu itself still works.

Verified clean: `--by-ext`, `--flat`, `--tree`, `--paths-only`, `-o`/`-f` round-trip
(output byte-identical apart from scan timing), 60-level deep nesting, hardlink accounting
with and without `-l` matching `du` (192/196), proper ncdu JSON import (files and dirs
classified correctly, totals match), invalid import/missing path/size/sort/max-depth all
exit 2 with diagnostics, empty directory and `--top 0` handled cleanly.
