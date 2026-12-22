// Role: pattern compiler, SIMD literal search and backtracking regex engine.
// Wiring: main.odin calls matcher_compile, matcher_search_buffer/lines and matcher_destroy.
package main

import "base:intrinsics"
import "core:simd"

V16 :: #simd[16]u8

Node_Kind :: enum {
	Byte, Set, Group, Repeat, Backref, Look, Bol, Eol, Word, Not_Word,
}

Node :: struct {
	kind:          Node_Kind,
	ch:            u8,
	set:           [256]bool,
	wide:          bool, // consumes a whole UTF-8 sequence
	alts:          [dynamic][dynamic]^Node,
	child:         ^Node,
	min, max:      int, // max < 0 is unbounded
	lazy:          bool,
	group:         int, // capture index or backref number, 0 is none
	behind:        bool,
	negate:        bool,
	look_min:      int,
	look_max:      int,
}

Mode :: enum {
	Literals,
	Backref,
	Regex,
}

Matcher :: struct {
	mode:  Mode,
	fold:  bool,
	lits:  [dynamic][]u8,
	root:  ^Node,
	nodes: [dynamic]^Node,
	set:   ^Node, // backref prefilter class
	k:     int,
	az:    bool, // backref class is exactly [a-z]
	caps: [10][2]int,
	line:  []u8,
}

// === Section: Parser (parse_) ===

Parser :: struct {
	src:    string,
	pos:    int,
	groups: int,
	ok:     bool,
	pcre:   bool,
	m:      ^Matcher,
}

parse_new :: proc(p: ^Parser, kind: Node_Kind) -> ^Node {
	n := new(Node)
	n.kind = kind
	append(&p.m.nodes, n)
	return n
}

is_word :: proc(c: u8) -> bool {
	return c == '_' || (c >= '0' && c <= '9') || ((c | 0x20) >= 'a' && (c | 0x20) <= 'z')
}

lower :: #force_inline proc(c: u8) -> u8 {
	return c | 0x20 if c >= 'A' && c <= 'Z' else c
}

parse_class_escape :: proc(set: ^[256]bool, e: u8) -> bool {
	switch e {
	case 'w', 'W', 'd', 'D', 's', 'S':
	case:
		return false
	}
	for i in 0 ..< 256 {
		c := u8(i)
		hit: bool
		switch e | 0x20 {
		case 'w': hit = is_word(c)
		case 'd': hit = c >= '0' && c <= '9'
		case 's': hit = c == ' ' || (c >= '\t' && c <= '\r')
		}
		if hit != (e < 'a') {
			set[i] = true
		}
	}
	return true
}

parse_escape_byte :: proc(p: ^Parser, e: u8) -> u8 {
	switch e {
	case 'n': return '\n'
	case 't': return '\t'
	case 'r': return '\r'
	}
	if is_word(e) {
		p.ok = false
	}
	return e
}

parse_alts :: proc(p: ^Parser, n: ^Node) {
	seq: [dynamic]^Node
	for p.ok && p.pos < len(p.src) {
		c := p.src[p.pos]
		if c == ')' {
			break
		}
		if c == '|' {
			p.pos += 1
			append(&n.alts, seq)
			seq = nil
			continue
		}
		atom := parse_atom(p)
		if atom != nil {
			append(&seq, parse_quantifier(p, atom))
		}
	}
	append(&n.alts, seq)
}

parse_int_at :: proc(p: ^Parser) -> (v: int, ok: bool) {
	for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
		v = min(v * 10 + int(p.src[p.pos] - '0'), 100000)
		p.pos += 1
		ok = true
	}
	return
}

