#+build darwin arm64
package livepatch

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"
import "core:sys/unix"
@(require) import "core:time"

ODIN_EXE_NAME :: "odin"
PAGE_SIZE :: uintptr(0x4000)

foreign import libSystem "system:System"

@(default_calling_convention = "c")
foreign libSystem {
	thread_suspend         :: proc(thread: darwin.thread_act_t) -> i32 ---
	thread_resume          :: proc(thread: darwin.thread_act_t) -> i32 ---
	vm_deallocate          :: proc(task: darwin.mach_port_t, address: uintptr, size: uint) -> i32 ---
	sys_icache_invalidate  :: proc(start: rawptr, size: uint) ---
	pthread_mach_thread_np :: proc(thread: posix.pthread_t) -> darwin.thread_act_t ---
}

PROT_RX      :: posix.Prot_Flags{.READ, .EXEC}
PROT_RW      :: posix.Prot_Flags{.READ, .WRITE}
RTLD_DEFAULT :: posix.Symbol_Table(~uintptr(1)) // (void *)-2


exe_view:  Macho_View
exe_slide: uintptr
exe_start: uintptr // without __PAGEZERO
exe_end:   uintptr

// A local symbol: strip removes it with the other local symbols, which patch() needs, and keeps
// the global ones. So a stripped exe has no probe, and patch() returns No_Map.
@(private = "file")
exe_probe: u8

exe_base :: proc "contextless" () -> uintptr {
	return exe_start
}

exe_image_size :: proc "contextless" () -> uintptr {
	return exe_end - exe_start
}

load_exe_symbols :: proc(exe_path: string) {
	view, ok := parse_macho(exe_file, context.allocator)
	if !ok || view.header.filetype != MH_EXECUTE || len(view.symbols) == 0 {
		return
	}
	probe_value: uintptr
	found := false
	for symbol in view.symbols {
		name := macho_raw_name(view, symbol) // _livepatch::[platform_darwin.odin]::exe_probe
		if macho_symbol_section(view, symbol) != nil && strings.has_prefix(name, "_livepatch::") && strings.has_suffix(name, "::exe_probe") {
			probe_value, found = uintptr(symbol.n_value), true
			break
		}
	}
	if !found {
		return
	}
	exe_slide = uintptr(&exe_probe) - probe_value

	link_start, link_end := max(uintptr), uintptr(0)
	for segment in view.segments {
		if is_page_zero(segment) {
			continue
		}
		link_start = min(link_start, uintptr(segment.vmaddr))
		link_end = max(link_end, uintptr(segment.vmaddr + segment.vmsize))
	}
	if link_start >= link_end {
		return
	}
	exe_start = mem.align_backward_uintptr(exe_slide + link_start, PAGE_SIZE)
	exe_end = mem.align_forward_uintptr(exe_slide + link_end, PAGE_SIZE)
	exe_view = view

	sections := make([dynamic]Exe_Section)
	for section in view.sections {
		if section.flags & S_ATTR_DEBUG != 0 {
			continue
		}
		bytes, _ := macho_section_bytes(exe_file, section)
		append(&sections, Exe_Section{
			name        = fixed_name(&section.sectname),
			start       = exe_slide + uintptr(section.addr),
			size        = int(section.size),
			code        = macho_is_code(section) && fixed_name(&section.segname) == "__TEXT", // replace_code also replaces the pages between two sites
			variable    = section_holds_variables(section),
			file_offset = int(section.offset),
			file_size   = len(bytes),
		})
	}
	exe_sections = sections[:]

	exe_symbols := read_macho_symbols(view, exe_slide)
	slice.sort(exe_symbols.starts[:])
	exe_addresses = exe_symbols.symbols
	exe_symbol_starts = exe_symbols.starts[:]
}

is_page_zero :: proc(segment: ^Segment_Command_64) -> bool {
	return segment.vmaddr == 0 && segment.filesize == 0 && segment.initprot == 0
}

is_mapped :: proc(segment: ^Segment_Command_64) -> bool {
	return !is_page_zero(segment) && fixed_name(&segment.segname) != "__LINKEDIT"
}

exe_tls_descriptor :: proc(name: string, keys: Static_Keys = nil) -> (address: uintptr, ok: bool) {
	descriptor := uintptr(exe_symbol_address(name, keys) or_return)
	for section in exe_view.sections {
		start := exe_slide + uintptr(section.addr)
		if section.flags & SECTION_TYPE == S_THREAD_LOCAL_VARIABLES && descriptor >= start && descriptor < start + uintptr(section.size) {
			return descriptor, true
		}
	}
	return
}

