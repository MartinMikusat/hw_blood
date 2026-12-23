// Role: CLI, mmap/stdin input, buffered stdout and fused streaming plans.
// Wiring: parses the filter (eval.odin), then picks a plan or the general evaluator over json.odin.
package main

import "base:intrinsics"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:simd"
import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(link_name = "pthread_set_qos_class_self_np")
	pthread_set_qos_class_self_np :: proc(qos_class: c.uint, relative_priority: c.int) -> c.int ---
}

// Consumed mmap pages are unmapped in steps of this size (a multiple of the page size).
RELEASE_STEP :: 256 * 1024

// === Section: Output ===

out_buf: [128 * 1024]u8
out_len: int
g_last_rc: int

write_fd :: proc(fd: posix.FD, data: []u8) {
	rest := data
	for len(rest) > 0 {
		n := posix.write(fd, raw_data(rest), uint(len(rest)))
		if n <= 0 {
			os.exit(2)
		}
		rest = rest[int(n):]
	}
}

flush :: proc() {
	write_fd(posix.FD(posix.STDOUT_FILENO), out_buf[:out_len])
	out_len = 0
}

put :: proc(s: string) {
	if len(s) > len(out_buf) - out_len {
		flush()
		if len(s) > len(out_buf) {
			write_fd(posix.FD(posix.STDOUT_FILENO), transmute([]u8)s)
			return
		}
	}
	copy(out_buf[out_len:], s)
	out_len += len(s)
}

fail :: proc(parts: ..string) -> ! {
	flush()
	err := posix.FD(posix.STDERR_FILENO)
	write_fd(err, transmute([]u8)string("ojq: error: "))
	for p in parts {
		write_fd(err, transmute([]u8)p)
	}
	write_fd(err, transmute([]u8)string("\n"))
	os.exit(5)
}

// Per-record runtime error: same message shape as fail but no exit; the
// caller records it in g_last_rc and continues with the next record.
report_runtime_error :: proc(msg: string) {
	flush()
	err := posix.FD(posix.STDERR_FILENO)
	write_fd(err, transmute([]u8)string("ojq: error: "))
	write_fd(err, transmute([]u8)msg)
	write_fd(err, transmute([]u8)string("\n"))
}

finish :: proc() {
	flush()
	if g_last_rc != 0 {
		os.exit(g_last_rc)
	}
}

// === Section: Input ===

Input :: struct {
	data:     []u8,
	mapped:   bool,
	released: int,
}

load :: proc(path: string) -> Input {
	fd := posix.FD(posix.STDIN_FILENO)
	if path != "-" {
		fd = posix.open(strings.clone_to_cstring(path), {})
		if fd < 0 {
			fail("could not open ", path)
		}
		st: posix.stat_t
		if posix.fstat(fd, &st) == .OK && st.st_size > 0 {
			size := int(st.st_size)
			ptr := posix.mmap(nil, uint(size), {.READ}, {.PRIVATE}, fd, 0)
			if ptr != posix.MAP_FAILED {
				posix.close(fd)
				return Input{data = (cast([^]u8)ptr)[:size], mapped = true}
			}
		}
	}
	buf: [dynamic]u8
	chunk: [64 * 1024]u8
	for {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 {
			fail("read failed: ", path)
		}
		if n == 0 {
			break
		}
		append(&buf, ..chunk[:int(n)])
	}
	if path != "-" {
		posix.close(fd)
	}
	return Input{data = buf[:]}
}

can_open :: proc(path: string) -> bool {
	if path == "-" {
		return true
	}
	fd := posix.open(strings.clone_to_cstring(path), {})
	if fd < 0 {
		return false
	}
	posix.close(fd)
	return true
}

report_open_error :: proc(path: string) {
	flush()
	err := posix.FD(posix.STDERR_FILENO)
	write_fd(err, transmute([]u8)string("ojq: error: could not open "))
	write_fd(err, transmute([]u8)path)
	write_fd(err, transmute([]u8)string("\n"))
}

load_many :: proc(paths: []string) -> Input {
	buf: [dynamic]u8
	for p in paths {
		inp := load(p)
		append(&buf, ..inp.data)
		append(&buf, '\n')
	}
	return Input{data = buf[:]}
}

// Drops pages before pos. Only for callers that keep no slices into them.
release :: #force_inline proc(input: ^Input, pos: int) {
	if input.mapped && pos - input.released >= 2 * RELEASE_STEP {
		n := (pos - input.released) / RELEASE_STEP * RELEASE_STEP - RELEASE_STEP
		posix.munmap(raw_data(input.data[input.released:]), uint(n))
		input.released += n
	}
}

// Validates the next top-level value and returns its bounds.
next_value :: proc(d: []u8, pos: ^int, canonical: ^bool) -> (start, end: int, more: bool) {
	start = skip_ws(d, pos^)
	if start >= len(d) {
		return start, start, false
	}
	canonical^ = true
	ok: bool
	end, ok = skip_value(d, start, canonical)
	if !ok {
		fail("invalid JSON input")
	}
	pos^ = end
	return start, end, true
}

// === Section: Record stream (stream_) ===

// buffer (2 chunks) fits the 128 KiB L1d
STREAM_CHUNK :: 64 * 1024
stream_buf: [2 * STREAM_CHUNK]u8

// Reads NDJSON lines through stream_buf. Anything that is not one object per
// line switches to `whole` mode: the rest of the input is held in memory.
Stream :: struct {
	fd:        posix.FD,
	lo, hi:    int,
	eof:       bool,
	whole:     bool,
	data:      []u8,
	pos:       int,
}

// A record is valid only until the next call.
Record :: struct {
	text:      []u8,
	canonical: bool,
	from:      int, // stream_buf offset of the line start, or -1 in whole mode
}

find_byte_simd :: proc(d: []u8, b: u8) -> int #no_bounds_check {
	n := len(d)
	p := raw_data(d)
	i := 0
	needle := cast(#simd[16]u8)b
	for ; i + 16 <= n; i += 16 {
		v := intrinsics.unaligned_load((^#simd[16]u8)(&p[i]))
		eq := simd.lanes_eq(v, needle)
		w := transmute(#simd[2]u64)eq
		lo := simd.extract(w, 0)
		if lo != 0 {
			return i + int(intrinsics.count_trailing_zeros(lo) >> 3)
		}
		hi := simd.extract(w, 1)
		if hi != 0 {
			return i + 8 + int(intrinsics.count_trailing_zeros(hi) >> 3)
		}
	}
	for ; i < n; i += 1 {
		if p[i] == b {
			return i
		}
	}
	return -1
}

// 0-call byte comparator for the hot leaf kernels: a plain loop the
// compiler inlines, so no bl _runtime.memcmp lands inside SIMD loops.
raw_bytes_eq :: #force_inline proc(a, b: [^]u8, n: int) -> bool #no_bounds_check {
	for k := 0; k < n; k += 1 {
		if a[k] != b[k] {
			return false
		}
	}
	return true
}

stream_read :: proc(fd: posix.FD, into: []u8) -> int {
	n := posix.read(fd, raw_data(into), uint(len(into)))
	if n < 0 {
		fail("read failed")
	}
	return int(n)
}

// Moves the unread bytes and everything still in the file into memory.
stream_to_whole :: proc(s: ^Stream, from: int) {
	all: [dynamic]u8
	append(&all, ..stream_buf[from:s.hi])
	for !s.eof {
		n := stream_read(s.fd, stream_buf[:STREAM_CHUNK])
		if n == 0 {
			break
		}
		append(&all, ..stream_buf[:n])
	}
	s.whole = true
	s.data = all[:]
	s.pos = 0
}

// Validates an object in one pass and collects the last value of each name.
// canonical follows the same rules as skip_value; it is tracked only on request.
scan_record :: proc(d: []u8, names: []string, spans: []string, canonical: ^bool, track: bool) -> (end: int, ok: bool) {
	for &s in spans {
		s = ""
	}
	canonical^ = track
	keys: [24]string = ---
	count := 0
	j := skip_ws(d, 1)
	if j != 1 {
		canonical^ = false
	}
	if j < len(d) && d[j] == '}' {
		return j + 1, true
	}
	for {
		plain := true
		k := skip_string(d, j, &plain) or_return
		if !plain {
			canonical^ = false
		}
		key := string(d[j:k])
		if canonical^ {
			if count == len(keys) {
				canonical^ = false
			} else {
				for seen in keys[:count] {
					if seen == key {
						canonical^ = false
					}
				}
				keys[count] = key
				count += 1
			}
		}
		j = k
		if j < len(d) && d[j] <= ' ' {
			j = skip_ws(d, j)
		}
		if j >= len(d) || d[j] != ':' {
			return j, false
		}
		if j != k || (j + 1 < len(d) && d[j + 1] <= ' ') {
			canonical^ = false
		}
		j = j + 1
		if j < len(d) && d[j] <= ' ' {
			j = skip_ws(d, j)
		}
		// strings and unsigned integers dominate; skip_value handles the rest
		e := j
		for e < len(d) && d[e] >= '0' && d[e] <= '9' {
			e += 1
		}
		if e - j > 1 && d[j] == '0' {
			return j, false
		}
		if e == j || e >= len(d) || (d[e] != ',' && d[e] != '}') {
			if j < len(d) && d[j] == '"' {
				e = skip_string(d, j, canonical) or_return
			} else {
				e = skip_value(d, j, canonical, 1) or_return
			}
		}
		if len(names) > 0 {
			name := plain ? key[1:len(key) - 1] : decode_string(key)
			for want, n in names {
				if name == want {
					spans[n] = string(d[j:e])
				}
			}
		}
		j = e
		if j < len(d) && d[j] <= ' ' {
			j = skip_ws(d, j)
		}
		if j != e || j >= len(d) {
			canonical^ = false
		}
		if j >= len(d) {
			return j, false
		}
		if d[j] == '}' {
			return j + 1, true
		}
		if d[j] != ',' {
			return j, false
		}
		n := j + 1
		if n < len(d) && d[n] <= ' ' {
			n = skip_ws(d, n)
			canonical^ = false
		}
		j = n
	}
}

// === Section: Fast line scanner (fast_) ===

// Count: brace matching only. Fields: top-level extraction, skipped values are
// not validated. Update: as Fields, but only accepts canonical lines.
// Any doubt returns false and the line takes the validating path.
Scan_Mode :: enum {Count, Fields, Update, Raw}

// High bit set in each byte lane that matched. Lane extraction from a
// #simd[2]u64 stays in registers (umov); a [2]u64le array round-trips
// through the stack and stalls on the store-to-load forward.
hit_masks :: #force_inline proc(v: #simd[16]u8) -> (u64, u64) {
	w := transmute(#simd[2]u64)v
	return simd.extract(w, 0) & 0x8080808080808080, simd.extract(w, 1) & 0x8080808080808080
}

// A complete count line is valid iff it holds exactly one JSON value.
count_line_valid :: proc(d: []u8, lo: int, hi: int) -> bool #no_bounds_check {
	sub := d[:hi]
	i := skip_ws(sub, lo)
	if i >= hi {
		return true
	}
	canon_c: bool = true
	end_c, ok_c := skip_value(sub, i, &canon_c)
	if !ok_c {
		return false
	}
	end_c = skip_ws(sub, end_c)
	return end_c == hi
}

// d is one line that starts with '{' and ends with '}'.
fast_count_object :: proc(d: []u8) -> bool {
	depth := 0
	in_str := false
	skip := 0 // bytes before this index are escaped
	last := len(d) - 1
	i := 0
	v_lb: #simd[16]u8 = '{'
	v_rb: #simd[16]u8 = '}'
	v_q: #simd[16]u8 = '"'
	v_s: #simd[16]u8 = '\\'
	for i + 16 <= len(d) {
		v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[i:])))
		hits := simd.bit_or(
			simd.bit_or(simd.lanes_eq(v, v_lb), simd.lanes_eq(v, v_rb)),
			simd.bit_or(simd.lanes_eq(v, v_q), simd.lanes_eq(v, v_s)),
		)
		if simd.reduce_or(hits) == 0 {
			i += 16
			continue
		}
		lo, hi := hit_masks(hits)
		for half in 0 ..< 2 {
			m := half == 0 ? lo : hi
			for m != 0 {
				p := i + half * 8 + int(intrinsics.count_trailing_zeros(m) >> 3)
				m &= m - 1
				if p < skip {
					continue
				}
				c := d[p]
				if c == '"' {
					in_str = !in_str
				} else if in_str {
					if c == '\\' {
						skip = p + 2
					}
				} else if c == '{' {
					depth += 1
				} else if c == '}' {
					depth -= 1
					if depth == 0 && p != last {
						return false
					}
				}
			}
		}
		i += 16
	}
	for ; i < len(d); i += 1 {
		if i < skip {
			continue
		}
		c := d[i]
		if c == '"' {
			in_str = !in_str
		} else if in_str {
			if c == '\\' {
				skip = i + 2
			}
		} else if c == '{' {
			depth += 1
		} else if c == '}' {
			depth -= 1
			if depth == 0 && i != last {
				return false
			}
		}
	}
	return depth == 0 && !in_str && count_line_valid(d, 0, len(d))
}

// Short-string key scanner: keys are typically 2-8 bytes so a scalar loop
// avoids NEON-to-GPR transfer stalls on every JSON object key.
fast_skip_key :: #force_inline proc(d: []u8, pos: int) -> int #no_bounds_check {
	p := raw_data(d)
	j := pos + 1
	for j < len(d) {
		c := p[j]
		if c == '"' {
			return j + 1
		}
		if c == '\\' || c == 0x7f || c < 0x20 {
			return -1
		}
		j += 1
	}
	return -1
}

// d[pos] is '"'. Returns the index after the closing quote, or -1. strict also
// rejects strings that compact output would re-encode.
fast_skip_str :: #force_inline proc(d: []u8, pos: int, strict: bool) -> int #no_bounds_check {
	p := raw_data(d)
	j := pos + 1
	v_q: #simd[16]u8 = '"'
	v_s: #simd[16]u8 = '\\'
	v_d: #simd[16]u8 = 0x7f
	v_top: #simd[16]u8 = 0xe0
	v_zero: #simd[16]u8 = 0
	for j < len(d) {
		if j + 16 <= len(d) {
			v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[j:])))
			hits := simd.bit_or(simd.bit_or(simd.lanes_eq(v, v_q), simd.lanes_eq(v, v_s)), simd.lanes_eq(simd.bit_and(v, v_top), v_zero))
			if strict {
				hits = simd.bit_or(hits, simd.lanes_eq(v, v_d))
				hits = simd.bit_or(hits, simd.lanes_eq(simd.bit_and(v, v_top), v_zero))
			}
			lo, hi := hit_masks(hits)
			if lo != 0 {
				j += int(intrinsics.count_trailing_zeros(lo) >> 3)
			} else if hi != 0 {
				j += 8 + int(intrinsics.count_trailing_zeros(hi) >> 3)
			} else {
				j += 16
				continue
			}
		}
		c := p[j]
		if c == '"' {
			return j + 1
		}
		if c == '\\' {
			if strict {
				return -1
			}
			if j + 1 >= len(d) {
				return -1
			}
			switch p[j + 1] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
				j += 2
			case 'u':
				if j + 5 >= len(d) {
					return -1
				}
				for h in d[j + 2:j + 6] {
					if !(h >= '0' && h <= '9' || h >= 'a' && h <= 'f' || h >= 'A' && h <= 'F') {
						return -1
					}
				}
				j += 6
			case:
				return -1
			}
			continue
		}
		if c < 0x20 {
			return -1
		}
		if strict && c == 0x7f {
			return -1
		}
		j += 1
	}
	return -1
}

// Flat brace/quote scan of the object at pos, or -1 when it contains a
// backslash, a control byte, or unbalanced braces/brackets/quotes.
fast_skip_obj_flat :: proc(d: []u8, pos: int) -> int #no_bounds_check {
	p := raw_data(d)
	if pos >= len(d) || p[pos] != '{' {
		return -1
	}
	depth := 0
	in_str := false
	v_q: #simd[16]u8 = '"'
	v_s: #simd[16]u8 = '\\'
	v_lb: #simd[16]u8 = '{'
	v_rb: #simd[16]u8 = '}'
	v_lk: #simd[16]u8 = '['
	v_rk: #simd[16]u8 = ']'
	v_top: #simd[16]u8 = 0xe0
	v_zero: #simd[16]u8 = 0
	j := pos
	for j + 16 <= len(d) {
		v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[j:])))
		hits := simd.bit_or(
			simd.bit_or(simd.lanes_eq(v, v_q), simd.lanes_eq(v, v_s)),
			simd.bit_or(
				simd.bit_or(simd.lanes_eq(v, v_lb), simd.lanes_eq(v, v_rb)),
				simd.bit_or(simd.bit_or(simd.lanes_eq(v, v_lk), simd.lanes_eq(v, v_rk)), simd.lanes_eq(simd.bit_and(v, v_top), v_zero)),
			),
		)
		if simd.reduce_or(hits) == 0 {
			j += 16
			continue
		}
		lo, hi := hit_masks(hits)
		for half in 0 ..< 2 {
			m := half == 0 ? lo : hi
			for m != 0 {
				pp := j + half * 8 + int(intrinsics.count_trailing_zeros(m) >> 3)
				m &= m - 1
				c := p[pp]
				if c == '\\' || c < 0x20 {
					return -1
				}
				if c == '"' {
					in_str = !in_str
				} else if !in_str {
					if c == '{' || c == '[' {
						depth += 1
					} else {
						depth -= 1
						if depth == 0 {
							return pp + 1
						}
						if depth < 0 {
							return -1
						}
					}
				}
			}
		}
		j += 16
	}
	for ; j < len(d); j += 1 {
		c := p[j]
		if c == '\\' || c < 0x20 {
			return -1
		}
		if c == '"' {
			in_str = !in_str
		} else if !in_str {
			if c == '{' || c == '[' {
				depth += 1
			} else if c == '}' || c == ']' {
				depth -= 1
				if depth == 0 {
					return j + 1
				}
				if depth < 0 {
					return -1
				}
			}
		}
	}
	return -1
}

