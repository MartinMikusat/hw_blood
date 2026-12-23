package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

foreign import libc "system:c"

@(default_calling_convention="c")
foreign libc {
	@(link_name = "close")
	sys_close :: proc(fd: c.int) -> c.int ---
	getattrlistbulk :: proc(dirfd: c.int, alist: ^Attrlist, buf: rawptr, bufsize: c.size_t, options: u64) -> c.int ---
	@(link_name = "sysconf")
	sys_sysconf :: proc(name: c.int) -> c.long ---
	@(link_name = "fdopendir")
	sys_fdopendir :: proc(fd: c.int) -> posix.DIR ---
	@(link_name = "pthread_set_qos_class_self_np")
	pthread_set_qos_class_self_np :: proc(qos_class: c.uint, relative_priority: c.int) -> c.int ---
	malloc :: proc(size: c.size_t) -> rawptr ---
	free :: proc(ptr: rawptr) ---
	strlen :: proc(s: cstring) -> c.size_t ---
}

sys_open :: #force_inline proc(path: cstring, oflag: c.int) -> c.int {
	return c.int(posix.open(path, transmute(posix.O_Flags)oflag))
}

sys_openat :: #force_inline proc(dirfd: c.int, path: cstring, oflag: c.int) -> c.int {
	return c.int(posix.openat(posix.FD(dirfd), path, transmute(posix.O_Flags)oflag))
}

QOS_CLASS_USER_INITIATED :: c.uint(0x19)

ATTR_BIT_MAP_COUNT :: 5
ATTR_CMN_NAME :: u32(0x0000_0001)
ATTR_CMN_DEVID :: u32(0x0000_0002)
ATTR_CMN_OBJTYPE :: u32(0x0000_0008)
ATTR_CMN_FILEID :: u32(0x0200_0000)
ATTR_CMN_RETURNED_ATTRS :: u32(0x8000_0000)
ATTR_FILE_LINKCOUNT :: u32(0x0000_0001)
ATTR_FILE_TOTALSIZE :: u32(0x0000_0002)
ATTR_FILE_ALLOCSIZE :: u32(0x0000_0004)

VREG :: u32(1)
VDIR :: u32(2)
VLNK :: u32(5)

O_RDONLY :: c.int(0)
O_DIRECTORY :: c.int(0x0010_0000)
O_CLOEXEC :: c.int(0x0100_0000)
O_NOFOLLOW :: c.int(0x0100)

Attrlist :: struct {
	bitmapcount: u16,
	reserved:    u16,
	commonattr:  u32,
	volattr:     u32,
	dirattr:     u32,
	fileattr:    u32,
	forkattr:    u32,
}

Attribute_Set :: struct {
	commonattr: u32,
	volattr:    u32,
	dirattr:    u32,
	fileattr:   u32,
	forkattr:   u32,
}

Attrreference :: struct {
	dataoffset: i32,
	length:     u32,
}

Hardlink_Entry :: struct {
	dev:      i64,
	ino:      u64,
	alloc:    i64,
	apparent: i64,
}

Hardlink_Slot :: struct {
	dev:      i64,
	ino:      u64,
	alloc:    i64,
	apparent: i64,
	used:     bool,
}

Work_Item :: struct {
	fd:   c.int,
	path: cstring,
}

Shared :: struct {
	mutex:       sync.Mutex,
	cond:        sync.Cond,
	queue:       [dynamic]Work_Item,
	active:      int,
	_pad0:       [128]u8,
	waiting:     int,
	queued:      int,
	queued_fds:  int,
	_pad1:       [128]u8,
	num_workers: int,
	readdir:     bool,
	stat_dirs:   bool,
	json:        bool,
	// Set to 1 (atomically) as soon as any directory or root could not be
	// opened/read, so main() can exit with a non-zero status.
	had_error: i32,
}

