// Role: jq-subset filter parser (AST) and general evaluator.
// Wiring: main.odin parses the filter once, then runs eval or a fused plan.
package main

import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

Op :: enum {
	Path, Literal, Pipe, Length, Select, Group_By, Map, Object, Array,
	Eq, Ne, Lt, Le, Gt, Ge, Add, Sub, Mul, Div, And, Or, Update, Neg, Not,
}

Step :: struct {
	is_index:   bool,
	is_iterate: bool,
	index:      int,
	name:       string,
	key:        string, // quoted name
}

Node :: struct {
	op:    Op,
	a, b:  ^Node,
	steps: [dynamic]Step, // Path
	lit:   Value, // scalar Literal
	keys:  [dynamic]string, // Object, quoted
	list:  [dynamic]^Node, // Object values or Array elements
}

// Recoverable per-record runtime error: evaluators set this instead of
// exiting, and the streaming caller reports it and continues.
g_eval_err: string
g_eval_failed: bool

eval_error :: proc(parts: ..string) {
	if !g_eval_failed {
		g_eval_failed = true
		g_eval_err = strings.concatenate(parts, context.temp_allocator)
	}
}

// === Section: Filter parser (p_) ===

Parser :: struct {
	src:    string,
	pos:    int,
	failed: bool,
}

p_ws :: proc(p: ^Parser) {
	for p.pos < len(p.src) {
		switch p.src[p.pos] {
		case ' ', '\t', '\n', '\r': p.pos += 1
		case '#':
			for p.pos < len(p.src) && p.src[p.pos] != '\n' {
				p.pos += 1
			}
		case: return
		}
	}
}

is_ident :: proc(c: u8) -> bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

p_eat :: proc(p: ^Parser, tok: string) -> bool {
	p_ws(p)
	if !strings.has_prefix(p.src[p.pos:], tok) {
		return false
	}
	end := p.pos + len(tok)
	if is_ident(tok[0]) && end < len(p.src) && is_ident(p.src[end]) {
		return false
	}
	// "|" must not swallow "|="
	if tok == "|" && end < len(p.src) && p.src[end] == '=' {
		return false
	}
	p.pos = end
	return true
}

p_expect :: proc(p: ^Parser, tok: string) {
	if !p_eat(p, tok) {
		p.failed = true
	}
}

p_ident :: proc(p: ^Parser) -> string {
	start := p.pos
	if start < len(p.src) && !(p.src[start] >= '0' && p.src[start] <= '9') {
		for p.pos < len(p.src) && is_ident(p.src[p.pos]) {
			p.pos += 1
		}
	}
	return p.src[start:p.pos]
}

// Returns the quoted literal at the cursor.
p_string :: proc(p: ^Parser) -> string {
	plain := true
	end, ok := skip_string(transmute([]u8)p.src, p.pos, &plain)
	if !ok {
		p.failed = true
		return `""`
	}
	raw := p.src[p.pos:end]
	p.pos = end
	return raw
}

new_node :: proc(op: Op, a: ^Node = nil, b: ^Node = nil) -> ^Node {
	n := new(Node)
	n.op, n.a, n.b = op, a, b
	return n
}

name_step :: proc(quoted: string) -> Step {
	name := strings.clone(decode_string(quoted))
	return Step{name = name, key = encode_string(name, context.allocator)}
}

parse_filter :: proc(src: string) -> (^Node, bool) {
	p := Parser{src = src}
	n := p_pipe(&p)
	p_ws(&p)
	return n, !p.failed && p.pos == len(p.src)
}

p_pipe :: proc(p: ^Parser) -> ^Node {
	n := p_assign(p)
	if !p.failed && p_eat(p, "|") {
		return new_node(.Pipe, n, p_pipe(p))
	}
	return n
}

p_assign :: proc(p: ^Parser) -> ^Node {
	n := p_binary(p, 0)
	if p_eat(p, "|=") {
		if n.op != .Path {
			p.failed = true
		}
		return new_node(.Update, n, p_binary(p, 0))
	}
	return n
}

p_binary :: proc(p: ^Parser, level: int) -> ^Node {
	Entry :: struct {
		tok:   string,
		op:    Op,
		level: int,
	}
	@(static, rodata) table := [?]Entry{
		{"or", .Or, 0}, {"and", .And, 1},
		{"==", .Eq, 2}, {"!=", .Ne, 2}, {"<=", .Le, 2}, {">=", .Ge, 2}, {"<", .Lt, 2}, {">", .Gt, 2},
		{"+", .Add, 3}, {"-", .Sub, 3}, {"*", .Mul, 4}, {"/", .Div, 4},
	}
	if level > 4 {
		return p_primary(p)
	}
	n := p_binary(p, level + 1)
	outer: for !p.failed {
		for e in table {
			if e.level == level && p_eat(p, e.tok) {
				n = new_node(e.op, n, p_binary(p, level + 1))
				continue outer
			}
		}
		break
	}
	return n
}

