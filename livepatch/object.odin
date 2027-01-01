#+build windows amd64, linux amd64, darwin arm64
package livepatch

import "core:strings"

Symbol_Kind :: enum {
	Skipped,   // not bound: absolute, debug, object-local, discarded, thread-local, or read-only
	Undefined, // a reference that this object does not define
	Code,
	Data,      // writable data
}

Object_Symbol :: struct {
	name:     string,
	kind:     Symbol_Kind,
	local:    bool, // internal linkage
	exported: bool, // a definition, strong or a weak default, that other objects can bind to
	size:     int,  // in bytes. 0 when the object format has no sizes (COFF)
}

Startup_Proc_Kind :: enum {
	None,
	Global_Init, // sets the globals of one module
	Main,        // calls the procedures above, then each @(init) procedure
}

Startup_Reference :: struct {
	name: string,
	from: Startup_Proc_Kind,
}

// `__$startup_runtime` calls `__$startup_runtime$<first global>` (older Odin: `$<N>`) for each module, then the @(init) procedures.
// On Windows the code is the default of a weak external, `.weak.__$startup_runtime$<first global>.default`, with or without a suffix.
// macOS: `__$init_objc_names` registers the Objective-C selectors and classes.
startup_proc_kind :: proc(name: string) -> Startup_Proc_Kind {
	MAIN :: "__$startup_runtime"
	if name == "__$init_objc_names" {
		return .Global_Init
	}
	proc_name := strings.trim_prefix(name, ".weak.")
	if !strings.has_prefix(proc_name, MAIN) {
		return .None
	}
	rest := proc_name[len(MAIN):]
	if rest == "" || strings.has_prefix(rest, ".default") {
		return .Main
	}
	return .Global_Init if len(rest) > 1 && rest[0] == '$' else .None
}

// A patch does not run the startup code: a global that needs it would stay zero, and a new @(init)
// procedure would not run
check_startup_code :: proc(objects: []Loaded_Object, merged: Merged_Symbols) -> Error {
	for reference in startup_references(objects) {
		name := reference.name
		if name in merged.new_globals {
			return Global_Needs_Init{error_text(name)}
		}
		if reference.from != .Main || startup_proc_kind(name) != .None || name not_in merged.defined_in_patch {
			continue
		}
		if _, in_exe := exe_symbol_address(name, merged.static_keys); !in_exe {
			return Init_Proc_Added{error_text(name)}
		}
	}
	return nil
}
