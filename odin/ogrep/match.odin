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

Inst_Op :: enum u8 {
	Char, Match, Jmp, Split, Assert,
}

Inst :: struct {
	op:     Inst_Op,
	x, y:   int,
	ch:     u8,
	node:   ^Node,
	assert: Node_Kind,
}

Matcher :: struct {
	mode:          Mode,
	fold:          bool,
	lits:          [dynamic][]u8,
	root:          ^Node,
	nodes:         [dynamic]^Node,
	set:           ^Node, // backref prefilter class
	k:             int,
	az:            bool, // backref class is exactly [a-z]
	caps:          [10][2]int,
	line:          []u8,
	invert:        bool,
	word:          bool,
	line_number:   bool,
	line_no_start: int,
	steps:         int, // backtracker budget remaining for the current line
	depth:         int,
	// Thompson NFA (present only when the pattern has no backrefs/lookarounds
	// and no wide sets); linear-time, so no catastrophic backtracking.
	has_nfa:       bool,
	prog:          [dynamic]Inst,
	visited:       []int,
	gen:           int,
	clist, nlist:  [dynamic]int,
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
	case 'n':
		p.ok = false // literal newline is not allowed in a line-oriented regex
		return '\n'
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
		if hi >= 0 && hi < lo {
			p.ok = false
		}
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
			// PCRE2 requires a fixed-length lookbehind.
			if n.look_max < 0 || n.look_min != n.look_max {
				p.ok = false
			}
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
	if c == '\n' {
		p.ok = false // literal newline is not allowed (no multiline mode)
	}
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
		if c == '\n' {
			p.ok = false
		}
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
		if hi < c {
			p.ok = false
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

pattern_has_literal_newline :: proc(pattern: string, fixed: bool) -> bool {
	for i := 0; i < len(pattern); {
		c := pattern[i]
		if c == '\n' {
			return true
		}
		if !fixed && c == '\\' && i + 1 < len(pattern) {
			if pattern[i + 1] == 'n' {
				return true
			}
			i += 2
			continue
		}
		i += 1
	}
	return false
}

matcher_compile :: proc(pattern: string, fixed, pcre, ignore_case: bool) -> (m: Matcher, ok: bool) {
	m.fold = ignore_case
	m.line_no_start = 1
	if pattern_has_literal_newline(pattern, fixed) {
		return m, false
	}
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
	for &alt in root.alts {
		pure = pure && len(alt) > 0
		for n in alt {
			pure = pure && n.kind == .Byte
		}
	}
	if pure {
		for &alt in root.alts {
			lit := make([]u8, len(alt))
			for n, i in alt {
				lit[i] = n.ch
			}
			append(&m.lits, lit)
		}
		return m, true
	}

	// \b<literal>\b (the -w wrapping for a plain word) is a word-bounded
	// literal search; handle it in the SIMD literal path, not via NFA asserts.
	if len(root.alts) == 1 {
		seq := root.alts[0][:]
		if len(seq) >= 3 && seq[0].kind == .Word && seq[len(seq) - 1].kind == .Word {
			lit: [dynamic]u8
			word_lit := true
			inner := seq[1:len(seq) - 1]
			if len(inner) == 1 && inner[0].kind == .Group && len(inner[0].alts) == 1 {
				for n in inner[0].alts[0] {
					if n.kind != .Byte || n.ch == '\n' {
						word_lit = false
						break
					}
					append(&lit, n.ch)
				}
			} else {
				for n in inner {
					if n.kind != .Byte || n.ch == '\n' {
						word_lit = false
						break
					}
					append(&lit, n.ch)
				}
			}
			if word_lit && len(lit) > 0 {
				out := make([]u8, len(lit))
				copy(out, lit[:])
				append(&m.lits, out)
				delete(lit)
				m.mode = .Literals
				m.word = true
				return m, true
			}
			delete(lit)
		}
	}

	// Line-oriented lookaround fast path: a positive literal lookbehind, a literal
	// run, and a positive literal lookahead match a line iff their concatenation
	// appears on it.
	if len(root.alts) == 1 {
		seq := root.alts[0][:]
		lit: [dynamic]u8
		look_ok := len(seq) > 0
		i := 0
		if look_ok && seq[0].kind == .Look && seq[0].behind && !seq[0].negate {
			n := seq[0]
			if len(n.alts) == 1 {
				for b in n.alts[0] {
					if b.kind != .Byte || b.ch == '\n' {
						look_ok = false
						break
					}
					append(&lit, b.ch)
				}
				if look_ok {
					i = 1
				}
			} else {
				look_ok = false
			}
		}
		if look_ok {
			for i < len(seq) && seq[i].kind == .Byte {
				if seq[i].ch == '\n' {
					look_ok = false
					break
				}
				append(&lit, seq[i].ch)
				i += 1
			}
		}
		if look_ok && i < len(seq) {
			n := seq[i]
			if i == len(seq) - 1 && n.kind == .Look && !n.behind && !n.negate && len(n.alts) == 1 {
				for b in n.alts[0] {
					if b.kind != .Byte || b.ch == '\n' {
						look_ok = false
						break
					}
					append(&lit, b.ch)
				}
				if look_ok {
					i += 1
				}
			} else {
				look_ok = false
			}
		}
		if look_ok && i == len(seq) && len(lit) > 0 {
			out := make([]u8, len(lit))
			copy(out, lit[:])
			append(&m.lits, out)
			delete(lit)
			return m, true
		}
		delete(lit)
	}

	m.mode = .Regex
	if len(root.alts) != 1 {
		compile_nfa(&m)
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
	compile_nfa(&m)
	return m, true
}

matcher_destroy :: proc(m: ^Matcher) {
	for n in m.nodes {
		for &alt in n.alts {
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
	delete(m.prog)
	delete(m.visited)
	delete(m.clist)
	delete(m.nlist)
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

// One backtracker step; false when the per-line budget is exhausted.
bt_tick :: #force_inline proc(m: ^Matcher) -> bool {
	m.steps -= 1
	return m.steps >= 0
}

bt_resume :: proc(m: ^Matcher, k: ^Cont, pos: int) -> bool {
	if !bt_tick(m) {
		return false
	}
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
		if k.start < 0 {
			// Required iteration (start encodes its start position as -pos-1)
			// matched zero-width: short-circuit the remaining required
			// count to the last one so empty repeats cannot recurse deeply.
			if pos == -k.start - 1 {
				next_count := k.index
				if next_count < k.node.min - 1 {
					next_count = k.node.min - 1
				}
				return bt_repeat(m, k.node, next_count, pos, k.next)
			}
		} else if pos == k.start {
			return bt_resume(m, k.next, pos)
		}
		return bt_repeat(m, k.node, k.index, pos, k.next)
	}
	return false
}

bt_repeat :: proc(m: ^Matcher, r: ^Node, count, pos: int, k: ^Cont) -> bool {
	if !bt_tick(m) {
		return false
	}
	again := Cont{kind = .Repeat, node = r, index = count + 1, start = pos, next = k}
	one := [1]^Node{r.child}
	if count < r.min {
		// Required iterations may be empty: encode the iteration start
		// as -pos-1 so bt_resume can spot zero-width matches and
		// short-circuit the remaining required count.
		again.start = -pos - 1
		return bt_seq(m, one[:], 0, pos, &again)
	}
	more := r.max < 0 || count < r.max
	if r.lazy {
		return bt_resume(m, k, pos) || (more && bt_seq(m, one[:], 0, pos, &again))
	}
	return (more && bt_seq(m, one[:], 0, pos, &again)) || bt_resume(m, k, pos)
}

bt_group :: proc(m: ^Matcher, n: ^Node, pos: int, k: ^Cont) -> bool {
	m.depth += 1
	if m.depth > 1000 {
		m.depth -= 1
		return false
	}
	defer m.depth -= 1
	for &alt in n.alts {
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
	for &alt in alts {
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
	m.steps += 1
	if m.steps > 2000000 {
		return false
	}
	i, pos := index, pos
	for i < len(seq) {
		if !bt_tick(m) {
			return false
		}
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

// === Section: Thompson NFA (nfa_) ===
// Linear-time simulation for patterns without backrefs/lookarounds/wide sets,
// so nested quantifiers cannot cause catastrophic backtracking.

nfa_ok_node :: proc(n: ^Node) -> bool {
	#partial switch n.kind {
	case .Backref, .Look:
		return false
	case .Set:
		return !n.wide
	case .Group:
		for &alt in n.alts {
			for item in alt {
				if !nfa_ok_node(item) {
					return false
				}
			}
		}
	case .Repeat:
		if n.min > 512 || (n.max >= 0 && n.max > 512) {
			return false
		}
		return nfa_ok_node(n.child)
	}
	return true
}

nfa_emit :: proc(m: ^Matcher, inst: Inst) -> int {
	append(&m.prog, inst)
	return len(m.prog) - 1
}

nfa_compile_seq :: proc(m: ^Matcher, seq: []^Node) {
	for n in seq {
		nfa_compile_node(m, n)
	}
}

nfa_compile_alts :: proc(m: ^Matcher, alts: [][dynamic]^Node) {
	if len(alts) == 0 {
		return
	}
	if len(alts) == 1 {
		nfa_compile_seq(m, alts[0][:])
		return
	}
	jmps: [dynamic]int
	defer delete(jmps)
	for alt, ai in alts {
		if ai < len(alts) - 1 {
			split := nfa_emit(m, Inst{op = .Split, x = len(m.prog) + 1, y = 0})
			nfa_compile_seq(m, alt[:])
			j := nfa_emit(m, Inst{op = .Jmp, x = 0})
			append(&jmps, j)
			m.prog[split].y = len(m.prog)
		} else {
			nfa_compile_seq(m, alt[:])
		}
	}
	end := len(m.prog)
	for j in jmps {
		m.prog[j].x = end
	}
}

nfa_compile_node :: proc(m: ^Matcher, n: ^Node) {
	switch n.kind {
	case .Byte, .Set:
		nfa_emit(m, Inst{op = .Char, ch = n.ch, node = n})
	case .Bol, .Eol, .Word, .Not_Word:
		nfa_emit(m, Inst{op = .Assert, x = 0, assert = n.kind})
	case .Group:
		nfa_compile_alts(m, n.alts[:])
	case .Repeat:
		for _ in 0 ..< n.min {
			nfa_compile_node(m, n.child)
		}
		if n.max < 0 {
			split := nfa_emit(m, Inst{op = .Split, x = len(m.prog) + 1, y = 0})
			nfa_compile_node(m, n.child)
			nfa_emit(m, Inst{op = .Jmp, x = split})
			m.prog[split].y = len(m.prog)
		} else {
			for _ in 0 ..< (n.max - n.min) {
				split := nfa_emit(m, Inst{op = .Split, x = len(m.prog) + 1, y = 0})
				nfa_compile_node(m, n.child)
				m.prog[split].y = len(m.prog)
			}
		}
	case .Backref, .Look:
		// Unreachable: nfa_ok_node rejected these patterns.
	}
}

compile_nfa :: proc(m: ^Matcher) {
	if m.root == nil || !nfa_ok_node(m.root) {
		return
	}
	nfa_compile_alts(m, m.root.alts[:])
	nfa_emit(m, Inst{op = .Match})
	if len(m.prog) > 8192 {
		clear(&m.prog)
		return
	}
	m.visited = make([]int, len(m.prog))
	m.has_nfa = true
}

nfa_assert_pass :: proc(m: ^Matcher, kind: Node_Kind, pos: int, line: []u8) -> bool {
	#partial switch kind {
	case .Bol:
		return pos == 0
	case .Eol:
		return pos == len(line)
	case .Word, .Not_Word:
		a := pos > 0 && is_word(line[pos - 1])
		b := pos < len(line) && is_word(line[pos])
		return (a != b) == (kind == .Word)
	case:
		return true
	}
}

nfa_add :: proc(m: ^Matcher, list: ^[dynamic]int, pc, pos: int, line: []u8) {
	if pc < 0 || pc >= len(m.prog) || m.visited[pc] == m.gen {
		return
	}
	m.visited[pc] = m.gen
	inst := m.prog[pc]
	switch inst.op {
	case .Jmp:
		nfa_add(m, list, inst.x, pos, line)
	case .Split:
		nfa_add(m, list, inst.x, pos, line)
		nfa_add(m, list, inst.y, pos, line)
	case .Assert:
		if nfa_assert_pass(m, inst.assert, pos, line) {
			nfa_add(m, list, pc + 1, pos, line)
		}
	case .Char, .Match:
		append(list, pc)
	}
}

nfa_bump_gen :: proc(m: ^Matcher) {
	m.gen += 1
	if m.gen >= 1000000000 {
		for &v in m.visited {
			v = 0
		}
		m.gen = 1
	}
}

nfa_line :: proc(m: ^Matcher, line: []u8) -> bool {
	if len(m.visited) != len(m.prog) {
		return false
	}
	clear(&m.clist)
	clear(&m.nlist)
	nfa_bump_gen(m)
	nfa_add(m, &m.clist, 0, 0, line)
	for pos := 0; pos <= len(line); pos += 1 {
		for pc in m.clist {
			if m.prog[pc].op == .Match {
				return true
			}
		}
		if pos >= len(line) {
			break
		}
		c := line[pos]
		nfa_bump_gen(m)
		clear(&m.nlist)
		for pc in m.clist {
			inst := m.prog[pc]
			if inst.op != .Char {
				continue
			}
			n := inst.node
			hit := false
			if n.kind == .Byte {
				hit = c == inst.ch || (m.fold && lower(c) == lower(inst.ch))
			} else {
				hit = n.set[c]
			}
			if hit {
				nfa_add(m, &m.nlist, pc + 1, pos + 1, line)
			}
		}
		m.clist, m.nlist = m.nlist, m.clist
		// Restart injection shares the generation of the clist closure
		// built by the step above, so visited marks stay consistent.
		nfa_add(m, &m.clist, 0, pos + 1, line)
	}
	return false
}

bt_line :: proc(m: ^Matcher, line: []u8) -> bool {
	m.line = line
	if m.has_nfa {
		return nfa_line(m, line)
	}
	m.steps = 1_000_000 + len(line) * 16
	m.depth = 0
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

load16 :: #force_inline proc(p: [^]u8, i: int) -> V16 {
	return intrinsics.unaligned_load((^V16)(&p[i]))
}

mem_eq_raw :: #force_inline proc(a, b: [^]u8, n: int) -> bool #no_bounds_check {
	for k := 0; k < n; k += 1 {
		if a[k] != b[k] {
			return false
		}
	}
	return true
}

extract_u64_pair :: #force_inline proc(v: V16) -> (u64, u64) {
	v2 := transmute(#simd[2]u64)v
	return simd.extract(v2, 0), simd.extract(v2, 1)
}

// Lanes are compared as (v | mask) == want; mask folds ASCII letters.
find_anchor :: proc(m: ^Matcher, c: u8) -> (mask, want: V16) {
	bit: u8 = 0x20 if m.fold && (c | 0x20) >= 'a' && (c | 0x20) <= 'z' else 0
	return V16(bit), V16(c | bit)
}

// Rarity rank: lower is rarer (better anchor).
anchor_rank :: proc(c: u8, fold: bool) -> int {
	b := lower(c) if fold else c
	switch b {
	case ' ': return 250
	case '\n', '\t', '\r': return 245
	case 'e': return 240
	case 't': return 235
	case 'a': return 230
	case 'o': return 225
	case 'i': return 220
	case 'n': return 215
	case 's': return 210
	case 'r': return 205
	case 'h': return 200
	case 'l': return 195
	case 'd': return 185
	case 'c': return 180
	case 'u': return 175
	case 'm': return 170
	case 'f': return 165
	case 'p': return 160
	case 'g': return 155
	case 'w': return 150
	case 'y': return 145
	case 'b': return 140
	case 'v': return 135
	case 'k': return 130
	case 'x': return 125
	case 'j': return 115
	case 'q': return 110
	case 'z': return 105
	case '0' ..= '9': return 100
	case '(', ')', '{', '}', '[', ']', ';', ',', '.', '=', ':', '<', '>', '"', '\'', '_', '-', '+', '*', '/', '\\', '|', '&', '!', '?', '#', '$', '%', '^', '~', '`', '@': return 20
	case: return 80
	}
}

pick_anchors :: #force_inline proc(lit: []u8, fold: bool) -> (o0, o1: int) {
	n := len(lit)
	if n <= 2 {
		return 0, max(n - 1, 0)
	}
	best0, r0 := 0, anchor_rank(lit[0], fold)
	for k in 1 ..< n {
		r := anchor_rank(lit[k], fold)
		if r < r0 {
			best0, r0 = k, r
		}
	}
	b0 := lit[best0]
	best1, r1 := -1, max(int)
	for k in 0 ..< n {
		if k == best0 {
			continue
		}
		r := anchor_rank(lit[k], fold)
		same := (lower(lit[k]) == lower(b0)) if fold else (lit[k] == b0)
		if same {
			r += 1
		}
		sep := k - best0
		if sep < 0 {
			sep = -sep
		}
		best_sep := best1 - best0
		if best_sep < 0 {
			best_sep = -best_sep
		}
		if r < r1 || (r == r1 && sep > best_sep) {
			best1, r1 = k, r
		}
	}
	if best0 < best1 {
		return best0, best1
	}
	return best1, best0
}

find_byte :: proc(data: []u8, from: int, c: u8) -> int #no_bounds_check {
	p := raw_data(data)
	i := from
	want := V16(c)
	for ; i + 16 <= len(data); i += 16 {
		eq := simd.lanes_eq(load16(p, i), want)
		lo, hi := extract_u64_pair(eq)
		if lo != 0 {
			return i + int(intrinsics.count_trailing_zeros(lo) >> 3)
		}
		if hi != 0 {
			return i + 8 + int(intrinsics.count_trailing_zeros(hi) >> 3)
		}
	}
	for ; i < len(data); i += 1 {
		if p[i] == c {
			return i
		}
	}
	return len(data)
}

find_literal :: proc(m: ^Matcher, data: []u8, from: int, lit: []u8) -> int #no_bounds_check {
	size := len(lit)
	if size == 0 {
		return from
	}
	if !m.fold {
		return find_exact(data, from, lit)
	}
	o0, o1 := pick_anchors(lit, true)
	m0, w0 := find_anchor(m, lit[o0])
	m1, w1 := find_anchor(m, lit[o1])
	p := raw_data(data)
	i := from
	// o0, o1 < size, so i+size+15 <= len(data) keeps every lane load and
	// every candidate validation (pos+size) in bounds; the scalar tail
	// below covers all remaining positions.
	for i + size + 15 <= len(data) {
		// Skip 64-byte blocks without any candidate.
		for i + size + 63 <= len(data) {
			h0 := simd.lanes_eq(load16(p, i + o0) | m0, w0) & simd.lanes_eq(load16(p, i + o1) | m1, w1)
			h1 := simd.lanes_eq(load16(p, i + 16 + o0) | m0, w0) & simd.lanes_eq(load16(p, i + 16 + o1) | m1, w1)
			h2 := simd.lanes_eq(load16(p, i + 32 + o0) | m0, w0) & simd.lanes_eq(load16(p, i + 32 + o1) | m1, w1)
			h3 := simd.lanes_eq(load16(p, i + 48 + o0) | m0, w0) & simd.lanes_eq(load16(p, i + 48 + o1) | m1, w1)
			if simd.reduce_or((h0 | h1) | (h2 | h3)) != 0 {
				break
			}
			i += 64
		}
		if i + size + 15 > len(data) {
			break
		}
		eq := simd.lanes_eq(load16(p, i + o0) | m0, w0) & simd.lanes_eq(load16(p, i + o1) | m1, w1)
		if simd.reduce_or(eq) == 0 {
			i += 16
			continue
		}
		lo, hi := extract_u64_pair(eq)
		for half in 0 ..< 2 {
			b := lo if half == 0 else hi
			for b != 0 {
				shift := intrinsics.count_trailing_zeros(b)
				pos := i + half * 8 + int(shift >> 3)
				if pos + size <= len(data) && bytes_equal(m, data[pos:pos + size], lit) {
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

// Case-sensitive literal search on two rarest anchor bytes.
find_exact :: proc(data: []u8, from: int, lit: []u8) -> int #no_bounds_check {
	size := len(lit)
	p := raw_data(data)
	lit_p := raw_data(lit)
	o0, o1 := pick_anchors(lit, false)
	v0, v1 := V16(lit_p[o0]), V16(lit_p[o1])
	lit4: u32
	if size == 5 {
		lit4 = intrinsics.unaligned_load((^u32)(lit_p))
	}
	i := from
	// See find_literal: this bound keeps loads and validations in bounds.
	for i + size + 15 <= len(data) {
		for i + size + 63 <= len(data) {
			h0 := simd.lanes_eq(load16(p, i + o0), v0) & simd.lanes_eq(load16(p, i + o1), v1)
			h1 := simd.lanes_eq(load16(p, i + 16 + o0), v0) & simd.lanes_eq(load16(p, i + 16 + o1), v1)
			h2 := simd.lanes_eq(load16(p, i + 32 + o0), v0) & simd.lanes_eq(load16(p, i + 32 + o1), v1)
			h3 := simd.lanes_eq(load16(p, i + 48 + o0), v0) & simd.lanes_eq(load16(p, i + 48 + o1), v1)
			if simd.reduce_or((h0 | h1) | (h2 | h3)) != 0 {
				break
			}
			i += 64
		}
		if i + size + 15 > len(data) {
			break
		}
		eq := simd.lanes_eq(load16(p, i + o0), v0) & simd.lanes_eq(load16(p, i + o1), v1)
		if simd.reduce_or(eq) == 0 {
			i += 16
			continue
		}
		lo, hi := extract_u64_pair(eq)
		for half in 0 ..< 2 {
			b := lo if half == 0 else hi
			for b != 0 {
				shift := intrinsics.count_trailing_zeros(b)
				pos := i + half * 8 + int(shift >> 3)
				if pos + size > len(data) {
					b &~= u64(0xff) << shift
					continue
				}
				if size == 5 {
					if intrinsics.unaligned_load((^u32)(&p[pos])) == lit4 && p[pos + 4] == lit_p[4] {
						return pos
					}
				} else if mem_eq_raw(p[pos:], lit_p, size) {
					return pos
				}
				b &~= u64(0xff) << shift
			}
		}
		i += 16
	}
	for ; i + size <= len(data); i += 1 {
		if mem_eq_raw(p[i:], lit_p, size) {
			return i
		}
	}
	return len(data)
}

// find_byte for sparse hits: one reduction per 64 bytes.
find_sparse :: proc(data: []u8, from: int, c: u8) -> int #no_bounds_check {
	p := raw_data(data)
	want := V16(c)
	i := from
	for ; i + 64 <= len(data); i += 64 {
		h0 := simd.lanes_eq(load16(p, i), want)
		h1 := simd.lanes_eq(load16(p, i + 16), want)
		h2 := simd.lanes_eq(load16(p, i + 32), want)
		h3 := simd.lanes_eq(load16(p, i + 48), want)
		if simd.reduce_or((h0 | h1) | (h2 | h3)) != 0 {
			break
		}
	}
	return find_byte(data, i, c)
}

find_any_at :: proc(m: ^Matcher, data: []u8, pos: int) -> bool {
	for lit in m.lits {
		if pos + len(lit) <= len(data) && bytes_equal(m, data[pos:pos + len(lit)], lit) {
			return true
		}
	}
	return false
}

check_multi_16 :: #force_no_inline proc(m: ^Matcher, data: []u8, base: int, eq: V16) -> int #no_bounds_check {
	lo, hi := extract_u64_pair(eq)
	for half in 0 ..< 2 {
		b := lo if half == 0 else hi
		for b != 0 {
			shift := intrinsics.count_trailing_zeros(b)
			pos := base + half * 8 + int(shift >> 3)
			if find_any_at(m, data, pos) {
				return pos
			}
			b &~= u64(0xff) << shift
		}
	}
	return -1
}

find_multi :: proc(m: ^Matcher, data: []u8, from: int) -> int #no_bounds_check {
	p := raw_data(data)
	n := len(m.lits)
	i := from
	if !m.fold && n >= 1 && n <= 4 {
		v0 := V16(m.lits[0][0])
		v1, v2, v3: V16
		if n > 1 {
			v1 = V16(m.lits[1][0])
		}
		if n > 2 {
			v2 = V16(m.lits[2][0])
		}
		if n > 3 {
			v3 = V16(m.lits[3][0])
		}
		for i + 16 <= len(data) {
			// Pure leaf 64-byte skip: zero calls inside the inner loop.
			for i + 64 <= len(data) {
				x0 := load16(p, i)
				x1 := load16(p, i + 16)
				x2 := load16(p, i + 32)
				x3 := load16(p, i + 48)
				eq0 := simd.lanes_eq(x0, v0)
				eq1 := simd.lanes_eq(x1, v0)
				eq2 := simd.lanes_eq(x2, v0)
				eq3 := simd.lanes_eq(x3, v0)
				if n > 1 {
					eq0 = eq0 | simd.lanes_eq(x0, v1)
					eq1 = eq1 | simd.lanes_eq(x1, v1)
					eq2 = eq2 | simd.lanes_eq(x2, v1)
					eq3 = eq3 | simd.lanes_eq(x3, v1)
				}
				if n > 2 {
					eq0 = eq0 | simd.lanes_eq(x0, v2)
					eq1 = eq1 | simd.lanes_eq(x1, v2)
					eq2 = eq2 | simd.lanes_eq(x2, v2)
					eq3 = eq3 | simd.lanes_eq(x3, v2)
				}
				if n > 3 {
					eq0 = eq0 | simd.lanes_eq(x0, v3)
					eq1 = eq1 | simd.lanes_eq(x1, v3)
					eq2 = eq2 | simd.lanes_eq(x2, v3)
					eq3 = eq3 | simd.lanes_eq(x3, v3)
				}
				if simd.reduce_or((eq0 | eq1) | (eq2 | eq3)) != 0 {
					break
				}
				i += 64
			}
			if i + 16 > len(data) {
				break
			}
			x := load16(p, i)
			eq := simd.lanes_eq(x, v0)
			if n > 1 {
				eq = eq | simd.lanes_eq(x, v1)
			}
			if n > 2 {
				eq = eq | simd.lanes_eq(x, v2)
			}
			if n > 3 {
				eq = eq | simd.lanes_eq(x, v3)
			}
			r := check_multi_16(m, data, i, eq)
			if r >= 0 {
				return r
			}
			i += 16
		}
		for ; i < len(data); i += 1 {
			if find_any_at(m, data, i) {
				return i
			}
		}
		return len(data)
	}
	masks, wants: [8]V16
	for lit, k in m.lits {
		masks[k], wants[k] = find_anchor(m, lit[0])
	}
	for ; i + 64 <= len(data); i += 64 {
		x0 := load16(p, i)
		x1 := load16(p, i + 16)
		x2 := load16(p, i + 32)
		x3 := load16(p, i + 48)
		eq0, eq1, eq2, eq3: V16
		for k in 0 ..< n {
			mk, wk := masks[k], wants[k]
			eq0 = eq0 | simd.lanes_eq(x0 | mk, wk)
			eq1 = eq1 | simd.lanes_eq(x1 | mk, wk)
			eq2 = eq2 | simd.lanes_eq(x2 | mk, wk)
			eq3 = eq3 | simd.lanes_eq(x3 | mk, wk)
		}
		if simd.reduce_or((eq0 | eq1) | (eq2 | eq3)) == 0 {
			continue
		}
		r := check_multi_16(m, data, i, eq0)
		if r >= 0 {
			return r
		}
		r = check_multi_16(m, data, i + 16, eq1)
		if r >= 0 {
			return r
		}
		r = check_multi_16(m, data, i + 32, eq2)
		if r >= 0 {
			return r
		}
		r = check_multi_16(m, data, i + 48, eq3)
		if r >= 0 {
			return r
		}
	}
	for ; i + 16 <= len(data); i += 16 {
		x := load16(p, i)
		eq: V16
		for k in 0 ..< n {
			eq = eq | simd.lanes_eq(x | masks[k], wants[k])
		}
		r := check_multi_16(m, data, i, eq)
		if r >= 0 {
			return r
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

count_newlines :: proc(data: []u8) -> int {
	n := 0
	for c in data {
		if c == '\n' {
			n += 1
		}
	}
	return n
}

// Tests whether a single line matches (before inversion).
line_matches :: proc(m: ^Matcher, line: []u8) -> bool {
	switch m.mode {
	case .Literals:
		if len(m.lits) == 1 {
			lit := m.lits[0]
			if m.word {
				from := 0
				for from <= len(line) {
					pos := find_literal(m, line, from, lit)
					if pos >= len(line) {
						return false
					}
					end := pos + len(lit)
					if (pos == 0 || !is_word(line[pos - 1])) && (end >= len(line) || !is_word(line[end])) {
						return true
					}
					from = pos + 1
				}
				return false
			}
			return find_literal(m, line, 0, lit) < len(line)
		}
		return find_multi(m, line, 0) < len(line)
	case .Backref:
		return find_backref(m, line, 0) < len(line)
	case .Regex:
		if len(m.lits) == 1 && find_literal(m, line, 0, m.lits[0]) >= len(line) {
			return false
		}
		return bt_line(m, line)
	}
	return false
}

emit_match_line :: proc(m: ^Matcher, prefix: string, out: ^[dynamic]u8, line: []u8, lineno: int) {
	append(out, prefix)
	if m.line_number {
		digits: [20]u8
		n, v := 0, lineno
		if v == 0 {
			append(out, '0')
		} else {
			for v > 0 {
				digits[n] = u8('0' + v % 10)
				n += 1
				v /= 10
			}
			for n > 0 {
				n -= 1
				append(out, digits[n])
			}
		}
		append(out, ':')
	}
	append(out, ..line)
	append(out, '\n')
}

// data holds complete lines; returns the number of matching lines.
matcher_search_buffer :: proc(m: ^Matcher, data: []u8, prefix: string, out: ^[dynamic]u8, count_only, files_only: bool) -> int {
	total := 0
	ln := m.line_no_start
	if ln <= 0 {
		ln = 1
	}
	// Invert and fixed-string word search need per-line evaluation.
	if m.invert || (m.word && m.mode == .Literals && len(m.lits) == 1) {
		from := 0
		for from < len(data) {
			end := find_byte(data, from, '\n')
			line := data[from:end]
			matched := line_matches(m, line)
			if m.invert {
				matched = !matched
			}
			if matched {
				total += 1
				if files_only {
					m.line_no_start = ln + 1
					return 1
				}
				if !count_only {
					emit_match_line(m, prefix, out, line, ln)
				}
			}
			ln += 1
			from = end + 1
		}
		m.line_no_start = ln
		return total
	}
	from := 0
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
			ln += count_newlines(data[from:])
			break
		}
		start := pos
		for start > from && data[start - 1] != '\n' {
			start -= 1
		}
		ln += count_newlines(data[from:start])
		end := find_byte(data, pos, '\n')
		from = end + 1
		line_no := ln
		ln += 1
		if m.mode == .Regex && !bt_line(m, data[start:end]) {
			continue
		}
		total += 1
		if files_only {
			m.line_no_start = ln
			return 1
		}
		if !count_only {
			emit_match_line(m, prefix, out, data[start:end], line_no)
		}
	}
	m.line_no_start = ln
	return total
}

matcher_search_lines :: proc(m: ^Matcher, data: []u8, prefix: string, out: ^[dynamic]u8, count_only, files_only: bool) -> int {
	return matcher_search_buffer(m, data, prefix, out, count_only, files_only)
}
