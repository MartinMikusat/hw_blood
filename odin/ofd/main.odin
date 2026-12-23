package main

// ofd - fast macOS file finder (fd/bfd-compatible subset).
// Walker: fdopendir/readdir d_type entries, hierarchical
// .gitignore/.ignore/.fdignore/.git/info/exclude engine, parallel queue.

import "base:intrinsics"
import "core:c"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:thread"

foreign import libc "system:c"

@(default_calling_convention="c")
foreign libc {
	@(link_name = "close")
	sys_close        :: proc(fd: c.int) -> c.int ---
	@(link_name = "read")
	sys_read         :: proc(fd: c.int, buf: rawptr, count: c.size_t) -> c.long ---
	@(link_name = "write")
	sys_write        :: proc(fd: c.int, buf: rawptr, count: c.size_t) -> c.long ---
	@(link_name = "sysconf")
	sys_sysconf      :: proc(name: c.int) -> c.long ---
	@(link_name = "getcwd")
	sys_getcwd       :: proc(buf: cstring, size: c.size_t) -> cstring ---
	getrlimit        :: proc(resource: c.int, rlim: ^Rlimit) -> c.int ---
	setrlimit        :: proc(resource: c.int, rlim: ^Rlimit) -> c.int ---
	@(link_name = "pthread_set_qos_class_self_np")
	set_qos_self     :: proc(qos_class: c.int, priority: c.int) -> c.int ---
	@(link_name = "__getdirentries64")
	getdirentries64  :: proc(fd: c.int, buf: rawptr, nbytes: c.size_t, basep: ^i64) -> c.ssize_t ---
}

sys_open :: #force_inline proc(path: cstring, flags: c.int, mode: c.int = 0) -> c.int {
	_ = mode
	return c.int(posix.open(path, transmute(posix.O_Flags)flags))
}

sys_openat :: #force_inline proc(dirfd: c.int, path: cstring, flags: c.int, mode: c.int = 0) -> c.int {
	_ = mode
	return c.int(posix.openat(posix.FD(dirfd), path, transmute(posix.O_Flags)flags))
}

Rlimit :: struct {
	cur: c.size_t,
	max: c.size_t,
}

VREG :: 1
VDIR :: 2
VLNK :: 5
O_RDONLY :: 0
O_DIRECTORY :: 0x100000
O_CLOEXEC :: 0x1000000
_SC_NPROCESSORS_ONLN :: 58
RLIMIT_NOFILE :: 8
MAX_OPEN_FDS :: 128

lower_ascii :: proc(b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' { return b + 32 }
	return b
}
is_upper_ascii :: proc(b: u8) -> bool { return b >= 'A' && b <= 'Z' }
is_digit_ascii :: proc(b: u8) -> bool { return b >= '0' && b <= '9' }
is_word_ascii :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || is_digit_ascii(b) || b == '_'
}
bytes_of :: proc(s: string) -> []u8 { return transmute([]u8)s }
eq_bytes :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) { return false }
	for i in 0 ..< len(a) { if a[i] != b[i] { return false } }
	return true
}
eq_ci :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) { return false }
	for i in 0 ..< len(a) { if lower_ascii(a[i]) != lower_ascii(b[i]) { return false } }
	return true
}
has_suffix_b :: proc(s, suf: []u8) -> bool {
	if len(suf) > len(s) { return false }
	off := len(s) - len(suf)
	for i in 0 ..< len(suf) { if s[off + i] != suf[i] { return false } }
	return true
}
has_prefix_b :: proc(s, pre: []u8) -> bool {
	if len(pre) > len(s) { return false }
	for i in 0 ..< len(pre) { if s[i] != pre[i] { return false } }
	return true
}
contains_b :: proc(s: []u8, ch: u8) -> bool {
	for i in 0 ..< len(s) { if s[i] == ch { return true } }
	return false
}
atoi_b :: proc(s: []u8) -> int {
	n := 0
	for i in 0 ..< len(s) {
		if !is_digit_ascii(s[i]) { break }
		n = n * 10 + int(s[i] - '0')
	}
	return n
}
clone_bytes :: proc(src: []u8) -> []u8 {
	if len(src) == 0 { return nil }
	out := make([]u8, len(src))
	copy(out, src)
	return out
}
lower_clone :: proc(src: []u8) -> []u8 {
	out := clone_bytes(src)
	for i in 0 ..< len(out) { out[i] = lower_ascii(out[i]) }
	return out
}

// ---------- glob matcher (* ? ** [...] \) ----------
glob_class_match :: proc(pat: []u8, start: int, ch: u8, ci: bool) -> (matched: bool, next_i: int, closed: bool) {
	// pat[start] == '['; returns index just past ']'. Unterminated -> closed=false.
	i := start + 1
	neg := false
	if i < len(pat) && (pat[i] == '^' || pat[i] == '!') { neg = true; i += 1 }
	c := ch
	if ci { c = lower_ascii(ch) }
	hit := false
	first := true
	for i < len(pat) {
		if pat[i] == ']' && !first { i += 1; closed = true; break }
		first = false
		lo: u8
		if pat[i] == '\\' && i + 1 < len(pat) {
			lo = pat[i + 1]; i += 2
		} else {
			lo = pat[i]; i += 1
		}
		if ci { lo = lower_ascii(lo) }
		if i < len(pat) && pat[i] == '-' && i + 1 < len(pat) && pat[i + 1] != ']' {
			i += 1
			hi: u8
			if pat[i] == '\\' && i + 1 < len(pat) { hi = pat[i + 1]; i += 2 } else { hi = pat[i]; i += 1 }
			if ci { hi = lower_ascii(hi) }
			if lo <= c && c <= hi { hit = true }
		} else if c == lo {
			hit = true
		}
	}
	if neg { return !hit, i, closed }
	return hit, i, closed
}

glob_match_rec :: proc(pat: []u8, pi_in: int, s: []u8, si_in: int, ci: bool) -> bool {
	pi := pi_in
	si := si_in
	for pi < len(pat) {
		pc := pat[pi]
		if pc == '*' {
			double := pi + 1 < len(pat) && pat[pi + 1] == '*'
			np := pi + 1
			if double {
				np = pi + 2
				for np < len(pat) && pat[np] == '*' { np += 1 }
				if np >= len(pat) { return true }
				if pat[np] == '/' {
					// "**/" may match zero intermediate directories.
					if glob_match_rec(pat, np + 1, s, si, ci) { return true }
				}
				for k := si; k <= len(s); k += 1 {
					if glob_match_rec(pat, np, s, k, ci) { return true }
				}
				return false
			}
			for k := si; ; k += 1 {
				if glob_match_rec(pat, np, s, k, ci) { return true }
				if k >= len(s) || s[k] == '/' { return false }
			}
		} else if pc == '?' {
			if si >= len(s) || s[si] == '/' { return false }
			pi += 1; si += 1
		} else if pc == '[' {
			if si >= len(s) || s[si] == '/' { return false }
			m, ni, closed := glob_class_match(pat, pi, s[si], ci)
			if !closed {
				a, b := pc, s[si]
				if ci { a = lower_ascii(a); b = lower_ascii(b) }
				if a != b { return false }
				pi += 1; si += 1
			} else {
				if !m { return false }
				pi = ni; si += 1
			}
		} else if pc == '\\' && pi + 1 < len(pat) {
			if si >= len(s) { return false }
			a, b := pat[pi + 1], s[si]
			if ci { a = lower_ascii(a); b = lower_ascii(b) }
			if a != b { return false }
			pi += 2; si += 1
		} else {
			if si >= len(s) { return false }
			a, b := pc, s[si]
			if ci { a = lower_ascii(a); b = lower_ascii(b) }
			if a != b { return false }
			pi += 1; si += 1
		}
	}
	return si == len(s)
}
glob_match :: proc(pat, s: []u8, ci: bool) -> bool { return glob_match_rec(pat, 0, s, 0, ci) }
glob_valid :: proc(pat: []u8) -> bool {
	i := 0
	for i < len(pat) {
		switch pat[i] {
		case '\\':
			i += 2
		case '[':
			_, ni, closed := glob_class_match(pat, i, 0, false)
			if !closed { return false }
			i = ni
		case:
			i += 1
		}
	}
	return true
}

// ---------- ignore rules ----------
Rule_Kind :: enum { All, Literal, Suffix, Prefix, Glob }
Ignore_Rule :: struct {
	negated:  bool,
	dir_only: bool,
	anchored: bool,
	kind:     Rule_Kind,
	pat:      []u8, // cleaned pattern (owned)
	aux:      []u8, // suffix/prefix slice of pat
}
Ignore_Node :: struct {
	level:  int, // dir depth rel. to search root (negative = above root)
	dir_rel: string, // valid when level >= 0
	prefix: string, // root rel. to this dir, valid when level < 0
	rules:  []Ignore_Rule,
	parent: ^Ignore_Node,
}

has_meta_b :: proc(s: []u8) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '*', '?', '[': return true
		}
	}
	return false
}
classify_rule :: proc(r: ^Ignore_Rule) {
	p := r.pat
	if len(p) == 1 && p[0] == '*' { r.kind = .All; return }
	if contains_b(p, '\\') { r.kind = .Glob; return }
	if !has_meta_b(p) { r.kind = .Literal; return }
	if len(p) >= 2 && p[0] == '*' && !has_meta_b(p[1:]) {
		r.kind = .Suffix; r.aux = p[1:]; return
	}
	if len(p) >= 2 && p[len(p) - 1] == '*' && !has_meta_b(p[:len(p) - 1]) {
		r.kind = .Prefix; r.aux = p[:len(p) - 1]; return
	}
	r.kind = .Glob
}

