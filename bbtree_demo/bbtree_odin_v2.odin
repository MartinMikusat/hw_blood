package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:simd"
import "core:time"

// === Arena-Indexed B+Tree v2 (Pass 5: bug-fixed + Wave 1 integrated) ===
// Pass 5 fixes the n==I_ORDER upper-bound bug (16+8+4+2+1=31 instead of 32),
// and integrates:
//   P1: branchless simd_match_tags_batch in batch_get (early-out kept for get)
//   P2: dyn_bump zero-init elimination on pre-reserved node pools + copy() shifts
//   P3: generalized ORDER/I_ORDER (default ORDER=16, I_ORDER=32; sweepable)
//   P4: compact SoA Str_Leaf / Str_Internal (no duplicated prefix inside Str_Key)

ORDER   :: #config(ORDER, 16)
HALF    :: ORDER / 2
I_ORDER :: #config(I_ORDER, 32)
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

tag_mask :: #force_inline proc "contextless" (n: int) -> u32 {
	return u32((u64(1) << uint(n)) - 1)
}

// 16-byte NEON tag match helper (branchless core)
simd_match_16_branchless :: #force_inline proc "contextless" (tags: ^[16]u8, tag: u8) -> u16 {
	v := simd.from_array(tags^)
	eq := simd.lanes_eq(v, (#simd[16]u8)(tag))
	w := transmute([2]u64)eq
	lo := (w[0] & 0x0101010101010101) * 0x0102040810204080 >> 56
	hi := (w[1] & 0x0101010101010101) * 0x0102040810204080 >> 56
	return u16(lo | (hi << 8))
}

// Early-out tag match for point lookups (helps miss paths)
simd_match_tags :: #force_inline proc "contextless" (tags: ^[ORDER]u8, tag: u8) -> u32 {
	when ORDER == 16 {
		v := simd.from_array(tags^)
		eq := simd.lanes_eq(v, (#simd[16]u8)(tag))
		w := transmute([2]u64)eq
		if (w[0] | w[1]) == 0 {
			return 0
		}
		lo := (w[0] & 0x0101010101010101) * 0x0102040810204080 >> 56
		hi := (w[1] & 0x0101010101010101) * 0x0102040810204080 >> 56
		return u32(lo | (hi << 8))
	} else when ORDER == 32 {
		lo := simd_match_16_branchless((^[16]u8)(&tags[0]), tag)
		hi := simd_match_16_branchless((^[16]u8)(&tags[16]), tag)
		return u32(lo) | (u32(hi) << 16)
	} else {
		#assert(ORDER == 16 || ORDER == 32)
	}
}

// Branchless tag match for hit-heavy batch loops (Pass 1 win)
simd_match_tags_batch :: #force_inline proc "contextless" (tags: ^[ORDER]u8, tag: u8) -> u32 {
	when ORDER == 16 {
		return u32(simd_match_16_branchless(tags, tag))
	} else when ORDER == 32 {
		lo := simd_match_16_branchless((^[16]u8)(&tags[0]), tag)
		hi := simd_match_16_branchless((^[16]u8)(&tags[16]), tag)
		return u32(lo) | (u32(hi) << 16)
	} else {
		#assert(ORDER == 16 || ORDER == 32)
	}
}

// Pre-reserved pool bump: avoids whole-node zero-init copy on every split/root (Pass 2)
dyn_bump :: #force_inline proc(arr: ^[dynamic]$T) -> u32 {
	raw := (^runtime.Raw_Dynamic_Array)(arr)
	idx := raw.len
	if idx < raw.cap {
		raw.len = idx + 1
		return u32(idx)
	}
	append(arr, T{})
	return u32(idx)
}

// ---------------------------------------------------------------------------
// u64 B+Tree (SIMD tag line + branchless binary search)
// ---------------------------------------------------------------------------

U64_Leaf :: struct #align(64) {
	tags: [ORDER]u8,
	next: u32,
	len:  u16,
	_pad: u16,
	keys: [ORDER]u64,
	vals: [ORDER]u64,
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
	li := dyn_bump(&t.leaves)
	#no_bounds_check {
		t.leaves[li].next = NONE
		t.leaves[li].len = 0
	}
	t.root = li
	t.root_leaf = true
	t.count = 0
}

u64_tree_destroy :: proc(t: ^U64_Tree) {
	delete(t.leaves)
	delete(t.internals)
}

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

