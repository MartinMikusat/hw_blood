package main

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:simd"
import "core:thread"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	syscall    :: proc(number: c.long, #c_vararg args: ..any) -> c.long ---
	mmap       :: proc(addr: rawptr, length: c.size_t, prot: c.int, flags: c.int, fd: c.int, offset: c.long) -> rawptr ---
	socket     :: proc(domain: c.int, type: c.int, protocol: c.int) -> c.int ---
	bind       :: proc(fd: c.int, addr: rawptr, addrlen: c.uint32_t) -> c.int ---
	listen     :: proc(fd: c.int, backlog: c.int) -> c.int ---
	close      :: proc(fd: c.int) -> c.int ---
	setsockopt :: proc(fd: c.int, level: c.int, optname: c.int, optval: rawptr, optlen: c.uint32_t) -> c.int ---
	signal     :: proc(signum: c.int, handler: rawptr) -> rawptr ---
}

Sockaddr_In :: struct {
	sin_family: u16,
	sin_port:   u16be,
	sin_addr:   u32,
	sin_zero:   [8]u8,
}

Io_Sqring_Offsets :: struct {
	head:         u32,
	tail:         u32,
	ring_mask:    u32,
	ring_entries: u32,
	flags:        u32,
	dropped:      u32,
	array:        u32,
	resv1:        u32,
	user_addr:    u64,
}

Io_Cqring_Offsets :: struct {
	head:         u32,
	tail:         u32,
	ring_mask:    u32,
	ring_entries: u32,
	overflow:     u32,
	cqes:         u32,
	flags:        u32,
	resv1:        u32,
	user_addr:    u64,
}

Io_Uring_Params :: struct {
	sq_entries:     u32,
	cq_entries:     u32,
	flags:          u32,
	sq_thread_cpu:  u32,
	sq_thread_idle: u32,
	features:       u32,
	wq_fd:          u32,
	resv:           [3]u32,
	sq_off:         Io_Sqring_Offsets,
	cq_off:         Io_Cqring_Offsets,
}

Io_Uring_Sqe :: struct {
	opcode:    u8,
	flags:     u8,
	ioprio:    u16,
	fd:        i32,
	off:       u64,
	addr:      u64,
	len:       u32,
	rw_flags:  u32,
	user_data: u64,
	_tail:     [24]u8,
}

Io_Uring_Cqe :: struct {
	user_data: u64,
	res:       i32,
	flags:     u32,
}

SYS_io_uring_setup :: c.long(425)
SYS_io_uring_enter :: c.long(426)

IORING_OFF_SQ_RING         :: c.long(0x0)
IORING_OFF_CQ_RING         :: c.long(0x8000000)
IORING_OFF_SQES            :: c.long(0x10000000)
IORING_OP_ACCEPT           :: u8(13)
IORING_OP_SEND             :: u8(26)
IORING_OP_RECV             :: u8(27)
IORING_ENTER_GETEVENTS     :: u32(0x1)
IORING_SETUP_SINGLE_ISSUER :: u32(0x1000)
IORING_SETUP_DEFER_TASKRUN :: u32(0x2000)

PROT_READ  :: c.int(1)
PROT_WRITE :: c.int(2)
MAP_SHARED :: c.int(1)
MAP_POPULATE :: c.int(0x08000)

AF_INET      :: c.int(2)
SOCK_STREAM  :: c.int(1)
SOCK_CLOEXEC :: c.int(0x80000)
IPPROTO_TCP  :: c.int(6)
SOL_SOCKET   :: c.int(1)
SO_REUSEADDR :: c.int(2)
SO_REUSEPORT :: c.int(15)
TCP_NODELAY  :: c.int(1)
MSG_NOSIGNAL :: u32(0x4000)
SIGPIPE      :: c.int(13)

PORT         :: 18086
WORKERS      :: 2
RING_ENTRIES :: 1024
BATCH_MAX    :: 32
MAX_CONNS    :: 1024
BUF_SIZE     :: 4096