// Parse one raw ignore line into a rule. Returns false for blank/comment lines.
make_rule :: proc(raw_in: []u8) -> (rule: Ignore_Rule, ok: bool) {
	raw := raw_in
	if len(raw) > 0 && raw[len(raw) - 1] == '\r' { raw = raw[:len(raw) - 1] }
	// strip unescaped trailing spaces
	for len(raw) > 0 && raw[len(raw) - 1] == ' ' {
		if len(raw) >= 2 && raw[len(raw) - 2] == '\\' { break }
		raw = raw[:len(raw) - 1]
	}
	if len(raw) == 0 { return rule, false }
	if raw[0] == '#' { return rule, false }
	negated := raw[0] == '!'
	if negated { raw = raw[1:] }
	// cleaned copy: unescape "\ " and leading "\#"/"\!"
	buf: [dynamic]u8
	defer delete(buf)
	reserve(&buf, len(raw) + 1)
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '\\' && i + 1 < len(raw) && (raw[i + 1] == ' ' || (i == 0 && (raw[i + 1] == '#' || raw[i + 1] == '!'))) {
			append(&buf, raw[i + 1]); i += 1
		} else {
			append(&buf, raw[i])
		}
	}
	s := buf[:]
	if len(s) == 0 { return rule, false }
	rule.pat = clone_bytes(s)
	rule.negated = negated
	// strip leading "./" (anchored)
	for len(rule.pat) >= 2 && rule.pat[0] == '.' && rule.pat[1] == '/' {
		rule.anchored = true; rule.pat = rule.pat[2:]
	}
	if len(rule.pat) > 0 && rule.pat[len(rule.pat) - 1] == '/' {
		rule.dir_only = true; rule.pat = rule.pat[:len(rule.pat) - 1]
	}
	if contains_b(rule.pat, '/') { rule.anchored = true }
	for len(rule.pat) > 0 && rule.pat[0] == '/' { rule.anchored = true; rule.pat = rule.pat[1:] }
	if len(rule.pat) == 0 { return rule, false }
	r2 := rule
	classify_rule(&r2)
	rule = r2
	return rule, true
}

parse_ignore_content :: proc(content: []u8) -> []Ignore_Rule {
	rules: [dynamic]Ignore_Rule
	reserve(&rules, 16)
	start := 0
	for i := 0; i <= len(content); i += 1 {
		if i == len(content) || content[i] == '\n' {
			if r, ok := make_rule(content[start:i]); ok { append(&rules, r) }
			start = i + 1
		}
	}
	if len(rules) == 0 { return nil }
	return rules[:]
}

rule_matches :: proc(r: ^Ignore_Rule, rel: []u8, rel_valid: bool, name: []u8, is_dir: bool) -> bool {
	if r.dir_only && !is_dir { return false }
	subj := name
	if r.anchored {
		if !rel_valid { return false }
		subj = rel
	}
	switch r.kind {
	case .All:
		if r.anchored && contains_b(subj, '/') { return glob_match(r.pat, subj, false) }
		return true
	case .Literal:
		return eq_bytes(subj, r.pat)
	case .Suffix:
		if r.anchored { return glob_match(r.pat, subj, false) }
		return has_suffix_b(name, r.aux)
	case .Prefix:
		if r.anchored { return glob_match(r.pat, subj, false) }
		return has_prefix_b(name, r.aux)
	case .Glob:
		return glob_match(r.pat, subj, false)
	}
	return false
}

// Evaluate chain deepest-first; first (highest priority) match decides.
eval_ignore :: proc(chain: ^Ignore_Node, child_rel, name: []u8, is_dir: bool, w: ^Worker) -> bool {
	node := chain
	for node != nil {
		if len(node.rules) > 0 {
			rel: []u8
			rel_valid := true
			if node.level == 0 {
				rel = child_rel
			} else if node.level > 0 {
				dl := len(node.dir_rel)
				if len(child_rel) > dl + 1 { rel = child_rel[dl + 1:] } else if len(child_rel) == dl + 1 { rel = name } else { rel_valid = false }
			} else {
				if len(node.prefix) == 0 {
					rel = child_rel
				} else {
					clear(&w.tmp_scratch)
					append(&w.tmp_scratch, ..bytes_of(node.prefix))
					append(&w.tmp_scratch, '/')
					append(&w.tmp_scratch, ..child_rel)
					rel = w.tmp_scratch[:]
				}
			}
			for ri := len(node.rules) - 1; ri >= 0; ri -= 1 {
				r := &node.rules[ri]
				if rule_matches(r, rel, rel_valid, name, is_dir) { return !r.negated }
			}
		}
		node = node.parent
	}
	return false
}

// ---------- regex-lite -> Thompson NFA ----------
// Supports: literals, '.', classes [...], escapes (\d\D\w\W\s\S\b),
// groups/alternation, quantifiers * + ? {n} {n,} {n,m}, anchors ^ $.
Rx_Kind :: enum { Ch, Any, Cls, Split, Jmp, Match, Bol, Eol, Wb }
Rx_State :: struct {
	kind: Rx_Kind,
	ch:   u8,
	cls:  int,
	out:  int,
	out2: int,
}
Rx_Class :: struct {
	neg:    bool,
	ranges: [][2]u8,
	bits:   u32, // 1 digit 2 word 4 space 8 ndigit 16 nword 32 nspace
}
Rx_Frag :: struct {
	start: int,
	outs:  [dynamic]int, // encoded state*2+slot
}
Rx_Compiler :: struct {
	states:  [dynamic]Rx_State,
	classes: [dynamic]Rx_Class,
	pat:     []u8,
	pos:     int,
	ci:      bool,
	err:     bool,
}

rx_new_state :: proc(c: ^Rx_Compiler, kind: Rx_Kind) -> int {
	append(&c.states, Rx_State{kind = kind, cls = -1, out = -1, out2 = -1})
	return len(c.states) - 1
}
rx_patch :: proc(c: ^Rx_Compiler, outs: []int, target: int) {
	for i in 0 ..< len(outs) {
		st := outs[i] / 2
		if outs[i] % 2 == 0 { c.states[st].out = target } else { c.states[st].out2 = target }
	}
}
rx_frag1 :: proc(c: ^Rx_Compiler, start: int) -> Rx_Frag {
	f: Rx_Frag
	f.start = start
	append(&f.outs, start * 2)
	return f
}
rx_class_bit :: proc(ch: u8) -> u32 {
	switch ch {
	case 'd': return 1
	case 'w': return 2
	case 's': return 4
	case 'D': return 8
	case 'W': return 16
	case 'S': return 32
	}
	return 0
}
rx_parse_class :: proc(c: ^Rx_Compiler) -> int {
	// c.pos at '['
	c.pos += 1
	cls: Rx_Class
	if c.pos < len(c.pat) && c.pat[c.pos] == '^' { cls.neg = true; c.pos += 1 }
	ranges: [dynamic][2]u8
	first := true
	closed := false
	for c.pos < len(c.pat) {
		if c.pat[c.pos] == ']' && !first { c.pos += 1; closed = true; break }
		first = false
		if c.pat[c.pos] == '\\' && c.pos + 1 < len(c.pat) {
			nx := c.pat[c.pos + 1]
			if b := rx_class_bit(nx); b != 0 { cls.bits |= b; c.pos += 2; continue }
			c.pos += 1
		}
		lo := c.pat[c.pos]; c.pos += 1
		if c.pos + 1 < len(c.pat) && c.pat[c.pos] == '-' && c.pat[c.pos + 1] != ']' {
			c.pos += 1
			hi := c.pat[c.pos]
			if hi == '\\' && c.pos + 1 < len(c.pat) { c.pos += 1; hi = c.pat[c.pos] }
			c.pos += 1
			if c.ci { lo = lower_ascii(lo); hi = lower_ascii(hi) }
			append(&ranges, [2]u8{lo, hi})
		} else {
			if c.ci { lo = lower_ascii(lo) }
			append(&ranges, [2]u8{lo, lo})
		}
	}
	if !closed { c.err = true }
	cls.ranges = ranges[:]
	append(&c.classes, cls)
	return len(c.classes) - 1
}
rx_parse_atom :: proc(c: ^Rx_Compiler) -> Rx_Frag {
	if c.pos >= len(c.pat) {
		s := rx_new_state(c, .Jmp)
		return rx_frag1(c, s)
	}
	ch := c.pat[c.pos]
	if ch == '(' {
		c.pos += 1
		if c.pos + 1 < len(c.pat) && c.pat[c.pos] == '?' && c.pat[c.pos + 1] == ':' { c.pos += 2 }
		f := rx_parse_alt(c)
		if c.pos < len(c.pat) && c.pat[c.pos] == ')' {
			c.pos += 1
		} else {
			c.err = true
		}
		return f
	}
	if ch == '[' {
		ci := rx_parse_class(c)
		s := rx_new_state(c, .Cls)
		c.states[s].cls = ci
		return rx_frag1(c, s)
	}
	if ch == '.' { c.pos += 1; return rx_frag1(c, rx_new_state(c, .Any)) }
	if ch == '^' { c.pos += 1; return rx_frag1(c, rx_new_state(c, .Bol)) }
	if ch == '$' { c.pos += 1; return rx_frag1(c, rx_new_state(c, .Eol)) }
	if ch == '\\' && c.pos + 1 < len(c.pat) {
		nx := c.pat[c.pos + 1]
		c.pos += 2
		if b := rx_class_bit(nx); b != 0 {
			cls: Rx_Class
			cls.bits = b
			append(&c.classes, cls)
			s := rx_new_state(c, .Cls)
			c.states[s].cls = len(c.classes) - 1
			return rx_frag1(c, s)
		}
		if nx == 'b' { return rx_frag1(c, rx_new_state(c, .Wb)) }
		lit: u8
		switch nx {
		case 'n': lit = '\n'
		case 't': lit = '\t'
		case 'r': lit = '\r'
		case: lit = nx
		}
		if c.ci { lit = lower_ascii(lit) }
		s := rx_new_state(c, .Ch)
		c.states[s].ch = lit
		return rx_frag1(c, s)
	}
	c.pos += 1
	if c.ci { ch = lower_ascii(ch) }
	s := rx_new_state(c, .Ch)
	c.states[s].ch = ch
	return rx_frag1(c, s)
}