// Branchless upper-bound search for internal nodes (returns 0..n inclusive)
u64_find_gt_internal :: #force_inline proc "contextless" (keys: ^[I_ORDER]u64, n: int, key: u64) -> int {
	#no_bounds_check if n == I_ORDER {
		when I_ORDER == 16 {
			b := 0
			if keys[b + 7] <= key { b += 8 }
			if keys[b + 3] <= key { b += 4 }
			if keys[b + 1] <= key { b += 2 }
			b += int(keys[b] <= key)
			b += int(keys[b] <= key)
			return b
		} else when I_ORDER == 32 {
			b := 0
			if keys[b + 15] <= key { b += 16 }
			if keys[b + 7]  <= key { b += 8 }
			if keys[b + 3]  <= key { b += 4 }
			if keys[b + 1]  <= key { b += 2 }
			b += int(keys[b] <= key)
			b += int(keys[b] <= key)
			return b
		} else when I_ORDER == 64 {
			b := 0
			if keys[b + 31] <= key { b += 32 }
			if keys[b + 15] <= key { b += 16 }
			if keys[b + 7]  <= key { b += 8 }
			if keys[b + 3]  <= key { b += 4 }
			if keys[b + 1]  <= key { b += 2 }
			b += int(keys[b] <= key)
			b += int(keys[b] <= key)
			return b
		}
	}
	// Pass 6: for 32..63 separators, first probe leaves at most 31 on either side.
	when I_ORDER == 64 {
		#no_bounds_check if n >= 32 {
			step := n - 31
			b := keys[step - 1] <= key ? step : 0
			if keys[b + 15] <= key { b += 16 }
			if keys[b + 7]  <= key { b += 8 }
			if keys[b + 3]  <= key { b += 4 }
			if keys[b + 1]  <= key { b += 2 }
			b += int(keys[b] <= key)
			return b
		}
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
	#no_bounds_check if base < n {
		base += int(keys[base] <= key)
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
		if is_leaf {
			intrinsics.prefetch_read_data(&t.leaves[idx], 3)
		} else {
			intrinsics.prefetch_read_data(&t.internals[idx], 3)
		}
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

u64_batch_get :: #force_inline proc "contextless" (t: ^U64_Tree, keys: []u64) -> u64 {
	sum: u64 = 0
	nkeys := len(keys)
	if nkeys == 0 { return 0 }
	li := u64_descend(t, keys[0])
	#no_bounds_check leaf := &t.leaves[li]
	last_pos: int = -1
	#no_bounds_check for i := 0; i < nkeys; i += 1 {
		key := keys[i]
		ln := int(leaf.len)
		// Pass 7 cursor hint: consecutive key skips SIMD tag scan and hash
		if last_pos >= 0 && last_pos + 1 < ln && leaf.keys[last_pos + 1] == key {
			sum += leaf.vals[last_pos + 1]
			last_pos += 1
			continue
		}
		if ln == 0 || key < leaf.keys[0] || key > leaf.keys[ln - 1] {
			// Pass 7 gated next-leaf probe for forward walks
			switched := false
			if ln > 0 && last_pos == ln - 1 && key > leaf.keys[ln - 1] && leaf.next != NONE {
				nli := leaf.next
				nleaf := &t.leaves[nli]
				nln := int(nleaf.len)
				if nln > 0 && key >= nleaf.keys[0] && key <= nleaf.keys[nln - 1] {
					li = nli
					leaf = nleaf
					ln = nln
					switched = true
				}
			}
			if !switched {
				li = u64_descend(t, key)
				leaf = &t.leaves[li]
				ln = int(leaf.len)
			}
			last_pos = -1
		}
		if ln > 0 && leaf.keys[0] == key {
			sum += leaf.vals[0]
			last_pos = 0
			continue
		}
		mask := simd_match_tags_batch(&leaf.tags, tag_of_u64(key)) & tag_mask(ln)
		found := false
		for mask != 0 {
			pos := int(intrinsics.count_trailing_zeros(mask))
			if leaf.keys[pos] == key {
				sum += leaf.vals[pos]
				last_pos = pos
				found = true
				break
			}
			mask &= mask - 1
		}
		if !found {
			last_pos = -1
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
		#no_bounds_check if pos < n {
			copy(leaf.tags[pos + 1:n + 1], leaf.tags[pos:n])
			copy(leaf.keys[pos + 1:n + 1], leaf.keys[pos:n])
			copy(leaf.vals[pos + 1:n + 1], leaf.vals[pos:n])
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
		if pos > 0 {
			copy(tt[:pos], leaf.tags[:pos])
			copy(tk[:pos], leaf.keys[:pos])
			copy(tv[:pos], leaf.vals[:pos])
		}
		tt[pos] = tag
		tk[pos] = key
		tv[pos] = val
		if pos < ORDER {
			copy(tt[pos + 1:], leaf.tags[pos:ORDER])
			copy(tk[pos + 1:], leaf.keys[pos:ORDER])
			copy(tv[pos + 1:], leaf.vals[pos:ORDER])
		}
	}

	new_li := dyn_bump(&t.leaves)
	#no_bounds_check {
		left := &t.leaves[idx]
		right := &t.leaves[new_li]
		right.next = left.next
		left.next = new_li
		left_n := HALF
		right_n := (ORDER + 1) - HALF
		copy(left.tags[:left_n], tt[:left_n])
		copy(left.keys[:left_n], tk[:left_n])
		copy(left.vals[:left_n], tv[:left_n])
		copy(right.tags[:right_n], tt[HALF:])
		copy(right.keys[:right_n], tk[HALF:])
		copy(right.vals[:right_n], tv[HALF:])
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
				if ppos < pn {
					copy(pnode.keys[ppos + 1:pn + 1], pnode.keys[ppos:pn])
					copy(pnode.children[ppos + 2:pn + 2], pnode.children[ppos + 1:pn + 1])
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
			if ppos > 0 {
				copy(ik[:ppos], pnode.keys[:ppos])
				copy(ic[:ppos], pnode.children[:ppos])
			}
			ic[ppos] = pnode.children[ppos]
			ik[ppos] = sep_key
			ic[ppos + 1] = right_child
			if ppos < I_ORDER {
				copy(ik[ppos + 1:], pnode.keys[ppos:I_ORDER])
				copy(ic[ppos + 2:], pnode.children[ppos + 1:I_ORDER + 1])
			}
		}
		new_ii := dyn_bump(&t.internals)
		mid := (I_ORDER + 1) / 2
		promote := ik[mid]
		#no_bounds_check {
			left := &t.internals[pi]
			right := &t.internals[new_ii]
			right.is_leaf_child = left.is_leaf_child
			copy(left.keys[:mid], ik[:mid])
			copy(left.children[:mid + 1], ic[:mid + 1])
			left.len = u16(mid)
			rn := I_ORDER - mid
			copy(right.keys[:rn], ik[mid + 1:])
			copy(right.children[:rn + 1], ic[mid + 1:])
			right.len = u16(rn)
		}
		sep_key = promote
		right_child = new_ii
		child_is_leaf = false
	}

	new_root := dyn_bump(&t.internals)
	#no_bounds_check {
		r := &t.internals[new_root]
		r.is_leaf_child = child_is_leaf
		r.len = 1
		r.keys[0] = sep_key
		r.children[0] = t.root
		r.children[1] = right_child
	}
	t.root = new_root
	t.root_leaf = false
}