make_exe_writable :: proc() -> Error {
	if type_table, found := exe_symbol_address("runtime::type_table"); found {
		page_start := mem.align_backward_uintptr(uintptr(type_table), PAGE_SIZE)
		page_end := mem.align_forward_uintptr(uintptr(type_table) + size_of([]rawptr), PAGE_SIZE)
		if posix.mprotect(rawptr(page_start), uint(page_end - page_start), PROT_RW) != .OK {
			return Commit_Failed{os_error = errno_error()}
		}
	}
	page := mem.align_backward_uintptr(uintptr(rawptr(make_exe_writable)), PAGE_SIZE)
	if !replace_code(page, PAGE_SIZE, nil) {
		return Commit_Failed{os_error = code_write_error}
	}
	return nil
}

// Replaces the pages with a copy that has the jumps of `redirect_sites`. One remap: all or nothing.
replace_code :: proc(start, size: uintptr, redirect_sites: []^Redirect_Site) -> bool {
	code := posix.mmap(nil, uint(size), PROT_RW, {.PRIVATE, .ANONYMOUS})
	if code == posix.MAP_FAILED {
		code_write_error = errno_error()
		return false
	}
	defer posix.munmap(code, uint(size))
	runtime.mem_copy_non_overlapping(code, rawptr(start), int(size))
	for redirect_site in redirect_sites {
		(^u32)(uintptr(code) + uintptr(redirect_site.address) - start)^ = branch_instruction(redirect_site^)
	}
	return replace_pages(start, size, code)
}

// One remap: all or nothing
replace_pages :: proc(start, size: uintptr, code: rawptr) -> bool {
	if posix.mprotect(code, uint(size), PROT_RX) != .OK {
		code_write_error = errno_error()
		return false
	}
	target := u64(start)
	current, maximum: i32
	task := darwin.mach_task_self()
	result := darwin.mach_vm_remap(task, &target, u64(size), 0, transmute(i32)(darwin.VM_FLAGS_FIXED | {.Overwrite}),
	                               task, u64(uintptr(code)), true, &current, &maximum, .Copy)
	if result != .Success || target != u64(start) {
		code_write_error = os.Platform_Error(i32(result)) // a kern_return_t, not an errno
		return false
	}
	sys_icache_invalidate(rawptr(start), uint(size))
	return true
}

alloc_error: os.Error

page_alloc_at :: proc(address: uintptr, size: int, commit: bool) -> rawptr {
	protection := commit ? PROT_RW : posix.PROT_NONE
	memory := posix.mmap(rawptr(address), uint(size), protection, {.PRIVATE, .ANONYMOUS})
	if memory == posix.MAP_FAILED {
		alloc_error = errno_error()
		return nil
	}
	if uintptr(memory) != address {
		posix.munmap(memory, uint(size))
		return nil
	}
	return memory
}

last_alloc_error :: proc() -> os.Error {
	return alloc_error
}

Region :: struct {
	start, end: uintptr,
	tag:        u32, // VM_MEMORY_*: who allocated it
}

// The first region that ends after `address`
next_region :: proc(address: uintptr) -> (region: Region, ok: bool) {
	start, size := u64(address), u64(0)
	depth: u32
	info: [19]u32 // vm_region_submap_info_64, which is packed: the one of core:sys/darwin is not
	count := u32(len(info))
	if darwin.mach_vm_region_recurse(darwin.mach_task_self(), &start, &size, &depth, darwin.vm_region_recurse_info_t(&info), &count) != .Success {
		return
	}
	return {uintptr(start), uintptr(start + size), info[5]}, true
}

// The next free range in cursor..<hi. Moves the cursor past it.
next_gap :: proc(cursor: ^uintptr, hi: uintptr) -> (start, end: uintptr, ok: bool) {
	for cursor^ < hi {
		start = cursor^
		region, found := next_region(start)
		end = found ? min(region.start, hi) : hi
		cursor^ = found ? region.end : hi
		if end > start {
			return start, end, true
		}
	}
	return
}

// The part of the free range next to the exe that no patch uses yet
held_memory: struct {
	next, end: uintptr,
}

when LIVEPATCH {
	// At startup, because macOS puts the memory of the program in the same range
	@(init, private = "file")
	hold_at_startup :: proc "contextless" () {
		context = runtime.default_context()
		hold_near_memory()
	}
}

