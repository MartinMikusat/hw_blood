// Role: CLI, mmap/stdin input, buffered stdout and fused streaming plans.
// Wiring: parses the filter (eval.odin), then picks a plan or the general evaluator over json.odin.
package main

import "base:intrinsics"
import "core:math"
import "core:os"
import "core:strconv"
import "core:simd"
import "core:strings"
import "core:sys/posix"

// Consumed mmap pages are unmapped in steps of this size (a multiple of the page size).
RELEASE_STEP :: 256 * 1024

// === Section: Output ===

out_buf: [128 * 1024]u8
out_len: int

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

find_byte_simd :: proc(d: []u8, b: u8) -> int {
	i := 0
	needle := cast(#simd[16]u8)b
	for i + 64 <= len(d) {
		p := ([^]#simd[16]u8)(raw_data(d[i:]))
		a := simd.lanes_eq(intrinsics.unaligned_load(&p[0]), needle)
		b1 := simd.lanes_eq(intrinsics.unaligned_load(&p[1]), needle)
		c := simd.lanes_eq(intrinsics.unaligned_load(&p[2]), needle)
		e := simd.lanes_eq(intrinsics.unaligned_load(&p[3]), needle)
		if simd.reduce_or(simd.bit_or(simd.bit_or(a, b1), simd.bit_or(c, e))) != 0 {
			break
		}
		i += 64
	}
	for i + 16 <= len(d) {
		v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[i:])))
		if simd.reduce_or(simd.lanes_eq(v, needle)) != 0 {
			break
		}
		i += 16
	}
	for ; i < len(d); i += 1 {
		if d[i] == b {
			return i
		}
	}
	return -1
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

// High bit set in each byte lane that matched.
hit_masks :: #force_inline proc(v: #simd[16]u8) -> (u64, u64) {
	m := transmute([2]u64le)v
	return u64(m[0]) & 0x8080808080808080, u64(m[1]) & 0x8080808080808080
}

