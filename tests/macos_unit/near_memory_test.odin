#+build darwin arm64
package macos_unit

import "base:runtime"
import lp "../../livepatch"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

exe_anchor: u8

@(test)
test_next_gap :: proc(t: ^testing.T) {
	PAGE :: lp.PAGE_SIZE
	memory := posix.mmap(nil, uint(5 * PAGE), lp.PROT_RW, {.PRIVATE, .ANONYMOUS})
	if !testing.expect(t, memory != posix.MAP_FAILED) {
		return
	}
	defer posix.munmap(memory, uint(5 * PAGE))
	base := uintptr(memory)
	posix.munmap(rawptr(base + 2 * PAGE), uint(PAGE))

	cursor := base
	start, end, ok := lp.next_gap(&cursor, base + 5 * PAGE)
	testing.expect(t, ok, "finds the free page")
	testing.expect_value(t, start, base + 2 * PAGE)
	testing.expect_value(t, end, base + 3 * PAGE)
	_, _, ok = lp.next_gap(&cursor, base + 5 * PAGE)
	testing.expect(t, !ok, "there is one gap")
}

@(test)
test_alloc_near :: proc(t: ^testing.T) {
	saved_start, saved_end := lp.exe_start, lp.exe_end
	defer lp.exe_start, lp.exe_end = saved_start, saved_end
	set_exe_range()

	BLOCK :: 3 * int(lp.PAGE_SIZE)
	blocks: [dynamic]uintptr
	defer {
		for block in blocks {
			lp.page_free(rawptr(block), BLOCK)
		}
		delete(blocks)
	}
	for _ in 0 ..< 40 {
		memory := lp.alloc_near(BLOCK, reach = lp.MODULE_REACH)
		if !testing.expect(t, memory != nil, "memory near the exe") {
			return
		}
		append(&blocks, uintptr(memory))
		slice.bytes_from_ptr(memory, BLOCK)[BLOCK - 1] = 1 // is writable
	}
	slice.sort(blocks[:])
	for block, i in blocks {
		testing.expect(t, block + uintptr(BLOCK) <= lp.exe_start + lp.MODULE_REACH, "in reach above")
		testing.expect(t, block + lp.MODULE_REACH >= lp.exe_end, "in reach below")
		testing.expect(t, i == 0 || blocks[i - 1] + uintptr(BLOCK) <= block, "no overlap")
	}

	report := lp.near_memory_report(lp.BRANCH_REACH)
	defer delete(report, runtime.heap_allocator())
	log.info(report) // shows what macOS puts near an exe
	testing.expect(t, strings.contains(report, "KB, tag"), "the report lists regions")
}

@(test)
test_held_memory :: proc(t: ^testing.T) {
	PAGE :: int(lp.PAGE_SIZE)
	saved := lp.held_memory
	defer lp.held_memory = saved
	lp.hold_near_memory()
	held := lp.held_memory
	if !testing.expect(t, held.end > held.next, "holds memory") {
		return
	}
	defer posix.munmap(rawptr(held.next), uint(held.end - held.next))

	first := lp.take_held_memory(held.end, 3 * PAGE, true)
	testing.expect_value(t, uintptr(first), held.next)
	slice.bytes_from_ptr(first, 3 * PAGE)[0] = 1 // is writable
	lp.page_free(rawptr(uintptr(first) + uintptr(PAGE)), 2 * PAGE) // the unused end of a module
	testing.expect_value(t, lp.held_memory.next, held.next + uintptr(PAGE))
	region, _ := lp.next_region(uintptr(first) + uintptr(PAGE))
	testing.expect(t, region.start <= uintptr(first) + uintptr(PAGE), "freed memory stays held")

	testing.expect(t, lp.take_held_memory(held.end, int(held.end - held.next), false) == nil, "does not take more than it holds")
	testing.expect(t, lp.take_held_memory(held.next, PAGE, false) == nil, "stays in reach")
}

// Runs each trampoline: it must reach its target with the stack pointer that the caller had
@(test)
test_trampolines :: proc(t: ^testing.T) {
	COUNT :: 3000 // more than one page of each kind
	saved_start, saved_end := lp.exe_start, lp.exe_end
	defer lp.exe_start, lp.exe_end = saved_start, saved_end
	set_exe_range()

	Get :: #type proc "c" () -> uintptr
	Kept_First :: struct #packed { // a procedure whose first instruction a breakpoint keeps
		sub, ldr, br: u32,
		target:       rawptr,
	}
	memory := posix.mmap(nil, uint(lp.PAGE_SIZE), lp.PROT_RW, {.PRIVATE, .ANONYMOUS})
	if !testing.expect(t, memory != posix.MAP_FAILED) {
		return
	}
	defer posix.munmap(memory, uint(lp.PAGE_SIZE))
	bodies := ([^][2]u32)(memory)
	bodies[0] = {0x910003E0, 0xD65F03C0} // mov x0, sp; ret
	for i in 1 ..< 4 {
		bodies[i] = {0xD2800000 | u32(i) << 5, 0xD65F03C0} // mov x0, #i; ret
	}
	UNDO := [?]int{16, 32, 4080, 8192}
	entries := ([^]Kept_First)(uintptr(memory) + 256)
	plain, with_undo: [dynamic]rawptr
	defer delete(plain)
	defer delete(with_undo)
	for i in 0 ..< COUNT {
		first, first_ok := lp.alloc_trampoline()
		second, second_ok := lp.alloc_trampoline(UNDO[i % len(UNDO)])
		if !testing.expect(t, first_ok && second_ok, "a trampoline") {
			return
		}
		lp.write_trampoline_target(first, &bodies[1 + i % 3])
		lp.write_trampoline_target(second, &bodies[0])
		append(&plain, first)
		append(&with_undo, second)
		testing.expect(t, lp.branch_reaches(uintptr(rawptr(test_trampolines)), uintptr(second)), "in reach of the code")
	}
	for undo, i in UNDO {
		imm12 := undo < 4096 ? u32(undo) << 10 : u32(undo >> 12) << 10 | 1 << 22
		entries[i] = {0xD10003FF | imm12, 0x58000050, 0xD61F0200, with_undo[i]} // sub sp, sp, #undo; ldr x16, target; br x16
	}
	testing.expect(t, lp.make_executable(memory, int(lp.PAGE_SIZE)))

	wrong := 0
	for trampoline, i in plain {
		wrong += int((Get)(trampoline)() != uintptr(1 + i % 3))
	}
	testing.expect_value(t, wrong, 0)
	for undo, i in UNDO {
		direct := (Get)(rawptr(&bodies[0]))()
		through := (Get)(rawptr(&entries[i]))()
		testing.expectf(t, direct == through, "undo %d: sp %x, want %x", undo, through, direct)
	}

	// A new target is a data write: the code stays
	lp.write_trampoline_target(plain[0], &bodies[3])
	testing.expect_value(t, (Get)(plain[0])(), 3)

	// The space ends without an overflow
	saved_used, saved_pages := lp.slot_space_used, lp.slot_pages
	defer lp.slot_space_used, lp.slot_pages = saved_used, saved_pages
	lp.slot_space_used, lp.slot_pages = lp.SLOT_SPACE, {}
	_, ok := lp.alloc_trampoline()
	testing.expect(t, !ok, "all trampolines are used")
}

set_exe_range :: proc() {
	lp.exe_start = uintptr(&exe_anchor) &~ (lp.PAGE_SIZE - 1)
	lp.exe_end = lp.exe_start + lp.PAGE_SIZE
}