hold_near_memory :: proc() {
	cursor := mem.align_forward_uintptr(uintptr(rawptr(hold_near_memory)), PAGE_SIZE)
	hi := cursor + MODULE_REACH
	largest: [2]uintptr
	for start, end in next_gap(&cursor, hi) {
		if end - start > largest[1] - largest[0] {
			largest = {start, end}
		}
	}
	size := largest[1] - largest[0]
	if size > 0 && page_alloc_at(largest[0], int(size), commit = false) != nil {
		held_memory = {largest[0], largest[1]}
	}
}

take_held_memory :: proc(hi: uintptr, size: int, commit: bool) -> rawptr {
	rounded := mem.align_forward_uintptr(uintptr(size), PAGE_SIZE)
	memory := rawptr(held_memory.next)
	if held_memory.next + rounded > min(held_memory.end, hi) {
		return nil
	}
	if commit && posix.mprotect(memory, uint(rounded), PROT_RW) != .OK {
		alloc_error = errno_error()
		return nil
	}
	held_memory.next += rounded
	return memory
}

// Allocates in the held memory, else in the free range nearest to the exe
alloc_in_nearest_gap :: proc(lo, hi: uintptr, size: int, commit: bool) -> rawptr {
	if memory := take_held_memory(hi, size, commit); memory != nil {
		return memory
	}
	Candidate :: struct {
		address, distance: uintptr,
	}
	rounded := mem.align_forward_uintptr(uintptr(size), PAGE_SIZE)
	bottom, top := exe_base(), exe_base() + exe_image_size()
	candidates := make([dynamic]Candidate, context.temp_allocator)
	cursor := mem.align_forward_uintptr(lo, PAGE_SIZE)
	for start, end in next_gap(&cursor, hi) {
		if above := max(start, top); above + rounded <= end {
			append(&candidates, Candidate{above, above - top})
		} else if below := min(end, bottom); start + rounded <= below {
			append(&candidates, Candidate{below - rounded, bottom - below})
		}
	}
	slice.sort_by(candidates[:], proc(a, b: Candidate) -> bool { return a.distance < b.distance })
	for candidate in candidates {
		if memory := page_alloc_at(candidate.address, size, commit); memory != nil {
			return memory
		}
	}
	return nil
}

// The regions near the exe, for the error when no memory is free there
near_memory_report :: proc(reach: uintptr) -> string {
	MAX_LINES :: 64
	lo, hi, ok := near_range(reach)
	if !ok {
		return error_text("the exe is too large")
	}
	report := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&report, "exe %x-%x, searched %x-%x. Used:\n", exe_start, exe_end, lo, hi)
	address := lo
	for line := 0; line < MAX_LINES && address < hi; line += 1 {
		region := next_region(address) or_break
		for {
			next := next_region(region.end) or_break
			if next.start != region.end || next.tag != region.tag {
				break
			}
			region.end = next.end
		}
		if region.start >= hi {
			break
		}
		fmt.sbprintf(&report, "%x-%x %d KB, tag %d\n", region.start, region.end, (region.end - region.start) >> 10, region.tag)
		address = region.end
	}
	return error_text(strings.to_string(report))
}

page_free :: proc(memory: rawptr, size: int) {
	end := mem.align_forward_uintptr(uintptr(memory) + uintptr(size), PAGE_SIZE)
	if end == held_memory.next {
		// Hold it again, without a moment in which another thread can get it
		if posix.mmap(memory, uint(end - uintptr(memory)), posix.PROT_NONE, {.PRIVATE, .ANONYMOUS, .FIXED}) != posix.MAP_FAILED {
			held_memory.next = uintptr(memory)
			return
		}
	}
	posix.munmap(memory, uint(size))
}

make_executable :: proc(memory: rawptr, size: int) -> bool {
	if posix.mprotect(memory, uint(size), PROT_RX) != .OK {
		alloc_error = errno_error()
		return false
	}
	sys_icache_invalidate(memory, uint(size))
	return true
}

errno_error :: proc() -> os.Error {
	return os.Platform_Error(posix.errno())
}

MAX_STOPPED :: 1024

// Fixed capacity: a stopped thread can hold the heap lock, so the pause must not allocate
stopped_threads: [dynamic; MAX_STOPPED]darwin.thread_act_t