parse_quantifier :: proc(p: ^Parser, atom: ^Node) -> ^Node {
	if p.pos >= len(p.src) {
		return atom
	}
	lo, hi := 0, -1
	switch p.src[p.pos] {
	case '*':
		p.pos += 1
	case '+':
		lo = 1
		p.pos += 1
	case '?':
		hi = 1
		p.pos += 1
	case '{':
		save := p.pos
		p.pos += 1
		a, ok := parse_int_at(p)
		lo, hi = a, a
		if ok && p.pos < len(p.src) && p.src[p.pos] == ',' {
			p.pos += 1
			b, has := parse_int_at(p)
			hi = b if has else -1
		}
		if !ok || p.pos >= len(p.src) || p.src[p.pos] != '}' {
			p.pos = save
			return atom
		}
		p.pos += 1
	case:
		return atom
	}
	r := parse_new(p, .Repeat)
	r.child, r.min, r.max = atom, lo, hi
	if p.pos < len(p.src) && p.src[p.pos] == '?' {
		r.lazy = true
		p.pos += 1
	}
	return r
}

parse_atom :: proc(p: ^Parser) -> ^Node {
	c := p.src[p.pos]
	p.pos += 1
	switch c {
	case '^': return parse_new(p, .Bol)
	case '$': return parse_new(p, .Eol)
	case '*', '+', '?':
		p.ok = false
		return nil
	case '.':
		n := parse_new(p, .Set)
		for i in 0 ..< 256 {
			n.set[i] = i != '\n'
		}
		n.wide = true
		return n
	case '(':
		n := parse_new(p, .Group)
		if p.pos < len(p.src) && p.src[p.pos] == '?' {
			p.pos += 1
			rest := p.src[p.pos:]
			if len(rest) >= 1 && rest[0] == ':' {
				p.pos += 1
			} else if len(rest) >= 1 && (rest[0] == '=' || rest[0] == '!') {
				n.kind, n.negate = .Look, rest[0] == '!'
				p.pos += 1
				p.ok = p.ok && p.pcre
			} else if len(rest) >= 2 && rest[0] == '<' && (rest[1] == '=' || rest[1] == '!') {
				n.kind, n.behind, n.negate = .Look, true, rest[1] == '!'
				p.pos += 2
				p.ok = p.ok && p.pcre
			} else {
				p.ok = false
			}
		} else {
			p.groups += 1
			if p.groups <= 9 {
				n.group = p.groups
			}
		}
		parse_alts(p, n)
		if p.pos >= len(p.src) || p.src[p.pos] != ')' {
			p.ok = false
		}
		p.pos += 1
		if n.kind == .Look && n.behind {
			n.look_min, n.look_max = alts_byte_bounds(n.alts[:])
		}
		return n
	case '[':
		return parse_class(p)
	case '\\':
		if p.pos >= len(p.src) {
			p.ok = false
			return nil
		}
		e := p.src[p.pos]
		p.pos += 1
		if e == 'b' || e == 'B' {
			return parse_new(p, .Word if e == 'b' else .Not_Word)
		}
		if e >= '1' && e <= '9' {
			n := parse_new(p, .Backref)
			n.group = int(e - '0')
			p.ok = p.ok && p.pcre && n.group <= p.groups
			return n
		}
		set: [256]bool
		if parse_class_escape(&set, e) {
			n := parse_new(p, .Set)
			n.set = set
			n.set['\n'] = false
			n.wide = e < 'a'
			return n
		}
		n := parse_new(p, .Byte)
		n.ch = parse_escape_byte(p, e)
		return n
	}
	n := parse_new(p, .Byte)
	n.ch = c
	// A quantifier applies to the whole UTF-8 character.
	if c >= 0xc0 {
		end := p.pos
		for end < len(p.src) && p.src[end] & 0xc0 == 0x80 {
			end += 1
		}
		if end < len(p.src) && (p.src[end] == '*' || p.src[end] == '+' || p.src[end] == '?' || p.src[end] == '{') {
			g := parse_new(p, .Group)
			seq: [dynamic]^Node
			append(&seq, n)
			for p.pos < end {
				b := parse_new(p, .Byte)
				b.ch = p.src[p.pos]
				append(&seq, b)
				p.pos += 1
			}
			append(&g.alts, seq)
			return g
		}
	}
	return n
}