Worker :: struct #align(128) {
	shared:     ^Shared,
	buf:        []u8,
	disk:       i64,
	apparent:   i64,
	files:      i64,
	symlinks:   i64,
	dirs:       i64,
	errors:     i64,
	hardlinks:  [dynamic]Hardlink_Entry,
	name_arena: [dynamic]u8,
	offsets:    [dynamic]int,
	spill:      [dynamic]Work_Item,
	local_queue: [dynamic]Work_Item,
}

dup_cstring :: proc(s: string) -> cstring {
	n := len(s)
	buf := cast([^]u8)malloc(c.size_t(n + 1))
	if n > 0 {
		mem.copy(rawptr(buf), rawptr(raw_data(s)), n)
	}
	buf[n] = 0
	return cast(cstring)buf
}

free_cstring :: proc(s: cstring) {
	free(cast(rawptr)s)
}

MAX_QUEUED_FDS :: 1024
MAX_DFS_DEPTH :: 64

report_open_error :: proc(shared: ^Shared, path: cstring) {
	sync.atomic_store_explicit(&shared.had_error, 1, .Relaxed)
	fmt.eprintfln("odu: cannot open '%s'", path)
}

// Reserve one slot of the global open-FD budget *before* opening a child, so
// that queued + in-flight directory FDs can never exceed MAX_QUEUED_FDS.
reserve_queued_fd :: proc(shared: ^Shared) -> bool {
	old := sync.atomic_add_explicit(&shared.queued_fds, 1, .Relaxed)
	if old >= MAX_QUEUED_FDS {
		sync.atomic_add_explicit(&shared.queued_fds, -1, .Relaxed)
		return false
	}
	return true
}

release_queued_fd :: proc(shared: ^Shared) {
	sync.atomic_add_explicit(&shared.queued_fds, -1, .Relaxed)
}