p_path :: proc(p: ^Parser) -> ^Node {
	n := new_node(.Path)
	// cursor is just past the leading '.'
	dot := true
	for p.pos <= len(p.src) && !p.failed {
		if dot && p.pos < len(p.src) && p.src[p.pos] == '"' {
			append(&n.steps, name_step(p_string(p)))
		} else if dot && p.pos < len(p.src) && is_ident(p.src[p.pos]) {
			id := p_ident(p)
			if id == "" {
				p.failed = true
				break
			}
			append(&n.steps, name_step(encode_string(id)))
		} else if p.pos < len(p.src) && p.src[p.pos] == '[' {
			p.pos += 1
			p_ws(p)
			if p.pos < len(p.src) && p.src[p.pos] == ']' {
				append(&n.steps, Step{is_iterate = true})
				p.pos += 1
				continue
			}
			if p.pos < len(p.src) && p.src[p.pos] == '"' {
				append(&n.steps, name_step(p_string(p)))
			} else {
				start := p.pos
				if p.pos < len(p.src) && p.src[p.pos] == '-' {
					p.pos += 1
				}
				for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
					p.pos += 1
				}
				idx, ok := strconv.parse_int(p.src[start:p.pos], 10)
				if !ok {
					p.failed = true
				}
				append(&n.steps, Step{is_index = true, index = idx})
			}
			p_expect(p, "]")
		}
		dot = false
		if p.pos < len(p.src) && p.src[p.pos] == '.' {
			p.pos += 1
			dot = true
			if p.pos >= len(p.src) {
				p.failed = true
				break
			}
		} else if !(p.pos < len(p.src) && p.src[p.pos] == '[') {
			break
		}
	}
	return n
}

p_primary :: proc(p: ^Parser) -> ^Node {
	p_ws(p)
	if p.pos >= len(p.src) {
		p.failed = true
		return new_node(.Path)
	}
	c := p.src[p.pos]
	switch {
	case c == '.':
		p.pos += 1
		return p_path(p)
	case c == '(':
		p.pos += 1
		n := p_pipe(p)
		p_expect(p, ")")
		return n
	case c == '"':
		n := new_node(.Literal)
		n.lit = Value{kind = .String, raw = p_string(p)}
		return n
	case c == '-' && !(p.pos + 1 < len(p.src) && p.src[p.pos + 1] >= '0' && p.src[p.pos + 1] <= '9'):
		p.pos += 1
		return new_node(.Neg, p_primary(p))
	case c == '-' || (c >= '0' && c <= '9'):
		canonical := true
		end, ok := skip_number(transmute([]u8)p.src, p.pos, &canonical)
		s := p.src[p.pos:end]
		p.pos = end
		p.failed = p.failed || !ok
		n := new_node(.Literal)
		v, _ := strconv.parse_f64(s)
		n.lit = Value{kind = .Number, num = v, raw = s}
		return n
	case c == '[':
		p.pos += 1
		n := new_node(.Array)
		if !p_eat(p, "]") {
			for !p.failed {
				append(&n.list, p_pipe(p))
				if !p_eat(p, ",") {
					break
				}
			}
			p_expect(p, "]")
		}
		return n
	case c == '{':
		p.pos += 1
		return p_object(p)
	}
	switch p_ident(p) {
	case "true":
		n := new_node(.Literal)
		n.lit = Value{kind = .True}
		return n
	case "false":
		n := new_node(.Literal)
		n.lit = Value{kind = .False}
		return n
	case "null":
		return new_node(.Literal)
	case "length":
		return new_node(.Length)
	case "not":
		return new_node(.Not)
	case "select":
		return p_call(p, .Select)
	case "group_by":
		return p_call(p, .Group_By)
	case "map":
		return p_call(p, .Map)
	}
	p.failed = true
	return new_node(.Path)
}

p_call :: proc(p: ^Parser, op: Op) -> ^Node {
	p_expect(p, "(")
	n := new_node(op, p_pipe(p))
	p_expect(p, ")")
	return n
}

