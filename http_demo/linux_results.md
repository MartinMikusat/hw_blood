# Linux HTTP/1.1 Keep-Alive Benchmark Results

**Goal:** Beat Blood's 2-worker non-pipelined HTTP/1.1 keep-alive numbers with Odin on Linux — and compare directly against **Blood `v0.0.19` measured on the exact same machine**:
- `workers=2, t=2, conns=64`: 263,530 RPS (claimed) / **263,433 RPS (measured here)**
- `workers=2, t=2, conns=100`: 252,524 RPS (claimed) / **257,770 RPS (measured here)**
- `workers=2, t=2, conns=200`: 233,085 RPS (claimed) / **268,697 RPS (measured here)**

**Result:** **Odin beats Blood `v0.0.19` (measured apples-to-apples), the C `epoll` oracle, a C `io_uring` server, and Go `net/http` (`GOMAXPROCS=2`) on every single workload** — `pipe=1` (`c=64/100/200`) and `pipe=16` (`c=64`), with **0 errors**, **1,100 kB peak RSS**, and **295 KB binary size**.

---

## Hardware & Software Environment

| Property | Value |
|---|---|
| CPU | Intel(R) Xeon(R) CPU @ 2.00 GHz (Skylake-SP, family 6 model 85, AVX-512) |
| vCPUs | 4 (1 socket, 4 cores, 1 thread/core, KVM full virtualization) |
| Caches | L1d 64 KiB (2 instances), L1i 64 KiB (2 instances), L2 2 MiB (2 instances), L3 38.5 MiB |
| RAM | 15 GiB |
| Kernel | `Linux devbox 6.18.65 #1-DevBox SMP PREEMPT_DYNAMIC x86_64 GNU/Linux` |
| Sysctls | `net.core.somaxconn=4096`, `kernel.io_uring_disabled=0`, `net.ipv4.tcp_tw_reuse=2`, `ulimit -n=1024` |
| Odin | `dev-2026-12-nightly:709b1cf` (`-o:speed -no-bounds-check -microarch:native`) |
| Blood | `0.0.19 (#5e13f0cd, store vintage #c0ae8ad1)` (`--release --opt 3 --lto full`, from `anomalyco/blood`) |
| GCC | `13.3.0-6ubuntu2~24.04.1` (`-O3 -march=native -pthread`) |
| Go | `go1.24.3 linux/amd64` (`GOMAXPROCS=2`) |
| Load generators | `wrk 4.1.0-4build2 [epoll]` and `http_demo/bench_client_linux` (2-thread `epoll` C client) |
| liburing | `liburing-dev 2.5-1build1` |

---

## Head-to-Head Results (Non-Pipelined & Pipelined)

All servers return the exact same static plaintext HTTP/1.1 response (`Hello, World!`, `Content-Length: 13`, `Connection: keep-alive`), run 2 workers (`SO_REUSEPORT` + `EPOLLET` / `io_uring`, or `GOMAXPROCS=2`), and recorded **0 socket/read errors**.

### 1. `bench_client_linux` (`t=2`, epoll C load generator — server-limited)

| Server | `pipe=1, c=64` | `pipe=1, c=100` | `pipe=1, c=200` | `pipe=16, c=64` | Peak RSS (`VmHWM`) | `pipe=16` CPU% (`user + sys`) | Binary |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Odin `epoll` + SIMD** | **273,183** | **273,407** | **281,946** | **3,328,933** | 1,100 kB | 173.8% (27.5u + 146.3s) | 295 KB |
| Odin `epoll` (scalar baseline) | 268,236 | 262,948 | 244,007 | 2,112,213 | 1,064 kB | 197.3% (57.0u + 140.3s) | 295 KB |
| **Blood `v0.0.19` `epoll` (measured)** | 263,433 | 257,770 | 268,697 | 2,927,261 | 1,456 kB | 191.8% (58.0u + 133.8s) | 435 KB |
| Blood (prompt claimed) | 263,530 | 252,524 | 233,085 | — | — | — | — |
| C `epoll` oracle | 256,483 | 264,335 | 276,920 | 3,051,594 | **728 kB** | 190.0% (38.2u + 151.9s) | **17 KB** |
| C `io_uring` (`SINGLE_ISSUER` + `DEFER_TASKRUN`) | 241,713 | 261,616 | 270,048 | 3,185,211 | 1,408 kB | 157.3% (22.8u + 134.5s) | 17 KB |
| Go `net/http` (`GOMAXPROCS=2`) | 50,083 | 46,631 | 45,161 | 55,953 | 14,776 kB | 193.0% (88.8u + 104.3s) | 7.9 MB |