parse_class :: proc(p: ^Parser) -> ^Node {
	n := parse_new(p, .Set)
	negate := p.pos < len(p.src) && p.src[p.pos] == '^'
	if negate {
		p.pos += 1
	}
	start := p.pos
	for p.pos < len(p.src) && (p.src[p.pos] != ']' || p.pos == start) {
		c := p.src[p.pos]
		p.pos += 1
		if c == '[' && p.pos < len(p.src) && p.src[p.pos] == ':' {
			p.ok = false // POSIX classes are unsupported
		}
		if c == '\\' && p.pos < len(p.src) {
			e := p.src[p.pos]
			p.pos += 1
			if parse_class_escape(&n.set, e) {
				continue
			}
			c = parse_escape_byte(p, e)
		}
		hi := c
		if p.pos + 1 < len(p.src) && p.src[p.pos] == '-' && p.src[p.pos + 1] != ']' {
			hi = p.src[p.pos + 1]
			p.pos += 2
			if hi == '\\' && p.pos < len(p.src) {
				hi = parse_escape_byte(p, p.src[p.pos])
				p.pos += 1
			}
		}
		for i := int(c); i <= int(hi); i += 1 {
			n.set[i] = true
		}
	}
	if p.pos >= len(p.src) {
		p.ok = false
	}
	p.pos += 1
	if p.m.fold {
		parse_fold_set(&n.set)
	}
	if negate {
		for &b in n.set {
			b = !b
		}
		n.wide = true
	}
	n.set['\n'] = false
	return n
}

parse_fold_set :: proc(set: ^[256]bool) {
	for i in int('a') ..= int('z') {
		hit := set[i] || set[i - 32]
		set[i], set[i - 32] = hit, hit
	}
}

// === Section: Compile (matcher_) ===

matcher_compile :: proc(pattern: string, fixed, pcre, ignore_case: bool) -> (m: Matcher, ok: bool) {
	m.fold = ignore_case
	if fixed {
		lit := make([]u8, len(pattern))
		copy(lit, pattern)
		append(&m.lits, lit)
		return m, true
	}
	p := Parser{src = pattern, ok = true, pcre = pcre, m = &m}
	root := parse_new(&p, .Group)
	parse_alts(&p, root)
	if !p.ok || p.pos < len(p.src) {
		return m, false
	}
	m.root = root

	// Pure literal or small literal alternation.
	pure := len(root.alts) <= 8
	for alt in root.alts {
		pure = pure && len(alt) > 0
		for n in alt {
			pure = pure && n.kind == .Byte
		}
	}
	if pure {
		for alt in root.alts {
			lit := make([]u8, len(alt))
			for n, i in alt {
				lit[i] = n.ch
			}
			append(&m.lits, lit)
		}
		return m, true
	}

	m.mode = .Regex
	if len(root.alts) != 1 {
		return m, true
	}
	seq := root.alts[0][:]

	// (class{K})literal\1
	if len(seq) >= 3 {
		g, last := seq[0], seq[len(seq) - 1]
		if g.kind == .Group && g.group == 1 && len(g.alts) == 1 && len(g.alts[0]) == 1 && last.kind == .Backref && last.group == 1 {
			r := g.alts[0][0]
			if r.kind == .Repeat && r.min == r.max && r.min > 0 && r.child.kind == .Set && !r.child.wide {
				middle := seq[1:len(seq) - 1]
				all := true
				for n in middle {
					all = all && n.kind == .Byte && n.ch != '\n'
				}
				if all {
					lit := make([]u8, len(middle))
					for n, i in middle {
						lit[i] = n.ch
					}
					append(&m.lits, lit)
					m.mode, m.set, m.k = .Backref, r.child, r.min
					m.az = true
					for i in 0 ..< 256 {
						m.az = m.az && r.child.set[i] == (u8(i) - 'a' <= 25)
					}
					return m, true
				}
			}
		}
	}

	// Longest required literal run.
	best_at, best_len, run := 0, 0, 0
	for n, i in seq {
		run = run + 1 if n.kind == .Byte && n.ch != '\n' else 0
		if run > best_len {
			best_at, best_len = i + 1 - run, run
		}
	}
	if best_len > 0 {
		lit := make([]u8, best_len)
		for i in 0 ..< best_len {
			lit[i] = seq[best_at + i].ch
		}
		append(&m.lits, lit)
	}
	return m, true
}

