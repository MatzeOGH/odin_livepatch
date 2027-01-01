#+build windows amd64, linux amd64, darwin arm64
package livepatch

import "base:runtime"
@(require) import "core:mem"
import "core:slice"
import "core:strings"

Redirect_Site :: struct {
	address:     rawptr, // of the jump: the entry, or after a first instruction that stays
	trampoline:  rawptr,
	call_target: rawptr, // where a direct call from the patch goes
	written:     bool,
}

sites_by_entry: map[rawptr]Redirect_Site // by exe entry

call_target :: proc(merged: Merged_Symbols, name: string) -> rawptr {
	address := merged.bound_addresses[name]
	if redirect_site, found := sites_by_entry[address]; found {
		return redirect_site.call_target
	}
	return address // a slot, or a procedure without a redirect
}

prepare_redirects :: proc(merged: Merged_Symbols) -> Error {
	failed := make([dynamic]string, context.temp_allocator)
	for redirect in merged.redirects {
		if redirect.from in sites_by_entry {
			continue
		}
		planned, result := plan_redirect_site(redirect.from)
		switch result {
		case .Ok:
			sites_by_entry[redirect.from] = planned
		case .Breakpoint:
			append(&failed, redirect.name)
		case .No_Memory:
			return Load_Failed{kind = .No_Stub_Memory, os_error = last_alloc_error()}
		}
	}
	if len(failed) > 0 {
		return Breakpoint_In_Redirect{strings.join(failed[:], "\n", runtime.heap_allocator())}
	}
	return nil
}

Plan_Result :: enum {
	Ok,
	Breakpoint,
	No_Memory,
}

slots: map[Slot_Key]rawptr

Slot_Key :: struct {
	kind: Slot_Kind,
	name: string,
}

Slot_Kind :: enum {
	Procedure, // a new procedure. The name is its stable key.
	Far,       // an external that is out of branch reach
	Got,       // the cell of a GOT load (macOS)
}

get_or_add_slot :: proc(kind: Slot_Kind, name: string) -> rawptr {
	if slot, found := slots[{kind, name}]; found {
		return slot
	}
	slot, ok := alloc_trampoline()
	if ok {
		slots[{kind, strings.clone(name)}] = slot
	}
	return slot
}

room_before_next_symbol :: proc(entry: rawptr) -> int {
	address := uintptr(entry)
	room := exe_section_end(address) - int(address)
	next, _ := slice.binary_search(exe_symbol_starts, address + 1)
	if next < len(exe_symbol_starts) {
		room = min(room, int(exe_symbol_starts[next] - address))
	}
	return max(room, 0)
}

near_range :: proc(reach := BRANCH_REACH) -> (lo, hi: uintptr, ok: bool) {
	size := exe_image_size()
	if size >= reach {
		return
	}
	window := reach - size
	when ODIN_OS != .Darwin {
		window /= 2 // two addresses in the range must reach each other. On macOS, veneers do that.
	}
	lo = exe_base() > window ? exe_base() - window : 0
	return lo, exe_base() + size + window, true
}

is_near :: proc(address: uintptr) -> bool {
	lo, hi, ok := near_range()
	return ok && address >= lo && address < hi
}

alloc_near :: proc(size: int, commit := true, reach := BRANCH_REACH) -> rawptr {
	lo, hi, ok := near_range(reach)
	if !ok {
		return nil
	}
	when ODIN_OS == .Darwin {
		return alloc_in_nearest_gap(lo, hi, size, commit)
	} else {
		return alloc_at_steps(lo, hi, size, commit)
	}
}

when ODIN_OS != .Darwin {

	near_memory_report :: proc(reach: uintptr) -> string {
		return ""
	}

	alloc_at_steps :: proc(lo, hi: uintptr, size: int, commit: bool) -> rawptr {
		STEP :: uintptr(0x0010_0000)
		GRANULE :: uintptr(0x10000) // the allocation granularity of Windows, a multiple of each page size
		rounded := mem.align_forward_uintptr(uintptr(size), GRANULE)
		top := mem.align_forward_uintptr(exe_base() + exe_image_size(), GRANULE)
		bottom := mem.align_backward_uintptr(exe_base(), GRANULE)
		for offset := uintptr(0); ; offset += STEP {
			tried := false
			if above := top + offset; above + rounded <= hi {
				tried = true
				if memory := page_alloc_at(above, size, commit); memory != nil {
					return memory
				}
			}
			if bottom >= offset + rounded && bottom - offset - rounded >= lo {
				tried = true
				if memory := page_alloc_at(bottom - offset - rounded, size, commit); memory != nil {
					return memory
				}
			}
			if !tried {
				return nil
			}
		}
	}

}
