// Role: parallel __getdirentries64 walker and ignore-file matcher.
// Wiring: main.odin calls run; files go to search_file on the same worker.
package main

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(link_name = "__getdirentries64")
	getdirentries64 :: proc(fd: c.int, buf: rawptr, nbytes: c.size_t, basep: ^i64) -> c.ssize_t ---
	pthread_set_qos_class_self_np :: proc(qos_class: c.uint, relative_priority: c.int) -> c.int ---
}

VREG :: 1
VDIR :: 2

// === Section: Ignore rules (ignore_) ===

Rule_Kind :: enum u8 {
	Glob,
	Exact,
	Suffix,
	Prefix,
}

Rule :: struct {
	glob:                        string,
	kind:                        Rule_Kind,
	lit:                         string,
	negated, dir_only, anchored: bool,
}

Ignore :: struct {
	parent: ^Ignore,
	base:   int, // bytes to strip from a full path to make it relative
	rules:  [dynamic]Rule,
}

// Backtracking gitignore glob: `*`, `?`, `[...]`, `**` and `\` escapes.
ignore_glob :: proc(p, s: string) -> bool {
	p, s := p, s
	for len(p) > 0 {
		switch p[0] {
		case '*':
			if len(p) > 1 && p[1] == '*' {
				if len(p) == 2 {
					return true
				}
				if p[2] == '/' {
					rest := p[3:]
					if ignore_glob(rest, s) {
						return true
					}
					for i in 0 ..< len(s) {
						if s[i] == '/' && ignore_glob(rest, s[i + 1:]) {
							return true
						}
					}
					return false
				}
			}
			for i := 0; ; i += 1 {
				if ignore_glob(p[1:], s[i:]) {
					return true
				}
				if i >= len(s) || s[i] == '/' {
					return false
				}
			}
		case '?':
			if len(s) == 0 || s[0] == '/' {
				return false
			}
		case '[':
			if len(s) == 0 || s[0] == '/' {
				return false
			}
			i := 1
			negate := i < len(p) && (p[i] == '!' || p[i] == '^')
			if negate {
				i += 1
			}
			hit := false
			for start := i; i < len(p) && (p[i] != ']' || i == start); i += 1 {
				if i + 2 < len(p) && p[i + 1] == '-' && p[i + 2] != ']' {
					hit = hit || (s[0] >= p[i] && s[0] <= p[i + 2])
					i += 2
				} else {
					hit = hit || s[0] == p[i]
				}
			}
			if i >= len(p) || hit == negate {
				return false
			}
			p, s = p[i + 1:], s[1:]
			continue
		case:
			if p[0] == '\\' && len(p) > 1 {
				p = p[1:]
			}
			if len(s) == 0 || s[0] != p[0] {
				return false
			}
		}
		p, s = p[1:], s[1:]
	}
	return len(s) == 0
}

ignore_has_meta :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '*', '?', '[', '\\':
			return true
		}
	}
	return false
}

