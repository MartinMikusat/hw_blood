package main

import "base:intrinsics"
import "core:fmt"
import "core:simd"
import "core:time"

// === Arena-Indexed B+Tree v2 (ORDER=16, SIMD tag scan, branchless search) ===

// Higher fan-out on internal nodes cuts tree depth while keeping 16-byte SIMD leaves
ORDER   :: 32
HALF    :: ORDER / 2
I_ORDER :: 64
I_HALF  :: I_ORDER / 2
NONE    :: max(u32)
N_KEYS  :: 1_000_000
N_SCANS :: 100_000

tag_of_u64 :: #force_inline proc "contextless" (k: u64) -> u8 {
	return u8((k >> 1) ~ (k >> 33) ~ (k >> 49))
}

tag_of_str :: #force_inline proc "contextless" (bp: u64, bs: []u8) -> u8 {
	n := len(bs)
	h := bp ~ u64(n)
	#no_bounds_check if n > 8 {
		h ~= u64(bs[n - 1]) | (u64(bs[n - 2]) << 8) | (u64(bs[n - 3]) << 16) | (u64(bs[n - 4]) << 24)
	}
	return u8((h * 0x9e3779b97f4a7c15) >> 56)
}

// NEON match of a tag byte against ORDER lane tags -> u32 bitmask (1 vector @16, 2 @32)
simd_match_tags :: #force_inline proc "contextless" (tags: ^[ORDER]u8, tag: u8) -> u32 {
	when ORDER <= 16 {
		v := simd.from_array(tags^)
		eq := simd.lanes_eq(v, (#simd[16]u8)(tag))
		w := transmute([2]u64)eq
		if (w[0] | w[1]) == 0 {
			return 0
		}
		lo := (w[0] & 0x0101010101010101) * 0x0102040810204080 >> 56
		hi := (w[1] & 0x0101010101010101) * 0x0102040810204080 >> 56
		return u32(lo | (hi << 8))
	} else {
		lo_arr: [16]u8
		hi_arr: [16]u8
		#no_bounds_check for i := 0; i < 16; i += 1 {
			lo_arr[i] = tags[i]
			hi_arr[i] = tags[16 + i]
		}
		eq_lo := simd.lanes_eq(simd.from_array(lo_arr), (#simd[16]u8)(tag))
		eq_hi := simd.lanes_eq(simd.from_array(hi_arr), (#simd[16]u8)(tag))
		w_lo := transmute([2]u64)eq_lo
		w_hi := transmute([2]u64)eq_hi
		if (w_lo[0] | w_lo[1] | w_hi[0] | w_hi[1]) == 0 {
			return 0
		}
		lo := (w_lo[0] & 0x0101010101010101) * 0x0102040810204080 >> 56
		lo_hi := (w_lo[1] & 0x0101010101010101) * 0x0102040810204080 >> 56
		hi := (w_hi[0] & 0x0101010101010101) * 0x0102040810204080 >> 56
		hi_hi := (w_hi[1] & 0x0101010101010101) * 0x0102040810204080 >> 56
		return u32(lo | (lo_hi << 8) | (hi << 16) | (hi_hi << 24))
	}
}

tag_mask :: #force_inline proc "contextless" (n: int) -> u32 {
	return u32((u64(1) << uint(n)) - 1)
}

// ---------------------------------------------------------------------------
// u64 B+Tree (ORDER=16 + 16-byte SIMD tag line + branchless binary search)
// ---------------------------------------------------------------------------

U64_Leaf :: struct #align(64) {
	tags: [ORDER]u8,  // 16B: single-vector match filter
	next: u32,
	len:  u16,
	_pad: u16,
	keys: [ORDER]u64, // 128B (2 cache lines)
	vals: [ORDER]u64, // 128B (2 cache lines)
}

U64_Internal :: struct #align(64) {
	keys:          [I_ORDER]u64,
	children:      [I_ORDER + 1]u32,
	is_leaf_child: bool,
	len:           u16,
	_pad:          u8,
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
	reserve(&t.internals, cap_keys / (HALF * I_HALF) + 64)
	append(&t.leaves, U64_Leaf{next = NONE})
	t.root = 0
	t.root_leaf = true
	t.count = 0
}

u64_tree_destroy :: proc(t: ^U64_Tree) {
	delete(t.leaves)
	delete(t.internals)
}

// Fully unrolled branchless binary search for n <= 16
u64_find_ge :: #force_inline proc "contextless" (keys: ^[ORDER]u64, n: int, key: u64) -> int {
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

u64_find_gt :: #force_inline proc "contextless" (keys: ^[ORDER]u64, n: int, key: u64) -> int {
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

u64_find_gt_internal :: #force_inline proc "contextless" (keys: ^[I_ORDER]u64, n: int, key: u64) -> int {
	// Fully unrolled branchless search for full internal nodes at any swept I_ORDER
	#no_bounds_check if n == I_ORDER {
		b := 0
		when I_ORDER == 16 {
			if keys[b + 7] <= key { b += 8 }
			if keys[b + 3] <= key { b += 4 }
			if keys[b + 1] <= key { b += 2 }
			if keys[b]     <= key { b += 1 }
		} else when I_ORDER == 32 {
			if keys[b + 15] <= key { b += 16 }
			if keys[b + 7]  <= key { b += 8 }
			if keys[b + 3]  <= key { b += 4 }
			if keys[b + 1]  <= key { b += 2 }
			if keys[b]      <= key { b += 1 }
		} else {
			if keys[b + 31] <= key { b += 32 }
			if keys[b + 15] <= key { b += 16 }
			if keys[b + 7]  <= key { b += 8 }
			if keys[b + 3]  <= key { b += 4 }
			if keys[b + 1]  <= key { b += 2 }
			if keys[b]      <= key { b += 1 }
		}
		return b
	}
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
		pos := u64_find_gt_internal(&node.keys, int(node.len), key)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}
	return idx
}