rx_concat :: proc(c: ^Rx_Compiler, a, b: Rx_Frag) -> Rx_Frag {
	if a.start < 0 { return b }
	rx_patch(c, a.outs[:], b.start)
	f: Rx_Frag
	f.start = a.start
	f.outs = b.outs
	return f
}
rx_star :: proc(c: ^Rx_Compiler, a: Rx_Frag) -> Rx_Frag {
	s := rx_new_state(c, .Split)
	c.states[s].out = a.start
	rx_patch(c, a.outs[:], s)
	f: Rx_Frag
	f.start = s
	append(&f.outs, s * 2 + 1)
	return f
}
rx_plus :: proc(c: ^Rx_Compiler, a: Rx_Frag) -> Rx_Frag {
	s := rx_new_state(c, .Split)
	c.states[s].out = a.start
	rx_patch(c, a.outs[:], s)
	f: Rx_Frag
	f.start = a.start
	append(&f.outs, s * 2 + 1)
	return f
}
rx_opt :: proc(c: ^Rx_Compiler, a: Rx_Frag) -> Rx_Frag {
	s := rx_new_state(c, .Split)
	c.states[s].out = a.start
	f: Rx_Frag
	f.start = s
	f.outs = a.outs
	append(&f.outs, s * 2 + 1)
	return f
}
rx_parse_seq :: proc(c: ^Rx_Compiler) -> Rx_Frag {
	result: Rx_Frag
	result.start = -1
	empty := rx_new_state(c, .Jmp)
	result = rx_frag1(c, empty)
	for c.pos < len(c.pat) && c.pat[c.pos] != '|' && c.pat[c.pos] != ')' {
		term := rx_parse_repeat(c)
		result = rx_concat(c, result, term)
	}
	return result
}
rx_parse_alt :: proc(c: ^Rx_Compiler) -> Rx_Frag {
	left := rx_parse_seq(c)
	for c.pos < len(c.pat) && c.pat[c.pos] == '|' {
		c.pos += 1
		right := rx_parse_seq(c)
		s := rx_new_state(c, .Split)
		c.states[s].out = left.start
		c.states[s].out2 = right.start
		f: Rx_Frag
		f.start = s
		for o in left.outs { append(&f.outs, o) }
		for o in right.outs { append(&f.outs, o) }
		left = f
	}
	return left
}
rx_try_brace :: proc(c: ^Rx_Compiler) -> (lo: int, hi: int, valid: bool) {
	// c.pos at '{'; parse {n} {n,} {n,m}; hi=-1 open-ended
	save := c.pos
	c.pos += 1
	if c.pos >= len(c.pat) || !is_digit_ascii(c.pat[c.pos]) { c.pos = save; return 0, 0, false }
	n := 0
	for c.pos < len(c.pat) && is_digit_ascii(c.pat[c.pos]) { n = n * 10 + int(c.pat[c.pos] - '0'); c.pos += 1 }
	if c.pos < len(c.pat) && c.pat[c.pos] == '}' { c.pos += 1; return n, n, true }
	if c.pos < len(c.pat) && c.pat[c.pos] == ',' {
		c.pos += 1
		if c.pos < len(c.pat) && c.pat[c.pos] == '}' { c.pos += 1; return n, -1, true }
		m := 0
		has := false
		for c.pos < len(c.pat) && is_digit_ascii(c.pat[c.pos]) { m = m * 10 + int(c.pat[c.pos] - '0'); c.pos += 1; has = true }
		if has && c.pos < len(c.pat) && c.pat[c.pos] == '}' { c.pos += 1; return n, m, true }
	}
	c.pos = save
	return 0, 0, false
}
rx_parse_repeat :: proc(c: ^Rx_Compiler) -> Rx_Frag {
	atom_start := c.pos
	atom := rx_parse_atom(c)
	if c.pos >= len(c.pat) { return atom }
	switch c.pat[c.pos] {
	case '*': c.pos += 1; return rx_star(c, atom)
	case '+': c.pos += 1; return rx_plus(c, atom)
	case '?': c.pos += 1; return rx_opt(c, atom)
	case '{':
		lo, hi, valid := rx_try_brace(c)
		if !valid { return atom }
		end_pos := c.pos
		if hi >= 0 && hi < lo {
			c.err = true
			c.pos = end_pos
			return atom
		}
		if lo > 100 { lo = 100 }
		if hi > 100 { hi = 100 }
		// rebuild: lo copies, then star (hi<0) or (hi-lo) optional copies
		result: Rx_Frag
		result.start = -1
		result = rx_frag1(c, rx_new_state(c, .Jmp))
		for i in 0 ..< lo {
			c.pos = atom_start
			result = rx_concat(c, result, rx_parse_atom(c))
		}
		if hi < 0 {
			c.pos = atom_start
			result = rx_concat(c, result, rx_star(c, rx_parse_atom(c)))
		} else {
			for i in lo ..< hi {
				c.pos = atom_start
				result = rx_concat(c, result, rx_opt(c, rx_parse_atom(c)))
			}
		}
		c.pos = end_pos
		return result
	}
	return atom
}
rx_compile :: proc(pat: []u8, ci: bool) -> (states: []Rx_State, classes: []Rx_Class, start: int, ok: bool) {
	c: Rx_Compiler
	c.pat = pat
	c.ci = ci
	reserve(&c.states, len(pat) * 2 + 4)
	f := rx_parse_alt(&c)
	if c.err || c.pos != len(c.pat) { return nil, nil, -1, false }
	m := rx_new_state(&c, .Match)
	rx_patch(&c, f.outs[:], m)
	return c.states[:], c.classes[:], f.start, true
}
rx_class_match :: proc(cls: ^Rx_Class, b_in: u8, ci: bool) -> bool {
	b := b_in
	if ci { b = lower_ascii(b) }
	hit := false
	for i in 0 ..< len(cls.ranges) {
		if cls.ranges[i][0] <= b && b <= cls.ranges[i][1] { hit = true; break }
	}
	if !hit {
		if cls.bits & 1 != 0 && is_digit_ascii(b_in) { hit = true }
		if cls.bits & 2 != 0 && is_word_ascii(b_in) { hit = true }
		if cls.bits & 4 != 0 && (b_in == ' ' || b_in == '\t' || b_in == '\n' || b_in == '\r') { hit = true }
		if cls.bits & 8 != 0 && !is_digit_ascii(b_in) { hit = true }
		if cls.bits & 16 != 0 && !is_word_ascii(b_in) { hit = true }
		if cls.bits & 32 != 0 && !(b_in == ' ' || b_in == '\t' || b_in == '\n' || b_in == '\r') { hit = true }
	}
	if cls.neg { return !hit }
	return hit
}
rx_add_state :: proc(w: ^Worker, list: ^[dynamic]int, seen: []bool, idx: int, pos: int, s: []u8) {
	if idx < 0 || idx >= len(g_cfg.rx_states) { return }
	if seen[idx] { return }
	seen[idx] = true
	append(list, idx)
	st := &g_cfg.rx_states[idx]
	switch st.kind {
	case .Split, .Jmp:
		rx_add_state(w, list, seen, st.out, pos, s)
		if st.kind == .Split { rx_add_state(w, list, seen, st.out2, pos, s) }
	case .Bol:
		if pos == 0 { rx_add_state(w, list, seen, st.out, pos, s) }
	case .Eol:
		if pos == len(s) { rx_add_state(w, list, seen, st.out, pos, s) }
	case .Wb:
		before := pos > 0 && is_word_ascii(s[pos - 1])
		after := pos < len(s) && is_word_ascii(s[pos])
		if before != after { rx_add_state(w, list, seen, st.out, pos, s) }
	case .Ch, .Any, .Cls, .Match:
	}
}
nfa_match :: proc(w: ^Worker, s: []u8) -> bool {
	if g_cfg.rx_start < 0 { return false }
	cur := &w.nfa_clist
	nxt := &w.nfa_nlist
	clear(cur)
	clear(nxt)
	pos := 0
	for {
		rx_add_state(w, cur, w.nfa_seen_cur, g_cfg.rx_start, pos, s)
		matched := false
		for i in 0 ..< len(cur) {
			if g_cfg.rx_states[cur[i]].kind == .Match { matched = true; break }
		}
		if matched {
			for i in 0 ..< len(cur) { w.nfa_seen_cur[cur[i]] = false }
			for i in 0 ..< len(nxt) { w.nfa_seen_nxt[nxt[i]] = false }
			clear(cur)
			clear(nxt)
			return true
		}
		if pos >= len(s) {
			for i in 0 ..< len(cur) { w.nfa_seen_cur[cur[i]] = false }
			clear(cur)
			return false
		}
		b := s[pos]
		for i in 0 ..< len(cur) {
			st := &g_cfg.rx_states[cur[i]]
			hit := false
			#partial switch st.kind {
			case .Ch:
				cb := b
				if g_cfg.pattern_ci { cb = lower_ascii(cb) }
				hit = cb == st.ch
			case .Any:
				hit = true
			case .Cls:
				hit = rx_class_match(&g_cfg.rx_classes[st.cls], b, g_cfg.pattern_ci)
			case:
				hit = false
			}
			if hit { rx_add_state(w, nxt, w.nfa_seen_nxt, st.out, pos + 1, s) }
		}
		for i in 0 ..< len(cur) { w.nfa_seen_cur[cur[i]] = false }
		clear(cur)
		tmp := cur; cur = nxt; nxt = tmp
		tmp_seen := w.nfa_seen_cur; w.nfa_seen_cur = w.nfa_seen_nxt; w.nfa_seen_nxt = tmp_seen
		pos += 1
	}
}

eval_excludes :: proc(child_rel, name: []u8, is_dir: bool) -> bool {
	rules := g_cfg.exclude_rules
	for ri := len(rules) - 1; ri >= 0; ri -= 1 {
		r := &rules[ri]
		if rule_matches(r, child_rel, true, name, is_dir) { return !r.negated }
	}
	return false
}

// ---------- config / worker state ----------
Pat_Kind :: enum { Empty, Literal, Regex, Glob }
Root_Info :: struct {
	fs:      string, // path used to open ("." or as given)
	display: string, // prefix when explicit_root ("" ; "/" handled as "")
	chain:   ^Ignore_Node,
	in_git:  bool,
}
Config :: struct {
	hidden:        bool,
	no_ignore:     bool,
	full_path:     bool,
	glob_mode:     bool,
	fixed_strings: bool,
	pattern_ci:    bool,
	ci_explicit:   int, // -1 auto, 0 sensitive, 1 insensitive
	pat_kind:      Pat_Kind,
	pattern:       []u8,
	pattern_lower: []u8,
	rx_states:     []Rx_State,
	rx_classes:    []Rx_Class,
	rx_start:      int,
	extensions:    [dynamic][]u8, // lowercased, no dot
	type_mask:     u32, // 1 file, 2 dir, 4 link, 8 exec, 16 empty; 0 = any
	max_depth:     int, // 0 = unlimited unless has_max_depth
	has_max_depth: bool,
	threads:       int, // 0 = auto
	explicit_root: bool,
	exclude_rules: []Ignore_Rule,
	roots:         [dynamic]Root_Info,
}
g_cfg: Config

