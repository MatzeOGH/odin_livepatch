#+build darwin arm64
package livepatch

import "core:mem"
import "core:sys/posix"

REDIRECT_SIZE :: 4

BRANCH_REACH :: uintptr(126 << 20) // reaches ±128MB, keep a 2MB margin
MODULE_REACH :: uintptr(2 << 30)
ADD_SP_X16 :: u32(0x8B30_63FF) // add sp, sp, x16
BR_X16     :: u32(0xD61F_0200) // br x16
NOP        :: u32(0xD503_201F)
BRK_MASK   :: u32(0xFFE0_001F)
BRK        :: u32(0xD420_0000) // brk #imm16, the breakpoint of a debugger

SUB_IMM_64 :: u32(0b1_1_0_100010) // sub (immediate), 64-bit
STP_PRE_64 :: u32(0b10_101_0_011_0) // stp (pre-index), 64-bit registers
SP         :: u32(31)

Slot :: struct {
	adrp, ldr, br, pad: u32,
}

// A trampoline that first adds Slot_Cell.undo to sp, for a breakpoint site that keeps its first instruction
Undo_Slot :: struct {
	adrp, ldr_undo, add, ldr, br: u32,
	pad: [3]u32,
}

// The cell of a trampoline has the same offset in slot_cells as the trampoline in the slot space
Slot_Cell :: struct {
	target: rawptr,
	undo:   int,
}

SLOT_SPACE :: 4 << 20 // 262144 trampolines

// The space for the trampolines. It is in __text, so the linker puts no data between it and the code.
// Only the exe needs it, not the objects of a patch.
@(link_section = "__TEXT,__text,regular,pure_instructions")
slot_space: [1 when ODIN_BUILD_MODE == .Object else SLOT_SPACE + int(PAGE_SIZE)]u8

slot_cells:      uintptr // not in slot_space: replace_code makes everything between two sites read-only
slot_space_used: uintptr
slot_pages:      [2]Slot_Page // without and with undo

Slot_Page :: struct {
	next, end: uintptr,
}

Branch :: bit_field u32 {
	imm26: i32 | 26,
	op:    u32 | 6,
}

Add_Sub_Imm :: bit_field u32 {
	rd:     u32 | 5,
	rn:     u32 | 5,
	imm12:  u32 | 12,
	shift:  u32 | 1,
	opcode: u32 | 9,
}

Stp_Pre_Index :: bit_field u32 {
	rt:     u32 | 5,
	rn:     u32 | 5,
	rt2:    u32 | 5,
	imm7:   i32 | 7,
	opcode: u32 | 10,
}

reserve_mirror :: proc() {}

reserve_module_memory :: proc(size: int) -> rawptr {
	return alloc_near(size, commit = false, reach = MODULE_REACH)
}

plan_redirect_site :: proc(entry: rawptr) -> (planned: Redirect_Site, result: Plan_Result) {
	site := entry
	trampoline: rawptr
	ok: bool
	if first, found := breakpoint_at(uintptr(entry)); found {
		// A debugger breakpoint on the entry. The debugger steps over it with the first
		// instruction and writes that instruction back when it removes the breakpoint. So keep
		// the first instruction, branch after it, and undo it in the trampoline.
		// Note: a loop back to entry+4 would run the undo again. LLVM changes the stack
		// before any loop, and other first instructions are not kept.
		undo, keepable := stack_undo_of(first)
		_, second := breakpoint_at(uintptr(entry) + 4)
		if !keepable || second || room_before_next_symbol(entry) < 8 {
			return {}, .Breakpoint
		}
		site = rawptr(uintptr(entry) + 4)
		trampoline, ok = alloc_trampoline(undo)
	} else {
		trampoline, ok = alloc_trampoline()
	}
	if !ok || !branch_reaches(uintptr(site), uintptr(trampoline)) {
		return {}, .No_Memory
	}
	return Redirect_Site{address = site, trampoline = trampoline, call_target = entry}, .Ok
}

// The instruction in the exe file at `address` when a debugger breakpoint replaces it in memory
breakpoint_at :: proc(address: uintptr) -> (instruction: u32, found: bool) {
	live := (^u32)(address)^
	if live & BRK_MASK != BRK {
		return
	}
	for i in uintptr(0) ..< 4 {
		file_byte := exe_file_byte(address + i) or_return
		instruction |= u32(file_byte) << (8 * i)
	}
	return instruction, instruction != live // a brk that the exe has is code, not a breakpoint
}

// The bytes that `instruction`, the first one of a procedure, takes from the stack.
// keepable is false when that change cannot be undone.
stack_undo_of :: proc(instruction: u32) -> (undo: int, keepable: bool) {
	if instruction == NOP {
		return 0, true
	}
	sub := transmute(Add_Sub_Imm)instruction
	if sub.opcode == SUB_IMM_64 && sub.rd == SP && sub.rn == SP {
		return int(sub.imm12) << (12 * sub.shift), true
	}
	stp := transmute(Stp_Pre_Index)instruction
	if stp.opcode == STP_PRE_64 && stp.rn == SP && stp.imm7 < 0 {
		return int(-stp.imm7 * 8), true
	}
	return
}