// Open a child directory by name and close over TOCTOU: O_NOFOLLOW ensures a
// symlink swapped in after the bulk/readdir sweep can neither escape the tree
// nor create a loop. EMFILE/ENFILE are retried (after waking the other workers
// so they drain their queued descriptors) instead of silently dropping a
// whole subtree.
open_child_dir :: proc(w: ^Worker, dirfd: c.int, name: cstring) -> c.int {
	for attempt := 0; attempt < 4; attempt += 1 {
		fd := sys_openat(dirfd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
		if fd >= 0 {
			return fd
		}
		err := posix.errno()
		if err != .EMFILE && err != .ENFILE {
			report_open_error(w.shared, name)
			return -1
		}
		sync.cond_broadcast(&w.shared.cond)
	}
	report_open_error(w.shared, name)
	return -1
}

process_dir_bulk :: proc(w: ^Worker, fd: c.int, depth: int) {
	// fd_owned is cleared when the descriptor is handed to fdopendir/closedir
	// by the readdir fallback, so it is never closed twice.
	fd_owned := true
	defer {
		if fd_owned {
			sys_close(fd)
		}
	}

	fileattr := ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE
	if w.shared.json {
		fileattr |= ATTR_FILE_TOTALSIZE
	}
	alist := Attrlist{
		bitmapcount = ATTR_BIT_MAP_COUNT,
		commonattr  = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID,
		fileattr    = fileattr,
	}

	saved_arena := len(w.name_arena)
	child_start := len(w.offsets)
	saved_spill := len(w.spill)
	defer {
		resize(&w.name_arena, saved_arena)
		resize(&w.offsets, child_start)
		resize(&w.spill, saved_spill)
	}

	processed := false
	bulk_failed := false
	for {
		n := getattrlistbulk(fd, &alist, rawptr(raw_data(w.buf)), c.size_t(len(w.buf)), 0)
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			bulk_failed = true
			break
		}
		if n == 0 {
			break
		}
		processed = true
		buf_end := uintptr(raw_data(w.buf)) + uintptr(len(w.buf))
		rec := uintptr(raw_data(w.buf))
		for i := 0; i < int(n); i += 1 {
			if buf_end - rec < 4 {
				break
			}
			entry_len := (cast(^u32)rec)^
			if entry_len == 0 {
				break
			}
			if entry_len < 4 + size_of(Attribute_Set) {
				break
			}
			entry_end := rec + uintptr(entry_len)
			if entry_end > buf_end {
				break
			}
			p := rec + 4
			returned := (cast(^Attribute_Set)p)^
			p += uintptr(size_of(Attribute_Set))

			name_ptr: rawptr = nil
			name_len := 0
			if (returned.commonattr & ATTR_CMN_NAME) != 0 {
				if entry_end - p < size_of(Attrreference) {
					break
				}
				ref := cast(^Attrreference)p
				if ref.dataoffset < 0 {
					break
				}
				name_start := p + uintptr(ref.dataoffset)
				nlen := uintptr(ref.length)
				if name_start > entry_end || nlen > entry_end - name_start {
					break
				}
				name_ptr = rawptr(name_start)
				if nlen > 0 {
					name_len = int(nlen - 1)
				}
				p += uintptr(size_of(Attrreference))
			}

			dev: i64 = 0
			if (returned.commonattr & ATTR_CMN_DEVID) != 0 {
				if entry_end - p < 4 {
					break
				}
				dev = i64((cast(^i32)p)^)
				p += 4
			}

			objtype: u32 = 0
			if (returned.commonattr & ATTR_CMN_OBJTYPE) != 0 {
				if entry_end - p < 4 {
					break
				}
				objtype = (cast(^u32)p)^
				p += 4
			}

			ino: u64 = 0
			if (returned.commonattr & ATTR_CMN_FILEID) != 0 {
				if entry_end - p < 8 {
					break
				}
				mem.copy_non_overlapping(rawptr(&ino), rawptr(p), 8)
				p += 8
			}

			nlink: u32 = 1
			total_size: i64 = 0
			alloc_size: i64 = 0
			if (returned.fileattr & ATTR_FILE_LINKCOUNT) != 0 {
				if entry_end - p < 4 {
					break
				}
				nlink = (cast(^u32)p)^
				p += 4
			}
			if (returned.fileattr & ATTR_FILE_TOTALSIZE) != 0 {
				if entry_end - p < 8 {
					break
				}
				mem.copy_non_overlapping(rawptr(&total_size), rawptr(p), 8)
				p += 8
			}
			if (returned.fileattr & ATTR_FILE_ALLOCSIZE) != 0 {
				if entry_end - p < 8 {
					break
				}
				mem.copy_non_overlapping(rawptr(&alloc_size), rawptr(p), 8)
				p += 8
			}

			if objtype == VDIR {
				if w.shared.stat_dirs && (returned.fileattr & ATTR_FILE_ALLOCSIZE) == 0 && name_ptr != nil {
					st: posix.stat_t
					if posix.fstatat(posix.FD(fd), cast(cstring)name_ptr, &st, posix.AT_Flags{.SYMLINK_NOFOLLOW}) == .OK {
						alloc_size = i64(st.st_blocks) * 512
						total_size = i64(st.st_size)
					}
				}
				w.dirs += 1
				if alloc_size > 0 {
					w.disk += alloc_size
				}
				if name_ptr != nil {
					off := len(w.name_arena)
					append(&w.offsets, off)
					if name_len > 0 {
						append(&w.name_arena, ..mem.slice_ptr(cast(^u8)name_ptr, name_len))
					}
					append(&w.name_arena, 0)
				}
			} else {
				if objtype == VLNK {
					w.symlinks += 1
				} else if objtype == VREG {
					w.files += 1
				}
				if nlink > 1 && ino != 0 {
					append(&w.hardlinks, Hardlink_Entry{dev = dev, ino = ino, alloc = alloc_size, apparent = total_size})
				} else {
					if alloc_size > 0 {
						w.disk += alloc_size
					}
					if total_size > 0 {
						w.apparent += total_size
					}
				}
			}

			rec = entry_end
		}
	}

	if bulk_failed {
		if !processed && posix.lseek(posix.FD(fd), 0, .SET) >= 0 {
			// getattrlistbulk is unusable here (EIO/ENOTSUP/...). Rewind and hand
			// this directory to the readdir path, which takes ownership of fd.
			fd_owned = false
			process_dir_readdir(w, fd, depth)
			return
		}
		fmt.eprintln("odu: cannot read directory")
		sync.atomic_store_explicit(&w.shared.had_error, 1, .Seq_Cst)
	}

	shared := w.shared
	children_end := len(w.offsets)
	child_count := children_end - child_start

	if child_count > 1 {
		waiting_hint := sync.atomic_load_explicit(&shared.waiting, .Relaxed)
		queued_hint := sync.atomic_load_explicit(&shared.queued, .Relaxed)
		if waiting_hint > 0 || (depth < MAX_DFS_DEPTH && queued_hint < shared.num_workers * 6) {
			spill_count := child_count - 1
			opened := 0
			consumed := 0
			for i := 0; i < spill_count; i += 1 {
				// Reserve the budget slot *before* openat: the total number of
				// queued + in-flight directory FDs across all workers can then
				// never exceed MAX_QUEUED_FDS.
				if !reserve_queued_fd(shared) {
					break
				}
				consumed += 1
				off := w.offsets[child_start + i]
				cname := cast(cstring)(&w.name_arena[off])
				child_fd := open_child_dir(w, fd, cname)
				if child_fd < 0 {
					release_queued_fd(shared)
					continue
				}
				append(&w.spill, Work_Item{fd = child_fd})
				opened += 1
			}
			// Children not attempted here are handled by the direct loop below.
			spill_count = consumed
			if opened > 0 {
				should_wake := false
				sync.mutex_lock(&shared.mutex)
				for j := saved_spill; j < len(w.spill); j += 1 {
					append(&shared.queue, w.spill[j])
					sync.atomic_add_explicit(&shared.queued, 1, .Relaxed)
				}
				should_wake = sync.atomic_load_explicit(&shared.waiting, .Relaxed) > 0
				sync.mutex_unlock(&shared.mutex)
				if should_wake {
					sync.cond_broadcast(&shared.cond)
				}
			}
			for ci := child_start + spill_count; ci < children_end; ci += 1 {
				off := w.offsets[ci]
				cname := cast(cstring)(&w.name_arena[off])
				child_fd := open_child_dir(w, fd, cname)
				if child_fd < 0 {
					continue
				}
				if depth >= MAX_DFS_DEPTH {
					// Never recurse past MAX_DFS_DEPTH: the worker loop picks this
					// child up iteratively at depth 0.
					append(&w.local_queue, Work_Item{fd = child_fd})
					continue
				}
				process_dir_bulk(w, child_fd, depth + 1)
			}
			return
		}
	}

	for ci := child_start; ci < children_end; ci += 1 {
		off := w.offsets[ci]
		cname := cast(cstring)(&w.name_arena[off])
		child_fd := open_child_dir(w, fd, cname)
		if child_fd < 0 {
			w.errors += 1
			continue
		}
		if depth >= MAX_DFS_DEPTH {
			// Enforced before recursing: stack depth never exceeds MAX_DFS_DEPTH.
			append(&w.local_queue, Work_Item{fd = child_fd})
			continue
		}
		process_dir_bulk(w, child_fd, depth + 1)
	}
}