Task :: struct {
	rel:      string, // rel. path from its root ("" for root itself)
	depth:    int, // segments in rel
	ignore:   ^Ignore_Node,
	root_idx: int,
	fd:       c.int, // pre-opened dir fd (openat from parent), -1 = open by path
	in_git:   bool,
}
Raw_Rec :: struct {
	name_off: int,
	name_len: int,
	objtype:  u32,
}
Worker :: struct #align(128) {
	out_buf:     [dynamic]u8,
	out_prefix:  [dynamic]u8,
	dir_buf:     [dynamic]u8,
	recs:        [dynamic]Raw_Rec,
	rel_scratch: [dynamic]u8,
	path_scratch: [dynamic]u8,
	tmp_scratch: [dynamic]u8,
	full_scratch: [dynamic]u8,
	file_buf:    [dynamic]u8,
	sub_tasks:   [dynamic]Task,
	raw_buf:     []u8,
	rel_arena:      []u8,
	rel_arena_pos:  int,
	rel_arena_next: int,
	nfa_seen_cur: []bool,
	nfa_seen_nxt: []bool,
	nfa_clist:   [dynamic]int,
	nfa_nlist:   [dynamic]int,
}
worker_clone_rel :: proc(w: ^Worker, b: []u8) -> string {
	if len(b) == 0 { return "" }
	if w.rel_arena_pos + len(b) > len(w.rel_arena) {
		sz := max(w.rel_arena_next, len(b))
		w.rel_arena = make([]u8, sz)
		w.rel_arena_pos = 0
		if w.rel_arena_next < 65536 {
			w.rel_arena_next = min(w.rel_arena_next * 2, 65536)
		}
	}
	p := w.rel_arena_pos
	copy(w.rel_arena[p:p + len(b)], b)
	w.rel_arena_pos = p + len(b)
	return transmute(string)w.rel_arena[p:p + len(b)]
}
Shared :: struct {
	mutex:     sync.Mutex,
	cond:      sync.Cond,
	queue:     [dynamic]Task,
	active:    int,
	_pad0:     [128]u8,
	waiting:   int,
	queue_len: int,
	_pad1:     [128]u8,
	open_fds:  int,
	_pad2:     [128]u8,
	out_mutex: sync.Mutex,
	_pad3:     [128]u8,
}
g_shared: Shared
g_multi: bool
g_nthreads: int
g_had_error: i32

