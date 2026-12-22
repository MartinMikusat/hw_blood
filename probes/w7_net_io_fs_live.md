# w7 — live `std.sys.Fs`, sockets, `std.num` probes (Blood 0.0.19, macOS arm64)

Binary: `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)` on PATH.
All probes ran in `mktemp -d` throwaway packages, every command wrapped in `timeout 15`.

**Headline:** the runtime I/O and numeric behavior I could reach is *correct* — no crash, hang, wrong
value or wrong error kind. What is broken is the **documentation/API surface**: three of the four areas
named in the brief (`write_atomic`, `read_dir`, `std.net`, `std.fmt`) **do not exist in 0.0.19**, and
`blood guide std` describes a `std.sys.Fs` with 8 methods when the real service has 52. Every compile
iteration was spent discovering that by trial and error.

---

## F1 (high) — `blood guide std` is materially wrong about `std.sys.Fs`; half the reachable I/O API is undocumented

`blood guide std` says:

```
std.sys.Fs (needs { std.sys.Fs }; in Host; all fail { std.sys.IoError }):
  read_text(str)->str read(str)->Vec<u8> write(str,Vec<u8>) std.sys.write_text(str,str)
  list(str)->Vec<std.sys.DirEntry> exists(str)->bool make_dir_all(str) open(str,std.sys.OpenHow)->std.os.Fd close(move fd:std.os.Fd)
```

`blood show std.sys.Fs --sig` (52 lines) shows the real service also has `read_into`, `read_text`,
`list_lossless`, `stat`, `stat_fd`, `remove`, `rename`, `create_dir_mode`, `read_link`, `resolve`,
`remove_tree`, `read_some`, `write_all`, `sync`, `lock`, `size`, `read_at`, `write_at`, `truncate`,
`copy_file_with`, `symlink`, `mmap_ro_os`, `stat_follow_os`, `sync_dir_os`, `set_times*`, `link_os`,
`open_mode_os`, `read_into_os`, `write_os`, `remove_os`, `rename_os`, `exists_os`, `native_fd`,
`temp_seed`, … — i.e. the entire `read_at`/`write_at`/`truncate`/`stat`/`symlink`/`remove_tree` surface
is invisible to a guide-only reader.

Concrete doc/name errors, each verified by compiler rejection:

| `blood guide std` says | actually | verified compiler message |
|---|---|---|
| `std.sys.make_dir_all(str)` | `std.sys.Fs.make_dir_all(str)` | `unbound_name: std.sys.make_dir_all is not bound; did you mean std.test.MemFs.make_dir_all …` |
| `write_text` is an `Fs` method | free fn `std.sys.write_text(str, str)` | `dot_call: no method `write_text` on `std.sys.Fs` (available: read, read_into, read_text, write, list, list_lossless, …)` |
| `std.show<T:Show>(T)->str` | `std.text.show<T>(T)->str` | `unbound_name: std.show is not bound; did you mean cli.show or std.Gen.show` |
| `parse_i64 … fails { Malformed, std.Overflow }` | error type is `std.Overflow` | `unbound_name: std.num.Overflow is not bound; did you mean std.Overflow?` |

Repro:
```bash
D=$(mktemp -d) && cd "$D" && timeout 15 blood new p && cd p
cat > main.blood <<'EOF'
namespace p
pub fn main() needs { std.sys.Fs } { std.sys.make_dir_all("/tmp/x") }
EOF
timeout 15 blood check; echo "exit=$?"
```

## F2 (high) — `dot_call` "available: …" list is truncated and there is no way to enumerate an enum's variants

```
[check] rejected dot_call: no method `zzz_nope` on `std.sys.Fs` (available: `read`, `read_into`,
`read_text`, `write`, `list`, `list_lossless`, ...)
```

The list stops at 6 of 52 and offers no `blood show --all` / `map --sig` counterpart that expands it.
Worse, the two discovery verbs that look like they should answer it do not:

* `blood show std.sys.OpenHow --sig` prints **one line and no variants**:
  `1 | pub enum std.sys.OpenHow`  (contrast: the `dot_call` error *did* print variants)
* `blood map std.sys.OpenHow` prints only the doc comment, no variant names.

So the only way to learn `OpenHow`'s 15 variants is to write a deliberately wrong variant and read
the error:
```
[check] rejected unknown_field: no variant `read_write` on std.sys.OpenHow: it has `Read`,
`ReadNonBlock`, `ReadNonBlockNoFollow`, ... (15 variants)
```
…which again truncates (4 of 15).

## F3 (medium) — fieldless enum variants must not be called with `()`; the error only appears *after* the `unknown_field` fix

```blood
std.sys.Fs.open(p, std.sys.OpenHow.read_write())   // error 1: no variant `read_write`
std.sys.Fs.open(p, std.sys.OpenHow.ReadWrite())    // error 2: unsupported_type: `ReadWrite` has no fields: write it without parentheses
std.sys.Fs.open(p, std.sys.OpenHow.ReadWrite)      // ok
```
Repro (exit=1 on each step):
```bash
cd <proj>; timeout 15 blood check
```
Two round-trips for one call site, on an API with no documented variants (F2).