u64_delete :: proc "contextless" (t: ^U64_Tree, key: u64) -> bool {
	li := u64_descend(t, key)
	#no_bounds_check leaf := &t.leaves[li]
	n := int(leaf.len)
	// Pass 9: SIMD tag match replaces leaf binary search
	mask := simd_match_tags(&leaf.tags, tag_of_u64(key)) & tag_mask(n)
	pos := -1
	#no_bounds_check for mask != 0 {
		i := int(intrinsics.count_trailing_zeros(mask))
		if leaf.keys[i] == key {
			pos = i
			break
		}
		mask &= mask - 1
	}
	if pos < 0 {
		return false
	}
	#no_bounds_check if pos + 1 < n {
		copy(leaf.tags[pos:n - 1], leaf.tags[pos + 1:n])
		copy(leaf.keys[pos:n - 1], leaf.keys[pos + 1:n])
		copy(leaf.vals[pos:n - 1], leaf.vals[pos + 1:n])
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
		nxt := leaf.next
		avail := n - pos
		// Pass 8: hoist single next-leaf vals prefetch before summing current leaf
		if nxt != NONE && avail < rem {
			intrinsics.prefetch_read_data(&t.leaves[nxt].vals[0], 3)
		}
		take := avail
		if take > rem {
			take = rem
		}
		for j := 0; j < take; j += 1 {
			sum += leaf.vals[pos + j]
		}
		rem -= take
		if rem == 0 || nxt == NONE {
			break
		}
		leaf = &t.leaves[nxt]
		pos = 0
	}
	return sum
}

// ---------------------------------------------------------------------------
// String B+Tree (Compact SoA: no duplicated prefix in Str_Key — Pass 4)
// ---------------------------------------------------------------------------

Str_Leaf :: struct #align(64) {
	tags:     [ORDER]u8,
	next:     u32,
	len:      u16,
	_pad:     u16,
	prefixes: [ORDER]u64,
	offs:     [ORDER]u32,
	lens:     [ORDER]u16,
	vals:     [ORDER]u64,
}