u64_get :: #force_inline proc "contextless" (t: ^U64_Tree, key: u64) -> (u64, bool) {
	li := u64_descend(t, key)
	#no_bounds_check leaf := &t.leaves[li]
	n := int(leaf.len)
	mask := simd_match_tags(&leaf.tags, tag_of_u64(key)) & tag_mask(n)
	#no_bounds_check for mask != 0 {
		i := int(intrinsics.count_trailing_zeros(mask))
		if leaf.keys[i] == key {
			return leaf.vals[i], true
		}
		mask &= mask - 1
	}
	return 0, false
}

// Fast batched lookup: reuse the previous leaf when the next key falls in its range
u64_batch_get :: #force_inline proc "contextless" (t: ^U64_Tree, keys: []u64) -> u64 {
	sum: u64 = 0
	nkeys := len(keys)
	if nkeys == 0 { return 0 }
	li := u64_descend(t, keys[0])
	#no_bounds_check leaf := &t.leaves[li]
	#no_bounds_check for i := 0; i < nkeys; i += 1 {
		key := keys[i]
		ln := int(leaf.len)
		if ln == 0 || key < leaf.keys[0] || key > leaf.keys[ln - 1] {
			li = u64_descend(t, key)
			leaf = &t.leaves[li]
			ln = int(leaf.len)
		}
		mask := simd_match_tags(&leaf.tags, tag_of_u64(key)) & tag_mask(ln)
		for mask != 0 {
			pos := int(intrinsics.count_trailing_zeros(mask))
			if leaf.keys[pos] == key {
				sum += leaf.vals[pos]
				break
			}
			mask &= mask - 1
		}
	}
	return sum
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
		pos := u64_find_gt_internal(&node.keys, int(node.len), key)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}

	#no_bounds_check leaf := &t.leaves[idx]
	n := int(leaf.len)
	pos := u64_find_ge(&leaf.keys, n, key)
	tag := tag_of_u64(key)
	#no_bounds_check if pos < n && leaf.keys[pos] == key {
		leaf.vals[pos] = val
		return
	}

	if n < ORDER {
		#no_bounds_check for j := n; j > pos; j -= 1 {
			leaf.tags[j] = leaf.tags[j - 1]
			leaf.keys[j] = leaf.keys[j - 1]
			leaf.vals[j] = leaf.vals[j - 1]
		}
		#no_bounds_check {
			leaf.tags[pos] = tag
			leaf.keys[pos] = key
			leaf.vals[pos] = val
		}
		leaf.len = u16(n + 1)
		t.count += 1
		return
	}

	tt: [ORDER + 1]u8
	tk: [ORDER + 1]u64
	tv: [ORDER + 1]u64
	#no_bounds_check {
		for j := 0; j < pos; j += 1 {
			tt[j] = leaf.tags[j]
			tk[j] = leaf.keys[j]
			tv[j] = leaf.vals[j]
		}
		tt[pos] = tag
		tk[pos] = key
		tv[pos] = val
		for j := pos; j < ORDER; j += 1 {
			tt[j + 1] = leaf.tags[j]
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
			left.tags[j] = tt[j]
			left.keys[j] = tk[j]
			left.vals[j] = tv[j]
		}
		for j := 0; j < right_n; j += 1 {
			right.tags[j] = tt[HALF + j]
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
		ppos := u64_find_gt_internal(&pnode.keys, pn, sep_key)
		if pn < I_ORDER {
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
		ik: [I_ORDER + 1]u64
		ic: [I_ORDER + 2]u32
		#no_bounds_check {
			for j := 0; j < ppos; j += 1 {
				ik[j] = pnode.keys[j]
				ic[j] = pnode.children[j]
			}
			ic[ppos] = pnode.children[ppos]
			ik[ppos] = sep_key
			ic[ppos + 1] = right_child
			for j := ppos; j < I_ORDER; j += 1 {
				ik[j + 1] = pnode.keys[j]
				ic[j + 2] = pnode.children[j + 1]
			}
		}
		new_ii := u32(len(t.internals))
		append(&t.internals, U64_Internal{})
		mid := (I_ORDER + 1) / 2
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
			rn := I_ORDER - mid
			for j := 0; j < rn; j += 1 {
				right.keys[j] = ik[mid + 1 + j]
				right.children[j] = ic[mid + 1 + j]
			}
			right.children[rn] = ic[I_ORDER + 1]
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
	pos := u64_find_ge(&leaf.keys, n, key)
	#no_bounds_check if pos >= n || leaf.keys[pos] != key {
		return false
	}
	#no_bounds_check for j := pos; j + 1 < n; j += 1 {
		leaf.tags[j] = leaf.tags[j + 1]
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
	pos := u64_find_ge(&leaf.keys, int(leaf.len), start)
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
// String B+Tree (ORDER=16 + 16-byte SIMD tag line + branchless prefix search)
// ---------------------------------------------------------------------------

