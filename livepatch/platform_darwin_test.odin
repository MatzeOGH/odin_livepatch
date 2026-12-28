#+build darwin arm64
package livepatch

import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
test_find_linker :: proc(t: ^testing.T) {
	path, ok := find_linker()
	log.infof("find_linker: %q ok=%v", path, ok)
	testing.expect(t, ok, "ld64.lld is found")
	if !ok {
		return
	}
	testing.expect(t, strings.contains(path, "/"), "the linker path is a path, not a bare name")
	testing.expect(t, os.exists(path), "the linker file exists")

	again, ok_again := find_linker()
	testing.expect(t, ok_again, "the second call finds the linker")
	testing.expect_value(t, again, path) // cached
}

@(test)
test_undo_of :: proc(t: ^testing.T) {
	undo, keepable := undo_of(0xD100_C3FF) // sub sp, sp, #0x30
	testing.expect(t, keepable)
	testing.expect_value(t, undo, u32(0x9100_C3FF)) // add sp, sp, #0x30
	undo, keepable = undo_of(0xD140_07FF) // sub sp, sp, #1, lsl #12
	testing.expect(t, keepable)
	testing.expect_value(t, undo, u32(0x9140_07FF)) // add sp, sp, #1, lsl #12
	undo, keepable = undo_of(0xA9BF_7BFD) // stp x29, x30, [sp, #-16]!
	testing.expect(t, keepable)
	testing.expect_value(t, undo, u32(0x9100_43FF)) // add sp, sp, #16
	undo, keepable = undo_of(NOP)
	testing.expect(t, keepable)
	testing.expect_value(t, undo, NOP)
	_, keepable = undo_of(0x9100_03FD) // mov x29, sp: changes a register
	testing.expect(t, !keepable)
	_, keepable = undo_of(0xD100_C3E0) // sub x0, sp, #0x30: changes an argument
	testing.expect(t, !keepable)
}

@(test)
test_replace_debug_addresses :: proc(t: ^testing.T) {
	// A length and DW_OP_addr with an address, two times. Only the first address has a replacement.
	info := [?]u8{9, 3, 0xD8, 0xD4, 0x15, 0x04, 3, 0, 0, 0, 9, 3, 0xE0, 0xD4, 0x15, 0x04, 3, 0, 0, 0}
	want := info
	want[2], want[3], want[4], want[5] = 0x28, 0x17, 0x10, 0x00
	replacements := make(map[u64]u64, context.temp_allocator)
	replacements[0x3_0415_D4D8] = 0x3_0010_1728
	replace_debug_addresses(info[:], replacements)
	testing.expect_value(t, info, want)
	replace_debug_addresses(info[:5], replacements) // too short for an address
	testing.expect_value(t, info, want)
}

// A failed commit changes nothing. A commit writes two sites with a page between them.
@(test)
test_commit_all_or_nothing :: proc(t: ^testing.T) {
	PAGE :: int(PAGE_SIZE)

	// Three code pages, the trampolines, and their cells
	memory := posix.mmap(nil, uint(5 * PAGE), PROT_RW, {.PRIVATE, .ANONYMOUS})
	if !testing.expect(t, memory != posix.MAP_FAILED) {
		return
	}
	defer posix.munmap(memory, uint(5 * PAGE))
	bytes := slice.bytes_from_ptr(memory, 5 * PAGE)
	code := slice.reinterpret([]u32, bytes[:3 * PAGE])
	for &word, i in code {
		word = u32(i)
	}
	want := slice.clone(code)
	defer delete(want)
	testing.expect(t, posix.mprotect(memory, uint(3 * PAGE), PROT_RX) == .OK)

	saved_sites := sites
	defer sites = saved_sites
	sites = make(map[rawptr]Redirect_Site)
	defer delete(sites)

	old_body, new_body: u8
	merged: Merged
	defer delete(merged.redirects)
	entries := [?]rawptr{&bytes[0], &bytes[64], &bytes[2 * PAGE + 8]} // the first is already written
	for entry, i in entries {
		sites[entry] = {site = entry, call = entry, trampoline = &bytes[3 * PAGE + 16 * i], written = i == 0}
		append(&merged.redirects, Redirect{from = entry, body = &new_body})
	}
	write_trampoline_target(sites[entries[0]].trampoline, &old_body)

	too_far := rawptr(uintptr(1) << 62) // mmap of the copy fails
	sites[too_far] = {site = too_far, call = too_far, trampoline = &bytes[3 * PAGE + 48]}
	append(&merged.redirects, Redirect{from = too_far, body = &new_body})

	testing.expect(t, !commit(&merged, nil, nil, nil), "the commit fails")
	testing.expect(t, code_error != nil, "the error has a cause")
	testing.expect(t, trampoline_cell(sites[entries[0]].trampoline)^ == &old_body, "the old jump keeps its target")
	testing.expect(t, slice.equal(code, want), "the code is unchanged")
	testing.expect(t, !sites[entries[1]].written)

	pop(&merged.redirects)
	testing.expect(t, commit(&merged, nil, nil, nil), "the next commit succeeds")
	testing.expect(t, trampoline_cell(sites[entries[0]].trampoline)^ == &new_body)
	for entry in entries[1:] {
		want[(uintptr(entry) - uintptr(memory)) / 4] = site_word(sites[entry])
		testing.expect(t, sites[entry].written)
	}
	testing.expect(t, slice.equal(code, want), "only the two jumps changed")
}