ignore_add_file :: proc(w: ^Worker, node: ^Ignore, dir, name: string) {
	path := strings.concatenate({dir, "" if strings.has_suffix(dir, "/") else "/", name})
	defer delete(path)
	cpath := strings.clone_to_cstring(path)
	defer delete(cpath)
	fd := sys_open(cpath, 0)
	if fd < 0 {
		return
	}
	defer sys_close(fd)
	data, ok := read_file(w, fd, false, false)
	if !ok {
		return
	}
	// Rules slice into text, which lives until exit.
	text := strings.clone(string(data))
	for line in strings.split_lines_iterator(&text) {
		s := strings.trim_right(line, "\r")
		// Trailing spaces/tabs are stripped unless escaped by an odd
		// number of backslashes; "\ " then becomes a literal space.
		for len(s) > 0 && (s[len(s) - 1] == ' ' || s[len(s) - 1] == '\t') {
			slashes := 0
			for i := len(s) - 2; i >= 0 && s[i] == '\\'; i -= 1 {
				slashes += 1
			}
			if slashes % 2 == 1 {
				break
			}
			s = s[:len(s) - 1]
		}
		if strings.contains(s, "\\ ") {
			unescaped, _ := strings.replace_all(s, "\\ ", " ")
			s = unescaped
		}
		if s == "" || s[0] == '#' {
			continue
		}
		r: Rule
		if s[0] == '!' {
			r.negated = true
			s = s[1:]
		}
		if strings.has_suffix(s, "/") {
			r.dir_only = true
			s = s[:len(s) - 1]
		}
		r.anchored = strings.index_byte(s, '/') >= 0
		r.glob = strings.trim_prefix(s, "/")
		g := r.glob
		if !ignore_has_meta(g) {
			r.kind = .Exact
			r.lit = g
		} else if len(g) > 0 && g[0] == '*' && !ignore_has_meta(g[1:]) && strings.index_byte(g[1:], '/') < 0 {
			r.kind = .Suffix
			r.lit = g[1:]
		} else if len(g) > 0 && g[len(g) - 1] == '*' && !ignore_has_meta(g[:len(g) - 1]) {
			r.kind = .Prefix
			r.lit = g[:len(g) - 1]
		} else {
			r.kind = .Glob
		}
		append(&node.rules, r)
	}
}

// The deepest matching level wins; within a level the last rule wins.
ignore_match :: proc(node: ^Ignore, path, name: string, is_dir: bool) -> bool {
	for n := node; n != nil; n = n.parent {
		#reverse for r in n.rules {
			if r.dir_only && !is_dir {
				continue
			}
			target := path[n.base:] if r.anchored else name
			matched := false
			switch r.kind {
			case .Exact:
				matched = target == r.lit
			case .Suffix:
				matched = len(target) >= len(r.lit) && target[len(target) - len(r.lit):] == r.lit && (!r.anchored || strings.index_byte(target[:len(target) - len(r.lit)], '/') < 0)
			case .Prefix:
				matched = len(target) >= len(r.lit) && target[:len(r.lit)] == r.lit && strings.index_byte(target[len(r.lit):], '/') < 0
			case .Glob:
				matched = ignore_glob(r.glob, target)
			}
			if matched {
				return !r.negated
			}
		}
	}
	return false
}

// === Section: Work queue and traversal (walk_) ===

BATCH_FILES :: 16

Job_Kind :: enum {
	Dir,
	File_Batch,
}

Job :: struct {
	kind:   Job_Kind,
	path:   string, // Dir
	ignore: ^Ignore, // Dir
	batch:  ^Dir_Batch, // File_Batch
	chunk:  int, // File_Batch
	in_git: bool, // Dir: this dir or an ancestor is inside a git repository
}

File_Span :: struct {
	off, len: int, // name span in Dir_Batch.names
}

// The files of one large directory, shared by the workers that search its chunks.
Dir_Batch :: struct {
	dir_prefix: string,
	dirfd:      c.int,
	names:      []u8, // NUL-terminated file names
	offs:       []File_Span,
	remaining:  int, // unfinished chunks; the last one frees the batch
}

Queue :: struct #align(128) {
	mutex:   sync.Mutex,
	cond:    sync.Cond,
	jobs:    [dynamic]Job,
	pending: int, // queued plus in progress
	_pad0:   [128]u8,
	// Atomic hints read without the lock, on their own cache line.
	queued:         int,
	waiting:        int,
	open_batch_fds: i32,
	_pad1:          [128]u8,
}

queue: Queue

walk_push :: proc(job: Job) {
	sync.mutex_lock(&queue.mutex)
	append(&queue.jobs, job)
	queue.pending += 1
	sync.atomic_store(&queue.queued, len(queue.jobs))
	should_wake := sync.atomic_load_explicit(&queue.waiting, .Relaxed) > 0
	sync.mutex_unlock(&queue.mutex)
	if should_wake {
		sync.cond_signal(&queue.cond)
	}
}