p_object :: proc(p: ^Parser) -> ^Node {
	n := new_node(.Object)
	if p_eat(p, "}") {
		return n
	}
	for !p.failed {
		p_ws(p)
		quoted: string
		if p.pos < len(p.src) && p.src[p.pos] == '"' {
			quoted = p_string(p)
		} else {
			id := p_ident(p)
			if id == "" {
				p.failed = true
				break
			}
			quoted = encode_string(id)
		}
		step := name_step(quoted)
		append(&n.keys, step.key)
		if p_eat(p, ":") {
			append(&n.list, p_pipe(p))
		} else {
			path := new_node(.Path)
			append(&path.steps, step)
			append(&n.list, path)
		}
		if !p_eat(p, ",") {
			break
		}
	}
	p_expect(p, "}")
	return n
}

// === Section: Evaluator (eval) ===

kind_name :: proc(k: Kind) -> string {
	switch k {
	case .Null: return "null"
	case .False, .True: return "boolean"
	case .Number: return "number"
	case .String: return "string"
	case .Array: return "array"
	case .Object: return "object"
	}
	return ""
}

get_step :: proc(v: Value, s: Step) -> Value {
	if v.kind == .Null {
		return {}
	}
	if s.is_index && v.kind == .Array {
		i := s.index < 0 ? s.index + int(v.len) : s.index
		return i >= 0 && i < int(v.len) ? items(v)[i] : Value{}
	}
	if !s.is_index && v.kind == .Object {
		for &m in fields(v) {
			if m.key == s.key || decode_string(m.key) == s.name {
				return m.val
			}
		}
		return {}
	}
	eval_error("Cannot index ", kind_name(v.kind), s.is_index ? " with number" : " with string")
	return {}
}

truthy :: proc(v: Value) -> bool {
	return v.kind != .Null && v.kind != .False
}

sorted_fields :: proc(v: Value) -> []Member {
	out := slice.clone(fields(v), context.temp_allocator)
	slice.sort_by(out, proc(a, b: Member) -> bool {
		return decode_string(a.key) < decode_string(b.key)
	})
	return out
}

// jq total order.
compare :: proc(a, b: Value) -> int {
	if a.kind != b.kind {
		return int(a.kind) - int(b.kind)
	}
	switch a.kind {
	case .Null, .False, .True:
		return 0
	case .Number:
		return a.num < b.num ? -1 : a.num > b.num ? 1 : 0
	case .String:
		return strings.compare(decode_string(a.raw), decode_string(b.raw))
	case .Array:
		x, y := items(a), items(b)
		for i in 0 ..< min(len(x), len(y)) {
			if c := compare(x[i], y[i]); c != 0 {
				return c
			}
		}
		return len(x) - len(y)
	case .Object:
		x, y := sorted_fields(a), sorted_fields(b)
		for i in 0 ..< min(len(x), len(y)) {
			if c := strings.compare(decode_string(x[i].key), decode_string(y[i].key)); c != 0 {
				return c
			}
		}
		if len(x) != len(y) {
			return len(x) - len(y)
		}
		for i in 0 ..< len(x) {
			if c := compare(x[i].val, y[i].val); c != 0 {
				return c
			}
		}
	}
	return 0
}

arithmetic :: proc(op: Op, a, b: Value) -> Value {
	if a.kind == .Number && b.kind == .Number {
		#partial switch op {
		case .Add: return number(a.num + b.num)
		case .Sub: return number(a.num - b.num)
		case .Mul: return number(a.num * b.num)
		case .Div:
			if b.num == 0 {
				eval_error("number cannot be divided by zero")
				return {}
			}
			return number(a.num / b.num)
		}
	}
	if op == .Add {
		if a.kind == .Null {
			return b
		}
		if b.kind == .Null {
			return a
		}
		if a.kind == b.kind {
			#partial switch a.kind {
			case .String:
				s := strings.concatenate({decode_string(a.raw), decode_string(b.raw)}, context.temp_allocator)
				return Value{kind = .String, raw = encode_string(s)}
			case .Array:
				base := len(scratch_vals)
				append(&scratch_vals, ..items(a))
				append(&scratch_vals, ..items(b))
				out := make_array(scratch_vals[base:])
				resize(&scratch_vals, base)
				return out
			case .Object:
				base := len(scratch_mems)
				for i in 0 ..< int(a.len) {
					m := mems[int(a.off) + i]
					put_member(base, m.key, m.val)
				}
				for i in 0 ..< int(b.len) {
					m := mems[int(b.off) + i]
					put_member(base, m.key, m.val)
				}
				out := make_object(scratch_mems[base:])
				resize(&scratch_mems, base)
				return out
			}
		}
	}
	eval_error(kind_name(a.kind), " and ", kind_name(b.kind), " cannot be combined")
	return {}
}