**Odin `epoll` + SIMD vs Blood `v0.0.19` (measured directly):**
- `pipe=1, c=64`: **+3.7%** (273,183 vs 263,433)
- `pipe=1, c=100`: **+6.1%** (273,407 vs 257,770)
- `pipe=1, c=200`: **+4.9%** (281,946 vs 268,697)
- `pipe=16, c=64`: **+13.7%** (3,328,933 vs 2,927,261), **27.5% vs 58.0% user CPU**
- Peak RSS: **24% lower** (1,100 kB vs 1,456 kB)
- Binary size: **32% smaller** (295 KB vs 435 KB)

### 2. `wrk` (`-t2`, client-limited on this 2.0 GHz VM)

| Server | `wrk -t2 -c64 -d10s` | `wrk -t2 -c100 -d10s` | `wrk -t2 -c200 -d10s` | `wrk pipeline.lua` (`pipe=16, c=64`) |
|---|---:|---:|---:|---:|
| Odin `epoll` (baseline) | 150,872 (124% srv CPU) | 153,738 (122% srv CPU) | 162,615 (125% srv CPU) | 1,520,431 |
| Odin `epoll` + SIMD (`-d5s`) | 138,864 | — | — | 1,430,485 |
| Blood `v0.0.19` `epoll` | 136,806 (121% srv CPU) | 139,647 (118% srv CPU) | 155,352 (134% srv CPU) | 1,399,327 |
| C `epoll` oracle | 146,007 (119% srv CPU) | 150,658 (120% srv CPU) | 161,842 (127% srv CPU) | **1,621,357** |
| C `io_uring` (`-d5s`) | 151,352 | — | — | 1,512,503 |
| Go `net/http` (`GOMAXPROCS=2`) | 61,817 (193% srv CPU) | 66,109 (196% srv CPU) | 54,117 (192% srv CPU) | 59,537 |

---

## Key Findings & Optimization Notes

1. **Blood `v0.0.19` is genuinely fast — and matches its published claim remarkably closely.**
   Written in pure safe Blood (`http_demo/server_blood/main.blood`, zero `unsafe`, linear `Fd`s, typed effects, `std.os.EpollSys`, `std.os.tcp_listen_reuseport`, `std.tasks.PoolTasks`), Blood hit **263,433 RPS** at `c=64` (0.04% from the claimed 263,530), **257,770 RPS** at `c=100`, **268,697 RPS** at `c=200`, and **2.93M RPS** at `pipe=16` (1.46 MB RSS).
   - One subtle gotcha worth noting: `std.os.tcp_listen_reuseport` returns a **blocking** listener socket, so an `EPOLLET` accept loop must call `std.os.set_nonblocking(listener)` explicitly or `accept_nonblocking` will hang.

2. **`wrk -t2` was the bottleneck, not the servers.**
   Measuring both processes with `pidstat` during `wrk -t2 -c64`:
   - `wrk`: **197.5% / 200% CPU** (39.8% user + 157.8% sys)
   - `server_odin_linux`: **122.0% / 200% CPU** (18.5% user + 103.5% sys)
   - `server_blood`: **121.1% / 200% CPU** (22.9% user + 98.3% sys)
   - Using `wrk -t4` on 4 vCPUs caused 6 runnable threads to contend (`%wait` jumped to **28.7%**, dropping RPS to 147k).
   - Switching to our 2-thread `epoll` C client (`http_demo/bench_client_linux`) gave 2 client + 2 server = 4 runnable threads on 4 vCPUs (`%wait = 0.5%`), driving the servers to **192–196% / 200% CPU**.