// Keeps work local unless other workers may starve.
walk_add :: proc(w: ^Worker, job: Job) {
	n := w.cfg.threads
	if n > 1 && (sync.atomic_load_explicit(&queue.waiting, .Relaxed) > 0 || sync.atomic_load_explicit(&queue.queued, .Relaxed) < n * 4) {
		walk_push(job)
	} else {
		append(&w.stack, job)
	}
}

walk_drain :: proc(w: ^Worker) {
	if w.cfg.threads == 1 {
		for len(w.stack) > 0 {
			job := pop(&w.stack)
			switch job.kind {
			case .Dir:
				walk_dir(w, job)
				delete(job.path)
			case .File_Batch:
				walk_batch(w, job.batch, job.chunk)
			}
		}
		flush_output(w)
		return
	}
	if w.cfg.threads > 1 {
		// QOS_CLASS_USER_INITIATED: keep workers on performance cores.
		pthread_set_qos_class_self_np(0x19, 0)
	}
	job: Job
	for {
		sync.mutex_lock(&queue.mutex)
		for len(queue.jobs) == 0 && queue.pending > 0 {
			sync.atomic_add(&queue.waiting, 1)
			sync.cond_wait(&queue.cond, &queue.mutex)
			sync.atomic_sub(&queue.waiting, 1)
		}
		if len(queue.jobs) == 0 {
			sync.mutex_unlock(&queue.mutex)
			break
		}
		job = pop(&queue.jobs)
		sync.atomic_store(&queue.queued, len(queue.jobs))
		sync.mutex_unlock(&queue.mutex)

		// The shared job stays pending until its local subtree is done.
		for {
			switch job.kind {
			case .Dir:
				walk_dir(w, job)
				delete(job.path)
			case .File_Batch:
				walk_batch(w, job.batch, job.chunk)
			}
			if len(w.stack) == 0 {
				break
			}
			// Donate the shallowest half of the stack to idle workers.
			if len(w.stack) > 1 && sync.atomic_load_explicit(&queue.waiting, .Relaxed) > 0 && sync.atomic_load_explicit(&queue.queued, .Relaxed) == 0 {
				half := len(w.stack) / 2
				sync.mutex_lock(&queue.mutex)
				for donated in w.stack[:half] {
					append(&queue.jobs, donated)
				}
				queue.pending += half
				sync.atomic_store(&queue.queued, len(queue.jobs))
				should_wake := sync.atomic_load_explicit(&queue.waiting, .Relaxed) > 0
				sync.mutex_unlock(&queue.mutex)
				rem := len(w.stack) - half
				copy(w.stack[:rem], w.stack[half:])
				non_zero_resize(&w.stack, rem)
				if should_wake {
					sync.cond_broadcast(&queue.cond)
				}
			}
			job = pop(&w.stack)
		}

		sync.mutex_lock(&queue.mutex)
		queue.pending -= 1
		done := queue.pending == 0
		should_wake := done && sync.atomic_load_explicit(&queue.waiting, .Relaxed) > 0
		sync.mutex_unlock(&queue.mutex)
		if should_wake {
			sync.cond_broadcast(&queue.cond)
		}
	}
	flush_output(w)
}

Entry :: struct {
	off, len: int, // name span in Worker.names
	kind:     u32,
}

clone_nul :: proc(s: string) -> string {
	buf := make([]u8, len(s) + 1)
	copy(buf[:len(s)], s)
	buf[len(s)] = 0
	return string(buf[:len(s)])
}

walk_batch :: proc(w: ^Worker, batch: ^Dir_Batch, chunk: int) {
	lo := chunk * BATCH_FILES
	hi := min(lo + BATCH_FILES, len(batch.offs))
	clear(&w.path)
	append(&w.path, batch.dir_prefix)
	base := len(w.path)
	for span in batch.offs[lo:hi] {
		resize(&w.path, base)
		append(&w.path, string(batch.names[span.off:][:span.len]))
		append(&w.path, 0)
		path := string(w.path[:len(w.path) - 1])
		search_file_at(w, batch.dirfd, cstring(raw_data(w.path[base:])), path, true)
	}
	if sync.atomic_sub(&batch.remaining, 1) == 1 {
		sys_close(batch.dirfd)
		sync.atomic_sub(&queue.open_batch_fds, 1)
		delete(batch.dir_prefix)
		delete(batch.names)
		delete(batch.offs)
		free(batch)
	}
}

