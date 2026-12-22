package main

import "base:intrinsics"
import "core:c"
import "core:math"
import "core:os"
import "core:simd"
import "core:strconv"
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

// ---------------------------------------------------------------------------
// Buffered output (64 KiB, posix.write)
// ---------------------------------------------------------------------------

Out :: struct {
	buf: [64 * 1024]u8,
	n:   int,
}

g_out: Out
g_stream: Stream
g_input_error: bool

out_flush :: proc() {
	if g_out.n == 0 { return }
	written := 0
	for written < g_out.n {
		nw := posix.write(posix.STDOUT_FILENO, raw_data(g_out.buf[written:g_out.n]), c.size_t(g_out.n - written))
		if nw <= 0 {
			write_stderr("oawk: write error\n")
			os.exit(2)
		}
		written += int(nw)
	}
	g_out.n = 0
}

out_write :: proc(data: []u8) {
	d := data
	for len(d) > 0 {
		if g_out.n == len(g_out.buf) { out_flush() }
		room := len(g_out.buf) - g_out.n
		take := len(d)
		if take > room { take = room }
		copy(g_out.buf[g_out.n:g_out.n + take], d[:take])
		g_out.n += take
		d = d[take:]
	}
}

out_str :: proc(s: string) {
	out_write(transmute([]u8)s)
}

out_byte :: proc(b: u8) {
	if g_out.n == len(g_out.buf) { out_flush() }
	g_out.buf[g_out.n] = b
	g_out.n += 1
}

// ---------------------------------------------------------------------------
// Values
// ---------------------------------------------------------------------------

ValKind :: enum { Num, Str, NumStr, Uninit }

Value :: struct {
	kind:   ValKind,
	i:      i64,
	f:      f64,
	is_int: bool,
	s:      string,
}

v_num_i :: proc(i: i64) -> Value { return Value{kind = .Num, i = i, f = f64(i), is_int = true} }
v_num_f :: proc(f: f64) -> Value { return Value{kind = .Num, f = f, is_int = false} }
v_str :: proc(s: string) -> Value { return Value{kind = .Str, s = s} }
v_uninit :: proc() -> Value { return Value{kind = .Uninit} }

f64_to_i64 :: proc(f: f64) -> i64 {
	if math.is_nan(f) || math.is_inf(f, 0) { return 0 }
	if f >= 9223372036854775808.0 { return 9223372036854775807 }
	if f < -9223372036854775808.0 { return -9223372036854775807 - 1 }
	return i64(f)
}

parse_fast_i64 :: proc(s: string) -> (i64, bool) {
	if len(s) == 0 { return 0, false }
	i := 0
	neg := false
	if s[0] == '+' || s[0] == '-' {
		neg = s[0] == '-'
		i = 1
		if len(s) == 1 { return 0, false }
	}
	limit: u64 = 9223372036854775808 if neg else 9223372036854775807
	v: u64 = 0
	for ; i < len(s); i += 1 {
		c := s[i]
		if c < '0' || c > '9' { return 0, false }
		d := u64(c - '0')
		if v > (limit - d) / 10 { return 0, false }
		v = v * 10 + d
	}
	if neg { return transmute(i64)(~v + 1), true }
	return i64(v), true
}

is_num_ws :: proc(c: u8) -> bool { return c == ' ' || c == '\t' }

trim_num_ws :: proc(s: string) -> string {
	a := 0
	b := len(s)
	for a < b && is_num_ws(s[a]) { a += 1 }
	for b > a && is_num_ws(s[b - 1]) { b -= 1 }
	return s[a:b]
}

// Scan one numeric token (longest valid prefix) starting at from.
num_scan :: proc(s: string, from: int) -> (start, end: int, has_dot, has_exp, ok: bool) {
	i := from
	for i < len(s) && is_num_ws(s[i]) { i += 1 }
	start = i
	if i < len(s) && (s[i] == '+' || s[i] == '-') { i += 1 }
	db := 0
	for i < len(s) && is_digit(s[i]) { i += 1; db += 1 }
	da := 0
	if i < len(s) && s[i] == '.' {
		has_dot = true
		i += 1
		for i < len(s) && is_digit(s[i]) { i += 1; da += 1 }
	}
	if db == 0 && da == 0 { return 0, 0, false, false, false }
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		j := i + 1
		if j < len(s) && (s[j] == '+' || s[j] == '-') { j += 1 }
		ed := 0
		for j < len(s) && is_digit(s[j]) { j += 1; ed += 1 }
		if ed > 0 { has_exp = true; i = j }
	}
	return start, i, has_dot, has_exp, true
}

parse_float_token :: proc(tok: string) -> (f64, bool) {
	p := tok
	neg := false
	if len(p) > 0 {
		if p[0] == '+' {
			p = p[1:]
		} else if p[0] == '-' {
			neg = true
			p = p[1:]
		}
	}
	if len(p) == 0 { return 0, false }
	dot := -1
	for i := 0; i < len(p); i += 1 {
		if p[i] == '.' { dot = i; break }
	}
	fv: f64
	ok: bool
	if dot < 0 || (p[0] != '.' && dot + 1 < len(p) && p[dot + 1] != 'e' && p[dot + 1] != 'E') {
		fv, ok = strconv.parse_f64(p)
	} else {
		buf := make([dynamic]u8, 0, len(p) + 2)
		defer delete(buf)
		if p[0] == '.' { append(&buf, '0') }
		for i := 0; i < len(p); i += 1 {
			c := p[i]
			append(&buf, c)
			if c == '.' && (i + 1 >= len(p) || p[i + 1] == 'e' || p[i + 1] == 'E') {
				append(&buf, '0')
			}
		}
		fv, ok = strconv.parse_f64(string(buf[:]))
	}
	if !ok { return 0, false }
	if neg { fv = -fv }
	return fv, true
}

parse_num_token :: proc(tok: string, has_dot, has_exp: bool) -> (f64, i64, bool, bool) {
	if !has_dot && !has_exp {
		if iv, ok := parse_fast_i64(tok); ok { return f64(iv), iv, true, true }
	}
	fv, ok := parse_float_token(tok)
	if !ok { return 0, 0, false, false }
	return fv, f64_to_i64(fv), false, true
}

// Longest numeric prefix with leading whitespace skipped (AWK to_num).
parse_num_prefix :: proc(s: string) -> (f64, i64, bool, bool) {
	st, en, hd, he, ok := num_scan(s, 0)
	if !ok { return 0, 0, false, false }
	return parse_num_token(s[st:en], hd, he)
}

// True only when the entire trimmed string is a valid number.
parse_num_string :: proc(s: string) -> (f64, i64, bool, bool) {
	t := trim_num_ws(s)
	if len(t) == 0 { return 0, 0, false, false }
	st, en, hd, he, ok := num_scan(t, 0)
	if !ok || st != 0 || en != len(t) { return 0, 0, false, false }
	return parse_num_token(t[st:en], hd, he)
}

v_field :: proc(s: string) -> Value {
	_, _, _, ok := parse_num_string(s)
	if ok { return Value{kind = .NumStr, s = s} }
	return Value{kind = .Str, s = s}
}

val_f64 :: proc(#by_ptr v: Value) -> f64 {
	switch v.kind {
	case .Num:
		if v.is_int { return f64(v.i) }
		return v.f
	case .Str, .NumStr:
		f, _, _, ok := parse_num_prefix(v.s)
		if ok { return f }
		return 0
	case .Uninit:
		return 0
	}
	return 0
}

val_i64 :: proc(#by_ptr v: Value) -> i64 {
	if v.kind == .Num && v.is_int { return v.i }
	return f64_to_i64(val_f64(v))
}

val_is_int :: proc(#by_ptr v: Value) -> bool {
	switch v.kind {
	case .Num:
		return v.is_int
	case .Str, .NumStr:
		_, _, is_int, ok := parse_num_string(v.s)
		return ok && is_int
	case .Uninit:
		return true
	}
	return false
}

truthy :: proc(#by_ptr v: Value) -> bool {
	switch v.kind {
	case .Num:
		if v.is_int { return v.i != 0 }
		return v.f != 0
	case .Str:
		return len(v.s) > 0
	case .NumStr:
		f, _, _, ok := parse_num_string(v.s)
		if ok {
			return f != 0
		}
		return len(v.s) > 0
	case .Uninit:
		return false
	}
	return false
}

g_fmt: [4][128]u8
g_ofmt: string = "%.6g"

strip_plus :: proc(s: string) -> string {
	if len(s) > 0 && s[0] == '+' { return s[1:] }
	return s
}

format_float_ofmt :: proc(buf: []u8, f: f64, spec: string) -> string {
	if len(spec) == 0 || spec[0] != '%' {
		return strip_plus(strconv.write_float(buf, f, 'g', 6, 64))
	}
	i := 1
	for i < len(spec) && (spec[i] == '-' || spec[i] == '+' || spec[i] == ' ' || spec[i] == '0' || spec[i] == '#') { i += 1 }
	for i < len(spec) && spec[i] >= '0' && spec[i] <= '9' { i += 1 }
	prec := -1
	if i < len(spec) && spec[i] == '.' {
		i += 1
		prec = 0
		for i < len(spec) && spec[i] >= '0' && spec[i] <= '9' {
			prec = prec * 10 + int(spec[i] - '0')
			i += 1
		}
	}
	if i >= len(spec) {
		return strip_plus(strconv.write_float(buf, f, 'g', 6, 64))
	}
	if prec < 0 { prec = 6 }
	switch spec[i] {
	case 'f': return strip_plus(strconv.write_float(buf, f, 'f', prec, 64))
	case 'e', 'E': return strip_plus(strconv.write_float(buf, f, 'e', prec, 64))
	case 'g', 'G': return strip_plus(strconv.write_float(buf, f, 'g', prec, 64))
	case 'd': return strip_plus(strconv.write_int(buf, f64_to_i64(f), 10))
	}
	return strip_plus(strconv.write_float(buf, f, 'g', 6, 64))
}

val_str_slot :: proc(#by_ptr v: Value, slot: int) -> string {
	switch v.kind {
	case .Str, .NumStr:
		return v.s
	case .Num:
		buf := g_fmt[slot & 3][:]
		if v.is_int {
			return strip_plus(strconv.write_int(buf, v.i, 10))
		}
		f := v.f
		if f == 0 && transmute(u64)f == (u64(1) << 63) {
			buf[0] = '-'
			buf[1] = '0'
			return string(buf[:2])
		}
		if math.is_nan(f) { return "nan" }
		if math.is_inf(f, 0) { return "inf" if f > 0 else "-inf" }
		if math.trunc(f) == f {
			return strip_plus(strconv.write_float(buf, f, 'g', 30, 64))
		}
		return format_float_ofmt(buf, f, g_ofmt)
	case .Uninit:
		return ""
	}
	return ""
}

val_str :: proc(v: Value) -> string { return val_str_slot(v, 0) }

numeric_operand :: proc(#by_ptr v: Value) -> (f: f64, i: i64, is_int: bool, ok: bool) {
	switch v.kind {
	case .Num:
		if v.is_int { return f64(v.i), v.i, true, true }
		return v.f, f64_to_i64(v.f), false, true
	case .NumStr:
		return parse_num_string(v.s)
	case .Str:
		return 0, 0, false, false
	case .Uninit:
		return 0, 0, true, true
	}
	return 0, 0, false, false
}

cmp_values :: proc(#by_ptr a: Value, #by_ptr b: Value) -> int {
	af, ai, aint, aok := numeric_operand(a)
	bf, bi, bint, bok := numeric_operand(b)
	if aok && bok {
		if aint && bint {
			if ai < bi { return -1 }
			if ai > bi { return 1 }
			return 0
		}
		if af < bf { return -1 }
		if af > bf { return 1 }
		return 0
	}
	return strings.compare(val_str_slot(a, 0), val_str_slot(b, 1))
}

write_stderr :: proc(s: string) {
	_ = posix.write(posix.STDERR_FILENO, raw_data(transmute([]u8)s), c.size_t(len(s)))
}

// ---------------------------------------------------------------------------
// SIMD byte scanning (NEON on ARM64 via #simd[16]u8)
// ---------------------------------------------------------------------------

simd_vec :: proc(b: u8) -> #simd[16]u8 {
	arr: [16]u8
	for &x in arr { x = b }
	return transmute(#simd[16]u8)arr
}

// Find needle in data[from:to]; returns index or -1.
find_byte_vec :: proc(data: []u8, from: int, to: int, vec: #simd[16]u8, needle: u8) -> int {
	i := from
	for i + 16 <= to {
		v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(data[i:])))
		eq := simd.lanes_eq(v, vec)
		if simd.reduce_or(eq) != 0 {
			for j := 0; j < 16; j += 1 {
				if data[i + j] == needle { return i + j }
			}
		}
		i += 16
	}
	for ; i < to; i += 1 {
		if data[i] == needle { return i }
	}
	return -1
}

find_byte :: proc(data: []u8, from: int, needle: u8) -> int {
	return find_byte_vec(data, from, len(data), simd_vec(needle), needle)
}