// d is one line that starts with '{' and ends with '}'.
fast_count_object :: proc(d: []u8) -> bool {
	depth := 0
	in_str := false
	skip := 0 // bytes before this index are escaped
	last := len(d) - 1
	i := 0
	for i + 16 <= len(d) {
		v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[i:])))
		hits := simd.bit_or(
			simd.bit_or(simd.lanes_eq(v, cast(#simd[16]u8)'{'), simd.lanes_eq(v, cast(#simd[16]u8)'}')),
			simd.bit_or(simd.lanes_eq(v, cast(#simd[16]u8)'"'), simd.lanes_eq(v, cast(#simd[16]u8)'\\')),
		)
		lo, hi := hit_masks(hits)
		for half in 0 ..< 2 {
			m := half == 0 ? lo : hi
			for m != 0 {
				p := i + half * 8 + int(intrinsics.count_trailing_zeros(m)) / 8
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
	return depth == 0 && !in_str
}

// Short-string key scanner: keys are typically 2-8 bytes so a scalar loop
// avoids NEON-to-GPR transfer stalls on every JSON object key.
fast_skip_key :: #force_inline proc(d: []u8, pos: int) -> int {
	j := pos + 1
	for j < len(d) {
		c := d[j]
		if c == '"' {
			return j + 1
		}
		if c == '\\' || c == 0x7f {
			return -1
		}
		j += 1
	}
	return -1
}

// d[pos] is '"'. Returns the index after the closing quote, or -1. strict also
// rejects strings that compact output would re-encode.
fast_skip_str :: #force_inline proc(d: []u8, pos: int, strict: bool) -> int {
	j := pos + 1
	v_q: #simd[16]u8 = '"'
	v_s: #simd[16]u8 = '\\'
	v_d: #simd[16]u8 = 0x7f
	for j < len(d) {
		if j + 16 <= len(d) {
			v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[j:])))
			hits := simd.bit_or(
				simd.bit_or(simd.lanes_eq(v, v_q), simd.lanes_eq(v, v_s)),
				simd.lanes_eq(v, v_d),
			)
			lo, hi := hit_masks(hits)
			if lo != 0 {
				j += int(intrinsics.count_trailing_zeros(lo)) / 8
			} else if hi != 0 {
				j += 8 + int(intrinsics.count_trailing_zeros(hi)) / 8
			} else {
				j += 16
				continue
			}
		}
		c := d[j]
		if c == '"' {
			return j + 1
		}
		if strict && (c == '\\' || c == 0x7f) {
			return -1
		}
		j += c == '\\' ? 2 : 1
	}
	return -1
}

// Canonical-form value end, or -1 to take the validating path. Mirrors
// skip_value's canonical rules (no whitespace outside strings, plain strings,
// no exponent numbers, no duplicate keys) without its whitespace calls.
fast_canonical_val :: proc(d: []u8, pos: int, depth: int) -> int {
	if pos >= len(d) || depth > 32 {
		return -1
	}
	c := d[pos]
	if c == '"' {
		return fast_skip_str(d, pos, true)
	}
	if c == '{' {
		keys: [16]string
		n := 0
		j := pos + 1
		if j < len(d) && d[j] == '}' {
			return j + 1
		}
		for {
			if j >= len(d) || d[j] != '"' {
				return -1
			}
			k := fast_skip_key(d, j)
			if k < 0 || k >= len(d) || d[k] != ':' {
				return -1
			}
			key := string(d[j + 1:k - 1])
			for seen in keys[:n] {
				if seen == key {
					return -1
				}
			}
			if n == len(keys) {
				return -1
			}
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
			if d[j] == '}' {
				return j + 1
			}
			if d[j] != ',' {
				return -1
			}
			j += 1
		}
	}
	if c == '[' {
		j := pos + 1
		if j < len(d) && d[j] == ']' {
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
			if d[j] == ']' {
				return j + 1
			}
			if d[j] != ',' {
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
		if d[j] == '-' {
			j += 1
		}
		start := j
		for j < len(d) && d[j] >= '0' && d[j] <= '9' {
			j += 1
		}
		if j == start {
			return -1
		}
		if j - start > 1 && d[start] == '0' {
			return -1
		}
		if j < len(d) && d[j] == '.' {
			j += 1
			start = j
			for j < len(d) && d[j] >= '0' && d[j] <= '9' {
				j += 1
			}
			if j == start {
				return -1
			}
		}
		if j < len(d) && (d[j] == 'e' || d[j] == 'E') {
			return -1
		}
		return j
	}
	return -1
}

// End of the value at pos, or -1.
fast_skip_val :: #force_inline proc(d: []u8, pos: int, strict: bool) -> int {
	if pos >= len(d) {
		return -1
	}
	switch d[pos] {
	case '"':
		return fast_skip_str(d, pos, strict)
	case '{', '[':
		if strict {
			return fast_canonical_val(d, pos, 0)
		}
		depth := 0
		j := pos
		for j < len(d) {
			switch d[j] {
			case '"':
				j = fast_skip_str(d, j, false)
				if j < 0 {
					return -1
				}
				continue
			case '{', '[':
				depth += 1
			case '}', ']':
				depth -= 1
				if depth == 0 {
					return j + 1
				}
			}
			j += 1
		}
		return -1
	}
	j := pos
	for j < len(d) && d[j] != ',' && d[j] != '}' && d[j] != ' ' && d[j] != '\t' {
		if strict && (d[j] == 'e' || d[j] == 'E') && d[pos] != 't' && d[pos] != 'f' {
			return -1
		}
		j += 1
	}
	return j > pos ? j : -1
}

// d is one line that starts with '{' and ends with '}'.
fast_fields :: proc(d: []u8, names: []string, spans: []string, strict: bool) -> bool {
	for &s in spans {
		s = ""
	}
	keys: [24]string = --- // only keys[:count] is read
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
			for seen in keys[:count] {
				if seen == key {
					return false
				}
			}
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
lookup :: proc(obj: string, steps: []Step) -> (span: string, ok: bool) {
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
	return parse_span(span), true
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
		put(span)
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
	if out, ok := eval(root, v); ok {
		emit(out, pretty, raw)
	}
}

plan_count :: proc(s: ^Stream) {
	count := 0
	for {
		_ = next_record(s, nil, nil, .Count) or_break
		count += 1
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
			if root.b.keys[i] == root.b.keys[j] {
				return false
			}
		}
	}
	return len(root.b.list) <= 32
}

// Predicate over a scalar span. known=false defers to the general path.
eval_cond_span :: proc(span: string, cond: ^Node) -> (known, keep: bool) {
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
// absent. ok=false defers the whole record to the validating path.
scan_nested_span :: proc(d: []u8, start: int, want: string) -> (s, e: int, ok: bool) {
	s = -1
	j := start + 1
	if j < len(d) && d[j] == '}' {
		return -1, -1, true
	}
	for {
		if j >= len(d) || d[j] != '"' {
			return -1, -1, false
		}
		k := fast_skip_str(d, j, true)
		if k < 0 || k >= len(d) || d[k] != ':' {
			return -1, -1, false
		}
		key := string(d[j + 1:k - 1])
		v := k + 1
		e2 := fast_skip_val(d, v, false)
		if e2 < 0 {
			return -1, -1, false
		}
		if len(key) == len(want) && (len(key) == 0 || key[0] == want[0]) && key == want {
			s, e = v, e2
		}
		j = e2
		if j >= len(d) {
			return -1, -1, false
		}
		if d[j] == '}' {
			return s, e, true
		}
		if d[j] != ',' {
			return -1, -1, false
		}
		j += 1
	}
}

// Spans write_span would emit verbatim (plain strings and literal tokens).
direct_span_ok :: proc(span: string) -> bool {
	if span == "" {
		return true
	}
	switch span[0] {
	case '"':
		for i in 1 ..< len(span) {
			if span[i] == '\\' || span[i] == 0x7f {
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
		for i in 0 ..< len(span) {
			c := span[i]
			if !(c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E' || (c >= '0' && c <= '9')) {
				return false
			}
		}
		return len(span) > 0
	}
}

// Single-pass compact scan for plan_select. handled=false means the caller
// must redo this record through the validating path; nothing is emitted then.
select_try :: proc(d: []u8, root: ^Node, prefixes: []string) -> bool {
	cond := root.a.a
	obj := root.b
	if len(d) == 0 || d[0] != '{' || len(cond.a.steps) == 0 {
		return false
	}
	for p in obj.list {
		if len(p.steps) == 0 {
			return false
		}
	}
	found: [32]string = ---
	top_span: [32]string = ---
	have: [32]bool = ---
	deferred: [32]bool = ---
	nobj := len(obj.list)
	for i in 0 ..< nobj {
		found[i] = ""
		have[i] = false
		deferred[i] = false
	}
	cond_top := ""
	cond_span := ""
	cond_set := false
	cond_resolved := false
	cond_known := false
	cond_keep_now := false
	skipped_after_false := false
	cwant := cond.a.steps[0].name
	j := 1
	if j < len(d) && d[j] == '}' {
		j += 1
	} else {
		for {
			if j >= len(d) || d[j] != '"' {
				return false
			}
			k := fast_skip_key(d, j)
			if k < 0 || k >= len(d) || d[k] != ':' {
				return false
			}
			key := string(d[j + 1:k - 1])
			v := k + 1
			e := fast_skip_val(d, v, false)
			if e < 0 {
				return false
			}
			if len(cwant) == len(key) && (len(key) == 0 || key[0] == cwant[0]) && key == cwant {
				val := string(d[v:e])
				cond_set = true
				cond_top = val
				cond_resolved = false
				cond_known = false
				if len(cond.a.steps) == 1 {
					cond_span = val
					cond_resolved = true
				} else if len(cond.a.steps) == 2 {
					if len(val) == 0 || val[0] != '{' {
						return false
					}
					ns, ne, nok := scan_nested_span(d, v, cond.a.steps[1].name)
					if !nok {
						return false
					}
					cond_span = ns >= 0 ? string(d[ns:ne]) : ""
					cond_resolved = true
				}
				if cond_resolved {
					cond_known, cond_keep_now = eval_cond_span(cond_span, cond)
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
				for p, i in obj.list {
					steps := p.steps[:]
					want := steps[0].name
					if len(want) != len(key) || !(len(key) == 0 || key[0] == want[0]) || key != want {
						continue
					}
					if len(steps) == 1 {
						found[i] = val
						have[i] = true
						deferred[i] = false
					} else if len(steps) == 2 {
						if len(val) == 0 || val[0] != '{' {
							return false
						}
						ns, ne, nok := scan_nested_span(d, v, steps[1].name)
						if !nok {
							return false
						}
						found[i] = ns >= 0 ? string(d[ns:ne]) : ""
						have[i] = true
						deferred[i] = false
					} else {
						top_span[i] = val
						deferred[i] = true
						have[i] = false
					}
				}
			}
			j = e
			if j >= len(d) {
				return false
			}
			if d[j] == '}' {
				j += 1
				break
			}
			if d[j] != ',' {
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
		sp, ok := lookup(cond_top, cond.a.steps[1:])
		if !ok {
			return false
		}
		cond_span = sp
		cond_resolved = true
		cond_known = false
	}
	known, keep := cond_known, cond_keep_now
	if !known {
		known, keep = eval_cond_span(cond_span, cond)
	}
	if !known {
		return false
	}
	if !keep {
		return true
	}
	for p, i in obj.list {
		if !have[i] && deferred[i] {
			sp, ok := lookup(top_span[i], p.steps[1:])
			if !ok {
				return false
			}
			found[i] = sp
			have[i] = true
			deferred[i] = false
		}
		if !direct_span_ok(found[i]) {
			return false
		}
	}
	est := 2
	for i in 0 ..< len(obj.list) {
		est += len(prefixes[i]) + (found[i] == "" ? 4 : len(found[i]))
	}
	if est > len(out_buf) - out_len {
		flush()
		if est > len(out_buf) {
			for i in 0 ..< len(obj.list) {
				put(prefixes[i])
				put(found[i] == "" ? "null" : found[i])
			}
			put("}\n")
			return true
		}
	}
	for i in 0 ..< len(obj.list) {
		copy(out_buf[out_len:], prefixes[i])
		out_len += len(prefixes[i])
		span := found[i] == "" ? "null" : found[i]
		copy(out_buf[out_len:], span)
		out_len += len(span)
	}
	copy(out_buf[out_len:], "}\n")
	out_len += 2
	return true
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
			for ci in 0 ..< len(key) {
				if key[ci] == '\\' || key[ci] == 0x7f {
					prefixes_ok = false
				}
			}
			start := at
			prefix_buf[at] = i == 0 ? '{' : ','
			at += 1
			if at + len(key) + 1 > len(prefix_buf) {
				prefixes_ok = false
				break
			}
			copy(prefix_buf[at:], key)
			at += len(key)
			prefix_buf[at] = ':'
			at += 1
			prefixes[i] = string(prefix_buf[start:at])
		}
	}
	records: for {
		record := next_record(s, nil, nil, .Raw) or_break
		if prefixes_ok && select_try(record.text, root, prefixes[:len(obj.list)]) {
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
	case .Add, .Sub, .Mul, .Div: return scalar_expr(n.a) && scalar_expr(n.b)
	}
	return false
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
	if math.is_nan(n) {
		return "null"
	}
	v := clamp(n, -max(f64), max(f64))
	a := math.abs(v)
	if math.trunc(v) == v && a < 1e15 {
		u := u64(a)
		end := len(buf)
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
		if v < 0 || math.sign_bit(v) {
			end -= 1
			buf[end] = '-'
		}
		return string(buf[end:])
	}
	if a < 1e9 {
		r := math.round(v * 100)
		if r / 100 == v {
			nn := u64(math.abs(r))
			whole, frac := nn / 100, nn % 100
			end := len(buf)
			if frac % 10 != 0 {
				end -= 1
				buf[end] = '0' + u8(frac % 10)
			}
			end -= 1
			buf[end] = '0' + u8(frac / 10)
			end -= 1
			buf[end] = '.'
			for {
				end -= 1
				buf[end] = '0' + u8(whole % 10)
				whole /= 10
				if whole == 0 {
					break
				}
			}
			if v < 0 {
				end -= 1
				buf[end] = '-'
			}
			return string(buf[end:])
		}
	}
	s := strconv.write_float(buf, v, a >= 1e-4 && a < 1e21 ? 'f' : 'g', -1, 64)
	if len(s) > 0 && s[0] == '+' {
		s = s[1:]
	}
	return s
}

plan_update :: proc(s: ^Stream, root: ^Node) {
	name := [1]string{root.a.steps[0].name}
	found: [1]string
	for {
		record := next_record(s, name[:], found[:], .Update) or_break
		reset_pool()
		// reset_pool frees temp memory; spans and record point into the stream
		rec := string(record.text)
		if record.canonical && rec[0] == '{' {
			span := found[0]
			if span != "" && (span[0] == '-' || (span[0] >= '0' && span[0] <= '9')) {
				if old, okp := parse_decimal(span); okp {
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
						continue
					}
				}
				result, ok := eval(root.b, parse_span(span))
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
					continue
				}
			}
		}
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

// Returns false (with nothing written) when a record needs the general evaluator.
plan_group :: proc(s: ^Stream, root: ^Node, pretty: bool) -> bool {
	key_steps := root.a.a.steps[:]
	obj := root.b.a
	groups: [dynamic]Group
	n := len(obj.list) + 1
	names, spans := make([]string, n), make([]string, n)
	names[0] = first_name(key_steps)
	for c, i in obj.list {
		if c.op != .Length {
			names[i + 1] = c.steps[1].name
		}
	}
	for {
		record := next_record(s, names, spans, .Fields) or_break
		rec := string(record.text)
		span, ok := resolve(rec, spans[0], key_steps)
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
			value, vok := resolve(rec, spans[i + 1], c.steps[1:])
			if !vok {
				return false
			}
			g.first[i] = strings.clone(value)
		}
		inject_at(&groups, lo, g)
	}

	reset_pool()
	for g in groups {
		base := len(scratch_mems)
		for c, i in obj.list {
			v: Value
			if c.op == .Length {
				v = number(f64(g.count))
			} else if g.first[i] != "" {
				v = parse_span(g.first[i])
			}
			put_member(base, obj.keys[i], v)
		}
		o := make_object(scratch_mems[base:])
		resize(&scratch_mems, base)
		append(&scratch_vals, o)
	}
	emit(make_array(scratch_vals[:]), pretty, false)
	return true
}

// === Section: CLI ===

main :: proc() {
	compact, slurp, raw, no_fast: bool
	filter, path: string
	positional := 0
	for arg in os.args[1:] {
		switch {
		case arg == "--no-fast":
			no_fast = true
		case positional == 0 && len(arg) > 1 && arg[0] == '-' && arg[1] >= 'a' && arg[1] <= 'z':
			for f in arg[1:] {
				switch f {
				case 'c': compact = true
				case 's': slurp = true
				case 'r': raw = true
				case: fail("unknown option ", arg)
				}
			}
		case positional == 0:
			filter = arg
			positional = 1
		case positional == 1:
			path = arg
			positional = 2
		case:
			fail("too many arguments")
		}
	}
	if positional == 0 {
		fail("usage: ojq [-c] [-s] [-r] [--no-fast] <filter> [file]")
	}
	if path == "" {
		path = "-"
	}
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
	if count || group || select || update {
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
			flush()
			return
		}
	}
	if !loaded {
		input = load(path)
	}

	pos := 0
	canonical: bool
	if slurp {
		// the DOM slices into the input, so nothing is released here
		for {
			start, _ := next_value(input.data, &pos, &canonical) or_break
			at := start
			v := parse_valid(input.data, &at)
			append(&scratch_vals, v)
		}
		all := make_array(scratch_vals[:])
		clear(&scratch_vals)
		if out, has := eval(root, all); has {
			emit(out, pretty, raw)
		}
	} else {
		for {
			start, end := next_value(input.data, &pos, &canonical) or_break
			reset_pool()
			run_general(root, input.data[start:end], pretty, raw)
			release(&input, pos)
		}
	}
	flush()
}
