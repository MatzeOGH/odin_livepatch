#+build windows amd64, linux amd64, darwin arm64
package livepatch

import "core:fmt"
import "core:path/filepath"
import "core:strings"

Redirect :: struct {
	from: rawptr, // the exe entry redirects or the slot targets
	body: rawptr,
	name: string,
}

// The GDB JIT interface hook (jit.odin)
JIT_REGISTER_NAME :: "__jit_debug_register_code"

Merged_Symbols :: struct {
	bound_addresses:   map[string]rawptr, // defined link name -> live address that references use
	defined_in_patch:  map[string]bool,   // external names that a patch object defines
	externals:         map[string]rawptr, // undefined name that no object defines -> exe address
	aliases:           map[string]string, // retargeted link name -> its `lp$N` alias
	call_aliases:      map[string]string, // procedure link name -> its `lp$cN` alias, for direct calls
	redirects:         [dynamic]Redirect,
	slot_targets:      [dynamic]Redirect,
	new_globals:       map[string]int, // writable data that this patch adds -> its size, where the object has sizes
	slot_alloc_failed: bool,           // no stub memory for a procedure that this patch adds
	grown_global:      Global_Grew,    // the first data that is larger than the storage it binds to
	static_keys:       Static_Keys,    // stable keys of the statics in the patch objects
	new_type_table:    rawptr,         // the new build's runtime.type_table slice header, in the patch module
	debug_cells:       map[string]rawptr, // `lp$r<name>` -> live address of kept data, for the debug info (Windows)
}

merge_symbols :: proc(objects: []Loaded_Object) -> (merged: Merged_Symbols) {
	merged.bound_addresses = make(map[string]rawptr, context.temp_allocator)
	merged.defined_in_patch = make(map[string]bool, context.temp_allocator)
	merged.externals = make(map[string]rawptr, context.temp_allocator)
	merged.aliases = make(map[string]string, context.temp_allocator)
	merged.call_aliases = make(map[string]string, context.temp_allocator)
	merged.redirects = make([dynamic]Redirect, context.temp_allocator)
	merged.slot_targets = make([dynamic]Redirect, context.temp_allocator)
	merged.new_globals = make(map[string]int, context.temp_allocator)
	merged.debug_cells = make(map[string]rawptr, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)

	names := make([dynamic]string, context.temp_allocator)
	listed := make(map[string]bool, context.temp_allocator)
	for object in objects {
		cursor := 0
		for symbol in next_object_symbol(object, &cursor) {
			if _, _, just_inserted, _ := map_entry(&listed, symbol.name); just_inserted {
				append(&names, symbol.name)
			}
		}
	}
	merged.static_keys = make_static_keys(names[:])

	for object in objects {
		cursor := 0
		for symbol in next_object_symbol(object, &cursor) {
			name := symbol.name
			if symbol.exported {
				merged.defined_in_patch[name] = true
			}
			if symbol.kind == .Skipped || symbol.kind == .Undefined {
				continue
			}
			if name in seen {
				continue
			}
			seen[name] = true

			#partial switch symbol.kind {
			case .Code:
				// Never redirect the patcher while it runs its procedures and its proc literals, nor the JIT interface hook
				if strings.has_prefix(name, "livepatch::") || strings.contains(name, ANON + "livepatch:") || name == JIT_REGISTER_NAME {
					if exe_address, found := exe_symbol_address(name, merged.static_keys); found {
						merged.bound_addresses[name] = exe_address
					}
					continue
				}
				if symbol.local {
					continue
				}
				if exe_address, found := exe_symbol_address(name, merged.static_keys); found && exe_holds_code(uintptr(exe_address)) && room_before_next_symbol(exe_address) >= REDIRECT_SIZE {
					merged.bound_addresses[name] = exe_address
					append(&merged.redirects, Redirect{exe_address, nil, name})
				} else {
					slot := get_or_add_slot(.Procedure, stable_key(merged.static_keys, name))
					if slot == nil {
						merged.slot_alloc_failed = true
						return
					}
					merged.bound_addresses[name] = slot
					append(&merged.slot_targets, Redirect{slot, nil, name})
				}
			case .Data:
				// A static of a top-level proc literal has no package prefix
				if symbol.local && !strings.contains(name, "::") && !strings.contains(name, ANON) {
					continue
				}
				// The data of a constant, such as a slice literal or `&T{}`
				if strings.has_prefix(name, "csba$") || strings.has_prefix(name, "ggv$") {
					continue
				}
				// Data that was `@(rodata)` in the exe gets storage of its own: the exe copy is read-only
				storage: rawptr
				if exe_address, found := exe_symbol_address(name, merged.static_keys); found && exe_holds_variable(uintptr(exe_address)) {
					storage = exe_address
				} else if stored, in_store := added_globals[stable_key(merged.static_keys, name)]; in_store {
					storage = stored
				}
				if storage == nil {
					merged.new_globals[name] = symbol.size
					continue
				}
				merged.bound_addresses[name] = storage
				// Larger data would write past its storage, into the next variable
				if known := variable_sizes[uintptr(storage)]; known > 0 && symbol.size > known && merged.grown_global.name == "" {
					merged.grown_global = {name, known, symbol.size}
				}
			}
		}
	}
	return
}

resolve_externals :: proc(objects: []Loaded_Object, merged: ^Merged_Symbols) -> Error {
	near_refs: Near_References
	have_near_refs := false

	for object in objects {
		cursor := 0

		for symbol in next_object_symbol(object, &cursor) {
			if symbol.kind != .Undefined {
				continue
			}

			name := symbol.name
			if name in merged.bound_addresses || name in merged.defined_in_patch || name in merged.externals {
				continue
			}

			address, found := exe_symbol_address(name, merged.static_keys)
			if !found {
				address, found = loaded_export(name)
			}

			if !found {
				return Unresolved_Symbol{error_text(name), error_text(filepath.base(object.path))}
			}

			if !is_near(uintptr(address)) {
				if !have_near_refs {
					near_refs, have_near_refs = find_near_references(objects), true
				}

				if needs_near_address(near_refs, name) {
					slot := get_or_add_slot(.Far, name)
					if slot == nil {
						return Load_Failed{kind = .No_Stub_Memory, os_error = last_alloc_error()}
					}
					write_trampoline_target(slot, address)
					address = slot
				}
			}
			merged.externals[name] = address
		}
	}
	return nil
}

get_or_add_alias :: proc(aliases: ^map[string]string, prefix, name: string) -> string {
	if alias, found := aliases[name]; found {
		return alias
	}

	alias := fmt.tprintf("%s%d", prefix, len(aliases))
	aliases[name] = alias
	return alias
}
