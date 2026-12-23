package main

import "core:fmt"
import "core:simd"
import "core:time"

// === Arena-Indexed B+Tree (u64 keys & string keys) ===
// Design: flat u32-indexed node arenas, leaf sibling links for fast scan64,
// and inline 8-byte big-endian prefix for string keys to avoid pointer chasing.

ORDER :: 32
HALF  :: ORDER / 2
NONE  :: max(u32)
N_KEYS :: 1_000_000
N_BATCH :: 1_000_000
N_SCANS :: 100_000

// ---------------------------------------------------------------------------
// u64 B+Tree
// ---------------------------------------------------------------------------

U64_Leaf :: struct {
	keys: [ORDER]u64,
	vals: [ORDER]u64,
	next: u32,
	len:  u16,
	_pad: u16,
}

U64_Internal :: struct {
	keys:     [ORDER]u64,
	children: [ORDER + 1]u32,
	is_leaf_child: bool,
	len:      u16,
	_pad:     u8,
}

U64_Tree :: struct {
	leaves:    [dynamic]U64_Leaf,
	internals: [dynamic]U64_Internal,
	root:      u32,
	root_leaf: bool,
	count:     int,
}

u64_tree_init :: proc(t: ^U64_Tree, cap_keys: int) {
	reserve(&t.leaves, cap_keys / HALF + 64)
	reserve(&t.internals, cap_keys / (HALF * HALF) + 64)
	append(&t.leaves, U64_Leaf{next = NONE})
	t.root = 0
	t.root_leaf = true
	t.count = 0
}

u64_tree_destroy :: proc(t: ^U64_Tree) {
	delete(t.leaves)
	delete(t.internals)
}

u64_find_ge :: #force_inline proc "contextless" (keys: []u64, n: int, key: u64) -> int {
	// Branchless binary search (eliminates branch mispredicts inside nodes)
	base := 0
	rem := n
	#no_bounds_check for rem > 1 {
		half := rem >> 1
		if keys[base + half - 1] < key {
			base += half
		}
		rem -= half
	}
	#no_bounds_check if base < n && keys[base] < key {
		base += 1
	}
	return base
}

u64_find_gt :: #force_inline proc "contextless" (keys: []u64, n: int, key: u64) -> int {
	base := 0
	rem := n
	#no_bounds_check for rem > 1 {
		half := rem >> 1
		if keys[base + half - 1] <= key {
			base += half
		}
		rem -= half
	}
	#no_bounds_check if base < n && keys[base] <= key {
		base += 1
	}
	return base
}

u64_descend :: #force_inline proc "contextless" (t: ^U64_Tree, key: u64) -> u32 {
	idx := t.root
	is_leaf := t.root_leaf
	#no_bounds_check for !is_leaf {
		node := &t.internals[idx]
		pos := u64_find_gt(node.keys[:], int(node.len), key)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}
	return idx
}

u64_get :: proc "contextless" (t: ^U64_Tree, key: u64) -> (u64, bool) {
	li := u64_descend(t, key)
	#no_bounds_check leaf := &t.leaves[li]
	pos := u64_find_ge(leaf.keys[:], int(leaf.len), key)
	#no_bounds_check if pos < int(leaf.len) && leaf.keys[pos] == key {
		return leaf.vals[pos], true
	}
	return 0, false
}