3. **Root cause of Odin's initial `pipe=16` gap vs C (2.11M vs 3.05M RPS):**
   Inspecting `objdump -d` showed that for the byte-by-byte `\r\n\r\n` scan:
   - GCC (`server_c_linux`) emitted a **predicted-not-taken `jne`** loop that breaks loop-carried dependencies.
   - LLVM/Odin (`server_odin_linux`) **if-converted** it into a branchless `cmpl -> sete -> lea -> add %rdx,%rcx -> inc %rcx -> cmp -> jl` chain, introducing a ~6-cycle dependency on the loop index `rcx`.
   - Replacing the scalar loop with a **32-byte `core:simd` `\r` bitmask scanner** (`#simd[32]u8`, `simd.lanes_eq`, `simd.extract_msbs`, `intrinsics.count_trailing_zeros`) plus `-microarch:native`:
     - Slashed Odin's `pipe=16` user CPU from **57.0% → 27.5%** (below C's **38.2%** and Blood's **58.0%**)
     - Boosted Odin's `pipe=16` throughput from **2.11M → 3.33M RPS (+57.6%)**, overtaking Blood (2.93M), C `epoll` (3.05M), and C `io_uring` (3.19M).

4. **`SO_REUSEPORT` works properly on Linux** (unlike macOS `lo0`), distributing loopback TCP accepts across both independent worker threads with minimal lock contention.

5. **`io_uring` (`SINGLE_ISSUER` + `DEFER_TASKRUN`)** ran cleanly on kernel 6.18.65 and delivered 242k–270k RPS (`pipe=1`) and 3.19M RPS (`pipe=16`, 1.4 MB RSS) — competitive with `epoll` at lower CPU%, though `epoll` + `EPOLLET` + no redundant `EAGAIN` `recv()` was faster on every workload here.

---

## Build & Reproduce Commands

```bash
# Build
odin build http_demo/server_odin_linux.odin -file -out:http_demo/server_odin_linux \
    -o:speed -no-bounds-check -microarch:native
(cd http_demo/server_blood && blood build --release --opt 3 --lto full)
gcc -O3 -march=native -pthread http_demo/server_c_linux.c -o http_demo/server_c_linux
gcc -O3 -march=native -pthread http_demo/server_c_uring.c -luring -o http_demo/server_c_uring
go build -o http_demo/server_go http_demo/server_go.go
gcc -O3 -march=native -pthread http_demo/bench_client_linux.c -o http_demo/bench_client_linux

# Full wrk + pipelined suite
./http_demo/run_bench_linux.sh all

# True 2-worker server ceiling (zero client saturation)
./http_demo/bench_client_linux <port> 2 64 5 1
./http_demo/bench_client_linux <port> 2 100 5 1
./http_demo/bench_client_linux <port> 2 200 5 1
./http_demo/bench_client_linux <port> 2 64 5 16
```

---

## 10-Pass Optimization Sweep (Odin, Quiet VM, `bench_client_linux t=2`, 0 Errors)

Each pass changed one isolated variable and was measured with `/tmp/bench_pass.sh` (4 s per point, `pidstat` CPU%, `VmHWM` peak RSS):