matcher_destroy :: proc(m: ^Matcher) {
	for n in m.nodes {
		for alt in n.alts {
			delete(alt)
		}
		delete(n.alts)
		free(n)
	}
	for lit in m.lits {
		delete(lit)
	}
	delete(m.nodes)
	delete(m.lits)
}

// === Section: Backtracker (bt_) ===

Cont_Kind :: enum {
	Accept, At, Seq, Group_End, Repeat,
}

Cont :: struct {
	kind:  Cont_Kind,
	seq:   []^Node,
	node:  ^Node,
	index: int, // next seq index, repeat count or required end position
	start: int,
	next:  ^Cont,
}

// Width of a one-character node at pos, 0 on mismatch.
bt_step :: #force_inline proc(m: ^Matcher, n: ^Node, pos: int) -> int {
	if pos >= len(m.line) {
		return 0
	}
	c := m.line[pos]
	if n.kind == .Byte {
		return 1 if c == n.ch || (m.fold && lower(c) == lower(n.ch)) else 0
	}
	if !n.set[c] {
		return 0
	}
	w := 1
	if n.wide && c >= 0xc0 {
		for pos + w < len(m.line) && m.line[pos + w] & 0xc0 == 0x80 {
			w += 1
		}
	}
	return w
}

bt_resume :: proc(m: ^Matcher, k: ^Cont, pos: int) -> bool {
	switch k.kind {
	case .Accept:
		return true
	case .At:
		return pos == k.index
	case .Seq:
		return bt_seq(m, k.seq, k.index, pos, k.next)
	case .Group_End:
		g := k.node.group
		if g == 0 {
			return bt_resume(m, k.next, pos)
		}
		old := m.caps[g]
		m.caps[g] = {k.start, pos}
		if bt_resume(m, k.next, pos) {
			return true
		}
		m.caps[g] = old
		return false
	case .Repeat:
		if pos == k.start {
			return bt_resume(m, k.next, pos)
		}
		return bt_repeat(m, k.node, k.index, pos, k.next)
	}
	return false
}

bt_repeat :: proc(m: ^Matcher, r: ^Node, count, pos: int, k: ^Cont) -> bool {
	again := Cont{kind = .Repeat, node = r, index = count + 1, start = pos, next = k}
	one := [1]^Node{r.child}
	if count < r.min {
		// Required iterations may be empty, so disable the empty check.
		again.start = -1
		return bt_seq(m, one[:], 0, pos, &again)
	}
	more := r.max < 0 || count < r.max
	if r.lazy {
		return bt_resume(m, k, pos) || (more && bt_seq(m, one[:], 0, pos, &again))
	}
	return (more && bt_seq(m, one[:], 0, pos, &again)) || bt_resume(m, k, pos)
}

bt_group :: proc(m: ^Matcher, n: ^Node, pos: int, k: ^Cont) -> bool {
	for alt in n.alts {
		if bt_seq(m, alt[:], 0, pos, k) {
			return true
		}
	}
	return false
}

alts_byte_bounds :: proc(alts: [][dynamic]^Node) -> (lo, hi: int) {
	if len(alts) == 0 {
		return 0, 0
	}
	lo = max(int)
	hi = 0
	for alt in alts {
		alo, ahi := 0, 0
		for item in alt {
			il, ih := node_byte_bounds(item)
			alo += il
			if ahi < 0 || ih < 0 {
				ahi = -1
			} else {
				ahi += ih
			}
		}
		if alo < lo {
			lo = alo
		}
		if hi < 0 || ahi < 0 {
			hi = -1
		} else if ahi > hi {
			hi = ahi
		}
	}
	if lo == max(int) {
		lo = 0
	}
	return lo, hi
}