Str_Key :: struct {
	prefix: u64,
	off:    u32,
	len:    u16,
	_pad:   u16,
}

Str_Leaf :: struct #align(64) {
	tags:     [ORDER]u8,
	next:     u32,
	len:      u16,
	_pad:     u16,
	prefixes: [ORDER]u64,    // hot SoA prefixes (128B, 2 cache lines!)
	keys:     [ORDER]Str_Key,
	vals:     [ORDER]u64,
}

Str_Internal :: struct #align(64) {
	prefixes:      [I_ORDER]u64,
	keys:          [I_ORDER]Str_Key,
	children:      [I_ORDER + 1]u32,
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
	reserve(&t.internals, cap_keys / (HALF * I_HALF) + 64)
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

// Branchless prefix-first binary search (only touches arena on exact 8-byte prefix tie!)
str_find_ge :: #force_inline proc "contextless" (arena: []u8, prefixes: ^[ORDER]u64, keys: ^[ORDER]Str_Key, n: int, bp: u64, bs: []u8) -> int {
	base := 0
	rem := n
	#no_bounds_check for rem > 1 {
		half := rem >> 1
		mid := base + half - 1
		mp := prefixes[mid]
		if mp < bp || (mp == bp && str_cmp(arena, keys[mid], bp, bs) < 0) {
			base += half
		}
		rem -= half
	}
	#no_bounds_check if base < n {
		mp := prefixes[base]
		if mp < bp || (mp == bp && str_cmp(arena, keys[base], bp, bs) < 0) {
			base += 1
		}
	}
	return base
}

