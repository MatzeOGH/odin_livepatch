#+build linux amd64
package livepatch

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "core:sys/linux"
import "core:sys/posix"

ODIN_EXE_NAME :: "odin"
// The signal that stops the other threads during a commit
LIVEPATCH_SIGNAL :: #config(LIVEPATCH_SIGNAL, 62)

PAGE_SIZE :: uintptr(0x1000)

exe_view:  Elf_View
exe_bias:  uintptr
exe_start: uintptr // the live image
exe_end:   uintptr
exe_tls:   map[string]uintptr // stable_key: offset in the exe's TLS template

exe_probe: u8

@(thread_local) tls_probe: u8

exe_base :: proc "contextless" () -> uintptr {
	return exe_start
}

exe_image_size :: proc "contextless" () -> uintptr {
	return exe_end - exe_start
}

load_exe_symbols :: proc(exe_path: string) {
	view, ok := parse_elf(exe_file)
	if !ok || view.symbol_table == 0 {
		return
	}
	probe_value: uintptr
	found := false

	for symbol in view.symbols {
		_ = elf_symbol_section_index(view, symbol) or_continue
		if elf_symbol_name(view, symbol) == "livepatch::exe_probe" {
			probe_value, found = uintptr(symbol.value), true
			break
		}
	}

	if !found {
		return
	}

	exe_bias = uintptr(&exe_probe) - probe_value

	link_start, link_end := max(uintptr), uintptr(0)
	for segment in view.segments {
		if segment.type == PT_LOAD {
			link_start = min(link_start, uintptr(segment.vaddr))
			link_end = max(link_end, uintptr(segment.vaddr + segment.memsz))
		}
	}

	if link_start >= link_end {
		return
	}

	exe_start = mem.align_backward_uintptr(exe_bias + link_start, PAGE_SIZE)
	exe_end = mem.align_forward_uintptr(exe_bias + link_end, PAGE_SIZE)
	exe_view = view

	sections := make([dynamic]Exe_Section)

	for section in view.sections {
		if section.flags & SHF_ALLOC == 0 {
			continue
		}
		append(&sections, Exe_Section{
			name        = elf_section_name(view, section),
			start       = exe_bias + uintptr(section.addr),
			size        = int(section.size),
			code        = section.flags & SHF_EXECINSTR != 0,
			variable    = section_holds_variables(view, section),
			file_offset = int(section.offset),
			file_size   = 0 if section.type == SHT_NOBITS else int(section.size),
		})
	}
	exe_sections = sections[:]

	exe_symbols := read_elf_symbols(view, exe_bias)
	slice.sort(exe_symbols.starts[:])
	exe_addresses = exe_symbols.symbols
	exe_symbol_starts = exe_symbols.starts[:]
	exe_tls = exe_symbols.tls

	for symbol in view.symbols {
		if symbol.info.type == STT_OBJECT && symbol.size > 0 {
			_ = elf_symbol_section_index(view, symbol) or_continue
			address := exe_bias + uintptr(symbol.value)
			variable_sizes[address] = max(variable_sizes[address], int(symbol.size))
		}
	}
}

exe_tls_offset :: proc(name: string, keys: Static_Keys = nil) -> (offset: i64, ok: bool) {
	@(static) delta: i64
	@(static) have_delta: bool
	key := stable_key(keys, name)
	if key == "" {
		return
	}
	value := exe_tls[key] or_return

	if !have_delta {
		probe_value := exe_tls["livepatch::tls_probe"] or_return
		thread_pointer: uintptr
		ARCH_GET_FS :: 0x1003
		if linux.arch_prctl(ARCH_GET_FS, uint(uintptr(&thread_pointer))) != .NONE {
			return
		}
		delta = i64(uintptr(&tls_probe)) - i64(thread_pointer) - i64(probe_value)
		have_delta = true
	}

	return i64(value) + delta, true
}

