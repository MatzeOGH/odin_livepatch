#+build darwin arm64
package macos_unit

import lp "../../livepatch"
import "core:sys/posix"
import "core:testing"

exe_anchor: u8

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