node_byte_bounds :: proc(n: ^Node) -> (lo, hi: int) {
	switch n.kind {
	case .Byte:
		return 1, 1
	case .Set:
		return 1, n.wide ? 4 : 1
	case .Bol, .Eol, .Word, .Not_Word, .Look:
		return 0, 0
	case .Backref:
		return 0, -1
	case .Repeat:
		cl, ch := node_byte_bounds(n.child)
		lo = cl * n.min
		if n.max < 0 || ch < 0 {
			return lo, -1
		}
		return lo, ch * n.max
	case .Group:
		return alts_byte_bounds(n.alts[:])
	}
	return 0, -1
}

bt_look :: proc(m: ^Matcher, n: ^Node, pos: int) -> bool {
	if !n.behind {
		accept := Cont{kind = .Accept}
		return bt_group(m, n, pos, &accept)
	}
	at := Cont{kind = .At, index = pos}
	min_s := 0
	if n.look_max >= 0 {
		min_s = max(0, pos - n.look_max)
	}
	max_s := pos - n.look_min
	if max_s < min_s {
		return false
	}
	for start := max_s; start >= min_s; start -= 1 {
		if bt_group(m, n, start, &at) {
			return true
		}
	}
	return false
}

bt_seq :: proc(m: ^Matcher, seq: []^Node, index, pos: int, k: ^Cont) -> bool {
	i, pos := index, pos
	for i < len(seq) {
		n := seq[i]
		i += 1
		switch n.kind {
		case .Byte, .Set:
			w := bt_step(m, n, pos)
			if w == 0 {
				return false
			}
			pos += w
		case .Bol:
			if pos != 0 {
				return false
			}
		case .Eol:
			if pos != len(m.line) {
				return false
			}
		case .Word, .Not_Word:
			a := pos > 0 && is_word(m.line[pos - 1])
			b := pos < len(m.line) && is_word(m.line[pos])
			if (a != b) != (n.kind == .Word) {
				return false
			}
		case .Backref:
			span := m.caps[n.group]
			if span[0] < 0 {
				return false
			}
			size := span[1] - span[0]
			if pos + size > len(m.line) || !bytes_equal(m, m.line[pos:pos + size], m.line[span[0]:span[1]]) {
				return false
			}
			pos += size
		case .Look:
			if bt_look(m, n, pos) == n.negate {
				return false
			}
		case .Group:
			rest := Cont{kind = .Seq, seq = seq, index = i, next = k}
			end := Cont{kind = .Group_End, node = n, start = pos, next = &rest}
			return bt_group(m, n, pos, &end)
		case .Repeat:
			rest := Cont{kind = .Seq, seq = seq, index = i, next = k}
			c := n.child
			if c.kind != .Byte && c.kind != .Set {
				return bt_repeat(m, n, 0, pos, &rest)
			}
			// Iterative path for single characters: no recursion per byte.
			at, count := pos, 0
			for count < n.min {
				w := bt_step(m, c, at)
				if w == 0 {
					return false
				}
				at += w
				count += 1
			}
			floor := at
			if n.lazy {
				for {
					if bt_resume(m, &rest, at) {
						return true
					}
					w := bt_step(m, c, at)
					if w == 0 || (n.max >= 0 && count >= n.max) {
						return false
					}
					at += w
					count += 1
				}
			}
			for n.max < 0 || count < n.max {
				w := bt_step(m, c, at)
				if w == 0 {
					break
				}
				at += w
				count += 1
			}
			for {
				if bt_resume(m, &rest, at) {
					return true
				}
				if at <= floor {
					return false
				}
				at -= 1
				for c.wide && at > floor && m.line[at] & 0xc0 == 0x80 {
					at -= 1
				}
			}
		}
	}
	return bt_resume(m, k, pos)
}

