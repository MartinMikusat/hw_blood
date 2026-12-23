package main

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:simd"
import "core:thread"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	epoll_create1 :: proc(flags: c.int) -> c.int ---
	epoll_ctl     :: proc(epfd: c.int, op: c.int, fd: c.int, event: ^Epoll_Event) -> c.int ---
	epoll_wait    :: proc(epfd: c.int, events: [^]Epoll_Event, maxevents: c.int, timeout: c.int) -> c.int ---
	socket        :: proc(domain: c.int, type: c.int, protocol: c.int) -> c.int ---
	bind          :: proc(fd: c.int, addr: rawptr, addrlen: c.uint32_t) -> c.int ---
	listen        :: proc(fd: c.int, backlog: c.int) -> c.int ---
	accept4       :: proc(fd: c.int, addr: rawptr, addrlen: ^c.uint32_t, flags: c.int) -> c.int ---
	recv          :: proc(fd: c.int, buf: rawptr, count: c.size_t, flags: c.int) -> c.ssize_t ---
	send          :: proc(fd: c.int, buf: rawptr, count: c.size_t, flags: c.int) -> c.ssize_t ---
	close         :: proc(fd: c.int) -> c.int ---
	setsockopt    :: proc(fd: c.int, level: c.int, optname: c.int, optval: rawptr, optlen: c.uint32_t) -> c.int ---
	signal        :: proc(signum: c.int, handler: rawptr) -> rawptr ---
	pthread_self  :: proc() -> u64 ---
	pthread_setaffinity_np :: proc(thread: u64, cpusetsize: c.size_t, cpuset: rawptr) -> c.int ---
}

Epoll_Event :: struct #packed {
	events: u32,
	data:   u64,
}

Sockaddr_In :: struct {
	sin_family: u16,
	sin_port:   u16be,
	sin_addr:   u32,
	sin_zero:   [8]u8,
}

AF_INET       :: c.int(2)
SOCK_STREAM   :: c.int(1)
SOCK_NONBLOCK :: c.int(0x800)
SOCK_CLOEXEC  :: c.int(0x80000)
IPPROTO_TCP   :: c.int(6)
SOL_SOCKET    :: c.int(1)
SO_REUSEADDR  :: c.int(2)
SO_REUSEPORT  :: c.int(15)
SO_BUSY_POLL  :: c.int(46)
TCP_NODELAY   :: c.int(1)
MSG_NOSIGNAL  :: c.int(0x4000)
EPOLL_CLOEXEC :: c.int(0x80000)
EPOLL_CTL_ADD :: c.int(1)
EPOLLIN       :: u32(0x001)
EPOLLET       :: u32(0x80000000)
EPOLLERR      :: u32(0x008)
EPOLLHUP      :: u32(0x010)
EPOLLRDHUP    :: u32(0x2000)
SIGPIPE       :: c.int(13)

PORT       :: 18081
MAX_EVENTS :: 256
WORKERS    :: 2
BATCH_MAX  :: 32
RESPONSE   :: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\nConnection: keep-alive\r\n\r\nHello, World!"
RESP_LEN   :: len(RESPONSE)
CRLFCRLF   :: u32(0x0a0d0a0d) // little-endian "\r\n\r\n"

batch_buf: [BATCH_MAX * RESP_LEN]u8
// Keep hot per-worker I/O buffers static and separated to avoid false sharing
worker_events: [WORKERS][MAX_EVENTS]Epoll_Event
worker_rbufs:  [WORKERS][16384]u8

make_listener :: proc(port: u16) -> c.int {
	fd := socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0)
	if fd < 0 {
		panic("socket failed")
	}
	one: c.int = 1
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, size_of(one))
	setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, size_of(one))

	addr := Sockaddr_In {
		sin_family = u16(AF_INET),
		sin_port   = u16be(port),
		sin_addr   = 0,
	}
	if bind(fd, &addr, size_of(addr)) != 0 {
		panic("bind failed")
	}
	if listen(fd, 4096) != 0 {
		panic("listen failed")
	}
	return fd
}