u64_insert :: proc(t: ^U64_Tree, key: u64, val: u64) {
	path: [16]u32
	depth := 0
	idx := t.root
	is_leaf := t.root_leaf
	#no_bounds_check for !is_leaf {
		path[depth] = idx
		depth += 1
		node := &t.internals[idx]
		pos := u64_find_gt(node.keys[:], int(node.len), key)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}

	#no_bounds_check leaf := &t.leaves[idx]
	n := int(leaf.len)
	pos := u64_find_ge(leaf.keys[:], n, key)
	#no_bounds_check if pos < n && leaf.keys[pos] == key {
		leaf.vals[pos] = val
		return
	}

	if n < ORDER {
		#no_bounds_check for j := n; j > pos; j -= 1 {
			leaf.keys[j] = leaf.keys[j - 1]
			leaf.vals[j] = leaf.vals[j - 1]
		}
		#no_bounds_check leaf.keys[pos] = key
		#no_bounds_check leaf.vals[pos] = val
		leaf.len = u16(n + 1)
		t.count += 1
		return
	}

	// Split leaf (insert into temp arrays of size ORDER+1)
	tk: [ORDER + 1]u64
	tv: [ORDER + 1]u64
	#no_bounds_check {
		for j := 0; j < pos; j += 1 {
			tk[j] = leaf.keys[j]
			tv[j] = leaf.vals[j]
		}
		tk[pos] = key
		tv[pos] = val
		for j := pos; j < ORDER; j += 1 {
			tk[j + 1] = leaf.keys[j]
			tv[j + 1] = leaf.vals[j]
		}
	}

	new_li := u32(len(t.leaves))
	append(&t.leaves, U64_Leaf{})
	#no_bounds_check {
		left := &t.leaves[idx]
		right := &t.leaves[new_li]
		right.next = left.next
		left.next = new_li
		left_n := HALF
		right_n := (ORDER + 1) - HALF
		for j := 0; j < left_n; j += 1 {
			left.keys[j] = tk[j]
			left.vals[j] = tv[j]
		}
		for j := 0; j < right_n; j += 1 {
			right.keys[j] = tk[HALF + j]
			right.vals[j] = tv[HALF + j]
		}
		left.len = u16(left_n)
		right.len = u16(right_n)
	}
	t.count += 1

	sep_key := tk[HALF]
	right_child := new_li
	child_is_leaf := true

	for depth > 0 {
		depth -= 1
		pi := path[depth]
		#no_bounds_check pnode := &t.internals[pi]
		pn := int(pnode.len)
		ppos := u64_find_gt(pnode.keys[:], pn, sep_key)
		if pn < ORDER {
			#no_bounds_check {
				for j := pn; j > ppos; j -= 1 {
					pnode.keys[j] = pnode.keys[j - 1]
					pnode.children[j + 1] = pnode.children[j]
				}
				pnode.keys[ppos] = sep_key
				pnode.children[ppos + 1] = right_child
			}
			pnode.len = u16(pn + 1)
			return
		}
		ik: [ORDER + 1]u64
		ic: [ORDER + 2]u32
		#no_bounds_check {
			for j := 0; j < ppos; j += 1 {
				ik[j] = pnode.keys[j]
				ic[j] = pnode.children[j]
			}
			ic[ppos] = pnode.children[ppos]
			ik[ppos] = sep_key
			ic[ppos + 1] = right_child
			for j := ppos; j < ORDER; j += 1 {
				ik[j + 1] = pnode.keys[j]
				ic[j + 2] = pnode.children[j + 1]
			}
		}
		new_ii := u32(len(t.internals))
		append(&t.internals, U64_Internal{})
		mid := (ORDER + 1) / 2
		promote := ik[mid]
		#no_bounds_check {
			left := &t.internals[pi]
			right := &t.internals[new_ii]
			right.is_leaf_child = left.is_leaf_child
			for j := 0; j < mid; j += 1 {
				left.keys[j] = ik[j]
				left.children[j] = ic[j]
			}
			left.children[mid] = ic[mid]
			left.len = u16(mid)
			rn := ORDER - mid
			for j := 0; j < rn; j += 1 {
				right.keys[j] = ik[mid + 1 + j]
				right.children[j] = ic[mid + 1 + j]
			}
			right.children[rn] = ic[ORDER + 1]
			right.len = u16(rn)
		}
		sep_key = promote
		right_child = new_ii
		child_is_leaf = false
	}

	new_root := u32(len(t.internals))
	r := U64_Internal {
		is_leaf_child = child_is_leaf,
		len           = 1,
	}
	r.keys[0] = sep_key
	r.children[0] = t.root
	r.children[1] = right_child
	append(&t.internals, r)
	t.root = new_root
	t.root_leaf = false
}

u64_delete :: proc "contextless" (t: ^U64_Tree, key: u64) -> bool {
	li := u64_descend(t, key)
	#no_bounds_check leaf := &t.leaves[li]
	n := int(leaf.len)
	pos := u64_find_ge(leaf.keys[:], n, key)
	#no_bounds_check if pos >= n || leaf.keys[pos] != key {
		return false
	}
	#no_bounds_check for j := pos; j + 1 < n; j += 1 {
		leaf.keys[j] = leaf.keys[j + 1]
		leaf.vals[j] = leaf.vals[j + 1]
	}
	leaf.len = u16(n - 1)
	t.count -= 1
	return true
}