// Find whichever of needle1/needle2 occurs first in data[from:to].
// Returns (index, which) with which 1 or 2, or (-1, 0).
find2_vec :: proc(data: []u8, from: int, to: int, vec1: #simd[16]u8, n1: u8, vec2: #simd[16]u8, n2: u8) -> (int, int) {
	i := from
	for i + 16 <= to {
		v := intrinsics.unaligned_load((^#simd[16]u8)(raw_data(data[i:])))
		eq1 := simd.lanes_eq(v, vec1)
		eq2 := simd.lanes_eq(v, vec2)
		if simd.reduce_or(simd.bit_or(eq1, eq2)) != 0 {
			for j := 0; j < 16; j += 1 {
				if data[i + j] == n1 { return i + j, 1 }
				if data[i + j] == n2 { return i + j, 2 }
			}
		}
		i += 16
	}
	for ; i < to; i += 1 {
		if data[i] == n1 { return i, 1 }
		if data[i] == n2 { return i, 2 }
	}
	return -1, 0
}

// 16-byte NEON newline scan. Caller guarantees p < limit and >= 16
// readable padding bytes past limit (sentinel '\n'), so the unaligned
// load at any p < limit is in bounds and a newline is always found.
find_nl_simd :: #force_inline proc(d: [^]u8, start: int, v_nl: #simd[16]u8) -> int #no_bounds_check {
	p := start
	for {
		v := intrinsics.unaligned_load((^#simd[16]u8)(&d[p]))
		eq := simd.lanes_eq(v, v_nl)
		w := transmute(#simd[2]u64)eq
		lo := simd.extract(w, 0)
		if lo != 0 { return p + int(intrinsics.count_trailing_zeros(lo) >> 3) }
		hi := simd.extract(w, 1)
		if hi != 0 { return p + 8 + int(intrinsics.count_trailing_zeros(hi) >> 3) }
		p += 16
	}
}

// First index >= start holding fs or '\n'. Same padding guarantee as
// find_nl_simd; the '\n' sentinel past limit terminates the scan.
skip_field_simd :: #force_inline proc(d: [^]u8, start: int, v_fs, v_nl: #simd[16]u8) -> int #no_bounds_check {
	p := start
	for {
		v := intrinsics.unaligned_load((^#simd[16]u8)(&d[p]))
		eq := simd.bit_or(simd.lanes_eq(v, v_fs), simd.lanes_eq(v, v_nl))
		w := transmute(#simd[2]u64)eq
		lo := simd.extract(w, 0)
		if lo != 0 { return p + int(intrinsics.count_trailing_zeros(lo) >> 3) }
		hi := simd.extract(w, 1)
		if hi != 0 { return p + 8 + int(intrinsics.count_trailing_zeros(hi) >> 3) }
		p += 16
	}
}

// Extract 1-based field k from line data[ls:le] split on single-byte fs.
// Returns (start, end, ok).
extract_field :: proc(data: []u8, ls: int, le: int, fs_vec: #simd[16]u8, fs: u8, k: int) -> (int, int, bool) {
	if k == 0 { return ls, le, true }
	cur := ls
	start := ls
	for f := 1; f < k; f += 1 {
		idx := find_byte_vec(data, cur, le, fs_vec, fs)
		if idx < 0 { return 0, 0, false }
		start = idx + 1
		cur = idx + 1
	}
	end := find_byte_vec(data, start, le, fs_vec, fs)
	if end < 0 { end = le }
	return start, end, true
}

// ---------------------------------------------------------------------------
// String sort (quicksort, avoids stdlib sort flavour differences)
// ---------------------------------------------------------------------------

sort_strings :: proc(a: []string) {
	if len(a) < 2 { return }
	qs_strings(a, 0, len(a) - 1)
}

qs_strings :: proc(a: []string, lo: int, hi: int) {
	if lo >= hi { return }
	pivot := a[(lo + hi) / 2]
	i := lo
	j := hi
	for i <= j {
		for strings.compare(a[i], pivot) < 0 { i += 1 }
		for strings.compare(a[j], pivot) > 0 { j -= 1 }
		if i <= j {
			tmp := a[i]
			a[i] = a[j]
			a[j] = tmp
			i += 1
			j -= 1
		}
	}
	if lo < j { qs_strings(a, lo, j) }
	if i < hi { qs_strings(a, i, hi) }
}

// ---------------------------------------------------------------------------
// Flat open-addressed string -> i64 map (freq fast path)
// ---------------------------------------------------------------------------

// AoS entry: used/hash/key/val share one cache line per probe.
FreqEntry :: struct {
	hash:     u64,
	key_word: u64,
	key:      string,
	val:      i64,
	used:     bool,
}

FlatMap :: struct {
	entries: []FreqEntry,
	cap:     int,
	count:   int,
}

fm_mix :: proc(word: u64, klen: int) -> u64 {
	h := (word ~ (u64(klen) * 0x9e3779b97f4a7c15)) * 0xff51afd7ed558ccd
	h ~= h >> 33
	h *= 0xff51afd7ed558ccd
	h ~= h >> 33
	return h
}

fm_word_str :: proc(s: string) -> u64 {
	word: u64 = 0
	for i := 0; i < len(s) && i < 8; i += 1 {
		word |= u64(s[i]) << uint(i * 8)
	}
	return word
}

fm_hash_str :: proc(s: string) -> u64 {
	if len(s) <= 8 { return fm_mix(fm_word_str(s), len(s)) }
	h: u64 = 1469598103934665603
	for i := 0; i < len(s); i += 1 {
		h ~= u64(s[i])
		h *= 1099511628211
	}
	h ~= h >> 33
	h *= 0xff51afd7ed558ccd
	h ~= h >> 33
	return h
}

// Hash key bytes d[cur:cur+klen]; also returns the masked little-endian
// word for klen <= 8 (0 otherwise). total is len(data) incl. sentinel.
fm_hash_bytes :: proc(d: [^]u8, cur: int, klen: int, total: int) -> (u64, u64) {
	if klen <= 8 {
		word: u64 = 0
		if klen == 8 && cur + 8 <= total {
			word = intrinsics.unaligned_load((^u64)(&d[cur]))
		} else if klen > 0 && cur + 8 <= total {
			word = intrinsics.unaligned_load((^u64)(&d[cur])) & ((u64(1) << uint(klen * 8)) - 1)
		} else {
			for i := 0; i < klen; i += 1 {
				word |= u64(d[cur + i]) << uint(i * 8)
			}
		}
		return fm_mix(word, klen), word
	}
	h: u64 = 1469598103934665603
	for i := cur; i < cur + klen; i += 1 {
		h ~= u64(d[i])
		h *= 1099511628211
	}
	h ~= h >> 33
	h *= 0xff51afd7ed558ccd
	h ~= h >> 33
	return h, 0
}

fm_init :: proc(cap_pow2: int) -> FlatMap {
	return FlatMap{entries = make([]FreqEntry, cap_pow2), cap = cap_pow2}
}

// cold: rehash uses stored hashes, no recomputation.
fm_grow :: proc(fm: ^FlatMap) {
	old := fm.entries
	new_cap := fm.cap * 2
	fm.entries = make([]FreqEntry, new_cap)
	fm.cap = new_cap
	mask := u64(new_cap - 1)
	for idx := 0; idx < len(old); idx += 1 {
		e := old[idx]
		if !e.used { continue }
		pos := e.hash & mask
		for fm.entries[pos].used { pos = (pos + 1) & mask }
		fm.entries[pos] = e
	}
}

fm_inc :: proc(fm: ^FlatMap, key: string) {
	if fm.count * 10 > fm.cap * 7 { fm_grow(fm) }
	mask := u64(fm.cap - 1)
	h := fm_hash_str(key)
	word := fm_word_str(key) if len(key) <= 8 else 0
	pos := int(h & mask)
	for {
		e := &fm.entries[pos]
		if !e.used {
			e.used = true
			e.hash = h
			e.key_word = word
			// Clone only on first insert: stream buffers are overwritten.
			e.key = strings.clone(key) if len(key) > 0 else ""
			e.val = 1
			fm.count += 1
			return
		}
		same := false
		if len(key) <= 8 {
			same = e.key_word == word && len(e.key) == len(key)
		} else {
			same = e.key == key
		}
		if e.hash == h && same {
			e.val += 1
			return
		}
		pos = int((u64(pos) + 1) & mask)
	}
}

// Add src counts into dst (parallel freq merge). Stored hash/word are
// reused; on insert the key string is transferred, not cloned.
fm_merge :: proc(dst: ^FlatMap, src: ^FlatMap) {
	for ei := 0; ei < src.cap; ei += 1 {
		e := src.entries[ei]
		if !e.used { continue }
		if dst.count * 10 > dst.cap * 7 { fm_grow(dst) }
		mask := u64(dst.cap - 1)
		pos := int(e.hash & mask)
		klen := len(e.key)
		for {
			de := &dst.entries[pos]
			if !de.used {
				de^ = e
				dst.count += 1
				break
			}
			same := false
			if de.hash == e.hash {
				if klen <= 8 {
					same = de.key_word == e.key_word && len(de.key) == klen
				} else {
					same = de.key == e.key
				}
			}
			if same {
				de.val += e.val
				break
			}
			pos = int((u64(pos) + 1) & mask)
		}
	}
}

// ---------------------------------------------------------------------------
// Lexer
// ---------------------------------------------------------------------------

TokKind :: enum {
	EOF, NL, IDENT, NUMBER, STRING, REGEX,
	LBRACE, RBRACE, LPAREN, RPAREN, LBRACKET, RBRACKET, COMMA, SEMI, DOLLAR,
	PLUS, MINUS, STAR, SLASH, PERCENT,
	ASSIGN, PLUSEQ, MINUSEQ, STARTEQ, SLASHEQ, PERCENTEQ,
	EQ, NE, LT, LE, GT, GE, AND, OR, NOT, INC, DEC, TILDE, NOTTILDE,
}

Token :: struct {
	kind: TokKind,
	text: string,
}

Lexer :: struct {
	src:           string,
	pos:           int,
	prev_operand:  bool,
}

lex_panic :: proc(msg: string) {
	write_stderr("oawk: ")
	write_stderr(msg)
	write_stderr("\n")
	os.exit(2)
}

is_digit :: proc(c: u8) -> bool { return c >= '0' && c <= '9' }
is_alpha :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}
is_alnum :: proc(c: u8) -> bool { return is_alpha(c) || is_digit(c) }

set_tok :: proc(lx: ^Lexer, kind: TokKind, text: string) -> Token {
	#partial switch kind {
	case .IDENT, .NUMBER, .STRING, .REGEX, .RPAREN, .RBRACKET, .INC, .DEC:
		lx.prev_operand = true
	case:
		lx.prev_operand = false
	}
	return Token{kind = kind, text = text}
}

unescape_char :: proc(c: u8) -> u8 {
	switch c {
	case 'n': return '\n'
	case 't': return '\t'
	case 'r': return '\r'
	case 'b': return '\b'
	case 'f': return '\f'
	case 'v': return '\v'
	case 'a': return '\a'
	}
	return c
}

hex_val :: proc(c: u8) -> u8 {
	if c >= '0' && c <= '9' { return c - '0' }
	if c >= 'a' && c <= 'f' { return c - 'a' + 10 }
	if c >= 'A' && c <= 'F' { return c - 'A' + 10 }
	return 0
}

lexer_next :: proc(lx: ^Lexer) -> Token {
	src := lx.src
	for {
		if lx.pos >= len(src) { return set_tok(lx, .EOF, "") }
		c := src[lx.pos]
		if c == ' ' || c == '\t' || c == '\r' {
			lx.pos += 1
			continue
		}
		if c == '#' {
			for lx.pos < len(src) && src[lx.pos] != '\n' { lx.pos += 1 }
			continue
		}
		break
	}
	c := src[lx.pos]

	if c == '\n' {
		lx.pos += 1
		return set_tok(lx, .NL, "")
	}

	// Identifier / keyword.
	if is_alpha(c) {
		start := lx.pos
		for lx.pos < len(src) && is_alnum(src[lx.pos]) { lx.pos += 1 }
		return set_tok(lx, .IDENT, src[start:lx.pos])
	}

	// Number.
	if is_digit(c) || (c == '.' && lx.pos + 1 < len(src) && is_digit(src[lx.pos + 1])) {
		start := lx.pos
		for lx.pos < len(src) && is_digit(src[lx.pos]) { lx.pos += 1 }
		if lx.pos < len(src) && src[lx.pos] == '.' {
			lx.pos += 1
			for lx.pos < len(src) && is_digit(src[lx.pos]) { lx.pos += 1 }
		}
		if lx.pos < len(src) && (src[lx.pos] == 'e' || src[lx.pos] == 'E') {
			save := lx.pos
			lx.pos += 1
			if lx.pos < len(src) && (src[lx.pos] == '+' || src[lx.pos] == '-') { lx.pos += 1 }
			if lx.pos < len(src) && is_digit(src[lx.pos]) {
				for lx.pos < len(src) && is_digit(src[lx.pos]) { lx.pos += 1 }
			} else {
				lx.pos = save
			}
		}
		return set_tok(lx, .NUMBER, src[start:lx.pos])
	}

	// String literal (decoded).
	if c == '"' {
		lx.pos += 1
		buf := make([dynamic]u8, 0, 16)
		for lx.pos < len(src) {
			ch := src[lx.pos]
			lx.pos += 1
			if ch == '"' { break }
			if ch == '\\' && lx.pos < len(src) {
				e := src[lx.pos]
				lx.pos += 1
				if e == 'x' && lx.pos + 1 < len(src) + 0 && lx.pos + 1 < len(src) {
					append(&buf, hex_val(src[lx.pos]) * 16 + hex_val(src[lx.pos + 1]))
					lx.pos += 2
				} else if e >= '0' && e <= '7' {
					v := u16(e - '0')
					for k := 0; k < 2 && lx.pos < len(src) && src[lx.pos] >= '0' && src[lx.pos] <= '7'; k += 1 {
						v = v * 8 + u16(src[lx.pos] - '0')
						lx.pos += 1
					}
					append(&buf, u8(v))
				} else {
					append(&buf, unescape_char(e))
				}
			} else {
				append(&buf, ch)
			}
		}
		return set_tok(lx, .STRING, string(buf[:]))
	}

	// Regex literal vs division.
	if c == '/' && !lx.prev_operand {
		lx.pos += 1
		start := lx.pos
		in_class := false
		for lx.pos < len(src) {
			ch := src[lx.pos]
			if ch == '\\' && lx.pos + 1 < len(src) {
				lx.pos += 2
				continue
			}
			if ch == '[' { in_class = true }
			if ch == ']' { in_class = false }
			if ch == '/' && !in_class { break }
			if ch == '\n' { break }
			lx.pos += 1
		}
		text := src[start:lx.pos]
		if lx.pos < len(src) && src[lx.pos] == '/' { lx.pos += 1 }
		return set_tok(lx, .REGEX, text)
	}

	// Symbols.
	lx.pos += 1
	switch c {
	case '{': return set_tok(lx, .LBRACE, "")
	case '}': return set_tok(lx, .RBRACE, "")
	case '(': return set_tok(lx, .LPAREN, "")
	case ')': return set_tok(lx, .RPAREN, "")
	case '[': return set_tok(lx, .LBRACKET, "")
	case ']': return set_tok(lx, .RBRACKET, "")
	case ',': return set_tok(lx, .COMMA, "")
	case ';': return set_tok(lx, .SEMI, "")
	case '$': return set_tok(lx, .DOLLAR, "")
	case '~': return set_tok(lx, .TILDE, "")
	case '%':
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .PERCENTEQ, "") }
		return set_tok(lx, .PERCENT, "")
	case '*':
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .STARTEQ, "") }
		return set_tok(lx, .STAR, "")
	case '/':
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .SLASHEQ, "") }
		return set_tok(lx, .SLASH, "")
	case '+':
		if lx.pos < len(src) && src[lx.pos] == '+' { lx.pos += 1; return set_tok(lx, .INC, "") }
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .PLUSEQ, "") }
		return set_tok(lx, .PLUS, "")
	case '-':
		if lx.pos < len(src) && src[lx.pos] == '-' { lx.pos += 1; return set_tok(lx, .DEC, "") }
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .MINUSEQ, "") }
		return set_tok(lx, .MINUS, "")
	case '=':
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .EQ, "") }
		return set_tok(lx, .ASSIGN, "")
	case '!':
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .NE, "") }
		if lx.pos < len(src) && src[lx.pos] == '~' { lx.pos += 1; return set_tok(lx, .NOTTILDE, "") }
		return set_tok(lx, .NOT, "")
	case '<':
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .LE, "") }
		return set_tok(lx, .LT, "")
	case '>':
		if lx.pos < len(src) && src[lx.pos] == '=' { lx.pos += 1; return set_tok(lx, .GE, "") }
		return set_tok(lx, .GT, "")
	case '&':
		if lx.pos < len(src) && src[lx.pos] == '&' { lx.pos += 1; return set_tok(lx, .AND, "") }
	case '|':
		if lx.pos < len(src) && src[lx.pos] == '|' { lx.pos += 1; return set_tok(lx, .OR, "") }
	}
	lex_panic("oawk: syntax error: unexpected character")
	return set_tok(lx, .EOF, "")
}

// ---------------------------------------------------------------------------
// AST
// ---------------------------------------------------------------------------

ExprKind :: enum { NUM, STR, REGEX, VAR, FIELD_CONST, FIELD_DYN, INDEX, BINARY, UNARY, ASSIGN, CALL }
BinOp :: enum { ADD, SUB, MUL, DIV, MOD, EQ, NE, LT, LE, GT, GE, AND, OR, MATCH, NOTMATCH, CAT }
UnaryOp :: enum { NEG, POS, NOT, PREINC, PREDEC, POSTINC, POSTDEC }
AssignOp :: enum { EQ, ADD, SUB, MUL, DIV, MOD }

Expr :: struct {
	kind:      ExprKind,
	num_f:     f64,
	num_i:     i64,
	is_int:    bool,
	str:       string,
	name:      string,
	field_idx: int,
	op:        BinOp,
	uop:       UnaryOp,
	aop:       AssignOp,
	left:      ^Expr,
	right:     ^Expr,
	index:     ^Expr,
	args:      [dynamic]^Expr,
}

StmtKind :: enum { BLOCK, EXPR, IF, WHILE, FOR_IN, PRINT, BREAK, CONTINUE, NEXT, EXIT }

Stmt :: struct {
	kind:     StmtKind,
	stmts:    [dynamic]^Stmt,
	expr:     ^Expr,
	cond:     ^Expr,
	then_s:   ^Stmt,
	else_s:   ^Stmt,
	body:     ^Stmt,
	args:     [dynamic]^Expr,
	var_name: string,
	arr_name: string,
}

RuleKind :: enum { MAIN, BEGIN, END }

Rule :: struct {
	kind:    RuleKind,
	pattern: ^Expr,
	action:  ^Stmt,
}

Program :: struct {
	rules: [dynamic]Rule,
}

new_expr :: proc(kind: ExprKind) -> ^Expr {
	e := new(Expr)
	e.kind = kind
	return e
}

new_stmt :: proc(kind: StmtKind) -> ^Stmt {
	s := new(Stmt)
	s.kind = kind
	return s
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

Parser :: struct {
	lx:  Lexer,
	tok: Token,
}

p_advance :: proc(p: ^Parser) { p.tok = lexer_next(&p.lx) }

p_expect :: proc(p: ^Parser, kind: TokKind) {
	if p.tok.kind != kind { lex_panic("oawk: syntax error: unexpected token") }
	p_advance(p)
}

p_skip_nl :: proc(p: ^Parser) {
	for p.tok.kind == .NL { p_advance(p) }
}

p_skip_sep :: proc(p: ^Parser) {
	for p.tok.kind == .NL || p.tok.kind == .SEMI { p_advance(p) }
}

parse_program :: proc(src: string) -> Program {
	p := Parser{lx = Lexer{src = src}}
	p_advance(&p)
	prog := Program{}
	for {
		p_skip_sep(&p)
		if p.tok.kind == .EOF { break }
		rule := Rule{kind = .MAIN}
		if p.tok.kind == .IDENT && p.tok.text == "BEGIN" {
			p_advance(&p)
			rule.kind = .BEGIN
			p_skip_nl(&p)
			rule.action = parse_block(&p)
			append(&prog.rules, rule)
			continue
		}
		if p.tok.kind == .IDENT && p.tok.text == "END" {
			p_advance(&p)
			rule.kind = .END
			p_skip_nl(&p)
			rule.action = parse_block(&p)
			append(&prog.rules, rule)
			continue
		}
		if p.tok.kind == .LBRACE {
			rule.action = parse_block(&p)
			append(&prog.rules, rule)
			continue
		}
		rule.pattern = parse_assign(&p)
		p_skip_nl(&p)
		if p.tok.kind == .LBRACE {
			rule.action = parse_block(&p)
		}
		append(&prog.rules, rule)
	}
	return prog
}

parse_block :: proc(p: ^Parser) -> ^Stmt {
	p_expect(p, .LBRACE)
	s := new_stmt(.BLOCK)
	for {
		p_skip_sep(p)
		if p.tok.kind == .RBRACE { break }
		if p.tok.kind == .EOF { lex_panic("oawk: syntax error: unterminated block") }
		st := parse_stmt(p)
		if st != nil { append(&s.stmts, st) }
	}
	p_expect(p, .RBRACE)
	return s
}

parse_stmt :: proc(p: ^Parser) -> ^Stmt {
	p_skip_sep(p)
	if p.tok.kind == .LBRACE { return parse_block(p) }
	if p.tok.kind == .RBRACE || p.tok.kind == .EOF { return nil }
	if p.tok.kind == .IDENT {
		switch p.tok.text {
		case "if":
			p_advance(p)
			p_expect(p, .LPAREN)
			s := new_stmt(.IF)
			p_skip_nl(p)
			s.cond = parse_assign(p)
			p_skip_nl(p)
			p_expect(p, .RPAREN)
			s.then_s = parse_stmt(p)
			p_skip_sep(p)
			if p.tok.kind == .IDENT && p.tok.text == "else" {
				p_advance(p)
				s.else_s = parse_stmt(p)
			}
			return s
		case "while":
			p_advance(p)
			p_expect(p, .LPAREN)
			s := new_stmt(.WHILE)
			p_skip_nl(p)
			s.cond = parse_assign(p)
			p_skip_nl(p)
			p_expect(p, .RPAREN)
			s.body = parse_stmt(p)
			return s
		case "for":
			p_advance(p)
			p_expect(p, .LPAREN)
			p_skip_nl(p)
			s := new_stmt(.FOR_IN)
			if p.tok.kind != .IDENT { lex_panic("oawk: syntax error: for-in expected") }
			s.var_name = p.tok.text
			p_advance(p)
			if !(p.tok.kind == .IDENT && p.tok.text == "in") { lex_panic("oawk: syntax error: expected 'in'") }
			p_advance(p)
			if p.tok.kind != .IDENT { lex_panic("oawk: syntax error: array name expected") }
			s.arr_name = p.tok.text
			p_advance(p)
			p_skip_nl(p)
			p_expect(p, .RPAREN)
			s.body = parse_stmt(p)
			return s
		case "print":
			p_advance(p)
			s := new_stmt(.PRINT)
			if p.tok.kind == .NL || p.tok.kind == .SEMI || p.tok.kind == .RBRACE || p.tok.kind == .EOF {
				// bare print
			} else if p.tok.kind == .LPAREN {
				p_advance(p)
				p_skip_nl(p)
				if p.tok.kind != .RPAREN {
					for {
						append(&s.args, parse_assign(p))
						if p.tok.kind == .COMMA { p_advance(p); p_skip_nl(p); continue }
						break
					}
				}
				p_skip_nl(p)
				p_expect(p, .RPAREN)
				for p.tok.kind == .COMMA {
					p_advance(p)
					p_skip_nl(p)
					append(&s.args, parse_assign(p))
				}
			} else {
				for {
					append(&s.args, parse_assign(p))
					if p.tok.kind == .COMMA { p_advance(p); p_skip_nl(p); continue }
					break
				}
			}
			return s
		case "break":
			p_advance(p)
			return new_stmt(.BREAK)
		case "continue":
			p_advance(p)
			return new_stmt(.CONTINUE)
		case "next":
			p_advance(p)
			return new_stmt(.NEXT)
		case "exit":
			p_advance(p)
			s := new_stmt(.EXIT)
			if p.tok.kind != .NL && p.tok.kind != .SEMI && p.tok.kind != .RBRACE && p.tok.kind != .EOF {
				s.expr = parse_assign(p)
			}
			return s
		}
	}
	s := new_stmt(.EXPR)
	s.expr = parse_assign(p)
	return s
}

parse_assign :: proc(p: ^Parser) -> ^Expr {
	left := parse_or(p)
	aop: AssignOp
	#partial switch p.tok.kind {
	case .ASSIGN: aop = .EQ
	case .PLUSEQ: aop = .ADD
	case .MINUSEQ: aop = .SUB
	case .STARTEQ: aop = .MUL
	case .SLASHEQ: aop = .DIV
	case .PERCENTEQ: aop = .MOD
	case: return left
	}
	p_advance(p)
	p_skip_nl(p)
	right := parse_assign(p)
	e := new_expr(.ASSIGN)
	e.aop = aop
	e.left = left
	e.right = right
	return e
}

bin_node :: proc(op: BinOp, l: ^Expr, r: ^Expr) -> ^Expr {
	e := new_expr(.BINARY)
	e.op = op
	e.left = l
	e.right = r
	return e
}

parse_or :: proc(p: ^Parser) -> ^Expr {
	left := parse_and(p)
	for p.tok.kind == .OR {
		p_advance(p)
		p_skip_nl(p)
		left = bin_node(.OR, left, parse_and(p))
	}
	return left
}

parse_and :: proc(p: ^Parser) -> ^Expr {
	left := parse_match(p)
	for p.tok.kind == .AND {
		p_advance(p)
		p_skip_nl(p)
		left = bin_node(.AND, left, parse_match(p))
	}
	return left
}

parse_match :: proc(p: ^Parser) -> ^Expr {
	left := parse_cmp(p)
	for p.tok.kind == .TILDE || p.tok.kind == .NOTTILDE {
		op: BinOp = .MATCH
		if p.tok.kind == .NOTTILDE { op = .NOTMATCH }
		p_advance(p)
		p_skip_nl(p)
		left = bin_node(op, left, parse_cmp(p))
	}
	return left
}

can_start_concat :: proc(t: Token) -> bool {
	#partial switch t.kind {
	case .IDENT:
		return t.text != "else"
	case .NUMBER, .STRING, .REGEX, .DOLLAR, .LPAREN, .INC, .DEC, .NOT:
		return true
	}
	return false
}

parse_concat :: proc(p: ^Parser) -> ^Expr {
	left := parse_add(p)
	for can_start_concat(p.tok) {
		right := parse_add(p)
		left = bin_node(.CAT, left, right)
	}
	return left
}

parse_cmp :: proc(p: ^Parser) -> ^Expr {
	left := parse_concat(p)
	for {
		op: BinOp
		#partial switch p.tok.kind {
		case .EQ: op = .EQ
		case .NE: op = .NE
		case .LT: op = .LT
		case .LE: op = .LE
		case .GT: op = .GT
		case .GE: op = .GE
		case: return left
		}
		p_advance(p)
		p_skip_nl(p)
		left = bin_node(op, left, parse_concat(p))
	}
}

parse_add :: proc(p: ^Parser) -> ^Expr {
	left := parse_mul(p)
	for p.tok.kind == .PLUS || p.tok.kind == .MINUS {
		op: BinOp = .ADD
		if p.tok.kind == .MINUS { op = .SUB }
		p_advance(p)
		p_skip_nl(p)
		left = bin_node(op, left, parse_mul(p))
	}
	return left
}

parse_mul :: proc(p: ^Parser) -> ^Expr {
	left := parse_unary(p)
	for p.tok.kind == .STAR || p.tok.kind == .SLASH || p.tok.kind == .PERCENT {
		op: BinOp = .MUL
		if p.tok.kind == .SLASH { op = .DIV }
		if p.tok.kind == .PERCENT { op = .MOD }
		p_advance(p)
		p_skip_nl(p)
		left = bin_node(op, left, parse_unary(p))
	}
	return left
}

parse_unary :: proc(p: ^Parser) -> ^Expr {
	#partial switch p.tok.kind {
	case .MINUS:
		p_advance(p)
		e := new_expr(.UNARY)
		e.uop = .NEG
		e.left = parse_unary(p)
		return e
	case .PLUS:
		p_advance(p)
		e := new_expr(.UNARY)
		e.uop = .POS
		e.left = parse_unary(p)
		return e
	case .NOT:
		p_advance(p)
		e := new_expr(.UNARY)
		e.uop = .NOT
		e.left = parse_unary(p)
		return e
	case .INC:
		p_advance(p)
		e := new_expr(.UNARY)
		e.uop = .PREINC
		e.left = parse_unary(p)
		return e
	case .DEC:
		p_advance(p)
		e := new_expr(.UNARY)
		e.uop = .PREDEC
		e.left = parse_unary(p)
		return e
	case .DOLLAR:
		p_advance(p)
		operand := parse_postfix(p)
		if operand.kind == .NUM && operand.is_int {
			e := new_expr(.FIELD_CONST)
			e.field_idx = int(operand.num_i)
			return e
		}
		e := new_expr(.FIELD_DYN)
		e.index = operand
		return e
	}
	return parse_postfix(p)
}

parse_postfix :: proc(p: ^Parser) -> ^Expr {
	e := parse_primary(p)
	for p.tok.kind == .INC || p.tok.kind == .DEC {
		ne := new_expr(.UNARY)
		if p.tok.kind == .INC { ne.uop = .POSTINC } else { ne.uop = .POSTDEC }
		ne.left = e
		e = ne
		p_advance(p)
	}
	return e
}