update :: proc(v: Value, steps: []Step, rhs: ^Node) -> Value {
	if len(steps) == 0 {
		out, _ := eval(rhs, v)
		return out
	}
	s := steps[0]
	old := get_step(v, s)
	remove := false
	child: Value
	if len(steps) == 1 {
		ok: bool
		child, ok = eval(rhs, old)
		remove = !ok
	} else {
		child = update(old, steps[1:], rhs)
	}

	if s.is_index {
		base := len(scratch_vals)
		defer resize(&scratch_vals, base)
		if v.kind == .Array {
			append(&scratch_vals, ..items(v))
		}
		i := s.index < 0 ? s.index + len(scratch_vals) - base : s.index
		if i < 0 {
			eval_error("Out of bounds negative array index")
			return {}
		}
		if i >= len(scratch_vals) - base {
			if remove {
				return make_array(scratch_vals[base:])
			}
			resize(&scratch_vals, base + i + 1)
		}
		scratch_vals[base + i] = child
		if remove {
			ordered_remove(&scratch_vals, base + i)
		}
		return make_array(scratch_vals[base:])
	}

	base := len(scratch_mems)
	defer resize(&scratch_mems, base)
	found := false
	if v.kind == .Object {
		for &m in fields(v) {
			if m.key == s.key || decode_string(m.key) == s.name {
				found = true
				if !remove {
					append(&scratch_mems, Member{m.key, child})
				}
			} else {
				append(&scratch_mems, m)
			}
		}
	}
	if !found && !remove {
		append(&scratch_mems, Member{s.key, child})
	}
	return make_object(scratch_mems[base:])
}

Keyed :: struct {
	key, val: Value,
}

group_by :: proc(f: ^Node, v: Value) -> Value {
	if v.kind != .Array {
		eval_error("Cannot iterate over ", kind_name(v.kind))
		return {}
	}
	list := make([]Keyed, int(v.len), context.temp_allocator)
	for i in 0 ..< int(v.len) {
		e := vals[int(v.off) + i]
		k, _ := eval(f, e)
		list[i] = {k, e}
	}
	slice.stable_sort_by(list, proc(a, b: Keyed) -> bool {
		return compare(a.key, b.key) < 0
	})
	base := len(scratch_vals)
	defer resize(&scratch_vals, base)
	for i := 0; i < len(list); {
		start := len(scratch_vals)
		j := i
		for ; j < len(list) && compare(list[i].key, list[j].key) == 0; j += 1 {
			append(&scratch_vals, list[j].val)
		}
		group := make_array(scratch_vals[start:])
		resize(&scratch_vals, start)
		append(&scratch_vals, group)
		i = j
	}
	return make_array(scratch_vals[base:])
}

