// Role: ogrep CLI, file reading, binary detection and gzip streaming.
// Wiring: walk.odin traverses and calls search_file; match.odin matches.
package main

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:os"
import "core:simd"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"

foreign import libc "system:c"
foreign import zlib "system:z"

@(default_calling_convention = "c")
foreign libc {
	@(link_name = "open$NOCANCEL")
	sys_open :: proc(path: cstring, flags: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "read$NOCANCEL")
	sys_read :: proc(fd: c.int, buf: rawptr, n: c.size_t) -> int ---
	@(link_name = "write$NOCANCEL")
	sys_write :: proc(fd: c.int, buf: rawptr, n: c.size_t) -> int ---
	@(link_name = "close$NOCANCEL")
	sys_close :: proc(fd: c.int) -> c.int ---
	@(link_name = "__error")
	sys_errno :: proc() -> ^c.int ---
	isatty :: proc(fd: c.int) -> c.int ---
	sysctlbyname :: proc(name: cstring, oldp: rawptr, oldlenp: ^c.size_t, newp: rawptr, newlen: c.size_t) -> c.int ---
}

@(default_calling_convention = "c")
foreign zlib {
	gzopen :: proc(path: cstring, mode: cstring) -> rawptr ---
	gzbuffer :: proc(file: rawptr, size: c.uint) -> c.int ---
	gzread :: proc(file: rawptr, buf: rawptr, len: c.uint) -> c.int ---
	gzclose :: proc(file: rawptr) -> c.int ---
}

O_DIRECTORY :: c.int(0x00100000)
AT_FDCWD :: c.int(-2)
CHUNK :: 256 * 1024
FLUSH_AT :: 60000
HEAD :: 65536
BULK :: 16384

Filename_Mode :: enum {
	Auto,
	Always,
	Never,
}

Config :: struct {
	pattern:       string,
	fixed, pcre:   bool,
	ignore_case:   bool,
	count:         bool,
	files_only:    bool,
	list_files:    bool,
	search_zip:    bool,
	text:          bool,
	hidden:        bool,
	no_ignore:     bool,
	line_number:   bool,
	invert:        bool,
	word:          bool,
	filename_mode: Filename_Mode,
	with_filename: bool,
	threads:       int,
}

Worker :: struct #align(128) {
	cfg:     ^Config,
	matcher: Matcher,
	out:     [dynamic]u8,
	data:    [dynamic]u8,
	path:    [dynamic]u8,
	prefix:  [dynamic]u8,
	found:   bool,
	// walk.odin scratch, reused across directories.
	stack:   [dynamic]Job,
	names:   [dynamic]u8,
	entries: [dynamic]Entry,
	bulk:    [BULK]u8,
	head:    [HEAD]u8,
}

// Own cache line: output locking must not false-share with queue state.
Out_Mutex :: struct #align(128) {
	mutex: sync.Mutex,
}
out_mutex: Out_Mutex
g_io_error: i32

flush_output :: proc(w: ^Worker) {
	if len(w.out) == 0 {
		return
	}
	locked := w.cfg.threads > 1
	if locked {
		sync.mutex_lock(&out_mutex.mutex)
	}
	defer if locked {
		sync.mutex_unlock(&out_mutex.mutex)
	}
	off := 0
	for off < len(w.out) {
		rem := len(w.out) - off
		n := sys_write(1, &w.out[off], c.size_t(rem))
		if n < 0 && sys_errno() != nil && sys_errno()^ == 4 { // EINTR
			continue
		}
		if n <= 0 {
			break
		}
		off += n
	}
	clear(&w.out)
}