parse_primary :: proc(p: ^Parser) -> ^Expr {
	#partial switch p.tok.kind {
	case .NUMBER:
		e := new_expr(.NUM)
		e.str = p.tok.text
		if iv, ok := parse_fast_i64(p.tok.text); ok && iv >= -9007199254740992 && iv <= 9007199254740992 {
			e.is_int = true
			e.num_i = iv
			e.num_f = f64(iv)
		} else if iv, ok := parse_fast_i64(p.tok.text); ok {
			fv := f64(iv)
			e.num_f = fv
			e.num_i = f64_to_i64(fv)
		} else {
			fv, _ := strconv.parse_f64(p.tok.text)
			e.num_f = fv
			e.num_i = f64_to_i64(fv)
		}
		p_advance(p)
		return e
	case .STRING:
		e := new_expr(.STR)
		e.str = p.tok.text
		p_advance(p)
		return e
	case .REGEX:
		e := new_expr(.REGEX)
		e.str = p.tok.text
		p_advance(p)
		return e
	case .LPAREN:
		p_advance(p)
		p_skip_nl(p)
		e := parse_assign(p)
		p_skip_nl(p)
		p_expect(p, .RPAREN)
		return e
	case .IDENT:
		name := p.tok.text
		p_advance(p)
		if p.tok.kind == .LPAREN {
			p_advance(p)
			e := new_expr(.CALL)
			e.name = name
			p_skip_nl(p)
			if p.tok.kind != .RPAREN {
				for {
					append(&e.args, parse_assign(p))
					p_skip_nl(p)
					if p.tok.kind == .COMMA { p_advance(p); p_skip_nl(p); continue }
					break
				}
			}
			p_skip_nl(p)
			p_expect(p, .RPAREN)
			return e
		}
		if name == "length" && p.tok.kind != .ASSIGN && p.tok.kind != .PLUSEQ && p.tok.kind != .INC && p.tok.kind != .DEC && p.tok.kind != .LBRACKET {
			e := new_expr(.CALL)
			e.name = "length"
			return e
		}
		if p.tok.kind == .LBRACKET {
			p_advance(p)
			p_skip_nl(p)
			e := new_expr(.INDEX)
			e.name = name
			e.index = parse_assign(p)
			p_skip_nl(p)
			p_expect(p, .RBRACKET)
			return e
		}
		e := new_expr(.VAR)
		e.name = name
		return e
	}
	lex_panic("oawk: syntax error: expected expression")
	return new_expr(.NUM)
}

// ---------------------------------------------------------------------------
// Minimal backtracking regex (bytes): literals, ., classes, escapes,
// quantifiers * + ? {n,m}, anchors ^ $.
// ---------------------------------------------------------------------------

ReKind :: enum { Char, Any, Class, BOL, EOL }

ReAtom :: struct {
	kind: ReKind,
	ch:   u8,
	cls:  [256]bool,
	lo:   int,
	hi:   int, // -1 = unbounded
}

re_add_range :: proc(at: ^ReAtom, lo: u8, hi: u8) {
	v := int(lo)
	for v <= int(hi) {
		at.cls[v] = true
		v += 1
	}
}

re_class_escape :: proc(at: ^ReAtom, e: u8) -> bool {
	switch e {
	case 'd':
		re_add_range(at, '0', '9')
	case 'w':
		re_add_range(at, 'a', 'z')
		re_add_range(at, 'A', 'Z')
		re_add_range(at, '0', '9')
		at.cls['_'] = true
	case 's':
		at.cls[' '] = true
		at.cls['\t'] = true
		at.cls['\n'] = true
		at.cls['\r'] = true
	case 'D', 'W', 'S':
		tmp := ReAtom{}
		re_class_escape(&tmp, e + 32)
		for i := 0; i < 256; i += 1 { at.cls[i] = !tmp.cls[i] }
	case:
		return false
	}
	return true
}

compile_regex_old :: proc(pat: string) -> []ReAtom {
	atoms := make([dynamic]ReAtom, 0, 8)
	i := 0
	for i < len(pat) {
		at := ReAtom{kind = .Char, lo = 1, hi = 1}
		c := pat[i]
		i += 1
		quantifiable := true
		if c == '^' {
			at.kind = .BOL
			quantifiable = false
		} else if c == '$' {
			at.kind = .EOL
			quantifiable = false
		} else if c == '.' {
			at.kind = .Any
		} else if c == '[' {
			at.kind = .Class
			neg := false
			if i < len(pat) && pat[i] == '^' {
				neg = true
				i += 1
			}
			first := true
			for i < len(pat) {
				cc := pat[i]
				if cc == ']' && !first {
					i += 1
					break
				}
				first = false
				lo_ch := cc
				i += 1
				if cc == '\\' && i < len(pat) {
					e := pat[i]
					i += 1
					if re_class_escape(&at, e) { continue }
					lo_ch = unescape_char(e)
				}
				if i + 1 < len(pat) && pat[i] == '-' && pat[i + 1] != ']' {
					i += 1
					hi_ch := pat[i]
					i += 1
					if hi_ch == '\\' && i < len(pat) {
						hi_ch = unescape_char(pat[i])
						i += 1
					}
					re_add_range(&at, lo_ch, hi_ch)
				} else {
					at.cls[lo_ch] = true
				}
			}
			if neg {
				for k := 0; k < 256; k += 1 { at.cls[k] = !at.cls[k] }
			}
		} else if c == '\\' && i < len(pat) {
			e := pat[i]
			i += 1
			if re_class_escape(&at, e) {
				at.kind = .Class
			} else {
				at.kind = .Char
				at.ch = unescape_char(e)
			}
		} else {
			at.kind = .Char
			at.ch = c
		}
		if quantifiable && i < len(pat) {
			q := pat[i]
			if q == '*' {
				at.lo = 0
				at.hi = -1
				i += 1
			} else if q == '+' {
				at.lo = 1
				at.hi = -1
				i += 1
			} else if q == '?' {
				at.lo = 0
				at.hi = 1
				i += 1
			} else if q == '{' {
				// Try {n}, {n,}, {n,m}; otherwise literal '{' handling is skipped.
				j := i + 1
				lo_v := 0
				lo_ok := false
				for j < len(pat) && pat[j] >= '0' && pat[j] <= '9' {
					lo_v = lo_v * 10 + int(pat[j] - '0')
					lo_ok = true
					j += 1
				}
				hi_v := lo_v
				valid := lo_ok
				if valid && j < len(pat) && pat[j] == ',' {
					j += 1
					hi_v = -1
					for j < len(pat) && pat[j] >= '0' && pat[j] <= '9' {
						if hi_v < 0 { hi_v = 0 }
						hi_v = hi_v * 10 + int(pat[j] - '0')
						j += 1
					}
				}
				if valid && j < len(pat) && pat[j] == '}' {
					at.lo = lo_v
					at.hi = hi_v
					i = j + 1
				}
			}
			// Lazy marker: consume following '?'.
			if (q == '*' || q == '+' || q == '?') && i < len(pat) && pat[i] == '?' { i += 1 }
		}
		append(&atoms, at)
	}
	return atoms[:]
}

re_atom_matches :: proc(at: ^ReAtom, b: u8) -> bool {
	switch at.kind {
	case .Char: return at.ch == b
	case .Any: return b != '\n'
	case .Class: return at.cls[b]
	case .BOL, .EOL: return false
	}
	return false
}

re_match_here :: proc(atoms: []ReAtom, ai: int, text: string, pos: int) -> (int, bool) {
	if ai >= len(atoms) { return pos, true }
	at := &atoms[ai]
	if at.kind == .BOL {
		if pos != 0 { return 0, false }
		return re_match_here(atoms, ai + 1, text, pos)
	}
	if at.kind == .EOL {
		if pos != len(text) { return 0, false }
		return re_match_here(atoms, ai + 1, text, pos)
	}
	// Count max repetitions.
	max_rep := 0
	limit := len(text) - pos
	if at.hi >= 0 && at.hi < limit { limit = at.hi }
	for max_rep < limit && re_atom_matches(at, text[pos + max_rep]) { max_rep += 1 }
	for cnt := max_rep; cnt >= at.lo; cnt -= 1 {
		if end, ok := re_match_here(atoms, ai + 1, text, pos + cnt); ok {
			return end, true
		}
	}
	return 0, false
}

regex_search_from_old :: proc(atoms: []ReAtom, text: string, from: int) -> (int, int, bool) {
	for start := from; start <= len(text); start += 1 {
		if end, ok := re_match_here(atoms, 0, text, start); ok {
			return start, end, true
		}
	}
	return 0, 0, false
}

ReNodeKind :: enum { Char, Any, Class, BOL, EOL, Seq, Alt, Repeat }

ReNode :: struct {
	kind: ReNodeKind,
	ch:   u8,
	cls:  [256]bool,
	lo:   int,
	hi:   int,
	kids: [dynamic]^ReNode,
}

re_new_node :: proc(kind: ReNodeKind) -> ^ReNode {
	n := new(ReNode)
	n.kind = kind
	return n
}

re_add_range2 :: proc(at: ^ReNode, lo: u8, hi: u8) {
	v := int(lo)
	for v <= int(hi) {
		at.cls[v] = true
		v += 1
	}
}

re_class_escape2 :: proc(at: ^ReNode, e: u8) -> bool {
	switch e {
	case 'd':
		re_add_range2(at, '0', '9')
	case 'w':
		re_add_range2(at, 'a', 'z')
		re_add_range2(at, 'A', 'Z')
		re_add_range2(at, '0', '9')
		at.cls['_'] = true
	case 's':
		at.cls[' '] = true
		at.cls['\t'] = true
		at.cls['\n'] = true
		at.cls['\r'] = true
	case 'D', 'W', 'S':
		tmp := ReNode{}
		re_class_escape2(&tmp, e + 32)
		for i := 0; i < 256; i += 1 { at.cls[i] = !tmp.cls[i] }
	case:
		return false
	}
	return true
}

ReParser :: struct {
	pat: string,
	pos: int,
}

re_parse_alt :: proc(rp: ^ReParser) -> ^ReNode {
	first := re_parse_concat(rp)
	if rp.pos < len(rp.pat) && rp.pat[rp.pos] == '|' {
		alt := re_new_node(.Alt)
		append(&alt.kids, first)
		for rp.pos < len(rp.pat) && rp.pat[rp.pos] == '|' {
			rp.pos += 1
			append(&alt.kids, re_parse_concat(rp))
		}
		return alt
	}
	return first
}

re_parse_concat :: proc(rp: ^ReParser) -> ^ReNode {
	seq := re_new_node(.Seq)
	for rp.pos < len(rp.pat) {
		c := rp.pat[rp.pos]
		if c == '|' || c == ')' { break }
		append(&seq.kids, re_parse_atom(rp))
	}
	if len(seq.kids) == 1 { return seq.kids[0] }
	return seq
}

re_parse_atom :: proc(rp: ^ReParser) -> ^ReNode {
	pat := rp.pat
	base: ^ReNode = nil
	if rp.pos >= len(pat) { return re_new_node(.Seq) }
	c := pat[rp.pos]
	rp.pos += 1
	if c == '(' {
		base = re_parse_alt(rp)
		if rp.pos < len(pat) && pat[rp.pos] == ')' { rp.pos += 1 }
	} else if c == '^' {
		base = re_new_node(.BOL)
	} else if c == '$' {
		base = re_new_node(.EOL)
	} else if c == '.' {
		base = re_new_node(.Any)
	} else if c == '[' {
		base = re_new_node(.Class)
		neg := false
		if rp.pos < len(pat) && pat[rp.pos] == '^' {
			neg = true
			rp.pos += 1
		}
		first := true
		for rp.pos < len(pat) {
			cc := pat[rp.pos]
			if cc == ']' && !first {
				rp.pos += 1
				break
			}
			first = false
			lo_ch := cc
			rp.pos += 1
			if cc == '\\' && rp.pos < len(pat) {
				e := pat[rp.pos]
				rp.pos += 1
				if re_class_escape2(base, e) { continue }
				lo_ch = unescape_char(e)
			}
			if rp.pos + 1 < len(pat) && pat[rp.pos] == '-' && pat[rp.pos + 1] != ']' {
				rp.pos += 1
				hi_ch := pat[rp.pos]
				rp.pos += 1
				if hi_ch == '\\' && rp.pos < len(pat) {
					hi_ch = unescape_char(pat[rp.pos])
					rp.pos += 1
				}
				re_add_range2(base, lo_ch, hi_ch)
			} else {
				base.cls[lo_ch] = true
			}
		}
		if neg {
			for k := 0; k < 256; k += 1 { base.cls[k] = !base.cls[k] }
		}
	} else if c == '\\' && rp.pos < len(pat) {
		e := pat[rp.pos]
		rp.pos += 1
		base = re_new_node(.Class)
		if re_class_escape2(base, e) {
			base.kind = .Class
		} else {
			base.kind = .Char
			base.ch = unescape_char(e)
		}
	} else {
		base = re_new_node(.Char)
		base.ch = c
	}
	if rp.pos < len(pat) {
		q := pat[rp.pos]
		lo := 1
		hi := 1
		has := false
		if q == '*' {
			lo = 0; hi = -1; has = true; rp.pos += 1
		} else if q == '+' {
			lo = 1; hi = -1; has = true; rp.pos += 1
		} else if q == '?' {
			lo = 0; hi = 1; has = true; rp.pos += 1
		} else if q == '{' {
			j := rp.pos + 1
			lo_v := 0
			lo_ok := false
			for j < len(pat) && pat[j] >= '0' && pat[j] <= '9' {
				lo_v = lo_v * 10 + int(pat[j] - '0')
				lo_ok = true
				j += 1
			}
			hi_v := lo_v
			valid := lo_ok
			if valid && j < len(pat) && pat[j] == ',' {
				j += 1
				hi_v = -1
				for j < len(pat) && pat[j] >= '0' && pat[j] <= '9' {
					if hi_v < 0 { hi_v = 0 }
					hi_v = hi_v * 10 + int(pat[j] - '0')
					j += 1
				}
			}
			if valid && j < len(pat) && pat[j] == '}' {
				lo = lo_v; hi = hi_v; has = true; rp.pos = j + 1
			}
		}
		if has {
			if rp.pos < len(pat) && pat[rp.pos] == '?' { rp.pos += 1 }
			rep := re_new_node(.Repeat)
			rep.lo = lo
			rep.hi = hi
			append(&rep.kids, base)
			return rep
		}
	}
	return base
}

compile_regex :: proc(pat: string) -> ^ReNode {
	rp := ReParser{pat = pat}
	return re_parse_alt(&rp)
}

ReCont :: struct {
	nodes: []^ReNode,
	idx:   int,
	next:  ^ReCont,
}

re_match_cont :: proc(cont: ^ReCont, text: string, pos: int) -> (int, bool) {
	if cont == nil { return pos, true }
	if cont.idx >= len(cont.nodes) {
		return re_match_cont(cont.next, text, pos)
	}
	n := cont.nodes[cont.idx]
	next := ReCont{nodes = cont.nodes, idx = cont.idx + 1, next = cont.next}
	return re_match_node(n, text, pos, &next)
}

re_match_node :: proc(n: ^ReNode, text: string, pos: int, cont: ^ReCont) -> (int, bool) {
	switch n.kind {
	case .Char:
		if pos >= len(text) || text[pos] != n.ch { return 0, false }
		return re_match_cont(cont, text, pos + 1)
	case .Any:
		if pos >= len(text) || text[pos] == '\n' { return 0, false }
		return re_match_cont(cont, text, pos + 1)
	case .Class:
		if pos >= len(text) || !n.cls[text[pos]] { return 0, false }
		return re_match_cont(cont, text, pos + 1)
	case .BOL:
		if pos != 0 { return 0, false }
		return re_match_cont(cont, text, pos)
	case .EOL:
		if pos != len(text) { return 0, false }
		return re_match_cont(cont, text, pos)
	case .Seq:
		frame := ReCont{nodes = n.kids[:], idx = 0, next = cont}
		return re_match_cont(&frame, text, pos)
	case .Alt:
		for kid in n.kids {
			if end, ok := re_match_node(kid, text, pos, cont); ok { return end, true }
		}
		return 0, false
	case .Repeat:
		child := n.kids[0]
		positions := make([dynamic]int, 0, 8)
		defer delete(positions)
		append(&positions, pos)
		cur := pos
		for n.hi < 0 || len(positions) - 1 < n.hi {
			end, ok := re_match_node(child, text, cur, nil)
			if !ok || end == cur { break }
			cur = end
			append(&positions, cur)
		}
		maxc := len(positions) - 1
		for cnt := maxc; cnt >= n.lo; cnt -= 1 {
			if end, ok := re_match_cont(cont, text, positions[cnt]); ok { return end, true }
		}
		return 0, false
	}
	return 0, false
}

regex_search_from :: proc(root: ^ReNode, text: string, from: int) -> (int, int, bool) {
	for start := from; start <= len(text); start += 1 {
		if end, ok := re_match_node(root, text, start, nil); ok {
			return start, end, true
		}
	}
	return 0, 0, false
}

regex_matches :: proc(pat: string, text: string) -> bool {
	root := compile_regex(pat)
	_, _, ok := regex_search_from(root, text, 0)
	return ok
}

write_repl_expanded :: proc(sb: ^strings.Builder, repl: string, matched: string) {
	i := 0
	for i < len(repl) {
		c := repl[i]
		i += 1
		if c == '&' {
			strings.write_string(sb, matched)
		} else if c == '\\' && i < len(repl) {
			n := repl[i]
			if n == '&' {
				strings.write_byte(sb, '&')
				i += 1
			} else if n == '\\' {
				if i + 1 < len(repl) && repl[i + 1] == '&' {
					strings.write_byte(sb, '\\')
					i += 1
				} else {
					strings.write_byte(sb, '\\')
					strings.write_byte(sb, '\\')
					i += 1
				}
			} else {
				strings.write_byte(sb, '\\')
				strings.write_byte(sb, n)
				i += 1
			}
		} else {
			strings.write_byte(sb, c)
		}
	}
}

replace_regex :: proc(pat: string, repl: string, s: string, global: bool) -> (string, int) {
	root := compile_regex(pat)
	sb: strings.Builder
	strings.builder_init(&sb)
	count := 0
	cur := 0
	for cur <= len(s) {
		ms, me, found := regex_search_from(root, s, cur)
		if !found { break }
		strings.write_string(&sb, s[cur:ms])
		write_repl_expanded(&sb, repl, s[ms:me])
		count += 1
		if !global {
			cur = me
			break
		}
		if me == ms {
			if me < len(s) {
				strings.write_byte(&sb, s[me])
				cur = me + 1
			} else {
				cur = me
				break
			}
		} else {
			cur = me
			if cur >= len(s) { break }
		}
	}
	if cur <= len(s) { strings.write_string(&sb, s[cur:]) }
	return strings.to_string(sb), count
}

// ---------------------------------------------------------------------------
// General interpreter
// ---------------------------------------------------------------------------

Flow :: enum { None, Break, Continue, Next, Exit }

Interp :: struct {
	prog:       ^Program,
	vars:       map[string]Value,
	arrays:     map[string]map[string]Value,
	fields:     [dynamic]string,
	record:     string,
	fs:         string,
	fs_byte:    u8,
	fs_single:  bool,
	fs_default: bool,
	max_field:  int,
	need_full:  bool,
	flow:       Flow,
	exiting:    bool,
	exit_code:  int,
	end_done:   bool,
}

set_fs :: proc(it: ^Interp, s: string) {
	it.fs = s
	if len(s) == 0 || s == " " {
		it.fs_default = true
		it.fs_single = false
	} else if len(s) == 1 {
		it.fs_default = false
		it.fs_single = true
		it.fs_byte = s[0]
	} else {
		it.fs_default = false
		it.fs_single = false
	}
}

interp_init :: proc(prog: ^Program, fs: string) -> Interp {
	it := Interp{prog = prog}
	it.vars = make(map[string]Value)
	it.arrays = make(map[string]map[string]Value)
	it.fields = make([dynamic]string, 0, 16)
	set_fs(&it, fs)
	it.vars["FS"] = v_str(fs)
	it.vars["OFS"] = v_str(" ")
	it.vars["OFMT"] = v_str("%.6g")
	it.vars["NR"] = v_num_i(0)
	it.vars["NF"] = v_num_i(0)
	it.vars["FNR"] = v_num_i(0)
	g_ofmt = "%.6g"
	return it
}

interp_get_array :: proc(it: ^Interp, name: string) -> ^map[string]Value {
	if _, ok := it.arrays[name]; !ok {
		it.arrays[name] = make(map[string]Value)
	}
	return &it.arrays[name]
}

is_sep_space :: proc(c: u8) -> bool { return c == ' ' || c == '\t' }

regex_split_fields :: proc(rec: string, pat: string, out: ^[dynamic]string) -> int {
	root := compile_regex(pat)
	total := 0
	start := 0
	cur := 0
	for {
		ms, me, found := regex_search_from(root, rec, cur)
		if !found {
			append(out, rec[start:])
			total += 1
			break
		}
		if ms == me {
			if me >= len(rec) {
				append(out, rec[start:])
				total += 1
				break
			}
			cur = me + 1
			continue
		}
		append(out, rec[start:ms])
		total += 1
		start = me
		cur = me
	}
	return total
}

