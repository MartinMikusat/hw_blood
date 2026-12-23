// Role: JSON values (pooled, zero-copy), validating scanner, parser and serializer.
// Wiring: main.odin feeds input bytes; eval.odin reads and builds Values.
package main

import "base:intrinsics"
import "core:math"
import "core:simd"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 10000

Kind :: enum u8 {Null, False, True, Number, String, Array, Object}

// raw: number literal ("" when computed) or quoted string. off/len index into vals or mems.
Value :: struct {
	kind: Kind,
	off:  u32,
	len:  u32,
	num:  f64,
	raw:  string,
}

Member :: struct {
	key: string, // quoted JSON string
	val: Value,
}

vals: [dynamic]Value
mems: [dynamic]Member
scratch_vals: [dynamic]Value
scratch_mems: [dynamic]Member

reset_pool :: proc() {
	clear(&vals)
	clear(&mems)
	clear(&scratch_vals)
	clear(&scratch_mems)
	free_all(context.temp_allocator)
}

items :: proc(v: Value) -> []Value {
	return vals[v.off:][:v.len]
}

fields :: proc(v: Value) -> []Member {
	return mems[v.off:][:v.len]
}

make_array :: proc(elems: []Value) -> Value {
	off := u32(len(vals))
	append(&vals, ..elems)
	return Value{kind = .Array, off = off, len = u32(len(elems))}
}

make_object :: proc(members: []Member) -> Value {
	off := u32(len(mems))
	append(&mems, ..members)
	return Value{kind = .Object, off = off, len = u32(len(members))}
}

number :: proc(n: f64) -> Value {
	return Value{kind = .Number, num = n}
}

boolean :: proc(b: bool) -> Value {
	return Value{kind = b ? .True : .False}
}

// Appends to scratch_mems[base:]; a duplicate key keeps its position and takes the last value.
put_member :: proc(base: int, key: string, val: Value) {
	for &m in scratch_mems[base:] {
		if key_equal(m.key, key) {
			m.val = val
			return
		}
	}
	append(&scratch_mems, Member{key, val})
}

// === Section: Scanner (skip_) ===

skip_ws :: #force_inline proc(d: []u8, i: int) -> int {
	j := i
	if j < len(d) && d[j] > ' ' {
		return j
	}
	for j < len(d) && (d[j] == ' '|| d[j] == '\n' || d[j] == '\t' || d[j] == '\r') {
		j += 1
	}
	return j
}

// d[i] must be '"'. plain is cleared when the string needs re-encoding on output.
skip_string :: proc(d: []u8, i: int, plain: ^bool) -> (int, bool) #no_bounds_check {
	p := raw_data(d)
	if i >= len(d) || p[i] != '"' {
		return i, false
	}
	j := i + 1
	v_quote: #simd[16]u8 = '"'
	v_slash: #simd[16]u8 = '\\'
	v_top:   #simd[16]u8 = 0xe0 // top three bits are clear iff byte < 0x20
	v_zero:  #simd[16]u8 = 0
	v_del:   #simd[16]u8 = 0x7f
	for j < len(d) {
		// jump to the next special byte, 16 at a time
		for j + 16 <= len(d) {
			v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(d[j:])))
			special := simd.bit_or(
				simd.bit_or(simd.lanes_eq(v, v_quote), simd.lanes_eq(v, v_slash)),
				simd.bit_or(simd.lanes_eq(simd.bit_and(v, v_top), v_zero), simd.lanes_eq(v, v_del)),
			)
			w := transmute(#simd[2]u64)special
			lo, hi := simd.extract(w, 0), simd.extract(w, 1)
			if lo != 0 {
				j += int(intrinsics.count_trailing_zeros(lo) >> 3)
				break
			}
			if hi != 0 {
				j += 8 + int(intrinsics.count_trailing_zeros(hi) >> 3)
				break
			}
			j += 16
		}
		if j >= len(d) {
			break
		}
		c := p[j]
		if c == '"' {
			return j + 1, true
		}
		if c == '\\' {
			plain^ = false
			if j + 1 >= len(d) {
				return j, false
			}
			switch p[j + 1] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
				j += 2
			case 'u':
				if j + 5 >= len(d) {
					return j, false
				}
				for h in d[j + 2:j + 6] {
					if !(h >= '0' && h <= '9' || h >= 'a' && h <= 'f' || h >= 'A' && h <= 'F') {
						return j, false
					}
				}
				j += 6
			case:
				return j, false
			}
			continue
		}
		if c < 0x20 {
			return j, false
		}
		if c == 0x7f {
			plain^ = false
		}
		j += 1
	}
	return j, false
}