## F4 (medium) — a linear `Fd` obtained with `?` cannot be closed unless the whole body is failure-free; `defer close` needs `?? ()`

Minimal shape that fails (`blood check` exits 1):
```blood
let fd = std.sys.Fs.open(path, std.sys.OpenHow.ReadWrite)?
let n = std.sys.Fs.read_at(fd, 100u64, 10u64, mut b)?   // `?` here is a path that skips the close
std.sys.Fs.close(move fd)?
```
```
[access] rejected linear_not_consumed: linear value `fd` must be consumed before scope exit
 at main.blood:33:13  | hint: consume `fd` on every exit path (e.g. `close(move fd)` or return it)
```
Adding `defer std.sys.Fs.close(move fd)` then fails *again* with `unhandled_failure: std.sys.Fs.close
raises std.sys.IoError`; it only compiles as `defer std.sys.Fs.close(move fd) ?? ()`. Correct design,
but the `?`-per-line idiom the guide teaches (`Blood guide`, law 3) walks straight into it, and the
first error points at the *use* line, not the un-consumed exit.

## F5 (info) — `std.net`, `std.fmt`, `std.sys.Fs.write_atomic`, `Fs.read_dir` do not exist in 0.0.19

```bash
timeout 15 blood show std.net --sig
# error: not found: definition `std.net` — branch main has no such definition; did you mean:
#   std.Set, std.Gen, std.Vec, bind.remaining_budget, cli.next_value_words_bytes (and 3 more)?
timeout 15 blood show std.fmt --sig
# error: not found: definition `std.fmt` — … did you mean std.text.fmt_f32_fixed,
#   std.text.fmt_f32_fixed_ties_even … ?
timeout 15 blood map --sig 'std/net*'    # prints "skipped=0", exit 0, no output (silent no-match)
```
`blood map --sig 'std/net*'` returning exit 0 with `skipped=0` and zero matches is a silent-failure
shape: a typo'd/absent module glob is indistinguishable from a successful empty query.

**`write_atomic` does not exist at all** (no `Fs` method, no free `std.sys` fn). Closest available:
`Fs.rename` (rename-over) + `Fs.copy_file_with` + `Fs.sync`/`Fs.sync_dir_os` — no documented
"write temp then rename" helper. `read_dir` likewise: the real name is `Fs.list` / `Fs.list_lossless`.
`std.sys.Fs.write_at(fd, at, bytes)` is a *pread/pwrite-style offset write*, not atomic replace.

Sockets are named as expected but live at the libc layer, not `std.net`:
`std.os.bind/accept/accept_nonblocking/connect_fd/send_to` (`needs { std.os.Libc }`, `fails { std.os.Errno }`),
plus `std.sys.SocketAddr` and `std.os.TcpConnectStart`. `std.os.Libc` is explicitly not in `std.sys.Host`,
so none of this is reachable from a plain `blood run` root — I could not exercise loopback TCP/UDP
without standing up a libc layer, which was out of the time budget. **This is the one brief item left
unverified rather than verified-correct.**

---

## Verified-correct behavior (no bug found)

Probe package `<mktemp -d>/fsproj`, `blood run -- "$ROOT"`, **exit 0**, exact output:

```
A write_nodir => IoError
A exists(after failed write)=false
B read_nonexistent => IoError
C list(empty)=0
C list(nonexistent) => IoError
C list(file) => IoError
D remove_tree(symlink) => ok
D target dir still exists=true inner=true
D link still exists=false
E big wrote=5000000 read=5000000 match=true
```
Second run, same package (**exit 0**):
```
F read_text(dir) => IoError
F read(dir) => IoError
G remove_tree(nonexistent) => ok
G remove(nonexistent) => IoError
H remove(nonempty dir) => IoError
I read_at(100) n=0 bytes=0
I write_at(20) n=2
I after truncate size=3
I after truncate grow size=10
J exists(broken link)=true
K stat(broken) => ok Stat { kind: symlink, len: 83, … inode: 270534003, mode: 41453 … }
M write_text over existing => second
```

Findings on each brief item:

* **`write_atomic` over existing / read-only / missing parent** — no such function (F5).
  * Missing parent dir: `std.sys.write_text` → `IoError`, and no file is created (`exists=false`). ✔
  * Over existing file: silently truncates and replaces (`"orig"` → `"second"`). Documented as plain
    write, no atomicity. ✔ (correct, but there is no atomic variant — see F5.)
  * Read-only file: not reachable as root, so not probed; `H remove(nonempty dir) => IoError` shows the
    errno layer does reject and report. Not verified for `EACCES` specifically.