// Canonical-form value end, or -1 to take the validating path. Mirrors
// skip_value's canonical rules (no whitespace outside strings, plain strings,
// no exponent numbers, no duplicate keys) without its whitespace calls.
fast_canonical_val :: proc(d: []u8, pos: int, depth: int) -> int #no_bounds_check {
	p := raw_data(d)
	if pos >= len(d) || depth > 32 {
		return -1
	}
	c := p[pos]
	if c == '"' {
		return fast_skip_str(d, pos, true)
	}
	if c == '{' {
		keys: [16]string
		bloom: u64 = 0
		n := 0
		j := pos + 1
		if j < len(d) && p[j] == '}' {
			return j + 1
		}
		for {
			if j >= len(d) || p[j] != '"' {
				return -1
			}
			k := fast_skip_key(d, j)
			if k < 0 || k >= len(d) || p[k] != ':' {
				return -1
			}
			key := string(d[j + 1:k - 1])
			kl := len(key)
			k0: u8 = kl > 0 ? key[0] : 0
			klast: u8 = kl > 0 ? key[kl - 1] : 0
			bit := u64(1) << ((u64(kl) * 31 + u64(k0) * 17 + u64(klast)) & 63)
			if (bloom & bit) != 0 {
				for seen in keys[:n] {
					if len(seen) == len(key) && (len(key) == 0 || seen[0] == key[0]) && seen == key {
						return -1
					}
				}
			}
			if n == len(keys) {
				return -1
			}
			bloom |= bit
			keys[n] = key
			n += 1
			e := fast_canonical_val(d, k + 1, depth + 1)
			if e < 0 {
				return -1
			}
			j = e
			if j >= len(d) {
				return -1
			}
			if p[j] == '}' {
				return j + 1
			}
			if p[j] != ',' {
				return -1
			}
			j += 1
		}
	}
	if c == '[' {
		j := pos + 1
		if j < len(d) && p[j] == ']' {
			return j + 1
		}
		for {
			e := fast_canonical_val(d, j, depth + 1)
			if e < 0 {
				return -1
			}
			j = e
			if j >= len(d) {
				return -1
			}
			if p[j] == ']' {
				return j + 1
			}
			if p[j] != ',' {
				return -1
			}
			j += 1
		}
	}
	if c == 't' {
		return pos + 4 <= len(d) && string(d[pos:][:4]) == "true" ? pos + 4 : -1
	}
	if c == 'f' {
		return pos + 5 <= len(d) && string(d[pos:][:5]) == "false" ? pos + 5 : -1
	}
	if c == 'n' {
		return pos + 4 <= len(d) && string(d[pos:][:4]) == "null" ? pos + 4 : -1
	}
	if c == '-' || (c >= '0' && c <= '9') {
		j := pos
		if p[j] == '-' {
			j += 1
		}
		start := j
		for j < len(d) && p[j] >= '0' && p[j] <= '9' {
			j += 1
		}
		if j == start {
			return -1
		}
		if j - start > 1 && p[start] == '0' {
			return -1
		}
		if j < len(d) && p[j] == '.' {
			j += 1
			start = j
			for j < len(d) && p[j] >= '0' && p[j] <= '9' {
				j += 1
			}
			if j == start {
				return -1
			}
		}
		if j < len(d) && (p[j] == 'e' || p[j] == 'E') {
			return -1
		}
		return j
	}
	return -1
}

// End of the value at pos, or -1. Scalars and nested structures are
// validated so malformed skipped values bail to the validating parser.
fast_skip_val :: #force_inline proc(d: []u8, pos: int, strict: bool) -> int #no_bounds_check {
	p := raw_data(d)
	if pos >= len(d) {
		return -1
	}
	switch p[pos] {
	case '"':
		return fast_skip_str(d, pos, strict)
	case '{', '[':
		if strict {
			return fast_canonical_val(d, pos, 0)
		}
		canon_v: bool = true
		end_v, ok_v := skip_value(d, pos, &canon_v)
		return ok_v ? end_v : -1
	case 't':
		return pos + 4 <= len(d) && string(d[pos:][:4]) == "true" ? pos + 4 : -1
	case 'f':
		return pos + 5 <= len(d) && string(d[pos:][:5]) == "false" ? pos + 5 : -1
	case 'n':
		return pos + 4 <= len(d) && string(d[pos:][:4]) == "null" ? pos + 4 : -1
	case '-', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9':
		canon_n: bool = true
		end_n, ok_n := skip_number(d, pos, &canon_n)
		if !ok_n {
			return -1
		}
		if strict {
			for k in pos ..< end_n {
				if p[k] == 'e' || p[k] == 'E' {
					return -1
				}
			}
		}
		return end_n
	case:
		return -1
	}
}

// d is one line that starts with '{' and ends with '}'.
fast_fields :: proc(d: []u8, names: []string, spans: []string, strict: bool) -> bool {
	for &s in spans {
		s = ""
	}
	keys: [24]string = --- // only keys[:count] is read
	bloom: u64 = 0
	count := 0
	j := 1
	for {
		if !strict && j < len(d) && d[j] <= ' ' {
			j = skip_ws(d, j)
		}
		if j >= len(d) || d[j] != '"' {
			return false
		}
		k := fast_skip_str(d, j, true) // escaped keys take the slow path
		if k < 0 || k >= len(d) {
			return false
		}
		key := string(d[j + 1:k - 1])
		if strict {
			if count == len(keys) {
				return false
			}
			kl := len(key)
			k0: u8 = kl > 0 ? key[0] : 0
			klast: u8 = kl > 0 ? key[kl - 1] : 0
			bit := u64(1) << ((u64(kl) * 31 + u64(k0) * 17 + u64(klast)) & 63)
			if (bloom & bit) != 0 {
				for seen in keys[:count] {
					if seen == key {
						return false
					}
				}
			}
			bloom |= bit
			keys[count] = key
			count += 1
		} else {
			if k < len(d) && d[k] <= ' ' {
				k = skip_ws(d, k)
			}
		}
		if k >= len(d) || d[k] != ':' {
			return false
		}
		v := k + 1
		if !strict && v < len(d) && d[v] <= ' ' {
			v = skip_ws(d, v)
		}
		e := fast_skip_val(d, v, strict)
		if e < 0 {
			return false
		}
		if len(names) == 1 {
			want := names[0]
			if len(want) == len(key) && (len(key) == 0 || want[0] == key[0]) && want == key {
				if c := d[v]; c != '"' && c != '{' && c != '[' {
					if fast_canonical_val(d, v, 0) != e {
						return false
					}
				}
				spans[0] = string(d[v:e])
			}
		} else {
			for want, n in names {
				if len(want) == len(key) && (len(key) == 0 || want[0] == key[0]) && want == key {
					// a used scalar must be well formed
					if c := d[v]; c != '"' && c != '{' && c != '[' {
						if fast_canonical_val(d, v, 0) != e {
							return false
						}
					}
					spans[n] = string(d[v:e])
				}
			}
		}
		j = e
		if !strict && j < len(d) && d[j] <= ' ' {
			j = skip_ws(d, j)
		}
		if j >= len(d) {
			return false
		}
		if d[j] == '}' {
			return j == len(d) - 1
		}
		if d[j] != ',' {
			return false
		}
		j += 1
	}
}

// Leaf scanner for a single top-level field: mirrors fast_fields(d, [want],
// spans, false) but skips unwanted nested objects with fast_skip_obj_flat
// instead of parsing them key-by-key. ok=false takes the validating path.
// Duplicate keys keep the last value, matching fast_fields/scan_record.
fast_one_field_obj :: proc(d: []u8, want: string) -> (span: string, ok: bool) #no_bounds_check {
	p := raw_data(d)
	n := len(d)
	if n < 2 || p[0] != '{' {
		return "", false
	}
	wlen := len(want)
	w0: u8 = wlen > 0 ? want[0] : 0
	j := skip_ws(d, 1)
	if j < n && p[j] == '}' {
		return "", j == n - 1
	}
	for {
		if j >= n || p[j] != '"' {
			return "", false
		}
		k := fast_skip_key(d, j)
		if k < 0 || k >= n {
			return "", false
		}
		key := string(d[j + 1:k - 1])
		klen := len(key)
		is_want := klen == wlen && (klen == 0 || p[j + 1] == w0) && key == want
		kk := k
		if kk < n && p[kk] <= ' ' {
			kk = skip_ws(d, kk)
		}
		if kk >= n || p[kk] != ':' {
			return "", false
		}
		v := kk + 1
		if v < n && p[v] <= ' ' {
			v = skip_ws(d, v)
		}
		if v >= n {
			return "", false
		}
		e := -1
		if p[v] == '{' {
			e = fast_skip_val(d, v, false)
			if e < 0 {
				return "", false
			}
		} else {
			e = fast_skip_val(d, v, false)
			if e < 0 {
				return "", false
			}
		}
		if is_want {
			c := p[v]
			if c != '"' && c != '{' && c != '[' {
				if fast_canonical_val(d, v, 0) != e {
					return "", false
				}
			}
			span = string(d[v:e])
		}
		j = e
		if j < n && p[j] <= ' ' {
			j = skip_ws(d, j)
		}
		if j >= n {
			return "", false
		}
		if p[j] == '}' {
			return span, j == n - 1
		}
		if p[j] != ',' {
			return "", false
		}
		j += 1
		if j < n && p[j] <= ' ' {
			j = skip_ws(d, j)
		}
	}
}

// === Section: Records (next_) ===

next_record :: proc(s: ^Stream, names: []string, spans: []string, mode: Scan_Mode) -> (rec: Record, more: bool) {
	track := mode == .Update
	free_all(context.temp_allocator)
	for !s.whole {
		nl := find_byte_simd(stream_buf[s.lo:s.hi], '\n')
		if nl < 0 && !s.eof {
			if s.hi - s.lo >= STREAM_CHUNK {
				stream_to_whole(s, s.lo)
				break
			}
			if s.hi + STREAM_CHUNK > len(stream_buf) {
				copy(stream_buf[:], stream_buf[s.lo:s.hi])
				s.hi -= s.lo
				s.lo = 0
			}
			n := stream_read(s.fd, stream_buf[s.hi:][:STREAM_CHUNK])
			s.eof = n == 0
			s.hi += n
			continue
		}
		stop := nl < 0 ? s.hi : s.lo + nl
		from := s.lo
		line := stream_buf[from:stop]
		start := skip_ws(line, 0)
		end := len(line)
		for end > start && (line[end - 1] == ' ' || line[end - 1] == '\r' || line[end - 1] == '\t') {
			end -= 1
		}
		s.lo = nl < 0 ? stop : stop + 1
		if start == end {
			if nl < 0 {
				return {}, false
			}
			continue
		}
		rec.text = line[start:end]
		rec.from = from
		if rec.text[0] == '{' {
			if len(rec.text) >= 2 && rec.text[len(rec.text) - 1] == '}' {
				if mode == .Raw {
					rec.canonical = false
					return rec, true
				}
				fast := mode == .Count ? fast_count_object(rec.text) : fast_fields(rec.text, names, spans, track)
				if fast {
					rec.canonical = track
					return rec, true
				}
			}
			n, ok := scan_record(rec.text, names, spans, &rec.canonical, track)
			if ok && n == len(rec.text) {
				return rec, true
			}
		}
		stream_to_whole(s, from)
	}
	start, end := next_value(s.data, &s.pos, &rec.canonical) or_return
	rec.from = -1
	rec.text = s.data[start:end]
	if rec.text[0] == '{' {
		scan_record(rec.text, names, spans, &rec.canonical, track)
	} else {
		for &span in spans {
			span = ""
		}
	}
	return rec, true
}

// lookup for a record whose first step was already collected by next_record.
resolve :: proc(rec: string, top: string, steps: []Step) -> (string, bool) {
	if len(steps) == 0 || rec[0] != '{' {
		return lookup(rec, steps)
	}
	return lookup(top, steps[1:])
}

first_name :: proc(steps: []Step) -> string {
	return len(steps) > 0 ? steps[0].name : ""
}

// === Section: Lazy field scanner (scan_) ===

// Finds the last value of each name in a validated object. Absent names stay "".
scan_object_fields :: proc(obj: string, names: []string, spans: []string) {
	for &s in spans {
		s = ""
	}
	d := transmute([]u8)obj
	ignored := true
	i := skip_ws(d, 1)
	for d[i] != '}' {
		k, _ := skip_string(d, i, &ignored)
		key := obj[i:k]
		v := skip_ws(d, skip_ws(d, k) + 1)
		end: int
		// scalars and strings dominate; skip_value handles every case
		end, _ = skip_value(d, v, &ignored)
		escaped := strings.index_byte(key, '\\') >= 0
		for name, n in names {
			if (escaped ? decode_string(key) : key[1:len(key) - 1]) == name {
				spans[n] = obj[v:end]
			}
		}
		i = skip_ws(d, end)
		if d[i] == ',' {
			i = skip_ws(d, i + 1)
		}
	}
}

// Field-only path lookup. ok = false means the general evaluator must decide (type error).
lookup :: #force_no_inline proc(obj: string, steps: []Step) -> (span: string, ok: bool) {
	span = obj
	for s in steps {
		if span == "" || span == "null" {
			return "", true
		}
		if span[0] != '{' {
			return "", false
		}
		name := [1]string{s.name}
		found: [1]string
		scan_object_fields(span, name[:], found[:])
		span = found[0]
	}
	return span, true
}

field_path :: proc(n: ^Node) -> bool {
	if n.op != .Path {
		return false
	}
	for s in n.steps {
		if s.is_index {
			return false
		}
	}
	return true
}

// Scalar span to Value without touching the pool.
scalar :: proc(span: string) -> (Value, bool) {
	if span == "" {
		return {}, true
	}
	if span[0] == '{' || span[0] == '[' {
		return {}, false
	}
	return parse_span_checked(span)
}

write_span :: proc(span: string) {
	switch {
	case span == "":
		put("null")
	case span[0] == '{' || span[0] == '[':
		write_value(parse_span(span), false)
	case span[0] == '"':
		write_json_string(span)
	case:
		put_raw_number(span)
	}
}

// === Section: Plans (plan_) ===

emit :: proc(v: Value, pretty, raw: bool) {
	if raw && v.kind == .String {
		put(decode_string(v.raw))
	} else {
		write_value(v, pretty)
	}
	put("\n")
}

run_general :: proc(root: ^Node, span: []u8, pretty, raw: bool) {
	i := 0
	v := parse_valid(span, &i)
	outs: [dynamic]Value
	g_eval_failed = false
	g_eval_err = ""
	eval_all(root, v, &outs)
	if g_eval_failed {
		report_runtime_error(g_eval_err)
		g_last_rc = 5
		g_eval_failed = false
		g_eval_err = ""
		delete(outs)
		return
	}
	g_last_rc = 0
	for o in outs {
		emit(o, pretty, raw)
	}
	delete(outs)
}

Simd_Vecs :: struct {
	q, s, lb, rb, lk, rk, top, zero, del: #simd[16]u8,
}

splat16 :: #force_inline proc(b: u8) -> #simd[16]u8 {
	return #simd[16]u8{b, b, b, b, b, b, b, b, b, b, b, b, b, b, b, b}
}

make_simd_vecs :: #force_no_inline proc(q, s, lb, rb, lk, rk, top, zero, del: u8) -> Simd_Vecs {
	return Simd_Vecs{
		q    = splat16(q),
		s    = splat16(s),
		lb   = splat16(lb),
		rb   = splat16(rb),
		lk   = splat16(lk),
		rk   = splat16(rk),
		top  = splat16(top),
		zero = splat16(zero),
		del  = splat16(del),
	}
}

// One pass over d tracking { } " \ newline and control bytes. Complete
// one-object-per-line records increment *count directly. Anything unusual
// (non-object line, second object on a line, newline inside a string or at
// depth != 0, raw control byte) returns the start of the offending line so
// the caller can rewind to the validating path for the remainder.
// last_start receives the start of the final (possibly incomplete) line.
count_scan_chunk :: proc(d: []u8, final: bool, count: ^int, last_start: ^int, sv: ^Simd_Vecs) -> int #no_bounds_check {
	ptr := raw_data(d)
	local_count := count^
	depth := 0
	in_str := false
	saw_obj := false
	skip := 0
	line_start := 0
	v_lb := sv.lb
	v_rb := sv.rb
	v_q := sv.q
	v_s := sv.s
	v_top := sv.top
	v_zero := sv.zero
	i := 0
	for i < len(d) {
		if depth == 0 && !in_str {
			c := ptr[i]
			if c == '{' {
				if saw_obj {
					if !count_line_valid(d, line_start, i) {
						count^ = local_count
						return line_start
					}
					local_count += 1
					line_start = i
				}
				saw_obj = true
				depth = 1
			} else if c == '\n' {
				if saw_obj {
					if !count_line_valid(d, line_start, i) {
						count^ = local_count
						return line_start
					}
					local_count += 1
				}
				saw_obj = false
				skip = 0
				line_start = i + 1
				last_start^ = i + 1
				if i + 1 < len(d) && ptr[i + 1] == '{' {
					saw_obj = true
					depth = 1
					i += 2
					continue
				}
			} else if c == ' ' || c == '\t' || c == '\r' {
			} else {
				count^ = local_count
				return line_start
			}
			i += 1
			continue
		}
		if i + 16 <= len(d) {
			v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[i:])))
			bs_ctrl := simd.bit_or(simd.lanes_eq(v, v_s), simd.lanes_eq(simd.bit_and(v, v_top), v_zero))
			if simd.reduce_or(bs_ctrl) == 0 && skip <= i {
				q_lo, q_hi := hit_masks(simd.lanes_eq(v, v_q))
				s_lo := q_lo
				s_lo ~= s_lo << 8
				s_lo ~= s_lo << 16
				s_lo ~= s_lo << 32
				if in_str {
					s_lo ~= 0x8080808080808080
				}
				in_str = (s_lo >> 63) != 0
				s_hi := q_hi
				s_hi ~= s_hi << 8
				s_hi ~= s_hi << 16
				s_hi ~= s_hi << 32
				if in_str {
					s_hi ~= 0x8080808080808080
				}
				in_str = (s_hi >> 63) != 0
				lb_lo, lb_hi := hit_masks(simd.lanes_eq(v, v_lb))
				rb_lo, rb_hi := hit_masks(simd.lanes_eq(v, v_rb))
				lb_lo &~= s_lo
				lb_hi &~= s_hi
				rb_lo &~= s_lo
				rb_hi &~= s_hi
				if (lb_lo | lb_hi | rb_lo | rb_hi) == 0 {
					i += 16
					continue
				}
				if (rb_lo | rb_hi) == 0 {
					depth += int(intrinsics.count_ones(lb_lo) + intrinsics.count_ones(lb_hi))
					i += 16
					continue
				}
				broke_fast := false
				for half in 0 ..< 2 {
					m := half == 0 ? (lb_lo | rb_lo) : (lb_hi | rb_hi)
					lb := half == 0 ? lb_lo : lb_hi
					for m != 0 {
						shift := intrinsics.count_trailing_zeros(m)
						bit := u64(1) << shift
						m &= m - 1
						if (lb & bit) != 0 {
							depth += 1
						} else {
							depth -= 1
							if depth == 0 {
								in_str = false
								i = i + half * 8 + int(shift >> 3) + 1
								broke_fast = true
								break
							}
						}
					}
					if broke_fast {
						break
					}
				}
				if broke_fast {
					continue
				}
				i += 16
				continue
			}
			hits := simd.bit_or(
				simd.bit_or(simd.lanes_eq(v, v_lb), simd.lanes_eq(v, v_rb)),
				simd.bit_or(simd.bit_or(simd.lanes_eq(v, v_q), simd.lanes_eq(v, v_s)), simd.lanes_eq(simd.bit_and(v, v_top), v_zero)),
			)
			lo, hi := hit_masks(hits)
			broke := false
			for half in 0 ..< 2 {
				m := half == 0 ? lo : hi
				for m != 0 {
					p := i + half * 8 + int(intrinsics.count_trailing_zeros(m) >> 3)
					m &= m - 1
					if p < skip {
						continue
					}
					c := ptr[p]
					if c == '"' {
						in_str = !in_str
					} else if c == '\n' {
						count^ = local_count
						return line_start
					} else if c < 0x20 && c != '\t' && c != '\r' {
						count^ = local_count
						return line_start
					} else if in_str {
						if c == '\\' {
							skip = p + 2
						}
					} else if c == '{' {
						depth += 1
					} else if c == '}' {
						depth -= 1
						if depth == 0 {
							i = p + 1
							broke = true
							break
						}
					}
				}
				if broke {
					break
				}
			}
			if !broke {
				i += 16
			}
			continue
		}
		c := ptr[i]
		if c == '"' {
			if i >= skip {
				in_str = !in_str
			}
		} else if c == '\n' {
			if i >= skip {
				if in_str || depth != 0 {
					count^ = local_count
					return line_start
				}
				if saw_obj {
					if !count_line_valid(d, line_start, i) {
						count^ = local_count
						return line_start
					}
					local_count += 1
				}
				saw_obj = false
				skip = 0
				line_start = i + 1
			}
		} else if c < 0x20 && c != '\t' && c != '\r' {
			if i >= skip {
				count^ = local_count
				return line_start
			}
		} else if in_str {
			if c == '\\' && i >= skip {
				skip = i + 2
			}
		} else if c == '{' {
			if depth == 0 {
				count^ = local_count
				return line_start
			}
			depth += 1
		} else if c == '}' {
			depth -= 1
			if depth < 0 {
				count^ = local_count
				return line_start
			}
		}
		i += 1
	}
	last_start^ = line_start
	if final && saw_obj {
		if depth != 0 || in_str {
			count^ = local_count
			return line_start
		}
		if !count_line_valid(d, line_start, len(d)) {
			count^ = local_count
			return line_start
		}
		local_count += 1
	}
	count^ = local_count
	return -1
}

