#+build windows amd64, linux amd64
package livepatch

import "core:mem"
import "core:slice"

MIRROR_DELTA :: uintptr(0x3333332F) // site + 5 + i32(0xCCCCCCCC) == site - MIRROR_DELTA
REDIRECT_SIZE :: size_of(Jmp_Rel32)
TRAMPOLINE_SIZE :: 32
TRAMPOLINE_TARGET :: 24 // offset of the 8-byte target
BRANCH_REACH :: uintptr(0x7800_0000) // rel32 reach is 2GB
MODULE_REACH :: BRANCH_REACH

Jmp_Rel32 :: struct #packed { opcode: u8, rel: i32 }        // E9 rel32
Jmp_Rip :: struct #packed { opcode: [2]u8, disp: i32 }      // FF 25 disp32
Jmp_Abs :: struct #packed { jmp: Jmp_Rip, target: rawptr }  // jmp [rip+0], then the target
Lea_Rsp_Imm8 :: struct #packed { opcode: [4]u8, imm: i8 }   // lea rsp, [rsp+imm8]
Lea_Rsp_Imm32 :: struct #packed { opcode: [4]u8, imm: i32 } // lea rsp, [rsp+imm32]

have_mirror:        bool
mirror_start:       uintptr
mirror_end:         uintptr
taken_mirror_slots: map[uintptr]bool // exe addresses whose mirror slot holds a stub for another site

// Call before any other near-exe allocation can take the range.
reserve_mirror :: proc() {
	base := exe_base()
	size := exe_image_size()
	start := mem.align_backward_uintptr(base - MIRROR_DELTA, 0x10000)
	end := base + size - MIRROR_DELTA + 16
	mirror := page_alloc_at(start, int(end - start), commit = true)
	if mirror != nil && mirror != rawptr(start) {
		page_free(mirror, int(end - start))
		mirror = nil
	}
	have_mirror = mirror != nil
	if have_mirror {
		mirror_start, mirror_end = start, end
	}
}

plan_redirect_site :: proc(entry: rawptr) -> (planned: Redirect_Site, result: Plan_Result) {
	live_bytes := ([^]u8)(entry)
	pristine: [16]u8
	has_breakpoint: [16]bool
	for i in 0 ..< 16 {
		pristine[i] = live_bytes[i]
		if file_byte, found := exe_file_byte(uintptr(entry) + uintptr(i)); found {
			pristine[i] = file_byte
			has_breakpoint[i] = live_bytes[i] == 0xCC && file_byte != 0xCC
		}
	}

	// A breakpoint on the first byte: keep the first instruction and jmp after it.
	kept_length, stack_undo := 0, 0
	if has_breakpoint[0] {
		keepable: bool
		kept_length, stack_undo, keepable = keepable_first_instruction(pristine[:])
		if !keepable {
			return {}, .Breakpoint
		}
	}
	if has_breakpoint[kept_length] || room_before_next_symbol(entry) < kept_length + 5 {
		return {}, .Breakpoint
	}
	site := rawptr(uintptr(entry) + uintptr(kept_length))
	trampoline, have_trampoline := alloc_trampoline(stack_undo)
	if !have_trampoline {
		return {}, .No_Memory
	}
	call := rawptr(uintptr(trampoline) + uintptr(trampoline_lea_size(stack_undo)))

	if !have_mirror {
		// A plain jmp cannot keep a breakpoint in its displacement.
		if slice.contains(has_breakpoint[kept_length + 1:][:4], true) {
			return {}, .Breakpoint
		}
		rel32 := i64(uintptr(trampoline)) - (i64(uintptr(site)) + 5)
		if rel32 < i64(min(i32)) || rel32 > i64(max(i32)) {
			return {}, .No_Memory
		}
		return Redirect_Site{site, trampoline, call, false}, .Ok
	}

	// A stub for each combination of 0xCC and P on the displacement bytes under a breakpoint.
	breakpoint_mask := 0
	for disp_byte in 0 ..< 4 {
		if has_breakpoint[kept_length + 1 + disp_byte] {
			breakpoint_mask |= 1 << uint(disp_byte)
		}
	}
	for variant in 0 ..< 16 {
		if variant & ~breakpoint_mask != 0 {
			continue
		}
		displacement := [4]u8{0xCC, 0xCC, 0xCC, 0xCC}
		for disp_byte in 0 ..< 4 {
			if variant & (1 << uint(disp_byte)) != 0 {
				displacement[disp_byte] = pristine[kept_length + 1 + disp_byte]
			}
		}
		target := uintptr(i64(uintptr(site)) + 5 + i64(transmute(i32)displacement))
		if !place_stub(rawptr(target), trampoline, variant != 0) {
			return {}, variant == 0 ? .No_Memory : .Breakpoint
		}
	}
	return Redirect_Site{site, trampoline, call, false}, .Ok
}