bt_line :: proc(m: ^Matcher, line: []u8) -> bool {
	m.line = line
	accept := Cont{kind = .Accept}
	anchored := len(m.root.alts) == 1 && len(m.root.alts[0]) > 0 && m.root.alts[0][0].kind == .Bol
	for start in 0 ..= len(line) {
		if start < len(line) && line[start] & 0xc0 == 0x80 {
			continue
		}
		for &c in m.caps {
			c = {-1, -1}
		}
		if bt_group(m, m.root, start, &accept) {
			return true
		}
		if anchored {
			break
		}
	}
	return false
}

// === Section: SIMD search (find_) ===

bytes_equal :: #force_inline proc(m: ^Matcher, a, b: []u8) -> bool {
	if !m.fold {
		return string(a) == string(b)
	}
	if len(a) != len(b) {
		return false
	}
	for c, i in a {
		if lower(c) != lower(b[i]) {
			return false
		}
	}
	return true
}

load16 :: #force_inline proc(data: []u8, i: int) -> V16 {
	return intrinsics.unaligned_load((^V16)(raw_data(data[i:i + 16])))
}

// Lanes are compared as (v | mask) == want; mask folds ASCII letters.
find_anchor :: proc(m: ^Matcher, c: u8) -> (mask, want: V16) {
	bit: u8 = 0x20 if m.fold && (c | 0x20) >= 'a' && (c | 0x20) <= 'z' else 0
	return V16(bit), V16(c | bit)
}

find_byte :: proc(data: []u8, from: int, c: u8) -> int {
	i := from
	want := V16(c)
	for ; i + 16 <= len(data); i += 16 {
		bits := transmute([2]u64)simd.lanes_eq(load16(data, i), want)
		if bits[0] != 0 {
			return i + int(intrinsics.count_trailing_zeros(bits[0])) / 8
		}
		if bits[1] != 0 {
			return i + 8 + int(intrinsics.count_trailing_zeros(bits[1])) / 8
		}
	}
	for ; i < len(data); i += 1 {
		if data[i] == c {
			return i
		}
	}
	return len(data)
}

find_literal :: proc(m: ^Matcher, data: []u8, from: int, lit: []u8) -> int {
	size := len(lit)
	if size == 0 {
		return from
	}
	if !m.fold {
		return find_exact(data, from, lit)
	}
	last := size - 1
	m0, w0 := find_anchor(m, lit[0])
	m1, w1 := find_anchor(m, lit[last])
	i := from
	for i + last + 16 <= len(data) {
		// Skip 64-byte blocks without any candidate.
		for i + last + 64 <= len(data) {
			any_hit: V16
			for off := 0; off < 64; off += 16 {
				a := simd.lanes_eq(load16(data, i + off) | m0, w0)
				b := simd.lanes_eq(load16(data, i + off + last) | m1, w1)
				any_hit = any_hit | (a & b)
			}
			if simd.reduce_or(any_hit) != 0 {
				break
			}
			i += 64
		}
		if i + last + 16 > len(data) {
			break
		}
		eq := simd.lanes_eq(load16(data, i) | m0, w0) & simd.lanes_eq(load16(data, i + last) | m1, w1)
		bits := transmute([2]u64)eq
		for half in 0 ..< 2 {
			b := bits[half]
			for b != 0 {
				shift := intrinsics.count_trailing_zeros(b)
				pos := i + half * 8 + int(shift) / 8
				if bytes_equal(m, data[pos:pos + size], lit) {
					return pos
				}
				b &~= u64(0xff) << shift
			}
		}
		i += 16
	}
	for ; i + size <= len(data); i += 1 {
		if bytes_equal(m, data[i:i + size], lit) {
			return i
		}
	}
	return len(data)
}