interp_set_record :: proc(it: ^Interp, rec: string) {
	it.record = rec
	clear(&it.fields)
	total := 0
	if len(rec) == 0 {
		if it.need_full { it.vars["NF"] = v_num_i(0) }
		return
	}
	if it.fs_single {
		start := 0
		for i := 0; i <= len(rec); i += 1 {
			if i == len(rec) || rec[i] == it.fs_byte {
				append(&it.fields, rec[start:i])
				total += 1
				if !it.need_full && total >= it.max_field && it.max_field > 0 { break }
				start = i + 1
			}
		}
	} else if it.fs_default {
		i := 0
		for i < len(rec) {
			for i < len(rec) && is_sep_space(rec[i]) { i += 1 }
			if i >= len(rec) { break }
			start := i
			for i < len(rec) && !is_sep_space(rec[i]) { i += 1 }
			append(&it.fields, rec[start:i])
			total += 1
			if !it.need_full && total >= it.max_field && it.max_field > 0 { break }
		}
	} else {
		total = regex_split_fields(rec, it.fs, &it.fields)
	}
	if it.need_full { it.vars["NF"] = v_num_i(i64(total)) }
}

interp_field_str :: proc(it: ^Interp, idx: int) -> string {
	if idx == 0 { return it.record }
	if idx < 1 || idx > len(it.fields) { return "" }
	return it.fields[idx - 1]
}

clone_string :: proc(s: string) -> string {
	if len(s) == 0 { return "" }
	b := make([]u8, len(s))
	copy(b, transmute([]u8)s)
	return string(b)
}

key_string :: proc(v: Value) -> string {
	switch v.kind {
	case .Str, .NumStr:
		return v.s
	case .Num:
		return clone_string(val_str(v))
	case .Uninit:
		return ""
	}
	return ""
}

rebuild_record :: proc(it: ^Interp) {
	sb: strings.Builder
	strings.builder_init(&sb)
	ofs := ofs_string(it)
	for f, i in it.fields {
		if i > 0 { strings.write_string(&sb, ofs) }
		strings.write_string(&sb, f)
	}
	it.record = strings.to_string(sb)
}

interp_set_field :: proc(it: ^Interp, idx: int, val: string) {
	if idx == 0 {
		interp_set_record(it, clone_string(val))
		return
	}
	if idx < 1 { return }
	for len(it.fields) < idx { append(&it.fields, "") }
	it.fields[idx - 1] = clone_string(val)
	rebuild_record(it)
	it.vars["NF"] = v_num_i(i64(len(it.fields)))
}

assign_to :: proc(it: ^Interp, target: ^Expr, val: Value) {
	#partial switch target.kind {
	case .VAR:
		it.vars[target.name] = val
		if target.name == "FS" {
			nfs := clone_string(val_str(val))
			set_fs(it, nfs)
			it.vars["FS"] = v_str(nfs)
		} else if target.name == "OFMT" {
			g_ofmt = clone_string(val_str(val))
		}
	case .FIELD_CONST:
		interp_set_field(it, target.field_idx, val_str(val))
	case .FIELD_DYN:
		idx := int(val_i64(eval_expr(it, target.index)))
		interp_set_field(it, idx, val_str(val))
	case .INDEX:
		k := key_string(eval_expr(it, target.index))
		arr := interp_get_array(it, target.name)
		arr^[k] = val
	case:
	}
}

eval_target :: proc(it: ^Interp, target: ^Expr) -> Value { return eval_expr(it, target) }

SAFE_INT :: 9007199254740992

arith_values :: proc(op: BinOp, #by_ptr a: Value, #by_ptr b: Value) -> Value {
	af := val_f64(a)
	bf := val_f64(b)
	both_int := val_is_int(a) && val_is_int(b)
	#partial switch op {
	case .ADD:
		if both_int {
			ai := val_i64(a)
			bi := val_i64(b)
			if ai >= -SAFE_INT && ai <= SAFE_INT && bi >= -SAFE_INT && bi <= SAFE_INT {
				r := ai + bi
				if r >= -SAFE_INT && r <= SAFE_INT { return v_num_i(r) }
			}
		}
		return v_num_f(af + bf)
	case .SUB:
		if both_int {
			ai := val_i64(a)
			bi := val_i64(b)
			if ai >= -SAFE_INT && ai <= SAFE_INT && bi >= -SAFE_INT && bi <= SAFE_INT {
				r := ai - bi
				if r >= -SAFE_INT && r <= SAFE_INT { return v_num_i(r) }
			}
		}
		return v_num_f(af - bf)
	case .MUL:
		if both_int {
			ai := val_i64(a)
			bi := val_i64(b)
			if ai >= -SAFE_INT && ai <= SAFE_INT && bi >= -SAFE_INT && bi <= SAFE_INT {
				abs_ai := ai if ai >= 0 else -ai
				abs_bi := bi if bi >= 0 else -bi
				if abs_ai == 0 || abs_bi == 0 { return v_num_i(0) }
				if abs_ai <= SAFE_INT / abs_bi { return v_num_i(ai * bi) }
			}
		}
		return v_num_f(af * bf)
	case .DIV:
		if bf == 0 {
			out_flush()
			write_stderr("oawk: division by zero\n")
			os.exit(2)
		}
		return v_num_f(af / bf)
	case .MOD:
		if bf == 0 {
			out_flush()
			write_stderr("oawk: division by zero\n")
			os.exit(2)
		}
		if both_int {
			ai := val_i64(a)
			bi := val_i64(b)
			if ai >= -SAFE_INT && ai <= SAFE_INT && bi >= -SAFE_INT && bi <= SAFE_INT {
				return v_num_i(ai % bi)
			}
		}
		return v_num_f(math.mod_f64(af, bf))
	case:
		return v_num_f(0)
	}
}

eval_expr :: proc(it: ^Interp, e: ^Expr) -> Value {
	if e == nil { return v_num_i(0) }
	switch e.kind {
	case .NUM:
		if e.is_int { return v_num_i(e.num_i) }
		return v_num_f(e.num_f)
	case .STR:
		return v_str(e.str)
	case .REGEX:
		if regex_matches(e.str, it.record) { return v_num_i(1) }
		return v_num_i(0)
	case .VAR:
		v, ok := it.vars[e.name]
		if !ok { return v_uninit() }
		return v
	case .FIELD_CONST:
		return v_field(interp_field_str(it, e.field_idx))
	case .FIELD_DYN:
		idx := int(val_i64(eval_expr(it, e.index)))
		return v_field(interp_field_str(it, idx))
	case .INDEX:
		k := key_string(eval_expr(it, e.index))
		arr := interp_get_array(it, e.name)
		v, ok := arr^[k]
		if !ok { return v_uninit() }
		return v
	case .UNARY:
		return eval_unary(it, e)
	case .ASSIGN:
		return eval_assign(it, e)
	case .BINARY:
		return eval_binary(it, e)
	case .CALL:
		return eval_call(it, e)
	}
	return v_num_i(0)
}

eval_unary :: proc(it: ^Interp, e: ^Expr) -> Value {
	switch e.uop {
	case .NEG:
		v := eval_expr(it, e.left)
		if val_is_int(v) && val_i64(v) != (-9223372036854775807 - 1) { return v_num_i(-val_i64(v)) }
		return v_num_f(-val_f64(v))
	case .POS:
		return eval_expr(it, e.left)
	case .NOT:
		if truthy(eval_expr(it, e.left)) { return v_num_i(0) }
		return v_num_i(1)
	case .PREINC, .PREDEC, .POSTINC, .POSTDEC:
		delta: i64 = 1
		if e.uop == .PREDEC || e.uop == .POSTDEC { delta = -1 }
		old := eval_target(it, e.left)
		nv: Value
		if val_is_int(old) && !(delta > 0 && val_i64(old) == 9223372036854775807) && !(delta < 0 && val_i64(old) == (-9223372036854775807 - 1)) {
			nv = v_num_i(val_i64(old) + delta)
		} else {
			nv = v_num_f(val_f64(old) + f64(delta))
		}
		assign_to(it, e.left, nv)
		if e.uop == .PREINC || e.uop == .PREDEC { return nv }
		// Postfix returns the old numeric value.
		if val_is_int(old) { return v_num_i(val_i64(old)) }
		return v_num_f(val_f64(old))
	}
	return v_num_i(0)
}

eval_assign :: proc(it: ^Interp, e: ^Expr) -> Value {
	val := eval_expr(it, e.right)
	if e.aop == .EQ {
		assign_to(it, e.left, val)
		return val
	}
	cur := eval_target(it, e.left)
	op: BinOp = .ADD
	switch e.aop {
	case .ADD: op = .ADD
	case .SUB: op = .SUB
	case .MUL: op = .MUL
	case .DIV: op = .DIV
	case .MOD: op = .MOD
	case .EQ: op = .ADD
	}
	nv := arith_values(op, cur, val)
	assign_to(it, e.left, nv)
	return nv
}

eval_binary :: proc(it: ^Interp, e: ^Expr) -> Value {
	switch e.op {
	case .AND:
		if !truthy(eval_expr(it, e.left)) { return v_num_i(0) }
		if truthy(eval_expr(it, e.right)) { return v_num_i(1) }
		return v_num_i(0)
	case .OR:
		if truthy(eval_expr(it, e.left)) { return v_num_i(1) }
		if truthy(eval_expr(it, e.right)) { return v_num_i(1) }
		return v_num_i(0)
	case .MATCH, .NOTMATCH:
		text := val_str_slot(eval_expr(it, e.left), 0)
		pat := ""
		if e.right.kind == .REGEX {
			pat = e.right.str
		} else {
			pat = val_str_slot(eval_expr(it, e.right), 1)
		}
		m := regex_matches(pat, text)
		if e.op == .NOTMATCH { m = !m }
		if m { return v_num_i(1) }
		return v_num_i(0)
	case .EQ, .NE, .LT, .LE, .GT, .GE:
		a := eval_expr(it, e.left)
		b := eval_expr(it, e.right)
		c := cmp_values(a, b)
		res := false
		#partial switch e.op {
		case .EQ: res = c == 0
		case .NE: res = c != 0
		case .LT: res = c < 0
		case .LE: res = c <= 0
		case .GT: res = c > 0
		case .GE: res = c >= 0
		case: res = false
		}
		if res { return v_num_i(1) }
		return v_num_i(0)
	case .ADD, .SUB, .MUL, .DIV, .MOD:
		a := eval_expr(it, e.left)
		b := eval_expr(it, e.right)
		return arith_values(e.op, a, b)
	case .CAT:
		a := eval_expr(it, e.left)
		b := eval_expr(it, e.right)
		sa := val_str_slot(a, 0)
		sb := val_str_slot(b, 1)
		buf := make([]u8, len(sa) + len(sb))
		copy(buf[:len(sa)], transmute([]u8)sa)
		copy(buf[len(sa):], transmute([]u8)sb)
		return v_str(string(buf))
	}
	return v_num_i(0)
}

eval_call :: proc(it: ^Interp, e: ^Expr) -> Value {
	switch e.name {
	case "length":
		if len(e.args) == 0 { return v_num_i(i64(len(it.record))) }
		return v_num_i(i64(len(val_str(eval_expr(it, e.args[0])))))
	case "gsub", "sub":
		global := e.name == "gsub"
		if len(e.args) < 2 { return v_num_i(0) }
		pat := ""
		if e.args[0].kind == .REGEX {
			pat = e.args[0].str
		} else if e.args[0].kind == .STR {
			pat = e.args[0].str
		} else {
			pat = val_str_slot(eval_expr(it, e.args[0]), 0)
		}
		repl := val_str_slot(eval_expr(it, e.args[1]), 1)
		target: ^Expr = nil
		cur := it.record
		if len(e.args) >= 3 {
			target = e.args[2]
			cur = val_str_slot(eval_expr(it, target), 2)
		}
		result, count := replace_regex(pat, repl, cur, global)
		if count > 0 {
			if target != nil {
				assign_to(it, target, v_field(result))
			} else {
				// Re-split fields after $0 replacement.
				interp_set_record(it, result)
			}
		}
		return v_num_i(i64(count))
	case "substr":
		if len(e.args) < 2 { return v_str("") }
		s := clone_string(val_str(eval_expr(it, e.args[0])))
		start := int(val_i64(eval_expr(it, e.args[1]))) - 1
		if start < 0 { start = 0 }
		if start > len(s) { return v_str("") }
		end := len(s)
		if len(e.args) >= 3 {
			n := int(val_i64(eval_expr(it, e.args[2])))
			if n < 0 { n = 0 }
			end = start + n
			if end > len(s) { end = len(s) }
		}
		return v_str(s[start:end])
	case "index":
		if len(e.args) < 2 { return v_num_i(0) }
		s := val_str_slot(eval_expr(it, e.args[0]), 0)
		sub := val_str_slot(eval_expr(it, e.args[1]), 1)
		idx := strings.index(s, sub)
		if idx < 0 { return v_num_i(0) }
		return v_num_i(i64(idx + 1))
	case "tolower":
		if len(e.args) < 1 { return v_str("") }
		s := val_str(eval_expr(it, e.args[0]))
		b := make([]u8, len(s))
		for i := 0; i < len(s); i += 1 {
			c := s[i]
			if c >= 'A' && c <= 'Z' { c += 32 }
			b[i] = c
		}
		return v_str(string(b))
	case "toupper":
		if len(e.args) < 1 { return v_str("") }
		s := val_str(eval_expr(it, e.args[0]))
		b := make([]u8, len(s))
		for i := 0; i < len(s); i += 1 {
			c := s[i]
			if c >= 'a' && c <= 'z' { c -= 32 }
			b[i] = c
		}
		return v_str(string(b))
	case "split":
		// split(s, arr [, sep]): clears arr, fills 1-based fields.
		if len(e.args) < 2 { return v_num_i(0) }
		s := val_str_slot(eval_expr(it, e.args[0]), 0)
		arr_expr := e.args[1]
		if arr_expr.kind != .VAR { return v_num_i(0) }
		sep := it.fs
		if len(e.args) >= 3 {
			sep = val_str_slot(eval_expr(it, e.args[2]), 1)
		}
		arr := interp_get_array(it, arr_expr.name)
		arr^ = make(map[string]Value)
		if len(s) == 0 { return v_num_i(0) }
		n := 0
		if len(sep) == 0 || sep == " " {
			i := 0
			for i < len(s) {
				for i < len(s) && is_sep_space(s[i]) { i += 1 }
				if i >= len(s) { break }
				start := i
				for i < len(s) && !is_sep_space(s[i]) { i += 1 }
				n += 1
				arr^[int_to_key(n)] = v_field(s[start:i])
			}
		} else if len(sep) == 1 {
			sep_b := sep[0]
			start := 0
			for i := 0; i <= len(s); i += 1 {
				if i == len(s) || s[i] == sep_b {
					n += 1
					arr^[int_to_key(n)] = v_field(s[start:i])
					start = i + 1
				}
			}
		} else {
			fields := make([dynamic]string, 0, 8)
			n = regex_split_fields(s, sep, &fields)
			for fi := 0; fi < len(fields); fi += 1 {
				arr^[int_to_key(fi + 1)] = v_field(fields[fi])
			}
			delete(fields)
		}
		return v_num_i(i64(n))
	}
	// Unknown builtin: evaluate args for side effects, return 0.
	for a in e.args { _ = eval_expr(it, a) }
	return v_num_i(0)
}

int_to_key :: proc(n: int) -> string {
	buf: [32]u8
	return clone_string(strip_plus(strconv.write_int(buf[:], i64(n), 10)))
}

ofs_string :: proc(it: ^Interp) -> string {
	v, ok := it.vars["OFS"]
	if !ok { return " " }
	return val_str_slot(v, 2)
}

exec_stmt :: proc(it: ^Interp, s: ^Stmt) {
	if s == nil { return }
	switch s.kind {
	case .BLOCK:
		for st in s.stmts {
			exec_stmt(it, st)
			if it.flow != .None { return }
		}
	case .EXPR:
		_ = eval_expr(it, s.expr)
	case .IF:
		if truthy(eval_expr(it, s.cond)) {
			exec_stmt(it, s.then_s)
		} else if s.else_s != nil {
			exec_stmt(it, s.else_s)
		}
	case .WHILE:
		for truthy(eval_expr(it, s.cond)) {
			it.flow = .None
			exec_stmt(it, s.body)
			if it.flow == .Break {
				it.flow = .None
				break
			}
			if it.flow == .Exit { return }
			if it.flow == .Next { break }
		}
	case .FOR_IN:
		arr := interp_get_array(it, s.arr_name)
		keys := make([dynamic]string, 0, len(arr^))
		for k in arr^ { append(&keys, k) }
		sort_strings(keys[:])
		for k in keys {
			it.vars[s.var_name] = v_str(k)
			it.flow = .None
			exec_stmt(it, s.body)
			if it.flow == .Break {
				it.flow = .None
				break
			}
			if it.flow == .Exit { return }
			if it.flow == .Next {
				it.flow = .None
				// next inside for-in: continue loop (approximation).
			}
		}
	case .PRINT:
		if len(s.args) == 0 {
			out_str(it.record)
			out_byte('\n')
			return
		}
		ofs := ofs_string(it)
		for a, i in s.args {
			if i > 0 { out_str(ofs) }
			v := eval_expr(it, a)
			out_str(val_str(v))
		}
		out_byte('\n')
	case .BREAK:
		it.flow = .Break
	case .CONTINUE:
		it.flow = .Continue
	case .NEXT:
		it.flow = .Next
	case .EXIT:
		if s.expr != nil {
			it.exit_code = int(val_i64(eval_expr(it, s.expr)))
		}
		it.exiting = true
		it.flow = .Exit
	}
}

// ---------------------------------------------------------------------------
// AST analysis: max field needed / need full split
// ---------------------------------------------------------------------------

analyze_expr :: proc(e: ^Expr, it: ^Interp) {
	if e == nil { return }
	switch e.kind {
	case .FIELD_CONST:
		if e.field_idx > it.max_field { it.max_field = e.field_idx }
	case .FIELD_DYN:
		it.need_full = true
		analyze_expr(e.index, it)
	case .VAR:
		if e.name == "NF" || e.name == "NR" || e.name == "FNR" { it.need_full = true }
	case .INDEX:
		analyze_expr(e.index, it)
	case .BINARY:
		analyze_expr(e.left, it)
		analyze_expr(e.right, it)
	case .UNARY:
		if (e.uop == .POSTINC || e.uop == .POSTDEC || e.uop == .PREINC || e.uop == .PREDEC) &&
		   (e.left.kind == .FIELD_CONST || e.left.kind == .FIELD_DYN) {
			it.need_full = true
		}
		analyze_expr(e.left, it)
	case .ASSIGN:
		if e.left.kind == .FIELD_CONST || e.left.kind == .FIELD_DYN { it.need_full = true }
		analyze_expr(e.left, it)
		analyze_expr(e.right, it)
	case .CALL:
		// gsub/sub with a field target rewrites $0 via fields.
		if (e.name == "gsub" || e.name == "sub") && len(e.args) >= 3 {
			t := e.args[2]
			if t.kind == .FIELD_CONST || t.kind == .FIELD_DYN { it.need_full = true }
		}
		if e.name == "split" { it.need_full = true }
		for a in e.args { analyze_expr(a, it) }
	case .NUM, .STR, .REGEX:
	}
}

analyze_stmt :: proc(it: ^Interp, s: ^Stmt) {
	if s == nil { return }
	switch s.kind {
	case .BLOCK:
		for st in s.stmts { analyze_stmt(it, st) }
	case .EXPR:
		analyze_expr(s.expr, it)
	case .IF:
		analyze_expr(s.cond, it)
		analyze_stmt(it, s.then_s)
		analyze_stmt(it, s.else_s)
	case .WHILE:
		analyze_expr(s.cond, it)
		analyze_stmt(it, s.body)
	case .FOR_IN:
		analyze_stmt(it, s.body)
	case .PRINT:
		for a in s.args { analyze_expr(a, it) }
	case .EXIT:
		analyze_expr(s.expr, it)
	case .BREAK, .CONTINUE, .NEXT:
	}
}

analyze_program :: proc(it: ^Interp) {
	for r in it.prog.rules {
		analyze_expr(r.pattern, it)
		analyze_stmt(it, r.action)
	}
}

// ---------------------------------------------------------------------------
// Fast-path detection (AST-driven)
// ---------------------------------------------------------------------------

FastKind :: enum { None, SumField, FilterCount, FreqMap, GsubPrint }

CmpOp :: enum { EQ, NE, LT, LE, GT, GE }

FieldCmp :: struct {
	field:       int,
	op:          CmpOp,
	is_num:      bool,
	lit_is_int:  bool,
	lit_i:       i64,
	lit_f:       f64,
	lit_s:       string,
	lit_num_str: string,
}

FastPlan :: struct {
	kind:     FastKind,
	field:    int,
	var_name: string,
	arr_name: string,
	delta:    i64,
	cmps:     []FieldCmp,
	needle:   string,
	repl:     string,
}

stmt_count :: proc(s: ^Stmt) -> int {
	if s == nil { return 0 }
	if s.kind == .BLOCK { return len(s.stmts) }
	return 1
}

stmt_at :: proc(s: ^Stmt, idx: int) -> ^Stmt {
	if s == nil { return nil }
	if s.kind == .BLOCK { return s.stmts[idx] }
	return s
}