count_rest_whole :: proc(s: ^Stream, head: []u8, count: ^int) {
	all: [dynamic]u8
	append(&all, ..head)
	for {
		n := stream_read(s.fd, stream_buf[:STREAM_CHUNK])
		if n == 0 {
			break
		}
		append(&all, ..stream_buf[:n])
	}
	s.whole = true
	s.data = all[:]
	s.pos = 0
	for {
		_ = next_record(s, nil, nil, .Count) or_break
		count^ += 1
	}
}

// === Section: Parallel pread helpers (par_) ===

QOS_CLASS_USER_INITIATED :: c.uint(0x19)

can_parallel_stream :: proc(s: ^Stream) -> (size: i64, ok: bool) {
	if s.whole || int(s.fd) < 0 {
		return 0, false
	}
	st: posix.stat_t
	if posix.fstat(s.fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
		return 0, false
	}
	size = i64(st.st_size)
	return size, size >= 1 << 20
}

align_after_newline :: proc(fd: posix.FD, from: i64, limit: i64) -> i64 {
	buf: [8192]u8
	pos := from
	for pos < limit {
		want := min(i64(len(buf)), limit - pos)
		n := posix.pread(fd, raw_data(buf[:]), uint(want), posix.off_t(pos))
		if n <= 0 {
			return limit
		}
		if nl := find_byte_simd(buf[:int(n)], '\n'); nl >= 0 {
			return pos + i64(nl) + 1
		}
		pos += i64(n)
	}
	return limit
}

split_ranges_in :: proc(fd: posix.FD, lo: i64, hi: i64, n: int, starts: []i64, ends: []i64) -> int {
	count := 0
	prev := lo
	starts[count] = lo
	count += 1
	len_span := hi - lo
	for t in 1 ..< n {
		guess := lo + (len_span * i64(t)) / i64(n)
		if guess <= prev || guess >= hi {
			break
		}
		st := align_after_newline(fd, guess, hi)
		if st <= prev || st >= hi {
			break
		}
		ends[count - 1] = st
		starts[count] = st
		count += 1
		prev = st
	}
	ends[count - 1] = hi
	return count
}

split_ndjson_ranges :: proc(fd: c.int, size: i64, n: int, starts: []i64, ends: []i64) -> int {
	return split_ranges_in(posix.FD(fd), 0, size, n, starts, ends)
}

Select_Scratch :: struct {
	found: [32]string,
	top:   [32]string,
	have:  [32]bool,
	def:   [32]bool,
}

Batch_Shared :: struct {
	mutex:      sync.Mutex,
	cond:       sync.Cond,
	done_cond:  sync.Cond,
	generation: u64,
	done_count: int,
	shutdown:   bool,
}

MODE_COUNT :: 0
MODE_SELECT :: 2
MODE_UPDATE :: 3

Par_Worker :: struct {
	fd:      posix.FD,
	shared:  ^Batch_Shared,
	start:   i64,
	end:     i64,
	bailed:  bool,
	mode:    int,
	sp:      ^Select_Plan,
	root:    ^Node,
	mul2:    bool,
	names:   []string,
	counts:  [1024]i64,
	count:   int,
	buf:     [STREAM_CHUNK]u8,
	line:    [dynamic]u8,
	out:     [dynamic]u8,
	sel:     Select_Scratch,
	seen_gen: u64,
}

trim_line :: proc(d: []u8) -> []u8 {
	lo := skip_ws(d, 0)
	hi := len(d)
	for hi > lo && (d[hi - 1] == ' ' || d[hi - 1] == '\r' || d[hi - 1] == '\t') {
		hi -= 1
	}
	return d[lo:hi]
}

// Returns false when the line needs the general/validating fallback.
par_process_line :: proc(w: ^Par_Worker, raw: []u8) -> bool {
	d := trim_line(raw)
	if len(d) == 0 {
		return true
	}
	switch w.mode {
	case MODE_SELECT:
		return select_try(d, w.sp, &w.sel, &w.out)
	case MODE_UPDATE:
		if d[0] != '{' || len(d) < 2 || d[len(d) - 1] != '}' {
			return false
		}
		nm := [1]string{w.root.a.steps[0].name}
		found: [1]string
		if !fast_fields(d, nm[:], found[:], true) {
			return false
		}
		span := found[0]
		if span == "" || !(span[0] == '-' || (span[0] >= '0' && span[0] <= '9')) {
			return false
		}
		rec := string(d)
		at := int(uintptr(raw_data(span)) - uintptr(raw_data(rec)))
		tail := rec[at + len(span):]
		if w.mul2 {
			mbuf: [64]u8
			if fs_mul, ok_mul := fast_mul2_decimal(span, mbuf[:]); ok_mul {
				pre := transmute([]u8)rec[:at]
				mid := transmute([]u8)fs_mul
				post := transmute([]u8)tail
				append(&w.out, ..pre)
				append(&w.out, ..mid)
				append(&w.out, ..post)
				append(&w.out, '\n')
				return true
			}
		}
		old_v, okp := parse_small_int(span)
		if !okp {
			old_v, okp = parse_decimal(span)
		}
		if !okp {
			return false
		}
		res, ok2 := eval_num_expr(w.root.b, old_v)
		if !ok2 {
			return false
		}
		nbuf: [64]u8
		fs := fmt_number(res, nbuf[:])
		pre := transmute([]u8)rec[:at]
		mid := transmute([]u8)fs
		post := transmute([]u8)tail
		append(&w.out, ..pre)
		append(&w.out, ..mid)
		append(&w.out, ..post)
		append(&w.out, '\n')
		return true
	}
	return false
}

par_process_range :: proc(w: ^Par_Worker) {
	if w.mode == MODE_UPDATE && w.mul2 {
		update_mul2_process_range(w)
		return
	}
	if w.mode == MODE_SELECT && select_leaf_ok(w.sp) {
		select_process_range(w)
		return
	}
	if w.mode == MODE_SELECT {
		want_cap := int(w.end - w.start) / 2 + 1024
		if cap(w.out) < want_cap {
			reserve(&w.out, want_cap - len(w.out))
		}
	}
	offset := w.start
	for offset < w.end {
		want := min(i64(STREAM_CHUNK), w.end - offset)
		n := posix.pread(w.fd, raw_data(w.buf[:]), uint(want), posix.off_t(offset))
		if n <= 0 {
			w.bailed = true
			return
		}
		chunk := w.buf[:int(n)]
		seg := 0
		for seg < len(chunk) {
			nl := find_byte_simd(chunk[seg:], '\n')
			if nl < 0 {
				append(&w.line, ..chunk[seg:])
				seg = len(chunk)
				break
			}
			if len(w.line) == 0 {
				if !par_process_line(w, chunk[seg:seg + nl]) {
					w.bailed = true
					return
				}
			} else {
				append(&w.line, ..chunk[seg:seg + nl])
				if !par_process_line(w, w.line[:]) {
					w.bailed = true
					return
				}
				clear(&w.line)
			}
			seg += nl + 1
		}
		offset += i64(n)
	}
	if len(w.line) > 0 {
		if !par_process_line(w, w.line[:]) {
			w.bailed = true
		}
		clear(&w.line)
	}
}

count_process_range :: proc(w: ^Par_Worker) {
	sv := make_simd_vecs('"', '\\', '{', '}', '[', ']', 0xe0, 0, 0x7f)
	cnt := 0
	carry := 0
	offset := w.start
	for offset < w.end {
		want := min(i64(STREAM_CHUNK - carry), w.end - offset)
		n := posix.pread(w.fd, raw_data(w.buf[carry:]), uint(want), posix.off_t(offset))
		if n <= 0 {
			w.bailed = true
			return
		}
		offset += i64(n)
		total := carry + int(n)
		final := offset >= w.end
		last := 0
		bail := count_scan_chunk(w.buf[:total], final, &cnt, &last, &sv)
		if bail >= 0 || total - last >= STREAM_CHUNK {
			w.bailed = true
			return
		}
		carry = total - last
		if carry > 0 {
			copy(w.buf[:carry], w.buf[last:total])
		}
	}
	w.count = cnt
}

// Single-pass 0-call leaf kernel for par_group_all: parses each complete
// line in buf[:limit] (limit ends at '\n') and bumps counts directly, with
// no find_byte_simd pre-pass and no bl calls. bailed=true means the caller
// discards this worker and par_group_all falls back to the 1T path, which
// handles -0, floats, arrays, duplicates and malformed JSON identically.
group_chunk_leaf :: proc(buf: [^]u8, limit: int, want: [^]u8, want_len: int, counts: ^[1024]i64, sv: ^Simd_Vecs) -> (bailed: bool) #no_bounds_check {
	v_q := sv.q
	v_s := sv.s
	v_lb := sv.lb
	v_rb := sv.rb
	v_lk := sv.lk
	v_rk := sv.rk
	v_top := sv.top
	v_zero := sv.zero
	w0: u8 = want_len > 0 ? want[0] : u8(0)
	pos := 0
	for pos < limit {
		for pos < limit && (buf[pos] == ' ' || buf[pos] == '\t' || buf[pos] == '\r' || buf[pos] == '\n') {
			pos += 1
		}
		if pos >= limit {
			break
		}
		if buf[pos] != '{' {
			return true
		}
		pos += 1
		bk := 0
		have_bk := false
		if pos < limit && buf[pos] == '}' {
			return true // empty span: old path bails via span_bucket too
		}
		for {
			if pos >= limit || buf[pos] != '"' {
				return true
			}
			kstart := pos + 1
			j := kstart
			for j < limit {
				c := buf[j]
				if c == '"' {
					break
				}
				if c == '\\' || c < 0x20 || c == 0x7f {
					return true
				}
				j += 1
			}
			if j >= limit || j + 1 >= limit || buf[j + 1] != ':' {
				return true
			}
			klen := j - kstart
			is_want := klen == want_len && (want_len == 0 || buf[kstart] == w0) && raw_bytes_eq(&buf[kstart], want, want_len)
			v := j + 2
			if v >= limit {
				return true
			}
			if is_want {
				val := 0
				digits := 0
				p := v
				for p < limit && buf[p] >= '0' && buf[p] <= '9' {
					if digits > 0 && buf[v] == '0' {
						return true // leading zero: let 1T reject/handle it
					}
					digits += 1
					val = val * 10 + int(buf[p] - '0')
					if val >= 1024 {
						return true
					}
					p += 1
				}
				if digits == 0 || p >= limit || (buf[p] != ',' && buf[p] != '}') {
					return true // '-0', 200.0, exponent, string, ...: 1T handles
				}
				bk = val
				have_bk = true
				pos = p
			} else {
				c := buf[v]
				if c == '"' {
					e := -1
					jj := v + 1
					for jj + 16 <= limit {
						vv := intrinsics.unaligned_load((^#simd[16]u8)(&buf[jj]))
						hits := simd.bit_or(simd.bit_or(simd.lanes_eq(vv, v_q), simd.lanes_eq(vv, v_s)), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero))
						lo_s, hi_s := hit_masks(hits)
						hit_at := -1
						if lo_s != 0 {
							hit_at = jj + int(intrinsics.count_trailing_zeros(lo_s) >> 3)
						} else if hi_s != 0 {
							hit_at = jj + 8 + int(intrinsics.count_trailing_zeros(hi_s) >> 3)
						}
						if hit_at < 0 {
							jj += 16
							continue
						}
						if buf[hit_at] != '"' {
							return true // escape or control byte: 1T handles
						}
						e = hit_at + 1
						break
					}
					if e < 0 {
						for jj < limit {
							cc := buf[jj]
							if cc == '"' {
								e = jj + 1
								break
							}
							if cc == '\\' || cc < 0x20 {
								return true
							}
							jj += 1
						}
						if e < 0 {
							return true
						}
					}
					pos = e
				} else if c == '{' {
					e2 := -1
					depth := 0
					in_str := false
					jj := v
					for jj + 16 <= limit && e2 < 0 {
						vv := intrinsics.unaligned_load((^#simd[16]u8)(&buf[jj]))
						bs_g := simd.bit_or(simd.lanes_eq(vv, v_s), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero))
						if simd.reduce_or(bs_g) == 0 {
							q_lo, q_hi := hit_masks(simd.lanes_eq(vv, v_q))
							s_lo := q_lo
							s_lo ~= s_lo << 8
							s_lo ~= s_lo << 16
							s_lo ~= s_lo << 32
							if in_str {
								s_lo ~= 0x8080808080808080
							}
							in_str = (s_lo >> 63) != 0
							s_hi := q_hi
							s_hi ~= s_hi << 8
							s_hi ~= s_hi << 16
							s_hi ~= s_hi << 32
							if in_str {
								s_hi ~= 0x8080808080808080
							}
							in_str = (s_hi >> 63) != 0
							lb_lo, lb_hi := hit_masks(simd.lanes_eq(vv, v_lb))
							rb_lo, rb_hi := hit_masks(simd.lanes_eq(vv, v_rb))
							lk_lo, lk_hi := hit_masks(simd.lanes_eq(vv, v_lk))
							rk_lo, rk_hi := hit_masks(simd.lanes_eq(vv, v_rk))
							lb_lo &~= s_lo
							lb_hi &~= s_hi
							rb_lo &~= s_lo
							rb_hi &~= s_hi
							lk_lo &~= s_lo
							lk_hi &~= s_hi
							rk_lo &~= s_lo
							rk_hi &~= s_hi
							if (lb_lo | lb_hi | rb_lo | rb_hi | lk_lo | lk_hi | rk_lo | rk_hi) == 0 {
								jj += 16
								continue
							}
							for half in 0 ..< 2 {
								if e2 >= 0 {
									break
								}
								m := half == 0 ? (lb_lo | rb_lo | lk_lo | rk_lo) : (lb_hi | rb_hi | lk_hi | rk_hi)
								lb := half == 0 ? lb_lo : lb_hi
								lk := half == 0 ? lk_lo : lk_hi
								for m != 0 {
									shift := intrinsics.count_trailing_zeros(m)
									bit := u64(1) << shift
									m &= m - 1
									if (lb & bit) != 0 || (lk & bit) != 0 {
										depth += 1
									} else {
										depth -= 1
										if depth == 0 {
											e2 = jj + half * 8 + int(shift >> 3) + 1
											break
										}
										if depth < 0 {
											return true
										}
									}
								}
							}
							jj += 16
							continue
						}
						hits := simd.bit_or(
							simd.bit_or(simd.lanes_eq(vv, v_q), simd.lanes_eq(vv, v_s)),
							simd.bit_or(
								simd.bit_or(simd.lanes_eq(vv, v_lb), simd.lanes_eq(vv, v_rb)),
								simd.bit_or(simd.bit_or(simd.lanes_eq(vv, v_lk), simd.lanes_eq(vv, v_rk)), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero)),
							),
						)
						lo_f, hi_f := hit_masks(hits)
						if lo_f == 0 && hi_f == 0 {
							jj += 16
							continue
						}
						for half in 0 ..< 2 {
							if e2 >= 0 {
								break
							}
							m := half == 0 ? lo_f : hi_f
							for m != 0 {
								pp := jj + half * 8 + int(intrinsics.count_trailing_zeros(m) >> 3)
								m &= m - 1
								cc := buf[pp]
								if cc == '\\' || cc < 0x20 {
									return true
								}
								if cc == '"' {
									in_str = !in_str
								} else if !in_str {
									if cc == '{' || cc == '[' {
										depth += 1
									} else {
										depth -= 1
										if depth == 0 {
											e2 = pp + 1
											break
										}
										if depth < 0 {
											return true
										}
									}
								}
							}
						}
						jj += 16
					}
					if e2 < 0 {
						for jj < limit {
							cc := buf[jj]
							if cc == '\\' || cc < 0x20 {
								return true
							}
							if cc == '"' {
								in_str = !in_str
							} else if !in_str {
								if cc == '{' || cc == '[' {
									depth += 1
								} else if cc == '}' || cc == ']' {
									depth -= 1
									if depth == 0 {
										e2 = jj + 1
										break
									}
									if depth < 0 {
										return true
									}
								}
							}
							jj += 1
						}
					}
					if e2 < 0 {
						return true
					}
					canon_g: bool = true
					vend_g, vok_g := skip_value(buf[:limit], v, &canon_g)
					if !vok_g || vend_g != e2 {
						return true
					}
					pos = e2
				} else if c == '[' {
					return true // rare: let 1T handle
				} else if c == 't' || c == 'f' || c == 'n' || c == '-' || (c >= '0' && c <= '9') {
					jj := v
					for jj < limit && buf[jj] != ',' && buf[jj] != '}' {
						cc := buf[jj]
						if cc <= ' ' || cc == 0x7f || cc == '"' || cc == '{' || cc == '[' {
							return true
						}
						jj += 1
					}
					if jj >= limit || jj == v {
						return true
					}
					tok_ok := false
					if c == 't' {
						tok_ok = jj - v == 4 && raw_bytes_eq(&buf[v], raw_data(string("true")), 4)
					} else if c == 'f' {
						tok_ok = jj - v == 5 && raw_bytes_eq(&buf[v], raw_data(string("false")), 5)
					} else if c == 'n' {
						tok_ok = jj - v == 4 && raw_bytes_eq(&buf[v], raw_data(string("null")), 4)
					} else {
						p2 := v
						if buf[p2] == '-' {
							p2 += 1
						}
						istart2 := p2
						for p2 < jj && buf[p2] >= '0' && buf[p2] <= '9' {
							p2 += 1
						}
						if p2 > istart2 && !(p2 - istart2 > 1 && buf[istart2] == '0') {
							tok_ok = true
							if p2 < jj && buf[p2] == '.' {
								p2 += 1
								fs2 := p2
								for p2 < jj && buf[p2] >= '0' && buf[p2] <= '9' {
									p2 += 1
								}
								if p2 == fs2 {
									tok_ok = false
								}
							}
							if tok_ok && p2 < jj && (buf[p2] == 'e' || buf[p2] == 'E') {
								p2 += 1
								if p2 < jj && (buf[p2] == '+' || buf[p2] == '-') {
									p2 += 1
								}
								es2 := p2
								for p2 < jj && buf[p2] >= '0' && buf[p2] <= '9' {
									p2 += 1
								}
								if p2 == es2 {
									tok_ok = false
								}
							}
							if p2 != jj {
								tok_ok = false
							}
						}
					}
					if !tok_ok {
						return true
					}
					pos = jj
				} else {
					return true
				}
			}
			if pos >= limit {
				return true
			}
			if buf[pos] == ',' {
				pos += 1
				continue
			}
			if buf[pos] == '}' {
				pos += 1
				break
			}
			return true
		}
		if !have_bk || pos >= limit || buf[pos] != '\n' {
			return true
		}
		counts[bk] += 1
		pos += 1
	}
	return false
}