process_dir_readdir :: proc(w: ^Worker, fd: c.int, depth: int) {
	dirp := sys_fdopendir(fd)
	if dirp == nil {
		w.errors += 1
		sys_close(fd)
		return
	}
	defer posix.closedir(dirp)

	saved_arena := len(w.name_arena)
	child_start := len(w.offsets)
	saved_spill := len(w.spill)
	defer {
		resize(&w.name_arena, saved_arena)
		resize(&w.offsets, child_start)
		resize(&w.spill, saved_spill)
	}

	for {
		ent := posix.readdir(dirp)
		if ent == nil {
			break
		}
		name_ptr := rawptr(&ent.d_name[0])
		name_len := int(ent.d_namelen)
		if name_len == 0 {
			name_len = int(strlen(cast(cstring)name_ptr))
		}
		name_bytes := cast([^]u8)name_ptr
		name := cast(cstring)name_ptr
		if (name_len == 1 && name_bytes[0] == '.') || (name_len == 2 && name_bytes[0] == '.' && name_bytes[1] == '.') {
			continue
		}
		st: posix.stat_t
		if posix.fstatat(posix.FD(fd), name, &st, posix.AT_Flags{.SYMLINK_NOFOLLOW}) != .OK {
			continue
		}
		alloc_size := i64(st.st_blocks) * 512
		total_size := i64(st.st_size)
		if posix.S_ISDIR(st.st_mode) {
			w.dirs += 1
			if alloc_size > 0 {
				w.disk += alloc_size
			}
			off := len(w.name_arena)
			append(&w.offsets, off)
			if name_len > 0 {
				append(&w.name_arena, ..mem.slice_ptr(cast(^u8)name_ptr, name_len))
			}
			append(&w.name_arena, 0)
		} else {
			if posix.S_ISLNK(st.st_mode) {
				w.symlinks += 1
			} else if posix.S_ISREG(st.st_mode) {
				w.files += 1
			}
			if u32(st.st_nlink) > 1 {
				append(&w.hardlinks, Hardlink_Entry{
					dev      = i64(st.st_dev),
					ino      = u64(st.st_ino),
					alloc    = alloc_size,
					apparent = total_size,
				})
			} else {
				if alloc_size > 0 {
					w.disk += alloc_size
				}
				if total_size > 0 {
					w.apparent += total_size
				}
			}
		}
	}

	shared := w.shared
	children_end := len(w.offsets)
	child_count := children_end - child_start

	if child_count > 1 {
		waiting_hint := sync.atomic_load_explicit(&shared.waiting, .Relaxed)
		queued_hint := sync.atomic_load_explicit(&shared.queued, .Relaxed)
		if waiting_hint > 0 || (depth < MAX_DFS_DEPTH && queued_hint < shared.num_workers * 6) {
			spill_count := child_count - 1
			opened := 0
			consumed := 0
			for i := 0; i < spill_count; i += 1 {
				// Reserve the budget slot *before* openat: queued + in-flight
				// directory FDs can then never exceed MAX_QUEUED_FDS.
				if !reserve_queued_fd(shared) {
					break
				}
				consumed += 1
				off := w.offsets[child_start + i]
				cname := cast(cstring)(&w.name_arena[off])
				child_fd := open_child_dir(w, fd, cname)
				if child_fd < 0 {
					release_queued_fd(shared)
					continue
				}
				append(&w.spill, Work_Item{fd = child_fd})
				opened += 1
			}
			// Children not attempted here are handled by the direct loop below.
			spill_count = consumed
			if opened > 0 {
				should_wake := false
				sync.mutex_lock(&shared.mutex)
				for j := saved_spill; j < len(w.spill); j += 1 {
					append(&shared.queue, w.spill[j])
					sync.atomic_add_explicit(&shared.queued, 1, .Relaxed)
				}
				should_wake = sync.atomic_load_explicit(&shared.waiting, .Relaxed) > 0
				sync.mutex_unlock(&shared.mutex)
				if should_wake {
					sync.cond_broadcast(&shared.cond)
				}
			}
			for ci := child_start + spill_count; ci < children_end; ci += 1 {
				off := w.offsets[ci]
				cname := cast(cstring)(&w.name_arena[off])
				child_fd := open_child_dir(w, fd, cname)
				if child_fd < 0 {
					continue
				}
				if depth >= MAX_DFS_DEPTH {
					// Never recurse past MAX_DFS_DEPTH: the worker loop picks this
					// child up iteratively at depth 0.
					append(&w.local_queue, Work_Item{fd = child_fd})
					continue
				}
				process_dir_readdir(w, child_fd, depth + 1)
			}
			return
		}
	}

	for ci := child_start; ci < children_end; ci += 1 {
		off := w.offsets[ci]
		cname := cast(cstring)(&w.name_arena[off])
		child_fd := open_child_dir(w, fd, cname)
		if child_fd < 0 {
			w.errors += 1
			continue
		}
		if depth >= MAX_DFS_DEPTH {
			// Enforced before recursing: stack depth never exceeds MAX_DFS_DEPTH.
			append(&w.local_queue, Work_Item{fd = child_fd})
			continue
		}
		process_dir_readdir(w, child_fd, depth + 1)
	}
}