is_print_var :: proc(s: ^Stmt, name: string) -> bool {
	if s == nil || s.kind != .PRINT { return false }
	if len(s.args) != 1 { return false }
	return s.args[0].kind == .VAR && s.args[0].name == name
}

flip_cmp :: proc(op: CmpOp) -> CmpOp {
	#partial switch op {
	case .LT: return .GT
	case .LE: return .GE
	case .GT: return .LT
	case .GE: return .LE
	}
	return op
}

make_num_str_clone :: proc(e: ^Expr) -> string {
	if e.is_int { return clone_string(val_str(v_num_i(e.num_i))) }
	return clone_string(val_str(v_num_f(e.num_f)))
}

collect_cmps :: proc(e: ^Expr, out: ^[dynamic]FieldCmp) -> bool {
	if e == nil || e.kind != .BINARY { return false }
	if e.op == .AND {
		return collect_cmps(e.left, out) && collect_cmps(e.right, out)
	}
	op: CmpOp
	#partial switch e.op {
	case .EQ: op = .EQ
	case .NE: op = .NE
	case .LT: op = .LT
	case .LE: op = .LE
	case .GT: op = .GT
	case .GE: op = .GE
	case: return false
	}
	fc := FieldCmp{op = op}
	lit: ^Expr = nil
	if e.left.kind == .FIELD_CONST && (e.right.kind == .NUM || e.right.kind == .STR) {
		fc.field = e.left.field_idx
		lit = e.right
	} else if e.right.kind == .FIELD_CONST && (e.left.kind == .NUM || e.left.kind == .STR) {
		fc.field = e.right.field_idx
		fc.op = flip_cmp(op)
		lit = e.left
	} else {
		return false
	}
	if lit.kind == .NUM {
		fc.is_num = true
		fc.lit_is_int = lit.is_int
		fc.lit_i = lit.num_i
		fc.lit_f = lit.num_f
		fc.lit_num_str = make_num_str_clone(lit)
	} else {
		fc.is_num = false
		fc.lit_s = lit.str
	}
	append(out, fc)
	return true
}

regex_has_meta :: proc(pat: string) -> bool {
	for i := 0; i < len(pat); i += 1 {
		switch pat[i] {
		case '\\', '.', '[', ']', '{', '}', '(', ')', '*', '+', '?', '^', '$', '|':
			return true
		}
	}
	return false
}

expr_uses_state :: proc(e: ^Expr) -> bool {
	if e == nil { return false }
	switch e.kind {
	case .FIELD_CONST, .FIELD_DYN:
		return true
	case .VAR:
		return e.name == "NR" || e.name == "NF" || e.name == "FNR"
	case .INDEX:
		return expr_uses_state(e.index)
	case .BINARY:
		return expr_uses_state(e.left) || expr_uses_state(e.right)
	case .UNARY:
		return expr_uses_state(e.left)
	case .ASSIGN:
		return expr_uses_state(e.left) || expr_uses_state(e.right)
	case .CALL:
		for a in e.args { if expr_uses_state(a) { return true } }
	case .NUM, .STR, .REGEX:
	}
	return false
}

stmt_uses_state :: proc(s: ^Stmt) -> bool {
	if s == nil { return false }
	switch s.kind {
	case .BLOCK:
		for st in s.stmts { if stmt_uses_state(st) { return true } }
	case .EXPR:
		return expr_uses_state(s.expr)
	case .IF:
		return expr_uses_state(s.cond) || stmt_uses_state(s.then_s) || stmt_uses_state(s.else_s)
	case .WHILE:
		return expr_uses_state(s.cond) || stmt_uses_state(s.body)
	case .FOR_IN:
		return stmt_uses_state(s.body)
	case .PRINT:
		if len(s.args) == 0 { return true }
		for a in s.args { if expr_uses_state(a) { return true } }
	case .EXIT:
		return expr_uses_state(s.expr)
	case .BREAK, .CONTINUE, .NEXT:
	}
	return false
}

detect_fast :: proc(prog: ^Program) -> FastPlan {
	plan := FastPlan{kind = .None}
	main_idx := -1
	main_count := 0
	end_idx := -1
	end_count := 0
	begin_count := 0
	for r, i in prog.rules {
		if r.kind == .MAIN {
			main_count += 1
			main_idx = i
		}
		if r.kind == .END {
			end_count += 1
			end_idx = i
		}
		if r.kind == .BEGIN { begin_count += 1 }
	}
	if main_count != 1 || end_count > 1 { return plan }
	main_rule := &prog.rules[main_idx]
	has_end := end_count == 1
	end_rule: ^Rule = nil
	if has_end {
		end_rule = &prog.rules[end_idx]
		if end_rule.action == nil { return plan }
		if stmt_uses_state(end_rule.action) { return plan }
	}
	if main_rule.action == nil { return plan }
	if stmt_count(main_rule.action) < 1 { return plan }

	// 1. sum_field: { v += $K } END { print v }
	if main_rule.pattern == nil && stmt_count(main_rule.action) == 1 {
		st := stmt_at(main_rule.action, 0)
		if st.kind == .EXPR && st.expr.kind == .ASSIGN && has_end && stmt_count(end_rule.action) == 1 {
			e := st.expr
			endst := stmt_at(end_rule.action, 0)
			if e.aop == .ADD && e.left.kind == .VAR && e.right.kind == .FIELD_CONST && is_print_var(endst, e.left.name) {
				plan.kind = .SumField
				plan.var_name = e.left.name
				plan.field = e.right.field_idx
				return plan
			}
			if e.aop == .EQ && e.left.kind == .VAR && e.right.kind == .BINARY && e.right.op == .ADD && is_print_var(endst, e.left.name) {
				r := e.right
				if r.left.kind == .VAR && r.left.name == e.left.name && r.right.kind == .FIELD_CONST {
					plan.kind = .SumField
					plan.var_name = e.left.name
					plan.field = r.right.field_idx
					return plan
				}
				if r.right.kind == .VAR && r.right.name == e.left.name && r.left.kind == .FIELD_CONST {
					plan.kind = .SumField
					plan.var_name = e.left.name
					plan.field = r.left.field_idx
					return plan
				}
			}
		}
	}

	// 2. filter_count: <cmps> { c++ } END { print c }
	if main_rule.pattern != nil && has_end && stmt_count(main_rule.action) == 1 && stmt_count(end_rule.action) == 1 {
		st := stmt_at(main_rule.action, 0)
		endst := stmt_at(end_rule.action, 0)
		delta: i64 = 0
		vname := ""
		if st.kind == .EXPR && st.expr.kind == .UNARY && st.expr.left.kind == .VAR {
			if st.expr.uop == .POSTINC || st.expr.uop == .PREINC { delta = 1 }
			if st.expr.uop == .POSTDEC || st.expr.uop == .PREDEC { delta = -1 }
			vname = st.expr.left.name
		} else if st.kind == .EXPR && st.expr.kind == .ASSIGN && st.expr.aop == .ADD && st.expr.left.kind == .VAR && st.expr.right.kind == .NUM && st.expr.right.is_int {
			delta = st.expr.right.num_i
			vname = st.expr.left.name
		}
		if delta != 0 && is_print_var(endst, vname) {
			cmps := make([dynamic]FieldCmp, 0, 4)
			if collect_cmps(main_rule.pattern, &cmps) && len(cmps) > 0 {
				plan.kind = .FilterCount
				plan.var_name = vname
				plan.delta = delta
				plan.cmps = cmps[:]
				return plan
			}
		}
	}

	// 3. freq_map: { a[$K]++ } END { for (k in a) print k, a[k] }
	if main_rule.pattern == nil && has_end && begin_count == 0 && stmt_count(main_rule.action) == 1 && stmt_count(end_rule.action) == 1 {
		st := stmt_at(main_rule.action, 0)
		endst := stmt_at(end_rule.action, 0)
		if st.kind == .EXPR && st.expr.kind == .UNARY &&
		   (st.expr.uop == .POSTINC || st.expr.uop == .PREINC) &&
		   st.expr.left.kind == .INDEX && st.expr.left.index.kind == .FIELD_CONST &&
		   endst.kind == .FOR_IN && endst.body != nil && stmt_count(endst.body) == 1 {
			bodyst := stmt_at(endst.body, 0)
			if bodyst.kind == .PRINT && len(bodyst.args) == 2 &&
			   bodyst.args[0].kind == .VAR && bodyst.args[0].name == endst.var_name &&
			   bodyst.args[1].kind == .INDEX && bodyst.args[1].name == endst.arr_name &&
			   bodyst.args[1].index.kind == .VAR && bodyst.args[1].index.name == endst.var_name &&
			   endst.arr_name == st.expr.left.name {
				plan.kind = .FreqMap
				plan.arr_name = st.expr.left.name
				plan.field = st.expr.left.index.field_idx
				return plan
			}
		}
	}

	// 4. gsub_print: { gsub(/lit/, "repl", $K); print $K }
	if main_rule.pattern == nil && stmt_count(main_rule.action) == 2 {
		s0 := stmt_at(main_rule.action, 0)
		s1 := stmt_at(main_rule.action, 1)
		if s0.kind == .EXPR && s0.expr.kind == .CALL && s0.expr.name == "gsub" && len(s0.expr.args) >= 2 &&
		   s0.expr.args[0].kind == .REGEX && s0.expr.args[1].kind == .STR &&
		   s1.kind == .PRINT && len(s1.args) == 1 {
			needle := s0.expr.args[0].str
			if len(needle) > 0 && !regex_has_meta(needle) {
				tfield := 0
				tok := true
				if len(s0.expr.args) >= 3 {
					if s0.expr.args[2].kind == .FIELD_CONST {
						tfield = s0.expr.args[2].field_idx
					} else {
						tok = false
					}
				}
				pfield := -1
				if s1.args[0].kind == .FIELD_CONST { pfield = s1.args[0].field_idx }
				if tok && pfield == tfield {
					plan.kind = .GsubPrint
					plan.field = tfield
					plan.needle = needle
					plan.repl = s0.expr.args[1].str
					return plan
				}
			}
		}
	}
	return plan
}

// ---------------------------------------------------------------------------
// Inputs and execution drivers
// ---------------------------------------------------------------------------

Input :: struct {
	fd:     posix.FD,
	has_fd: bool,
}

// Chunked streaming reader: one reusable 96 KiB buffer, 64 KiB reads.
STREAM_CHUNK :: 64 * 1024
// Lines never span chunks except via the oversize (big) path.
Stream :: struct {
	buf:           [96 * 1024]u8,
	big:           [dynamic]u8,
	n:             int, // valid bytes at buf[0:n], leftover carried at front
	eof:           bool,
	returned_total: int, // size of last returned slice
	returned_limit: int, // complete-lines prefix of last returned slice
	in_big:        bool,
}

stream_reset :: proc(st: ^Stream) {
	st.n = 0
	st.eof = false
	st.returned_total = 0
	st.returned_limit = 0
	st.in_big = false
	clear(&st.big)
}

// Returns (data, limit): only data[:limit] holds complete lines
// (all of it at EOF). (nil, 0) means exhausted. data is valid until
// the next stream_chunk call; leftover bytes after limit are carried.
stream_chunk :: proc(st: ^Stream, fd: posix.FD) -> ([]u8, int) {
	// Consume previous chunk: carry incomplete tail to front.
	if st.returned_total > 0 {
		if st.in_big {
			carry := st.returned_total - st.returned_limit
			if carry > 0 {
				copy(st.buf[:carry], st.big[st.returned_limit:st.returned_total])
			}
			st.n = carry
			clear(&st.big)
			st.in_big = false
		} else {
			carry := st.returned_total - st.returned_limit
			if carry > 0 && st.returned_limit > 0 {
				copy(st.buf[:carry], st.buf[st.returned_limit:st.returned_total])
			}
			st.n = carry
		}
		st.returned_total = 0
		st.returned_limit = 0
	}
	if st.eof && st.n == 0 && !st.in_big { return nil, 0 }

	if !st.eof {
		if st.n >= len(st.buf) - 32 {
			// Line longer than the whole buffer: accumulate in big.
			append(&st.big, ..st.buf[:st.n])
			st.n = 0
			for {
				nw := posix.read(fd, raw_data(st.buf[:STREAM_CHUNK]), c.size_t(STREAM_CHUNK))
				if nw <= 0 {
					st.eof = true
					break
				}
				append(&st.big, ..st.buf[:int(nw)])
				last := -1
				for i := len(st.big) - 1; i >= 0; i -= 1 {
					if st.big[i] == '\n' { last = i; break }
				}
				if last >= 0 { break }
			}
			limit := len(st.big)
			if !st.eof {
				limit = 0
				for i := len(st.big) - 1; i >= 0; i -= 1 {
					if st.big[i] == '\n' { limit = i + 1; break }
				}
			}
			if len(st.big) == 0 { return nil, 0 }
			st.in_big = true
			st.returned_total = len(st.big)
			st.returned_limit = limit
			// >=16 readable '\n' padding past limit for NEON loads;
			// returned_total excludes it so carry logic is unaffected.
			for _ in 0 ..< 16 { append(&st.big, '\n') }
			return st.big[:], limit
		}
		want := STREAM_CHUNK
		if st.n + want > len(st.buf) - 32 { want = len(st.buf) - 32 - st.n }
		nw := posix.read(fd, raw_data(st.buf[st.n:st.n + want]), c.size_t(want))
		if nw <= 0 {
			st.eof = true
		} else {
			st.n += int(nw)
		}
	}
	if st.n == 0 { return nil, 0 }
	limit := st.n // EOF: final line may lack trailing \n
	if !st.eof {
		limit = 0
		for i := st.n - 1; i >= 0; i -= 1 {
			if st.buf[i] == '\n' { limit = i + 1; break }
		}
	}
	st.returned_total = st.n
	st.returned_limit = limit
	// >=16 readable '\n' padding past st.n (cap keeps st.n <= len-32)
	// so NEON loads starting at any p < limit stay in bounds and
	// always terminate on a sentinel newline at EOF.
	for i := st.n; i < st.n + 16; i += 1 { st.buf[i] = '\n' }
	if limit == st.n {
		return st.buf[:st.n + 1], limit
	}
	return st.buf[:st.n], limit
}

// Next position after current line: nl_idx is index of \n or -1 at EOF.
next_line_pos :: proc(data: []u8, nl_idx: int, from: int, limit: int, nl_vec: #simd[16]u8) -> int {
	if nl_idx >= 0 { return nl_idx + 1 }
	next := find_byte_vec(data, from, limit, nl_vec, '\n')
	if next < 0 { return limit }
	return next + 1
}

exec_end_rules :: proc(it: ^Interp) {
	if it.end_done { return }
	it.end_done = true
	for r in it.prog.rules {
		if r.kind == .END && r.action != nil {
			it.flow = .None
			exec_stmt(it, r.action)
			if it.flow == .Exit {
				it.exiting = true
				it.flow = .None
				return
			}
			it.flow = .None
		}
	}
}

exec_begin_rules :: proc(it: ^Interp) {
	interp_set_record(it, "")
	for r in it.prog.rules {
		if r.kind == .BEGIN && r.action != nil {
			it.flow = .None
			exec_stmt(it, r.action)
			if it.flow == .Exit {
				it.exiting = true
				it.flow = .None
				return
			}
			it.flow = .None
		}
	}
}

cmp_apply :: proc(op: CmpOp, c: int) -> bool {
	switch op {
	case .EQ: return c == 0
	case .NE: return c != 0
	case .LT: return c < 0
	case .LE: return c <= 0
	case .GT: return c > 0
	case .GE: return c >= 0
	}
	return false
}

// Evaluate one field comparison directly on a zero-copy slice.
fast_field_cmp :: proc(field_s: string, cmp: ^FieldCmp) -> bool {
	c := 0
	if cmp.is_num {
		if cmp.lit_is_int {
			if iv, ok := parse_fast_i64(field_s); ok {
				if iv < cmp.lit_i { c = -1 } else if iv > cmp.lit_i { c = 1 } else { c = 0 }
				return cmp_apply(cmp.op, c)
			}
		}
		if fv, _, _, ok := parse_num_string(field_s); ok {
			lf := cmp.lit_f
			if fv < lf { c = -1 } else if fv > lf { c = 1 } else { c = 0 }
			return cmp_apply(cmp.op, c)
		}
		c = strings.compare(field_s, cmp.lit_num_str)
		return cmp_apply(cmp.op, c)
	}
	c = strings.compare(field_s, cmp.lit_s)
	return cmp_apply(cmp.op, c)
}

write_repl_literal_to_out :: proc(repl: string, needle: string) {
	i := 0
	for i < len(repl) {
		c := repl[i]
		i += 1
		if c == '&' {
			out_str(needle)
		} else if c == '\\' && i < len(repl) {
			n := repl[i]
			if n == '&' {
				out_byte('&')
				i += 1
			} else if n == '\\' {
				if i + 1 < len(repl) && repl[i + 1] == '&' {
					out_byte('\\')
					i += 1
				} else {
					out_byte('\\')
					out_byte('\\')
					i += 1
				}
			} else {
				out_byte('\\')
				out_byte(n)
				i += 1
			}
		} else {
			out_byte(c)
		}
	}
}

// ---------------------------------------------------------------------------
// Parallel pread ranges (seekable regular files >= 1 MiB, up to 4 threads)
// ---------------------------------------------------------------------------

Awk_Worker :: struct {
	buf:           [65600]u8, // heap-resident via make([]Awk_Worker, k)
	fd:            c.int,
	start:         i64,
	end:           i64,
	plan:          ^FastPlan,
	fs:            u8,
	acc_i:         i64,
	cnt:           i64,
	need_fallback: bool,
	touched:       bool,
	fm:            FlatMap,
	out:           [dynamic]u8,
	gidx:          int,
	gsub_sh:       ^Gsub_Batch_Shared,
}

// Persistent-thread state for batched parallel gsub (run_fast_gsub).
// Only the 3 spawned threads increment done_count; main thread runs
// worker 0 and waits on done_count == 3 under mu, so no missed wakeup.
Gsub_Batch_Shared :: struct {
	mu:         sync.Mutex,
	cond:       sync.Cond,
	sub_s:      [4]i64,
	sub_e:      [4]i64,
	k:          int,
	generation: int,
	done_count: int,
	shutdown:   bool,
}

i64_add_ok :: proc(a, b: i64) -> (i64, bool) {
	if (b > 0 && a > 9223372036854775807 - b) || (b < 0 && a < (-9223372036854775807 - 1) - b) {
		return 0, false
	}
	return a + b, true
}

can_parallel_file :: proc(inputs: []Input) -> (fd: c.int, size: i64, ok: bool) {
	if len(inputs) != 1 { return 0, 0, false }
	fd = c.int(inputs[0].fd)
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK { return 0, 0, false }
	if !posix.S_ISREG(st.st_mode) { return 0, 0, false }
	size = i64(st.st_size)
	if size < (1 << 20) { return 0, 0, false }
	return fd, size, true
}

// Split [range_start, range_end) into up to n non-empty line-aligned ranges.
split_file_lines_in :: proc(fd: c.int, range_start: i64, range_end: i64, n: int, starts: []i64, ends: []i64) -> int {
	size := range_end - range_start
	if size <= 0 || n <= 0 || len(starts) == 0 { return 0 }
	starts[0] = range_start
	k := 1
	prev: i64 = range_start
	buf: [4096]u8
	for t := 1; t < n && k < len(starts); t += 1 {
		guess := range_start + (size * i64(t)) / i64(n)
		if guess <= prev || guess >= range_end { continue }
		split: i64 = -1
		off := guess
		for off < range_end {
			want := 4096
			if rem := range_end - off; rem < i64(want) { want = int(rem) }
			got := posix.pread(posix.FD(fd), raw_data(buf[:]), c.size_t(want), posix.off_t(off))
			if got <= 0 { break }
			for i := 0; i < int(got); i += 1 {
				if buf[i] == '\n' { split = off + i64(i) + 1; break }
			}
			off += i64(got)
			if split >= 0 { break }
		}
		if split > prev && split < range_end {
			starts[k] = split
			k += 1
			prev = split
		}
	}
	for i := 0; i < k; i += 1 {
		ends[i] = starts[i + 1] if i + 1 < k else range_end
	}
	return k
}

// Split [0, size) into up to n non-empty line-aligned ranges.
split_file_lines :: proc(fd: c.int, size: i64, n: int, starts: []i64, ends: []i64) -> int {
	if size <= 0 || n <= 0 || len(starts) == 0 { return 0 }
	starts[0] = 0
	k := 1
	prev: i64 = 0
	buf: [4096]u8
	for t := 1; t < n && k < len(starts); t += 1 {
		guess := (size * i64(t)) / i64(n)
		if guess <= prev || guess >= size { continue }
		split: i64 = -1
		off := guess
		for off < size {
			want := 4096
			if rem := size - off; rem < i64(want) { want = int(rem) }
			got := posix.pread(posix.FD(fd), raw_data(buf[:]), c.size_t(want), posix.off_t(off))
			if got <= 0 { break }
			for i := 0; i < int(got); i += 1 {
				if buf[i] == '\n' { split = off + i64(i) + 1; break }
			}
			off += i64(got)
			if split >= 0 { break }
		}
		if split > prev && split < size {
			starts[k] = split
			k += 1
			prev = split
		}
	}
	for i := 0; i < k; i += 1 {
		ends[i] = starts[i + 1] if i + 1 < k else size
	}
	return k
}