Str_Internal :: struct #align(64) {
	prefixes:      [I_ORDER]u64,
	offs:          [I_ORDER]u32,
	lens:          [I_ORDER]u16,
	children:      [I_ORDER + 1]u32,
	is_leaf_child: bool,
	_pad:          u8,
	len:           u16,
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

// Suffix-only compare: callers have already proven prefix equality
str_cmp_sfx :: #force_inline proc "contextless" (arena: []u8, off: u32, alen: u16, bs: []u8) -> int {
	al := int(alen)
	bl := len(bs)
	if al <= 8 && bl <= 8 {
		if al < bl { return -1 }
		if al > bl { return 1 }
		return 0
	}
	min_l := al < bl ? al : bl
	#no_bounds_check for i := 8; i < min_l; i += 1 {
		ca := arena[int(off) + i]
		cb := bs[i]
		if ca != cb {
			return int(ca) - int(cb)
		}
	}
	if al < bl { return -1 }
	if al > bl { return 1 }
	return 0
}

// Full compare (used for leaf range guard in str_batch_get)
str_cmp :: #force_inline proc "contextless" (arena: []u8, ap: u64, off: u32, alen: u16, bp: u64, bs: []u8) -> int {
	if ap < bp { return -1 }
	if ap > bp { return 1 }
	return str_cmp_sfx(arena, off, alen, bs)
}

str_tree_init :: proc(t: ^Str_Tree, cap_keys: int) {
	reserve(&t.leaves, cap_keys / HALF + 64)
	reserve(&t.internals, cap_keys / (HALF * I_HALF) + 64)
	reserve(&t.arena, cap_keys * 20)
	li := dyn_bump(&t.leaves)
	#no_bounds_check {
		t.leaves[li].next = NONE
		t.leaves[li].len = 0
	}
	t.root = li
	t.root_leaf = true
	t.count = 0
}

str_tree_destroy :: proc(t: ^Str_Tree) {
	delete(t.leaves)
	delete(t.internals)
	delete(t.arena)
}

str_find_ge :: #force_inline proc "contextless" (arena: []u8, prefixes: ^[ORDER]u64, offs: ^[ORDER]u32, lens: ^[ORDER]u16, n: int, bp: u64, bs: []u8) -> int {
	base := 0
	rem := n
	#no_bounds_check for rem > 1 {
		half := rem >> 1
		mid := base + half - 1
		mp := prefixes[mid]
		if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[mid], lens[mid], bs) < 0) {
			base += half
		}
		rem -= half
	}
	#no_bounds_check if base < n {
		mp := prefixes[base]
		if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[base], lens[base], bs) < 0) {
			base += 1
		}
	}
	return base
}