// Case-sensitive literal search on first and last byte.
find_exact :: proc(data: []u8, from: int, lit: []u8) -> int #no_bounds_check {
	size := len(lit)
	last := size - 1
	v_first, v_last := V16(lit[0]), V16(lit[last])
	i := from
	for i + last + 16 <= len(data) {
		for i + last + 64 <= len(data) {
			h0 := simd.lanes_eq(load16(data, i), v_first) & simd.lanes_eq(load16(data, i + last), v_last)
			h1 := simd.lanes_eq(load16(data, i + 16), v_first) & simd.lanes_eq(load16(data, i + last + 16), v_last)
			h2 := simd.lanes_eq(load16(data, i + 32), v_first) & simd.lanes_eq(load16(data, i + last + 32), v_last)
			h3 := simd.lanes_eq(load16(data, i + 48), v_first) & simd.lanes_eq(load16(data, i + last + 48), v_last)
			if simd.reduce_or((h0 | h1) | (h2 | h3)) != 0 {
				break
			}
			i += 64
		}
		if i + last + 16 > len(data) {
			break
		}
		bits := transmute([2]u64)(simd.lanes_eq(load16(data, i), v_first) & simd.lanes_eq(load16(data, i + last), v_last))
		for half in 0 ..< 2 {
			b := bits[half]
			for b != 0 {
				shift := intrinsics.count_trailing_zeros(b)
				pos := i + half * 8 + int(shift) / 8
				if string(data[pos:pos + size]) == string(lit) {
					return pos
				}
				b &~= u64(0xff) << shift
			}
		}
		i += 16
	}
	for ; i + size <= len(data); i += 1 {
		if string(data[i:i + size]) == string(lit) {
			return i
		}
	}
	return len(data)
}

// find_byte for sparse hits: one reduction per 64 bytes.
find_sparse :: proc(data: []u8, from: int, c: u8) -> int #no_bounds_check {
	want := V16(c)
	i := from
	for ; i + 64 <= len(data); i += 64 {
		h0 := simd.lanes_eq(load16(data, i), want)
		h1 := simd.lanes_eq(load16(data, i + 16), want)
		h2 := simd.lanes_eq(load16(data, i + 32), want)
		h3 := simd.lanes_eq(load16(data, i + 48), want)
		if simd.reduce_or((h0 | h1) | (h2 | h3)) != 0 {
			break
		}
	}
	return find_byte(data, i, c)
}

// Skips 64-byte blocks that hold none of four bytes.
find_skip4 :: proc(data: []u8, from: int, a, b, c, d: V16) -> int #no_bounds_check {
	i := from
	for ; i + 64 <= len(data); i += 64 {
		v0, v1 := load16(data, i), load16(data, i + 16)
		v2, v3 := load16(data, i + 32), load16(data, i + 48)
		h0 := simd.lanes_eq(v0, a) | simd.lanes_eq(v0, b) | simd.lanes_eq(v0, c) | simd.lanes_eq(v0, d)
		h1 := simd.lanes_eq(v1, a) | simd.lanes_eq(v1, b) | simd.lanes_eq(v1, c) | simd.lanes_eq(v1, d)
		h2 := simd.lanes_eq(v2, a) | simd.lanes_eq(v2, b) | simd.lanes_eq(v2, c) | simd.lanes_eq(v2, d)
		h3 := simd.lanes_eq(v3, a) | simd.lanes_eq(v3, b) | simd.lanes_eq(v3, c) | simd.lanes_eq(v3, d)
		if simd.reduce_or((h0 | h1) | (h2 | h3)) != 0 {
			break
		}
	}
	return i
}

find_any_at :: proc(m: ^Matcher, data: []u8, pos: int) -> bool {
	for lit in m.lits {
		if pos + len(lit) <= len(data) && bytes_equal(m, data[pos:pos + len(lit)], lit) {
			return true
		}
	}
	return false
}