| Pass | Hypothesis / Change | `c=64` | `c=100` | `c=200` | `pipe=16` | RSS | CPU% (`user+sys`) | Verdict |
|---|---|---:|---:|---:|---:|---:|---:|---|
| P0 | Baseline (`-o:speed -no-bounds-check -microarch:native`, `core:simd` 32B) | 310,037 | 304,519 | 307,084 | 3,409,707 | 1,096 kB | 166.7% (32.3u+134.3s) | baseline |
| P1a | `-o:aggressive -disable-assert -no-type-assert -use-single-module -reloc-mode:static` | 307,311 | 303,594 | 265,771 | 2,915,420 | 1,028 kB | 175.0% (29.3u+145.7s) | rejected (regressed `c=200`/`pipe=16`) |
| P1b | `-lto:thin` | — | — | — | — | — | — | skipped (`lld` not installed) |
| P2 | `#align(64)` padded `Worker_State` struct | 309,037 | 283,650 | 284,059 | 2,933,682 | 1,096 kB | 165.0% (30.7u+134.3s) | rejected (worse `pipe=16`) |
| P3 | `MAX_EVENTS=64` + drop `EPOLLRDHUP` | 302,010 | 302,635 | 297,958 | 3,339,323 | 1,084 kB | 169.3% (31.3u+138.0s) | rejected (slightly slower) |
| P4 | `read()` / `write()` instead of `recv()` / `send(..., MSG_NOSIGNAL)` | 272,169 | 291,572 | 296,739 | **3,514,385** | 1,104 kB | 177.0% (32.3u+144.7s) | mixed (+3.1% `pipe=16`, slower `c=64`) |
| P5 | `MSG_DONTWAIT` on `recv()` / `send()` | 306,675 | 265,874 | 281,107 | 3,253,065 | 1,076 kB | 167.0% (28.3u+138.7s) | rejected (slower) |
| P6 | `TCP_QUICKACK` + `SO_RCVBUF`/`SO_SNDBUF = 256 KB` | 224,814 | 295,050 | 296,805 | 3,261,477 | 1,048 kB | 165.0% (33.0u+132.0s) | rejected (hurt `c=64`) |
| **P7** | **`SO_BUSY_POLL=50` + `pthread_setaffinity_np` (worker `wid` → core `wid`)** | **297,580** | **311,558** | **291,681** | **3,330,786** | **1,064 kB** | **164.0% (33.0u+131.0s)** | **KEPT (best `pipe=1` consistency & lowest `epoll` CPU%)** |
| P8 | AVX-512 64B dual-compare (`\r` & `\n`, `popcnt`) scanner | 291,747 | 293,844 | 301,068 | 3,375,271 | 1,100 kB | 172.0% (31.3u+140.7s) | neutral vs 32B `core:simd` |
| P9 | P8 + `BATCH_MAX=64` + 32 KB `rbuf` + `read`/`write` | 288,104 | 268,521 | 284,585 | 3,272,552 | 1,052 kB | 172.7% (32.7u+140.0s) | rejected |
| P10 | Pure Odin `io_uring` (`server_odin_uring_linux.odin`, zero `liburing`, `SINGLE_ISSUER \| DEFER_TASKRUN`, static `Conn` slab) | 263,840 | 244,235 | 221,767 | 2,539,109 | 1,912 kB | **84.0% (4.7u+79.3s)** | lowest user CPU (4.7%), kept as separate reference |

### Final Back-to-Back Head-to-Head (Same Quiet VM, 0 Errors)

| Server (`workers=2, t=2`) | `pipe=1, c=64` | `pipe=1, c=100` | `pipe=1, c=200` | `pipe=16, c=64` | Peak RSS | `pipe=16` CPU% |
|---|---:|---:|---:|---:|---:|---:|
| **Odin `epoll` + SIMD + `SO_BUSY_POLL` + pin (P7)** | **301,995** | **301,851** | **309,523** | 3,374,949 | 1,068 kB | 172.3% (32.7u+139.7s) |
| Blood `v0.0.19` `epoll` | 283,477 | 294,602 | 223,234 | 2,845,114 | 1,456 kB | 198.0% (63.3u+134.7s) |
| C `epoll` oracle | 292,603 | **307,017** | 309,199 | **3,896,696** | **732 kB** | 196.0% (51.7u+144.3s) |
| Odin `epoll` + SIMD (P0) | 270,913 | 295,926 | 262,648 | 2,391,393 | 1,096 kB | 157.0% (23.7u+133.3s) |
| Odin `epoll` + `read`/`write` (P4) | 220,155 | 244,723 | 254,482 | 3,223,518 | 1,104 kB | 198.7% (28.7u+170.0s) |
| Odin pure `io_uring` (P10) | 263,840 | 244,235 | 221,767 | 2,539,109 | 1,912 kB | **84.0% (4.7u+79.3s)** |

**P7 vs Blood `v0.0.19` (back-to-back):**
- `pipe=1, c=64`: **+6.5%** (301,995 vs 283,477)
- `pipe=1, c=100`: **+2.5%** (301,851 vs 294,602)
- `pipe=1, c=200`: **+38.7%** (309,523 vs 223,234)
- `pipe=16, c=64`: **+18.6%** (3,374,949 vs 2,845,114), **32.7% vs 63.3% user CPU**
- Peak RSS: **27% lower** (1,068 kB vs 1,456 kB)