str_find_gt_internal :: #force_inline proc "contextless" (arena: []u8, prefixes: ^[I_ORDER]u64, offs: ^[I_ORDER]u32, lens: ^[I_ORDER]u16, n: int, bp: u64, bs: []u8) -> int {
	#no_bounds_check if n == I_ORDER {
		b := 0
		mp: u64
		when I_ORDER == 16 {
			mp = prefixes[b + 7]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 7], lens[b + 7], bs) <= 0) { b += 8 }
			mp = prefixes[b + 3]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 3], lens[b + 3], bs) <= 0) { b += 4 }
			mp = prefixes[b + 1]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 1], lens[b + 1], bs) <= 0) { b += 2 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b], lens[b], bs) <= 0) { b += 1 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b], lens[b], bs) <= 0) { b += 1 }
			return b
		} else when I_ORDER == 32 {
			mp = prefixes[b + 15]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 15], lens[b + 15], bs) <= 0) { b += 16 }
			mp = prefixes[b + 7]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 7], lens[b + 7], bs) <= 0) { b += 8 }
			mp = prefixes[b + 3]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 3], lens[b + 3], bs) <= 0) { b += 4 }
			mp = prefixes[b + 1]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 1], lens[b + 1], bs) <= 0) { b += 2 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b], lens[b], bs) <= 0) { b += 1 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b], lens[b], bs) <= 0) { b += 1 }
			return b
		} else when I_ORDER == 64 {
			mp = prefixes[b + 31]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 31], lens[b + 31], bs) <= 0) { b += 32 }
			mp = prefixes[b + 15]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 15], lens[b + 15], bs) <= 0) { b += 16 }
			mp = prefixes[b + 7]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 7], lens[b + 7], bs) <= 0) { b += 8 }
			mp = prefixes[b + 3]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 3], lens[b + 3], bs) <= 0) { b += 4 }
			mp = prefixes[b + 1]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 1], lens[b + 1], bs) <= 0) { b += 2 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b], lens[b], bs) <= 0) { b += 1 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b], lens[b], bs) <= 0) { b += 1 }
			return b
		}
	}
	when I_ORDER == 64 {
		#no_bounds_check if n >= 32 {
			step := n - 31
			mp := prefixes[step - 1]
			b := (mp < bp || (mp == bp && str_cmp_sfx(arena, offs[step - 1], lens[step - 1], bs) <= 0)) ? step : 0
			mp = prefixes[b + 15]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 15], lens[b + 15], bs) <= 0) { b += 16 }
			mp = prefixes[b + 7]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 7], lens[b + 7], bs) <= 0) { b += 8 }
			mp = prefixes[b + 3]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 3], lens[b + 3], bs) <= 0) { b += 4 }
			mp = prefixes[b + 1]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b + 1], lens[b + 1], bs) <= 0) { b += 2 }
			mp = prefixes[b]
			if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[b], lens[b], bs) <= 0) { b += 1 }
			return b
		}
	}
	base := 0
	rem := n
	#no_bounds_check for rem > 1 {
		half := rem >> 1
		mid := base + half - 1
		mp := prefixes[mid]
		if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[mid], lens[mid], bs) <= 0) {
			base += half
		}
		rem -= half
	}
	#no_bounds_check if base < n {
		mp := prefixes[base]
		if mp < bp || (mp == bp && str_cmp_sfx(arena, offs[base], lens[base], bs) <= 0) {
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
		pos := str_find_gt_internal(arena, &node.prefixes, &node.offs, &node.lens, int(node.len), bp, bs)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
		if is_leaf {
			intrinsics.prefetch_read_data(&t.leaves[idx], 3)
		} else {
			intrinsics.prefetch_read_data(&t.internals[idx], 3)
		}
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
		if leaf.prefixes[i] == bp && str_cmp_sfx(arena, leaf.offs[i], leaf.lens[i], bs) == 0 {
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
	last_pos: int = -1
	#no_bounds_check for i := 0; i < count; i += 1 {
		bs := skeys[i*16:(i+1)*16]
		bp := str_prefix(bs)
		ln := int(leaf.len)
		// Pass 7 cursor hint: consecutive key skips SIMD tag scan and hash
		if last_pos >= 0 && last_pos + 1 < ln && leaf.prefixes[last_pos + 1] == bp && str_cmp_sfx(arena, leaf.offs[last_pos + 1], leaf.lens[last_pos + 1], bs) == 0 {
			sum += leaf.vals[last_pos + 1]
			last_pos += 1
			continue
		}
		if ln == 0 || str_cmp(arena, leaf.prefixes[0], leaf.offs[0], leaf.lens[0], bp, bs) > 0 || str_cmp(arena, leaf.prefixes[ln - 1], leaf.offs[ln - 1], leaf.lens[ln - 1], bp, bs) < 0 {
			switched := false
			if ln > 0 && last_pos == ln - 1 && str_cmp(arena, leaf.prefixes[ln - 1], leaf.offs[ln - 1], leaf.lens[ln - 1], bp, bs) < 0 && leaf.next != NONE {
				nli := leaf.next
				nleaf := &t.leaves[nli]
				nln := int(nleaf.len)
				if nln > 0 && str_cmp(arena, nleaf.prefixes[0], nleaf.offs[0], nleaf.lens[0], bp, bs) <= 0 && str_cmp(arena, nleaf.prefixes[nln - 1], nleaf.offs[nln - 1], nleaf.lens[nln - 1], bp, bs) >= 0 {
					li = nli
					leaf = nleaf
					ln = nln
					switched = true
				}
			}
			if !switched {
				li = str_descend(t, bp, bs)
				leaf = &t.leaves[li]
				ln = int(leaf.len)
			}
			last_pos = -1
		}
		if ln > 0 && leaf.prefixes[0] == bp && str_cmp_sfx(arena, leaf.offs[0], leaf.lens[0], bs) == 0 {
			sum += leaf.vals[0]
			last_pos = 0
			continue
		}
		mask := simd_match_tags_batch(&leaf.tags, tag_of_str(bp, bs)) & tag_mask(ln)
		found := false
		for mask != 0 {
			pos := int(intrinsics.count_trailing_zeros(mask))
			if leaf.prefixes[pos] == bp && str_cmp_sfx(arena, leaf.offs[pos], leaf.lens[pos], bs) == 0 {
				sum += leaf.vals[pos]
				last_pos = pos
				found = true
				break
			}
			mask &= mask - 1
		}
		if !found {
			last_pos = -1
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
		pos := str_find_gt_internal(arena, &node.prefixes, &node.offs, &node.lens, int(node.len), bp, bs)
		is_leaf = node.is_leaf_child
		idx = node.children[pos]
	}

	#no_bounds_check leaf := &t.leaves[idx]
	n := int(leaf.len)
	pos := str_find_ge(arena, &leaf.prefixes, &leaf.offs, &leaf.lens, n, bp, bs)
	#no_bounds_check if pos < n && leaf.prefixes[pos] == bp && str_cmp_sfx(arena, leaf.offs[pos], leaf.lens[pos], bs) == 0 {
		leaf.vals[pos] = val
		return
	}

	off := u32(len(t.arena))
	append(&t.arena, ..bs)
	slen := u16(len(bs))
	arena = t.arena[:]

	if n < ORDER {
		#no_bounds_check if pos < n {
			copy(leaf.tags[pos + 1:n + 1], leaf.tags[pos:n])
			copy(leaf.prefixes[pos + 1:n + 1], leaf.prefixes[pos:n])
			copy(leaf.offs[pos + 1:n + 1], leaf.offs[pos:n])
			copy(leaf.lens[pos + 1:n + 1], leaf.lens[pos:n])
			copy(leaf.vals[pos + 1:n + 1], leaf.vals[pos:n])
		}
		#no_bounds_check {
			leaf.tags[pos] = tag
			leaf.prefixes[pos] = bp
			leaf.offs[pos] = off
			leaf.lens[pos] = slen
			leaf.vals[pos] = val
		}
		leaf.len = u16(n + 1)
		t.count += 1
		return
	}

	tt: [ORDER + 1]u8
	tp: [ORDER + 1]u64
	to: [ORDER + 1]u32
	tl: [ORDER + 1]u16
	tv: [ORDER + 1]u64
	#no_bounds_check {
		if pos > 0 {
			copy(tt[:pos], leaf.tags[:pos])
			copy(tp[:pos], leaf.prefixes[:pos])
			copy(to[:pos], leaf.offs[:pos])
			copy(tl[:pos], leaf.lens[:pos])
			copy(tv[:pos], leaf.vals[:pos])
		}
		tt[pos] = tag
		tp[pos] = bp
		to[pos] = off
		tl[pos] = slen
		tv[pos] = val
		if pos < ORDER {
			copy(tt[pos + 1:], leaf.tags[pos:ORDER])
			copy(tp[pos + 1:], leaf.prefixes[pos:ORDER])
			copy(to[pos + 1:], leaf.offs[pos:ORDER])
			copy(tl[pos + 1:], leaf.lens[pos:ORDER])
			copy(tv[pos + 1:], leaf.vals[pos:ORDER])
		}
	}

	new_li := dyn_bump(&t.leaves)
	#no_bounds_check {
		left := &t.leaves[idx]
		right := &t.leaves[new_li]
		right.next = left.next
		left.next = new_li
		left_n := HALF
		right_n := (ORDER + 1) - HALF
		copy(left.tags[:left_n], tt[:left_n])
		copy(left.prefixes[:left_n], tp[:left_n])
		copy(left.offs[:left_n], to[:left_n])
		copy(left.lens[:left_n], tl[:left_n])
		copy(left.vals[:left_n], tv[:left_n])
		copy(right.tags[:right_n], tt[HALF:])
		copy(right.prefixes[:right_n], tp[HALF:])
		copy(right.offs[:right_n], to[HALF:])
		copy(right.lens[:right_n], tl[HALF:])
		copy(right.vals[:right_n], tv[HALF:])
		left.len = u16(left_n)
		right.len = u16(right_n)
	}
	t.count += 1

	sep_p := tp[HALF]
	sep_o := to[HALF]
	sep_l := tl[HALF]
	sep_s := arena[int(sep_o) : int(sep_o)+int(sep_l)]
	right_child := new_li
	child_is_leaf := true

	for depth > 0 {
		depth -= 1
		pi := path[depth]
		#no_bounds_check pnode := &t.internals[pi]
		pn := int(pnode.len)
		ppos := str_find_gt_internal(arena, &pnode.prefixes, &pnode.offs, &pnode.lens, pn, sep_p, sep_s)
		if pn < I_ORDER {
			#no_bounds_check {
				if ppos < pn {
					copy(pnode.prefixes[ppos + 1:pn + 1], pnode.prefixes[ppos:pn])
					copy(pnode.offs[ppos + 1:pn + 1], pnode.offs[ppos:pn])
					copy(pnode.lens[ppos + 1:pn + 1], pnode.lens[ppos:pn])
					copy(pnode.children[ppos + 2:pn + 2], pnode.children[ppos + 1:pn + 1])
				}
				pnode.prefixes[ppos] = sep_p
				pnode.offs[ppos] = sep_o
				pnode.lens[ppos] = sep_l
				pnode.children[ppos + 1] = right_child
			}
			pnode.len = u16(pn + 1)
			return
		}
		ip: [I_ORDER + 1]u64
		io: [I_ORDER + 1]u32
		il: [I_ORDER + 1]u16
		ic: [I_ORDER + 2]u32
		#no_bounds_check {
			if ppos > 0 {
				copy(ip[:ppos], pnode.prefixes[:ppos])
				copy(io[:ppos], pnode.offs[:ppos])
				copy(il[:ppos], pnode.lens[:ppos])
				copy(ic[:ppos], pnode.children[:ppos])
			}
			ic[ppos] = pnode.children[ppos]
			ip[ppos] = sep_p
			io[ppos] = sep_o
			il[ppos] = sep_l
			ic[ppos + 1] = right_child
			if ppos < I_ORDER {
				copy(ip[ppos + 1:], pnode.prefixes[ppos:I_ORDER])
				copy(io[ppos + 1:], pnode.offs[ppos:I_ORDER])
				copy(il[ppos + 1:], pnode.lens[ppos:I_ORDER])
				copy(ic[ppos + 2:], pnode.children[ppos + 1:I_ORDER + 1])
			}
		}
		new_ii := dyn_bump(&t.internals)
		mid := (I_ORDER + 1) / 2
		prom_p := ip[mid]
		prom_o := io[mid]
		prom_l := il[mid]
		#no_bounds_check {
			left := &t.internals[pi]
			right := &t.internals[new_ii]
			right.is_leaf_child = left.is_leaf_child
			copy(left.prefixes[:mid], ip[:mid])
			copy(left.offs[:mid], io[:mid])
			copy(left.lens[:mid], il[:mid])
			copy(left.children[:mid + 1], ic[:mid + 1])
			left.len = u16(mid)
			rn := I_ORDER - mid
			copy(right.prefixes[:rn], ip[mid + 1:])
			copy(right.offs[:rn], io[mid + 1:])
			copy(right.lens[:rn], il[mid + 1:])
			copy(right.children[:rn + 1], ic[mid + 1:])
			right.len = u16(rn)
		}
		sep_p = prom_p
		sep_o = prom_o
		sep_l = prom_l
		sep_s = arena[int(sep_o) : int(sep_o)+int(sep_l)]
		right_child = new_ii
		child_is_leaf = false
	}

	new_root := dyn_bump(&t.internals)
	#no_bounds_check {
		r := &t.internals[new_root]
		r.is_leaf_child = child_is_leaf
		r.len = 1
		r.prefixes[0] = sep_p
		r.offs[0] = sep_o
		r.lens[0] = sep_l
		r.children[0] = t.root
		r.children[1] = right_child
	}
	t.root = new_root
	t.root_leaf = false
}