// The subset has no multi-output operators: a filter yields one value or none (ok = false).
eval :: proc(n: ^Node, input: Value) -> (out: Value, ok: bool) {
	switch n.op {
	case .Path:
		v := input
		for s in n.steps {
			if s.is_iterate {
				if v.kind == .Array && v.len > 0 {
					v = items(v)[0]
				} else if v.kind == .Object && v.len > 0 {
					v = fields(v)[0].val
				} else if v.kind == .Array || v.kind == .Object {
					return {}, false
				} else {
					eval_error("Cannot iterate over ", kind_name(v.kind))
					return {}, false
				}
			} else {
				v = get_step(v, s)
			}
		}
		return v, true
	case .Neg:
		v := eval(n.a, input) or_return
		if v.kind == .Number {
			return number(v.num == 0 ? 0 : -v.num), true
		}
		eval_error(kind_name(v.kind), " cannot be negated")
		return {}, false
	case .Not:
		return boolean(!truthy(input)), true
	case .Literal:
		return n.lit, true
	case .Pipe:
		v := eval(n.a, input) or_return
		return eval(n.b, v)
	case .Length:
		#partial switch input.kind {
		case .Null: return number(0), true
		case .Number:
			return input.num < 0 ? number(math.abs(input.num)) : input, true
		case .String:
			return number(f64(strings.rune_count(decode_string(input.raw)))), true
		case .Array, .Object:
			return number(f64(input.len)), true
		}
		eval_error("boolean has no length")
		return {}, false
	case .Select:
		c := eval(n.a, input) or_return
		return input, truthy(c)
	case .Group_By:
		return group_by(n.a, input), true
	case .Map:
		if input.kind != .Array && input.kind != .Object {
			eval_error("Cannot iterate over ", kind_name(input.kind))
			return {}, false
		}
		base := len(scratch_vals)
		defer resize(&scratch_vals, base)
		for i in 0 ..< int(input.len) {
			e := input.kind == .Array ? vals[int(input.off) + i] : mems[int(input.off) + i].val
			if r, rok := eval(n.a, e); rok {
				append(&scratch_vals, r)
			}
		}
		return make_array(scratch_vals[base:]), true
	case .Array:
		base := len(scratch_vals)
		defer resize(&scratch_vals, base)
		for c in n.list {
			if r, rok := eval(c, input); rok {
				append(&scratch_vals, r)
			}
		}
		return make_array(scratch_vals[base:]), true
	case .Object:
		base := len(scratch_mems)
		defer resize(&scratch_mems, base)
		for c, i in n.list {
			r := eval(c, input) or_return
			put_member(base, n.keys[i], r)
		}
		return make_object(scratch_mems[base:]), true
	case .Update:
		if len(n.a.steps) == 0 {
			return eval(n.b, input)
		}
		return update(input, n.a.steps[:], n.b), true
	case .And:
		a := eval(n.a, input) or_return
		if !truthy(a) {
			return boolean(false), true
		}
		b := eval(n.b, input) or_return
		return boolean(truthy(b)), true
	case .Or:
		a := eval(n.a, input) or_return
		if truthy(a) {
			return boolean(true), true
		}
		b := eval(n.b, input) or_return
		return boolean(truthy(b)), true
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
		a := eval(n.a, input) or_return
		b := eval(n.b, input) or_return
		c := compare(a, b)
		#partial switch n.op {
		case .Eq: return boolean(c == 0), true
		case .Ne: return boolean(c != 0), true
		case .Lt: return boolean(c < 0), true
		case .Le: return boolean(c <= 0), true
		case .Gt: return boolean(c > 0), true
		}
		return boolean(c >= 0), true
	case .Add, .Sub, .Mul, .Div:
		a := eval(n.a, input) or_return
		b := eval(n.b, input) or_return
		return arithmetic(n.op, a, b), true
	}
	return {}, false
}

// Multi-output evaluation: appends every output of n on input to out.
// Expands .[] path steps, pipes, and map/array collection; all other
// operators delegate to the single-output evaluator.
eval_all :: proc(n: ^Node, input: Value, out: ^[dynamic]Value) {
	#partial switch n.op {
	case .Pipe:
		tmp: [dynamic]Value
		eval_all(n.a, input, &tmp)
		for v in tmp {
			eval_all(n.b, v, out)
		}
		delete(tmp)
	case .Path:
		cur: [dynamic]Value
		append(&cur, input)
		for s in n.steps {
			next: [dynamic]Value
			for v in cur {
				if s.is_iterate {
					if v.kind == .Array {
						append(&next, ..items(v))
					} else if v.kind == .Object {
						for m in fields(v) {
							append(&next, m.val)
						}
					} else {
						eval_error("Cannot iterate over ", kind_name(v.kind))
						delete(next)
						delete(cur)
						return
					}
				} else {
					append(&next, get_step(v, s))
				}
			}
			delete(cur)
			cur = next
		}
		append(out, ..cur[:])
		delete(cur)
	case .Map:
		if input.kind != .Array && input.kind != .Object {
			eval_error("Cannot iterate over ", kind_name(input.kind))
			return
		}
		base := len(scratch_vals)
		for i in 0 ..< int(input.len) {
			e := input.kind == .Array ? vals[int(input.off) + i] : mems[int(input.off) + i].val
			tmp: [dynamic]Value
			eval_all(n.a, e, &tmp)
			append(&scratch_vals, ..tmp[:])
			delete(tmp)
		}
		arr := make_array(scratch_vals[base:])
		resize(&scratch_vals, base)
		append(out, arr)
	case .Array:
		base := len(scratch_vals)
		for c in n.list {
			tmp: [dynamic]Value
			eval_all(c, input, &tmp)
			append(&scratch_vals, ..tmp[:])
			delete(tmp)
		}
		arr := make_array(scratch_vals[base:])
		resize(&scratch_vals, base)
		append(out, arr)
	case:
		if v, ok := eval(n, input); ok {
			append(out, v)
		}
	}
}