find_multi :: proc(m: ^Matcher, data: []u8, from: int) -> int {
	masks, wants: [8]V16
	n := len(m.lits)
	for lit, k in m.lits {
		masks[k], wants[k] = find_anchor(m, lit[0])
	}
	// Unique first bytes, for the case-sensitive block skip.
	first: [4]u8
	unique := 0
	for lit in m.lits {
		seen := false
		for j in 0 ..< min(unique, 4) {
			seen = seen || first[j] == lit[0]
		}
		if !seen {
			if unique < 4 {
				first[unique] = lit[0]
			}
			unique += 1
		}
	}
	skip := !m.fold && unique <= 4
	for j in max(min(unique, 4), 1) ..< 4 {
		first[j] = first[0]
	}
	a, b, c, d := V16(first[0]), V16(first[1]), V16(first[2]), V16(first[3])
	i := from
	for ; i + 16 <= len(data); i += 16 {
		if skip {
			i = find_skip4(data, i, a, b, c, d)
			if i + 16 > len(data) {
				break
			}
		}
		v := load16(data, i)
		eq: V16
		for k in 0 ..< n {
			eq = eq | simd.lanes_eq(v | masks[k], wants[k])
		}
		bits := transmute([2]u64)eq
		for half in 0 ..< 2 {
			b := bits[half]
			for b != 0 {
				shift := intrinsics.count_trailing_zeros(b)
				pos := i + half * 8 + int(shift) / 8
				if find_any_at(m, data, pos) {
					return pos
				}
				b &~= u64(0xff) << shift
			}
		}
	}
	for ; i < len(data); i += 1 {
		if find_any_at(m, data, i) {
			return i
		}
	}
	return len(data)
}

find_backref :: proc(m: ^Matcher, data: []u8, from: int) -> int {
	lit := m.lits[0]
	k := m.k
	at := from + k
	next: for {
		pos: int
		if len(lit) == 1 && !m.fold {
			pos = find_sparse(data, at, lit[0])
		} else {
			pos = find_literal(m, data, at, lit)
		}
		after := pos + len(lit)
		if pos >= len(data) || after + k > len(data) {
			return len(data)
		}
		at = pos + 1
		if k == 3 && m.az && !m.fold {
			for i in 0 ..< 3 {
				c := data[pos - 3 + i]
				if c - 'a' > 25 || c != data[after + i] {
					continue next
				}
			}
			return pos
		}
		for i in 0 ..< k {
			c := data[pos - k + i]
			d := data[after + i]
			if c == '\n' || !m.set.set[c] || (c != d && !(m.fold && lower(c) == lower(d))) {
				continue next
			}
		}
		return pos
	}
}

// === Section: Line driver (matcher_search_) ===

// data holds complete lines; returns the number of matching lines.
matcher_search_buffer :: proc(m: ^Matcher, data: []u8, prefix: string, out: ^[dynamic]u8, count_only, files_only: bool) -> int {
	total, from := 0, 0
	for from < len(data) {
		pos := from
		switch m.mode {
		case .Literals:
			if len(m.lits) == 1 {
				pos = find_literal(m, data, from, m.lits[0])
			} else {
				pos = find_multi(m, data, from)
			}
		case .Backref:
			pos = find_backref(m, data, from)
		case .Regex:
			if len(m.lits) == 1 {
				pos = find_literal(m, data, from, m.lits[0])
			}
		}
		if pos >= len(data) {
			break
		}
		start := pos
		for start > from && data[start - 1] != '\n' {
			start -= 1
		}
		end := find_byte(data, pos, '\n')
		from = end + 1
		if m.mode == .Regex && !bt_line(m, data[start:end]) {
			continue
		}
		total += 1
		if files_only {
			return 1
		}
		if !count_only {
			append(out, prefix)
			append(out, ..data[start:end])
			append(out, '\n')
		}
	}
	return total
}

matcher_search_lines :: proc(m: ^Matcher, data: []u8, prefix: string, out: ^[dynamic]u8, count_only, files_only: bool) -> int {
	return matcher_search_buffer(m, data, prefix, out, count_only, files_only)
}