process_path :: proc(w: ^Worker, path: cstring) {
	fd := sys_open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
	if fd < 0 {
		report_open_error(w.shared, path)
		free_cstring(path)
		return
	}
	free_cstring(path)
	if w.shared.readdir {
		process_dir_readdir(w, fd, 0)
	} else {
		process_dir_bulk(w, fd, 0)
	}
}

worker_run :: proc(w: ^Worker) {
	_ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
	shared := w.shared
	for {
		item: Work_Item
		done := false

		if len(w.local_queue) > 0 {
			item = pop(&w.local_queue)
		} else {
			sync.mutex_lock(&shared.mutex)
			for {
				if len(shared.queue) > 0 {
					batch := 1
					if len(shared.queue) > shared.num_workers {
						batch = 4
					}
					item = pop(&shared.queue)
					sync.atomic_sub_explicit(&shared.queued, 1, .Relaxed)
					if item.fd >= 0 {
						sync.atomic_sub_explicit(&shared.queued_fds, 1, .Relaxed)
					}
					for b := 1; b < batch && len(shared.queue) > 0; b += 1 {
						extra := pop(&shared.queue)
						sync.atomic_sub_explicit(&shared.queued, 1, .Relaxed)
						if extra.fd >= 0 {
							sync.atomic_sub_explicit(&shared.queued_fds, 1, .Relaxed)
						}
						append(&w.local_queue, extra)
					}
					shared.active += 1
					break
				}
				if shared.active == 0 {
					sync.cond_broadcast(&shared.cond)
					done = true
					break
				}
				sync.atomic_add_explicit(&shared.waiting, 1, .Relaxed)
				sync.cond_wait(&shared.cond, &shared.mutex)
				sync.atomic_sub_explicit(&shared.waiting, 1, .Relaxed)
			}
			sync.mutex_unlock(&shared.mutex)
		}

		if done {
			break
		}

		if item.fd >= 0 {
			if shared.readdir {
				process_dir_readdir(w, item.fd, 0)
			} else {
				process_dir_bulk(w, item.fd, 0)
			}
		} else {
			process_path(w, item.path)
		}

		if len(w.local_queue) == 0 {
			should_wake := false
			sync.mutex_lock(&shared.mutex)
			shared.active -= 1
			if shared.active == 0 {
				should_wake = sync.atomic_load_explicit(&shared.waiting, .Relaxed) > 0
			}
			sync.mutex_unlock(&shared.mutex)
			if should_wake {
				sync.cond_broadcast(&shared.cond)
			}
		}
	}
}