str_delete :: proc "contextless" (t: ^Str_Tree, bs: []u8) -> bool {
	bp := str_prefix(bs)
	li := str_descend(t, bp, bs)
	#no_bounds_check leaf := &t.leaves[li]
	arena := t.arena[:]
	n := int(leaf.len)
	// Pass 9: SIMD tag match replaces leaf binary search
	mask := simd_match_tags(&leaf.tags, tag_of_str(bp, bs)) & tag_mask(n)
	pos := -1
	#no_bounds_check for mask != 0 {
		i := int(intrinsics.count_trailing_zeros(mask))
		if leaf.prefixes[i] == bp && str_cmp_sfx(arena, leaf.offs[i], leaf.lens[i], bs) == 0 {
			pos = i
			break
		}
		mask &= mask - 1
	}
	if pos < 0 {
		return false
	}
	#no_bounds_check if pos + 1 < n {
		copy(leaf.tags[pos:n - 1], leaf.tags[pos + 1:n])
		copy(leaf.prefixes[pos:n - 1], leaf.prefixes[pos + 1:n])
		copy(leaf.offs[pos:n - 1], leaf.offs[pos + 1:n])
		copy(leaf.lens[pos:n - 1], leaf.lens[pos + 1:n])
		copy(leaf.vals[pos:n - 1], leaf.vals[pos + 1:n])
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
	pos := str_find_ge(arena, &leaf.prefixes, &leaf.offs, &leaf.lens, int(leaf.len), bp, bs)
	sum: u64 = 0
	rem := 64
	#no_bounds_check for rem > 0 {
		n := int(leaf.len)
		nxt := leaf.next
		avail := n - pos
		// Pass 8: hoist single next-leaf vals prefetch before summing current leaf
		if nxt != NONE && avail < rem {
			intrinsics.prefetch_read_data(&t.leaves[nxt].vals[0], 3)
		}
		take := avail
		if take > rem {
			take = rem
		}
		for j := 0; j < take; j += 1 {
			sum += leaf.vals[pos + j]
		}
		rem -= take
		if rem == 0 || nxt == NONE {
			break
		}
		leaf = &t.leaves[nxt]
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

	fmt.printf("=== %s (ORDER=%d, I_ORDER=%d, 1M keys) ===\n", label, ORDER, I_ORDER)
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
	assert(misses == N_KEYS && smisses == N_KEYS)
	assert(dels == N_KEYS && sdels == N_KEYS)
	assert(hits == bsum && shits == sbsum)
}