u64_scan64 :: proc "contextless" (t: ^U64_Tree, start: u64) -> u64 {
	li := u64_descend(t, start)
	#no_bounds_check leaf := &t.leaves[li]
	pos := u64_find_ge(leaf.keys[:], int(leaf.len), start)
	sum: u64 = 0
	rem := 64
	#no_bounds_check for rem > 0 {
		n := int(leaf.len)
		take := n - pos
		if take > rem {
			take = rem
		}
		for j := 0; j < take; j += 1 {
			sum += leaf.vals[pos + j]
		}
		rem -= take
		if rem == 0 || leaf.next == NONE {
			break
		}
		li = leaf.next
		leaf = &t.leaves[li]
		pos = 0
	}
	return sum
}

// ---------------------------------------------------------------------------
// String B+Tree (inline 8-byte big-endian prefix + arena offset/len)
// ---------------------------------------------------------------------------

Str_Key :: struct {
	prefix: u64, // big-endian first 8 bytes (zero-padded)
	off:    u32,
	len:    u16,
	_pad:   u16,
}

Str_Leaf :: struct {
	keys: [ORDER]Str_Key,
	vals: [ORDER]u64,
	next: u32,
	len:  u16,
	_pad: u16,
}

Str_Internal :: struct {
	keys:          [ORDER]Str_Key,
	children:      [ORDER + 1]u32,
	is_leaf_child: bool,
	len:           u16,
	_pad:          u8,
}

Str_Tree :: struct {
	leaves:    [dynamic]Str_Leaf,
	internals: [dynamic]Str_Internal,
	arena:     [dynamic]u8,
	root:      u32,
	root_leaf: bool,
	count:     int,
}

str_prefix :: #force_inline proc "contextless" (s: []u8) -> u64 {
	n := len(s)
	if n >= 8 {
		return u64((^u64be)(raw_data(s))^)
	}
	p: u64 = 0
	#no_bounds_check for i := 0; i < n; i += 1 {
		p |= u64(s[i]) << uint((7 - i) * 8)
	}
	return p
}

str_cmp :: #force_inline proc "contextless" (arena: []u8, a: Str_Key, bp: u64, bs: []u8) -> int {
	if a.prefix < bp { return -1 }
	if a.prefix > bp { return 1 }
	al := int(a.len)
	bl := len(bs)
	if al <= 8 && bl <= 8 {
		if al < bl { return -1 }
		if al > bl { return 1 }
		return 0
	}
	min_l := al < bl ? al : bl
	#no_bounds_check for i := 8; i < min_l; i += 1 {
		ca := arena[int(a.off) + i]
		cb := bs[i]
		if ca != cb {
			return int(ca) - int(cb)
		}
	}
	if al < bl { return -1 }
	if al > bl { return 1 }
	return 0
}

str_tree_init :: proc(t: ^Str_Tree, cap_keys: int) {
	reserve(&t.leaves, cap_keys / HALF + 64)
	reserve(&t.internals, cap_keys / (HALF * HALF) + 64)
	reserve(&t.arena, cap_keys * 20)
	append(&t.leaves, Str_Leaf{next = NONE})
	t.root = 0
	t.root_leaf = true
	t.count = 0
}

str_tree_destroy :: proc(t: ^Str_Tree) {
	delete(t.leaves)
	delete(t.internals)
	delete(t.arena)
}

str_find_ge :: #force_inline proc "contextless" (arena: []u8, keys: []Str_Key, n: int, bp: u64, bs: []u8) -> int {
	lo := 0
	hi := n
	#no_bounds_check for lo < hi {
		mid := (lo + hi) >> 1
		if str_cmp(arena, keys[mid], bp, bs) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

str_find_gt :: #force_inline proc "contextless" (arena: []u8, keys: []Str_Key, n: int, bp: u64, bs: []u8) -> int {
	lo := 0
	hi := n
	#no_bounds_check for lo < hi {
		mid := (lo + hi) >> 1
		if str_cmp(arena, keys[mid], bp, bs) <= 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

str_descend :: #force_inline proc "contextless" (t: ^Str_Tree, bp: u64, bs: []u8) -> u32 {
	idx := t.root
	is_leaf := t.root_leaf
	arena := t.arena[:]
	#no_bounds_check for !is_leaf {
		node := &t.internals[idx]
		pos := str_find_gt(arena, node.keys[:], int(node.len), bp, bs)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}
	return idx
}