suspend_other_threads :: proc() -> bool {
	task := darwin.mach_task_self()
	self := pthread_mach_thread_np(posix.pthread_self())
	clear(&stopped_threads)
	for {
		list: darwin.thread_list_t
		count: u32
		if darwin.task_threads(task, &list, &count) != .Success {
			return false
		}
		added, fits := false, true
		for thread in list[:count] {
			kept := false
			if thread != self && !slice.contains(stopped_threads[:], thread) {
				if len(stopped_threads) == MAX_STOPPED {
					fits = false
				} else if thread_suspend(thread) == 0 {
					append(&stopped_threads, thread)
					kept, added = true, true
				}
			}
			if !kept {
				darwin.mach_port_deallocate(task, u32(thread))
			}
		}
		vm_deallocate(task, uintptr(rawptr(list)), uint(count) * size_of(u32))
		if !fits {
			return false
		}
		if !added {
			return true
		}
	}
}

any_thread_in_unwritten_site :: proc(unwritten_sites: []^Redirect_Site) -> bool {
	return false
}

unpaused_thread_count :: proc() -> int {
	return 0
}

resume_other_threads :: proc() {
	task := darwin.mach_task_self()
	for thread in stopped_threads[:] {
		thread_resume(thread)
		darwin.mach_port_deallocate(task, u32(thread))
	}
	clear(&stopped_threads)
}

debugger_attached :: proc() -> bool {
	// kinfo_proc of this process: kp_proc.p_flag is at offset 32
	CTL_KERN      :: 1
	KERN_PROC     :: 14
	KERN_PROC_PID :: 1
	P_TRACED      :: 0x800
	info: [648]u8
	mib := [4]i32{CTL_KERN, KERN_PROC, KERN_PROC_PID, i32(posix.getpid())}
	if !unix.sysctl(mib[:], &info) {
		return true
	}
	return (^i32)(&info[32])^ & P_TRACED != 0
}

// The DWARF file of a .dSYM for the module. dsymutil reads the debug info from the objects,
// which the next patch rebuilds, so it runs now.
make_dsym :: proc(module_path, stem: string) -> (dwarf: []byte, ok: bool) {
	tool := "/usr/bin/dsymutil" // the one of the Xcode command line tools
	if !os.exists(tool) {
		tool = find_on_path("dsymutil") or_return
	}
	bundle := strings.concatenate({stem, ".dSYM"}, context.temp_allocator)
	state, _, _, exec_err := os.process_exec({command = {tool, module_path, "-o", bundle}}, context.temp_allocator)
	if exec_err != nil || state.exit_code != 0 {
		return
	}
	path := strings.concatenate({bundle, "/Contents/Resources/DWARF/", filepath.base(module_path)}, context.temp_allocator)
	read_err: os.Error
	dwarf, read_err = os.read_entire_file_from_path(path, context.allocator)
	return dwarf, read_err == nil
}

// The module has its own copy of each kept variable, which the code does not use. The debug info
// gives the address of that copy. This changes it to the live address, so lldb shows the live value.
bind_debug_info :: proc(dwarf: []byte, module: Macho_View, merged: Merged_Symbols) {
	live_addresses := make(map[u64]u64, context.temp_allocator) // address of the copy -> live address
	for symbol in module.symbols {
		section := macho_symbol_section(module, symbol)
		if section == nil || !section_holds_variables(section) {
			continue
		}
		if live, kept := merged.bound_addresses[macho_symbol_name(module, symbol)]; kept {
			live_addresses[symbol.n_value] = u64(uintptr(live))
		}
	}
	view := parse_macho(dwarf) or_else Macho_View{}
	for section in view.sections {
		if fixed_name(&section.sectname) == "__debug_info" {
			info := macho_section_bytes(dwarf, section) or_continue
			replace_debug_addresses(info, live_addresses)
		}
	}
}

// Replaces the operand of each DW_OP_addr that is a key of `replacements`.
// Note: this searches the bytes and does not parse the DWARF. Other data does not contain the
// opcode and the full 8-byte address of a variable by chance.
replace_debug_addresses :: proc(info: []byte, replacements: map[u64]u64) {
	DW_OP_addr :: 0x03
	SIZE :: 1 + size_of(u64)
	for at := 0; at + SIZE <= len(info); at += 1 {
		if info[at] != DW_OP_addr {
			continue
		}
		operand := (^u64le)(&info[at + 1])
		if replacement, found := replacements[u64(intrinsics.unaligned_load(operand))]; found {
			intrinsics.unaligned_store(operand, u64le(replacement))
			at += SIZE - 1
		}
	}
}