make_exe_writable :: proc() -> Error {
	if system_page_size := posix.sysconf(._PAGESIZE); int(system_page_size) != int(PAGE_SIZE) {
		return Commit_Failed{os_error = os.Platform_Error(linux.Errno.EINVAL)}
	}

	for segment in exe_view.segments {
		if segment.type == PT_LOAD && segment.flags & PF_X != 0 {
			page_start := mem.align_backward_uintptr(exe_bias + uintptr(segment.vaddr), PAGE_SIZE)
			page_end := mem.align_forward_uintptr(exe_bias + uintptr(segment.vaddr + segment.memsz), PAGE_SIZE)
			if protect_err := linux.mprotect(rawptr(page_start), uint(page_end - page_start), {.READ, .WRITE, .EXEC}); protect_err != .NONE {
				return Commit_Failed{os_error = os.Platform_Error(protect_err)}
			}
		}
	}

	if type_table, found := exe_symbol_address("runtime::type_table"); found {
		page_start := mem.align_backward_uintptr(uintptr(type_table), PAGE_SIZE)
		page_end := mem.align_forward_uintptr(uintptr(type_table) + size_of([]rawptr), PAGE_SIZE)
		protection := linux.Mem_Protection{.READ, .WRITE}

		for segment in exe_view.segments {
			start := exe_bias + uintptr(segment.vaddr)
			if segment.type == PT_LOAD && segment.flags & PF_X != 0 && page_end > start && page_start < start + uintptr(segment.memsz) {
				protection += {.EXEC} // shares a page with code
			}
		}

		if protect_err := linux.mprotect(rawptr(page_start), uint(page_end - page_start), protection); protect_err != .NONE {
			return Commit_Failed{os_error = os.Platform_Error(protect_err)}
		}
	}
	return nil
}

alloc_error: linux.Errno

page_alloc_at :: proc(address: uintptr, size: int, commit: bool) -> rawptr {
	protection := linux.Mem_Protection{}
	flags := linux.Map_Flags{.PRIVATE, .ANONYMOUS, .FIXED_NOREPLACE}
	if commit {
		protection = {.READ, .WRITE, .EXEC}
	} else {
		flags += {.NORESERVE}
	}
	mem, map_err := linux.mmap(address, uint(size), protection, flags)
	if map_err != .NONE {
		if map_err != .EEXIST {
			alloc_error = map_err // for example EACCES, when SELinux denies execmem
		}
		return nil
	}
	if uintptr(mem) != address {
		linux.munmap(mem, uint(size))
		return nil
	}
	return mem
}

last_alloc_error :: proc() -> os.Error {
	if alloc_error == .NONE {
		return nil
	}
	return os.Platform_Error(alloc_error)
}

page_free :: proc(mem: rawptr, size: int) {
	linux.munmap(mem, uint(size))
}

commit_pages_at :: proc(start: uintptr, size: int) -> bool {
	for page := mem.align_backward_uintptr(start, PAGE_SIZE); page < start + uintptr(size); page += PAGE_SIZE {
		if page in own_pages {
			continue
		}
		mem, map_err := linux.mmap(page, uint(PAGE_SIZE), {.READ, .WRITE, .EXEC}, {.PRIVATE, .ANONYMOUS, .FIXED_NOREPLACE})
		if map_err != .NONE {
			if map_err != .EEXIST {
				alloc_error = map_err
			}
			return false
		}
		if uintptr(mem) != page {
			linux.munmap(mem, uint(PAGE_SIZE))
			return false
		}
		own_pages[page] = true
	}
	return true
}

own_pages: map[uintptr]bool

// x86-64 keeps the instruction cache coherent with stores
flush_icache :: proc "contextless" (address: rawptr, size: int) {}

MAX_STOPPED :: 1024

// 1 ms each
STOP_WAIT_ATTEMPTS :: 2000

// uc_flags, uc_link, uc_stack (24 bytes), then gregs, where REG_RIP is 16
UCONTEXT_PC :: 40 + 16 * 8

Stop_Entry :: struct {
	tid:              i32, // 0 once the thread is gone
	acked_generation: u32, // the stop generation that the thread acknowledged
	pc:               uintptr,
	unpaused:         bool, // it blocks the signal, so it keeps running
}

stop: struct {
	entries:    [MAX_STOPPED]Stop_Entry,
	count:      int,
	generation: u32,           // the current stop
	released:   sync.Futex,    // stopped threads wait until it reaches their generation
	installed:  bool,
}

