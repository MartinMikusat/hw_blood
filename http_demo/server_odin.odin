package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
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
	__error                   :: proc() -> ^c.int ---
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
EINTR                    :: c.int(4)
EAGAIN                   :: c.int(35)
MAX_FDS                  :: 65536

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
// Per-connection "\r\n\r\n" partial-match state (0..3) so fragmented headers never reply early
conn_crlf_state: [MAX_FDS]u8

write_all_fd :: proc(fd: c.int, ptr: [^]u8, total: int) -> bool {
	off := 0
	for off < total {
		wn := int(write(fd, &ptr[off], c.size_t(total - off)))
		if wn > 0 {
			off += wn
			continue
		}
		if wn < 0 {
			err := __error()^
			if err == EINTR {
				continue
			}
			if err == EAGAIN {
				continue
			}
		}
		return false
	}
	return true
}

count_requests :: proc(data: [^]u8, n: int, state: ^u8) -> int #no_bounds_check {
	reqs := 0
	st := state^
	j := 0
	for j < n {
		if st == 0 {
			// Fast u32 scan while looking for "\r\n\r\n"
			end := n - 3
			for j < end {
				if (^u32)(&data[j])^ == CRLFCRLF {
					reqs += 1
					j += 4
					continue
				}
				j += 1
			}
			for j < n {
				b := data[j]
				if b == '\r' {
					st = 1
				} else {
					st = 0
				}
				j += 1
				if st != 0 {
					break
				}
			}
		} else {
			b := data[j]
			j += 1
			switch st {
			case 1:
				if b == '\n' { st = 2 } else if b == '\r' { st = 1 } else { st = 0 }
			case 2:
				if b == '\r' { st = 3 } else { st = 0 }
			case 3:
				if b == '\n' { reqs += 1; st = 0 } else if b == '\r' { st = 1 } else { st = 0 }
			}
		}
	}
	state^ = st
	return reqs
}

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
					if int(cfd) >= 0 && int(cfd) < MAX_FDS {
						conn_crlf_state[cfd] = 0
					}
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
				dummy_st: u8 = 0
				st_ptr := &dummy_st
				if int(ident) >= 0 && int(ident) < MAX_FDS {
					st_ptr = &conn_crlf_state[ident]
				}
				for {
					rn := int(read(ident, &rbuf[0], len(rbuf^)))
					if rn > 0 {
						reqs := count_requests(&rbuf[0], rn, st_ptr)
						write_ok := true
						for reqs > 0 {
							chunk := reqs
							if chunk > BATCH_MAX {
								chunk = BATCH_MAX
							}
							if !write_all_fd(ident, bptr, chunk * RESP_LEN) {
								write_ok = false
								break
							}
							reqs -= chunk
						}
						if !write_ok {
							st_ptr^ = 0
							close(ident)
							break
						}
						// Skip redundant EAGAIN read() when we drained the socket buffer
						if rn >= avail && rn < len(rbuf^) {
							break
						}
					} else if rn == 0 {
						st_ptr^ = 0
						close(ident)
						break
					} else {
						err := __error()^
						if err == EINTR {
							continue
						}
						if err != EAGAIN {
							st_ptr^ = 0
							close(ident)
						}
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
	port := u16(PORT)
	if len(os.args) > 1 {
		if p, ok := strconv.parse_int(os.args[1]); ok && p > 0 && p <= 65535 {
			port = u16(p)
		}
	}
	shared_listen_fd = make_listener(port)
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

	fmt.printf("odin 2-worker kqueue server (W1: P-core QoS, no EAGAIN, pipelined+partial framing, batched accept) listening on :%d\n", port)
	t1 := thread.create(worker_proc)
	t1.user_index = 1
	thread.start(t1)
	t0 := thread.Thread{user_index = 0}
	worker_proc(&t0)
}
