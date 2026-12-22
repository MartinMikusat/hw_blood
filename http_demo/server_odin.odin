package main

import "core:c"
import "core:fmt"
import "core:thread"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	kqueue                    :: proc() -> c.int ---
	kevent                    :: proc(kq: c.int, changelist: [^]Kevent, nchanges: c.int, eventlist: [^]Kevent, nevents: c.int, timeout: ^Timespec) -> c.int ---
	socket                    :: proc(domain: c.int, type: c.int, protocol: c.int) -> c.int ---
	bind                      :: proc(fd: c.int, addr: rawptr, addrlen: c.uint32_t) -> c.int ---
	listen                    :: proc(fd: c.int, backlog: c.int) -> c.int ---
	accept                    :: proc(fd: c.int, addr: rawptr, addrlen: ^c.uint32_t) -> c.int ---
	read                      :: proc(fd: c.int, buf: rawptr, count: c.size_t) -> c.ssize_t ---
	write                     :: proc(fd: c.int, buf: rawptr, count: c.size_t) -> c.ssize_t ---
	close                     :: proc(fd: c.int) -> c.int ---
	fcntl                     :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..any) -> c.int ---
	setsockopt                :: proc(fd: c.int, level: c.int, optname: c.int, optval: rawptr, optlen: c.uint32_t) -> c.int ---
	pthread_set_qos_class_self_np :: proc(qos_class: c.uint, relative_priority: c.int) -> c.int ---
}

Kevent :: struct {
	ident:  c.uintptr_t,
	filter: c.int16_t,
	flags:  c.uint16_t,
	fflags: c.uint32_t,
	data:   c.intptr_t,
	udata:  rawptr,
}

Timespec :: struct {
	tv_sec:  c.long,
	tv_nsec: c.long,
}

Sockaddr_In :: struct {
	sin_len:    c.uint8_t,
	sin_family: c.uint8_t,
	sin_port:   u16be,
	sin_addr:   u32,
	sin_zero:   [8]u8,
}

AF_INET                  :: c.int(2)
SOCK_STREAM              :: c.int(1)
IPPROTO_TCP              :: c.int(6)
SOL_SOCKET               :: c.int(0xffff)
SO_REUSEADDR             :: c.int(0x0004)
SO_RCVBUF                :: c.int(0x1002)
SO_SNDBUF                :: c.int(0x1001)
TCP_NODELAY              :: c.int(1)
F_GETFL                  :: c.int(3)
F_SETFL                  :: c.int(4)
O_NONBLOCK               :: c.int(0x0004)
EVFILT_READ              :: c.int16_t(-1)
EV_ADD                   :: c.uint16_t(0x0001)
EV_ENABLE                :: c.uint16_t(0x0004)
EV_CLEAR                 :: c.uint16_t(0x0020)
QOS_CLASS_USER_INTERACTIVE :: c.uint(0x21)

PORT :: 18081
MAX_EVENTS :: 256
WORKERS :: 2
BATCH_MAX :: 32
RESPONSE :: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\nConnection: keep-alive\r\n\r\nHello, World!"
RESP_LEN :: len(RESPONSE)
CRLFCRLF :: u32(0x0a0d0a0d) // little-endian "\r\n\r\n"

shared_listen_fd: c.int
worker_kqs: [WORKERS]c.int
batch_buf: [BATCH_MAX * RESP_LEN]u8
// Keep hot per-worker I/O buffers static to avoid large stack allocas inside worker_proc
worker_events: [WORKERS][MAX_EVENTS]Kevent
worker_rbufs:  [WORKERS][16384]u8
worker_pending: [WORKERS][64]Kevent

set_nonblock :: proc(fd: c.int) {
	flags := fcntl(fd, F_GETFL, 0)
	if flags >= 0 {
		fcntl(fd, F_SETFL, flags | O_NONBLOCK)
	}
}