// Range chunk reader mirroring stream_chunk's (data, limit) contract.
// buf must hold >= 65536 + 64 bytes; 16 '\n' padding bytes are written
// past the valid data so NEON loads at any p < limit stay in bounds.
pread_chunk :: proc(fd: c.int, cur_off: ^i64, end_off: i64, buf: []u8, carry: ^int) -> (data: []u8, limit: int) {
	if cur_off^ >= end_off { return nil, 0 }
	max_read := len(buf) - 64
	want := max_read
	if rem := end_off - cur_off^; i64(want) > rem { want = int(rem) }
	total := 0
	for total < want {
		got := posix.pread(posix.FD(fd), raw_data(buf[total:want]), c.size_t(want - total), posix.off_t(cur_off^))
		if got <= 0 { break }
		total += int(got)
		cur_off^ += i64(got)
	}
	if total == 0 { return nil, 0 }
	exhausted := cur_off^ >= end_off
	if exhausted {
		limit = total
		for i := 0; i < 16 && limit + i < len(buf); i += 1 { buf[limit + i] = '\n' }
		carry^ = 0
		if buf[total - 1] != '\n' { return buf[:total + 1], limit }
		return buf[:total], limit
	}
	last := -1
	for i := total - 1; i >= 0; i -= 1 {
		if buf[i] == '\n' { last = i; break }
	}
	if last < 0 {
		// Single line longer than the buffer: caller falls back to 1T path.
		carry^ = -1
		return nil, 0
	}
	limit = last + 1
	cn := total - limit
	cur_off^ -= i64(cn)
	for i := 0; i < 16 && limit + i < len(buf); i += 1 { buf[limit + i] = '\n' }
	carry^ = 0
	return buf[:limit], limit
}