alloc_trampoline :: proc(undo := 0) -> (trampoline: rawptr, ok: bool) {
	page := &slot_pages[int(undo != 0)]
	if page.next == page.end {
		page^ = add_slot_page(undo != 0) or_return
	}
	trampoline = rawptr(page.next)
	page.next += undo != 0 ? size_of(Undo_Slot) : size_of(Slot)
	slot_cell(trampoline)^ = {undo = undo}
	return trampoline, true
}

// Fills the next page of the slot space with trampolines
add_slot_page :: proc(with_undo: bool) -> (page: Slot_Page, ok: bool) {
	if slot_cells == 0 {
		slot_cells = uintptr(alloc_near(SLOT_SPACE, reach = MODULE_REACH)) // ADRP reaches it
		if slot_cells == 0 {
			return
		}
	}
	start := slot_space_start() + slot_space_used
	if start + PAGE_SIZE > uintptr(&slot_space) + len(slot_space) {
		return
	}
	copy_page := posix.mmap(nil, uint(PAGE_SIZE), PROT_RW, {.PRIVATE, .ANONYMOUS})
	if copy_page == posix.MAP_FAILED {
		alloc_error = errno_error()
		return
	}
	defer posix.munmap(copy_page, uint(PAGE_SIZE))

	if with_undo {
		for &slot, i in ([^]Undo_Slot)(copy_page)[:PAGE_SIZE / size_of(Undo_Slot)] {
			address := start + uintptr(i) * size_of(Undo_Slot)
			cell := uintptr(slot_cell(rawptr(address)))
			slot = {adrp = adrp_x17(address, cell), ldr_undo = ldr_x16_x17(cell + offset_of(Slot_Cell, undo)), add = ADD_SP_X16, ldr = ldr_x16_x17(cell), br = BR_X16}
		}
	} else {
		for &slot, i in ([^]Slot)(copy_page)[:PAGE_SIZE / size_of(Slot)] {
			address := start + uintptr(i) * size_of(Slot)
			cell := uintptr(slot_cell(rawptr(address)))
			slot = {adrp = adrp_x17(address, cell), ldr = ldr_x16_x17(cell), br = BR_X16}
		}
	}
	if !replace_pages(start, PAGE_SIZE, copy_page) {
		alloc_error = code_write_error
		return
	}
	slot_space_used += PAGE_SIZE
	return {start, start + PAGE_SIZE}, true
}

slot_space_start :: proc "contextless" () -> uintptr {
	return (uintptr(&slot_space) + PAGE_SIZE - 1) &~ (PAGE_SIZE - 1)
}

slot_cell :: proc "contextless" (trampoline: rawptr) -> ^Slot_Cell {
	return (^Slot_Cell)(slot_cells + uintptr(trampoline) - slot_space_start())
}

adrp_x17 :: proc(site, target: uintptr) -> u32 {
	pages := i64(target >> 12) - i64(site >> 12)
	return transmute(u32)Page_Address{rd = 17, immlo = u32(pages), immhi = i32(pages >> 2), opcode = 0b10000, op = 1}
}

ldr_x16_x17 :: proc(target: uintptr) -> u32 {
	return transmute(u32)Unsigned_Immediate{rd = 16, rn = 17, imm12 = u32(target & 0xFFF) >> 3, opcode = LDR_X_IMM}
}

write_trampoline_target :: proc "contextless" (trampoline, body: rawptr) {
	slot_cell(trampoline).target = body
}

get_or_add_got_cell :: proc(name: string, address: rawptr) -> rawptr {
	slot := get_or_add_slot(.Got, name)
	if slot == nil {
		return nil
	}
	write_trampoline_target(slot, address)
	return &slot_cell(slot).target
}

branch_instruction :: proc "contextless" (redirect_site: Redirect_Site) -> u32 {
	distance := i64(uintptr(redirect_site.trampoline)) - i64(uintptr(redirect_site.address))
	return transmute(u32)Branch{imm26 = i32(distance >> 2), op = 0b000101}
}

// Writes all sites or none
write_redirect_sites :: proc(unwritten_sites: []^Redirect_Site) -> bool {
	if len(unwritten_sites) == 0 {
		return true
	}
	start, end := max(uintptr), uintptr(0)
	for redirect_site in unwritten_sites {
		site := uintptr(redirect_site.address)
		start = min(start, mem.align_backward_uintptr(site, PAGE_SIZE))
		end = max(end, mem.align_forward_uintptr(site + REDIRECT_SIZE, PAGE_SIZE))
	}
	replace_code(start, end - start, unwritten_sites) or_return
	for redirect_site in unwritten_sites {
		redirect_site.written = true
	}
	return true
}