stop_handler :: proc "c" (signal: posix.Signal, info: ^posix.siginfo_t, ucontext: rawptr) {
	generation := sync.atomic_load(&stop.generation)
	if i32(u32(sync.atomic_load(&stop.released)) - generation) >= 0 {
		return // late, from a stop that is over
	}
	thread_id := i32(linux.gettid())
	listed := sync.atomic_load(&stop.count)
	found := false

	for &entry in stop.entries[:listed] {
		if sync.atomic_load(&entry.tid) == thread_id {
			entry.pc = (^uintptr)(uintptr(ucontext) + UCONTEXT_PC)^
			sync.atomic_store(&entry.acked_generation, generation)
			found = true
			break
		}
	}

	if !found {
		return // not listed yet: the signal for this stop follows
	}

	for {
		released := sync.atomic_load(&stop.released)
		if i32(u32(released) - generation) >= 0 {
			return
		}
		sync.futex_wait(&stop.released, u32(released))
	}
}

install_stop_handler :: proc() -> bool {
	if stop.installed {
		return true
	}

	action: posix.sigaction_t
	action.sa_sigaction = stop_handler
	action.sa_flags = {.SIGINFO, .RESTART}
	if posix.sigaction(posix.Signal(LIVEPATCH_SIGNAL), &action, nil) != .OK {
		return false
	}
	stop.installed = true
	return true
}

suspend_other_threads :: proc() -> bool {
	install_stop_handler() or_return
	wait_for_handlers()
	generation := stop.generation + 1
	sync.atomic_store(&stop.count, 0)
	sync.atomic_store(&stop.generation, generation)

	pid := linux.getpid()
	self_tid := i32(linux.gettid())

	for {
		added, fits := signal_new_threads(pid, self_tid, generation)
		if !fits {
			return false
		}
		wait_for_acks(pid, generation) or_return
		if !added {
			return true
		}
	}
}

// A thread in stop_handler blocks the signal, and must not look like a thread that blocks it itself
wait_for_handlers :: proc() {
	for entry in stop.entries[:stop.count] {
		if entry.tid == 0 || entry.unpaused {
			continue
		}
		for _ in 0 ..< STOP_WAIT_ATTEMPTS {
			if !blocks_stop_signal(entry.tid) {
				break
			}
			time.sleep(time.Millisecond)
		}
	}
}

signal_new_threads :: proc(pid: linux.Pid, self_tid: i32, generation: u32) -> (added, fits: bool) {
	fits = true
	task_dir, open_err := linux.open("/proc/self/task", {.DIRECTORY, .CLOEXEC})
	if open_err != .NONE {
		return false, false
	}
	defer linux.close(task_dir)
	dirent_buffer: [8192]u8

	for {
		bytes_read, getdents_err := linux.getdents(task_dir, dirent_buffer[:])
		if getdents_err != .NONE {
			return added, false
		}
		if bytes_read <= 0 {
			return
		}
		offset := 0
		for dirent in linux.dirent_iterate_buf(dirent_buffer[:bytes_read], &offset) {
			tid_value, is_tid := strconv.parse_i64_of_base(linux.dirent_name(dirent), 10)
			thread_id := i32(tid_value)
			if !is_tid || thread_id == self_tid || is_listed(thread_id) {
				continue
			}
			if stop.count == MAX_STOPPED {
				fits = false
				continue
			}

			entry := &stop.entries[stop.count]
			unpaused := blocks_stop_signal(thread_id)
			entry.acked_generation, entry.pc, entry.unpaused = unpaused ? generation : 0, 0, unpaused
			sync.atomic_store(&entry.tid, thread_id)
			sync.atomic_store(&stop.count, stop.count + 1)

			if unpaused {
				continue
			}

			if kill_err := linux.tgkill(pid, linux.Pid(thread_id), linux.Signal(LIVEPATCH_SIGNAL)); kill_err != .NONE {
				sync.atomic_store(&entry.tid, 0)
				if kill_err != .ESRCH {
					return added, false // the signal cannot be sent (qemu-user cannot send 62)
				}
			}
			added = true
		}
	}
}