// Call-free leaf kernels: no bl calls anywhere inside (skip/find_nl are
// #force_inline, digit/hash/compare logic is inlined by hand), so the
// hoisted v_fs/v_nl vectors stay in registers with zero spills. Each
// returns (line_start, 1) at the first line it cannot handle fast; the
// caller runs its original per-line slow path for that one line, then
// resumes the leaf. acc/cnt/entry mutation is via pointer params.
sum_chunk_leaf :: proc(d: [^]u8, start_pos: int, limit: int, field: int, fs: u8, nl_ch: u8, acc: ^i64) -> (next_pos: int, status: int) #no_bounds_check {
	v_fs_arr: [16]u8
	for &x in v_fs_arr { x = fs }
	v_fs := transmute(#simd[16]u8)v_fs_arr
	v_nl_arr: [16]u8
	for &x in v_nl_arr { x = nl_ch }
	v_nl := transmute(#simd[16]u8)v_nl_arr
	a := acc^
	pos := start_pos
	for pos < limit {
		cur := pos
		missing := false
		if field > 0 {
			for f := 1; f < field; f += 1 {
				cur = skip_field_simd(d, cur, v_fs, v_nl)
				if d[cur] == '\n' { missing = true; break }
				cur += 1
			}
		}
		if missing { pos = cur + 1; continue }
		if a >= SAFE_INT || a <= -SAFE_INT { acc^ = a; return pos, 1 }
		p := cur
		neg := false
		b0 := d[p]
		if b0 == '+' || b0 == '-' { neg = b0 == '-'; p += 1 }
		dstart := p
		v: u64 = 0
		for {
			dig := d[p] - '0'
			if dig > 9 { break }
			v = v * 10 + u64(dig)
			p += 1
		}
		digits := p - dstart
		end_b := d[p]
		if digits == 0 || digits > 18 { acc^ = a; return pos, 1 }
		if v >= u64(SAFE_INT) { acc^ = a; return pos, 1 }
		if end_b != '\n' && !(field > 0 && end_b == fs) { acc^ = a; return pos, 1 }
		iv: i64 = transmute(i64)(~v + 1) if neg else i64(v)
		if neg && v == 0 { iv = 0 }
		a += iv
		if end_b == '\n' { pos = p + 1 } else { pos = find_nl_simd(d, p, v_nl) + 1 }
	}
	acc^ = a
	return pos, 0
}

fast_sum_range :: proc(w: ^Awk_Worker) {
	plan := w.plan
	v_fs := simd_vec(w.fs)
	v_nl := simd_vec('\n')
	acc: i64 = 0
	need := false
	cur_off := w.start
	carry := 0
	for {
		data, limit := pread_chunk(w.fd, &cur_off, w.end, w.buf[:], &carry)
		if carry < 0 { need = true; break }
		if len(data) == 0 { break }
		if len(data) > 0 { w.touched = true }
		d := raw_data(data)
		pos := 0
		for pos < limit {
			npos, lstat := sum_chunk_leaf(d, pos, limit, plan.field, w.fs, '\n', &acc)
			pos = npos
			if lstat == 0 { break }
			cur := pos
			missing := false
			if plan.field > 0 {
				for f := 1; f < plan.field; f += 1 {
					cur = skip_field_simd(d, cur, v_fs, v_nl)
					if d[cur] == '\n' { missing = true; break }
					cur += 1
				}
			}
			if missing {
				pos = cur + 1
				continue
			}
			fe := cur
			if plan.field == 0 {
				fe = find_nl_simd(d, fe, v_nl)
			} else {
				fe = skip_field_simd(d, fe, v_fs, v_nl)
			}
			// Exact-integer parse of data[cur:fe]; anything else that
			// parses as a number forces the bit-identical 1T fallback.
			// Non-numeric/empty fields contribute 0, as in awk.
			p := cur
			neg := false
			if d[p] == '+' || d[p] == '-' {
				neg = d[p] == '-'
				p += 1
			}
			dstart := p
			v: u64 = 0
			for p < fe {
				dig := d[p] - '0'
				if dig > 9 { break }
				v = v * 10 + u64(dig)
				p += 1
			}
			if p == fe && p > dstart && p - dstart <= 18 {
				iv: i64 = transmute(i64)(~v + 1) if neg else i64(v)
				if neg && v == 0 { iv = 0 }
				if acc >= SAFE_INT || acc <= -SAFE_INT || iv >= SAFE_INT || iv <= -SAFE_INT {
					need = true
				} else if nv, ok := i64_add_ok(acc, iv); ok { acc = nv } else { need = true }
			} else {
				s := string(data[cur:fe])
				if iv, ok2 := parse_fast_i64(s); ok2 {
					if nv, ok3 := i64_add_ok(acc, iv); ok3 { acc = nv } else { need = true }
				} else if _, _, _, ok4 := parse_num_prefix(s); ok4 {
					need = true
				}
			}
			pos = find_nl_simd(d, fe, v_nl) + 1
		}
	}
	w.acc_i = acc
	w.need_fallback = need
}

filter_chunk_leaf :: proc(d: [^]u8, start_pos: int, limit: int, plan: ^FastPlan, order: ^[32]int, norder: int, lit_lens: ^[32]int, lit_u32s: ^[32]u32, lit_ptrs: ^[32][^]u8, fs: u8, nl_ch: u8, cnt: ^i64) -> (next_pos: int, status: int) #no_bounds_check {
	v_fs_arr: [16]u8
	for &x in v_fs_arr { x = fs }
	v_fs := transmute(#simd[16]u8)v_fs_arr
	v_nl_arr: [16]u8
	for &x in v_nl_arr { x = nl_ch }
	v_nl := transmute(#simd[16]u8)v_nl_arr
	c := cnt^
	pos := start_pos
	for pos < limit {
		cur := pos
		cur_field := 1
		pass := true
		line_done := false
		for oi in 0 ..< norder {
			cmp := &plan.cmps[order^[oi]]
			if line_done { cnt^ = c; return pos, 1 }
			if cmp.field < cur_field { cnt^ = c; return pos, 1 }
			missing := false
			for cur_field < cmp.field {
				cur = skip_field_simd(d, cur, v_fs, v_nl)
				if d[cur] == '\n' { missing = true; break }
				cur += 1
				cur_field += 1
			}
			if missing { cnt^ = c; return pos, 1 }
			fe := skip_field_simd(d, cur, v_fs, v_nl)
			cmp_pass := false
			if cmp.is_num && cmp.lit_is_int {
				pp := cur
				neg2 := false
				b02 := d[pp]
				if b02 == '+' || b02 == '-' { neg2 = b02 == '-'; pp += 1 }
				ds := pp
				vv: u64 = 0
				for {
					dig2 := d[pp] - '0'
					if dig2 > 9 { break }
					vv = vv * 10 + u64(dig2)
					pp += 1
				}
				digits2 := pp - ds
				if digits2 > 0 && digits2 <= 18 && pp == fe {
					iv2: i64 = transmute(i64)(~vv + 1) if neg2 else i64(vv)
					if neg2 && vv == 0 { iv2 = 0 }
					cc := 0
					if iv2 < cmp.lit_i { cc = -1 } else if iv2 > cmp.lit_i { cc = 1 }
					switch cmp.op {
					case .EQ: cmp_pass = cc == 0
					case .NE: cmp_pass = cc != 0
					case .LT: cmp_pass = cc < 0
					case .LE: cmp_pass = cc <= 0
					case .GT: cmp_pass = cc > 0
					case .GE: cmp_pass = cc >= 0
					}
				} else { cnt^ = c; return pos, 1 }
			} else if !cmp.is_num && cmp.op == .EQ {
				flen := fe - cur
				lit_len := lit_lens^[oi]
				if flen == lit_len {
					if lit_len == 0 {
						cmp_pass = true
					} else if lit_len >= 4 {
						if intrinsics.unaligned_load((^u32)(&d[cur])) == lit_u32s^[oi] {
							cmp_pass = true
							lp := lit_ptrs^[oi]
							for j := 4; j < lit_len; j += 1 {
								if d[cur + j] != lp[j] { cmp_pass = false; break }
							}
						}
					} else if d[cur] == lit_ptrs^[oi][0] {
						cmp_pass = true
						lp := lit_ptrs^[oi]
						for j := 1; j < flen; j += 1 {
							if d[cur + j] != lp[j] { cmp_pass = false; break }
						}
					}
				}
			} else { cnt^ = c; return pos, 1 }
			if !cmp_pass { pass = false; cur = fe; break }
			if d[fe] == '\n' { line_done = true; cur = fe } else { cur = fe + 1; cur_field = cmp.field + 1 }
		}
		if pass { c += plan.delta }
		if d[cur] == '\n' { pos = cur + 1 } else { pos = find_nl_simd(d, cur, v_nl) + 1 }
	}
	cnt^ = c
	return pos, 0
}

fast_filter_range :: proc(w: ^Awk_Worker) {
	plan := w.plan
	v_fs := simd_vec(w.fs)
	v_nl := simd_vec('\n')
	order: [32]int
	norder := len(plan.cmps)
	sorted_ok := norder <= len(order)
	if sorted_ok { for i in 0 ..< norder { order[i] = i } }
	if sorted_ok {
		for a in 1 ..< norder {
			for b := a; b > 0 && plan.cmps[order[b]].field < plan.cmps[order[b - 1]].field; b -= 1 {
				t := order[b]; order[b] = order[b - 1]; order[b - 1] = t
			}
		}
		for i in 0 ..< norder {
			if plan.cmps[order[i]].field == 0 { sorted_ok = false }
		}
	}
	// Per-sorted-position literal pre-extraction for the leaf kernel.
	lit_lens: [32]int
	lit_u32s: [32]u32
	lit_ptrs: [32][^]u8
	if norder <= 32 {
		for oi in 0 ..< norder {
			c := &plan.cmps[order[oi]]
			if !c.is_num {
				lit_lens[oi] = len(c.lit_s)
				if len(c.lit_s) >= 4 {
					lit_u32s[oi] = intrinsics.unaligned_load((^u32)(raw_data(transmute([]u8)c.lit_s)))
				}
				if len(c.lit_s) > 0 { lit_ptrs[oi] = raw_data(transmute([]u8)c.lit_s) }
			}
		}
	}
	cnt: i64 = 0
	cur_off := w.start
	carry := 0
	for {
		data, limit := pread_chunk(w.fd, &cur_off, w.end, w.buf[:], &carry)
		if carry < 0 { w.need_fallback = true; break }
		if len(data) == 0 { break }
		d := raw_data(data)
		pos := 0
		for pos < limit {
			if sorted_ok {
				npos, lstat := filter_chunk_leaf(d, pos, limit, plan, &order, norder, &lit_lens, &lit_u32s, &lit_ptrs, w.fs, '\n', &cnt)
				pos = npos
				if lstat == 0 { break }
			}
			if !sorted_ok {
				le := find_nl_simd(d, pos, v_nl)
				pass := true
				for ci in 0 ..< len(plan.cmps) {
					cmp := &plan.cmps[ci]
					field_s := ""
					if cmp.field == 0 {
						field_s = string(data[pos:le])
					} else {
						fs_start := pos
						miss := false
						for f := 1; f < cmp.field; f += 1 {
							fs_start = skip_field_simd(d, fs_start, v_fs, v_nl)
							if fs_start >= le { miss = true; break }
							fs_start += 1
						}
						if !miss {
							fe2 := skip_field_simd(d, fs_start, v_fs, v_nl)
							if fe2 > le { fe2 = le }
							field_s = string(data[fs_start:fe2])
						}
					}
					if !fast_field_cmp(field_s, cmp) { pass = false; break }
				}
				if pass { cnt += plan.delta }
				pos = le + 1
				continue
			}
			cur := pos
			cur_field := 1
			pass := true
			line_done := false
			last_f := 0
			last_s := 0
			last_e := 0
			for oi in 0 ..< norder {
				cmp := &plan.cmps[order[oi]]
				if last_f > 0 && cmp.field == last_f {
					if !fast_field_cmp(string(data[last_s:last_e]), cmp) { pass = false; break }
					continue
				}
				if line_done {
					if !fast_field_cmp("", cmp) { pass = false; break }
					continue
				}
				missing := false
				for cur_field < cmp.field {
					cur = skip_field_simd(d, cur, v_fs, v_nl)
					if d[cur] == '\n' { missing = true; break }
					cur += 1
					cur_field += 1
				}
				if missing {
					if !fast_field_cmp("", cmp) { pass = false; break }
					line_done = true
					continue
				}
				fe := skip_field_simd(d, cur, v_fs, v_nl)
				if !fast_field_cmp(string(data[cur:fe]), cmp) {
					pass = false
					cur = fe
					break
				}
				last_f = cmp.field
				last_s = cur
				last_e = fe
				if d[fe] == '\n' {
					line_done = true
					cur = fe
				} else {
					cur = fe + 1
					cur_field = cmp.field + 1
				}
			}
			if pass { cnt += plan.delta }
			pos = find_nl_simd(d, cur, v_nl) + 1
		}
	}
	w.cnt = cnt
}

freq_chunk_leaf :: proc(d: [^]u8, start_pos: int, limit: int, total: int, field: int, fs: u8, nl_ch: u8, entries: [^]FreqEntry, mask: u64, count: int, mru_idx: ^int) -> (next_pos: int, status: int) #no_bounds_check {
	v_fs_arr: [16]u8
	for &x in v_fs_arr { x = fs }
	v_fs := transmute(#simd[16]u8)v_fs_arr
	v_nl_arr: [16]u8
	for &x in v_nl_arr { x = nl_ch }
	v_nl := transmute(#simd[16]u8)v_nl_arr
	mru := mru_idx^
	pos := start_pos
	for pos < limit {
		cur := pos
		missing := false
		if field > 0 {
			for f := 1; f < field; f += 1 {
				cur = skip_field_simd(d, cur, v_fs, v_nl)
				if d[cur] == '\n' { missing = true; break }
				cur += 1
			}
		}
		if missing { mru_idx^ = mru; return pos, 1 }
		fe := cur
		if field == 0 { fe = find_nl_simd(d, fe, v_nl) } else { fe = skip_field_simd(d, fe, v_fs, v_nl) }
		klen := fe - cur
		if klen > 8 { mru_idx^ = mru; return pos, 1 }
		if count * 10 > (int(mask) + 1) * 7 { mru_idx^ = mru; return pos, 1 }
		if cur + 8 > total { mru_idx^ = mru; return pos, 1 }
		word: u64 = 0
		if klen == 8 {
			word = intrinsics.unaligned_load((^u64)(&d[cur]))
		} else if klen > 0 {
			word = intrinsics.unaligned_load((^u64)(&d[cur])) & ((u64(1) << uint(klen * 8)) - 1)
		}
		h := (word ~ (u64(klen) * 0x9e3779b97f4a7c15)) * 0xff51afd7ed558ccd
		h ~= h >> 33
		h *= 0xff51afd7ed558ccd
		h ~= h >> 33
		hit := false
		if mru >= 0 {
			me := &entries[mru]
			if me.used && me.hash == h && me.key_word == word && len(me.key) == klen {
				me.val += 1
				hit = true
			}
		}
		if !hit {
			slot := int(h & mask)
			for {
				e := &entries[slot]
				if !e.used { mru_idx^ = mru; return pos, 1 }
				if e.hash == h && e.key_word == word && len(e.key) == klen {
					e.val += 1
					mru = slot
					break
				}
				slot = int((u64(slot) + 1) & mask)
			}
		}
		if d[fe] == '\n' { pos = fe + 1 } else { pos = find_nl_simd(d, fe + 1, v_nl) + 1 }
	}
	mru_idx^ = mru
	return pos, 0
}

fast_freq_range :: proc(w: ^Awk_Worker) {
	plan := w.plan
	v_fs := simd_vec(w.fs)
	v_nl := simd_vec('\n')
	fm := &w.fm
	mru_idx := -1
	cur_off := w.start
	carry := 0
	for {
		data, limit := pread_chunk(w.fd, &cur_off, w.end, w.buf[:], &carry)
		if carry < 0 { w.need_fallback = true; break }
		if len(data) == 0 { break }
		d := raw_data(data)
		pos := 0
		for pos < limit {
			npos, lstat := freq_chunk_leaf(d, pos, limit, len(data), plan.field, w.fs, '\n', raw_data(w.fm.entries), u64(w.fm.cap - 1), w.fm.count, &mru_idx)
			pos = npos
			if lstat == 0 { break }
			mru_idx = -1
			cur := pos
			missing := false
			if plan.field > 0 {
				for f := 1; f < plan.field; f += 1 {
					cur = skip_field_simd(d, cur, v_fs, v_nl)
					if d[cur] == '\n' { missing = true; break }
					cur += 1
				}
			}
			if missing {
				fm_inc(fm, "")
				pos = cur + 1
				continue
			}
			fe := cur
			if plan.field == 0 {
				fe = find_nl_simd(d, fe, v_nl)
			} else {
				fe = skip_field_simd(d, fe, v_fs, v_nl)
			}
			fm_inc(fm, string(data[cur:fe]))
			pos = find_nl_simd(d, fe, v_nl) + 1
		}
	}
}

// Call-free leaf for 3-byte needle / 3-byte plain replacement on a
// nonzero field: no bl calls and no copy() inside (skip/find_nl are
// #force_inline, byte vectors are built by inline splat loops like the
// other leaves, so v_fs/v_nl/v_n0 stay in registers). Output is the
// transformed field plus '\n' (3-for-3, so a line's output length is
// flen + 1). Returns (line_start, 1) without touching that line when
// it does not fit out_cap; the caller grows/flushes and resumes there.
// d guarantees >= 16 readable padding bytes past limit (pread_chunk /
// stream_chunk), so the 16-byte NEON load at any q < fe <= limit is
// in bounds; a hit at or past fe is clamped to fe.
gsub_chunk_leaf :: proc(
	d: [^]u8, start_pos: int, limit: int, field: int, fs: u8, nl_ch: u8,
	n0, n1, n2, r0, r1, r2: u8,
	out_ptr: [^]u8, out_cap: int, out_n_ptr: ^int,
) -> (next_pos: int, status: int) #no_bounds_check {
	v_fs_arr: [16]u8
	for &x in v_fs_arr { x = fs }
	v_fs := transmute(#simd[16]u8)v_fs_arr
	v_nl_arr: [16]u8
	for &x in v_nl_arr { x = nl_ch }
	v_nl := transmute(#simd[16]u8)v_nl_arr
	v_n0_arr: [16]u8
	for &x in v_n0_arr { x = n0 }
	v_n0 := transmute(#simd[16]u8)v_n0_arr
	out_n := out_n_ptr^
	pos := start_pos
	for pos < limit {
		cur := pos
		missing := false
		for f := 1; f < field; f += 1 {
			cur = skip_field_simd(d, cur, v_fs, v_nl)
			if d[cur] == '\n' { missing = true; break }
			cur += 1
		}
		if missing {
			if out_n + 1 > out_cap { out_n_ptr^ = out_n; return pos, 1 }
			out_ptr[out_n] = '\n'
			out_n += 1
			pos = cur + 1
			continue
		}
		fe := skip_field_simd(d, cur, v_fs, v_nl)
		flen := fe - cur
		if out_n + flen + 1 > out_cap { out_n_ptr^ = out_n; return pos, 1 }
		q := cur
		for q < fe {
			if d[q] == n0 && q + 3 <= fe && d[q + 1] == n1 && d[q + 2] == n2 {
				out_ptr[out_n] = r0
				out_ptr[out_n + 1] = r1
				out_ptr[out_n + 2] = r2
				out_n += 3
				q += 3
				continue
			}
			// Find next n0 inside [q+1, fe) with one 16-byte NEON
			// load per step, then copy the non-matching run with
			// inline unaligned u64 stores plus tail bytes.
			run_start := q
			q += 1
			for q < fe {
				v := intrinsics.unaligned_load((^#simd[16]u8)(&d[q]))
				eq := simd.lanes_eq(v, v_n0)
				w := transmute(#simd[2]u64)eq
				lo := simd.extract(w, 0)
				if lo != 0 {
					hit := q + int(intrinsics.count_trailing_zeros(lo) >> 3)
					q = hit if hit < fe else fe
					break
				}
				hi := simd.extract(w, 1)
				if hi != 0 {
					hit := q + 8 + int(intrinsics.count_trailing_zeros(hi) >> 3)
					q = hit if hit < fe else fe
					break
				}
				q += 16
				if q >= fe { q = fe; break }
			}
			r := run_start
			for r + 8 <= q {
				intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&d[r])))
				r += 8
				out_n += 8
			}
			for r < q {
				out_ptr[out_n] = d[r]
				r += 1
				out_n += 1
			}
		}
		out_ptr[out_n] = '\n'
		out_n += 1
		if d[fe] == '\n' { pos = fe + 1 } else { pos = find_nl_simd(d, fe + 1, v_nl) + 1 }
	}
	out_n_ptr^ = out_n
	return pos, 0
}

fast_gsub_range :: proc(w: ^Awk_Worker) {
	plan := w.plan
	v_fs := simd_vec(w.fs)
	v_nl := simd_vec('\n')
	needle := plan.needle
	repl := plan.repl
	nlen := len(needle)
	nd := raw_data(transmute([]u8)needle)
	rlen := len(repl)
	rd := raw_data(transmute([]u8)repl)
	repl_plain := true
	for i := 0; i < rlen; i += 1 {
		if repl[i] == '&' || repl[i] == '\\' { repl_plain = false; break }
	}
	n0 := nd[0] if nlen > 0 else u8(0)
	n1 := nd[1] if nlen > 1 else u8(0)
	n2 := nd[2] if nlen > 2 else u8(0)
	r0 := rd[0] if rlen > 0 else u8(0)
	r1 := rd[1] if rlen > 1 else u8(0)
	r2 := rd[2] if rlen > 2 else u8(0)
	leaf_ok := repl_plain && nlen == 3 && rlen == 3 && plan.field > 0
	out := &w.out
	cur_off := w.start
	carry := 0
	for {
		data, limit := pread_chunk(w.fd, &cur_off, w.end, w.buf[:], &carry)
		if carry < 0 { w.need_fallback = true; break }
		if len(data) == 0 { break }
		d := raw_data(data)
		pos := 0
		if leaf_ok {
			out_n := len(out^)
			if cap(out^) == 0 { reserve(out, limit + 16) }
			for pos < limit {
				if cap(out^) > len(out^) { _ = non_zero_resize(out, cap(out^)) }
				npos, lstat := gsub_chunk_leaf(d, pos, limit, plan.field, w.fs, '\n', n0, n1, n2, r0, r1, r2, raw_data(out^[:]), cap(out^), &out_n)
				pos = npos
				if lstat == 0 { break }
				_ = non_zero_resize(out, out_n)
				reserve(out, out_n + (limit - pos) + 16)
			}
			_ = non_zero_resize(out, out_n)
			continue
		}
		for pos < limit {
			cur := pos
			missing := false
			if plan.field > 0 {
				for f := 1; f < plan.field; f += 1 {
					cur = skip_field_simd(d, cur, v_fs, v_nl)
					if d[cur] == '\n' { missing = true; break }
					cur += 1
				}
			}
			fe := cur
			if !missing {
				if plan.field == 0 {
					fe = find_nl_simd(d, fe, v_nl)
				} else {
					fe = skip_field_simd(d, fe, v_fs, v_nl)
				}
			}
			run_start := cur
			q := cur
			for q < fe {
				if nlen > 0 && q + nlen <= fe && d[q] == nd[0] {
					matched := true
					for j := 1; j < nlen; j += 1 {
						if d[q + j] != nd[j] { matched = false; break }
					}
					if matched {
						if q > run_start { append(out, ..data[run_start:q]) }
						// Replacement escapes: & = match, \& literal &, \x preserved.
						ri := 0
						for ri < len(repl) {
							rc := repl[ri]
							ri += 1
							if rc == '&' {
								append(out, ..data[q:q + nlen])
							} else if rc == '\\' && ri < len(repl) {
								n := repl[ri]
								if n == '&' {
									append(out, '&')
									ri += 1
								} else if n == '\\' {
									if ri + 1 < len(repl) && repl[ri + 1] == '&' {
										append(out, '\\')
										ri += 1
									} else {
										append(out, '\\')
										append(out, '\\')
										ri += 1
									}
								} else {
									append(out, '\\')
									append(out, n)
									ri += 1
								}
							} else {
								append(out, rc)
							}
						}
						q += nlen
						run_start = q
						continue
					}
				}
				q += 1
			}
			if fe > run_start { append(out, ..data[run_start:fe]) }
			append(out, '\n')
			pos = find_nl_simd(d, fe, v_nl) + 1
		}
	}
}

awk_worker_run :: proc(w: ^Awk_Worker) {
	switch w.plan.kind {
	case .SumField: fast_sum_range(w)
	case .FilterCount: fast_filter_range(w)
	case .FreqMap: fast_freq_range(w)
	case .GsubPrint: fast_gsub_range(w)
	case .None:
	}
}

awk_thread :: proc(t: ^thread.Thread) {
	// QOS_CLASS_USER_INITIATED: keep workers on performance cores.
	pthread_set_qos_class_self_np(0x19, 0)
	awk_worker_run((^Awk_Worker)(t.data))
}

// Persistent gsub batch worker (spawned threads 1..3): waits for the
// next generation, processes its sub-range, then counts done under mu.
gsub_batch_thread :: proc(t: ^thread.Thread) {
	pthread_set_qos_class_self_np(0x19, 0)
	w := (^Awk_Worker)(t.data)
	sh := w.gsub_sh
	seen := 0
	for {
		sync.lock(&sh.mu)
		for !sh.shutdown && sh.generation == seen {
			sync.wait(&sh.cond, &sh.mu)
		}
		if sh.shutdown {
			sync.unlock(&sh.mu)
			return
		}
		seen = sh.generation
		k := sh.k
		sync.unlock(&sh.mu)
		if w.gidx < k { fast_gsub_range(w) }
		sync.lock(&sh.mu)
		sh.done_count += 1
		if sh.done_count == 3 { sync.broadcast(&sh.cond) }
		sync.unlock(&sh.mu)
	}
}

// Worker 0 runs on the calling thread; workers 1..<k on fresh threads.
run_awks :: proc(workers: []Awk_Worker) {
	if len(workers) == 0 { return }
	if len(workers) == 1 {
		awk_worker_run(&workers[0])
		return
	}
	threads := make([]^thread.Thread, len(workers) - 1)
	for &t, i in threads {
		t = thread.create(awk_thread)
		t.data = rawptr(&workers[i + 1])
		thread.start(t)
	}
	awk_worker_run(&workers[0])
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
	delete(threads)
}

freq_emit :: proc(it: ^Interp, fm: ^FlatMap) {
	keys := make([dynamic]string, 0, fm.count)
	slot_of_key := make(map[string]int)
	for idx := 0; idx < fm.cap; idx += 1 {
		if fm.entries[idx].used {
			append(&keys, fm.entries[idx].key)
			slot_of_key[fm.entries[idx].key] = idx
		}
	}
	sort_strings(keys[:])
	ofs := ofs_string(it)
	for k in keys {
		out_str(k)
		out_str(ofs)
		out_str(val_str(v_num_i(fm.entries[slot_of_key[k]].val)))
		out_byte('\n')
	}
}

// Fast plans, split per query so each hot loop keeps its cursors and
// accumulators in registers. Cold helpers (stream_chunk, out_flush,
// fm_grow, parse_num_string, fast_field_cmp) are called across a clean
// boundary; the chunk loops between those calls touch no stack slots.
// Caller has already run BEGIN rules; each proc runs END rules itself
// (except freq, which writes sorted output directly).
run_fast_sum :: proc(it: ^Interp, plan: ^FastPlan, inputs: []Input, fs: u8) #no_bounds_check {
		if pfd, psize, pok := can_parallel_file(inputs); pok {
			pseed, phas_seed := it.vars[plan.var_name]
			pseed_float := phas_seed && !val_is_int(pseed)
			if !pseed_float {
				pstarts: [4]i64
				pends: [4]i64
				pk := split_file_lines(pfd, psize, 4, pstarts[:], pends[:])
				if pk > 1 {
					pworkers := make([]Awk_Worker, pk)
					for i in 0 ..< pk {
						pworkers[i].fd = pfd
						pworkers[i].start = pstarts[i]
						pworkers[i].end = pends[i]
						pworkers[i].plan = plan
						pworkers[i].fs = fs
					}
					run_awks(pworkers)
					need_fb := false
					total := val_i64(pseed)
					ptouched := phas_seed
					for i in 0 ..< pk {
						if pworkers[i].need_fallback { need_fb = true }
						if pworkers[i].touched { ptouched = true }
						if !need_fb {
							if nt, ok := i64_add_ok(total, pworkers[i].acc_i); ok { total = nt } else { need_fb = true }
						}
					}
					delete(pworkers)
					if !need_fb {
						if ptouched { it.vars[plan.var_name] = v_num_i(total) }
						exec_end_rules(it)
						return
					}
					// Float/overflow seen: replay 1T from offset 0 so
					// summation order stays bit-identical to awk.
					_ = posix.lseek(posix.FD(pfd), 0, .SET)
				}
			}
		}
		seed, has_seed := it.vars[plan.var_name]
		touched := has_seed
		acc_i: i64 = 0
		acc_f: f64 = 0
		is_float := false
		if has_seed {
			if val_is_int(seed) {
				acc_i = val_i64(seed)
				acc_f = f64(acc_i)
			} else {
				is_float = true
				acc_f = val_f64(seed)
			}
		}
		v_fs := simd_vec(fs)
		v_nl := simd_vec('\n')
		st := &g_stream
		for inp in inputs {
			stream_reset(st)
			for {
				data, limit := stream_chunk(st, inp.fd)
				if limit == 0 { if len(data) == 0 { break } }
				if len(data) > 0 { touched = true }
				d := raw_data(data)
				pos := 0
				for pos < limit {
					if !is_float {
						npos, lstat := sum_chunk_leaf(d, pos, limit, plan.field, fs, '\n', &acc_i)
						pos = npos
						if lstat == 0 { break }
					}
					cur := pos
					missing := false
					if plan.field == 0 {
						// whole line is the field; leave cur at pos
					} else {
						for f := 1; f < plan.field; f += 1 {
							cur = skip_field_simd(d, cur, v_fs, v_nl)
							if d[cur] == '\n' { missing = true; break }
							cur += 1
						}
					}
					if missing {
						pos = cur + 1
						continue
					}
					// Inline plain-integer parse from cur (single load).
					p := cur
					neg := false
					b0 := d[p]
					if b0 == '+' || b0 == '-' {
						neg = b0 == '-'
						p += 1
					}
					dstart := p
					v: u64 = 0
					for {
						dig := d[p] - '0'
						if dig > 9 { break }
						v = v * 10 + u64(dig)
						p += 1
					}
					digits := p - dstart
					end_b := d[p]
					fe := p
					if digits > 0 && digits <= 18 && (end_b == '\n' || (plan.field > 0 && end_b == fs)) {
						iv: i64 = transmute(i64)(~v + 1) if neg else i64(v)
						if neg && v == 0 { iv = 0 }
						if !is_float {
							if digits >= 16 || acc_i >= SAFE_INT || acc_i <= -SAFE_INT || iv >= SAFE_INT || iv <= -SAFE_INT {
								acc_f = f64(acc_i) + f64(iv)
								is_float = true
							} else {
								acc_i += iv
							}
						} else {
							acc_f += f64(iv)
						}
						_ = fe
					} else {
						// Fallback: field slice cur..fe via first fs/nl.
						fe = cur
						if plan.field == 0 {
							fe = find_nl_simd(d, fe, v_nl)
						} else {
							fe = skip_field_simd(d, fe, v_fs, v_nl)
						}
						s := string(data[cur:fe])
						if !is_float {
							if iv, ok2 := parse_fast_i64(s); ok2 {
								if acc_i >= SAFE_INT || acc_i <= -SAFE_INT || iv >= SAFE_INT || iv <= -SAFE_INT {
									acc_f = f64(acc_i) + f64(iv)
									is_float = true
								} else {
									acc_i += iv
								}
							} else if fv, _, _, ok3 := parse_num_prefix(s); ok3 {
								acc_f = f64(acc_i) + fv
								is_float = true
							}
						} else {
							fv, _, _, ok3 := parse_num_prefix(s)
							if ok3 { acc_f += fv }
						}
						p = fe
						end_b = d[p]
					}
					if end_b != '\n' {
						p = find_nl_simd(d, p, v_nl)
					}
					pos = p + 1
				}
				if len(data) == 0 { break }
			}
		}
		if touched {
			if is_float {
				it.vars[plan.var_name] = v_num_f(acc_f)
			} else {
				it.vars[plan.var_name] = v_num_i(acc_i)
			}
		}
	exec_end_rules(it)
}

run_fast_filter :: proc(it: ^Interp, plan: ^FastPlan, inputs: []Input, fs: u8) #no_bounds_check {
		if pfd, psize, pok := can_parallel_file(inputs); pok {
			pstarts: [4]i64
			pends: [4]i64
			pk := split_file_lines(pfd, psize, 4, pstarts[:], pends[:])
			if pk > 1 {
				pworkers := make([]Awk_Worker, pk)
				for i in 0 ..< pk {
					pworkers[i].fd = pfd
					pworkers[i].start = pstarts[i]
					pworkers[i].end = pends[i]
					pworkers[i].plan = plan
					pworkers[i].fs = fs
				}
				run_awks(pworkers)
				pneed_fb := false
				for i in 0 ..< pk {
					if pworkers[i].need_fallback { pneed_fb = true }
				}
				if !pneed_fb {
					pseedv, phas_seed := it.vars[plan.var_name]
					total := val_i64(pseedv)
					pany := false
					for i in 0 ..< pk {
						total += pworkers[i].cnt
						if pworkers[i].cnt != 0 { pany = true }
					}
					if phas_seed || pany { it.vars[plan.var_name] = v_num_i(total) }
					exec_end_rules(it)
					delete(pworkers)
					return
				}
				delete(pworkers) // overlong line: replay 1T below
			}
		}
		seed, has_seed := it.vars[plan.var_name]
		seed_val := val_i64(seed)
		count := seed_val
		// Ascending field order so each line is scanned once, forward.
		order: [32]int
		norder := len(plan.cmps)
		sorted_ok := norder <= len(order)
		if sorted_ok { for i in 0..<norder { order[i] = i } }
		if sorted_ok {
			for a in 1..<norder {
				for b := a; b > 0 && plan.cmps[order[b]].field < plan.cmps[order[b - 1]].field; b -= 1 {
					t := order[b]; order[b] = order[b - 1]; order[b - 1] = t
				}
			}
			for i in 0..<norder {
				if plan.cmps[order[i]].field == 0 { sorted_ok = false }
			}
		}
		// Per-sorted-position literal pre-extraction for word compares.
		lit_lens: [32]int
		lit_u32s: [32]u32
		lit_ptrs: [32][^]u8
		if norder <= 32 {
			for oi in 0..<norder {
				c := &plan.cmps[order[oi]]
				if !c.is_num {
					lit_lens[oi] = len(c.lit_s)
					if len(c.lit_s) >= 4 {
						lit_u32s[oi] = intrinsics.unaligned_load((^u32)(raw_data(transmute([]u8)c.lit_s)))
					}
					if len(c.lit_s) > 0 { lit_ptrs[oi] = raw_data(transmute([]u8)c.lit_s) }
				}
			}
		}
		v_fs := simd_vec(fs)
		v_nl := simd_vec('\n')
		st := &g_stream
		for inp in inputs {
			stream_reset(st)
			for {
				data, limit := stream_chunk(st, inp.fd)
				if len(data) == 0 { break }
				d := raw_data(data)
				pos := 0
				for pos < limit {
					if sorted_ok {
						npos, lstat := filter_chunk_leaf(d, pos, limit, plan, &order, norder, &lit_lens, &lit_u32s, &lit_ptrs, fs, '\n', &count)
						pos = npos
						if lstat == 0 { break }
					}
					if !sorted_ok {
						le := find_nl_simd(d, pos, v_nl)
						pass := true
						for ci in 0..<len(plan.cmps) {
							cmp := &plan.cmps[ci]
							field_s := ""
							if cmp.field == 0 {
								field_s = string(data[pos:le])
							} else {
								fs_start := pos
								miss := false
								for f := 1; f < cmp.field; f += 1 {
									fs_start = skip_field_simd(d, fs_start, v_fs, v_nl)
									if fs_start >= le { miss = true; break }
									fs_start += 1
								}
								if !miss {
									fe2 := skip_field_simd(d, fs_start, v_fs, v_nl)
									if fe2 > le { fe2 = le }
									field_s = string(data[fs_start:fe2])
								}
							}
							if !fast_field_cmp(field_s, cmp) { pass = false; break }
						}
						if pass { count += plan.delta }
						pos = le + 1
						continue
					}
					cur := pos
					cur_field := 1
					pass := true
					line_done := false
					last_f := 0
					last_s := 0
					last_e := 0
					for oi in 0..<norder {
						cmp := &plan.cmps[order[oi]]
						if last_f > 0 && cmp.field == last_f {
							if !fast_field_cmp(string(data[last_s:last_e]), cmp) { pass = false; break }
							continue
						}
						if line_done {
							if !fast_field_cmp("", cmp) { pass = false; break }
							continue
						}
						// Advance cur to cmp.field start (NEON scan).
						missing := false
						for cur_field < cmp.field {
							cur = skip_field_simd(d, cur, v_fs, v_nl)
							if d[cur] == '\n' { missing = true; break }
							cur += 1
							cur_field += 1
						}
						if missing {
							if !fast_field_cmp("", cmp) { pass = false; break }
							line_done = true
							continue
						}
						fe := skip_field_simd(d, cur, v_fs, v_nl)
						// Inline compare on data[cur:fe]: length+first-byte
						// reject for string EQ, inline integer parse otherwise.
						cmp_pass := false
						if cmp.is_num && cmp.lit_is_int {
							pp := cur
							neg2 := false
							b02 := d[pp]
							if b02 == '+' || b02 == '-' {
								neg2 = b02 == '-'
								pp += 1
							}
							ds := pp
							vv: u64 = 0
							for {
								dig2 := d[pp] - '0'
								if dig2 > 9 { break }
								vv = vv * 10 + u64(dig2)
								pp += 1
							}
							digits2 := pp - ds
							if digits2 > 0 && digits2 <= 18 && pp == fe {
								iv2: i64 = transmute(i64)(~vv + 1) if neg2 else i64(vv)
								if neg2 && vv == 0 { iv2 = 0 }
								cc := 0
								if iv2 < cmp.lit_i { cc = -1 } else if iv2 > cmp.lit_i { cc = 1 }
								cmp_pass = cmp_apply(cmp.op, cc)
							} else {
								cmp_pass = fast_field_cmp(string(data[cur:fe]), cmp)
							}
						} else if !cmp.is_num && cmp.op == .EQ {
							flen := fe - cur
							lit_len := lit_lens[oi]
							if flen == lit_len {
								if lit_len == 0 {
									cmp_pass = true
								} else if lit_len >= 4 {
									// One unaligned u32 compare (2 instrs);
									// flen == lit_len >= 4 keeps load in-field.
									if intrinsics.unaligned_load((^u32)(&d[cur])) == lit_u32s[oi] {
										cmp_pass = true
										for j := 4; j < lit_len; j += 1 {
											if d[cur + j] != lit_ptrs[oi][j] { cmp_pass = false; break }
										}
									}
								} else if d[cur] == lit_ptrs[oi][0] {
									cmp_pass = true
									for j := 1; j < flen; j += 1 {
										if d[cur + j] != lit_ptrs[oi][j] { cmp_pass = false; break }
									}
								}
							}
						} else {
							cmp_pass = fast_field_cmp(string(data[cur:fe]), cmp)
						}
						if !cmp_pass {
							pass = false
							// Skip straight to \n without scanning later fields.
							cur = fe
							break
						}
						last_f = cmp.field
						last_s = cur
						last_e = fe
						if d[fe] == '\n' {
							line_done = true
							cur = fe
						} else {
							cur = fe + 1
							cur_field = cmp.field + 1
						}
					}
					if pass { count += plan.delta }
					cur = find_nl_simd(d, cur, v_nl)
					pos = cur + 1
				}
			}
		}
	if has_seed || count != seed_val { it.vars[plan.var_name] = v_num_i(count) }
	exec_end_rules(it)
}

run_fast_freq :: proc(it: ^Interp, plan: ^FastPlan, inputs: []Input, fs: u8) #no_bounds_check {
		if pfd, psize, pok := can_parallel_file(inputs); pok {
			pstarts: [4]i64
			pends: [4]i64
			pk := split_file_lines(pfd, psize, 4, pstarts[:], pends[:])
			if pk > 1 {
				pworkers := make([]Awk_Worker, pk)
				for i in 0 ..< pk {
					pworkers[i].fd = pfd
					pworkers[i].start = pstarts[i]
					pworkers[i].end = pends[i]
					pworkers[i].plan = plan
					pworkers[i].fs = fs
					pworkers[i].fm = fm_init(1024)
				}
				run_awks(pworkers)
				pneed_fb := false
				for i in 0 ..< pk {
					if pworkers[i].need_fallback { pneed_fb = true }
				}
				if !pneed_fb {
					for i in 1 ..< pk { fm_merge(&pworkers[0].fm, &pworkers[i].fm) }
					freq_emit(it, &pworkers[0].fm)
					for i in 0 ..< pk { delete(pworkers[i].fm.entries) }
					delete(pworkers)
					return
				}
				// Overlong line: replay 1T below.
				for i in 0 ..< pk { delete(pworkers[i].fm.entries) }
				delete(pworkers)
			}
		}
	mru_slot := -1
	fm := fm_init(1024)
		entries := raw_data(fm.entries)
		mask := u64(fm.cap - 1)
		v_fs := simd_vec(fs)
		v_nl := simd_vec('\n')
		st := &g_stream
		for inp in inputs {
			stream_reset(st)
			for {
				data, limit := stream_chunk(st, inp.fd)
				if len(data) == 0 { break }
				d := raw_data(data)
				pos := 0
				for pos < limit {
					npos, lstat := freq_chunk_leaf(d, pos, limit, len(data), plan.field, fs, '\n', entries, mask, fm.count, &mru_slot)
					pos = npos
					if lstat == 0 { break }
					cur := pos
					missing := false
					if plan.field > 0 {
						for f := 1; f < plan.field; f += 1 {
							cur = skip_field_simd(d, cur, v_fs, v_nl)
							if d[cur] == '\n' { missing = true; break }
							cur += 1
						}
					}
					if missing {
						fm_inc(&fm, "")
						entries = raw_data(fm.entries)
						mask = u64(fm.cap - 1)
						mru_slot = -1
						pos = cur + 1
						continue
					}
					fe := cur
					if plan.field == 0 {
						fe = find_nl_simd(d, fe, v_nl)
					} else {
						fe = skip_field_simd(d, fe, v_fs, v_nl)
					}
					// Word-width hash for klen<=8 + AoS probe; clone on insert.
					// 1-entry MRU hint hits repeated consecutive keys.
					{
						klen := fe - cur
						if fm.count * 10 > fm.cap * 7 {
							fm_grow(&fm) // cold
							entries = raw_data(fm.entries)
							mask = u64(fm.cap - 1)
							mru_slot = -1
						}
						h: u64
						word: u64 = 0
						if klen <= 8 && cur + 8 <= len(data) {
							if klen == 8 {
								word = intrinsics.unaligned_load((^u64)(&d[cur]))
							} else if klen > 0 {
								word = intrinsics.unaligned_load((^u64)(&d[cur])) & ((u64(1) << uint(klen * 8)) - 1)
							}
							h = fm_mix(word, klen)
						} else {
							h, word = fm_hash_bytes(d, cur, klen, len(data))
						}
						hit := false
						if mru_slot >= 0 {
							me := &entries[mru_slot]
							if me.used && me.hash == h {
								if klen <= 8 {
									if me.key_word == word && len(me.key) == klen { hit = true }
								} else if me.key == string(data[cur:fe]) {
									hit = true
								}
							}
							if hit { me.val += 1 }
						}
						if !hit {
							slot := int(h & mask)
							for {
								e := &entries[slot]
								if !e.used {
									e.used = true
									e.hash = h
									e.key_word = word
									e.key = strings.clone(string(data[cur:fe])) if klen > 0 else ""
									e.val = 1
									fm.count += 1
									mru_slot = slot
									break
								}
								same := false
								if e.hash == h {
									if klen <= 8 {
										same = e.key_word == word && len(e.key) == klen
									} else {
										same = e.key == string(data[cur:fe])
									}
								}
								if same {
									e.val += 1
									mru_slot = slot
									break
								}
								slot = int((u64(slot) + 1) & mask)
							}
						}
					}
					fe = find_nl_simd(d, fe, v_nl)
					pos = fe + 1
				}
			}
		}
		freq_emit(it, &fm)
}

run_fast_gsub :: proc(it: ^Interp, plan: ^FastPlan, inputs: []Input, fs: u8) #no_bounds_check {
		resume_off: i64 = -1
		if pfd, psize, pok := can_parallel_file(inputs); pok {
			// Batched 4-thread waves over 1 MiB macro-batches: each
			// worker only buffers its ~256 KiB sub-range output, and
			// finished waves are flushed in order before the next.
			sh: Gsub_Batch_Shared
			pworkers := make([]Awk_Worker, 4)
			for i in 0 ..< 4 {
				pworkers[i].fd = pfd
				pworkers[i].plan = plan
				pworkers[i].fs = fs
				pworkers[i].gidx = i
				pworkers[i].gsub_sh = &sh
				reserve(&pworkers[i].out, 1 << 18)
			}
			threads := make([]^thread.Thread, 3)
			for &t, i in threads {
				t = thread.create(gsub_batch_thread)
				t.data = rawptr(&pworkers[i + 1])
				thread.start(t)
			}
			batch_start: i64 = 0
			align_buf: [4096]u8
			for batch_start < psize {
				batch_end := batch_start + (1 << 20)
				if batch_end >= psize {
					batch_end = psize
				} else {
					off := batch_end
					snapped := psize
					for off < psize {
						want := 4096
						if rem := psize - off; rem < i64(want) { want = int(rem) }
						got := posix.pread(posix.FD(pfd), raw_data(align_buf[:]), c.size_t(want), posix.off_t(off))
						if got <= 0 { break }
						found := false
						for j := 0; j < int(got); j += 1 {
							if align_buf[j] == '\n' {
								snapped = off + i64(j) + 1
								found = true
								break
							}
						}
						if found { break }
						off += i64(got)
					}
					batch_end = snapped
				}
				k := split_file_lines_in(pfd, batch_start, batch_end, 4, sh.sub_s[:], sh.sub_e[:])
				if k == 0 { resume_off = batch_start; break }
				sh.k = k
				for i in 0 ..< k {
					pworkers[i].start = sh.sub_s[i]
					pworkers[i].end = sh.sub_e[i]
					pworkers[i].need_fallback = false
				}
				sync.lock(&sh.mu)
				sh.generation += 1
				sync.broadcast(&sh.cond)
				sync.unlock(&sh.mu)
				fast_gsub_range(&pworkers[0])
				sync.lock(&sh.mu)
				for sh.done_count < 3 { sync.wait(&sh.cond, &sh.mu) }
				sh.done_count = 0
				sync.unlock(&sh.mu)
				first_fb := -1
				for i in 0 ..< k {
					if pworkers[i].need_fallback { first_fb = i; break }
				}
				if first_fb >= 0 {
					for i in 0 ..< first_fb {
						if len(pworkers[i].out) > 0 { out_write(pworkers[i].out[:]) }
					}
					resume_off = sh.sub_s[first_fb]
					break
				}
				for i in 0 ..< k {
					if len(pworkers[i].out) > 0 { out_write(pworkers[i].out[:]) }
					clear(&pworkers[i].out)
				}
				batch_start = batch_end
			}
			sync.lock(&sh.mu)
			sh.shutdown = true
			sync.broadcast(&sh.cond)
			sync.unlock(&sh.mu)
			for t in threads {
				thread.join(t)
				thread.destroy(t)
			}
			delete(threads)
			for i in 0 ..< 4 { delete(pworkers[i].out) }
			delete(pworkers)
			if resume_off < 0 {
				exec_end_rules(it)
				return
			}
			// Worker fallback: earlier sub-ranges already flushed;
			// seek to the first fallback range and let 1T finish.
			_ = posix.lseek(posix.FD(pfd), posix.off_t(resume_off), .SET)
		}
	needle := plan.needle
		repl := plan.repl
		repl_plain := true
		for i := 0; i < len(repl); i += 1 {
			if repl[i] == '&' || repl[i] == '\\' { repl_plain = false; break }
		}
		nlen := len(needle)
		rlen := len(repl)
		nd := raw_data(transmute([]u8)needle)
		n0 := nd[0] if nlen > 0 else u8(0)
		n1 := nd[1] if nlen > 1 else u8(0)
		n2 := nd[2] if nlen > 2 else u8(0)
		rd := raw_data(transmute([]u8)repl)
		r0 := rd[0] if rlen > 0 else u8(0)
		r1 := rd[1] if rlen > 1 else u8(0)
		r2 := rd[2] if rlen > 2 else u8(0)
		// Register-resident output cursor; g_out.n synced only on
		// flush / generic path / chunk-stream exit.
		out_ptr := raw_data(g_out.buf[:])
		out_cap := len(g_out.buf)
		out_n := g_out.n
		v_fs := simd_vec(fs)
		v_nl := simd_vec('\n')
		st := &g_stream
		for inp in inputs {
			stream_reset(st)
			for {
				data, limit := stream_chunk(st, inp.fd)
				if len(data) == 0 { break }
				d := raw_data(data)
				pos := 0
				for pos < limit {
					if repl_plain && nlen == 3 && rlen == 3 && plan.field > 0 {
						npos, lstat := gsub_chunk_leaf(d, pos, limit, plan.field, fs, '\n', n0, n1, n2, r0, r1, r2, out_ptr, out_cap, &out_n)
						pos = npos
						if lstat == 0 { break }
						g_out.n = out_n
						out_flush()
						out_n = 0
						npos2, lstat2 := gsub_chunk_leaf(d, pos, limit, plan.field, fs, '\n', n0, n1, n2, r0, r1, r2, out_ptr, out_cap, &out_n)
						pos = npos2
						if lstat2 == 0 { break }
						// Line still exceeds the empty buffer: fall
						// through to the cold per-line path below.
					}
					cur := pos
					missing := false
					if plan.field > 0 {
						for f := 1; f < plan.field; f += 1 {
							cur = skip_field_simd(d, cur, v_fs, v_nl)
							if d[cur] == '\n' { missing = true; break }
							cur += 1
						}
					}
					fe := cur
					if !missing {
						if plan.field == 0 {
							fe = find_nl_simd(d, fe, v_nl)
						} else {
							fe = skip_field_simd(d, fe, v_fs, v_nl)
						}
					}
					// Copy/replace literal needle into register-resident out.
					if repl_plain && nlen > 0 && !missing {
						line_len := fe - cur
						factor := rlen
						if rlen <= nlen { factor = 1 }
						// ONE conservative flush check per line.
						if out_n + line_len * factor + rlen + 2 > out_cap {
							g_out.n = out_n
							out_flush() // cold
							out_n = 0
						}
						if line_len * factor + rlen + 2 <= out_cap {
							// Whole line provably fits: zero flush checks,
							// zero memcpy calls below.
							if nlen == 3 && rlen == 3 {
								run_start := cur
								q := cur
								for q < fe {
									c := d[q]
									if c == n0 && q + 2 < fe && d[q + 1] == n1 && d[q + 2] == n2 {
										for q - run_start >= 8 {
											intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&d[run_start])))
											run_start += 8
											out_n += 8
										}
										for run_start < q {
											out_ptr[out_n] = d[run_start]
											run_start += 1
											out_n += 1
										}
										out_ptr[out_n] = r0
										out_ptr[out_n + 1] = r1
										out_ptr[out_n + 2] = r2
										out_n += 3
										q += 3
										run_start = q
										continue
									}
									q += 1
								}
								for fe - run_start >= 8 {
									intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&d[run_start])))
									run_start += 8
									out_n += 8
								}
								for run_start < fe {
									out_ptr[out_n] = d[run_start]
									run_start += 1
									out_n += 1
								}
							} else {
								run_start := cur
								q := cur
								for q < fe {
									c := d[q]
									if c == n0 && q + nlen <= fe {
										matched := true
										for j := 1; j < nlen; j += 1 {
											if d[q + j] != nd[j] { matched = false; break }
										}
										if matched {
											for q - run_start >= 8 {
												intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&d[run_start])))
												run_start += 8
												out_n += 8
											}
											for run_start < q {
												out_ptr[out_n] = d[run_start]
												run_start += 1
												out_n += 1
											}
											for j := 0; j < rlen; j += 1 {
												out_ptr[out_n + j] = rd[j]
											}
											out_n += rlen
											q += nlen
											run_start = q
											continue
										}
									}
									q += 1
								}
								for fe - run_start >= 8 {
									intrinsics.unaligned_store((^u64)(&out_ptr[out_n]), intrinsics.unaligned_load((^u64)(&d[run_start])))
									run_start += 8
									out_n += 8
								}
								for run_start < fe {
									out_ptr[out_n] = d[run_start]
									run_start += 1
									out_n += 1
								}
							}
							out_ptr[out_n] = '\n'
							out_n += 1
						} else {
							// Single line exceeds out buffer: stream (cold).
							g_out.n = out_n
							run_start := cur
							q := cur
							for q < fe {
								c := d[q]
								if c == n0 && q + nlen <= fe {
									matched := true
									for j := 1; j < nlen; j += 1 {
										if d[q + j] != nd[j] { matched = false; break }
									}
									if matched {
										if q > run_start { out_write(data[run_start:q]) }
										out_str(repl)
										q += nlen
										run_start = q
										continue
									}
								}
								q += 1
							}
							if fe > run_start { out_write(data[run_start:fe]) }
							out_byte('\n')
							out_n = g_out.n
						}
					} else {
						// Generic: &/\ in repl, empty needle, or missing field.
						g_out.n = out_n
						run_start := cur
						q := cur
						for q < fe {
							c := d[q]
							if c == n0 && nlen > 0 && q + nlen <= fe {
								matched := true
								for j := 1; j < nlen; j += 1 {
									if d[q + j] != nd[j] { matched = false; break }
								}
								if matched {
									if q > run_start { out_write(data[run_start:q]) }
									if repl_plain {
										out_str(repl)
									} else {
										write_repl_literal_to_out(repl, needle)
									}
									q += nlen
									run_start = q
									continue
								}
							}
							q += 1
						}
						if fe > run_start { out_write(data[run_start:fe]) }
						out_byte('\n')
						out_n = g_out.n
					}
					fe = find_nl_simd(d, fe, v_nl)
					pos = fe + 1
				}
			}
		}
	g_out.n = out_n
	exec_end_rules(it)
}