// Reads 64 KiB line-aligned pread chunks over [w.start, w.end) with
// carry-over of the trailing partial line, like count_process_range.
group_process_range :: proc(w: ^Par_Worker) {
	sv := make_simd_vecs('"', '\\', '{', '}', '[', ']', 0xe0, 0, 0x7f)
	if len(w.names) != 1 {
		w.bailed = true
		return
	}
	want := w.names[0]
	want_ptr: [^]u8 = raw_data(want)
	carry := 0
	offset := w.start
	for offset < w.end {
		wantn := min(i64(STREAM_CHUNK - carry), w.end - offset)
		n := posix.pread(w.fd, raw_data(w.buf[carry:]), uint(wantn), posix.off_t(offset))
		if n <= 0 {
			w.bailed = true
			return
		}
		offset += i64(n)
		total := carry + int(n)
		final := offset >= w.end
		limit := total
		if final {
			if total > 0 && w.buf[total - 1] != '\n' {
				if total >= STREAM_CHUNK {
					w.bailed = true
					return
				}
				w.buf[total] = '\n'
				limit = total + 1
			}
		} else {
			for limit > 0 && w.buf[limit - 1] != '\n' {
				limit -= 1
			}
			if limit == 0 {
				if total >= STREAM_CHUNK {
					w.bailed = true
					return
				}
				carry = total
				continue
			}
		}
		if group_chunk_leaf(raw_data(w.buf[:]), limit, want_ptr, len(want), &w.counts, &sv) {
			w.bailed = true
			return
		}
		if !final {
			carry = total - limit
			if carry > 0 {
				copy(w.buf[:carry], w.buf[limit:total])
			}
		}
	}
}

// Single-pass 0-call leaf kernel for par_batched_all MODE_UPDATE&&mul2.
// status: 0 = chunk done (next_pos == limit), 1 = out buffer needs grow at
// next_pos (the line starting there), 2 = bail at next_pos (batch-level
// fallback in par_batched_all handles it). No recursion, no bl calls:
// canonical verification, nested-object verification (1 level) and the
// mul2 decimal doubling are all inline.
update_mul2_chunk_leaf :: proc(buf: [^]u8, limit: int, want: [^]u8, want_len: int, out_ptr: [^]u8, out_cap: int, out_n_ptr: ^int, sv: ^Simd_Vecs) -> (next_pos: int, status: int) #no_bounds_check {
	v_q := sv.q
	v_s := sv.s
	v_d := sv.del
	v_top := sv.top
	v_zero := sv.zero
	w0: u8 = want_len > 0 ? want[0] : u8(0)
	pos := 0
	for pos < limit {
		line_start := pos
		if buf[pos] == '\n' {
			pos += 1
			continue
		}
		if buf[pos] != '{' {
			return line_start, 2
		}
		val_s := -1
		val_e := -1
		keys_off: [16]int
		keys_len: [16]int
		nkeys := 0
		bloom: u64 = 0
		pos += 1
		if pos < limit && buf[pos] == '}' {
			return line_start, 2
		}
		for {
			if pos >= limit || buf[pos] != '"' {
				return line_start, 2
			}
			ks := pos + 1
			j := ks
			for j < limit {
				c := buf[j]
				if c == '"' {
					break
				}
				if c == '\\' || c < 0x20 || c == 0x7f {
					return line_start, 2
				}
				j += 1
			}
			if j >= limit || j + 1 >= limit || buf[j + 1] != ':' {
				return line_start, 2
			}
			klen := j - ks
			k0: u8 = klen > 0 ? buf[ks] : u8(0)
			klast: u8 = klen > 0 ? buf[j - 1] : u8(0)
			bit := u64(1) << ((u64(klen) * 31 + u64(k0) * 17 + u64(klast)) & 63)
			if (bloom & bit) != 0 {
				for t in 0 ..< nkeys {
					if keys_len[t] == klen && raw_bytes_eq(&buf[keys_off[t]], &buf[ks], klen) {
						return line_start, 2 // duplicate key
					}
				}
			}
			if nkeys >= 16 {
				return line_start, 2
			}
			bloom |= bit
			keys_off[nkeys] = ks
			keys_len[nkeys] = klen
			nkeys += 1
			is_want := klen == want_len && (want_len == 0 || buf[ks] == w0) && raw_bytes_eq(&buf[ks], want, want_len)
			v := j + 2
			if v >= limit {
				return line_start, 2
			}
			e := -1
			vc := buf[v]
			if vc == '"' {
				jj := v + 1
				for jj + 16 <= limit {
					vv := intrinsics.unaligned_load((^#simd[16]u8)(&buf[jj]))
					hits := simd.bit_or(simd.bit_or(simd.lanes_eq(vv, v_q), simd.lanes_eq(vv, v_s)), simd.bit_or(simd.lanes_eq(vv, v_d), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero)))
					lo_s, hi_s := hit_masks(hits)
					hit_at := -1
					if lo_s != 0 {
						hit_at = jj + int(intrinsics.count_trailing_zeros(lo_s) >> 3)
					} else if hi_s != 0 {
						hit_at = jj + 8 + int(intrinsics.count_trailing_zeros(hi_s) >> 3)
					}
					if hit_at < 0 {
						jj += 16
						continue
					}
					if buf[hit_at] != '"' {
						return line_start, 2
					}
					e = hit_at + 1
					break
				}
				if e < 0 {
					for jj < limit {
						cc := buf[jj]
						if cc == '"' {
							e = jj + 1
							break
						}
						if cc == '\\' || cc == 0x7f || cc < 0x20 {
							return line_start, 2
						}
						jj += 1
					}
					if e < 0 {
						return line_start, 2
					}
				}
			} else if vc == '{' {
				{
					nkeys2 := 0
					keys2_off: [16]int
					keys2_len: [16]int
					bloom2: u64 = 0
					jj := v + 1
					if jj < limit && buf[jj] == '}' {
						e = jj + 1
					} else {
						for e < 0 {
							if jj >= limit || buf[jj] != '"' {
								return line_start, 2
							}
							ks2 := jj + 1
							j2 := ks2
							for j2 < limit {
								c2 := buf[j2]
								if c2 == '"' {
									break
								}
								if c2 == '\\' || c2 < 0x20 || c2 == 0x7f {
									return line_start, 2
								}
								j2 += 1
							}
							if j2 >= limit || j2 + 1 >= limit || buf[j2 + 1] != ':' {
								return line_start, 2
							}
							klen2 := j2 - ks2
							k02: u8 = klen2 > 0 ? buf[ks2] : u8(0)
							klast2: u8 = klen2 > 0 ? buf[j2 - 1] : u8(0)
							bit2 := u64(1) << ((u64(klen2) * 31 + u64(k02) * 17 + u64(klast2)) & 63)
							if (bloom2 & bit2) != 0 {
								for t2 in 0 ..< nkeys2 {
									if keys2_len[t2] == klen2 && raw_bytes_eq(&buf[keys2_off[t2]], &buf[ks2], klen2) {
										return line_start, 2
									}
								}
							}
							if nkeys2 >= 16 {
								return line_start, 2
							}
							bloom2 |= bit2
							keys2_off[nkeys2] = ks2
							keys2_len[nkeys2] = klen2
							nkeys2 += 1
							v2 := j2 + 2
							if v2 >= limit {
								return line_start, 2
							}
							e2 := -1
							vc2 := buf[v2]
							if vc2 == '"' {
								j3 := v2 + 1
								for j3 + 16 <= limit {
									vv := intrinsics.unaligned_load((^#simd[16]u8)(&buf[j3]))
									hits := simd.bit_or(simd.bit_or(simd.lanes_eq(vv, v_q), simd.lanes_eq(vv, v_s)), simd.bit_or(simd.lanes_eq(vv, v_d), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero)))
									lo_s, hi_s := hit_masks(hits)
									hit_at := -1
									if lo_s != 0 {
										hit_at = j3 + int(intrinsics.count_trailing_zeros(lo_s) >> 3)
									} else if hi_s != 0 {
										hit_at = j3 + 8 + int(intrinsics.count_trailing_zeros(hi_s) >> 3)
									}
									if hit_at < 0 {
										j3 += 16
										continue
									}
									if buf[hit_at] != '"' {
										return line_start, 2
									}
									e2 = hit_at + 1
									break
								}
								if e2 < 0 {
									for j3 < limit {
										cc := buf[j3]
										if cc == '"' {
											e2 = j3 + 1
											break
										}
										if cc == '\\' || cc == 0x7f || cc < 0x20 {
											return line_start, 2
										}
										j3 += 1
									}
									if e2 < 0 {
										return line_start, 2
									}
								}
							} else if vc2 == 't' {
								if !(v2 + 4 <= limit && raw_bytes_eq(&buf[v2], raw_data(string("true")), 4)) {
									return line_start, 2
								}
								e2 = v2 + 4
							} else if vc2 == 'f' {
								if !(v2 + 5 <= limit && raw_bytes_eq(&buf[v2], raw_data(string("false")), 5)) {
									return line_start, 2
								}
								e2 = v2 + 5
							} else if vc2 == 'n' {
								if !(v2 + 4 <= limit && raw_bytes_eq(&buf[v2], raw_data(string("null")), 4)) {
									return line_start, 2
								}
								e2 = v2 + 4
							} else if vc2 == '-' || (vc2 >= '0' && vc2 <= '9') {
								j3 := v2
								if buf[j3] == '-' {
									j3 += 1
								}
								istart := j3
								for j3 < limit && buf[j3] >= '0' && buf[j3] <= '9' {
									j3 += 1
								}
								if j3 == istart {
									return line_start, 2
								}
								if j3 - istart > 1 && buf[istart] == '0' {
									return line_start, 2
								}
								if j3 < limit && buf[j3] == '.' {
									j3 += 1
									fstart := j3
									for j3 < limit && buf[j3] >= '0' && buf[j3] <= '9' {
										j3 += 1
									}
									if j3 == fstart {
										return line_start, 2
									}
								}
								if j3 < limit && (buf[j3] == 'e' || buf[j3] == 'E') {
									return line_start, 2
								}
								e2 = j3
							} else {
								return line_start, 2 // depth >= 2, '[' or junk
							}
							jj = e2
							if jj >= limit {
								return line_start, 2
							}
							if buf[jj] == ',' {
								jj += 1
								continue
							}
							if buf[jj] == '}' {
								e = jj + 1
								break
							}
							return line_start, 2
						}
					}
				}
			} else if vc == 't' {
				if !(v + 4 <= limit && raw_bytes_eq(&buf[v], raw_data(string("true")), 4)) {
					return line_start, 2
				}
				e = v + 4
			} else if vc == 'f' {
				if !(v + 5 <= limit && raw_bytes_eq(&buf[v], raw_data(string("false")), 5)) {
					return line_start, 2
				}
				e = v + 5
			} else if vc == 'n' {
				if !(v + 4 <= limit && raw_bytes_eq(&buf[v], raw_data(string("null")), 4)) {
					return line_start, 2
				}
				e = v + 4
			} else if vc == '-' || (vc >= '0' && vc <= '9') {
				jj := v
				if buf[jj] == '-' {
					jj += 1
				}
				istart := jj
				for jj < limit && buf[jj] >= '0' && buf[jj] <= '9' {
					jj += 1
				}
				if jj == istart {
					return line_start, 2
				}
				if jj - istart > 1 && buf[istart] == '0' {
					return line_start, 2
				}
				if jj < limit && buf[jj] == '.' {
					jj += 1
					fstart := jj
					for jj < limit && buf[jj] >= '0' && buf[jj] <= '9' {
						jj += 1
					}
					if jj == fstart {
						return line_start, 2
					}
				}
				if jj < limit && (buf[jj] == 'e' || buf[jj] == 'E') {
					return line_start, 2
				}
				e = jj
			} else {
				return line_start, 2
			}
			if is_want {
				val_s = v
				val_e = e
			}
			pos = e
			if pos >= limit {
				return line_start, 2
			}
			if buf[pos] == ',' {
				pos += 1
				continue
			}
			if buf[pos] == '}' {
				pos += 1
				break
			}
			return line_start, 2
		}
		if pos >= limit || buf[pos] != '\n' || val_s < 0 {
			return line_start, 2
		}
		line_end := pos + 1
		out_n := out_n_ptr^
		if out_n + (line_end - line_start) + 32 > out_cap {
			return line_start, 1
		}
		// Inline fast_mul2_decimal over buf[val_s:val_e] into mbuf.
		mbuf: [32]u8
		mend := 32
		{
			slen := val_e - val_s
			if slen == 0 || buf[val_s] < '0' || buf[val_s] > '9' {
				return line_start, 2
			}
			if buf[val_s] == '0' && slen > 1 && buf[val_s + 1] != '.' {
				return line_start, 2
			}
			u: u64 = 0
			digits := 0
			frac_digits := 0
			seen_dot := false
			for j in val_s ..< val_e {
				c := buf[j]
				if c == '.' {
					if seen_dot {
						return line_start, 2
					}
					seen_dot = true
					continue
				}
				if c < '0' || c > '9' {
					return line_start, 2
				}
				digits += 1
				if digits > 13 {
					return line_start, 2
				}
				if seen_dot {
					frac_digits += 1
					if frac_digits > 6 {
						return line_start, 2
					}
				}
				u = u * 10 + u64(c - '0')
			}
			if digits == 0 || (seen_dot && frac_digits == 0) {
				return line_start, 2
			}
			frac := frac_digits
			u <<= 1
			for frac > 0 {
				q10 := u / 10
				if u - q10 * 10 != 0 {
					break
				}
				u = q10
				frac -= 1
			}
			if frac == 0 {
				if u == 0 {
					mend -= 1
					mbuf[mend] = '0'
				} else {
					for u > 0 {
						q10 := u / 10
						mend -= 1
						mbuf[mend] = '0' + u8(u - q10 * 10)
						u = q10
					}
				}
			} else {
				for _ in 0 ..< frac {
					q10 := u / 10
					mend -= 1
					mbuf[mend] = '0' + u8(u - q10 * 10)
					u = q10
				}
				mend -= 1
				mbuf[mend] = '.'
				if u == 0 {
					mend -= 1
					mbuf[mend] = '0'
				} else {
					for u > 0 {
						q10 := u / 10
						mend -= 1
						mbuf[mend] = '0' + u8(u - q10 * 10)
						u = q10
					}
				}
			}
		}
		{
			s0 := line_start
			for s0 + 8 <= val_s {
				intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&buf[s0])))
				s0 += 8
				out_n += 8
			}
			for s0 < val_s {
				out_ptr[out_n] = buf[s0]
				s0 += 1
				out_n += 1
			}
		}
		{
			mpos := mend
			for mpos + 8 <= 32 {
				intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&mbuf[mpos])))
				mpos += 8
				out_n += 8
			}
			for mpos < 32 {
				out_ptr[out_n] = mbuf[mpos]
				mpos += 1
				out_n += 1
			}
		}
		{
			s0 := val_e
			for s0 + 8 <= line_end {
				intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&buf[s0])))
				s0 += 8
				out_n += 8
			}
			for s0 < line_end {
				out_ptr[out_n] = buf[s0]
				s0 += 1
				out_n += 1
			}
		}
		out_n_ptr^ = out_n
		pos = line_end
	}
	return limit, 0
}