is_binary :: proc(data: []u8) -> bool {
	n := len(data)
	i := 0
	zero: #simd[16]u8
	for ; i + 64 <= n; i += 64 {
		v0 := intrinsics.unaligned_load((^#simd[16]u8)(&data[i]))
		v1 := intrinsics.unaligned_load((^#simd[16]u8)(&data[i + 16]))
		v2 := intrinsics.unaligned_load((^#simd[16]u8)(&data[i + 32]))
		v3 := intrinsics.unaligned_load((^#simd[16]u8)(&data[i + 48]))
		eq := (simd.lanes_eq(v0, zero) | simd.lanes_eq(v1, zero)) | (simd.lanes_eq(v2, zero) | simd.lanes_eq(v3, zero))
		if simd.reduce_or(eq) != 0 {
			return true
		}
	}
	for ; i + 16 <= n; i += 16 {
		v := intrinsics.unaligned_load((^#simd[16]u8)(&data[i]))
		if simd.reduce_or(simd.lanes_eq(v, zero)) != 0 {
			return true
		}
	}
	for ; i < n; i += 1 {
		if data[i] == 0 {
			return true
		}
	}
	return false
}

// Reads fd into w.head (small files) or w.data. ok is false on read errors and
// on binary files when skip_binary is set. `regular` means a short first read is EOF.
read_file :: proc(w: ^Worker, fd: c.int, regular, skip_binary: bool) -> (data: []u8, ok: bool) {
	n := sys_read(fd, &w.head[0], c.size_t(HEAD))
	if n <= 0 {
		if n < 0 {
			sync.atomic_store_explicit(&g_io_error, 1, .Relaxed)
		}
		return nil, n == 0
	}
	if skip_binary && regular && is_binary(w.head[:n]) {
		return nil, false
	}
	if regular && n < HEAD {
		return w.head[:n], true
	}

	st: posix.stat_t
	size := 0
	if posix.fstat(posix.FD(fd), &st) == .OK {
		size = int(st.st_size)
	}
	// One spare byte lets the EOF read happen without growing.
	non_zero_resize(&w.data, max(size + 1, 2 * HEAD))
	copy(w.data[:n], w.head[:n])
	used := n
	for {
		if used == len(w.data) {
			non_zero_resize(&w.data, len(w.data) * 2)
		}
		rem := len(w.data) - used
		got := sys_read(fd, &w.data[used], c.size_t(rem))
		if got < 0 {
			sync.atomic_store_explicit(&g_io_error, 1, .Relaxed)
			return nil, false
		}
		if got == 0 {
			break
		}
		used += got
	}
	if skip_binary && is_binary(w.data[:used]) {
		return nil, false
	}
	return w.data[:used], true
}

emit_path :: proc(w: ^Worker, path: string) {
	append(&w.out, path)
	append(&w.out, '\n')
}

emit_count :: proc(w: ^Worker, prefix: string, n: int) {
	buf: [32]u8
	append(&w.out, prefix)
	append(&w.out, strconv.write_int(buf[:], i64(n), 10))
	append(&w.out, '\n')
}

// path must be NUL-terminated at path[len(path)].
search_file :: proc(w: ^Worker, path: string, regular: bool) {
	search_file_at(w, AT_FDCWD, cstring(raw_data(path)), path, regular)
}

// name is opened relative to dirfd; path is the NUL-terminated display path.
search_file_at :: proc(w: ^Worker, dirfd: c.int, name: cstring, path: string, regular: bool) {
	cfg := w.cfg
	fd := c.int(posix.openat(posix.FD(dirfd), name, {.CLOEXEC}))
	if fd < 0 {
		fmt.eprintfln("ogrep: %s: cannot open", path)
		sync.atomic_store_explicit(&g_io_error, 1, .Relaxed)
		return
	}
	defer sys_close(fd)

	clear(&w.prefix)
	if cfg.with_filename {
		append(&w.prefix, path)
		append(&w.prefix, ':')
	}
	prefix := string(w.prefix[:])

	if cfg.search_zip {
		magic: [2]u8
		// pread leaves the file offset alone, so no reopen is needed. Magic
		// decides, not the suffix: gzip without .gz decompresses here (before
		// the binary NUL check in read_file), plain text named .gz falls through.
		got := posix.pread(posix.FD(fd), raw_data(magic[:]), 2, 0)
		if got == 2 && magic[0] == 0x1f && magic[1] == 0x8b {
			w.matcher.line_no_start = 1
			search_gzip(w, path, prefix)
			return
		}
	}

	defer if cap(w.data) > 2 * 1024 * 1024 {
		delete(w.data)
		w.data = {}
	}
	data, ok := read_file(w, fd, regular, !cfg.text)
	if !ok || len(data) == 0 {
		return
	}
	w.matcher.line_no_start = 1
	n := matcher_search_buffer(&w.matcher, data, prefix, &w.out, cfg.count, cfg.files_only)
	if n > 0 {
		w.found = true
		if cfg.files_only {
			emit_path(w, path)
		} else if cfg.count {
			emit_count(w, prefix, n)
		}
	}
	if len(w.out) >= FLUSH_AT {
		flush_output(w)
	}
}

search_gzip :: proc(w: ^Worker, path, prefix: string) {
	cfg := w.cfg
	gz := gzopen(cstring(raw_data(path)), "rb")
	if gz == nil {
		return
	}
	defer gzclose(gz)
	gzbuffer(gz, CHUNK)

	total, carry := 0, 0
	first := true
	for {
		non_zero_resize(&w.data, carry + CHUNK)
		n := int(gzread(gz, &w.data[carry], CHUNK))
		if n < 0 {
			fmt.eprintfln("ogrep: %s: gzip read error", path)
			sync.atomic_store_explicit(&g_io_error, 1, .Relaxed)
			break
		}
		used := carry + n
		if used == 0 {
			break
		}
		if first && !cfg.text && is_binary(w.data[:used]) {
			return
		}
		first = false
		end := used
		if n > 0 {
			for end > 0 && w.data[end - 1] != '\n' {
				end -= 1
			}
		}
		if end > 0 {
			total += matcher_search_lines(&w.matcher, w.data[:end], prefix, &w.out, cfg.count, cfg.files_only)
		}
		carry = used - end
		if carry > 0 && end > 0 {
			copy(w.data[:carry], w.data[end:used])
		}
		if n == 0 || (cfg.files_only && total > 0) {
			break
		}
		// Mid-file flush only when no other worker can interleave.
		if cfg.threads == 1 && len(w.out) >= FLUSH_AT {
			flush_output(w)
		}
	}
	if total > 0 {
		w.found = true
		if cfg.files_only {
			emit_path(w, path)
		} else if cfg.count {
			emit_count(w, prefix, total)
		}
	}
}

search_stdin :: proc(w: ^Worker) {
	cfg := w.cfg
	clear(&w.prefix)
	if cfg.with_filename {
		append(&w.prefix, "<stdin>:")
	}
	prefix := string(w.prefix[:])
	data, ok := read_file(w, 0, false, !cfg.text)
	if !ok || len(data) == 0 {
		return
	}
	w.matcher.line_no_start = 1
	n := matcher_search_buffer(&w.matcher, data, prefix, &w.out, cfg.count, cfg.files_only)
	if n > 0 {
		w.found = true
		if cfg.files_only {
			emit_path(w, "<stdin>")
		} else if cfg.count {
			emit_count(w, prefix, n)
		}
	}
	if len(w.out) >= FLUSH_AT {
		flush_output(w)
	}
}

worker_init :: proc(w: ^Worker, cfg: ^Config) -> bool {
	w.cfg = cfg
	if cfg.list_files {
		return true
	}
	pattern := cfg.pattern
	wrapped: string
	defer if len(wrapped) > 0 {
		delete(wrapped)
	}
	if cfg.word && !cfg.fixed {
		wrapped = strings.concatenate({"\\b(?:", cfg.pattern, ")\\b"})
		pattern = wrapped
	}
	ok: bool
	w.matcher, ok = matcher_compile(pattern, cfg.fixed, cfg.pcre, cfg.ignore_case)
	if !ok {
		return false
	}
	w.matcher.invert = cfg.invert
	w.matcher.line_number = cfg.line_number
	w.matcher.word = w.matcher.word || (cfg.word && cfg.fixed)
	w.matcher.line_no_start = 1
	return true
}

die :: proc(msg: string, arg: string) -> ! {
	fmt.eprintfln("ogrep: %s: %s", msg, arg)
	os.exit(2)
}

parse_threads :: proc(s: string) -> int {
	n, ok := strconv.parse_int(s, 10)
	if !ok || n < 0 {
		die("invalid thread count", s)
	}
	if n > 0 {
		n = clamp(n, 1, 64)
	}
	return n
}

main :: proc() {
	cfg: Config
	positional: [dynamic]string
	no_flags: bool

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if no_flags || len(a) < 2 || a[0] != '-' {
			append(&positional, a)
			continue
		}
		switch a {
		case "--": no_flags = true
		case "--fixed-strings": cfg.fixed = true
		case "--pcre2": cfg.pcre = true
		case "--count": cfg.count = true
		case "--files-with-matches": cfg.files_only = true
		case "--files": cfg.list_files = true
		case "--search-zip": cfg.search_zip = true
		case "--ignore-case": cfg.ignore_case = true
		case "--with-filename": cfg.filename_mode = .Always
		case "--no-filename": cfg.filename_mode = .Never
		case "--line-number": cfg.line_number = true
		case "--invert-match": cfg.invert = true
		case "--word-regexp": cfg.word = true
		case "--hidden": cfg.hidden = true
		case "--no-ignore": cfg.no_ignore = true
		case "--text": cfg.text = true
		case "--threads":
			i += 1
			if i >= len(args) {
				die("missing value", a)
			}
			cfg.threads = parse_threads(args[i])
		case:
			if strings.has_prefix(a, "--threads=") {
				cfg.threads = parse_threads(a[len("--threads="):])
				continue
			}
			if a[1] == '-' {
				die("unknown flag", a)
			}
			short: for k := 1; k < len(a); k += 1 {
				switch a[k] {
				case 'F': cfg.fixed = true
				case 'P': cfg.pcre = true
				case 'c': cfg.count = true
				case 'l': cfg.files_only = true
				case 'z': cfg.search_zip = true
				case 'i': cfg.ignore_case = true
				case 'H': cfg.filename_mode = .Always
				case 'h': cfg.filename_mode = .Never
				case 'n': cfg.line_number = true
				case 'v': cfg.invert = true
				case 'w': cfg.word = true
				case 'a': cfg.text = true
				case 'j':
					value := a[k + 1:]
					if value == "" {
						i += 1
						if i >= len(args) {
							die("missing value", a)
						}
						value = args[i]
					}
					cfg.threads = parse_threads(value)
					break short
				case:
					die("unknown flag", a)
				}
			}
		}
	}

	paths := positional[:]
	if !cfg.list_files {
		if len(paths) == 0 {
			die("missing", "pattern")
		}
		cfg.pattern = paths[0]
		paths = paths[1:]
	}
	default_paths := [1]string{"."}
	stdin_paths := [1]string{"-"}
	if len(paths) == 0 {
		if !cfg.list_files && isatty(0) == 0 {
			paths = stdin_paths[:]
		} else {
			paths = default_paths[:]
		}
	}

	if cfg.threads == 0 {
		ncpu: c.int
		size := c.size_t(size_of(ncpu))
		sysctlbyname("hw.logicalcpu", &ncpu, &size, nil, 0)
		cfg.threads = clamp(int(ncpu) + 2, 1, 12)
	}

	os.exit(run(&cfg, paths))
}
