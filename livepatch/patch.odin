#+build windows amd64, linux amd64, darwin arm64
package livepatch

import "base:runtime"
import "core:os"
import "core:time"

// Each attempt that fails the RIP check waits 1 ms
MAX_SUSPEND_ATTEMPTS :: 100

code_write_error: os.Error // of the last failed write to the exe code

// Returns false with no code change if the threads do not stop or a write fails.
commit_patch :: proc(merged: Merged_Symbols, pre_hooks, post_hooks: []Patch_Hook, changed_types: []Type_Change) -> (ok: bool) {
	code_write_error = nil
	// Pointers into sites: nothing is added to it before this procedure returns
	redirect_sites := make([]^Redirect_Site, len(merged.redirects), context.temp_allocator)
	unwritten_sites := make([dynamic]^Redirect_Site, 0, len(merged.redirects), context.temp_allocator)
	for redirect, i in merged.redirects {
		redirect_site := (&sites_by_entry[redirect.from]) or_return
		redirect_sites[i] = redirect_site
		if !redirect_site.written {
			append(&unwritten_sites, redirect_site)
		}
	}

	exe_type_table: ^[]^runtime.Type_Info
	if merged.new_type_table != nil {
		if address, found := exe_symbol_address("runtime::type_table"); found {
			exe_type_table = (^[]^runtime.Type_Info)(address)
		}
	}

	suspended := false
	for _ in 0 ..< MAX_SUSPEND_ATTEMPTS {
		if suspend_other_threads() && !any_thread_in_unwritten_site(unwritten_sites[:]) {
			suspended = true
			break
		}
		resume_other_threads()
		time.sleep(time.Millisecond)
	}
	if !suspended {
		return false
	}
	fire_hooks(pre_hooks, changed_types)

	// Targets of new jumps, before write_redirect_sites
	for redirect, i in merged.redirects {
		if !redirect_sites[i].written {
			write_trampoline_target(redirect_sites[i].trampoline, redirect.body)
		}
	}
	if !write_redirect_sites(unwritten_sites[:]) {
		resume_other_threads()
		return false
	}
	// Targets of existing jumps, after write_redirect_sites: it can fail
	for redirect, i in merged.redirects {
		write_trampoline_target(redirect_sites[i].trampoline, redirect.body)
	}
	for slot_target in merged.slot_targets {
		write_trampoline_target(slot_target.from, slot_target.body)
	}
	// Old exe code then also sees the new types
	if exe_type_table != nil {
		exe_type_table^ = (^[]^runtime.Type_Info)(merged.new_type_table)^
	}
	fire_hooks(post_hooks, changed_types)
	resume_other_threads()
	return true
}

in_unwritten_site :: proc(pc: uintptr, unwritten_sites: []^Redirect_Site) -> bool {
	for redirect_site in unwritten_sites {
		site := uintptr(redirect_site.address)
		if pc >= site && pc < site + REDIRECT_SIZE {
			return true
		}
	}
	return false
}