wait_for_acks :: proc(pid: linux.Pid, generation: u32) -> bool {
	for _ in 0 ..< STOP_WAIT_ATTEMPTS {
		all_acked := true
		for &entry in stop.entries[:stop.count] {
			thread_id := sync.atomic_load(&entry.tid)
			if thread_id == 0 || sync.atomic_load(&entry.acked_generation) == generation {
				continue
			}
			if linux.tgkill(pid, linux.Pid(thread_id), linux.Signal(0)) == .ESRCH {
				sync.atomic_store(&entry.tid, 0)
				continue
			}
			all_acked = false
		}
		if all_acked {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

is_listed :: proc(thread_id: i32) -> bool {
	for entry in stop.entries[:stop.count] {
		if entry.tid == thread_id {
			return true
		}
	}
	return false
}


blocks_stop_signal :: proc(thread_id: i32) -> bool {
	path: [64]u8
	fmt.bprintf(path[:], "/proc/self/task/%d/status\x00", thread_id)
	status_fd, open_err := linux.open(cstring(raw_data(path[:])), {.CLOEXEC})
	if open_err != .NONE {
		return false
	}
	defer linux.close(status_fd)
	status_buffer: [4096]u8
	bytes_read, _ := linux.read(status_fd, status_buffer[:])
	text := string(status_buffer[:max(bytes_read, 0)])
	sigblk_pos := strings.index(text, "SigBlk:")
	if sigblk_pos < 0 {
		return false
	}
	mask_line, _, _ := strings.partition(text[sigblk_pos + len("SigBlk:"):], "\n")
	blocked_mask, parsed := strconv.parse_u64_of_base(strings.trim_space(mask_line), 16)
	return parsed && blocked_mask & (1 << uint(LIVEPATCH_SIGNAL - 1)) != 0
}

any_thread_in_unwritten_site :: proc(unwritten_sites: []^Redirect_Site) -> bool {
	for &entry in stop.entries[:stop.count] {
		if sync.atomic_load(&entry.tid) != 0 && !entry.unpaused && in_unwritten_site(entry.pc, unwritten_sites) {
			return true
		}
	}
	return false
}

unpaused_thread_count :: proc() -> (count: int) {
	for entry in stop.entries[:stop.count] {
		if entry.unpaused && entry.tid != 0 {
			count += 1
		}
	}
	return
}

resume_other_threads :: proc() {
	sync.atomic_store(&stop.released, sync.Futex(stop.generation))
	sync.futex_broadcast(&stop.released)
}

debugger_attached :: proc() -> bool {
	status, read_err := os.read_entire_file_from_path("/proc/self/status", context.temp_allocator)
	if read_err != nil {
		return true
	}
	_, _, rest := strings.partition(string(status), "TracerPid:")
	tracer, _, _ := strings.partition(rest, "\n")
	return strings.trim_space(tracer) != "0"
}

loaded_export :: proc(name: string) -> (address: rawptr, ok: bool) {
	if strings.contains(name, "::") {
		return
	}
	c_name := strings.clone_to_cstring(name, context.temp_allocator)
	symbol_address := posix.dlsym(nil, c_name) // RTLD_DEFAULT
	return symbol_address, symbol_address != nil
}

LINKER_SEARCH :: [?]string{"ld.lld", "mold", "ld"}

Linker_Kind :: struct {
	version, flags: string,
}

LLD_FLAGS :: "-static -nostdlib --no-dynamic-linker -e 0 --image-base=0x%x\n" +
	"-z norelro -z separate-loadable-segments -z max-page-size=4096 -z noexecstack\n" +
	"--build-id=none --no-gc-sections --icf=none\n"

GNU_LD_FLAGS :: "-static -nostdlib -e 0 -Ttext-segment=0x%x\n" +
	"-z norelro -z separate-code -z max-page-size=4096 -z noexecstack\n" +
	"--build-id=none --no-gc-sections --no-relax\n"

LINKER_KINDS :: [?]Linker_Kind{
	{"LLD", LLD_FLAGS},
	{"mold", LLD_FLAGS},
	{"GNU ld", GNU_LD_FLAGS},
}

run_linker :: proc(objects: []Loaded_Object, absolute_object_path, stem: string, base: uintptr) -> Error {
	linker_path, flags, found := find_linker()
	if !found {
		return Load_Failed{kind = .Cannot_Run_Linker, output = error_text(
			"no known linker found: install lld, mold or GNU ld, or set LIVEPATCH_LINKER in the build script")}
	}
	elf_path := strings.concatenate({stem, ".elf"}, context.temp_allocator)

	response := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&response, flags, base)
	if !debugger_attached() {
		fmt.sbprintf(&response, "--strip-debug\n")
	}
	fmt.sbprintf(&response, "-o \"%s\"\n\"%s\"\n", elf_path, absolute_object_path)
	for &object in objects {
		fmt.sbprintf(&response, "\"%s\"\n", object.path)
	}
	response_path := strings.concatenate({stem, ".rsp"}, context.temp_allocator)
	if write_err := os.write_entire_file(response_path, transmute([]u8)strings.to_string(response)); write_err != nil {
		return Load_Failed{kind = .Cannot_Write_File, os_error = write_err}
	}

	run_linker_command({linker_path, strings.concatenate({"@", response_path}, context.temp_allocator)}) or_return
	os.remove(response_path) // kept when the link fails, to examine the command
	return nil
}

@(private = "file")
found_linker_path, found_linker_flags: string

find_linker :: proc() -> (path, flags: string, ok: bool) {
	if found_linker_path != "" {
		return found_linker_path, found_linker_flags, true
	}
	choice := "" if LIVEPATCH_LINKER == "default" else "ld.lld" if LIVEPATCH_LINKER == "lld" else LIVEPATCH_LINKER
	search := LINKER_SEARCH
	names := []string{choice} if choice != "" else search[:]
	for name in names {
		path = name if strings.contains(name, "/") else find_on_path(name) or_continue
		process_desc := os.Process_Desc{command = []string{path, "--version"}}
		_, stdout, _, exec_err := os.process_exec(process_desc, context.temp_allocator)
		if exec_err != nil {
			continue
		}
		first_line, _, _ := strings.partition(string(stdout), "\n")
		for kind in LINKER_KINDS {
			if strings.contains(first_line, kind.version) {
				found_linker_path = strings.clone(path)
				found_linker_flags = kind.flags
				return found_linker_path, found_linker_flags, true
			}
		}
	}
	return
}

@(private = "file") registered_blocks: int // the first trampoline_blocks, which the debugger has symbols for

// An ELF file for the debugger: a symbol for each trampoline of a block. In code without a symbol,
// lldb does not find the caller, and a step over a call through it does not stop at the next line.
trampoline_symfile :: proc(block: uintptr) -> []byte {
	NAMES :: "\x00livepatch_jump\x00.text\x00" // index 0 is the empty name
	File :: struct {
		header:   Elf64_Ehdr,
		sections: [4]Elf64_Shdr, // the empty one, the code, the symbols, the names
		symbols:  [1 + TRAMPOLINE_BLOCK_SIZE / TRAMPOLINE_SIZE]Elf64_Sym, // the first is empty
		names:    [len(NAMES)]u8,
	}
	file := new(File)
	file.header = {type = ET_EXEC, machine = ELF_MACHINE, version = 1, shoff = u64(offset_of(File, sections)), ehsize = size_of(Elf64_Ehdr),
	               shentsize = size_of(Elf64_Shdr), shnum = len(file.sections), shstrndx = 3}
	copy(file.header.ident[:], "\x7fELF\x02\x01\x01") // 64-bit, little endian, version 1
	file.sections[1] = {name = u32(strings.index(NAMES, ".text")), type = SHT_NOBITS, flags = SHF_ALLOC | SHF_EXECINSTR,
	                    addr = u64(block), size = TRAMPOLINE_BLOCK_SIZE, addralign = 16}
	file.sections[2] = {type = SHT_SYMTAB, offset = u64(offset_of(File, symbols)), size = size_of(file.symbols), link = 3, info = 1,
	                    addralign = 8, entsize = size_of(Elf64_Sym)}
	file.sections[3] = {type = SHT_STRTAB, offset = u64(offset_of(File, names)), size = size_of(file.names), addralign = 1}
	for &symbol, i in file.symbols[1:] {
		symbol = {name = 1, info = {type = STT_FUNC, binding = STB_GLOBAL}, shndx = 1, value = u64(block) + u64(i * TRAMPOLINE_SIZE), size = TRAMPOLINE_SIZE}
	}
	copy(file.names[:], NAMES)
	return mem.ptr_to_bytes(file)
}

load_patch_module :: proc(stem: string, base: uintptr, reserved: int, objects: []Loaded_Object, merged: Merged_Symbols) -> (module: Patch_Module, err: Error) {
	defer if err != nil {
		page_free(rawptr(base), reserved)
	}
	elf_path := strings.concatenate({stem, ".elf"}, context.temp_allocator)
	attached := debugger_attached()
	allocator := attached ? context.allocator : context.temp_allocator
	data, read_err := os.read_entire_file_from_path(elf_path, allocator)
	if read_err != nil {
		return {}, Load_Failed{kind = .Load_Library_Failed, os_error = read_err}
	}

	defer if err != nil {
		delete(data, allocator)
	} else {
		os.remove(elf_path)
	}
	view, ok := parse_elf(data)
	if !ok || view.header.type != ET_EXEC {
		return {}, Load_Failed{kind = .Load_Library_Failed}
	}

	start, end := max(uintptr), uintptr(0)
	for segment in view.segments {
		if segment.type == PT_LOAD {
			start = min(start, mem.align_backward_uintptr(uintptr(segment.vaddr), PAGE_SIZE))
			end = max(end, mem.align_forward_uintptr(uintptr(segment.vaddr + segment.memsz), PAGE_SIZE))
		}
	}
	reserved_end := mem.align_forward_uintptr(base + uintptr(reserved), PAGE_SIZE)
	if start != base || end <= start || end > reserved_end {
		return {}, Load_Failed{kind = .Wrong_Load_Base}
	}
	if protect_err := linux.mprotect(rawptr(start), uint(end - start), {.READ, .WRITE}); protect_err != .NONE {
		return {}, Load_Failed{kind = .Load_Library_Failed, os_error = os.Platform_Error(protect_err)}
	}
	for segment in view.segments {
		if segment.type == PT_LOAD && segment.filesz > 0 {
			if int(segment.offset + segment.filesz) > len(data) || segment.filesz > segment.memsz {
				return {}, Load_Failed{kind = .Load_Library_Failed}
			}
			copy(([^]u8)(rawptr(uintptr(segment.vaddr)))[:segment.filesz], data[segment.offset:][:segment.filesz])
		}
	}

	page_protection :: proc(view: Elf_View, page: uintptr) -> (protection: linux.Mem_Protection) {
		for segment in view.segments {
			segment_start := uintptr(segment.vaddr)
			segment_end := uintptr(segment.vaddr + segment.memsz)
			if segment.type != PT_LOAD || segment_end <= page || segment_start >= page + PAGE_SIZE {
				continue
			}
			if segment.flags & PF_R != 0 { protection += {.READ} }
			if segment.flags & PF_W != 0 { protection += {.WRITE} }
			if segment.flags & PF_X != 0 { protection += {.EXEC} }
		}
		return
	}

	run_start := start
	run_protection := page_protection(view, start)
	for page := start + PAGE_SIZE; ; page += PAGE_SIZE {
		protection := page_protection(view, page) if page < end else {}
		if page < end && protection == run_protection {
			continue
		}
		if protect_err := linux.mprotect(rawptr(run_start), uint(page - run_start), run_protection); protect_err != .NONE {
			return {}, Load_Failed{kind = .Load_Library_Failed, os_error = os.Platform_Error(protect_err)}
		}
		if page >= end {
			break
		}
		run_start, run_protection = page, protection
	}

	if end < reserved_end {
		page_free(rawptr(end), int(reserved_end - end))
	}
	if attached {
		for block in trampoline_blocks[registered_blocks:] {
			register_with_debugger(trampoline_symfile(uintptr(block)))
		}
		registered_blocks = len(trampoline_blocks)
		register_with_debugger(data)
	}
	return read_elf_symbols(view, 0, stable_keys = false, allocator = context.temp_allocator).symbols, nil
}

when LIVEPATCH {

	// Shows a desktop notification, if notify-send is installed
	show_toast :: proc(total: time.Duration) {
		when LIVEPATCH_TOAST {
			message := fmt.tprintf("Patch applied in %.0f ms", time.duration_milliseconds(total))
			process_desc := os.Process_Desc{command = []string{"notify-send", "--app-name=livepatch", "livepatch", message}}
			_, _, _, _ = os.process_exec(process_desc, context.temp_allocator)
		}
	}

}