make_listener :: proc(port: u16) -> c.int {
	fd := socket(AF_INET, SOCK_STREAM, 0)
	if fd < 0 {
		panic("socket failed")
	}
	one: c.int = 1
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, size_of(one))
	set_nonblock(fd)

	addr := Sockaddr_In {
		sin_len    = size_of(Sockaddr_In),
		sin_family = u8(AF_INET),
		sin_port   = u16be(port),
		sin_addr   = 0,
	}
	if bind(fd, &addr, size_of(addr)) != 0 {
		panic("bind failed")
	}
	if listen(fd, 1024) != 0 {
		panic("listen failed")
	}
	return fd
}

worker_proc :: proc(t: ^thread.Thread) {
	// Pin worker to Apple Silicon P-core class
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

	wid := int(t.user_index)
	kq := worker_kqs[wid]
	listen_fd := shared_listen_fd

	events := &worker_events[wid]
	rbuf := &worker_rbufs[wid]
	bptr := &batch_buf[0]
	next_w := 0
	pending := &worker_pending
	pending_n: [WORKERS]c.int

	for {
		n := kevent(kq, nil, 0, &events[0], MAX_EVENTS, nil)
		if n < 0 {
			continue
		}
		#no_bounds_check for i := 0; i < int(n); i += 1 {
			ev := events[i]
			ident := c.int(ev.ident)
			if ident == listen_fd {
				// Batch-accept and register all new connections with one kevent() per target worker
				pending_n[0] = 0
				pending_n[1] = 0
				for {
					cfd := accept(listen_fd, nil, nil)
					if cfd < 0 {
						break
					}
					one: c.int = 1
					setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, size_of(one))
					set_nonblock(cfd)
					idx := next_w
					next_w = 1 - next_w
					pn := pending_n[idx]
					pending[idx][pn] = Kevent {
						ident  = c.uintptr_t(cfd),
						filter = EVFILT_READ,
						flags  = EV_ADD | EV_ENABLE | EV_CLEAR,
					}
					pn += 1
					pending_n[idx] = pn
					if pn == 64 {
						kevent(worker_kqs[idx], &pending[idx][0], pn, nil, 0, nil)
						pending_n[idx] = 0
					}
				}
				if pending_n[0] > 0 {
					kevent(worker_kqs[0], &pending[0][0], pending_n[0], nil, 0, nil)
				}
				if pending_n[1] > 0 {
					kevent(worker_kqs[1], &pending[1][0], pending_n[1], nil, 0, nil)
				}
			} else {
				avail := int(ev.data)
				for {
					rn := int(read(ident, &rbuf[0], len(rbuf^)))
					if rn > 0 {
						// Fast path: single non-pipelined HTTP request ending in "\r\n\r\n"
						if rn <= 256 && rn >= 4 {
							tail := (^u32)(&rbuf[rn-4])^
							if tail == CRLFCRLF {
								write(ident, bptr, RESP_LEN)
								if rn >= avail && rn < len(rbuf^) {
									break
								}
								continue
							}
						}
						// General / pipelined path: count all "\r\n\r\n" boundaries
						reqs := 0
						j := 0
						end := rn - 3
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
							write(ident, bptr, c.size_t(chunk * RESP_LEN))
							reqs -= chunk
						}
						// Skip redundant EAGAIN read() when we drained the socket buffer
						if rn >= avail && rn < len(rbuf^) {
							break
						}
					} else if rn == 0 {
						close(ident)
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
	resp := RESPONSE
	for i in 0 ..< BATCH_MAX {
		copy(batch_buf[i*RESP_LEN:], resp)
	}
	shared_listen_fd = make_listener(PORT)
	for i in 0 ..< WORKERS {
		worker_kqs[i] = kqueue()
		if worker_kqs[i] < 0 {
			panic("kqueue failed")
		}
	}
	ev := Kevent {
		ident  = c.uintptr_t(shared_listen_fd),
		filter = EVFILT_READ,
		flags  = EV_ADD | EV_ENABLE,
	}
	if kevent(worker_kqs[0], &ev, 1, nil, 0, nil) < 0 {
		panic("kevent add listen failed")
	}

	fmt.printf("odin 2-worker kqueue server (W1: P-core QoS, no EAGAIN, tail-u32, batched accept) listening on :%d\n", PORT)
	t1 := thread.create(worker_proc)
	t1.user_index = 1
	thread.start(t1)
	t0 := thread.Thread{user_index = 0}
	worker_proc(&t0)
}