// Changes the copy of a Mach-O file that lldb reads through the JIT interface:
// - lldb places the segments of a JIT file in order, and keeps the address of a segment only
//   while it is above the sum of the sizes before it. __PAGEZERO, as large as the module
//   base, would move every later segment. Without a size, it moves nothing.
// - lldb reads the sections of a file from memory at their load address. __TEXT and the data
//   are in the process already. __LINKEDIT (the symbols) and __DWARF are only in this buffer,
//   so their addresses change to where their bytes are in it.
prepare_jit_symfile :: proc(data: []byte) {
	view := parse_macho(data) or_else Macho_View{}
	buffer := u64(uintptr(raw_data(data)))
	for segment in view.segments {
		name := fixed_name(&segment.segname)
		switch name {
		case "__PAGEZERO":
			segment.vmsize = 0
		case "__LINKEDIT", "__DWARF":
			delta := buffer + segment.fileoff - segment.vmaddr
			segment.vmaddr += delta
			for section in view.sections {
				if fixed_name(&section.segname) == name {
					section.addr += delta
				}
			}
		}
	}
}

loaded_export :: proc(name: string) -> (address: rawptr, ok: bool) {
	if strings.contains(name, "::") {
		return
	}
	c_name := strings.clone_to_cstring(name, context.temp_allocator)
	address = posix.dlsym(RTLD_DEFAULT, c_name)
	if address == nil && name == "_tlv_bootstrap" {
		return rawptr(tlv_unused), true
	}
	return address, address != nil
}

tlv_unused :: proc "c" () {
	runtime.trap()
}

run_linker :: proc(objects: []Loaded_Object, absolute_object_path, stem: string, base: uintptr) -> Error {
	linker, found := find_linker()
	if !found {
		return Load_Failed{kind = .Cannot_Run_Linker, output = error_text(
			"ld64.lld not found: install it with `brew install lld`, or set LIVEPATCH_LINKER in the build script to its path")}
	}
	out_path := strings.concatenate({stem, ".macho"}, context.temp_allocator)

	list := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&list, "%s\n", absolute_object_path)
	for &object in objects {
		fmt.sbprintf(&list, "%s\n", object.path)
	}
	list_path := strings.concatenate({stem, ".filelist"}, context.temp_allocator)
	if write_err := os.write_entire_file(list_path, transmute([]u8)strings.to_string(list)); write_err != nil {
		return Load_Failed{kind = .Cannot_Write_File, os_error = write_err}
	}

	command := []string{linker, "-arch", "arm64", "-execute",
		"-e", "_" + ENTRY_SYMBOL,
		"-pagezero_size", fmt.tprintf("0x%x", base + veneer_room(objects)),
		// Any version works: we load the image ourselves, and newer objects only cause a warning
		"-platform_version", "macos", "11.0.0", "11.0.0",
		"-o", out_path,
		"-filelist", list_path,
		"-no_fixup_chains"}
	return run_linker_command(command)
}

// The module can be out of branch reach of the exe, so its far branches need veneers
veneer_room :: proc(objects: []Loaded_Object) -> uintptr {
	return mem.align_forward_uintptr(uintptr(far_branch_targets(objects)) * MODULE_VENEER_SIZE, PAGE_SIZE)
}

@(private = "file") found_linker: string

find_linker :: proc() -> (path: string, ok: bool) {
	if found_linker != "" {
		return found_linker, true
	}
	path, ok = find_ld64_lld()
	if ok {
		found_linker = strings.clone(path)
	}
	return found_linker, ok
}

find_ld64_lld :: proc() -> (path: string, ok: bool) {
	if strings.contains(LIVEPATCH_LINKER, "/") {
		return LIVEPATCH_LINKER, true
	}
	for candidate in ([]string{"/opt/homebrew/opt/lld/bin/ld64.lld", "/opt/homebrew/opt/llvm/bin/ld64.lld"}) {
		if os.exists(candidate) {
			return candidate, true
		}
	}
	return find_on_path("ld64.lld")
}