skip_number :: proc(d: []u8, i: int, canonical: ^bool) -> (int, bool) {
	digits :: proc(d: []u8, i: int) -> (int, bool) {
		j := i
		for j < len(d) && d[j] >= '0' && d[j] <= '9' {
			j += 1
		}
		return j, j > i
	}
	j := i
	if j < len(d) && d[j] == '-' {
		j += 1
	}
	if j < len(d) && d[j] == '0' && j + 1 < len(d) && d[j + 1] >= '0' && d[j + 1] <= '9' {
		return j, false
	}
	ok: bool
	j, ok = digits(d, j)
	if ok && j < len(d) && d[j] == '.' {
		j, ok = digits(d, j + 1)
	}
	if ok && j < len(d) && (d[j] == 'e' || d[j] == 'E') {
		canonical^ = false
		j += 1
		if j < len(d) && (d[j] == '+' || d[j] == '-') {
			j += 1
		}
		j, ok = digits(d, j)
	}
	return j, ok
}

// Validates one value at d[i] and returns its end. canonical stays true only if
// the bytes are already exactly what compact output would print.
skip_value :: proc(d: []u8, i: int, canonical: ^bool, depth := 0) -> (end: int, ok: bool) {
	if i >= len(d) || depth > MAX_DEPTH {
		return i, false
	}
	switch d[i] {
	case '"':
		return skip_string(d, i, canonical)
	case '{', '[':
		object := d[i] == '{'
		close: u8 = object ? '}' : ']'
		keys: [24]string = --- // only keys[:count] is read
		count := 0
		j := skip_ws(d, i + 1)
		if j != i + 1 {
			canonical^ = false
		}
		if j < len(d) && d[j] == close {
			return j + 1, true
		}
		for {
			if object {
				k := skip_string(d, j, canonical) or_return
				if canonical^ {
					key := string(d[j:k])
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
				j = skip_ws(d, k)
				if j >= len(d) || d[j] != ':' {
					return j, false
				}
				if j != k || (j + 1 < len(d) && d[j + 1] <= ' ') {
					canonical^ = false
				}
				j = skip_ws(d, j + 1)
			}
			e := skip_value(d, j, canonical, depth + 1) or_return
			j = skip_ws(d, e)
			if j != e || j >= len(d) {
				canonical^ = false
			}
			if j >= len(d) {
				return j, false
			}
			if d[j] == close {
				return j + 1, true
			}
			if d[j] != ',' {
				return j, false
			}
			n := skip_ws(d, j + 1)
			if n != j + 1 {
				canonical^ = false
			}
			j = n
		}
	case 't', 'n', 'f':
		word := d[i] == 't' ? "true" : d[i] == 'n' ? "null" : "false"
		if i + len(word) <= len(d) && string(d[i:][:len(word)]) == word {
			return i + len(word), true
		}
		return i, false
	case:
		return skip_number(d, i, canonical)
	}
}

// === Section: Parser (parse_) ===

// d must hold input already accepted by skip_value.
parse_valid :: proc(d: []u8, i: ^int) -> Value {
	if i^ < 0 || i^ >= len(d) {
		i^ = len(d)
		return Value{}
	}
	i^ = skip_ws(d, i^)
	if i^ >= len(d) {
		return Value{}
	}
	start := i^
	plain := true
	switch d[start] {
	case '"':
		end_s, ok_s := skip_string(d, start, &plain)
		if !ok_s {
			fail("invalid JSON input")
		}
		i^ = end_s
		return Value{kind = .String, raw = string(d[start:i^])}
	case '[':
		base := len(scratch_vals)
		i^ = skip_ws(d, start + 1)
		for i^ < len(d) && d[i^] != ']' {
			before := i^
			v := parse_valid(d, i)
			append(&scratch_vals, v)
			i^ = skip_ws(d, i^)
			if i^ >= len(d) {
				break
			}
			if d[i^] == ',' {
				i^ = skip_ws(d, i^ + 1)
			}
			if i^ <= before {
				i^ = len(d)
				break
			}
		}
		if i^ < len(d) {
			i^ += 1
		}
		out := make_array(scratch_vals[base:])
		resize(&scratch_vals, base)
		return out
	case '{':
		base := len(scratch_mems)
		i^ = skip_ws(d, start + 1)
		for i^ < len(d) && d[i^] != '}' {
			before := i^
			k := i^
			end_k, ok_k := skip_string(d, k, &plain)
			if !ok_k {
				fail("invalid JSON input")
			}
			i^ = end_k
			key := string(d[k:i^])
			i^ = skip_ws(d, i^)
			if i^ >= len(d) || d[i^] != ':' {
				break
			}
			i^ += 1 // ':'
			v := parse_valid(d, i)
			put_member(base, key, v)
			i^ = skip_ws(d, i^)
			if i^ >= len(d) {
				break
			}
			if d[i^] == ',' {
				i^ = skip_ws(d, i^ + 1)
			}
			if i^ <= before {
				i^ = len(d)
				break
			}
		}
		if i^ < len(d) {
			i^ += 1
		}
		out := make_object(scratch_mems[base:])
		resize(&scratch_mems, base)
		return out
	case 't':
		i^ += 4
		return Value{kind = .True}
	case 'f':
		i^ += 5
		return Value{kind = .False}
	case 'n':
		i^ += 4
		return Value{}
	}
	end_n, ok_n := skip_number(d, start, &plain)
	if !ok_n {
		fail("invalid JSON input")
	}
	i^ = end_n
	s := string(d[start:i^])
	n, fast := parse_decimal(s)
	if !fast {
		n, _ = strconv.parse_f64(s)
	}
	return Value{kind = .Number, num = n, raw = s}
}

// Exact for up to 15 digits without exponent: both operands of the division are exact.
parse_decimal :: proc(s: string) -> (f64, bool) {
	mantissa: u64
	scale: f64 = 1
	digits := 0
	dot := false
	negative := len(s) > 0 && s[0] == '-'
	for i in (negative ? 1 : 0) ..< len(s) {
		c := s[i]
		if c == '.' {
			dot = true
			continue
		}
		if c < '0' || c > '9' || digits == 15 {
			return 0, false
		}
		mantissa = mantissa * 10 + u64(c - '0')
		digits += 1
		if dot {
			scale *= 10
		}
	}
	n := f64(mantissa) / scale
	return negative ? -n : n, digits > 0
}

parse_span_checked :: proc(s: string) -> (Value, bool) {
	d := transmute([]u8)s
	canonical := false
	end, ok := skip_value(d, 0, &canonical)
	if !ok || end != len(d) {
		return Value{}, false
	}
	i := 0
	return parse_valid(d, &i), true
}

parse_span :: proc(s: string) -> Value {
	v, _ := parse_span_checked(s)
	return v
}

// === Section: Strings ===

// Decodes a quoted JSON string; escape-free input is returned as a slice.
decode_string :: proc(raw: string) -> string {
	s := raw[1:len(raw) - 1]
	if strings.index_byte(s, '\\') < 0 {
		return s
	}
	hex4 :: proc(s: string, at: int) -> (rune, bool) {
		if at + 4 > len(s) {
			return 0, false
		}
		n, ok := strconv.parse_u64_of_base(s[at:at + 4], 16)
		return rune(n), ok
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c != '\\' || i + 1 >= len(s) {
			strings.write_byte(&b, c)
			continue
		}
		i += 1
		switch s[i] {
		case 'n': strings.write_byte(&b, '\n')
		case 't': strings.write_byte(&b, '\t')
		case 'r': strings.write_byte(&b, '\r')
		case 'b': strings.write_byte(&b, '\b')
		case 'f': strings.write_byte(&b, '\f')
		case 'u':
			r, ok := hex4(s, i + 1)
			if !ok {
				r = utf8.RUNE_ERROR
			} else {
				i += 4
				if r >= 0xd800 && r < 0xdc00 && i + 2 < len(s) && s[i + 1] == '\\' && s[i + 2] == 'u' {
					lo, lok := hex4(s, i + 3)
					if lok && lo >= 0xdc00 && lo < 0xe000 {
						r = 0x10000 + ((r - 0xd800) << 10) + (lo - 0xdc00)
						i += 6
					}
				}
				if r >= 0xd800 && r < 0xe000 {
					r = utf8.RUNE_ERROR
				}
			}
			bytes, n := utf8.encode_rune(r)
			strings.write_bytes(&b, bytes[:n])
		case:
			strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

encode_string :: proc(s: string, allocator := context.temp_allocator) -> string {
	hex := "0123456789abcdef"
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(&b, `\"`)
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case '\t': strings.write_string(&b, `\t`)
		case '\r': strings.write_string(&b, `\r`)
		case '\b': strings.write_string(&b, `\b`)
		case '\f': strings.write_string(&b, `\f`)
		case:
			if c < 0x20 || c == 0x7f {
				strings.write_string(&b, `\u00`)
				strings.write_byte(&b, hex[c >> 4])
				strings.write_byte(&b, hex[c & 15])
			} else {
				strings.write_byte(&b, c)
			}
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

key_equal :: proc(a, b: string) -> bool {
	return a == b || decode_string(a) == decode_string(b)
}

// === Section: Serializer (write_) ===

write_json_string :: proc(raw: string) {
	for i in 0 ..< len(raw) {
		if raw[i] == '\\' || raw[i] == 0x7f || raw[i] < 0x20 {
			put(encode_string(decode_string(raw)))
			return
		}
	}
	put(raw)
}

// jq decNumber formatting for a raw number span containing an exponent.
// Spans without 'e'/'E' (or that are not numbers) are returned unchanged.
format_raw_number :: proc(raw: string, allocator := context.temp_allocator) -> string {
	if len(raw) == 0 || !(raw[0] == '-' || (raw[0] >= '0' && raw[0] <= '9')) {
		return raw
	}
	if strings.index_byte(raw, 'e') < 0 && strings.index_byte(raw, 'E') < 0 {
		return raw
	}
	neg := raw[0] == '-'
	exp_at := len(raw)
	for k in 0 ..< len(raw) {
		if raw[k] == 'e' || raw[k] == 'E' {
			exp_at = k
			break
		}
	}
	mant := raw[(neg ? 1 : 0):exp_at]
	exp_val := 0
	if exp_at < len(raw) {
		es := raw[exp_at + 1:]
		ei := 0
		eneg := false
		if ei < len(es) && (es[ei] == '+' || es[ei] == '-') {
			eneg = es[ei] == '-'
			ei += 1
		}
		ev := 0
		for ; ei < len(es); ei += 1 {
			if es[ei] >= '0' && es[ei] <= '9' {
				ev = ev * 10 + int(es[ei] - '0')
			}
		}
		exp_val = eneg ? -ev : ev
	}
	db := strings.builder_make(allocator)
	frac := 0
	seen_dot := false
	for k in 0 ..< len(mant) {
		if mant[k] == '.' {
			seen_dot = true
		} else {
			strings.write_byte(&db, mant[k])
			if seen_dot {
				frac += 1
			}
		}
	}
	digits := strings.to_string(db)
	lz := 0
	for lz < len(digits) && digits[lz] == '0' {
		lz += 1
	}
	if lz == len(digits) {
		return neg ? "-0" : "0"
	}
	digits = digits[lz:]
	e10 := exp_val - frac
	tz := len(digits)
	for tz > 1 && digits[tz - 1] == '0' {
		tz -= 1
		e10 += 1
	}
	digits = digits[:tz]
	adj := e10 + len(digits) - 1
	b := strings.builder_make(allocator)
	if neg {
		strings.write_byte(&b, '-')
	}
	if e10 > 0 || adj < -6 {
		strings.write_byte(&b, digits[0])
		if len(digits) > 1 {
			strings.write_byte(&b, '.')
			strings.write_string(&b, digits[1:])
		}
		strings.write_byte(&b, 'E')
		if adj >= 0 {
			strings.write_byte(&b, '+')
		}
		tmp: [32]u8
		strings.write_string(&b, strconv.write_int(tmp[:], i64(adj), 10))
	} else if e10 == 0 {
		strings.write_string(&b, digits)
	} else {
		point := len(digits) + e10
		if point > 0 {
			strings.write_string(&b, digits[:point])
			strings.write_byte(&b, '.')
			strings.write_string(&b, digits[point:])
		} else {
			strings.write_string(&b, "0.")
			for _ in 0 ..< -point {
				strings.write_byte(&b, '0')
			}
			strings.write_string(&b, digits)
		}
	}
	return strings.to_string(b)
}

put_raw_number :: proc(raw: string) {
	if strings.index_byte(raw, 'e') < 0 && strings.index_byte(raw, 'E') < 0 {
		put(raw)
		return
	}
	put(format_raw_number(raw))
}

// jq jvp_dtoa_fmt rule: shortest digits s with decpt = exp10+1; fixed iff
// decpt >= -3 and (decpt - ndigits) <= 15, scientific otherwise.
format_number_jvp :: proc(n: f64, buf: []u8) -> string {
	if math.is_nan(n) {
		return "null"
	}
	v := clamp(n, -max(f64), max(f64))
	if v == 0 {
		if math.sign_bit(v) {
			buf[0] = '-'
			buf[1] = '0'
			return string(buf[:2])
		}
		buf[0] = '0'
		return string(buf[:1])
	}
	ebuf: [64]u8
	s := strconv.write_float(ebuf[:], v, 'e', -1, 64)
	neg := len(s) > 0 && s[0] == '-'
	i := (len(s) > 0 && (s[0] == '-' || s[0] == '+')) ? 1 : 0
	digits: [32]u8
	ndigits := 0
	for ; i < len(s) && s[i] != 'e' && s[i] != 'E'; i += 1 {
		if s[i] >= '0' && s[i] <= '9' && ndigits < len(digits) {
			digits[ndigits] = s[i]
			ndigits += 1
		}
	}
	exp_val := 0
	if i < len(s) {
		i += 1
		eneg := false
		if i < len(s) && (s[i] == '+' || s[i] == '-') {
			eneg = s[i] == '-'
			i += 1
		}
		for ; i < len(s); i += 1 {
			if s[i] >= '0' && s[i] <= '9' {
				exp_val = exp_val * 10 + int(s[i] - '0')
			}
		}
		if eneg {
			exp_val = -exp_val
		}
	}
	for ndigits > 1 && digits[ndigits - 1] == '0' {
		ndigits -= 1
	}
	decpt := exp_val + 1
	pos := 0
	if neg {
		buf[pos] = '-'
		pos += 1
	}
	if decpt >= -3 && (decpt - ndigits) <= 15 {
		if decpt <= 0 {
			buf[pos] = '0'
			pos += 1
			buf[pos] = '.'
			pos += 1
			for _ in 0 ..< (-decpt) {
				buf[pos] = '0'
				pos += 1
			}
			copy(buf[pos:], digits[:ndigits])
			pos += ndigits
		} else if decpt >= ndigits {
			copy(buf[pos:], digits[:ndigits])
			pos += ndigits
			for _ in 0 ..< (decpt - ndigits) {
				buf[pos] = '0'
				pos += 1
			}
		} else {
			copy(buf[pos:], digits[:decpt])
			pos += decpt
			buf[pos] = '.'
			pos += 1
			copy(buf[pos:], digits[decpt:ndigits])
			pos += ndigits - decpt
		}
	} else {
		buf[pos] = digits[0]
		pos += 1
		if ndigits > 1 {
			buf[pos] = '.'
			pos += 1
			copy(buf[pos:], digits[1:ndigits])
			pos += ndigits - 1
		}
		buf[pos] = 'e'
		pos += 1
		expv := decpt - 1
		if expv >= 0 {
			buf[pos] = '+'
			pos += 1
		} else {
			buf[pos] = '-'
			pos += 1
			expv = -expv
		}
		if expv < 10 {
			buf[pos] = '0'
			pos += 1
		}
		tmp: [16]u8
		es := strconv.write_int(tmp[:], i64(expv), 10)
		copy(buf[pos:], es)
		pos += len(es)
	}
	return string(buf[:pos])
}

write_number :: proc(n: f64) {
	buf: [64]u8
	put(format_number_jvp(n, buf[:]))
}

newline_indent :: proc(level: int) {
	put("\n")
	for _ in 0 ..< level {
		put("  ")
	}
}

write_value :: proc(v: Value, pretty: bool, level := 0) {
	switch v.kind {
	case .Null: put("null")
	case .False: put("false")
	case .True: put("true")
	case .Number:
		if v.raw != "" {
			put_raw_number(v.raw)
		} else {
			write_number(v.num)
		}
	case .String: write_json_string(v.raw)
	case .Array:
		put("[")
		for e, i in items(v) {
			if i > 0 {
				put(",")
			}
			if pretty {
				newline_indent(level + 1)
			}
			write_value(e, pretty, level + 1)
		}
		if pretty && v.len > 0 {
			newline_indent(level)
		}
		put("]")
	case .Object:
		put("{")
		for &m, i in fields(v) {
			if i > 0 {
				put(",")
			}
			if pretty {
				newline_indent(level + 1)
			}
			write_json_string(m.key)
			put(pretty ? ": " : ":")
			write_value(m.val, pretty, level + 1)
		}
		if pretty && v.len > 0 {
			newline_indent(level)
		}
		put("}")
	}
}