worker_thread_proc :: proc(data: rawptr) {
	worker_run(cast(^Worker)data)
}

dedup_hardlinks :: proc(workers: []Worker, total_disk: ^i64, total_apparent: ^i64) {
	count := 0
	for i := 0; i < len(workers); i += 1 {
		count += len(workers[i].hardlinks)
	}
	if count == 0 {
		return
	}
	size := 16
	for size < count * 2 {
		size <<= 1
	}
	table := make([]Hardlink_Slot, size)
	defer delete(table)
	mask := u64(size - 1)

	for i := 0; i < len(workers); i += 1 {
		for &e in workers[i].hardlinks {
			h := (u64(e.dev) * 0x9e3779b97f4a7c15) ~ (e.ino * 0xc2b2ae3d27d4eb4f)
			h = h ~ (h >> 33)
			h *= 0xff51afd7ed558ccd
			h = h ~ (h >> 33)
			idx := int(h & mask)
			for {
				slot := &table[idx]
				if !slot.used {
					slot.used = true
					slot.dev = e.dev
					slot.ino = e.ino
					slot.alloc = e.alloc
					slot.apparent = e.apparent
					break
				}
				if slot.dev == e.dev && slot.ino == e.ino {
					break
				}
				idx = (idx + 1) & int(mask)
			}
		}
	}

	for &slot in table {
		if slot.used {
			total_disk^ += slot.alloc
			total_apparent^ += slot.apparent
		}
	}
}