load_patch_module :: proc(stem: string, base: uintptr, reserved: int, objects: []Loaded_Object, merged: Merged_Symbols) -> (module: Patch_Module, err: Error) {
	defer if err != nil {
		page_free(rawptr(base), reserved)
	}
	path := strings.concatenate({stem, ".macho"}, context.temp_allocator)
	data, read_err := os.read_entire_file_from_path(path, context.temp_allocator)
	if read_err != nil {
		return {}, Load_Failed{kind = .Load_Library_Failed, os_error = read_err}
	}
	view, ok := parse_macho(data)
	if !ok {
		return {}, Load_Failed{kind = .Load_Library_Failed}
	}

	start, end := max(uintptr), uintptr(0)
	for segment in view.segments {
		if !is_mapped(segment) {
			continue
		}
		start = min(start, mem.align_backward_uintptr(uintptr(segment.vmaddr), PAGE_SIZE))
		end = max(end, mem.align_forward_uintptr(uintptr(segment.vmaddr + segment.vmsize), PAGE_SIZE))
	}
	// The veneers are before the module, next to its code: its data can be large
	veneers := Module_Veneers{next = base, at = make(map[uintptr]uintptr, context.temp_allocator)}
	reserved_end := mem.align_forward_uintptr(base + uintptr(reserved), PAGE_SIZE)
	if start != base + veneer_room(objects) || end <= start || end > reserved_end {
		return {}, Load_Failed{kind = .Wrong_Load_Base}
	}
	if posix.mprotect(rawptr(base), uint(end - base), PROT_RW) != .OK {
		return {}, Load_Failed{kind = .Load_Library_Failed, os_error = errno_error()}
	}
	for segment in view.segments {
		if !is_mapped(segment) || segment.filesize == 0 {
			continue
		}
		if int(segment.fileoff + segment.filesize) > len(data) || segment.filesize > segment.vmsize {
			return {}, Load_Failed{kind = .Load_Library_Failed}
		}
		copy(([^]u8)(rawptr(uintptr(segment.vmaddr)))[:segment.filesize], data[segment.fileoff:][:segment.filesize])
	}
	symbols := read_macho_symbols(view, 0, stable_keys = false, allocator = context.temp_allocator).symbols
	if failed := apply_fixups(objects, symbols, &veneers); failed != "" {
		return {}, Load_Failed{kind = .Load_Library_Failed, output = error_text(
			fmt.tprintf("a reference to %s is out of reach of its instruction", failed))}
	}
	for segment in view.segments {
		if !is_mapped(segment) {
			continue
		}
		segment_start := mem.align_backward_uintptr(uintptr(segment.vmaddr), PAGE_SIZE)
		segment_end := mem.align_forward_uintptr(uintptr(segment.vmaddr + segment.vmsize), PAGE_SIZE)
		#assert(VM_PROT_READ == posix.PROT_READ && VM_PROT_WRITE == posix.PROT_WRITE && VM_PROT_EXECUTE == posix.PROT_EXEC)
		protection := transmute(posix.Prot_Flags)(segment.initprot & (VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE))
		if .EXEC in protection {
			protection -= {.WRITE} // W^X
		}
		if posix.mprotect(rawptr(segment_start), uint(segment_end - segment_start), protection) != .OK {
			return {}, Load_Failed{kind = .Load_Library_Failed, os_error = errno_error()}
		}
		if .EXEC in protection {
			sys_icache_invalidate(rawptr(segment_start), uint(segment_end - segment_start))
		}
	}
	if start > base && !make_executable(rawptr(base), int(start - base)) {
		return {}, Load_Failed{kind = .Load_Library_Failed, os_error = last_alloc_error()}
	}
	if end < reserved_end {
		page_free(rawptr(end), int(reserved_end - end))
	}
	if debugger_attached() {
		// Kept on the heap: the debugger reads it from memory
		symfile, made := make_dsym(path, stem)
		if made {
			bind_debug_info(symfile, view, merged)
		} else {
			symfile = slice.clone(data) // the module: symbols, but no line information
		}
		prepare_jit_symfile(symfile)
		register_with_debugger(symfile)
		if len(veneers.at) > 0 {
			register_with_debugger(veneer_symfile(base, len(veneers.at)))
		}
	}
	return symbols, nil
}

when LIVEPATCH {

	show_toast :: proc(total: time.Duration) {
		when LIVEPATCH_TOAST {
			script := fmt.tprintf("display notification \"Patch applied in %.0f ms\" with title \"livepatch\"", time.duration_milliseconds(total))
			description := os.Process_Desc{command = []string{"osascript", "-e", script}}
			_, _, _, _ = os.process_exec(description, context.temp_allocator)
		}
	}

}