init_worker :: proc(w: ^Worker) {
	reserve(&w.out_buf, 16384)
	reserve(&w.out_prefix, 1024)
	reserve(&w.dir_buf, 4096)
	reserve(&w.recs, 256)
	reserve(&w.rel_scratch, 1024)
	w.rel_arena_next = 8192
	reserve(&w.path_scratch, 1024)
	reserve(&w.tmp_scratch, 256)
	reserve(&w.full_scratch, 1024)
	reserve(&w.file_buf, 16384)
	reserve(&w.sub_tasks, 64)
	if g_cfg.pat_kind == .Regex {
		w.nfa_seen_cur = make([]bool, len(g_cfg.rx_states))
		w.nfa_seen_nxt = make([]bool, len(g_cfg.rx_states))
		reserve(&w.nfa_clist, len(g_cfg.rx_states) + 1)
		reserve(&w.nfa_nlist, len(g_cfg.rx_states) + 1)
	}
}
write_all_stdout :: proc(data: []u8) {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := int(sys_write(1, rawptr(&data[off]), c.size_t(rem)))
		if n < 0 && posix.errno() == .EINTR { continue }
		if n <= 0 {
			sync.atomic_store_explicit(&g_had_error, i32(1), .Relaxed)
			break
		}
		off += n
	}
}
flush_worker :: proc(w: ^Worker) {
	if len(w.out_buf) == 0 { return }
	if g_multi { sync.lock(&g_shared.out_mutex) }
	write_all_stdout(w.out_buf[:])
	if g_multi { sync.unlock(&g_shared.out_mutex) }
	clear(&w.out_buf)
}
raise_nofile :: proc() {
	rl: Rlimit
	if getrlimit(RLIMIT_NOFILE, &rl) != 0 { return }
	target := rl.max
	if target > 16384 { target = 16384 }
	if rl.cur < target {
		rl.cur = target
		_ = setrlimit(RLIMIT_NOFILE, &rl)
	}
}
// Reserve a slot under MAX_OPEN_FDS, then openat the child dir by bare name
// (name is NUL-terminated inside dir_buf). Returns -1 to fall back to path open.
try_child_fd :: proc(dirfd: c.int, name: cstring) -> c.int {
	old := sync.atomic_add_explicit(&g_shared.open_fds, 1, .Relaxed)
	if old >= MAX_OPEN_FDS {
		sync.atomic_add_explicit(&g_shared.open_fds, -1, .Relaxed)
		return -1
	}
	cfd := sys_openat(dirfd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
	if cfd < 0 {
		sync.atomic_add_explicit(&g_shared.open_fds, -1, .Relaxed)
		return -1
	}
	return cfd
}
// Emit one complete output line: out_prefix + name + ('/' if dir) + '\n'.
// Flushes (complete lines only) before appending if the line would not fit.
emit_entry :: proc(w: ^Worker, name: []u8, is_dir: bool) {
	plen := len(w.out_prefix)
	nlen := len(name)
	dash := !g_cfg.explicit_root && plen == 0 && nlen > 0 && name[0] == '-'
	line_len := plen + nlen + 1
	if dash { line_len += 2 }
	if is_dir { line_len += 1 }
	n := len(w.out_buf)
	if n + line_len > 65536 { flush_worker(w); n = 0 }
	non_zero_resize(&w.out_buf, n + line_len)
	dst := w.out_buf[n:]
	p := 0
	if dash { dst[0] = '.'; dst[1] = '/'; p = 2 }
	copy(dst[p:], w.out_prefix[:])
	p += plen
	copy(dst[p:], name)
	p += nlen
	if is_dir { dst[p] = '/'; p += 1 }
	dst[p] = '\n'
	if len(w.out_buf) >= 60000 { flush_worker(w) }
}
err_write :: proc(s: string) {
	if len(s) > 0 { sys_write(2, rawptr(&bytes_of(s)[0]), c.size_t(len(s))) }
}
USAGE :: "ofd - fast file finder\nUsage: ofd [OPTIONS] [PATTERN] [PATH]...\nOptions:\n  -H, --hidden            Search hidden files\n  -I, --no-ignore         Ignore ignore files\n  -u, --unrestricted      -H and -I\n  -e, --extension EXT     Filter by extension\n  -t, --type TYPE         Filter by type (f/d/l)\n  -j, --threads N         Number of threads (0 = auto)\n  -d, --max-depth N       Max depth\n  -E, --exclude GLOB      Exclude glob\n  -g, --glob              Glob pattern\n  -F, --fixed-strings     Fixed string pattern\n  -p, --full-path         Match full path\n  -i, --ignore-case       Case-insensitive\n  -s, --case-sensitive    Case-sensitive\n  -h, --help              Help\n"

// ---------- file reading (libc) ----------
// path_scratch holds a base path (no NUL); appends "/name\0" and restores.
read_named_file :: proc(w: ^Worker, base_len: int, name: []u8) -> (content: []u8, ok: bool) {
	append(&w.path_scratch, '/')
	append(&w.path_scratch, ..name)
	append(&w.path_scratch, u8(0))
	fd := sys_open(transmute(cstring)(rawptr(&w.path_scratch[0])), O_RDONLY | O_CLOEXEC, 0)
	non_zero_resize(&w.path_scratch, base_len)
	if fd < 0 { return nil, false }
	clear(&w.file_buf)
	for {
		old := len(w.file_buf)
		non_zero_resize(&w.file_buf, old + 16384)
		n := int(sys_read(fd, rawptr(&w.file_buf[old]), c.size_t(16384)))
		if n <= 0 { non_zero_resize(&w.file_buf, old); break }
		non_zero_resize(&w.file_buf, old + n)
	}
	sys_close(fd)
	return w.file_buf[:], true
}
read_named_file_at :: proc(w: ^Worker, dirfd: c.int, cname: cstring) -> (content: []u8, ok: bool) {
	fd := sys_openat(dirfd, cname, O_RDONLY | O_CLOEXEC, 0)
	if fd < 0 { return nil, false }
	clear(&w.file_buf)
	for {
		old := len(w.file_buf)
		non_zero_resize(&w.file_buf, old + 16384)
		n := int(sys_read(fd, rawptr(&w.file_buf[old]), c.size_t(16384)))
		if n <= 0 { non_zero_resize(&w.file_buf, old); break }
		non_zero_resize(&w.file_buf, old + n)
	}
	sys_close(fd)
	return w.file_buf[:], true
}
path_exists_suffix :: proc(w: ^Worker, base_len: int, suffix: []u8) -> bool {
	append(&w.path_scratch, ..suffix)
	append(&w.path_scratch, u8(0))
	fd := sys_open(transmute(cstring)(rawptr(&w.path_scratch[0])), O_RDONLY | O_CLOEXEC, 0)
	non_zero_resize(&w.path_scratch, base_len)
	if fd < 0 { return false }
	sys_close(fd)
	return true
}
set_path_base :: proc(w: ^Worker, base: []u8) {
	clear(&w.path_scratch)
	append(&w.path_scratch, ..base)
}
new_ignore_node :: proc(level: int, dir_rel, prefix: string, rules: []Ignore_Rule, parent: ^Ignore_Node) -> ^Ignore_Node {
	n := new(Ignore_Node)
	n.level = level
	n.dir_rel = dir_rel
	n.prefix = prefix
	n.rules = rules
	n.parent = parent
	return n
}
// Load .gitignore/.ignore/.fdignore of one directory, but only names seen in its listing.
load_dir_ignore :: proc(w: ^Worker, fd: c.int, base_len: int, task: Task, seen_gitignore, seen_ignore, seen_fdignore, in_git: bool) -> ^Ignore_Node {
	chain := task.ignore
	names := [3][]u8{{'.', 'g', 'i', 't', 'i', 'g', 'n', 'o', 'r', 'e'}, {'.', 'i', 'g', 'n', 'o', 'r', 'e'}, {'.', 'f', 'd', 'i', 'g', 'n', 'o', 'r', 'e'}}
	cnames := [3]string{".gitignore", ".ignore", ".fdignore"}
	seen := [3]bool{seen_gitignore, seen_ignore, seen_fdignore}
	for k in 0 ..< 3 {
		if !seen[k] { continue }
		if k == 0 && !in_git { continue }
		content: []u8
		ok: bool
		if fd >= 0 {
			content, ok = read_named_file_at(w, fd, cstring(raw_data(cnames[k])))
		} else {
			content, ok = read_named_file(w, base_len, names[k])
		}
		if !ok { continue }
		rules := parse_ignore_content(content)
		if len(rules) > 0 {
			chain = new_ignore_node(task.depth, task.rel, "", rules, chain)
		}
	}
	return chain
}
join_segs :: proc(segs: []string, lo, hi: int) -> string {
	buf: [dynamic]u8
	for i in lo ..< hi {
		if i > lo { append(&buf, '/') }
		append(&buf, ..bytes_of(segs[i]))
	}
	return transmute(string)clone_bytes(buf[:])
}
make_abs_root :: proc(root_fs: string) -> [dynamic]string {
	abs_buf: [dynamic]u8
	root_b := bytes_of(root_fs)
	if len(root_b) > 0 && root_b[0] == '/' {
		append(&abs_buf, ..root_b)
	} else {
		cwd_buf := make([]u8, 4096)
		p := sys_getcwd(transmute(cstring)(rawptr(&cwd_buf[0])), c.size_t(len(cwd_buf)))
		cwd_len := 0
		if p != nil {
			for cwd_len < len(cwd_buf) && cwd_buf[cwd_len] != 0 { cwd_len += 1 }
		}
		append(&abs_buf, ..cwd_buf[:cwd_len])
		append(&abs_buf, '/')
		append(&abs_buf, ..root_b)
	}
	abs := clone_bytes(abs_buf[:])
	parts: [dynamic]string
	start := 0
	for i := 0; i <= len(abs); i += 1 {
		if i == len(abs) || abs[i] == '/' {
			if i > start {
				seg := transmute(string)abs[start:i]
				if seg == "." {
				} else if seg == ".." {
					if len(parts) > 0 { _ = pop(&parts) }
				} else {
					append(&parts, seg)
				}
			}
			start = i + 1
		}
	}
	return parts
}

// Parent chain for one root: .git/info/exclude at repo boundary + .gitignore/
// .ignore/.fdignore of ancestors strictly above the root (root's own files are
// loaded during the walk). .gitignore is only active inside a git repository.
build_root_chain :: proc(root_fs: string) -> (head: ^Ignore_Node, in_git: bool) {
	w := new(Worker)
	init_worker(w)
	segs := make_abs_root(root_fs)
	R := len(segs)
	boundary := -1
	for i := R; i >= 0; i -= 1 {
		set_path_base(w, []u8{'/'})
		for k in 0 ..< i {
			if k > 0 { append(&w.path_scratch, '/') }
			append(&w.path_scratch, ..bytes_of(segs[k]))
		}
		base_len := len(w.path_scratch)
		if path_exists_suffix(w, base_len, []u8{'/', '.', 'g', 'i', 't'}) { boundary = i; break }
	}
	in_git = boundary >= 0
	start_lvl := 0
	if in_git {
		start_lvl = boundary
		// 1) boundary .git/info/exclude (lowest priority)
		set_path_base(w, []u8{'/'})
		for k in 0 ..< boundary {
			if k > 0 { append(&w.path_scratch, '/') }
			append(&w.path_scratch, ..bytes_of(segs[k]))
		}
		// read_named_file appends '/' + name; place "/.git/info" as base, read "exclude".
		append(&w.path_scratch, ..[]u8{'/', '.', 'g', 'i', 't', '/', 'i', 'n', 'f', 'o'})
		content, ok := read_named_file(w, len(w.path_scratch), []u8{'e', 'x', 'c', 'l', 'u', 'd', 'e'})
		if ok {
			rules := parse_ignore_content(content)
			if len(rules) > 0 {
				head = new_ignore_node(boundary - R, "", join_segs(segs[:], boundary, R), rules, head)
			}
		}
	}
	// 2) ancestors start_lvl .. R-1, shallow to deep
	names := [3][]u8{{'.', 'g', 'i', 't', 'i', 'g', 'n', 'o', 'r', 'e'}, {'.', 'i', 'g', 'n', 'o', 'r', 'e'}, {'.', 'f', 'd', 'i', 'g', 'n', 'o', 'r', 'e'}}
	for lvl in start_lvl ..< R {
		set_path_base(w, []u8{'/'})
		for k in 0 ..< lvl {
			if k > 0 { append(&w.path_scratch, '/') }
			append(&w.path_scratch, ..bytes_of(segs[k]))
		}
		base_len := len(w.path_scratch)
		for k in 0 ..< 3 {
			if k == 0 && !in_git { continue }
			content, ok := read_named_file(w, base_len, names[k])
			if !ok { continue }
			rules := parse_ignore_content(content)
			if len(rules) > 0 {
				head = new_ignore_node(lvl - R, "", join_segs(segs[:], lvl, R), rules, head)
			}
		}
	}
	return head, in_git
}

// ---------- entry filtering ----------
substring_match :: proc(subj, needle: []u8, ci: bool) -> bool {
	if len(needle) == 0 { return true }
	if len(needle) > len(subj) { return false }
	for i in 0 ..< len(subj) - len(needle) + 1 {
		ok := true
		for j in 0 ..< len(needle) {
			a, b := subj[i + j], needle[j]
			if ci { a = lower_ascii(a); b = lower_ascii(b) }
			if a != b { ok = false; break }
		}
		if ok { return true }
	}
	return false
}
pattern_match :: proc(w: ^Worker, root: ^Root_Info, child_rel, name: []u8) -> bool {
	full: []u8
	if g_cfg.full_path {
		clear(&w.full_scratch)
		if g_cfg.explicit_root {
			if len(root.display) > 0 { append(&w.full_scratch, ..bytes_of(root.display)) }
			append(&w.full_scratch, '/')
		} else {
			append(&w.full_scratch, '.')
			append(&w.full_scratch, '/')
		}
		append(&w.full_scratch, ..child_rel)
		full = w.full_scratch[:]
	}
	subj := name
	if g_cfg.full_path { subj = full }
	switch g_cfg.pat_kind {
	case .Empty:
		return true
	case .Literal:
		if g_cfg.pattern_ci {
			needle := g_cfg.pattern_lower
			if needle == nil { needle = g_cfg.pattern }
			return substring_match(subj, needle, true)
		}
		return substring_match(subj, g_cfg.pattern, false)
	case .Regex:
		return nfa_match(w, subj)
	case .Glob:
		if g_cfg.full_path {
			return glob_match(g_cfg.pattern, full, g_cfg.pattern_ci)
		}
		if contains_b(g_cfg.pattern, '/') {
			return glob_match(g_cfg.pattern, child_rel, g_cfg.pattern_ci)
		}
		return glob_match(g_cfg.pattern, name, g_cfg.pattern_ci)
	}
	return true
}
ext_ok :: #force_inline proc(name: []u8, is_dir: bool) -> bool {
	next := len(g_cfg.extensions)
	if next == 0 { return true }
	if is_dir { return false }
	nl := len(name)
	if next == 1 {
		want := g_cfg.extensions[0]
		wl := len(want)
		compound := false
		for j in 0 ..< wl { if want[j] == '.' { compound = true; break } }
		if !compound {
			if nl <= wl + 1 { return false }
			if name[nl - wl - 1] != '.' { return false }
			off := nl - wl
			for j in 0 ..< wl {
				if lower_ascii(name[off + j]) != want[j] { return false }
			}
			return true
		}
		if nl <= wl + 1 { return false }
		off := nl - wl
		if name[off - 1] != '.' { return false }
		for j in 0 ..< wl {
			if lower_ascii(name[off + j]) != want[j] { return false }
		}
		return true
	}
	for i in 0 ..< next {
		want := g_cfg.extensions[i]
		wl := len(want)
		if nl <= wl + 1 { continue }
		off := nl - wl
		if name[off - 1] != '.' { continue }
		ok := true
		for j in 0 ..< wl {
			if lower_ascii(name[off + j]) != want[j] { ok = false; break }
		}
		if ok { return true }
	}
	return false
}
dir_is_empty :: proc(dirfd: posix.FD, cname: cstring) -> bool {
	fd := sys_openat(c.int(dirfd), cname, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
	if fd < 0 { return false }
	defer sys_close(fd)
	buf: [1024]u8 = ---
	base: i64 = 0
	for {
		n := int(getdirentries64(fd, rawptr(&buf[0]), c.size_t(len(buf)), &base))
		if n <= 0 { return n == 0 }
		off := 0
		for off + 21 <= n {
			old_off := off
			reclen := int(intrinsics.unaligned_load((^u16)(&buf[old_off + 16])))
			if reclen < 21 || old_off + reclen > n { break }
			off = old_off + reclen
			namlen := int(intrinsics.unaligned_load((^u16)(&buf[old_off + 18])))
			name_off := old_off + 21
			if namlen == 0 || name_off + namlen >= old_off + reclen { continue }
			if buf[name_off + namlen] != 0 { continue }
			if namlen == 1 && buf[name_off] == '.' { continue }
			if namlen == 2 && buf[name_off] == '.' && buf[name_off + 1] == '.' { continue }
			return false
		}
	}
}
type_ok :: #force_inline proc(dirfd: posix.FD, cname: cstring, objtype: u32) -> bool {
	mask := g_cfg.type_mask
	if mask == 0 { return true }
	bit: u32 = 0
	switch objtype {
	case VREG: bit = 1
	case VDIR: bit = 2
	case VLNK: bit = 4
	}
	if bit != 0 && (mask & bit) != 0 { return true }
	if (mask & 8) != 0 && objtype == VREG {
		st: posix.stat_t
		if posix.fstatat(dirfd, cname, &st, posix.AT_Flags{.SYMLINK_NOFOLLOW}) == .OK {
			if posix.S_ISREG(st.st_mode) && (.IXUSR in st.st_mode || .IXGRP in st.st_mode || .IXOTH in st.st_mode) { return true }
		}
	}
	if (mask & 16) != 0 {
		if objtype == VREG {
			st: posix.stat_t
			if posix.fstatat(dirfd, cname, &st, posix.AT_Flags{.SYMLINK_NOFOLLOW}) == .OK {
				if posix.S_ISREG(st.st_mode) && st.st_size == 0 { return true }
			}
		} else if objtype == VDIR {
			if dir_is_empty(dirfd, cname) { return true }
		}
	}
	return false
}
name_is :: proc(name: []u8, lit: []u8) -> bool { return eq_bytes(name, lit) }