RESPONSE :: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\nConnection: keep-alive\r\n\r\nHello, World!"
RESP_LEN :: len(RESPONSE)
CRLFCRLF :: u32(0x0a0d0a0d)

OP_ACCEPT :: u64(1)
OP_RECV   :: u8(2)
OP_SEND   :: u8(3)

Conn :: struct {
	fd:  c.int,
	op:  u8,
	buf: [BUF_SIZE]u8,
}

batch_buf: [BATCH_MAX * RESP_LEN]u8
worker_conns: [WORKERS][MAX_CONNS]Conn

make_listener :: proc(port: u16) -> c.int {
	fd := socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0)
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
	listen_fd := make_listener(PORT)

	params: Io_Uring_Params
	params.flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN
	ring_fd := c.int(syscall(SYS_io_uring_setup, c.int(RING_ENTRIES), &params))
	if ring_fd < 0 {
		params = Io_Uring_Params{}
		ring_fd = c.int(syscall(SYS_io_uring_setup, c.int(RING_ENTRIES), &params))
		if ring_fd < 0 {
			panic("io_uring_setup failed")
		}
	}

	sq_ring_sz := c.size_t(params.sq_off.array + params.sq_entries * size_of(u32))
	cq_ring_sz := c.size_t(params.cq_off.cqes + params.cq_entries * size_of(Io_Uring_Cqe))
	sq_ptr := mmap(nil, sq_ring_sz, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, ring_fd, IORING_OFF_SQ_RING)
	cq_ptr := mmap(nil, cq_ring_sz, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, ring_fd, IORING_OFF_CQ_RING)
	sqes_ptr := mmap(nil, c.size_t(params.sq_entries * size_of(Io_Uring_Sqe)), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, ring_fd, IORING_OFF_SQES)

	sq_tail  := (^u32)(uintptr(sq_ptr) + uintptr(params.sq_off.tail))
	sq_mask  := (^u32)(uintptr(sq_ptr) + uintptr(params.sq_off.ring_mask))^
	sq_array := ([^]u32)(uintptr(sq_ptr) + uintptr(params.sq_off.array))
	sqes     := ([^]Io_Uring_Sqe)(sqes_ptr)

	cq_head := (^u32)(uintptr(cq_ptr) + uintptr(params.cq_off.head))
	cq_tail := (^u32)(uintptr(cq_ptr) + uintptr(params.cq_off.tail))
	cq_mask := (^u32)(uintptr(cq_ptr) + uintptr(params.cq_off.ring_mask))^
	cqes    := ([^]Io_Uring_Cqe)(uintptr(cq_ptr) + uintptr(params.cq_off.cqes))

	conns := &worker_conns[wid]
	bptr := &batch_buf[0]
	one: c.int = 1

	pending_sq: u32 = 0
	local_sq_tail := sq_tail^

	push_sqe :: #force_inline proc(sqes: [^]Io_Uring_Sqe, sq_array: [^]u32, sq_mask: u32, tail: ^u32, pending: ^u32) -> ^Io_Uring_Sqe {
		idx := tail^ & sq_mask
		sq_array[idx] = idx
		tail^ += 1
		pending^ += 1
		s := &sqes[idx]
		s^ = Io_Uring_Sqe{}
		return s
	}

	// Prime accept
	{
		s := push_sqe(sqes, sq_array, sq_mask, &local_sq_tail, &pending_sq)
		s.opcode = IORING_OP_ACCEPT
		s.fd = listen_fd
		s.rw_flags = u32(SOCK_CLOEXEC)
		s.user_data = OP_ACCEPT
	}

	#no_bounds_check for {
		intrinsics.atomic_store_explicit(sq_tail, local_sq_tail, .Release)
		syscall(SYS_io_uring_enter, ring_fd, pending_sq, u32(1), IORING_ENTER_GETEVENTS, nil, c.size_t(0))
		pending_sq = 0

		head := cq_head^
		tail := intrinsics.atomic_load_explicit(cq_tail, .Acquire)
		for head != tail {
			cqe := cqes[head & cq_mask]
			head += 1
			ud := cqe.user_data
			res := cqe.res

			if ud == OP_ACCEPT {
				s := push_sqe(sqes, sq_array, sq_mask, &local_sq_tail, &pending_sq)
				s.opcode = IORING_OP_ACCEPT
				s.fd = listen_fd
				s.rw_flags = u32(SOCK_CLOEXEC)
				s.user_data = OP_ACCEPT

				if res >= 0 && int(res) < MAX_CONNS {
					cfd := c.int(res)
					setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, size_of(one))
					slot := &conns[int(cfd)]
					slot.fd = cfd
					slot.op = OP_RECV
					sr := push_sqe(sqes, sq_array, sq_mask, &local_sq_tail, &pending_sq)
					sr.opcode = IORING_OP_RECV
					sr.fd = cfd
					sr.addr = u64(uintptr(&slot.buf[0]))
					sr.len = BUF_SIZE
					sr.user_data = u64(uintptr(slot))
				} else if res >= 0 {
					close(c.int(res))
				}
			} else {
				slot := (^Conn)(uintptr(ud))
				if res <= 0 {
					close(slot.fd)
				} else if slot.op == OP_RECV {
					slen := c.size_t(RESP_LEN)
					if res > 256 {
						rn := int(res)
						reqs := 0
						j := 0
						end := rn - 3
						cr_vec := (#simd[64]u8)(13)
						lf_vec := (#simd[64]u8)(10)
						for j + 64 <= end {
							v0 := intrinsics.unaligned_load((^#simd[64]u8)(&slot.buf[j]))
							v1 := intrinsics.unaligned_load((^#simd[64]u8)(&slot.buf[j + 1]))
							m_cr := transmute(u64)simd.extract_msbs(simd.lanes_eq(v0, cr_vec))
							m_lf := transmute(u64)simd.extract_msbs(simd.lanes_eq(v1, lf_vec))
							mask := m_cr & m_lf
							mask = mask & (mask >> 2)
							reqs += int(intrinsics.count_ones(mask))
							j += 64
						}
						for j < end {
							if intrinsics.unaligned_load((^u32)(&slot.buf[j])) == CRLFCRLF {
								reqs += 1
								j += 4
							} else {
								j += 1
							}
						}
						if reqs == 0 {
							reqs = 1
						}
						if reqs > BATCH_MAX {
							reqs = BATCH_MAX
						}
						slen = c.size_t(reqs * RESP_LEN)
					}
					slot.op = OP_SEND
					ss := push_sqe(sqes, sq_array, sq_mask, &local_sq_tail, &pending_sq)
					ss.opcode = IORING_OP_SEND
					ss.fd = slot.fd
					ss.addr = u64(uintptr(bptr))
					ss.len = u32(slen)
					ss.rw_flags = MSG_NOSIGNAL
					ss.user_data = ud
				} else {
					slot.op = OP_RECV
					sr := push_sqe(sqes, sq_array, sq_mask, &local_sq_tail, &pending_sq)
					sr.opcode = IORING_OP_RECV
					sr.fd = slot.fd
					sr.addr = u64(uintptr(&slot.buf[0]))
					sr.len = BUF_SIZE
					sr.user_data = ud
				}
			}
		}
		intrinsics.atomic_store_explicit(cq_head, head, .Release)
	}
}

main :: proc() {
	signal(SIGPIPE, rawptr(uintptr(1)))
	resp := RESPONSE
	for i in 0 ..< BATCH_MAX {
		copy(batch_buf[i*RESP_LEN:], resp)
	}
	fmt.printf("odin 2-worker pure io_uring server (SO_REUSEPORT, SINGLE_ISSUER, DEFER_TASKRUN, AVX-512) listening on :%d\n", PORT)
	t1 := thread.create(worker_proc)
	t1.user_index = 1
	thread.start(t1)
	t0 := thread.Thread{user_index = 0}
	worker_proc(&t0)
}