str_get :: proc "contextless" (t: ^Str_Tree, bs: []u8) -> (u64, bool) {
	bp := str_prefix(bs)
	li := str_descend(t, bp, bs)
	#no_bounds_check leaf := &t.leaves[li]
	arena := t.arena[:]
	pos := str_find_ge(arena, leaf.keys[:], int(leaf.len), bp, bs)
	#no_bounds_check if pos < int(leaf.len) && str_cmp(arena, leaf.keys[pos], bp, bs) == 0 {
		return leaf.vals[pos], true
	}
	return 0, false
}

str_insert :: proc(t: ^Str_Tree, bs: []u8, val: u64) {
	bp := str_prefix(bs)
	path: [16]u32
	depth := 0
	idx := t.root
	is_leaf := t.root_leaf
	arena := t.arena[:]
	#no_bounds_check for !is_leaf {
		path[depth] = idx
		depth += 1
		node := &t.internals[idx]
		pos := str_find_gt(arena, node.keys[:], int(node.len), bp, bs)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}

	#no_bounds_check leaf := &t.leaves[idx]
	n := int(leaf.len)
	pos := str_find_ge(arena, leaf.keys[:], n, bp, bs)
	#no_bounds_check if pos < n && str_cmp(arena, leaf.keys[pos], bp, bs) == 0 {
		leaf.vals[pos] = val
		return
	}

	off := u32(len(t.arena))
	append(&t.arena, ..bs)
	sk := Str_Key{prefix = bp, off = off, len = u16(len(bs))}
	arena = t.arena[:]

	if n < ORDER {
		#no_bounds_check for j := n; j > pos; j -= 1 {
			leaf.keys[j] = leaf.keys[j - 1]
			leaf.vals[j] = leaf.vals[j - 1]
		}
		#no_bounds_check leaf.keys[pos] = sk
		#no_bounds_check leaf.vals[pos] = val
		leaf.len = u16(n + 1)
		t.count += 1
		return
	}

	tk: [ORDER + 1]Str_Key
	tv: [ORDER + 1]u64
	#no_bounds_check {
		for j := 0; j < pos; j += 1 {
			tk[j] = leaf.keys[j]
			tv[j] = leaf.vals[j]
		}
		tk[pos] = sk
		tv[pos] = val
		for j := pos; j < ORDER; j += 1 {
			tk[j + 1] = leaf.keys[j]
			tv[j + 1] = leaf.vals[j]
		}
	}

	new_li := u32(len(t.leaves))
	append(&t.leaves, Str_Leaf{})
	#no_bounds_check {
		left := &t.leaves[idx]
		right := &t.leaves[new_li]
		right.next = left.next
		left.next = new_li
		left_n := HALF
		right_n := (ORDER + 1) - HALF
		for j := 0; j < left_n; j += 1 {
			left.keys[j] = tk[j]
			left.vals[j] = tv[j]
		}
		for j := 0; j < right_n; j += 1 {
			right.keys[j] = tk[HALF + j]
			right.vals[j] = tv[HALF + j]
		}
		left.len = u16(left_n)
		right.len = u16(right_n)
	}
	t.count += 1

	sep := tk[HALF]
	sep_s := arena[int(sep.off) : int(sep.off)+int(sep.len)]
	right_child := new_li
	child_is_leaf := true

	for depth > 0 {
		depth -= 1
		pi := path[depth]
		#no_bounds_check pnode := &t.internals[pi]
		pn := int(pnode.len)
		ppos := str_find_gt(arena, pnode.keys[:], pn, sep.prefix, sep_s)
		if pn < ORDER {
			#no_bounds_check {
				for j := pn; j > ppos; j -= 1 {
					pnode.keys[j] = pnode.keys[j - 1]
					pnode.children[j + 1] = pnode.children[j]
				}
				pnode.keys[ppos] = sep
				pnode.children[ppos + 1] = right_child
			}
			pnode.len = u16(pn + 1)
			return
		}
		ik: [ORDER + 1]Str_Key
		ic: [ORDER + 2]u32
		#no_bounds_check {
			for j := 0; j < ppos; j += 1 {
				ik[j] = pnode.keys[j]
				ic[j] = pnode.children[j]
			}
			ic[ppos] = pnode.children[ppos]
			ik[ppos] = sep
			ic[ppos + 1] = right_child
			for j := ppos; j < ORDER; j += 1 {
				ik[j + 1] = pnode.keys[j]
				ic[j + 2] = pnode.children[j + 1]
			}
		}
		new_ii := u32(len(t.internals))
		append(&t.internals, Str_Internal{})
		mid := (ORDER + 1) / 2
		promote := ik[mid]
		#no_bounds_check {
			left := &t.internals[pi]
			right := &t.internals[new_ii]
			right.is_leaf_child = left.is_leaf_child
			for j := 0; j < mid; j += 1 {
				left.keys[j] = ik[j]
				left.children[j] = ic[j]
			}
			left.children[mid] = ic[mid]
			left.len = u16(mid)
			rn := ORDER - mid
			for j := 0; j < rn; j += 1 {
				right.keys[j] = ik[mid + 1 + j]
				right.children[j] = ic[mid + 1 + j]
			}
			right.children[rn] = ic[ORDER + 1]
			right.len = u16(rn)
		}
		sep = promote
		sep_s = arena[int(sep.off) : int(sep.off)+int(sep.len)]
		right_child = new_ii
		child_is_leaf = false
	}

	new_root := u32(len(t.internals))
	r := Str_Internal {
		is_leaf_child = child_is_leaf,
		len           = 1,
	}
	r.keys[0] = sep
	r.children[0] = t.root
	r.children[1] = right_child
	append(&t.internals, r)
	t.root = new_root
	t.root_leaf = false
}