// Line-aligned pread caller for update_mul2_chunk_leaf (see group caller
// for the chunk/carry pattern). Resumes at next_pos after growing w.out.
update_mul2_process_range :: proc(w: ^Par_Worker) {
	sv := make_simd_vecs('"', '\\', '{', '}', '[', ']', 0xe0, 0, 0x7f)
	if w.root == nil || len(w.root.a.steps) == 0 {
		w.bailed = true
		return
	}
	want := w.root.a.steps[0].name
	want_ptr: [^]u8 = raw_data(want)
	rng := int(w.end - w.start)
	want_cap := rng + rng / 8 + 1024
	if cap(w.out) < want_cap {
		reserve(&w.out, want_cap - len(w.out))
	}
	out_n := len(w.out)
	carry := 0
	offset := w.start
	for offset < w.end {
		wantn := min(i64(STREAM_CHUNK - carry), w.end - offset)
		n := posix.pread(w.fd, raw_data(w.buf[carry:]), uint(wantn), posix.off_t(offset))
		if n <= 0 {
			w.bailed = true
			return
		}
		offset += i64(n)
		total := carry + int(n)
		final := offset >= w.end
		limit := total
		if final {
			if total > 0 && w.buf[total - 1] != '\n' {
				if total >= STREAM_CHUNK {
					w.bailed = true
					return
				}
				w.buf[total] = '\n'
				limit = total + 1
			}
		} else {
			for limit > 0 && w.buf[limit - 1] != '\n' {
				limit -= 1
			}
			if limit == 0 {
				if total >= STREAM_CHUNK {
					w.bailed = true
					return
				}
				carry = total
				continue
			}
		}
		base := 0
		for base < limit {
			next_rel, status := update_mul2_chunk_leaf(&w.buf[base], limit - base, want_ptr, len(want), raw_data(w.out[:]), cap(w.out), &out_n, &sv)
			next_pos := base + next_rel
			if status == 2 {
				w.bailed = true
				return
			}
			base = next_pos
			if status == 1 {
				non_zero_resize(&w.out, out_n)
				reserve(&w.out, cap(w.out) + (64 << 10))
			}
		}
		non_zero_resize(&w.out, out_n)
		if !final {
			carry = total - limit
			if carry > 0 {
				copy(w.buf[:carry], w.buf[limit:total])
			}
		}
	}
}

// Eligibility for the single-pass select leaf kernel: one numeric
// condition step and 1..8 simple (1- or 2-step) outputs.
select_leaf_ok :: proc(sp: ^Select_Plan) -> bool {
	if sp == nil || sp.cond_nsteps != 1 || !sp.cond_is_num || sp.nobj <= 0 || sp.nobj > 8 {
		return false
	}
	for i in 0 ..< sp.nobj {
		if sp.out_nsteps[i] != 1 && sp.out_nsteps[i] != 2 {
			return false
		}
	}
	return true
}

// Single-pass 0-call leaf kernel for par_batched_all MODE_SELECT. Parses
// each complete line in buf[:limit] (limit ends at '\n') once, evaluating
// the numeric condition and recording output spans on the way; rejected
// rows cost no output work. status: 0 = chunk done, 1 = out buffer needs
// grow at next_pos, 2 = bail at next_pos (batch fallback handles it).
select_chunk_leaf :: proc(buf: [^]u8, limit: int, sp: ^Select_Plan, out_ptr: [^]u8, out_cap: int, out_n_ptr: ^int) -> (next_pos: int, status: int) #no_bounds_check {
	v_q: #simd[16]u8 = '"'
	v_s: #simd[16]u8 = '\\'
	v_d: #simd[16]u8 = 0x7f
	v_lb: #simd[16]u8 = '{'
	v_rb: #simd[16]u8 = '}'
	v_lk: #simd[16]u8 = '['
	v_top: #simd[16]u8 = 0xe0
	v_zero: #simd[16]u8 = 0
	cwant_p := raw_data(sp.cwant)
	cwant_len := len(sp.cwant)
	cwant0: u8 = cwant_len > 0 ? cwant_p[0] : u8(0)
	nobj := sp.nobj
	cond_op := sp.cond_op
	cond_num := sp.cond_num
	out_n := out_n_ptr^
	pos := 0
	for pos < limit {
		line_start := pos
		if buf[pos] != '{' {
			return line_start, 2
		}
		out_s: [8]int
		out_e: [8]int
		for i in 0 ..< nobj {
			out_s[i] = -1
			out_e[i] = -1
		}
		cond_seen := false
		cond_keep_now := false
		skipped_after_false := false
		j := pos + 1
		if j < limit && buf[j] == '}' {
			j += 1
		} else {
			for {
				if j >= limit || buf[j] != '"' {
					return line_start, 2
				}
				kstart := j + 1
				k := kstart
				for k < limit {
					c := buf[k]
					if c == '"' {
						break
					}
					if c == '\\' || c < 0x20 || c == 0x7f {
						return line_start, 2
					}
					k += 1
				}
				if k >= limit || k + 1 >= limit || buf[k + 1] != ':' {
					return line_start, 2
				}
				klen := k - kstart
				v := k + 2
				if v >= limit {
					return line_start, 2
				}
				is_cwant := klen == cwant_len && (cwant_len == 0 || buf[kstart] == cwant0) && raw_bytes_eq(&buf[kstart], cwant_p, cwant_len)
				slot: u8 = 255
				if klen > 0 {
					slot = sp.out_lut[buf[kstart]]
				}
				lo_i := 0
				hi_i := 0
				if slot == 255 {
					hi_i = nobj
				} else if slot != 0 {
					lo_i = int(slot) - 1
					hi_i = lo_i + 1
				}
				e := -1
				if is_cwant {
					p := v
					neg := false
					if buf[p] == '-' {
						neg = true
						p += 1
					}
					istart := p
					iv: i64 = 0
					ndig := 0
					for p < limit && buf[p] >= '0' && buf[p] <= '9' {
						if ndig > 0 && buf[istart] == '0' {
							return line_start, 2
						}
						ndig += 1
						if ndig > 18 {
							return line_start, 2
						}
						iv = iv * 10 + i64(buf[p] - '0')
						p += 1
					}
					if ndig == 0 || p >= limit || (buf[p] != ',' && buf[p] != '}') {
						return line_start, 2
					}
					fv := f64(iv)
					if neg {
						fv = -fv
					}
					ccmp := fv < cond_num ? -1 : fv > cond_num ? 1 : 0
					keep_cur := false
					#partial switch cond_op {
					case .Eq:
						keep_cur = ccmp == 0
					case .Ne:
						keep_cur = ccmp != 0
					case .Lt:
						keep_cur = ccmp < 0
					case .Le:
						keep_cur = ccmp <= 0
					case .Gt:
						keep_cur = ccmp > 0
					case .Ge:
						keep_cur = ccmp >= 0
					case:
						keep_cur = false
					}
					e = p
					if skipped_after_false && keep_cur {
						return line_start, 2
					}
					if keep_cur && !skipped_after_false && slot != 0 {
						for i in lo_i ..< hi_i {
							want := sp.out_first[i]
							if len(want) == klen && (klen == 0 || buf[kstart] == want[0]) && raw_bytes_eq(&buf[kstart], raw_data(want), klen) {
								if sp.out_nsteps[i] == 2 {
									return line_start, 2
								}
								out_s[i] = v
								out_e[i] = e
							}
						}
					}
					cond_seen = true
					cond_keep_now = keep_cur
					if !keep_cur {
						skipped_after_false = true
					}
				} else {
					nested_done := false
					if !skipped_after_false && slot != 0 && buf[v] == '{' {
						match2: u8 = 0
						for i in lo_i ..< hi_i {
							if sp.out_nsteps[i] == 2 {
								want := sp.out_first[i]
								if len(want) == klen && (klen == 0 || buf[kstart] == want[0]) && raw_bytes_eq(&buf[kstart], raw_data(want), klen) {
									match2 |= u8(1) << uint(i)
									out_s[i] = -1
									out_e[i] = -1
								}
							}
						}
						if match2 != 0 {
							jj := v + 1
							if jj < limit && buf[jj] == '}' {
								e = jj + 1
							} else {
								for e < 0 {
									if jj >= limit || buf[jj] != '"' {
										return line_start, 2
									}
									ks2 := jj + 1
									j2 := ks2
									for j2 < limit {
										c2 := buf[j2]
										if c2 == '"' {
											break
										}
										if c2 == '\\' || c2 < 0x20 || c2 == 0x7f {
											return line_start, 2
										}
										j2 += 1
									}
									if j2 >= limit || j2 + 1 >= limit || buf[j2 + 1] != ':' {
										return line_start, 2
									}
									klen2 := j2 - ks2
									v2 := j2 + 2
									if v2 >= limit {
										return line_start, 2
									}
									e2 := -1
									vc2 := buf[v2]
									if vc2 == '"' {
										j3 := v2 + 1
										for j3 + 16 <= limit {
											vv := intrinsics.unaligned_load((^#simd[16]u8)(&buf[j3]))
											hits := simd.bit_or(simd.bit_or(simd.lanes_eq(vv, v_q), simd.lanes_eq(vv, v_s)), simd.bit_or(simd.lanes_eq(vv, v_d), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero)))
											lo_s, hi_s := hit_masks(hits)
											hit_at := -1
											if lo_s != 0 {
												hit_at = j3 + int(intrinsics.count_trailing_zeros(lo_s) >> 3)
											} else if hi_s != 0 {
												hit_at = j3 + 8 + int(intrinsics.count_trailing_zeros(hi_s) >> 3)
											}
											if hit_at < 0 {
												j3 += 16
												continue
											}
											if buf[hit_at] != '"' {
												return line_start, 2
											}
											e2 = hit_at + 1
											break
										}
										if e2 < 0 {
											for j3 < limit {
												cc := buf[j3]
												if cc == '"' {
													e2 = j3 + 1
													break
												}
												if cc == '\\' || cc == 0x7f || cc < 0x20 {
													return line_start, 2
												}
												j3 += 1
											}
											if e2 < 0 {
												return line_start, 2
											}
										}
									} else if vc2 == '{' || vc2 == '[' {
										return line_start, 2
									} else if vc2 == 't' {
										if v2 + 4 > limit || buf[v2 + 1] != 'r' || buf[v2 + 2] != 'u' || buf[v2 + 3] != 'e' {
											return line_start, 2
										}
										e2 = v2 + 4
									} else if vc2 == 'f' {
										if v2 + 5 > limit || buf[v2 + 1] != 'a' || buf[v2 + 2] != 'l' || buf[v2 + 3] != 's' || buf[v2 + 4] != 'e' {
											return line_start, 2
										}
										e2 = v2 + 5
									} else if vc2 == 'n' {
										if v2 + 4 > limit || buf[v2 + 1] != 'u' || buf[v2 + 2] != 'l' || buf[v2 + 3] != 'l' {
											return line_start, 2
										}
										e2 = v2 + 4
									} else if (vc2 >= '0' && vc2 <= '9') || vc2 == '-' {
										j3 := v2
										if buf[j3] == '-' {
											j3 += 1
										}
										if j3 >= limit || buf[j3] < '0' || buf[j3] > '9' {
											return line_start, 2
										}
										if buf[j3] == '0' {
											j3 += 1
										} else {
											for j3 < limit && buf[j3] >= '0' && buf[j3] <= '9' {
												j3 += 1
											}
										}
										if j3 < limit && buf[j3] == '.' {
											j3 += 1
											if j3 >= limit || buf[j3] < '0' || buf[j3] > '9' {
												return line_start, 2
											}
											for j3 < limit && buf[j3] >= '0' && buf[j3] <= '9' {
												j3 += 1
											}
										}
										if j3 < limit && (buf[j3] == 'e' || buf[j3] == 'E') {
											return line_start, 2
										}
										if j3 >= limit || (buf[j3] != ',' && buf[j3] != '}') {
											return line_start, 2
										}
										e2 = j3
									} else {
										return line_start, 2
									}
									for i in lo_i ..< hi_i {
										if (match2 & (u8(1) << uint(i))) == 0 {
											continue
										}
										want2 := sp.out_second[i]
										if len(want2) == klen2 && (klen2 == 0 || buf[ks2] == want2[0]) && raw_bytes_eq(&buf[ks2], raw_data(want2), klen2) {
											out_s[i] = v2
											out_e[i] = e2
										}
									}
									jj = e2
									if jj >= limit {
										return line_start, 2
									}
									if buf[jj] == ',' {
										jj += 1
										continue
									}
									if buf[jj] == '}' {
										e = jj + 1
										break
									}
									return line_start, 2
								}
							}
							for i in lo_i ..< hi_i {
								if sp.out_nsteps[i] == 1 {
									want := sp.out_first[i]
									if len(want) == klen && (klen == 0 || buf[kstart] == want[0]) && raw_bytes_eq(&buf[kstart], raw_data(want), klen) {
										out_s[i] = v
										out_e[i] = e
									}
								}
							}
							nested_done = true
						}
					}
					if !nested_done {
						vc := buf[v]
						if vc == '"' {
							jj := v + 1
							for jj + 16 <= limit {
								vv := intrinsics.unaligned_load((^#simd[16]u8)(&buf[jj]))
								hits := simd.bit_or(simd.bit_or(simd.lanes_eq(vv, v_q), simd.lanes_eq(vv, v_s)), simd.bit_or(simd.lanes_eq(vv, v_d), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero)))
								lo_s, hi_s := hit_masks(hits)
								hit_at := -1
								if lo_s != 0 {
									hit_at = jj + int(intrinsics.count_trailing_zeros(lo_s) >> 3)
								} else if hi_s != 0 {
									hit_at = jj + 8 + int(intrinsics.count_trailing_zeros(hi_s) >> 3)
								}
								if hit_at < 0 {
									jj += 16
									continue
								}
								if buf[hit_at] != '"' {
									return line_start, 2
								}
								e = hit_at + 1
								break
							}
							if e < 0 {
								for jj < limit {
									cc := buf[jj]
									if cc == '"' {
										e = jj + 1
										break
									}
									if cc == '\\' || cc == 0x7f || cc < 0x20 {
										return line_start, 2
									}
									jj += 1
								}
								if e < 0 {
									return line_start, 2
								}
							}
						} else if vc == '{' {
							e2 := -1
							depth := 0
							in_str := false
							jj := v
							for jj + 16 <= limit && e2 < 0 {
								vv := intrinsics.unaligned_load((^#simd[16]u8)(&buf[jj]))
								bs_f := simd.bit_or(simd.lanes_eq(vv, v_s), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero))
								if simd.reduce_or(bs_f) == 0 {
									q_lo, q_hi := hit_masks(simd.lanes_eq(vv, v_q))
									s_lo := q_lo
									s_lo ~= s_lo << 8
									s_lo ~= s_lo << 16
									s_lo ~= s_lo << 32
									if in_str {
										s_lo ~= 0x8080808080808080
									}
									in_str = (s_lo >> 63) != 0
									s_hi := q_hi
									s_hi ~= s_hi << 8
									s_hi ~= s_hi << 16
									s_hi ~= s_hi << 32
									if in_str {
										s_hi ~= 0x8080808080808080
									}
									in_str = (s_hi >> 63) != 0
									lb_lo, lb_hi := hit_masks(simd.lanes_eq(vv, v_lb))
									rb_lo, rb_hi := hit_masks(simd.lanes_eq(vv, v_rb))
									lk_lo, lk_hi := hit_masks(simd.lanes_eq(vv, v_lk))
									lb_lo &~= s_lo
									lb_hi &~= s_hi
									rb_lo &~= s_lo
									rb_hi &~= s_hi
									lk_lo &~= s_lo
									lk_hi &~= s_hi
									if (lb_lo | lb_hi | rb_lo | rb_hi | lk_lo | lk_hi) == 0 {
										jj += 16
										continue
									}
									for half in 0 ..< 2 {
										if e2 >= 0 {
											break
										}
										m := half == 0 ? (lb_lo | rb_lo | lk_lo) : (lb_hi | rb_hi | lk_hi)
										lb := half == 0 ? lb_lo : lb_hi
										lk := half == 0 ? lk_lo : lk_hi
										for m != 0 {
											shift := intrinsics.count_trailing_zeros(m)
											bit := u64(1) << shift
											m &= m - 1
											if (lk & bit) != 0 {
												return line_start, 2
											}
											if (lb & bit) != 0 {
												depth += 1
											} else {
												depth -= 1
												if depth == 0 {
													e2 = jj + half * 8 + int(shift >> 3) + 1
													break
												}
												if depth < 0 {
													return line_start, 2
												}
											}
										}
									}
									jj += 16
									continue
								}
								hits := simd.bit_or(
									simd.bit_or(simd.lanes_eq(vv, v_q), simd.lanes_eq(vv, v_s)),
									simd.bit_or(
										simd.bit_or(simd.lanes_eq(vv, v_lb), simd.lanes_eq(vv, v_rb)),
										simd.bit_or(simd.lanes_eq(vv, v_lk), simd.lanes_eq(simd.bit_and(vv, v_top), v_zero)),
									),
								)
								lo_f, hi_f := hit_masks(hits)
								for half in 0 ..< 2 {
									if e2 >= 0 {
										break
									}
									m := half == 0 ? lo_f : hi_f
									for m != 0 {
										pp := jj + half * 8 + int(intrinsics.count_trailing_zeros(m) >> 3)
										m &= m - 1
										cc := buf[pp]
										if cc == '\\' || cc < 0x20 {
											return line_start, 2
										}
										if cc == '"' {
											in_str = !in_str
										} else if !in_str {
											if cc == '{' {
												depth += 1
											} else if cc == '[' {
												return line_start, 2
											} else if cc == '}' {
												depth -= 1
												if depth == 0 {
													e2 = pp + 1
													break
												}
												if depth < 0 {
													return line_start, 2
												}
											}
										}
									}
								}
								jj += 16
							}
							if e2 < 0 {
								for jj < limit {
									cc := buf[jj]
									if cc == '\\' || cc < 0x20 || cc == 0x7f {
										return line_start, 2
									}
									if cc == '"' {
										in_str = !in_str
									} else if !in_str {
										if cc == '{' {
											depth += 1
										} else if cc == '[' {
											return line_start, 2
										} else if cc == '}' {
											depth -= 1
											if depth == 0 {
												e2 = jj + 1
												break
											}
											if depth < 0 {
												return line_start, 2
											}
										}
									}
									jj += 1
								}
							}
							if e2 < 0 {
								return line_start, 2
							}
							canon_s: bool = true
							vend_s, vok_s := skip_value(buf[:limit], v, &canon_s)
							if !vok_s || vend_s != e2 {
								return line_start, 2
							}
							e = e2
						} else if vc == '[' {
							return line_start, 2
						} else if vc == 't' {
							if v + 4 > limit || buf[v + 1] != 'r' || buf[v + 2] != 'u' || buf[v + 3] != 'e' {
								return line_start, 2
							}
							e = v + 4
						} else if vc == 'f' {
							if v + 5 > limit || buf[v + 1] != 'a' || buf[v + 2] != 'l' || buf[v + 3] != 's' || buf[v + 4] != 'e' {
								return line_start, 2
							}
							e = v + 5
						} else if vc == 'n' {
							if v + 4 > limit || buf[v + 1] != 'u' || buf[v + 2] != 'l' || buf[v + 3] != 'l' {
								return line_start, 2
							}
							e = v + 4
						} else if (vc >= '0' && vc <= '9') || vc == '-' {
							jj := v
							if buf[jj] == '-' {
								jj += 1
							}
							if jj >= limit || buf[jj] < '0' || buf[jj] > '9' {
								return line_start, 2
							}
							if buf[jj] == '0' {
								jj += 1
							} else {
								for jj < limit && buf[jj] >= '0' && buf[jj] <= '9' {
									jj += 1
								}
							}
							if jj < limit && buf[jj] == '.' {
								jj += 1
								if jj >= limit || buf[jj] < '0' || buf[jj] > '9' {
									return line_start, 2
								}
								for jj < limit && buf[jj] >= '0' && buf[jj] <= '9' {
									jj += 1
								}
							}
							if jj < limit && (buf[jj] == 'e' || buf[jj] == 'E') {
								return line_start, 2
							}
							if jj >= limit || (buf[jj] != ',' && buf[jj] != '}') {
								return line_start, 2
							}
							e = jj
						} else {
							return line_start, 2
						}
						if !skipped_after_false && slot != 0 {
							for i in lo_i ..< hi_i {
								want := sp.out_first[i]
								if len(want) == klen && (klen == 0 || buf[kstart] == want[0]) && raw_bytes_eq(&buf[kstart], raw_data(want), klen) {
									if sp.out_nsteps[i] == 2 || vc == '{' {
										return line_start, 2
									}
									out_s[i] = v
									out_e[i] = e
								}
							}
						}
					}
				}
				j = e
				if j >= limit {
					return line_start, 2
				}
				if buf[j] == ',' {
					j += 1
					continue
				}
				if buf[j] == '}' {
					j += 1
					break
				}
				return line_start, 2
			}
		}
		if j >= limit || buf[j] != '\n' {
			return line_start, 2
		}
		if !cond_seen {
			return line_start, 2
		}
		if !cond_keep_now {
			pos = j + 1
			continue
		}
		est := 2
		for i in 0 ..< nobj {
			est += len(sp.prefixes[i]) + (out_s[i] >= 0 ? out_e[i] - out_s[i] : 4)
		}
		if out_n + est > out_cap {
			out_n_ptr^ = out_n
			return line_start, 1
		}
		for i in 0 ..< nobj {
			pp := raw_data(sp.prefixes[i])
			plen := len(sp.prefixes[i])
			q := 0
			for q + 8 <= plen {
				intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&pp[q])))
				q += 8
				out_n += 8
			}
			for q < plen {
				out_ptr[out_n] = pp[q]
				q += 1
				out_n += 1
			}
			if out_s[i] >= 0 {
				s0 := out_s[i]
				for s0 + 8 <= out_e[i] {
					intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&buf[s0])))
					s0 += 8
					out_n += 8
				}
				for s0 < out_e[i] {
					out_ptr[out_n] = buf[s0]
					s0 += 1
					out_n += 1
				}
			} else {
				out_ptr[out_n] = 'n'
				out_n += 1
				out_ptr[out_n] = 'u'
				out_n += 1
				out_ptr[out_n] = 'l'
				out_n += 1
				out_ptr[out_n] = 'l'
				out_n += 1
			}
		}
		out_ptr[out_n] = '}'
		out_n += 1
		out_ptr[out_n] = '\n'
		out_n += 1
		pos = j + 1
	}
	out_n_ptr^ = out_n
	return limit, 0
}