* **`remove_tree` on a symlink to a directory** — deletes **the link only**; the target tree survives
  (`D target dir still exists=true inner=true`, `D link still exists=false`). Correct, does not follow. ✔
* **`read_dir`** — real API is `Fs.list`. Empty dir → `len=0`; nonexistent → `IoError`; **file path →
  `IoError`** (does not silently return empty). ✔
* **5 MB round-trip** — wrote 5,000,000 bytes via `Bytes` + `Fs.write`, read back with `Fs.read`,
  `read=5000000 match=true`. No truncation, no hang. ✔
* **`Fs.remove` vs `remove_tree` on nonexistent** — `remove` errors, `remove_tree` is idempotent
  (`=> ok`). Asymmetric but defensible; undocumented either way. ✔
* **`read_at` past EOF** — `n=0`, buffer untouched (`bytes=0`), no panic. ✔
* **`write_at` past EOF** — `n=2`, creates a sparse hole. ✔
* **`truncate` shrink → grow** — `3` then `10`. ✔
* **`Fs.stat` on a broken symlink** — succeeds with `kind: symlink` (lstat semantics), so
  `exists()` on a broken link is `true`. Consistent, but worth documenting since `exists → true` while
  `read_text → IoError` on the same path looks contradictory to callers. ✔
* **`read`/`read_text` on a directory** — clean `IoError`, no garbage bytes and no hang. ✔

## `std.num` — all edge cases correct

Probe in `<mktemp -d>/proj`, `blood run`, **exit 0**, exact output:
```
9223372036854775807 => ok 9223372036854775807
9223372036854775808 => OVERFLOW
-9223372036854775808 => ok -9223372036854775808
-9223372036854775809 => OVERFLOW
 => MALFORMED
  12 => MALFORMED
+5 => ok 5
0x10 => MALFORMED
0012 => ok 12
18446744073709551615 => ok 18446744073709551615
18446744073709551616 => OVERFLOW
-1 => MALFORMED
 => MALFORMED
NaN => ok NaN
nan => ok NaN
inf => ok inf
-inf => ok -inf
Infinity => ok inf
0.0 => ok 0.0
-0.0 => ok -0.0
1e-400 => ok 0.0
1e400 => ok inf
 => MALFORMED
1.5x => MALFORMED
 1.5 => MALFORMED
```
* `parse_i64`: `i64::MIN` and `i64::MAX` accepted exactly; one-past on both ends → `std.Overflow`
  (not `Malformed`). ✔ No `MIN`/`MAX` off-by-one, which is the classic bug here.
* `parse_u64`: `u64::MAX` accepted, `MAX+1` → `std.Overflow`, `"-1"` → `std.Malformed`. ✔
* `parse_f64`: `NaN`/`nan`/`inf`/`-inf`/`Infinity` all accepted (case-insensitive); `-0.0` round-trips
  as `-0.0` (sign preserved through `std.text.show`); `1e-400` → `0.0` (underflow, no `Overflow`),
  `1e400` → `inf` (overflow → inf, **not** an error); leading whitespace and trailing junk rejected. ✔
  Note: `1e400 => inf` rather than a failure is a defensible IEEE choice but is *not* documented —
  a caller checking for `Overflow` from `parse_f64` will never see it (`parse_f64` only raises
  `Malformed`).
* No integer radix formatting found under the names in the brief: there is no `std.fmt` (F5). The
  `perf` guide mentions `Bytes.push_hex`, but the `std` guide's `Bytes` card omits it, so I did not
  establish a hex/binary/octal API to test.

## Exit codes (verified)

| case | exit |
|---|---|
| `blood check` with `type_mismatch` | 1 |
| `blood run` where a definition is refused (`error: 1 definition(s) refused`) | 1 |
| `blood map --sig 'std/net*'` (no match) | 0, stdout `skipped=0` |
| successful `blood run` | 0 |

Note: piping `blood check` into `tail` masks the real status (`tail`'s 0) — every exit code above was
taken without a pipeline.

---

## Suggested fixes, in priority order

1. Regenerate `blood guide std` from `blood show --sig` output, or at minimum add the missing
   `Fs` methods (`remove_tree`, `stat`, `read_at`, `write_at`, `truncate`, `rename`, `symlink`,
   `copy_file_with`, `size`, `sync`) and fix the four wrong names in F1.
2. Make `dot_call`'s "available: …" list expandable (`blood show std.sys.Fs --list-methods`) and make
   `blood show …/--sig` on an enum print its variants — it already has them in memory, as the
   `unknown_field` diagnostic proves.
3. Add a "no atomic replace" row to `blood guide traps` and name the `rename`-based pattern, or ship
   `Fs.write_atomic`.
4. `blood map --sig GLOB` with zero matches should say "no match for GLOB", not `skipped=0`.
5. Document that `parse_f64` returns `inf`/`0.0` on over/underflow instead of failing.

Not run: `git commit`, `git push`, and no file outside this probe note was touched.