print_json_escaped :: proc(s: string) {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(s) + 8)
	defer strings.builder_destroy(&b)
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(&b, "\\\"")
		case '\\':
			strings.write_string(&b, "\\\\")
		case '\n':
			strings.write_string(&b, "\\n")
		case '\r':
			strings.write_string(&b, "\\r")
		case '\t':
			strings.write_string(&b, "\\t")
		case:
			if ch < 0x20 {
				fmt.sbprintf(&b, "\\u%04x", int(ch))
			} else {
				strings.write_byte(&b, ch)
			}
		}
	}
	fmt.print(strings.to_string(b))
}

print_result :: proc(root: string, total, disk, apparent, files, symlinks, dirs: i64, json, sk: bool) {
	if json {
		fmt.print("{\"root\":\"")
		print_json_escaped(root)
		fmt.printf(
			"\",\"total_bytes\":%d,\"disk_bytes\":%d,\"apparent_bytes\":%d,\"file_count\":%d,\"symlink_count\":%d,\"dir_count\":%d}}\n",
			total, disk, apparent, files, symlinks, dirs,
		)
	} else if sk {
		kib := (total + 1023) / 1024
		fmt.printf("%d\t%s\n", kib, root)
	} else {
		fmt.printf("%d bytes\t%s\n", total, root)
	}
}