dirent_objtype :: #force_inline proc(dirfd: posix.FD, name: cstring, dtype: u8) -> u32 {
	switch dtype {
	case 4: return VDIR
	case 8: return VREG
	case 10: return VLNK
	case 0:
		st: posix.stat_t
		if posix.fstatat(dirfd, name, &st, posix.AT_Flags{.SYMLINK_NOFOLLOW}) == .OK {
			if posix.S_ISDIR(st.st_mode) { return VDIR }
			if posix.S_ISLNK(st.st_mode) { return VLNK }
			if posix.S_ISREG(st.st_mode) { return VREG }
		}
		return 0
	}
	return 0
}

collect_general_chunk :: proc(w: ^Worker, dfd: posix.FD, buf: []u8, n: int, seen_git, seen_gitignore, seen_ignore, seen_fdignore: ^bool) {
	off := 0
	for off + 21 <= n {
		old_off := off
		reclen := int(intrinsics.unaligned_load((^u16)(&buf[old_off + 16])))
		if reclen < 21 || old_off + reclen > n { break }
		off = old_off + reclen
		namlen := int(intrinsics.unaligned_load((^u16)(&buf[old_off + 18])))
		dtype := buf[old_off + 20]
		name_off_raw := old_off + 21
		if namlen == 0 || name_off_raw + namlen >= old_off + reclen { continue }
		if buf[name_off_raw + namlen] != 0 { continue }
		name := buf[name_off_raw : name_off_raw + namlen]
		if (namlen == 1 && name[0] == '.') || (namlen == 2 && name[0] == '.' && name[1] == '.') { continue }
		objtype := dirent_objtype(dfd, cast(cstring)(&buf[name_off_raw]), dtype)
		name_off := len(w.dir_buf)
		append(&w.dir_buf, ..name)
		append(&w.dir_buf, u8(0))
		append(&w.recs, Raw_Rec{name_off = name_off, name_len = namlen, objtype = objtype})
		if name_is(name, []u8{'.', 'g', 'i', 't'}) { seen_git^ = true } else if name_is(name, []u8{'.', 'g', 'i', 't', 'i', 'g', 'n', 'o', 'r', 'e'}) { seen_gitignore^ = true } else if name_is(name, []u8{'.', 'i', 'g', 'n', 'o', 'r', 'e'}) { seen_ignore^ = true } else if name_is(name, []u8{'.', 'f', 'd', 'i', 'g', 'n', 'o', 'r', 'e'}) { seen_fdignore^ = true }
	}
}