str_delete :: proc "contextless" (t: ^Str_Tree, bs: []u8) -> bool {
	bp := str_prefix(bs)
	li := str_descend(t, bp, bs)
	#no_bounds_check leaf := &t.leaves[li]
	arena := t.arena[:]
	n := int(leaf.len)
	pos := str_find_ge(arena, leaf.keys[:], n, bp, bs)
	#no_bounds_check if pos >= n || str_cmp(arena, leaf.keys[pos], bp, bs) != 0 {
		return false
	}
	#no_bounds_check for j := pos; j + 1 < n; j += 1 {
		leaf.keys[j] = leaf.keys[j + 1]
		leaf.vals[j] = leaf.vals[j + 1]
	}
	leaf.len = u16(n - 1)
	t.count -= 1
	return true
}

str_scan64 :: proc "contextless" (t: ^Str_Tree, bs: []u8) -> u64 {
	bp := str_prefix(bs)
	li := str_descend(t, bp, bs)
	#no_bounds_check leaf := &t.leaves[li]
	arena := t.arena[:]
	pos := str_find_ge(arena, leaf.keys[:], int(leaf.len), bp, bs)
	sum: u64 = 0
	rem := 64
	#no_bounds_check for rem > 0 {
		n := int(leaf.len)
		take := n - pos
		if take > rem {
			take = rem
		}
		for j := 0; j < take; j += 1 {
			sum += leaf.vals[pos + j]
		}
		rem -= take
		if rem == 0 || leaf.next == NONE {
			break
		}
		li = leaf.next
		leaf = &t.leaves[li]
		pos = 0
	}
	return sum
}

// ---------------------------------------------------------------------------
// Deterministic PRNG & benchmark driver
// ---------------------------------------------------------------------------

splitmix64 :: #force_inline proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9e3779b97f4a7c15
	z := state^
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

hex_encode_u64 :: #force_inline proc "contextless" (dst: []u8, v: u64) {
	HEX := [16]u8{'0','1','2','3','4','5','6','7','8','9','a','b','c','d','e','f'}
	#no_bounds_check for i := 0; i < 16; i += 1 {
		dst[i] = HEX[(v >> uint((15 - i) * 4)) & 0xf]
	}
}

ns_per_op :: proc(start: time.Time, ops: int) -> f64 {
	dt := time.duration_nanoseconds(time.since(start))
	return f64(dt) / f64(ops)
}