str_find_gt :: #force_inline proc "contextless" (arena: []u8, prefixes: ^[ORDER]u64, keys: ^[ORDER]Str_Key, n: int, bp: u64, bs: []u8) -> int {
	base := 0
	rem := n
	#no_bounds_check for rem > 1 {
		half := rem >> 1
		mid := base + half - 1
		mp := prefixes[mid]
		if mp < bp || (mp == bp && str_cmp(arena, keys[mid], bp, bs) <= 0) {
			base += half
		}
		rem -= half
	}
	#no_bounds_check if base < n {
		mp := prefixes[base]
		if mp < bp || (mp == bp && str_cmp(arena, keys[base], bp, bs) <= 0) {
			base += 1
		}
	}
	return base
}

str_find_gt_internal :: #force_inline proc "contextless" (arena: []u8, prefixes: ^[I_ORDER]u64, keys: ^[I_ORDER]Str_Key, n: int, bp: u64, bs: []u8) -> int {
	// Fully unrolled branchless search for full internal nodes at any swept I_ORDER
	#no_bounds_check if n == I_ORDER {
		b := 0
		mp: u64 = 0
		when I_ORDER == 16 {
			mp = prefixes[b + 7]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 7], bp, bs) <= 0) { b += 8 }
			mp = prefixes[b + 3]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 3], bp, bs) <= 0) { b += 4 }
			mp = prefixes[b + 1]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 1], bp, bs) <= 0) { b += 2 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b], bp, bs) <= 0) { b += 1 }
		} else when I_ORDER == 32 {
			mp = prefixes[b + 15]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 15], bp, bs) <= 0) { b += 16 }
			mp = prefixes[b + 7]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 7], bp, bs) <= 0) { b += 8 }
			mp = prefixes[b + 3]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 3], bp, bs) <= 0) { b += 4 }
			mp = prefixes[b + 1]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 1], bp, bs) <= 0) { b += 2 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b], bp, bs) <= 0) { b += 1 }
		} else {
			mp = prefixes[b + 31]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 31], bp, bs) <= 0) { b += 32 }
			mp = prefixes[b + 15]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 15], bp, bs) <= 0) { b += 16 }
			mp = prefixes[b + 7]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 7], bp, bs) <= 0) { b += 8 }
			mp = prefixes[b + 3]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 3], bp, bs) <= 0) { b += 4 }
			mp = prefixes[b + 1]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b + 1], bp, bs) <= 0) { b += 2 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp(arena, keys[b], bp, bs) <= 0) { b += 1 }
		}
		return b
	}
	base := 0
	rem := n
	#no_bounds_check for rem > 1 {
		half := rem >> 1
		mid := base + half - 1
		mp := prefixes[mid]
		if mp < bp || (mp == bp && str_cmp(arena, keys[mid], bp, bs) <= 0) {
			base += half
		}
		rem -= half
	}
	#no_bounds_check if base < n {
		mp := prefixes[base]
		if mp < bp || (mp == bp && str_cmp(arena, keys[base], bp, bs) <= 0) {
			base += 1
		}
	}
	return base
}

