#+build windows amd64, linux amd64, darwin arm64
package livepatch

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

PATCH_MODULE_DIRNAME :: "livepatch_mod"

@(private) patch_generation: int

Patch_Module :: map[string]uintptr

link_and_load :: proc(output_dir: string, objects: []Loaded_Object, merged: Merged_Symbols) -> (module: Patch_Module, err: Error) {
	exe_dir, exe_err := os.get_executable_directory(context.temp_allocator)
	if exe_err != nil {
		return {}, Load_Failed{kind = .Exe_Path_Unknown}
	}
	module_dir, _ := filepath.join({exe_dir, PATCH_MODULE_DIRNAME}, context.temp_allocator)
	if patch_generation == 0 {
		remove_old_modules(module_dir)
	}
	patch_generation += 1
	stem, _ := filepath.join({module_dir, fmt.tprintf("lp_%d_g%d", os.get_pid(), patch_generation)}, context.temp_allocator)

	absolute_object_path, _ := filepath.join({output_dir, "lp_abs.o"}, context.temp_allocator)
	if write_err := os.write_entire_file(absolute_object_path, absolute_symbols_object(merged)); write_err != nil {
		return {}, Load_Failed{kind = .Cannot_Write_File, os_error = write_err}
	}

	size := 1 << 20
	for object in objects {
		size += object_max_image_size(object)
	}

	reserved_memory := reserve_module_memory(size)
	if reserved_memory == nil {
		return {}, Load_Failed{kind = .No_Near_Memory, os_error = last_alloc_error(), output = near_memory_report(MODULE_REACH)}
	}
	base := uintptr(reserved_memory)
	link_err := run_linker(objects, absolute_object_path, stem, base)
	// Windows: LoadLibrary needs a free range. Elsewhere the range stays reserved until the load.
	if ODIN_OS == .Windows || link_err != nil {
		page_free(reserved_memory, size)
	}
	if link_err != nil {
		return {}, link_err
	}
	return load_patch_module(stem, base, size, objects, merged)
}

run_linker_command :: proc(command: []string) -> Error {
	state, stdout, stderr, exec_err := os.process_exec(os.Process_Desc{command = command}, context.temp_allocator)
	if exec_err != nil {
		return Load_Failed{kind = .Cannot_Run_Linker, os_error = exec_err}
	}
	if state.exit_code != 0 {
		return Load_Failed{kind = .Link_Failed, output = error_text(process_output(stdout, stderr))}
	}
	return nil
}

find_on_path :: proc(name: string) -> (path: string, ok: bool) {
	rest, _ := os.lookup_env("PATH", context.temp_allocator)
	for dir in strings.split_by_byte_iterator(&rest, u8(filepath.LIST_SEPARATOR)) {
		if dir == "" {
			continue
		}
		candidate, _ := filepath.join({dir, name}, context.temp_allocator)
		if os.exists(candidate) {
			return candidate, true
		}
	}
	return
}

remove_old_modules :: proc(module_dir: string) {
	os.make_directory(module_dir)
	entries, err := os.read_all_directory_by_path(module_dir, context.temp_allocator)
	if err != nil {
		return
	}
	for entry in entries {
		if strings.has_prefix(entry.name, "lp_") {
			os.remove_all(entry.fullpath) // a .dSYM is a directory
		}
	}
}