// Takes ownership of dirfd and of the files in w.entries (more than BATCH_FILES).
// Publishes every chunk but the first, which runs on this worker.
walk_split :: proc(w: ^Worker, dirfd: c.int, dir_prefix: string) {
	if sync.atomic_load_explicit(&queue.open_batch_fds, .Relaxed) >= 1024 {
		// Too many queued batches already hold dirfds: search this
		// directory's files sequentially on the already-open fd.
		base := len(dir_prefix)
		for e in w.entries {
			resize(&w.path, base)
			append(&w.path, string(w.names[e.off:][:e.len]))
			append(&w.path, 0)
			path := string(w.path[:len(w.path) - 1])
			search_file_at(w, dirfd, cstring(raw_data(w.path[base:])), path, true)
		}
		sys_close(dirfd)
		return
	}
	sync.atomic_add(&queue.open_batch_fds, 1)
	batch := new(Dir_Batch)
	batch.dir_prefix = strings.clone(dir_prefix)
	batch.dirfd = dirfd
	batch.offs = make([]File_Span, len(w.entries))
	size := 0
	for e in w.entries {
		size += e.len + 1
	}
	batch.names = make([]u8, size) // zeroed, so every name is terminated
	off := 0
	for e, i in w.entries {
		copy(batch.names[off:], w.names[e.off:][:e.len])
		batch.offs[i] = {off, e.len}
		off += e.len + 1
	}
	chunks := (len(w.entries) + BATCH_FILES - 1) / BATCH_FILES
	batch.remaining = chunks

	sync.mutex_lock(&queue.mutex)
	// Reversed, so the LIFO queue hands chunks out in directory order.
	for chunk := chunks - 1; chunk >= 1; chunk -= 1 {
		append(&queue.jobs, Job{kind = .File_Batch, batch = batch, chunk = chunk})
	}
	queue.pending += chunks - 1
	sync.atomic_store(&queue.queued, len(queue.jobs))
	should_wake := sync.atomic_load_explicit(&queue.waiting, .Relaxed) > 0
	sync.mutex_unlock(&queue.mutex)
	if should_wake {
		sync.cond_broadcast(&queue.cond)
	}

	walk_batch(w, batch, 0)
}