scan_root :: proc(root: string, num: int, readdir, json, sk: bool) -> bool {
	root_c := dup_cstring(root)
	st: posix.stat_t
	if posix.lstat(root_c, &st) != .OK {
		fmt.eprintf("odu: %s: No such file or directory\n", root)
		free_cstring(root_c)
		return false
	}

	if !posix.S_ISDIR(st.st_mode) {
		disk := i64(st.st_blocks) * 512
		apparent := i64(st.st_size)
		files: i64 = 0
		symlinks: i64 = 0
		if posix.S_ISLNK(st.st_mode) {
			symlinks = 1
		} else if posix.S_ISREG(st.st_mode) {
			files = 1
		}
		free_cstring(root_c)
		print_result(root, disk, disk, apparent, files, symlinks, 0, json, sk)
		return true
	}

	root_disk := i64(st.st_blocks) * 512
	root_apparent: i64 = 0

	root_fd := sys_open(root_c, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
	free_cstring(root_c)
	if root_fd < 0 {
		fmt.eprintf("odu: %s: Permission denied\n", root)
		return false
	}

	shared: Shared
	shared.num_workers = num
	shared.readdir = readdir
	shared.stat_dirs = root_disk > 0
	shared.json = json
	append(&shared.queue, Work_Item{fd = root_fd})
	sync.atomic_store_explicit(&shared.queued, 1, .Relaxed)
	sync.atomic_store_explicit(&shared.queued_fds, 1, .Relaxed)

	workers := make([]Worker, num)
	defer {
		for i := 0; i < num; i += 1 {
			delete(workers[i].buf)
			delete(workers[i].hardlinks)
			delete(workers[i].name_arena)
			delete(workers[i].offsets)
			delete(workers[i].spill)
			delete(workers[i].local_queue)
		}
		delete(workers)
		delete(shared.queue)
	}
	for i := 0; i < num; i += 1 {
		workers[i].shared = &shared
		buf, _ := mem.alloc_bytes_non_zeroed(131072)
		workers[i].buf = buf
		reserve(&workers[i].name_arena, 16384)
	}

	if num == 1 {
		worker_run(&workers[0])
	} else {
		threads := make([]^thread.Thread, num - 1)
		for i := 1; i < num; i += 1 {
			threads[i - 1] = thread.create_and_start_with_data(rawptr(&workers[i]), worker_thread_proc)
		}
		worker_run(&workers[0])
		for t in threads {
			thread.join(t)
			thread.destroy(t)
		}
		delete(threads)
	}

	total_disk := root_disk
	total_apparent := root_apparent
	files: i64 = 0
	symlinks: i64 = 0
	dirs: i64 = 1
	total_errors: i64 = 0
	for i := 0; i < num; i += 1 {
		w := &workers[i]
		total_disk += w.disk
		total_apparent += w.apparent
		files += w.files
		symlinks += w.symlinks
		dirs += w.dirs
		total_errors += w.errors
	}
	dedup_hardlinks(workers, &total_disk, &total_apparent)
	if total_errors > 0 {
		fmt.eprintf("odu: %s: failed to read %d subdirector%s\n", root, total_errors, total_errors == 1 ? "y" : "ies")
	}

	print_result(root, total_disk, total_disk, total_apparent, files, symlinks, dirs, json, sk)
	had_err := total_errors > 0 || sync.atomic_load_explicit(&shared.had_error, .Relaxed) != 0
	return !had_err
}

main :: proc() {
	json := false
	sk := false
	readdir := false
	thread_opt := 0
	roots: [dynamic]string
	defer delete(roots)
	end_flags := false

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_flags && arg == "--" {
			end_flags = true
		} else if !end_flags && arg == "--json" {
			json = true
		} else if !end_flags && arg == "--readdir" {
			readdir = true
		} else if !end_flags && arg == "--no-tui" {
			// Default non-TUI summary.
		} else if !end_flags && (arg == "-s" || arg == "-k" || arg == "-sk" || arg == "-ks") {
			sk = true
		} else if !end_flags && (arg == "-j" || arg == "--threads") {
			if i + 1 >= len(args) {
				fmt.eprintf("odu: option '%s' requires an argument\n", arg)
				os.exit(1)
			}
			i += 1
			v, ok := strconv.parse_int(args[i])
			if !ok || v < 0 {
				fmt.eprintf("odu: invalid thread count '%s'\n", args[i])
				os.exit(1)
			}
			thread_opt = v
		} else if !end_flags && strings.has_prefix(arg, "--threads=") {
			val := arg[len("--threads="):]
			v, ok := strconv.parse_int(val)
			if !ok || v < 0 {
				fmt.eprintf("odu: invalid thread count '%s'\n", val)
				os.exit(1)
			}
			thread_opt = v
		} else if !end_flags && strings.has_prefix(arg, "-j") && len(arg) > 2 {
			val := arg[2:]
			v, ok := strconv.parse_int(val)
			if !ok || v < 0 {
				fmt.eprintf("odu: invalid thread count '%s'\n", val)
				os.exit(1)
			}
			thread_opt = v
		} else if !end_flags && strings.has_prefix(arg, "-") && len(arg) > 1 {
			fmt.eprintf("odu: unknown option '%s'\n", arg)
			os.exit(1)
		} else {
			append(&roots, arg)
		}
	}
	if len(roots) == 0 {
		append(&roots, ".")
	}

	rl: posix.rlimit
	if posix.getrlimit(.NOFILE, &rl) == .OK {
		target := posix.rlim_t(16384)
		if rl.rlim_max < target {
			target = rl.rlim_max
		}
		if rl.rlim_cur < target {
			rl.rlim_cur = target
			_ = posix.setrlimit(.NOFILE, &rl)
		}
	}

	num := thread_opt
	if num <= 0 {
		ncpu := int(sys_sysconf(58))
		num = ncpu + 2
		if num < 1 {
			num = 1
		}
		if num > 12 {
			num = 12
		}
	} else if num > 64 {
		num = 64
	}

	all_ok := true
	for r in roots {
		if !scan_root(r, num, readdir, json, sk) {
			all_ok = false
		}
	}
	if !all_ok {
		os.exit(1)
	}
}