str_descend :: #force_inline proc "contextless" (t: ^Str_Tree, bp: u64, bs: []u8) -> u32 {
	idx := t.root
	is_leaf := t.root_leaf
	arena := t.arena[:]
	#no_bounds_check for !is_leaf {
		node := &t.internals[idx]
		pos := str_find_gt_internal(arena, &node.prefixes, &node.keys, int(node.len), bp, bs)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}
	return idx
}

str_get :: #force_inline proc "contextless" (t: ^Str_Tree, bs: []u8) -> (u64, bool) {
	bp := str_prefix(bs)
	li := str_descend(t, bp, bs)
	#no_bounds_check leaf := &t.leaves[li]
	n := int(leaf.len)
	mask := simd_match_tags(&leaf.tags, tag_of_str(bp, bs)) & tag_mask(n)
	if mask == 0 {
		return 0, false
	}
	arena := t.arena[:]
	#no_bounds_check for mask != 0 {
		i := int(intrinsics.count_trailing_zeros(mask))
		if leaf.prefixes[i] == bp && str_cmp(arena, leaf.keys[i], bp, bs) == 0 {
			return leaf.vals[i], true
		}
		mask &= mask - 1
	}
	return 0, false
}

str_batch_get :: #force_inline proc "contextless" (t: ^Str_Tree, skeys: []u8, count: int) -> u64 {
	sum: u64 = 0
	if count == 0 { return 0 }
	arena := t.arena[:]
	#no_bounds_check bs0 := skeys[0:16]
	bp0 := str_prefix(bs0)
	li := str_descend(t, bp0, bs0)
	#no_bounds_check leaf := &t.leaves[li]
	#no_bounds_check for i := 0; i < count; i += 1 {
		bs := skeys[i*16:(i+1)*16]
		bp := str_prefix(bs)
		ln := int(leaf.len)
		if ln == 0 || str_cmp(arena, leaf.keys[0], bp, bs) > 0 || str_cmp(arena, leaf.keys[ln - 1], bp, bs) < 0 {
			li = str_descend(t, bp, bs)
			leaf = &t.leaves[li]
			ln = int(leaf.len)
		}
		mask := simd_match_tags(&leaf.tags, tag_of_str(bp, bs)) & tag_mask(ln)
		for mask != 0 {
			pos := int(intrinsics.count_trailing_zeros(mask))
			if leaf.prefixes[pos] == bp && str_cmp(arena, leaf.keys[pos], bp, bs) == 0 {
				sum += leaf.vals[pos]
				break
			}
			mask &= mask - 1
		}
	}
	return sum
}