// ---------- core directory processing ----------
process_dir :: proc(w: ^Worker, task: Task) {
	root := &g_cfg.roots[task.root_idx]
	// Output prefix for this dir: display-part + rel + '/'. Every emitted
	// line is out_prefix + name (+ '/' if dir) + '\n'; built once per dir.
	clear(&w.out_prefix)
	if g_cfg.explicit_root {
		if len(root.display) > 0 { append(&w.out_prefix, ..bytes_of(root.display)) }
		append(&w.out_prefix, '/')
	}
	if len(task.rel) > 0 {
		append(&w.out_prefix, ..bytes_of(task.rel))
		append(&w.out_prefix, '/')
	}
	// Open this dir: pre-opened fd (openat from parent) when available;
	// otherwise full-path open. Build path_scratch only when fd < 0.
	fd := task.fd
	base_len := 0
	if fd < 0 {
		set_path_base(w, bytes_of(root.fs))
		if len(task.rel) > 0 {
			append(&w.path_scratch, '/')
			append(&w.path_scratch, ..bytes_of(task.rel))
		}
		base_len = len(w.path_scratch)
		append(&w.path_scratch, u8(0))
		// Full-path fallback when try_child_fd hit MAX_OPEN_FDS: not counted
		// in open_fds, but bounded by in-flight tasks; never blocks on open_fds.
		fd = sys_open(transmute(cstring)(rawptr(&w.path_scratch[0])), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
		non_zero_resize(&w.path_scratch, base_len)
		if fd < 0 { return }
	}
	defer {
		sys_close(fd)
		if task.fd >= 0 { sync.atomic_sub_explicit(&g_shared.open_fds, 1, .Relaxed) }
	}
	dfd := posix.FD(fd)
	raw_buf := w.raw_buf

	if g_cfg.no_ignore {
		entry_depth_fast := task.depth + 1
		clear(&w.rel_scratch)
		if len(task.rel) > 0 {
			append(&w.rel_scratch, ..bytes_of(task.rel))
			append(&w.rel_scratch, '/')
		}
		rel_base_fast := len(w.rel_scratch)
		base: i64 = 0
		for {
			n := int(getdirentries64(fd, rawptr(&raw_buf[0]), c.size_t(len(raw_buf)), &base))
			if n <= 0 { break }
			off := 0
			for off + 21 <= n {
				old_off := off
				reclen := int(intrinsics.unaligned_load((^u16)(&raw_buf[old_off + 16])))
				if reclen < 21 || old_off + reclen > n { break }
				off = old_off + reclen
				namlen := int(intrinsics.unaligned_load((^u16)(&raw_buf[old_off + 18])))
				dtype := raw_buf[old_off + 20]
				name_off := old_off + 21
				if namlen == 0 || name_off + namlen >= old_off + reclen { continue }
				if raw_buf[name_off + namlen] != 0 { continue }
				name := raw_buf[name_off : name_off + namlen]
				if (namlen == 1 && name[0] == '.') || (namlen == 2 && name[0] == '.' && name[1] == '.') { continue }
				cname := cast(cstring)(&raw_buf[name_off])
				objtype := dirent_objtype(dfd, cname, dtype)
				is_dir := objtype == VDIR
				if !g_cfg.hidden && len(name) > 0 && name[0] == '.' { continue }
				if g_cfg.has_max_depth && entry_depth_fast > g_cfg.max_depth { continue }
				if !is_dir && (!type_ok(dfd, cname, objtype) || !ext_ok(name, false)) { continue }
				if !is_dir && !g_cfg.full_path && !(g_cfg.pat_kind == .Glob && contains_b(g_cfg.pattern, '/')) && !pattern_match(w, root, name, name) { continue }
				child_rel := name
				built_rel := false
				if len(g_cfg.exclude_rules) > 0 || g_cfg.full_path || (g_cfg.pat_kind == .Glob && contains_b(g_cfg.pattern, '/')) {
					non_zero_resize(&w.rel_scratch, rel_base_fast)
					append(&w.rel_scratch, ..name)
					child_rel = w.rel_scratch[:]
					built_rel = true
				}
				if built_rel && len(g_cfg.exclude_rules) > 0 {
					if eval_excludes(child_rel, name, is_dir) { continue }
				}
				if pattern_match(w, root, child_rel, name) && type_ok(dfd, cname, objtype) && ext_ok(name, is_dir) {
					emit_entry(w, name, is_dir)
				}
				if is_dir && (!g_cfg.has_max_depth || entry_depth_fast < g_cfg.max_depth) {
					child_fd := try_child_fd(fd, cname)
					if !built_rel {
						non_zero_resize(&w.rel_scratch, rel_base_fast)
						append(&w.rel_scratch, ..name)
						child_rel = w.rel_scratch[:]
					}
					append(&w.sub_tasks, Task{
						rel = worker_clone_rel(w, child_rel), depth = entry_depth_fast,
						ignore = task.ignore, root_idx = task.root_idx, fd = child_fd,
						in_git = task.in_git,
					})
				}
			}
		}
		return
	}

	// General path: single-buffer zero-copy fast path when the directory fits
	// in raw_buf with headroom; otherwise copy names into dir_buf and process.
	base: i64 = 0
	n1 := int(getdirentries64(fd, rawptr(&raw_buf[0]), c.size_t(len(raw_buf)), &base))
	if n1 <= 0 { return }
	n2 := 0
	rem := len(raw_buf) - n1
	if rem >= 2048 {
		n2 = int(getdirentries64(fd, rawptr(&raw_buf[n1]), c.size_t(rem), &base))
	}
	if rem >= 2048 && n2 <= 0 {
		seen_git := false
		seen_gitignore := false
		seen_ignore := false
		seen_fdignore := false
		off := 0
		for off + 21 <= n1 {
			old_off := off
			reclen := int(intrinsics.unaligned_load((^u16)(&raw_buf[old_off + 16])))
			if reclen < 21 || old_off + reclen > n1 { break }
			off = old_off + reclen
			namlen := int(intrinsics.unaligned_load((^u16)(&raw_buf[old_off + 18])))
			name_off := old_off + 21
			if namlen == 0 || name_off + namlen >= old_off + reclen { continue }
			if raw_buf[name_off] != '.' { continue }
			if raw_buf[name_off + namlen] != 0 { continue }
			name := raw_buf[name_off : name_off + namlen]
			if name_is(name, []u8{'.', 'g', 'i', 't'}) { seen_git = true } else if name_is(name, []u8{'.', 'g', 'i', 't', 'i', 'g', 'n', 'o', 'r', 'e'}) { seen_gitignore = true } else if name_is(name, []u8{'.', 'i', 'g', 'n', 'o', 'r', 'e'}) { seen_ignore = true } else if name_is(name, []u8{'.', 'f', 'd', 'i', 'g', 'n', 'o', 'r', 'e'}) { seen_fdignore = true }
		}
		dir_in_git := task.in_git || seen_git
		chain := task.ignore
		if seen_gitignore || seen_ignore || seen_fdignore {
			chain = load_dir_ignore(w, fd, base_len, task, seen_gitignore, seen_ignore, seen_fdignore, dir_in_git)
		}
		entry_depth := task.depth + 1
		clear(&w.rel_scratch)
		if len(task.rel) > 0 {
			append(&w.rel_scratch, ..bytes_of(task.rel))
			append(&w.rel_scratch, '/')
		}
		rel_base := len(w.rel_scratch)
		off = 0
		for off + 21 <= n1 {
			old_off := off
			reclen := int(intrinsics.unaligned_load((^u16)(&raw_buf[old_off + 16])))
			if reclen < 21 || old_off + reclen > n1 { break }
			off = old_off + reclen
			namlen := int(intrinsics.unaligned_load((^u16)(&raw_buf[old_off + 18])))
			dtype := raw_buf[old_off + 20]
			name_off := old_off + 21
			if namlen == 0 || name_off + namlen >= old_off + reclen { continue }
			if raw_buf[name_off + namlen] != 0 { continue }
			name := raw_buf[name_off : name_off + namlen]
			if (namlen == 1 && name[0] == '.') || (namlen == 2 && name[0] == '.' && name[1] == '.') { continue }
			cname := cast(cstring)(&raw_buf[name_off])
			objtype := dirent_objtype(dfd, cname, dtype)
			is_dir := objtype == VDIR
			if !g_cfg.hidden && len(name) > 0 && name[0] == '.' { continue }
			if g_cfg.has_max_depth && entry_depth > g_cfg.max_depth { continue }
			if !is_dir && (!type_ok(dfd, cname, objtype) || !ext_ok(name, false)) { continue }
			if !is_dir && !g_cfg.full_path && !(g_cfg.pat_kind == .Glob && contains_b(g_cfg.pattern, '/')) && !pattern_match(w, root, name, name) { continue }
			non_zero_resize(&w.rel_scratch, rel_base)
			append(&w.rel_scratch, ..name)
			child_rel := w.rel_scratch[:]
			if chain != nil {
				if eval_ignore(chain, child_rel, name, is_dir, w) { continue }
			}
			if len(g_cfg.exclude_rules) > 0 {
				if eval_excludes(child_rel, name, is_dir) { continue }
			}
			if pattern_match(w, root, child_rel, name) && type_ok(dfd, cname, objtype) && ext_ok(name, is_dir) {
				emit_entry(w, name, is_dir)
			}
			if is_dir && (!g_cfg.has_max_depth || entry_depth < g_cfg.max_depth) {
				child_fd := try_child_fd(fd, cname)
				append(&w.sub_tasks, Task{
					rel      = worker_clone_rel(w, child_rel),
					depth    = entry_depth,
					ignore   = chain,
					root_idx = task.root_idx,
					fd       = child_fd,
					in_git   = dir_in_git,
				})
			}
		}
		return
	}
	// Fallback for huge directories (> raw_buf - 2048): copy into dir_buf/recs.
	clear(&w.recs)
	clear(&w.dir_buf)
	seen_git := false
	seen_gitignore := false
	seen_ignore := false
	seen_fdignore := false
	collect_general_chunk(w, dfd, raw_buf, n1, &seen_git, &seen_gitignore, &seen_ignore, &seen_fdignore)
	if n2 > 0 {
		collect_general_chunk(w, dfd, raw_buf[n1:], n2, &seen_git, &seen_gitignore, &seen_ignore, &seen_fdignore)
	}
	for {
		n := int(getdirentries64(fd, rawptr(&raw_buf[0]), c.size_t(len(raw_buf)), &base))
		if n <= 0 { break }
		collect_general_chunk(w, dfd, raw_buf, n, &seen_git, &seen_gitignore, &seen_ignore, &seen_fdignore)
	}
	dir_in_git := task.in_git || seen_git
	chain := task.ignore
	if seen_gitignore || seen_ignore || seen_fdignore {
		chain = load_dir_ignore(w, fd, base_len, task, seen_gitignore, seen_ignore, seen_fdignore, dir_in_git)
	}
	entry_depth := task.depth + 1
	clear(&w.rel_scratch)
	if len(task.rel) > 0 {
		append(&w.rel_scratch, ..bytes_of(task.rel))
		append(&w.rel_scratch, '/')
	}
	rel_base := len(w.rel_scratch)
	for ri in 0 ..< len(w.recs) {
		rec := &w.recs[ri]
		name := w.dir_buf[rec.name_off:rec.name_off + rec.name_len]
		is_dir := rec.objtype == VDIR
		if !g_cfg.hidden && len(name) > 0 && name[0] == '.' { continue }
		if g_cfg.has_max_depth && entry_depth > g_cfg.max_depth { continue }
		cname := transmute(cstring)(rawptr(&w.dir_buf[rec.name_off]))
		if !is_dir && (!type_ok(dfd, cname, rec.objtype) || !ext_ok(name, false)) { continue }
		if !is_dir && !g_cfg.full_path && !(g_cfg.pat_kind == .Glob && contains_b(g_cfg.pattern, '/')) && !pattern_match(w, root, name, name) { continue }
		// child_rel scratch = task.rel + "/" + name (or name at root)
		non_zero_resize(&w.rel_scratch, rel_base)
		append(&w.rel_scratch, ..name)
		child_rel := w.rel_scratch[:]
		if chain != nil {
			if eval_ignore(chain, child_rel, name, is_dir, w) { continue }
		}
		if len(g_cfg.exclude_rules) > 0 {
			if eval_excludes(child_rel, name, is_dir) { continue }
		}
		if pattern_match(w, root, child_rel, name) && type_ok(dfd, cname, rec.objtype) && ext_ok(name, is_dir) {
			emit_entry(w, name, is_dir)
		}
		if is_dir && (!g_cfg.has_max_depth || entry_depth < g_cfg.max_depth) {
			child_fd := try_child_fd(c.int(dfd), cname)
			sub := Task{
				rel      = worker_clone_rel(w, child_rel),
				depth    = entry_depth,
				ignore   = chain,
				root_idx = task.root_idx,
				fd       = child_fd,
				in_git   = dir_in_git,
			}
			append(&w.sub_tasks, sub)
		}
	}
}

// ---------- parallel queue ----------
worker_loop :: proc(w: ^Worker) {
	_ = set_qos_self(0x19, 0)
	raw_buf: [32768]u8 = ---
	w.raw_buf = raw_buf[:]
	defer w.raw_buf = nil
	stack: [dynamic]Task
	reserve(&stack, 128)
	active_held := false
	nt := g_nthreads
	if nt < 1 { nt = 1 }
	for {
		if len(stack) == 0 && active_held {
			sync.lock(&g_shared.mutex)
			g_shared.active -= 1
			active_held = false
			if sync.atomic_load_explicit(&g_shared.waiting, .Relaxed) > 0 {
				sync.broadcast(&g_shared.cond)
			}
			sync.unlock(&g_shared.mutex)
		}
		task: Task
		if len(stack) > 0 {
			if len(stack) >= 4 &&
			   sync.atomic_load_explicit(&g_shared.waiting, .Relaxed) > 0 &&
			   sync.atomic_load_explicit(&g_shared.queue_len, .Relaxed) == 0 {
				half := len(stack) / 2
				sync.lock(&g_shared.mutex)
				for i in 0 ..< half { append(&g_shared.queue, stack[i]) }
				sync.atomic_store_explicit(&g_shared.queue_len, len(g_shared.queue), .Relaxed)
				for i in 0 ..< len(stack) - half { stack[i] = stack[half + i] }
				non_zero_resize(&stack, len(stack) - half)
				sync.broadcast(&g_shared.cond)
				sync.unlock(&g_shared.mutex)
			}
			task = pop(&stack)
		} else {
			sync.lock(&g_shared.mutex)
			sync.atomic_add_explicit(&g_shared.waiting, 1, .Relaxed)
			for len(g_shared.queue) == 0 && g_shared.active > 0 {
				sync.wait(&g_shared.cond, &g_shared.mutex)
			}
			sync.atomic_add_explicit(&g_shared.waiting, -1, .Relaxed)
			if len(g_shared.queue) == 0 && g_shared.active == 0 {
				sync.unlock(&g_shared.mutex)
				break
			}
			if len(g_shared.queue) == 0 {
				sync.unlock(&g_shared.mutex)
				continue
			}
			batch := 1
			if len(g_shared.queue) > nt {
				batch = 4
				if batch > len(g_shared.queue) { batch = len(g_shared.queue) }
			}
			task = pop(&g_shared.queue)
			for b in 1 ..< batch {
				append(&stack, pop(&g_shared.queue))
			}
			sync.atomic_store_explicit(&g_shared.queue_len, len(g_shared.queue), .Relaxed)
			g_shared.active += 1
			active_held = true
			sync.unlock(&g_shared.mutex)
		}
		clear(&w.sub_tasks)
		process_dir(w, task)
		if len(w.sub_tasks) > 0 {
			need := nt * 8
			spill := sync.atomic_load_explicit(&g_shared.waiting, .Relaxed) > 0 || sync.atomic_load_explicit(&g_shared.queue_len, .Relaxed) < need
			if spill && len(w.sub_tasks) > 1 {
				local_last := w.sub_tasks[len(w.sub_tasks) - 1]
				sync.lock(&g_shared.mutex)
				for i in 0 ..< len(w.sub_tasks) - 1 { append(&g_shared.queue, w.sub_tasks[i]) }
				sync.atomic_store_explicit(&g_shared.queue_len, len(g_shared.queue), .Relaxed)
				if sync.atomic_load_explicit(&g_shared.waiting, .Relaxed) > 0 {
					sync.broadcast(&g_shared.cond)
				}
				sync.unlock(&g_shared.mutex)
				append(&stack, local_last)
			} else {
				for i in 0 ..< len(w.sub_tasks) { append(&stack, w.sub_tasks[i]) }
			}
		}
	}
	flush_worker(w)
}
worker_main :: proc(t: ^thread.Thread) {
	w := cast(^Worker)t.data
	init_worker(w)
	worker_loop(w)
}
run_single :: proc() {
	w := new(Worker)
	init_worker(w)
	raw_buf: [32768]u8 = ---
	w.raw_buf = raw_buf[:]
	defer w.raw_buf = nil
	stack: [dynamic]Task
	reserve(&stack, 128)
	for i in 0 ..< len(g_cfg.roots) {
		append(&stack, Task{rel = "", depth = 0, ignore = g_cfg.roots[i].chain, root_idx = i, fd = -1, in_git = g_cfg.roots[i].in_git})
	}
	for len(stack) > 0 {
		task := pop(&stack)
		clear(&w.sub_tasks)
		process_dir(w, task)
		for i in 0 ..< len(w.sub_tasks) { append(&stack, w.sub_tasks[i]) }
	}
	flush_worker(w)
}
run_multi :: proc(nthreads: int) {
	g_multi = true
	g_nthreads = nthreads
	reserve(&g_shared.queue, 1024)
	for i in 0 ..< len(g_cfg.roots) {
		append(&g_shared.queue, Task{rel = "", depth = 0, ignore = g_cfg.roots[i].chain, root_idx = i, fd = -1, in_git = g_cfg.roots[i].in_git})
	}
	sync.atomic_store_explicit(&g_shared.queue_len, len(g_shared.queue), .Relaxed)
	workers := make([]Worker, nthreads)
	threads: [dynamic]^thread.Thread
	reserve(&threads, nthreads - 1)
	for i in 1 ..< nthreads {
		t := thread.create(worker_main)
		t.data = rawptr(&workers[i])
		append(&threads, t)
		thread.start(t)
	}
	init_worker(&workers[0])
	worker_loop(&workers[0])
	for i in 0 ..< len(threads) {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
}
resolve_threads :: proc() -> int {
	if g_cfg.threads == 1 { return 1 }
	n := g_cfg.threads
	if n == 0 {
		ncpu := int(sys_sysconf(_SC_NPROCESSORS_ONLN))
		if ncpu < 1 { ncpu = 1 }
		n = ncpu
		if n > 10 { n = 10 }
	}
	if n < 1 { n = 1 }
	return n
}

// ---------- argument parsing ----------
arg_fail :: proc(msg: string) -> ! {
	err_write(msg)
	os.exit(2)
}
arg_next_val :: proc(cur: string, has_eq: bool, args: []string, idx: ^int) -> (string, bool) {
	if has_eq { return cur, true }
	if idx^ < len(args) { v := args[idx^]; idx^ += 1; return v, true }
	return "", false
}
parse_uint_arg :: proc(v: string) -> (n: int, ok: bool) {
	b := bytes_of(v)
	if len(b) == 0 { return 0, false }
	n = 0
	for i in 0 ..< len(b) {
		if !is_digit_ascii(b[i]) { return 0, false }
		n = n * 10 + int(b[i] - '0')
	}
	return n, true
}
apply_extension :: proc(v: string) {
	b := bytes_of(v)
	for len(b) > 0 && b[0] == '.' { b = b[1:] }
	append(&g_cfg.extensions, lower_clone(b))
}
apply_type :: proc(v: string) {
	s := v
	if s == "f" || s == "file" {
		g_cfg.type_mask |= 1
	} else if s == "d" || s == "directory" || s == "dir" {
		g_cfg.type_mask |= 2
	} else if s == "l" || s == "symlink" {
		g_cfg.type_mask |= 4
	} else if s == "x" || s == "executable" {
		g_cfg.type_mask |= 8
	} else if s == "e" || s == "empty" {
		g_cfg.type_mask |= 16
	} else {
		arg_fail("ofd: unknown file type\n")
	}
}
parse_args :: proc() -> bool {
	g_cfg.ci_explicit = -1
	g_cfg.rx_start = -1
	args := os.args
	pos: [dynamic]string
	excludes_raw: [dynamic]string
	end_flags := false
	i := 1
	for i < len(args) {
		a := args[i]
		i += 1
		if end_flags { append(&pos, a); continue }
		if a == "--" { end_flags = true; continue }
		if len(a) >= 2 && a[0] == '-' && a[1] == '-' {
			name := a
			val := ""
			has_eq := false
			for k in 2 ..< len(a) {
				if a[k] == '=' { name = a[:k]; val = a[k + 1:]; has_eq = true; break }
			}
			switch name {
			case "--hidden": g_cfg.hidden = true
			case "--no-ignore": g_cfg.no_ignore = true
			case "--unrestricted": g_cfg.hidden = true; g_cfg.no_ignore = true
			case "--full-path": g_cfg.full_path = true
			case "--glob": g_cfg.glob_mode = true
			case "--fixed-strings": g_cfg.fixed_strings = true
			case "--ignore-case": g_cfg.ci_explicit = 1
			case "--case-sensitive": g_cfg.ci_explicit = 0
			case "--extension":
				ext_v, ext_okv := arg_next_val(val, has_eq, args, &i)
				if !ext_okv { arg_fail("ofd: option requires a value\n") }
				apply_extension(ext_v)
			case "--type":
				type_v, type_okv := arg_next_val(val, has_eq, args, &i)
				if !type_okv { arg_fail("ofd: option requires a value\n") }
				apply_type(type_v)
			case "--threads":
				threads_v, threads_ok := arg_next_val(val, has_eq, args, &i)
				if !threads_ok { arg_fail("ofd: option requires a value\n") }
				threads_n, threads_nok := parse_uint_arg(threads_v)
				if !threads_nok { arg_fail("ofd: invalid thread count\n") }
				g_cfg.threads = threads_n
			case "--max-depth":
				depth_v, depth_ok := arg_next_val(val, has_eq, args, &i)
				if !depth_ok { arg_fail("ofd: option requires a value\n") }
				depth_n, depth_nok := parse_uint_arg(depth_v)
				if !depth_nok { arg_fail("ofd: invalid max depth\n") }
				g_cfg.max_depth = depth_n
				g_cfg.has_max_depth = true
			case "--exclude":
				excl_v, excl_ok := arg_next_val(val, has_eq, args, &i)
				if !excl_ok { arg_fail("ofd: option requires a value\n") }
				append(&excludes_raw, excl_v)
			case "--help": write_all_stdout(bytes_of(USAGE)); os.exit(0)
			case "--version": write_all_stdout([]u8{'o', 'f', 'd', ' ', '0', '.', '1', '.', '0', '\n'}); os.exit(0)
			case: arg_fail("ofd: unknown option\n")
			}
			continue
		}
		if len(a) >= 1 && a[0] == '-' && a != "-" {
			j := 1
			for j < len(a) {
				ch := a[j]
				j += 1
				switch ch {
				case 'H': g_cfg.hidden = true
				case 'I': g_cfg.no_ignore = true
				case 'u': g_cfg.hidden = true; g_cfg.no_ignore = true
				case 'g': g_cfg.glob_mode = true
				case 'F': g_cfg.fixed_strings = true
				case 'p': g_cfg.full_path = true
				case 'i': g_cfg.ci_explicit = 1
				case 's': g_cfg.ci_explicit = 0
				case 'h': write_all_stdout(bytes_of(USAGE)); os.exit(0)
				case 'V': write_all_stdout([]u8{'o', 'f', 'd', ' ', '0', '.', '1', '.', '0', '\n'}); os.exit(0)
				case 'e', 't', 'j', 'd', 'E':
					v := ""
					if j < len(a) {
						v = a[j:]
						j = len(a)
					} else if i < len(args) {
						v = args[i]
						i += 1
					} else {
						arg_fail("ofd: option requires a value\n")
					}
					switch ch {
					case 'e': apply_extension(v)
					case 't': apply_type(v)
					case 'j':
						jn, jok := parse_uint_arg(v)
						if !jok { arg_fail("ofd: invalid thread count\n") }
						g_cfg.threads = jn
					case 'd':
						dn, dok := parse_uint_arg(v)
						if !dok { arg_fail("ofd: invalid max depth\n") }
						g_cfg.max_depth = dn
						g_cfg.has_max_depth = true
					case 'E': append(&excludes_raw, v)
					}
				case: arg_fail("ofd: unknown option\n")
				}
			}
			continue
		}
		append(&pos, a)
	}
	// positional semantics (fd-compatible)
	pattern := ""
	if len(pos) >= 1 { pattern = pos[0] }
	g_cfg.pattern = bytes_of(pattern)
	if len(pos) >= 2 {
		g_cfg.explicit_root = true
		for k in 1 ..< len(pos) {
			r := pos[k]
			disp := r
			for len(disp) > 1 && disp[len(disp) - 1] == '/' { disp = disp[:len(disp) - 1] }
			if disp == "/" { disp = "" }
			append(&g_cfg.roots, Root_Info{fs = r, display = disp})
		}
	} else {
		append(&g_cfg.roots, Root_Info{fs = ".", display = ""})
	}
	// case resolution: smart-case unless -i/-s
	if g_cfg.ci_explicit >= 0 {
		g_cfg.pattern_ci = g_cfg.ci_explicit == 1
	} else {
		has_upper := false
		for k in 0 ..< len(g_cfg.pattern) { if is_upper_ascii(g_cfg.pattern[k]) { has_upper = true; break } }
		g_cfg.pattern_ci = !has_upper
	}
	// compile pattern
	if len(g_cfg.pattern) == 0 {
		g_cfg.pat_kind = .Empty
	} else if g_cfg.glob_mode {
		if contains_b(g_cfg.pattern, '/') && !g_cfg.full_path {
			err_write("ofd: the search pattern contains a path-separation character; use -p/--full-path or omit the path\n")
			os.exit(1)
		}
		if !glob_valid(g_cfg.pattern) {
			err_write("ofd: invalid glob pattern\n")
			os.exit(1)
		}
		g_cfg.pat_kind = .Glob
	} else if g_cfg.fixed_strings {
		g_cfg.pat_kind = .Literal
	} else {
		has_meta := false
		for k in 0 ..< len(g_cfg.pattern) {
			switch g_cfg.pattern[k] {
			case '.', '[', ']', '*', '+', '?', '(', ')', '{', '}', '|', '^', '$', '\\': has_meta = true
			}
		}
		if has_meta {
			g_cfg.pat_kind = .Regex
			st, cl, start, ok := rx_compile(g_cfg.pattern, g_cfg.pattern_ci)
			if !ok {
				err_write("ofd: invalid regex pattern\n")
				os.exit(1)
			}
			g_cfg.rx_states = st
			g_cfg.rx_classes = cl
			g_cfg.rx_start = start
		} else {
			g_cfg.pat_kind = .Literal
		}
	}
	if g_cfg.pat_kind == .Literal && g_cfg.pattern_ci {
		g_cfg.pattern_lower = lower_clone(g_cfg.pattern)
	}
	// exclude rules (root-level)
	if len(excludes_raw) > 0 {
		rules: [dynamic]Ignore_Rule
		for k in 0 ..< len(excludes_raw) {
			if r, ok := make_rule(bytes_of(excludes_raw[k])); ok { append(&rules, r) }
		}
		g_cfg.exclude_rules = rules[:]
	}
	// parent ignore chains per root
	if !g_cfg.no_ignore {
		for k in 0 ..< len(g_cfg.roots) {
			chain, in_git := build_root_chain(g_cfg.roots[k].fs)
			g_cfg.roots[k].chain = chain
			g_cfg.roots[k].in_git = in_git
		}
	}
	return true
}

validate_roots :: proc() {
	buf: [dynamic]u8
	defer delete(buf)
	for k in 0 ..< len(g_cfg.roots) {
		clear(&buf)
		append(&buf, ..bytes_of(g_cfg.roots[k].fs))
		append(&buf, u8(0))
		fd := sys_open(transmute(cstring)(rawptr(&buf[0])), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
		if fd < 0 {
			err_write("ofd: root path does not exist or is not a directory\n")
			os.exit(1)
		}
		sys_close(fd)
	}
}

main :: proc() {
	raise_nofile()
	if !parse_args() { os.exit(2) }
	validate_roots()
	n := resolve_threads()
	if n <= 1 {
		run_single()
	} else {
		run_multi(n)
	}
	if sync.atomic_load_explicit(&g_had_error, .Relaxed) != 0 { os.exit(1) }
}