walk_dir :: proc(w: ^Worker, job: Job) {
	cfg := w.cfg
	// Job paths are NUL-terminated.
	fd := sys_open(cstring(raw_data(job.path)), O_DIRECTORY)
	if fd < 0 {
		fmt.eprintfln("ogrep: %s: cannot open directory", job.path)
		sync.atomic_store_explicit(&g_io_error, 1, .Relaxed)
		return
	}

	// Collect the whole directory first: ignore files apply to all siblings.
	clear(&w.names)
	clear(&w.entries)
	seen_git, seen_gitignore, seen_ignore, seen_rgignore: bool
	base_dir: i64 = 0
	for {
		n := int(getdirentries64(fd, &w.bulk[0], c.size_t(len(w.bulk)), &base_dir))
		if n < 0 {
			sync.atomic_store_explicit(&g_io_error, 1, .Relaxed)
			break
		}
		if n == 0 {
			break
		}
		block := w.bulk[:]
		off := 0
		for off + 21 <= n {
			reclen := int(intrinsics.unaligned_load((^u16)(&block[off + 16])))
			if reclen < 21 {
				break
			}
			rec_end := off + reclen
			if rec_end > n {
				break
			}
			namlen := int(intrinsics.unaligned_load((^u16)(&block[off + 18])))
			dtype := block[off + 20]
			name_off := off + 21
			off = rec_end
			if namlen == 0 || name_off + namlen >= rec_end || block[name_off + namlen] != 0 {
				continue
			}
			name := string(block[name_off : name_off + namlen])
			if name == "." || name == ".." {
				continue
			}
			kind: u32 = 0
			switch dtype {
			case 8: // DT_REG
				kind = VREG
			case 4: // DT_DIR
				kind = VDIR
			case 0: // DT_UNKNOWN fallback
				st: posix.stat_t
				if posix.fstatat(posix.FD(fd), cstring(&block[name_off]), &st, {.SYMLINK_NOFOLLOW}) == .OK {
					if posix.S_ISREG(st.st_mode) {
						kind = VREG
					} else if posix.S_ISDIR(st.st_mode) {
						kind = VDIR
					}
				}
			}

			switch name {
			case ".git": seen_git = true
			case ".gitignore": seen_gitignore = kind == VREG
			case ".ignore": seen_ignore = kind == VREG
			case ".rgignore": seen_rgignore = kind == VREG
			}
			if name == ".git" && kind == VDIR && !cfg.hidden {
				continue
			}
			if (kind == VREG || kind == VDIR) && (cfg.hidden || name[0] != '.') {
				append(&w.entries, Entry{len(w.names), len(name), kind})
				append(&w.names, name)
			}
		}
	}

	slash := "" if strings.has_suffix(job.path, "/") else "/"
	ignore := job.ignore
	in_git := job.in_git || seen_git
	if !cfg.no_ignore && (seen_git || seen_ignore || seen_rgignore || (in_git && seen_gitignore)) {
		node := new(Ignore)
		node.parent = ignore
		node.base = len(job.path) + len(slash)
		// Lowest precedence first.
		if seen_git {
			ignore_add_file(w, node, job.path, ".git/info/exclude")
		}
		if in_git && seen_gitignore {
			ignore_add_file(w, node, job.path, ".gitignore")
		}
		if seen_ignore {
			ignore_add_file(w, node, job.path, ".ignore")
		}
		if seen_rgignore {
			ignore_add_file(w, node, job.path, ".rgignore")
		}
		ignore = node
	}

	clear(&w.path)
	append(&w.path, job.path)
	append(&w.path, slash)
	base := len(w.path)
	// Publish subdirectories before searching any file, so discovery never stalls.
	// Files to search are compacted to the front of w.entries.
	files := 0
	for e in w.entries {
		name := string(w.names[e.off:][:e.len])
		resize(&w.path, base)
		append(&w.path, name)
		append(&w.path, 0)
		path := string(w.path[:len(w.path) - 1])
		is_dir := e.kind == VDIR
		if ignore != nil && ignore_match(ignore, path, name, is_dir) {
			continue
		}
		if is_dir {
			walk_add(w, {kind = .Dir, path = clone_nul(path), ignore = ignore, in_git = in_git})
		} else if cfg.list_files {
			w.found = true
			emit_path(w, path)
			if len(w.out) >= FLUSH_AT {
				flush_output(w)
			}
		} else {
			w.entries[files] = e
			files += 1
		}
	}
	resize(&w.entries, files)

	if cfg.threads > 1 && files > BATCH_FILES {
		walk_split(w, fd, string(w.path[:base]))
		return
	}
	for e in w.entries {
		resize(&w.path, base)
		append(&w.path, string(w.names[e.off:][:e.len]))
		append(&w.path, 0)
		path := string(w.path[:len(w.path) - 1])
		search_file_at(w, fd, cstring(raw_data(w.path[base:])), path, true)
	}
	sys_close(fd)
}

walk_thread :: proc(t: ^thread.Thread) {
	walk_drain((^Worker)(t.data))
}

dir_has_dotgit :: proc(prefix: string) -> bool {
	p: string
	allocated := false
	if prefix != "" {
		p = strings.concatenate({prefix, "/.git"})
		allocated = true
	} else {
		p = "/.git"
	}
	defer if allocated {
		delete(p)
	}
	cpath := strings.clone_to_cstring(p)
	defer delete(cpath)
	fd := sys_open(cpath, 0)
	if fd >= 0 {
		sys_close(fd)
		return true
	}
	return false
}