str_insert :: proc(t: ^Str_Tree, bs: []u8, val: u64) {
	bp := str_prefix(bs)
	tag := tag_of_str(bp, bs)
	path: [16]u32
	depth := 0
	idx := t.root
	is_leaf := t.root_leaf
	arena := t.arena[:]
	#no_bounds_check for !is_leaf {
		path[depth] = idx
		depth += 1
		node := &t.internals[idx]
		pos := str_find_gt_internal(arena, &node.prefixes, &node.keys, int(node.len), bp, bs)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}

	#no_bounds_check leaf := &t.leaves[idx]
	n := int(leaf.len)
	pos := str_find_ge(arena, &leaf.prefixes, &leaf.keys, n, bp, bs)
	#no_bounds_check if pos < n && leaf.prefixes[pos] == bp && str_cmp(arena, leaf.keys[pos], bp, bs) == 0 {
		leaf.vals[pos] = val
		return
	}

	off := u32(len(t.arena))
	append(&t.arena, ..bs)
	sk := Str_Key{prefix = bp, off = off, len = u16(len(bs))}
	arena = t.arena[:]

	if n < ORDER {
		#no_bounds_check for j := n; j > pos; j -= 1 {
			leaf.tags[j] = leaf.tags[j - 1]
			leaf.prefixes[j] = leaf.prefixes[j - 1]
			leaf.keys[j] = leaf.keys[j - 1]
			leaf.vals[j] = leaf.vals[j - 1]
		}
		#no_bounds_check {
			leaf.tags[pos] = tag
			leaf.prefixes[pos] = bp
			leaf.keys[pos] = sk
			leaf.vals[pos] = val
		}
		leaf.len = u16(n + 1)
		t.count += 1
		return
	}

	tt: [ORDER + 1]u8
	tp: [ORDER + 1]u64
	tk: [ORDER + 1]Str_Key
	tv: [ORDER + 1]u64
	#no_bounds_check {
		for j := 0; j < pos; j += 1 {
			tt[j] = leaf.tags[j]
			tp[j] = leaf.prefixes[j]
			tk[j] = leaf.keys[j]
			tv[j] = leaf.vals[j]
		}
		tt[pos] = tag
		tp[pos] = bp
		tk[pos] = sk
		tv[pos] = val
		for j := pos; j < ORDER; j += 1 {
			tt[j + 1] = leaf.tags[j]
			tp[j + 1] = leaf.prefixes[j]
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
			left.tags[j] = tt[j]
			left.prefixes[j] = tp[j]
			left.keys[j] = tk[j]
			left.vals[j] = tv[j]
		}
		for j := 0; j < right_n; j += 1 {
			right.tags[j] = tt[HALF + j]
			right.prefixes[j] = tp[HALF + j]
			right.keys[j] = tk[HALF + j]
			right.vals[j] = tv[HALF + j]
		}
		left.len = u16(left_n)
		right.len = u16(right_n)
	}
	t.count += 1

	sep := tk[HALF]
	sep_p := sep.prefix
	sep_s := arena[int(sep.off) : int(sep.off)+int(sep.len)]
	right_child := new_li
	child_is_leaf := true

	for depth > 0 {
		depth -= 1
		pi := path[depth]
		#no_bounds_check pnode := &t.internals[pi]
		pn := int(pnode.len)
		ppos := str_find_gt_internal(arena, &pnode.prefixes, &pnode.keys, pn, sep_p, sep_s)
		if pn < I_ORDER {
			#no_bounds_check {
				for j := pn; j > ppos; j -= 1 {
					pnode.prefixes[j] = pnode.prefixes[j - 1]
					pnode.keys[j] = pnode.keys[j - 1]
					pnode.children[j + 1] = pnode.children[j]
				}
				pnode.prefixes[ppos] = sep_p
				pnode.keys[ppos] = sep
				pnode.children[ppos + 1] = right_child
			}
			pnode.len = u16(pn + 1)
			return
		}
		ip: [I_ORDER + 1]u64
		ik: [I_ORDER + 1]Str_Key
		ic: [I_ORDER + 2]u32
		#no_bounds_check {
			for j := 0; j < ppos; j += 1 {
				ip[j] = pnode.prefixes[j]
				ik[j] = pnode.keys[j]
				ic[j] = pnode.children[j]
			}
			ic[ppos] = pnode.children[ppos]
			ip[ppos] = sep_p
			ik[ppos] = sep
			ic[ppos + 1] = right_child
			for j := ppos; j < I_ORDER; j += 1 {
				ip[j + 1] = pnode.prefixes[j]
				ik[j + 1] = pnode.keys[j]
				ic[j + 2] = pnode.children[j + 1]
			}
		}
		new_ii := u32(len(t.internals))
		append(&t.internals, Str_Internal{})
		mid := (I_ORDER + 1) / 2
		promote := ik[mid]
		#no_bounds_check {
			left := &t.internals[pi]
			right := &t.internals[new_ii]
			right.is_leaf_child = left.is_leaf_child
			for j := 0; j < mid; j += 1 {
				left.prefixes[j] = ip[j]
				left.keys[j] = ik[j]
				left.children[j] = ic[j]
			}
			left.children[mid] = ic[mid]
			left.len = u16(mid)
			rn := I_ORDER - mid
			for j := 0; j < rn; j += 1 {
				right.prefixes[j] = ip[mid + 1 + j]
				right.keys[j] = ik[mid + 1 + j]
				right.children[j] = ic[mid + 1 + j]
			}
			right.children[rn] = ic[I_ORDER + 1]
			right.len = u16(rn)
		}
		sep = promote
		sep_p = sep.prefix
		sep_s = arena[int(sep.off) : int(sep.off)+int(sep.len)]
		right_child = new_ii
		child_is_leaf = false
	}

	new_root := u32(len(t.internals))
	r := Str_Internal {
		is_leaf_child = child_is_leaf,
		len           = 1,
	}
	r.prefixes[0] = sep_p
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
	pos := str_find_ge(arena, &leaf.prefixes, &leaf.keys, n, bp, bs)
	#no_bounds_check if pos >= n || leaf.prefixes[pos] != bp || str_cmp(arena, leaf.keys[pos], bp, bs) != 0 {
		return false
	}
	#no_bounds_check for j := pos; j + 1 < n; j += 1 {
		leaf.tags[j] = leaf.tags[j + 1]
		leaf.prefixes[j] = leaf.prefixes[j + 1]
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
	pos := str_find_ge(arena, &leaf.prefixes, &leaf.keys, int(leaf.len), bp, bs)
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
// Driver (supports BOTH random and sequential keys)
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
	return f64(time.duration_nanoseconds(time.since(start))) / f64(ops)
}