main :: proc() {
	_ = simd.u8x16{} // keep import ready for SIMD leaf experiments
	// Generate 1M pseudo-random u64 keys (shuffled even values so odd values are guaranteed misses)
	keys := make([]u64, N_KEYS)
	defer delete(keys)
	rng: u64 = 0x123456789abcdef0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		keys[i] = splitmix64(&rng) & ~u64(1)
	}
	miss_keys := make([]u64, N_KEYS)
	defer delete(miss_keys)
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		miss_keys[i] = keys[i] | 1
	}

	// ---- u64 benchmarks ----
	ut: U64_Tree
	u64_tree_init(&ut, N_KEYS)
	defer u64_tree_destroy(&ut)

	t0 := time.now()
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		u64_insert(&ut, keys[i], u64(i))
	}
	u64_ins := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	hits: u64 = 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		if v, ok := u64_get(&ut, keys[i]); ok {
			hits += v
		}
	}
	u64_hit := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	misses := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		if _, ok := u64_get(&ut, miss_keys[i]); !ok {
			misses += 1
		}
	}
	u64_miss := ns_per_op(t0, N_KEYS)

	// Batch lookup (64-key blocks starting from sampled keys)
	t0 = time.now()
	bsum: u64 = 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 16 {
		for j := 0; j < 16; j += 1 {
			if v, ok := u64_get(&ut, keys[i + j]); ok {
				bsum += v
			}
		}
	}
	u64_batch := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	ssum: u64 = 0
	#no_bounds_check for i := 0; i < N_SCANS; i += 1 {
		ssum += u64_scan64(&ut, keys[i * 10])
	}
	u64_scan := ns_per_op(t0, N_SCANS)

	t0 = time.now()
	dels := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		if u64_delete(&ut, keys[i]) {
			dels += 1
		}
	}
	u64_del := ns_per_op(t0, N_KEYS)

	// ---- string benchmarks (16-byte hex keys) ----
	skeys := make([]u8, N_KEYS * 16)
	smiss := make([]u8, N_KEYS * 16)
	defer delete(skeys)
	defer delete(smiss)
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		hex_encode_u64(skeys[i*16:(i+1)*16], keys[i])
		hex_encode_u64(smiss[i*16:(i+1)*16], miss_keys[i])
	}

	st: Str_Tree
	str_tree_init(&st, N_KEYS)
	defer str_tree_destroy(&st)

	t0 = time.now()
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		str_insert(&st, skeys[i*16:(i+1)*16], u64(i))
	}
	str_ins := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	shits: u64 = 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		if v, ok := str_get(&st, skeys[i*16:(i+1)*16]); ok {
			shits += v
		}
	}
	str_hit := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	smisses := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		if _, ok := str_get(&st, smiss[i*16:(i+1)*16]); !ok {
			smisses += 1
		}
	}
	str_miss := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	sbsum: u64 = 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 16 {
		for j := 0; j < 16; j += 1 {
			if v, ok := str_get(&st, skeys[(i+j)*16:(i+j+1)*16]); ok {
				sbsum += v
			}
		}
	}
	str_batch := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	sssum: u64 = 0
	#no_bounds_check for i := 0; i < N_SCANS; i += 1 {
		sssum += str_scan64(&st, skeys[i*10*16:(i*10+1)*16])
	}
	str_scan := ns_per_op(t0, N_SCANS)

	t0 = time.now()
	sdels := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		if str_delete(&st, skeys[i*16:(i+1)*16]) {
			sdels += 1
		}
	}
	str_del := ns_per_op(t0, N_KEYS)

	fmt.printf("Odin arena B+tree (ORDER=%d, 1M keys)\n", ORDER)
	fmt.printf("  uint64  insert : %7.2f ns/op\n", u64_ins)
	fmt.printf("  uint64  hit    : %7.2f ns/op\n", u64_hit)
	fmt.printf("  uint64  miss   : %7.2f ns/op\n", u64_miss)
	fmt.printf("  uint64  batch  : %7.2f ns/op\n", u64_batch)
	fmt.printf("  uint64  delete : %7.2f ns/op\n", u64_del)
	fmt.printf("  uint64  scan64 : %7.2f ns/op\n", u64_scan)
	fmt.printf("  string  insert : %7.2f ns/op\n", str_ins)
	fmt.printf("  string  hit    : %7.2f ns/op\n", str_hit)
	fmt.printf("  string  miss   : %7.2f ns/op\n", str_miss)
	fmt.printf("  string  batch  : %7.2f ns/op\n", str_batch)
	fmt.printf("  string  delete : %7.2f ns/op\n", str_del)
	fmt.printf("  string  scan64 : %7.2f ns/op\n", str_scan)
	fmt.printf("  [checks] hits=%d misses=%d bsum=%d ssum=%d dels=%d | shits=%d smisses=%d sbsum=%d sssum=%d sdels=%d\n",
		hits, misses, bsum, ssum, dels, shits, smisses, sbsum, sssum, sdels)
}