worker_proc :: proc(t: ^thread.Thread) {
	wid := int(t.user_index)
	cpuset: [16]u64
	cpuset[0] = u64(1) << u64(wid)
	pthread_setaffinity_np(pthread_self(), size_of(cpuset), &cpuset[0])
	listen_fd := make_listener(PORT)
	epfd := epoll_create1(EPOLL_CLOEXEC)
	if epfd < 0 {
		panic("epoll_create1 failed")
	}

	lev := Epoll_Event {
		events = EPOLLIN | EPOLLET,
		data   = u64(listen_fd),
	}
	if epoll_ctl(epfd, EPOLL_CTL_ADD, listen_fd, &lev) < 0 {
		panic("epoll_ctl add listen failed")
	}

	events := &worker_events[wid]
	rbuf := &worker_rbufs[wid]
	bptr := &batch_buf[0]
	one: c.int = 1

	for {
		n := epoll_wait(epfd, &events[0], MAX_EVENTS, -1)
		if n < 0 {
			continue
		}
		#no_bounds_check for i := 0; i < int(n); i += 1 {
			ev := events[i]
			fd := c.int(ev.data)
			if fd == listen_fd {
				for {
					cfd := accept4(listen_fd, nil, nil, SOCK_NONBLOCK | SOCK_CLOEXEC)
					if cfd < 0 {
						break
					}
					setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, size_of(one))
					bp: c.int = 50
					setsockopt(cfd, SOL_SOCKET, SO_BUSY_POLL, &bp, size_of(bp))
					cev := Epoll_Event {
						events = EPOLLIN | EPOLLET | EPOLLRDHUP,
						data   = u64(cfd),
					}
					epoll_ctl(epfd, EPOLL_CTL_ADD, cfd, &cev)
				}
			} else {
				if (ev.events & (EPOLLERR | EPOLLHUP)) != 0 {
					close(fd)
					continue
				}
				for {
					rn := int(recv(fd, &rbuf[0], len(rbuf^), 0))
					if rn > 0 {
						// Fast path: single non-pipelined HTTP request ending in "\r\n\r\n"
						if rn <= 256 && rn >= 4 {
							tail := (^u32)(&rbuf[rn-4])^
							if tail == CRLFCRLF {
								send(fd, bptr, RESP_LEN, MSG_NOSIGNAL)
								break
							}
						}
						// General / pipelined path: SIMD 32-byte scan for '\r' candidates, verify "\r\n\r\n"
						reqs := 0
						j := 0
						end := rn - 3
						cr_vec := (#simd[32]u8)(13)
						for j + 32 <= end {
							v := intrinsics.unaligned_load((^#simd[32]u8)(&rbuf[j]))
							mask := transmute(u32)simd.extract_msbs(simd.lanes_eq(v, cr_vec))
							for mask != 0 {
								bit := int(intrinsics.count_trailing_zeros(mask))
								if intrinsics.unaligned_load((^u32)(&rbuf[j + bit])) == CRLFCRLF {
									reqs += 1
									// Skip overlapping \r at bit+2 so "\r\n\r\n" counts once
									clear_bits := u32(7) << u32(bit)
									mask &= ~clear_bits
								} else {
									mask &= mask - 1
								}
							}
							j += 32
						}
						for j < end {
							if (^u32)(&rbuf[j])^ == CRLFCRLF {
								reqs += 1
								j += 4
							} else {
								j += 1
							}
						}
						if reqs == 0 {
							reqs = 1
						}
						for reqs > 0 {
							chunk := reqs
							if chunk > BATCH_MAX {
								chunk = BATCH_MAX
							}
							send(fd, bptr, c.size_t(chunk * RESP_LEN), MSG_NOSIGNAL)
							reqs -= chunk
						}
						// Skip redundant EAGAIN recv() when buffer wasn't filled
						if rn < len(rbuf^) {
							break
						}
					} else if rn == 0 {
						close(fd)
						break
					} else {
						break
					}
				}
			}
		}
	}
}

main :: proc() {
	signal(SIGPIPE, rawptr(uintptr(1)))
	resp := RESPONSE
	for i in 0 ..< BATCH_MAX {
		copy(batch_buf[i*RESP_LEN:], resp)
	}

	fmt.printf("odin 2-worker epoll server (SO_REUSEPORT, EPOLLET, no EAGAIN, tail-u32) listening on :%d\n", PORT)
	t1 := thread.create(worker_proc)
	t1.user_index = 1
	thread.start(t1)
	t0 := thread.Thread{user_index = 0}
	worker_proc(&t0)
}