run_suite :: proc(label: string, keys: []u64, miss_keys: []u64, skeys: []u8, smiss: []u8) {
	ut: U64_Tree
	u64_tree_init(&ut, N_KEYS)
	defer u64_tree_destroy(&ut)

	t0 := time.now()
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { u64_insert(&ut, keys[i], u64(i)) }
	u64_ins := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	hits: u64 = 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { if v, ok := u64_get(&ut, keys[i]); ok { hits += v } }
	u64_hit := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	misses := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { if _, ok := u64_get(&ut, miss_keys[i]); !ok { misses += 1 } }
	u64_miss := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	bsum := u64_batch_get(&ut, keys)
	u64_batch := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	ssum: u64 = 0
	#no_bounds_check for i := 0; i < N_SCANS; i += 1 { ssum += u64_scan64(&ut, keys[i * 10]) }
	u64_scan := ns_per_op(t0, N_SCANS)

	t0 = time.now()
	dels := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { if u64_delete(&ut, keys[i]) { dels += 1 } }
	u64_del := ns_per_op(t0, N_KEYS)

	st: Str_Tree
	str_tree_init(&st, N_KEYS)
	defer str_tree_destroy(&st)

	t0 = time.now()
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { str_insert(&st, skeys[i*16:(i+1)*16], u64(i)) }
	str_ins := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	shits: u64 = 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { if v, ok := str_get(&st, skeys[i*16:(i+1)*16]); ok { shits += v } }
	str_hit := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	smisses := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { if _, ok := str_get(&st, smiss[i*16:(i+1)*16]); !ok { smisses += 1 } }
	str_miss := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	sbsum := str_batch_get(&st, skeys, N_KEYS)
	str_batch := ns_per_op(t0, N_KEYS)

	t0 = time.now()
	sssum: u64 = 0
	#no_bounds_check for i := 0; i < N_SCANS; i += 1 { sssum += str_scan64(&st, skeys[i*10*16:(i*10+1)*16]) }
	str_scan := ns_per_op(t0, N_SCANS)

	t0 = time.now()
	sdels := 0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 { if str_delete(&st, skeys[i*16:(i+1)*16]) { sdels += 1 } }
	str_del := ns_per_op(t0, N_KEYS)

	fmt.printf("=== %s (ORDER=%d, 1M keys) ===\n", label, ORDER)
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

run_unit_tests :: proc() {
	// 1. u64 edge cases: overwrite, missing delete, re-insert, boundary scan64
	ut: U64_Tree
	u64_tree_init(&ut, 128)
	defer u64_tree_destroy(&ut)
	assert(!u64_delete(&ut, 42))
	_, ok := u64_get(&ut, 42)
	assert(!ok)
	for i := 0; i < 200; i += 1 {
		u64_insert(&ut, u64(i * 3), u64(i))
	}
	// Overwrite existing key
	u64_insert(&ut, 90, 9999)
	v, found := u64_get(&ut, 90)
	assert(found && v == 9999)
	// Delete then re-insert
	assert(u64_delete(&ut, 90))
	assert(!u64_delete(&ut, 90))
	_, found = u64_get(&ut, 90)
	assert(!found)
	u64_insert(&ut, 90, 30)
	// Verify scan64 sums exact 64 consecutive values starting at key 0
	s := u64_scan64(&ut, 0)
	assert(s == 63 * 64 / 2)

	// 2. string edge cases: empty, <8B, exact 8B, >8B colliding prefixes
	st: Str_Tree
	str_tree_init(&st, 64)
	defer str_tree_destroy(&st)
	edges := []string{"", "a", "ab", "abcdefgh", "abcdefgh0", "abcdefgh1", "abcdefgh10", "abcdefgh2", "zzzzzzzzzzzzzzzzzz"}
	for e, idx in edges {
		str_insert(&st, transmute([]u8)e, u64(idx + 1))
	}
	for e, idx in edges {
		sv, sok := str_get(&st, transmute([]u8)e)
		assert(sok && sv == u64(idx + 1))
	}
	// Overwrite prefix-colliding key
	str_insert(&st, transmute([]u8)string("abcdefgh1"), 777)
	sv, sok := str_get(&st, transmute([]u8)string("abcdefgh1"))
	assert(sok && sv == 777)
	// Missing keys with same 8-byte prefix
	_, sok = str_get(&st, transmute([]u8)string("abcdefgh9"))
	assert(!sok)
	// Delete colliding key leaving neighbors intact
	assert(str_delete(&st, transmute([]u8)string("abcdefgh1")))
	_, sok = str_get(&st, transmute([]u8)string("abcdefgh1"))
	assert(!sok)
	sv, sok = str_get(&st, transmute([]u8)string("abcdefgh10"))
	assert(sok && sv == 7)
	fmt.println("[unit tests] PASSED (u64 + string edge cases)")
}

main :: proc() {
	run_unit_tests()
	fmt.printf("[sizes] ORDER=%d I_ORDER=%d U64_Leaf=%d U64_Internal=%d Str_Leaf=%d Str_Internal=%d\n", ORDER, I_ORDER, size_of(U64_Leaf), size_of(U64_Internal), size_of(Str_Leaf), size_of(Str_Internal))
	keys := make([]u64, N_KEYS)
	miss_keys := make([]u64, N_KEYS)
	skeys := make([]u8, N_KEYS * 16)
	smiss := make([]u8, N_KEYS * 16)
	defer delete(keys); defer delete(miss_keys); defer delete(skeys); defer delete(smiss)

	// 1. Sequential keys (best-case B+tree locality)
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		keys[i] = u64(i) * 2
		miss_keys[i] = keys[i] | 1
		hex_encode_u64(skeys[i*16:(i+1)*16], keys[i])
		hex_encode_u64(smiss[i*16:(i+1)*16], miss_keys[i])
	}
	run_suite("Sequential", keys, miss_keys, skeys, smiss)

	// 2. Random keys (worst-case DRAM thrash)
	rng: u64 = 0x123456789abcdef0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		keys[i] = splitmix64(&rng) & ~u64(1)
		miss_keys[i] = keys[i] | 1
		hex_encode_u64(skeys[i*16:(i+1)*16], keys[i])
		hex_encode_u64(smiss[i*16:(i+1)*16], miss_keys[i])
	}
	run_suite("Random", keys, miss_keys, skeys, smiss)
}