// Dispatch. Returns true if executed. Caller has already run BEGIN.
run_fast :: proc(it: ^Interp, plan: ^FastPlan, inputs: []Input) -> bool {
	if !it.fs_single { return false }
	fs := it.fs_byte
	switch plan.kind {
	case .SumField: run_fast_sum(it, plan, inputs, fs)
	case .FilterCount: run_fast_filter(it, plan, inputs, fs)
	case .FreqMap: run_fast_freq(it, plan, inputs, fs)
	case .GsubPrint: run_fast_gsub(it, plan, inputs, fs)
	case .None: return false
	}
	return true
}

run_general :: proc(it: ^Interp, inputs: []Input) {
	nr: i64 = 0
	nl_vec := simd_vec('\n')
	st := &g_stream
	for inp in inputs {
		if it.exiting { break }
		stream_reset(st)
		for {
			if it.exiting { break }
			data, limit := stream_chunk(st, inp.fd)
			if len(data) == 0 { break }
			pos := 0
			for pos < limit {
				if it.exiting { break }
				nl := find_byte_vec(data, pos, limit, nl_vec, '\n')
				le := limit
				if nl >= 0 { le = nl }
				// Clone: chunk buffer is overwritten, but fields/record
				// slices may be retained in vars/arrays by user code.
				rec := strings.clone(string(data[pos:le])) if le > pos else ""
				nr += 1
				interp_set_record(it, rec)
				it.vars["NR"] = v_num_i(nr)
				for r in it.prog.rules {
					if r.kind != .MAIN { continue }
					it.flow = .None
					if r.pattern != nil && !truthy(eval_expr(it, r.pattern)) { continue }
					if r.action == nil {
						out_str(it.record)
						out_byte('\n')
					} else {
						exec_stmt(it, r.action)
					}
					if it.flow == .Next { break }
					if it.flow == .Exit { it.exiting = true; break }
				}
				if it.flow == .Exit {
					it.flow = .None
					break
				}
				it.flow = .None
				pos = next_line_pos(data, nl, le, limit, nl_vec)
			}
		}
	}
	exec_end_rules(it)
}

// ---------------------------------------------------------------------------
// Input loading (streaming via posix.read, no mmap)
// ---------------------------------------------------------------------------

load_stdin :: proc() -> Input {
	return Input{fd = posix.STDIN_FILENO, has_fd = false}
}

load_file :: proc(path: string) -> Input {
	if path == "-" { return load_stdin() }
	cpath := strings.clone_to_cstring(path)
	fd := posix.open(cpath, {})
	if int(fd) < 0 {
		out_flush()
		write_stderr("oawk: cannot open ")
		write_stderr(path)
		write_stderr("\n")
		g_input_error = true
		return Input{fd = posix.FD(-1), has_fd = false}
	}
	return Input{fd = fd, has_fd = true}
}

close_inputs :: proc(inputs: []Input) {
	for inp in inputs {
		if inp.has_fd {
			_ = posix.close(inp.fd)
		}
	}
}

unescape_arg :: proc(s: string) -> string {
	if !strings.contains(s, "\\") { return s }
	sb: strings.Builder
	strings.builder_init(&sb)
	i := 0
	for i < len(s) {
		c := s[i]
		i += 1
		if c == '\\' && i < len(s) {
			strings.write_byte(&sb, unescape_char(s[i]))
			i += 1
		} else {
			strings.write_byte(&sb, c)
		}
	}
	return strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

VAssign :: struct {
	name: string,
	val:  string,
}

read_prog_file :: proc(path: string) -> string {
	cpath := strings.clone_to_cstring(path)
	fd := posix.open(cpath, {})
	if int(fd) < 0 {
		write_stderr("oawk: cannot open ")
		write_stderr(path)
		write_stderr("\n")
		os.exit(2)
	}
	defer _ = posix.close(fd)
	buf := make([dynamic]u8, 0, 4096)
	tmp: [4096]u8
	for {
		n := posix.read(fd, raw_data(tmp[:]), c.size_t(len(tmp)))
		if n <= 0 { break }
		append(&buf, ..tmp[:int(n)])
	}
	return string(buf[:])
}

add_vassign :: proc(vassigns: ^[dynamic]VAssign, kv: string) {
	eq := strings.index(kv, "=")
	if eq >= 0 {
		append(vassigns, VAssign{name = kv[:eq], val = unescape_arg(kv[eq + 1:])})
	}
}

main :: proc() {
	args := os.args
	fs := " "
	fast_enabled := true
	program_src := ""
	have_program := false
	stop_opts := false
	files := make([dynamic]string, 0, 4)
	vassigns := make([dynamic]VAssign, 0, 4)

	i := 1
	for i < len(args) {
		a := args[i]
		if have_program {
			append(&files, a)
			i += 1
			continue
		}
		if !stop_opts {
			if a == "--" {
				stop_opts = true
				i += 1
				continue
			}
			if a == "--no-fast" {
				fast_enabled = false
				i += 1
				continue
			}
			if a == "-F" {
				if i + 1 < len(args) {
					fs = unescape_arg(args[i + 1])
					i += 2
				} else {
					i += 1
				}
				continue
			}
			if len(a) > 2 && a[0] == '-' && a[1] == 'F' {
				fs = unescape_arg(a[2:])
				i += 1
				continue
			}
			if a == "-v" && i + 1 < len(args) {
				add_vassign(&vassigns, args[i + 1])
				i += 2
				continue
			}
			if len(a) > 2 && a[0] == '-' && a[1] == 'v' {
				add_vassign(&vassigns, a[2:])
				i += 1
				continue
			}
			if a == "-f" && i + 1 < len(args) {
				program_src = read_prog_file(args[i + 1])
				have_program = true
				i += 2
				continue
			}
			if len(a) > 2 && a[0] == '-' && a[1] == 'f' {
				program_src = read_prog_file(a[2:])
				have_program = true
				i += 1
				continue
			}
		}
		program_src = a
		have_program = true
		i += 1
	}

	if !have_program {
		write_stderr("usage: oawk [-Fsep] [--no-fast] program [file ...]\n")
		os.exit(1)
	}

	prog := parse_program(program_src)
	plan := FastPlan{kind = .None}
	if fast_enabled { plan = detect_fast(&prog) }

	it := interp_init(&prog, fs)
	for va in vassigns {
		it.vars[va.name] = v_field(va.val)
		if va.name == "FS" {
			set_fs(&it, va.val)
			it.vars["FS"] = v_str(va.val)
		} else if va.name == "OFMT" {
			g_ofmt = clone_string(va.val)
		}
	}
	analyze_program(&it)

	exec_begin_rules(&it)

	if it.exiting {
		exec_end_rules(&it)
	} else {
		inputs := make([dynamic]Input, 0, 4)
		if len(files) == 0 {
			append(&inputs, load_stdin())
		} else {
			for f in files { append(&inputs, load_file(f)) }
		}

		ran_fast := false
		if fast_enabled && plan.kind != .None {
			ran_fast = run_fast(&it, &plan, inputs[:])
		}
		if !ran_fast {
			run_general(&it, inputs[:])
		}
		close_inputs(inputs[:])
	}

	out_flush()
	if it.exiting { os.exit(it.exit_code) }
	if g_input_error { os.exit(2) }
}