// Line-aligned pread caller for select_chunk_leaf (see the mul2 caller
// for the chunk/carry pattern). Resumes at next_pos after growing w.out.
select_process_range :: proc(w: ^Par_Worker) {
	want_cap := int(w.end - w.start) / 2 + 1024
	if cap(w.out) < want_cap {
		reserve(&w.out, want_cap - len(w.out))
	}
	out_n := len(w.out)
	carry := 0
	offset := w.start
	for offset < w.end {
		wantn := min(i64(STREAM_CHUNK - carry), w.end - offset)
		n := posix.pread(w.fd, raw_data(w.buf[carry:]), uint(wantn), posix.off_t(offset))
		if n <= 0 {
			w.bailed = true
			return
		}
		offset += i64(n)
		total := carry + int(n)
		final := offset >= w.end
		limit := total
		if final {
			if total > 0 && w.buf[total - 1] != '\n' {
				if total >= STREAM_CHUNK {
					w.bailed = true
					return
				}
				w.buf[total] = '\n'
				limit = total + 1
			}
		} else {
			for limit > 0 && w.buf[limit - 1] != '\n' {
				limit -= 1
			}
			if limit == 0 {
				if total >= STREAM_CHUNK {
					w.bailed = true
					return
				}
				carry = total
				continue
			}
		}
		base := 0
		for base < limit {
			next_rel, status := select_chunk_leaf(&w.buf[base], limit - base, w.sp, raw_data(w.out[:]), cap(w.out), &out_n)
			next_pos := base + next_rel
			if status == 2 {
				w.bailed = true
				return
			}
			base = next_pos
			if status == 1 {
				non_zero_resize(&w.out, out_n)
				reserve(&w.out, cap(w.out) + (64 << 10))
			}
		}
		non_zero_resize(&w.out, out_n)
		if !final {
			carry = total - limit
			if carry > 0 {
				copy(w.buf[:carry], w.buf[limit:total])
			}
		}
	}
}

par_thread :: proc(data: rawptr) {
	w := cast(^Par_Worker)data
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
	sh := w.shared
	for {
		sync.mutex_lock(&sh.mutex)
		for !sh.shutdown && sh.generation == w.seen_gen {
			sync.cond_wait(&sh.cond, &sh.mutex)
		}
		if sh.shutdown {
			sync.mutex_unlock(&sh.mutex)
			return
		}
		w.seen_gen = sh.generation
		sync.mutex_unlock(&sh.mutex)
		par_process_range(w)
		sync.mutex_lock(&sh.mutex)
		sh.done_count += 1
		if sh.done_count == 3 {
			sync.cond_signal(&sh.done_cond)
		}
		sync.mutex_unlock(&sh.mutex)
	}
}

count_thread :: proc(data: rawptr) {
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
	count_process_range(cast(^Par_Worker)data)
}

group_thread :: proc(data: rawptr) {
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
	group_process_range(cast(^Par_Worker)data)
}

// One-shot 4-way count over [0, size). ok=false means fall back to 1T.
par_count_all :: proc(fd: posix.FD, size: i64) -> (total: int, ok: bool) {
	starts: [4]i64
	ends: [4]i64
	k := split_ndjson_ranges(c.int(fd), size, 4, starts[:], ends[:])
	if k == 0 {
		return 0, false
	}
	workers := make([]Par_Worker, 4)
	defer delete(workers)
	for i in 0 ..< k {
		workers[i].fd = fd
		workers[i].mode = MODE_COUNT
		workers[i].start = starts[i]
		workers[i].end = ends[i]
	}
	threads: [3]^thread.Thread
	nspawn := 0
	for i in 1 ..< k {
		threads[nspawn] = thread.create_and_start_with_data(rawptr(&workers[i]), count_thread)
		nspawn += 1
	}
	count_process_range(&workers[0])
	for i in 0 ..< nspawn {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	for i in 0 ..< k {
		if workers[i].bailed {
			return 0, false
		}
	}
	for i in 0 ..< k {
		total += workers[i].count
	}
	return total, true
}

// One-shot 4-way group count. Merges into out_counts/out_zero on success.
par_group_all :: proc(fd: posix.FD, size: i64, names: []string, out_counts: ^[1024]i64, out_zero: ^string) -> bool {
	starts: [4]i64
	ends: [4]i64
	k := split_ndjson_ranges(c.int(fd), size, 4, starts[:], ends[:])
	if k == 0 {
		return false
	}
	workers := make([]Par_Worker, 4)
	defer delete(workers)
	for i in 0 ..< k {
		workers[i].fd = fd
		workers[i].names = names
		workers[i].start = starts[i]
		workers[i].end = ends[i]
	}
	threads: [3]^thread.Thread
	nspawn := 0
	for i in 1 ..< k {
		threads[nspawn] = thread.create_and_start_with_data(rawptr(&workers[i]), group_thread)
		nspawn += 1
	}
	group_process_range(&workers[0])
	for i in 0 ..< nspawn {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	for i in 0 ..< k {
		if workers[i].bailed {
			return false
		}
	}
	for i in 0 ..< k {
		for b in 0 ..< 1024 {
			out_counts[b] += workers[i].counts[b]
		}
	}
	return true
}

// Batched 4-way select/update. handled=false yields the byte offset where the
// 1T path resumes; earlier sub-ranges were already flushed in order.
par_batched_all :: proc(fd: posix.FD, size: i64, mode: int, sp: ^Select_Plan, root: ^Node, mul2: bool) -> (handled: bool, at: i64) {
	workers := make([]Par_Worker, 4)
	defer { for i in 0 ..< 4 { delete(workers[i].line); delete(workers[i].out) }; delete(workers) }
	shared := new(Batch_Shared)
	defer free(shared)
	for i in 0 ..< 4 {
		workers[i].fd = fd
		workers[i].shared = shared
		workers[i].mode = mode
		workers[i].sp = sp
		workers[i].root = root
		workers[i].mul2 = mul2
	}
	threads: [3]^thread.Thread
	for i in 1 ..< 4 {
		threads[i - 1] = thread.create_and_start_with_data(rawptr(&workers[i]), par_thread)
	}
	defer {
		sync.mutex_lock(&shared.mutex)
		shared.shutdown = true
		sync.cond_broadcast(&shared.cond)
		sync.mutex_unlock(&shared.mutex)
		for i in 0 ..< 3 {
			thread.join(threads[i])
			thread.destroy(threads[i])
		}
	}
	flush()
	batch_start: i64 = 0
	sub_s: [4]i64
	sub_e: [4]i64
	for batch_start < size {
		batch_step := i64(1 << 20) if mode == MODE_UPDATE else i64(2 << 20)
		batch_end := min(size, batch_start + batch_step)
		if batch_end < size {
			batch_end = align_after_newline(fd, batch_end, size)
		}
		nsub := split_ranges_in(fd, batch_start, batch_end, 4, sub_s[:], sub_e[:])
		for t in 0 ..< 4 {
			if t < nsub {
				workers[t].start = sub_s[t]
				workers[t].end = sub_e[t]
			} else {
				workers[t].start = batch_end
				workers[t].end = batch_end
			}
			workers[t].bailed = false
		}
		sync.mutex_lock(&shared.mutex)
		shared.generation += 1
		shared.done_count = 0
		sync.cond_broadcast(&shared.cond)
		sync.mutex_unlock(&shared.mutex)
		par_process_range(&workers[0])
		sync.mutex_lock(&shared.mutex)
		for shared.done_count < 3 {
			sync.cond_wait(&shared.done_cond, &shared.mutex)
		}
		sync.mutex_unlock(&shared.mutex)
		first_bailed := -1
		for t in 0 ..< 4 {
			if t < nsub && workers[t].bailed {
				first_bailed = t
				break
			}
		}
		if first_bailed >= 0 {
			for t in 0 ..< first_bailed {
				write_fd(posix.FD(posix.STDOUT_FILENO), workers[t].out[:])
			}
			return false, sub_s[first_bailed]
		}
		for t in 0 ..< 4 {
			write_fd(posix.FD(posix.STDOUT_FILENO), workers[t].out[:])
			clear(&workers[t].out)
		}
		batch_start = batch_end
	}
	return true, size
}

plan_count :: proc(s: ^Stream) {
	if psize, pok := can_parallel_stream(s); pok {
		if total, ok4 := par_count_all(s.fd, psize); ok4 {
			write_number(f64(total))
			put("\n")
			return
		}
		posix.lseek(s.fd, 0, .SET)
	}
	sv := make_simd_vecs('"', '\\', '{', '}', '[', ']', 0xe0, 0, 0x7f)
	count := 0
	if s.whole {
		last := 0
		bail := count_scan_chunk(s.data, true, &count, &last, &sv)
		if bail >= 0 {
			s.pos = bail
			for {
				_ = next_record(s, nil, nil, .Count) or_break
				count += 1
			}
		}
		write_number(f64(count))
		put("\n")
		return
	}
	carry := 0
	for {
		n := stream_read(s.fd, stream_buf[carry:STREAM_CHUNK])
		total := carry + n
		if total == 0 {
			break
		}
		final := n == 0
		last := 0
		bail := count_scan_chunk(stream_buf[:total], final, &count, &last, &sv)
		if bail >= 0 {
			count_rest_whole(s, stream_buf[bail:total], &count)
			break
		}
		if final {
			break
		}
		if total - last >= STREAM_CHUNK {
			count_rest_whole(s, stream_buf[last:total], &count)
			break
		}
		carry = total - last
		if carry > 0 {
			copy(stream_buf[:carry], stream_buf[last:total])
		}
	}
	write_number(f64(count))
	put("\n")
}

// select(.a.b <cmp> literal) | {k: .path, ...}
match_select :: proc(root: ^Node) -> bool {
	if root.op != .Pipe || root.a.op != .Select || root.b.op != .Object {
		return false
	}
	cond := root.a.a
	#partial switch cond.op {
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
	case: return false
	}
	if !field_path(cond.a) || cond.b.op != .Literal {
		return false
	}
	for c, i in root.b.list {
		if !field_path(c) {
			return false
		}
		for j in 0 ..< i {
			if key_equal(root.b.keys[i], root.b.keys[j]) {
				return false
			}
		}
	}
	return len(root.b.list) <= 32
}

// Predicate over a scalar span. known=false defers to the general path.
eval_cond_span :: #force_no_inline proc(span: string, cond: ^Node) -> (known, keep: bool) {
	if span != "" && (span[0] == '{' || span[0] == '[') {
		return false, false
	}
	lit := cond.b.lit
	c := 0
	computed := false
	if lit.kind == .Number && span != "" && (span[0] == '-' || (span[0] >= '0' && span[0] <= '9')) {
		if n, okp := parse_decimal(span); okp {
			c = n < lit.num ? -1 : n > lit.num ? 1 : 0
			computed = true
		}
	}
	if !computed {
		lhs, ok := scalar(span)
		if !ok {
			return false, false
		}
		c = compare(lhs, lit)
	}
	#partial switch cond.op {
	case .Eq: keep = c == 0
	case .Ne: keep = c != 0
	case .Lt: keep = c < 0
	case .Le: keep = c <= 0
	case .Gt: keep = c > 0
	case .Ge: keep = c >= 0
	}
	return true, keep
}

// Compact nested object: last span of `want` inside d[start..], or s=-1 when
// absent. obj_end is the index just past the nested object's closing brace.
// ok=false defers the whole record to the validating path.
scan_nested_span :: proc(d: []u8, start: int, want: string) -> (s, e, obj_end: int, ok: bool) #no_bounds_check {
	s = -1
	j := start + 1
	if j < len(d) && d[j] == '}' {
		return -1, -1, j + 1, true
	}
	for {
		if j >= len(d) || d[j] != '"' {
			return -1, -1, -1, false
		}
		k := fast_skip_str(d, j, true)
		if k < 0 || k >= len(d) || d[k] != ':' {
			return -1, -1, -1, false
		}
		key := string(d[j + 1:k - 1])
		v := k + 1
		e2 := fast_skip_val(d, v, false)
		if e2 < 0 {
			return -1, -1, -1, false
		}
		if len(key) == len(want) && (len(key) == 0 || key[0] == want[0]) && raw_bytes_eq(raw_data(key), raw_data(want), len(key)) {
			s, e = v, e2
		}
		j = e2
		if j >= len(d) {
			return -1, -1, -1, false
		}
		if d[j] == '}' {
			return s, e, j + 1, true
		}
		if d[j] != ',' {
			return -1, -1, -1, false
		}
		j += 1
	}
}

valid_json_number :: proc(s: string) -> bool {
	i := 0
	if i < len(s) && s[i] == '-' {
		i += 1
	}
	if i >= len(s) {
		return false
	}
	if s[i] == '0' {
		i += 1
		if i < len(s) && s[i] >= '0' && s[i] <= '9' {
			return false
		}
	} else if s[i] >= '1' && s[i] <= '9' {
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i += 1
		}
	} else {
		return false
	}
	if i < len(s) && s[i] == '.' {
		i += 1
		start := i
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i += 1
		}
		if i == start {
			return false
		}
	}
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		i += 1
		if i < len(s) && (s[i] == '+' || s[i] == '-') {
			i += 1
		}
		start := i
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i += 1
		}
		if i == start {
			return false
		}
	}
	return i == len(s)
}

// Spans write_span would emit verbatim (plain strings and literal tokens).
direct_span_ok :: proc(span: string) -> bool {
	if span == "" {
		return true
	}
	switch span[0] {
	case '"':
		for i in 1 ..< len(span) {
			if span[i] == '\\' || span[i] == 0x7f || span[i] < 0x20 {
				return false
			}
		}
		return true
	case '{', '[':
		return false
	case 't':
		return span == "true"
	case 'f':
		return span == "false"
	case 'n':
		return span == "null"
	case:
		return valid_json_number(span)
	}
}

// Precomputed select plan: everything select_try needs per record, hoisted
// out of the per-record path in plan_select.
Select_Plan :: struct {
	cond:         ^Node,
	cond_op:      Op,
	cond_is_num:  bool,
	cond_num:     f64,
	cwant:        string,
	cond_nsteps:  int,
	cond_second:  string,
	nobj:         int,
	prefixes:     []string,
	out_first:    [32]string,
	out_lut:      [256]u8,
	out_second:   [32]string,
	out_nsteps:   [32]int,
	out_rest:     [32][]Step,
}

apply_cmp :: #force_inline proc(op: Op, c: int) -> bool {
	#partial switch op {
	case .Eq: return c == 0
	case .Ne: return c != 0
	case .Lt: return c < 0
	case .Le: return c <= 0
	case .Gt: return c > 0
	case .Ge: return c >= 0
	}
	return false
}