// A first instruction that a redirect can keep
keepable_first_instruction :: proc(code: []u8) -> (length, undo: int, ok: bool) {
	switch {
	case code[0] == 0xEB && code[1] == 0x00: // jmp +0: LLVM -O0 starts a frameless procedure with it
		return 2, 0, true
	case code[0] == 0x90: // nop
		return 1, 0, true
	case code[0] >= 0x50 && code[0] <= 0x57: // push r64
		return 1, 8, true
	case code[0] == 0x41 && code[1] >= 0x50 && code[1] <= 0x57: // push r8..r15
		return 2, 8, true
	case code[0] == 0x48 && code[1] == 0x83 && code[2] == 0xEC && code[3] < 0x80: // sub rsp, imm8
		return 4, int(code[3]), true
	case code[0] == 0x48 && code[1] == 0x81 && code[2] == 0xEC: // sub rsp, imm32
		frame_size := int((^i32)(&code[3])^)
		return 7, frame_size, frame_size >= 0
	case (code[0] == 0x48 || code[0] == 0x4C) && code[1] == 0x89 && (code[2] & 0xC7) == 0x44 && code[3] == 0x24 && code[4] < 0x80 && code[4] >= 8:
		// mov [rsp+disp8], r64: a spill to the caller's home space. Nothing to undo.
		return 5, 0, true
	case (code[0] == 0x48 || code[0] == 0x4C) && code[1] == 0x89 && (code[2] & 0xC7) == 0x44 && code[3] == 0x24 && code[4] >= 0x80 && code[4] <= 0xF8:
		// mov [rsp-disp8], r64 with disp8 <= -8: a spill to the red zone. Nothing to undo.
		return 5, 0, true
	}
	return
}

place_stub :: proc(target, trampoline: rawptr, variant: bool) -> bool {
	target_address := uintptr(target)
	if target_address >= mirror_start && target_address + 5 <= mirror_end {
		owner := target_address + MIRROR_DELTA // the exe address whose mirror slot this is
		if variant {
			if symbol_starts_near(owner) {
				return false
			}
			for delta in -4 ..= 4 {
				if uintptr(int(owner) + delta) in taken_mirror_slots {
					return false
				}
			}
			taken_mirror_slots[owner] = true
		}
		rel32 := i64(uintptr(trampoline)) - i64(target_address + 5)
		if rel32 < i64(min(i32)) || rel32 > i64(max(i32)) {
			return false
		}
		write_jmp_rel32(target, trampoline)
		return true
	}
	commit_pages_at(target_address, size_of(Jmp_Abs)) or_return
	(^Jmp_Abs)(target)^ = {{{0xFF, 0x25}, 0}, trampoline}
	return true
}

TRAMPOLINE_BLOCK_SIZE :: 4096

trampoline_block:  rawptr // the one with room
trampoline_used:   int
trampoline_blocks: [dynamic]rawptr // all, for the debugger

// [lea rsp, [rsp+undo]] jmp [trampoline+TRAMPOLINE_TARGET]
alloc_trampoline :: proc(undo := 0) -> (trampoline: rawptr, ok: bool) {
	if trampoline_block == nil || trampoline_used + TRAMPOLINE_SIZE > TRAMPOLINE_BLOCK_SIZE {
		trampoline_block = alloc_near(TRAMPOLINE_BLOCK_SIZE)
		trampoline_used = 0
		if trampoline_block == nil {
			return
		}
		append(&trampoline_blocks, trampoline_block)
	}
	trampoline = rawptr(uintptr(trampoline_block) + uintptr(trampoline_used))
	trampoline_used += TRAMPOLINE_SIZE

	code := ([^]u8)(trampoline)
	lea_size := trampoline_lea_size(undo)
	switch lea_size {
	case size_of(Lea_Rsp_Imm8):
		(^Lea_Rsp_Imm8)(trampoline)^ = {{0x48, 0x8D, 0x64, 0x24}, i8(undo)}
	case size_of(Lea_Rsp_Imm32):
		(^Lea_Rsp_Imm32)(trampoline)^ = {{0x48, 0x8D, 0xA4, 0x24}, i32(undo)}
	}
	jmp_end := lea_size + size_of(Jmp_Rip)
	(^Jmp_Rip)(&code[lea_size])^ = {{0xFF, 0x25}, i32(TRAMPOLINE_TARGET - jmp_end)}
	slice.fill(code[jmp_end:TRAMPOLINE_TARGET], 0xCC)
	(^u64)(rawptr(uintptr(trampoline) + TRAMPOLINE_TARGET))^ = 0
	return trampoline, true
}

trampoline_lea_size :: proc(undo: int) -> int {
	switch {
	case undo == 0:
		return 0
	case undo < 0x80:
		return size_of(Lea_Rsp_Imm8)
	}
	return size_of(Lea_Rsp_Imm32)
}

write_trampoline_target :: proc "contextless" (trampoline, body: rawptr) {
	(^u64)(rawptr(uintptr(trampoline) + TRAMPOLINE_TARGET))^ = u64(uintptr(body))
}

write_site_bytes :: proc "contextless" (redirect_site: Redirect_Site) {
	if have_mirror {
		(^Jmp_Rel32)(redirect_site.address)^ = {0xE9, transmute(i32)[4]u8{0xCC, 0xCC, 0xCC, 0xCC}}
	} else {
		write_jmp_rel32(redirect_site.address, redirect_site.trampoline)
	}
}

write_jmp_rel32 :: proc "contextless" (site, target: rawptr) {
	rel32 := i32(i64(uintptr(target)) - (i64(uintptr(site)) + size_of(Jmp_Rel32)))
	(^Jmp_Rel32)(site)^ = {0xE9, rel32}
}

symbol_starts_near :: proc(address: uintptr) -> bool {
	index, _ := slice.binary_search(exe_symbol_starts, address - 11)
	return index < len(exe_symbol_starts) && exe_symbol_starts[index] < address + 5
}

// The exe code is writable, so it cannot fail.
write_redirect_sites :: proc(unwritten_sites: []^Redirect_Site) -> bool {
	for redirect_site in unwritten_sites {
		write_site_bytes(redirect_site^)
		flush_icache(redirect_site.address, REDIRECT_SIZE)
		redirect_site.written = true
	}
	return true
}

reserve_module_memory :: proc(size: int) -> rawptr {
	return alloc_near(size, commit = false)
}