// True when path, or any ancestor of it, contains a `.git` entry.
path_in_git :: proc(path: string) -> bool {
	abs: string
	owned := false
	if strings.has_prefix(path, "/") {
		abs = path
	} else {
		buf: [4096]u8
		if posix.getcwd(cast([^]c.char)&buf[0], c.size_t(len(buf))) == nil {
			abs = path
		} else {
			n := 0
			for n < len(buf) && buf[n] != 0 {
				n += 1
			}
			abs = strings.concatenate({string(buf[:n]), "/", path})
			owned = true
		}
	}
	defer if owned {
		delete(abs)
	}
	if dir_has_dotgit("") {
		return true
	}
	comps: [dynamic]string
	defer delete(comps)
	for part in strings.split(abs, "/") {
		if part == "" || part == "." {
			continue
		}
		if part == ".." {
			if len(comps) > 0 {
				pop(&comps)
			}
			continue
		}
		append(&comps, part)
	}
	cur: string
	defer delete(cur)
	for c in comps {
		next := strings.concatenate({cur, "/", c})
		if cur != "" {
			delete(cur)
		}
		cur = next
		if dir_has_dotgit(cur) {
			return true
		}
	}
	return false
}

// Returns the process exit code.
run :: proc(cfg: ^Config, paths: []string) -> int {
	// Batched directories stay open until their last chunk is searched.
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) == .OK {
		target := min(limit.rlim_max, posix.rlim_t(16384))
		if limit.rlim_cur < target {
			limit.rlim_cur = target
			_ = posix.setrlimit(.NOFILE, &limit)
		}
	}

	files: [dynamic]string
	init_jobs: [dynamic]Job
	failed := false
	dirs := 0
	has_stdin := false
	for p in paths {
		if p == "-" {
			has_stdin = true
			continue
		}
		cpath := strings.clone_to_cstring(p)
		if fd := sys_open(cpath, O_DIRECTORY); fd >= 0 {
			sys_close(fd)
			append(&init_jobs, Job{kind = .Dir, path = clone_nul(p), in_git = path_in_git(p)})
			dirs += 1
		} else if file := sys_open(cpath, 0); file >= 0 {
			sys_close(file)
			append(&files, p)
		} else {
			fmt.eprintfln("ogrep: %s: No such file or directory", p)
			failed = true
		}
	}
	switch cfg.filename_mode {
	case .Always:
		cfg.with_filename = true
	case .Never:
		cfg.with_filename = false
	case .Auto:
		cfg.with_filename = dirs > 0 || len(paths) > 1
	}
	if dirs == 0 {
		cfg.threads = 1
	}

	workers := make([]Worker, cfg.threads)
	for &w in workers {
		if !worker_init(&w, cfg) {
			fmt.eprintfln("ogrep: invalid pattern: %s", cfg.pattern)
			return 2
		}
	}

	main_worker := &workers[0]
	for job in init_jobs {
		if cfg.threads == 1 {
			append(&main_worker.stack, job)
		} else {
			walk_push(job)
		}
	}
	delete(init_jobs)
	for p in files {
		if cfg.list_files {
			main_worker.found = true
			emit_path(main_worker, p)
		} else {
			// The view keeps the NUL terminator that search_file needs.
			search_file(main_worker, clone_nul(p), false)
		}
	}
	if has_stdin && !cfg.list_files {
		search_stdin(main_worker)
	}
	flush_output(main_worker)

	threads := make([]^thread.Thread, cfg.threads - 1)
	for &t, i in threads {
		t = thread.create(walk_thread)
		t.data = &workers[i + 1]
		thread.start(t)
	}
	walk_drain(main_worker)
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}

	found := false
	for &w in workers {
		found = found || w.found
		if !cfg.list_files {
			matcher_destroy(&w.matcher)
		}
	}
	if failed || sync.atomic_load_explicit(&g_io_error, .Relaxed) != 0 {
		return 2
	}
	return 0 if found || cfg.list_files else 1
}