// Predicate over a scalar span. The common case (numeric literal and an
// integer span) is compared inline; everything else defers to eval_cond_span.
cond_keep :: #force_inline proc(sp: ^Select_Plan, span: string) -> (known, keep: bool) {
	if sp.cond_is_num && span != "" && (span[0] == '-' || (span[0] >= '0' && span[0] <= '9')) {
		j := span[0] == '-' ? 1 : 0
		if j < len(span) {
			n: i64 = 0
			is_int := true
			istart := j
			ndig := 0
			for ; j < len(span); j += 1 {
				c := span[j]
				if c < '0' || c > '9' {
					is_int = false
					break
				}
				if ndig > 0 && span[istart] == '0' {
					return false, false
				}
				ndig += 1
				if ndig > 18 {
					return eval_cond_span(span, sp.cond)
				}
				n = n * 10 + i64(c - '0')
			}
			if is_int {
				v := f64(n)
				if span[0] == '-' {
					v = -v
				}
				c := v < sp.cond_num ? -1 : v > sp.cond_num ? 1 : 0
				return true, apply_cmp(sp.cond_op, c)
			}
		}
	}
	return eval_cond_span(span, sp.cond)
}

span_has_sci :: proc(span: string) -> bool {
	if span == "" {
		return false
	}
	c := span[0]
	if !(c == '-' || (c >= '0' && c <= '9')) {
		return false
	}
	return strings.index_byte(span, 'e') >= 0 || strings.index_byte(span, 'E') >= 0
}

// Cold emit tail of select_try, kept out of the hot scan so the scan stays
// small. Returns false (nothing written) when a span is not direct-emit safe.
select_emit :: #force_no_inline proc(sp: ^Select_Plan, found: []string) -> bool {
	for i in 0 ..< sp.nobj {
		if !direct_span_ok(found[i]) {
			return false
		}
	}
	sci := false
	for i in 0 ..< sp.nobj {
		if span_has_sci(found[i]) {
			sci = true
			break
		}
	}
	if sci {
		for i in 0 ..< sp.nobj {
			put(sp.prefixes[i])
			if found[i] == "" {
				put("null")
			} else if span_has_sci(found[i]) {
				put_raw_number(found[i])
			} else {
				put(found[i])
			}
		}
		put("}\n")
		return true
	}
	est := 2
	for i in 0 ..< sp.nobj {
		est += len(sp.prefixes[i]) + (found[i] == "" ? 4 : len(found[i]))
	}
	if est > len(out_buf) - out_len {
		flush()
		if est > len(out_buf) {
			for i in 0 ..< sp.nobj {
				put(sp.prefixes[i])
				put(found[i] == "" ? "null" : found[i])
			}
			put("}\n")
			return true
		}
	}
	for i in 0 ..< sp.nobj {
		copy(out_buf[out_len:], sp.prefixes[i])
		out_len += len(sp.prefixes[i])
		span := found[i] == "" ? "null" : found[i]
		copy(out_buf[out_len:], span)
		out_len += len(span)
	}
	copy(out_buf[out_len:], "}\n")
	out_len += 2
	return true
}

// Worker-safe twin of select_emit: appends to a per-worker dynamic buffer.
select_emit_dyn :: #force_no_inline proc(sp: ^Select_Plan, found: []string, out: ^[dynamic]u8) -> bool {
	for i in 0 ..< sp.nobj {
		if !direct_span_ok(found[i]) {
			return false
		}
	}
	for i in 0 ..< sp.nobj {
		append(out, ..transmute([]u8)sp.prefixes[i])
		if found[i] != "" && span_has_sci(found[i]) {
			append(out, ..transmute([]u8)format_raw_number(found[i]))
		} else {
			append(out, ..transmute([]u8)(found[i] == "" ? "null" : found[i]))
		}
	}
	append(out, '}', '\n')
	return true
}

// Single-pass compact scan for plan_select. handled=false means the caller
// must redo this record through the validating path; nothing is emitted then.
select_try :: proc(d: []u8, sp: ^Select_Plan, sel: ^Select_Scratch, out: ^[dynamic]u8) -> bool #no_bounds_check {
	p := raw_data(d)
	if len(d) == 0 || p[0] != '{' || sp.cond_nsteps == 0 {
		return false
	}
	for i in 0 ..< sp.nobj {
		if sp.out_nsteps[i] == 0 {
			return false
		}
	}
	nobj := sp.nobj
	for i in 0 ..< nobj {
		sel.found[i] = ""
		sel.top[i] = ""
		sel.have[i] = false
		sel.def[i] = false
	}
	cond_top := ""
	cond_span := ""
	cond_set := false
	cond_resolved := false
	cond_known := false
	cond_keep_now := false
	skipped_after_false := false
	cwant := sp.cwant
	cwant_len := len(cwant)
	cwant0: u8 = cwant_len > 0 ? cwant[0] : 0
	nest_v := -1
	nest_want := ""
	nest_s := -1
	nest_e := -1
	j := 1
	if j < len(d) && p[j] == '}' {
		j += 1
	} else {
		for {
			if j >= len(d) || p[j] != '"' {
				return false
			}
			k := fast_skip_key(d, j)
			if k < 0 || k >= len(d) || p[k] != ':' {
				return false
			}
			key := string(d[j + 1:k - 1])
			v := k + 1
			e := -1
			if skipped_after_false && v < len(d) && p[v] == '{' && !(len(key) == cwant_len && raw_bytes_eq(raw_data(key), raw_data(cwant), len(key))) {
				e = fast_skip_val(d, v, false)
			} else {
				e = fast_skip_val(d, v, false)
			}
			if e < 0 {
				return false
			}
			if cwant_len == len(key) && (len(key) == 0 || key[0] == cwant0) && raw_bytes_eq(raw_data(key), raw_data(cwant), len(key)) {
				val := string(d[v:e])
				cond_set = true
				cond_top = val
				cond_resolved = false
				cond_known = false
				if sp.cond_nsteps == 1 {
					cond_span = val
					cond_resolved = true
				} else if sp.cond_nsteps == 2 {
					if len(val) == 0 || val[0] != '{' {
						return false
					}
					if v == nest_v && sp.cond_second == nest_want {
						cond_span = nest_s >= 0 ? string(d[nest_s:nest_e]) : ""
					} else {
						ns, ne, _, nok := scan_nested_span(d, v, sp.cond_second)
						if !nok {
							return false
						}
						nest_v, nest_want, nest_s, nest_e = v, sp.cond_second, ns, ne
						cond_span = ns >= 0 ? string(d[ns:ne]) : ""
					}
					cond_resolved = true
				}
				if cond_resolved {
					cond_known, cond_keep_now = cond_keep(sp, cond_span)
					if skipped_after_false && (!cond_known || cond_keep_now) {
						return false
					}
				} else if skipped_after_false {
					return false
				}
			}
			if cond_known && !cond_keep_now {
				skipped_after_false = true
			} else {
				val := string(d[v:e])
				slot: u8 = 255
				if len(key) > 0 {
					slot = sp.out_lut[key[0]]
				}
				lo_i := slot == 255 ? 0 : int(slot) - 1
				hi_i := slot == 255 ? nobj : lo_i + 1
				if slot != 0 {
					for i in lo_i ..< hi_i {
						want := sp.out_first[i]
						if len(want) != len(key) || !(len(key) == 0 || key[0] == want[0]) || !raw_bytes_eq(raw_data(key), raw_data(want), len(key)) {
							continue
						}
						if sp.out_nsteps[i] == 1 {
							sel.found[i] = val
							sel.have[i] = true
							sel.def[i] = false
						} else if sp.out_nsteps[i] == 2 {
							if len(val) == 0 || val[0] != '{' {
								return false
							}
							if v == nest_v && sp.out_second[i] == nest_want {
								sel.found[i] = nest_s >= 0 ? string(d[nest_s:nest_e]) : ""
							} else {
								ns, ne, _, nok := scan_nested_span(d, v, sp.out_second[i])
								if !nok {
									return false
								}
								nest_v, nest_want, nest_s, nest_e = v, sp.out_second[i], ns, ne
								sel.found[i] = ns >= 0 ? string(d[ns:ne]) : ""
							}
							sel.have[i] = true
							sel.def[i] = false
						} else {
							sel.top[i] = val
							sel.def[i] = true
							sel.have[i] = false
						}
					}
				}
			}
			j = e
			if j >= len(d) {
				return false
			}
			if p[j] == '}' {
				j += 1
				break
			}
			if p[j] != ',' {
				return false
			}
			j += 1
		}
	}
	if j != len(d) {
		return false
	}
	if !cond_set {
		cond_span = ""
		cond_resolved = true
		cond_known = false
	}
	if !cond_resolved {
		lv, ok := lookup(cond_top, sp.cond.a.steps[1:])
		if !ok {
			return false
		}
		cond_span = lv
		cond_resolved = true
		cond_known = false
	}
	known, keep := cond_known, cond_keep_now
	if !known {
		known, keep = cond_keep(sp, cond_span)
	}
	if !known {
		return false
	}
	if !keep {
		return true
	}
	for i in 0 ..< nobj {
		if !sel.have[i] && sel.def[i] {
			lv, ok := lookup(sel.top[i], sp.out_rest[i])
			if !ok {
				return false
			}
			sel.found[i] = lv
			sel.have[i] = true
			sel.def[i] = false
		}
	}
	if out != nil {
		return select_emit_dyn(sp, sel.found[:nobj], out)
	}
	return select_emit(sp, sel.found[:nobj])
}

plan_select :: proc(s: ^Stream, root: ^Node) {
	cond := root.a.a
	obj := root.b
	names, spans: [33]string
	names[0] = first_name(cond.a.steps[:])
	for p, i in obj.list {
		names[i + 1] = first_name(p.steps[:])
	}
	n := len(obj.list) + 1
	// Static emit prefixes: "{" or "," + quoted key + ":" per output field.
	prefix_buf: [1024]u8
	prefixes: [32]string
	prefixes_ok := true
	{
		at := 0
		for key, i in obj.keys {
			if i >= len(prefixes) {
				prefixes_ok = false
				break
			}
			if at + 1 + len(key) + 1 > len(prefix_buf) {
				prefixes_ok = false
				break
			}
			for ci in 0 ..< len(key) {
				if key[ci] == '\\' || key[ci] == 0x7f {
					prefixes_ok = false
					break
				}
			}
			if !prefixes_ok {
				break
			}
			start := at
			prefix_buf[at] = i == 0 ? '{' : ','
			at += 1
			copy(prefix_buf[at:], key)
			at += len(key)
			prefix_buf[at] = ':'
			at += 1
			prefixes[i] = string(prefix_buf[start:at])
		}
	}
	sp: Select_Plan
	sp.cond = cond
	sp.cond_op = cond.op
	sp.cond_is_num = cond.b.lit.kind == .Number
	sp.cond_num = cond.b.lit.num
	sp.cond_nsteps = len(cond.a.steps)
	if sp.cond_nsteps > 0 {
		sp.cwant = cond.a.steps[0].name
	}
	if sp.cond_nsteps >= 2 {
		sp.cond_second = cond.a.steps[1].name
	}
	sp.nobj = len(obj.list)
	sp.prefixes = prefixes[:len(obj.list)]
	for p, i in obj.list {
		if i >= 32 {
			break
		}
		sp.out_nsteps[i] = len(p.steps)
		if len(p.steps) > 0 {
			sp.out_first[i] = p.steps[0].name
			sp.out_rest[i] = p.steps[1:]
		}
		if len(p.steps) >= 2 {
			sp.out_second[i] = p.steps[1].name
		}
	}
	for i in 0 ..< sp.nobj {
		if i >= 32 {
			break
		}
		f := sp.out_first[i]
		if len(f) == 0 {
			sp.out_lut[0] = 255
			continue
		}
		b := f[0]
		if sp.out_lut[b] == 0 {
			sp.out_lut[b] = u8(i + 1)
		} else if sp.out_lut[b] != 255 {
			sp.out_lut[b] = 255
		}
	}
	if prefixes_ok {
		if psize, pok := can_parallel_stream(s); pok {
			if handled, at := par_batched_all(s.fd, psize, MODE_SELECT, &sp, root, false); handled {
				return
			} else {
				posix.lseek(s.fd, posix.off_t(at), .SET)
			}
		}
	}
	sel_scratch: Select_Scratch
	records: for {
		record := next_record(s, nil, nil, .Raw) or_break
		if prefixes_ok && select_try(record.text, &sp, &sel_scratch, nil) {
			continue
		}
		canonical := false
		m, validated := scan_record(record.text, names[:n], spans[:n], &canonical, false)
		if !validated || m != len(record.text) {
			if !s.whole && record.from >= 0 {
				stream_to_whole(s, record.from)
				continue
			}
			reset_pool()
			run_general(root, record.text, false, false)
			continue
		}
		rec := string(record.text)

		span, ok := resolve(rec, spans[0], cond.a.steps[:])
		lhs, is_scalar := scalar(span)
		if !ok || !is_scalar {
			reset_pool()
			run_general(root, record.text, false, false)
			continue
		}
		c := compare(lhs, cond.b.lit)
		keep: bool
		#partial switch cond.op {
		case .Eq: keep = c == 0
		case .Ne: keep = c != 0
		case .Lt: keep = c < 0
		case .Le: keep = c <= 0
		case .Gt: keep = c > 0
		case .Ge: keep = c >= 0
		}
		if !keep {
			continue
		}
		found: [32]string
		for p, i in obj.list {
			found[i], ok = resolve(rec, spans[i + 1], p.steps[:])
			if !ok {
				reset_pool()
				run_general(root, record.text, false, false)
				continue records
			}
		}
		reset_pool()
		put("{")
		for key, i in obj.keys {
			if i > 0 {
				put(",")
			}
			write_json_string(key)
			put(":")
			write_span(found[i])
		}
		put("}\n")
	}
}

// Expression over the old field value that only needs that value.
scalar_expr :: proc(n: ^Node) -> bool {
	#partial switch n.op {
	case .Path: return len(n.steps) == 0
	case .Literal: return n.lit.kind == .Number
	case .Neg: return scalar_expr(n.a)
	case .Add, .Sub, .Mul, .Div: return scalar_expr(n.a) && scalar_expr(n.b)
	}
	return false
}

// Safe twin of eval for scalar_expr trees: mirrors arithmetic() type rules
// but reports failure through ok/msg instead of calling fail().
eval_scalar_safe :: proc(n: ^Node, input: Value, msg: ^string) -> (Value, bool) {
	#partial switch n.op {
	case .Path:
		if len(n.steps) == 0 {
			return input, true
		}
		return {}, false
	case .Literal:
		return n.lit, true
	case .Neg:
		v, ok_v := eval_scalar_safe(n.a, input, msg)
		if !ok_v {
			return {}, false
		}
		if v.kind == .Number {
			return number(v.num == 0 ? 0 : -v.num), true
		}
		msg^ = strings.concatenate({kind_name(v.kind), " cannot be negated"}, context.temp_allocator)
		return {}, false
	case .Add, .Sub, .Mul, .Div:
		a, ok_a := eval_scalar_safe(n.a, input, msg)
		if !ok_a {
			return {}, false
		}
		b, ok_b := eval_scalar_safe(n.b, input, msg)
		if !ok_b {
			return {}, false
		}
		if a.kind == .Number && b.kind == .Number {
			if n.op == .Div && b.num == 0 {
				msg^ = "number cannot be divided by zero"
				return {}, false
			}
			#partial switch n.op {
			case .Add: return number(a.num + b.num), true
			case .Sub: return number(a.num - b.num), true
			case .Mul: return number(a.num * b.num), true
			case .Div: return number(a.num / b.num), true
			}
		}
		if n.op == .Add {
			if a.kind == .Null {
				return b, true
			}
			if b.kind == .Null {
				return a, true
			}
			if a.kind == b.kind {
				#partial switch a.kind {
				case .String, .Array, .Object: return arithmetic(n.op, a, b), true
				}
			}
		}
		msg^ = strings.concatenate({kind_name(a.kind), " and ", kind_name(b.kind), " cannot be combined"}, context.temp_allocator)
		return {}, false
	}
	return {}, false
}

// One-record update with runtime errors reported instead of exiting.
// Returns false only when the update shape is not a single name step.
update_record_safe :: proc(root: ^Node, text: []u8, pretty: bool) -> bool {
	if len(root.a.steps) != 1 || root.a.steps[0].is_index || root.a.steps[0].is_iterate {
		return false
	}
	i := 0
	v := parse_valid(text, &i)
	if v.kind != .Null && v.kind != .Object {
		report_runtime_error(strings.concatenate({"Cannot index ", kind_name(v.kind), " with string"}, context.temp_allocator))
		g_last_rc = 5
		return true
	}
	old := get_step(v, root.a.steps[0])
	msg := ""
	g_eval_failed = false
	g_eval_err = ""
	_, ok_safe := eval_scalar_safe(root.b, old, &msg)
	g_eval_failed = false
	g_eval_err = ""
	if !ok_safe {
		if msg == "" {
			msg = "cannot compute update"
		}
		report_runtime_error(msg)
		g_last_rc = 5
		return true
	}
	out := update(v, root.a.steps[:], root.b)
	emit(out, pretty, false)
	g_last_rc = 0
	return true
}

match_update :: proc(root: ^Node) -> bool {
	return root.op == .Update && len(root.a.steps) == 1 && !root.a.steps[0].is_index && scalar_expr(root.b)
}

// f64 evaluation of a scalar_expr tree over the old field value.
eval_num_expr :: proc(n: ^Node, lhs: f64) -> (f64, bool) {
	#partial switch n.op {
	case .Path:
		if len(n.steps) == 0 {
			return lhs, true
		}
		return 0, false
	case .Literal:
		if n.lit.kind == .Number {
			return n.lit.num, true
		}
		return 0, false
	case .Add, .Sub, .Mul, .Div:
		a, ok_a := eval_num_expr(n.a, lhs)
		if !ok_a {
			return 0, false
		}
		b, ok_b := eval_num_expr(n.b, lhs)
		if !ok_b {
			return 0, false
		}
		#partial switch n.op {
		case .Add: return a + b, true
		case .Sub: return a - b, true
		case .Mul: return a * b, true
		case:
			if b != 0 {
				return a / b, true
			}
			return 0, false
		}
	}
	return 0, false
}

// write_number's formatting, returned as a slice of buf instead of put().
fmt_number :: proc(n: f64, buf: []u8) -> string {
	return format_number_jvp(n, buf)
}