run_unit_tests :: proc() {
	// 0. Regression test: full internal node upper-bound must return I_ORDER when key >= keys[I_ORDER-1]
	ukeys: [I_ORDER]u64
	for i := 0; i < I_ORDER; i += 1 {
		ukeys[i] = u64(i * 10 + 10)
	}
	assert(u64_find_gt_internal(&ukeys, I_ORDER, 0) == 0)
	assert(u64_find_gt_internal(&ukeys, I_ORDER, 10) == 1)
	assert(u64_find_gt_internal(&ukeys, I_ORDER, ukeys[I_ORDER - 1] - 1) == I_ORDER - 1)
	assert(u64_find_gt_internal(&ukeys, I_ORDER, ukeys[I_ORDER - 1]) == I_ORDER)
	assert(u64_find_gt_internal(&ukeys, I_ORDER, ukeys[I_ORDER - 1] + 5) == I_ORDER)

	// 1. u64 edge cases
	ut: U64_Tree
	u64_tree_init(&ut, 128)
	defer u64_tree_destroy(&ut)
	assert(!u64_delete(&ut, 42))
	_, ok := u64_get(&ut, 42)
	assert(!ok)
	for i := 0; i < 200; i += 1 {
		u64_insert(&ut, u64(i * 3), u64(i))
	}
	u64_insert(&ut, 90, 9999)
	v, found := u64_get(&ut, 90)
	assert(found && v == 9999)
	assert(u64_delete(&ut, 90))
	assert(!u64_delete(&ut, 90))
	_, found = u64_get(&ut, 90)
	assert(!found)
	u64_insert(&ut, 90, 30)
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
	str_insert(&st, transmute([]u8)string("abcdefgh1"), 777)
	sv, sok := str_get(&st, transmute([]u8)string("abcdefgh1"))
	assert(sok && sv == 777)
	_, sok = str_get(&st, transmute([]u8)string("abcdefgh9"))
	assert(!sok)
	assert(str_delete(&st, transmute([]u8)string("abcdefgh1")))
	_, sok = str_get(&st, transmute([]u8)string("abcdefgh1"))
	assert(!sok)
	sv, sok = str_get(&st, transmute([]u8)string("abcdefgh10"))
	assert(sok && sv == 7)
	fmt.printf("[unit tests] PASSED (ORDER=%d, I_ORDER=%d, sizes: U64L=%d U64I=%d StrL=%d StrI=%d)\n",
		ORDER, I_ORDER, size_of(U64_Leaf), size_of(U64_Internal), size_of(Str_Leaf), size_of(Str_Internal))
}

main :: proc() {
	run_unit_tests()
	keys := make([]u64, N_KEYS)
	miss_keys := make([]u64, N_KEYS)
	skeys := make([]u8, N_KEYS * 16)
	smiss := make([]u8, N_KEYS * 16)
	defer delete(keys); defer delete(miss_keys); defer delete(skeys); defer delete(smiss)

	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		keys[i] = u64(i) * 2
		miss_keys[i] = keys[i] | 1
		hex_encode_u64(skeys[i*16:(i+1)*16], keys[i])
		hex_encode_u64(smiss[i*16:(i+1)*16], miss_keys[i])
	}
	run_suite("Sequential", keys, miss_keys, skeys, smiss)

	rng: u64 = 0x123456789abcdef0
	#no_bounds_check for i := 0; i < N_KEYS; i += 1 {
		keys[i] = splitmix64(&rng) & ~u64(1)
		miss_keys[i] = keys[i] | 1
		hex_encode_u64(skeys[i*16:(i+1)*16], keys[i])
		hex_encode_u64(smiss[i*16:(i+1)*16], miss_keys[i])
	}
	run_suite("Random", keys, miss_keys, skeys, smiss)
}