// Doubles a positive simple decimal span (no sign/exponent) exactly in
// integer arithmetic. Rejects leading zeros so the validating path catches
// malformed numbers. Formatted output slices buf.
fast_mul2_decimal :: proc(span: string, buf: []u8) -> (out: string, ok: bool) #no_bounds_check {
	if len(span) == 0 || len(buf) < 16 {
		return "", false
	}
	p := raw_data(span)
	if p[0] < '0' || p[0] > '9' {
		return "", false
	}
	if p[0] == '0' && len(span) > 1 && p[1] != '.' {
		return "", false
	}
	u: u64 = 0
	digits := 0
	frac_digits := 0
	seen_dot := false
	for j in 0 ..< len(span) {
		c := p[j]
		if c == '.' {
			if seen_dot {
				return "", false
			}
			seen_dot = true
			continue
		}
		if c < '0' || c > '9' {
			return "", false
		}
		digits += 1
		if digits > 13 {
			return "", false
		}
		if seen_dot {
			frac_digits += 1
			if frac_digits > 6 {
				return "", false
			}
		}
		u = u * 10 + u64(c - '0')
	}
	if digits == 0 || (seen_dot && frac_digits == 0) {
		return "", false
	}
	frac := frac_digits
	u <<= 1
	for frac > 0 && u % 10 == 0 {
		u /= 10
		frac -= 1
	}
	end := len(buf)
	if frac == 0 {
		if u == 0 {
			end -= 1
			buf[end] = '0'
		} else {
			for u > 0 {
				end -= 1
				buf[end] = '0' + u8(u % 10)
				u /= 10
			}
		}
	} else {
		for _ in 0 ..< frac {
			end -= 1
			buf[end] = '0' + u8(u % 10)
			u /= 10
		}
		end -= 1
		buf[end] = '.'
		if u == 0 {
			end -= 1
			buf[end] = '0'
		} else {
			for u > 0 {
				end -= 1
				buf[end] = '0' + u8(u % 10)
				u /= 10
			}
		}
	}
	return string(buf[end:]), true
}

is_mul2_expr :: #force_inline proc(n: ^Node) -> bool {
	if n.op != .Mul {
		return false
	}
	a_dot := n.a.op == .Path && len(n.a.steps) == 0
	b_dot := n.b.op == .Path && len(n.b.steps) == 0
	a_two := n.a.op == .Literal && n.a.lit.kind == .Number && n.a.lit.num == 2.0
	b_two := n.b.op == .Literal && n.b.lit.kind == .Number && n.b.lit.num == 2.0
	return (a_dot && b_two) || (b_dot && a_two)
}

// Plain integer span (optional '-', up to 18 digits) as f64, no division.
parse_small_int :: #force_inline proc(span: string) -> (f64, bool) {
	j := span[0] == '-' ? 1 : 0
	if j >= len(span) {
		return 0, false
	}
	n: i64 = 0
	digits := 0
	for ; j < len(span); j += 1 {
		c := span[j]
		if c < '0' || c > '9' {
			return 0, false
		}
		digits += 1
		if digits > 18 {
			return 0, false
		}
		n = n * 10 + i64(c - '0')
	}
	v := f64(n)
	if span[0] == '-' {
		v = -v
	}
	return v, true
}

plan_update :: proc(s: ^Stream, root: ^Node) {
	name := [1]string{root.a.steps[0].name}
	found: [1]string
	mul2 := is_mul2_expr(root.b)
	if psize, pok := can_parallel_stream(s); pok {
		if handled, at := par_batched_all(s.fd, psize, MODE_UPDATE, nil, root, mul2); handled {
			return
		} else {
			posix.lseek(s.fd, posix.off_t(at), .SET)
		}
	}
	for {
		record := next_record(s, name[:], found[:], .Update) or_break
		// spans and record point into the stream; the pool is reset only on
		// the general fallback paths below.
		rec := string(record.text)
		if record.canonical && rec[0] == '{' {
			span := found[0]
			if span != "" && (span[0] == '-' || (span[0] >= '0' && span[0] <= '9')) {
				if mul2 {
					mbuf: [64]u8
					if fs_mul, ok_mul := fast_mul2_decimal(span, mbuf[:]); ok_mul {
						at_mul := int(uintptr(raw_data(span)) - uintptr(raw_data(rec)))
						tail_mul := rec[at_mul + len(span):]
						need_mul := at_mul + len(fs_mul) + len(tail_mul) + 1
						if need_mul > len(out_buf) - out_len {
							flush()
						}
						if need_mul <= len(out_buf) {
							copy(out_buf[out_len:], rec[:at_mul])
							out_len += at_mul
							copy(out_buf[out_len:], fs_mul)
							out_len += len(fs_mul)
							copy(out_buf[out_len:], tail_mul)
							out_len += len(tail_mul)
							out_buf[out_len] = '\n'
							out_len += 1
						} else {
							put(rec[:at_mul])
							put(fs_mul)
							put(tail_mul)
							put("\n")
						}
						g_last_rc = 0
						continue
					}
				}
				old_v, okp := parse_small_int(span)
				if !okp {
					old_v, okp = parse_decimal(span)
				}
				if okp {
					old := old_v
					if res, ok2 := eval_num_expr(root.b, old); ok2 {
						nbuf: [64]u8
						fs := fmt_number(res, nbuf[:])
						at := int(uintptr(raw_data(span)) - uintptr(raw_data(rec)))
						tail := rec[at + len(span):]
						need := at + len(fs) + len(tail) + 1
						if need > len(out_buf) - out_len {
							flush()
						}
						if need <= len(out_buf) {
							copy(out_buf[out_len:], rec[:at])
							out_len += at
							copy(out_buf[out_len:], fs)
							out_len += len(fs)
							copy(out_buf[out_len:], tail)
							out_len += len(tail)
							out_buf[out_len] = '\n'
							out_len += 1
						} else {
							put(rec[:at])
							put(fs)
							put(tail)
							put("\n")
						}
						g_last_rc = 0
						continue
					}
				}
				reset_pool()
				g_eval_failed = false
				g_eval_err = ""
				result, ok := eval(root.b, parse_span(span))
				if g_eval_failed {
					report_runtime_error(g_eval_err)
					g_eval_failed = false
					g_eval_err = ""
					g_last_rc = 5
					continue
				}
				if ok {
					// span is a slice of rec, so its offset is the pointer difference
					at := int(uintptr(raw_data(span)) - uintptr(raw_data(rec)))
					put(rec[:at])
					if result.raw != "" {
						put(result.raw)
					} else {
						write_number(result.num)
					}
					put(rec[at + len(span):])
					put("\n")
					g_last_rc = 0
					continue
				}
			}
		}
		reset_pool()
		if update_record_safe(root, record.text, false) {
			continue
		}
		reset_pool()
		run_general(root, record.text, false, false)
	}
}

// group_by(.k) | map({a: .[0].x, n: length})
match_group :: proc(root: ^Node) -> bool {
	if root.op != .Pipe || root.a.op != .Group_By || root.b.op != .Map {
		return false
	}
	obj := root.b.a
	if !field_path(root.a.a) || obj.op != .Object {
		return false
	}
	for c in obj.list {
		if c.op == .Length {
			continue
		}
		if c.op != .Path || len(c.steps) < 2 || !c.steps[0].is_index || c.steps[0].index != 0 {
			return false
		}
		for s in c.steps[1:] {
			if s.is_index {
				return false
			}
		}
	}
	return true
}

Group :: struct {
	key:   Value, // scalar; raw is owned
	first: []string, // owned spans, one per object entry
	count: int,
}

// Integer key in 0..<1024 (direct bucket range), or false. Plain integers
// take the digit loop; ".0"/exponent forms fall back to a float parse and an
// integral check so every representation of a bucket value lands together.
span_bucket :: proc(span: string) -> (int, bool) {
	if span == "" {
		return 0, false
	}
	// Float/exponent forms (200.0, 1e2) bail to the generic path, which
	// preserves the first element's normalized raw token.
	for k in 0 ..< len(span) {
		if span[k] == '.' || span[k] == 'e' || span[k] == 'E' {
			return 0, false
		}
	}
	j := span[0] == '-' ? 1 : 0
	if j >= len(span) {
		return 0, false
	}
	n: i64 = 0
	digits := 0
	for ; j < len(span); j += 1 {
		c := span[j]
		if c < '0' || c > '9' {
			v, okp := strconv.parse_f64(span)
			if !okp || v != math.trunc(v) || v < 0 || v >= 1024 {
				return 0, false
			}
			return int(v), true
		}
		digits += 1
		if digits > 18 {
			v, okp := strconv.parse_f64(span)
			if !okp || v != math.trunc(v) || v < 0 || v >= 1024 {
				return 0, false
			}
			return int(v), true
		}
		n = n * 10 + i64(c - '0')
	}
	if span[0] == '-' {
		n = -n
	}
	if n < 0 || n >= 1024 {
		return 0, false
	}
	return int(n), true
}

g_group_counts: [1024]i64

// Returns false (with nothing written) when a record needs the general evaluator.
plan_group :: proc(s: ^Stream, root: ^Node, pretty: bool) -> bool {
	key_steps := root.a.a.steps[:]
	obj := root.b.a
	groups: [dynamic]Group
	n := len(obj.list) + 1
	names, spans := make([]string, n), make([]string, n)
	ok := false
	defer if !ok {
		for &g in groups {
			delete(g.key.raw)
			delete(g.first)
		}
		delete(groups)
		delete(names)
		delete(spans)
	}
	names[0] = first_name(key_steps)
	for c, i in obj.list {
		if c.op != .Length {
			names[i + 1] = c.steps[1].name
		}
	}
	// Direct integer buckets apply when grouping by a single field and every
	// mapped field is .[0] of that same field (its value is the group key).
	bucket_ok := len(key_steps) == 1 && !key_steps[0].is_index
	if bucket_ok {
		for c in obj.list {
			if c.op == .Length {
				continue
			}
			if c.op != .Path || len(c.steps) != 2 || !c.steps[0].is_index || c.steps[0].index != 0 || c.steps[1].is_index || c.steps[1].name != key_steps[0].name {
				bucket_ok = false
				break
			}
		}
	}
	mem.zero(&g_group_counts[0], size_of(g_group_counts))
	zero_raw := ""
	skip_loop := false
	if bucket_ok {
		if psize, pok := can_parallel_stream(s); pok {
			if par_group_all(s.fd, psize, names[:1], &g_group_counts, &zero_raw) {
				skip_loop = true
			} else {
				posix.lseek(s.fd, 0, .SET)
			}
		}
	}
	rec_names := bucket_ok ? names[:1] : names
	rec_spans := bucket_ok ? spans[:1] : spans
	if !skip_loop {
	for {
		record := next_record(s, rec_names, rec_spans, bucket_ok ? .Raw : .Fields) or_break
		rec := string(record.text)
		if bucket_ok {
			if fspan, fok := fast_one_field_obj(record.text, names[0]); fok {
				spans[0] = fspan
			} else {
				canonical := false
				m, vok := scan_record(record.text, rec_names, rec_spans, &canonical, false)
				if !vok || m != len(record.text) {
					return false
				}
			}
		}
		span, ok := resolve(rec, spans[0], key_steps)
		if bucket_ok && ok {
			if bk, bok := span_bucket(span); bok {
				if bk == 0 && g_group_counts[0] == 0 && span == "-0" {
					zero_raw = "-0"
				}
				g_group_counts[bk] += 1
				continue
			}
			// If a numeric key has float/exponent spelling (e.g. 200.0 or 1e2) that
			// could collide with an integer bucket 0..<1024, bail to general eval so
			// first-element representation and merging match jq exactly.
			if len(span) > 0 && ((span[0] >= '0' && span[0] <= '9') || span[0] == '-') {
				for ch_i in 0 ..< len(span) {
					if span[ch_i] == '.' || span[ch_i] == 'e' || span[ch_i] == 'E' {
						return false
					}
				}
			}
		}
		key, is_scalar := scalar(span)
		if !ok || !is_scalar {
			return false
		}
		lo, hi := 0, len(groups)
		found := false
		for lo < hi {
			mid := (lo + hi) / 2
			c: int
			if key.kind == .Number && groups[mid].key.kind == .Number {
				g := groups[mid].key.num
				c = g < key.num ? -1 : g > key.num ? 1 : 0
			} else {
				c = int(compare(groups[mid].key, key))
			}
			if c == 0 {
				groups[mid].count += 1
				found = true
				break
			}
			if c < 0 {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if found {
			continue
		}
		g := Group{key = key, first = make([]string, len(obj.list)), count = 1}
		g.key.raw = strings.clone(key.raw)
		for c, i in obj.list {
			if c.op == .Length {
				continue
			}
			value: string
			vok := true
			if bucket_ok {
				value = spans[0]
			} else {
				value, vok = resolve(rec, spans[i + 1], c.steps[1:])
			}
			if !vok {
				delete(g.key.raw)
				delete(g.first)
				return false
			}
			g.first[i] = strings.clone(value)
		}
		inject_at(&groups, lo, g)
	}
	}

	all_groups := groups
	if bucket_ok {
		merged: [dynamic]Group
		gi := 0
		bk := 0
		for {
			for bk < 1024 && g_group_counts[bk] == 0 {
				bk += 1
			}
			has_b := bk < 1024
			has_g := gi < len(groups)
			if !has_b && !has_g {
				break
			}
			take_b := has_b
			if has_b && has_g {
				bv := Value{kind = .Number, num = f64(bk)}
				take_b = compare(bv, groups[gi].key) <= 0
			}
			if take_b {
				bg := Group{key = number(f64(bk)), first = make([]string, len(obj.list)), count = int(g_group_counts[bk])}
				nbuf: [64]u8
				raw_str := bk == 0 && zero_raw != "" ? zero_raw : fmt_number(f64(bk), nbuf[:])
				for c, i in obj.list {
					if c.op == .Length {
						continue
					}
					bg.first[i] = strings.clone(raw_str)
				}
				append(&merged, bg)
				bk += 1
			} else {
				append(&merged, groups[gi])
				gi += 1
			}
		}
		all_groups = merged
	}

	reset_pool()
	for &g in all_groups {
		base := len(scratch_mems)
		for c, i in obj.list {
			v: Value
			if c.op == .Length {
				v = number(f64(g.count))
			} else if g.first[i] != "" {
				pok: bool
				v, pok = parse_span_checked(g.first[i])
				if !pok {
					return false
				}
			}
			put_member(base, obj.keys[i], v)
		}
		o := make_object(scratch_mems[base:])
		resize(&scratch_mems, base)
		append(&scratch_vals, o)
	}
	emit(make_array(scratch_vals[:]), pretty, false)
	ok = true
	return true
}

// === Section: CLI ===

main :: proc() {
	compact, slurp, raw, no_fast: bool
	filter, path: string
	files: [dynamic]string
	file_exit := 0
	filter_set := false
	end_opts := false
	for arg in os.args[1:] {
		switch {
		case !end_opts && arg == "--":
			end_opts = true
		case !end_opts && arg == "--no-fast":
			no_fast = true
		case !end_opts && !filter_set && len(arg) > 1 && arg[0] == '-' && arg[1] >= 'a' && arg[1] <= 'z':
			for f in arg[1:] {
				switch f {
				case 'c': compact = true
				case 's': slurp = true
				case 'r': raw = true
				case: fail("unknown option ", arg)
				}
			}
		case !filter_set:
			filter = arg
			filter_set = true
		case:
			append(&files, arg)
		}
	}
	if !filter_set {
		fail("usage: ojq [-c] [-s] [-r] [--no-fast] [--] <filter> [file...]")
	}
	if len(files) == 0 {
		append(&files, "-")
	}
	path = files[0]
	single_file := len(files) == 1
	root, ok := parse_filter(filter)
	if !ok {
		fail("unsupported or invalid filter: ", filter)
	}

	pretty := !compact
	count := !no_fast && slurp && root.op == .Length
	group := !no_fast && slurp && match_group(root)
	select := !no_fast && !slurp && compact && !raw && match_select(root)
	update := !no_fast && !slurp && compact && match_update(root)

	input: Input
	loaded := false
	if single_file && (count || group || select || update) {
		// regular files are streamed; anything else is loaded once
		stream := Stream{fd = -1}
		st: posix.stat_t
		if path != "-" {
			stream.fd = posix.open(strings.clone_to_cstring(path), {})
			if stream.fd < 0 {
				fail("could not open ", path)
			}
		}
		if path == "-" || posix.fstat(stream.fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
			if stream.fd >= 0 {
				posix.close(stream.fd)
			}
			input = load(path)
			loaded = true
			stream.whole = true
			stream.data = input.data
		}
		done := true
		switch {
		case count: plan_count(&stream)
		case group: done = plan_group(&stream, root, pretty)
		case select: plan_select(&stream, root)
		case update: plan_update(&stream, root)
		}
		if done {
			finish()
			return
		}
	}
	if !loaded && single_file {
		input = load(path)
	}

	pos := 0
	canonical: bool
	if slurp {
		if !single_file {
			for f in files {
				if !can_open(f) {
					report_open_error(f)
					os.exit(2)
				}
			}
			input = load_many(files[:])
		}
		// the DOM slices into the input, so nothing is released here
		for {
			start, _ := next_value(input.data, &pos, &canonical) or_break
			at := start
			v := parse_valid(input.data, &at)
			append(&scratch_vals, v)
		}
		all := make_array(scratch_vals[:])
		clear(&scratch_vals)
		g_eval_failed = false
		g_eval_err = ""
		out, has := eval(root, all)
		if g_eval_failed {
			report_runtime_error(g_eval_err)
			g_last_rc = 5
			g_eval_failed = false
			g_eval_err = ""
		} else if has {
			emit(out, pretty, raw)
			g_last_rc = 0
		}
	} else if single_file {
		for {
			start, end := next_value(input.data, &pos, &canonical) or_break
			reset_pool()
			run_general(root, input.data[start:end], pretty, raw)
			release(&input, pos)
		}
	} else {
		for f in files {
			if !can_open(f) {
				report_open_error(f)
				file_exit = 2
				continue
			}
			input = load(f)
			pos = 0
			for {
				start, end := next_value(input.data, &pos, &canonical) or_break
				reset_pool()
				run_general(root, input.data[start:end], pretty, raw)
				release(&input, pos)
			}
		}
	}
	flush()
	if file_exit != 0 {
		os.exit(file_exit)
	}
	if g_last_rc != 0 {
		os.exit(g_last_rc)
	}
}
