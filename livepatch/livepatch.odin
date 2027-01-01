#+build windows amd64, linux amd64, darwin arm64
package livepatch

@(require) import "core:fmt"
@(require) import "core:mem/virtual"
@(require) import "core:os"
@(require) import "core:strings"
@(require) import "core:sync"
@(require) import "core:thread"
@(require) import "core:time"
@(require) import "base:runtime"

// Prints the time of each phase to stderr after each patch
LIVEPATCH_TIMINGS :: #config(LIVEPATCH_TIMINGS, false)

// Shows a toast after each patch.
LIVEPATCH_TOAST :: #config(LIVEPATCH_TOAST, false)

// The linker of the patch: the same name as the Odin -linker: flag of the exe, such as "lld" or
// "mold". The build script sets both from one value. A value with a "/" is the path of a linker.
LIVEPATCH_LINKER :: #config(LIVEPATCH_LINKER, "default")

// The object directory, in the exe directory. The watcher ignores it.
PATCH_OUTPUT_DIRNAME :: "livepatch"

when LIVEPATCH {

	// Rebuilds and applies a patch. Blocking!
	patch :: proc(build_script: string) -> Error {
		if patch_job.thread != nil {
			return Patch_In_Progress{}
		}
		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			return Build_Failed{kind = .Out_Of_Memory}
		}
		defer virtual.arena_destroy(&arena)
		context.temp_allocator = virtual.arena_allocator(&arena)
		pending := prepare_patch(build_script) or_return
		return apply_patch(pending)
	}

	// Builds a patch on a worker thread
	patch_start :: proc(build_script: string) -> Error {
		if patch_job.thread != nil {
			return Patch_In_Progress{}
		}
		if virtual.arena_init_growing(&patch_job.arena) != nil {
			return Build_Failed{kind = .Out_Of_Memory}
		}
		patch_job.script = strings.clone(build_script, virtual.arena_allocator(&patch_job.arena))
		patch_job.done = false
		patch_job.thread = thread.create_and_start(patch_worker)
		return nil
	}

	patch_poll :: proc() -> (finished: bool, err: Error) {
		if patch_job.thread == nil || !sync.atomic_load_explicit(&patch_job.done, .Acquire) {
			return
		}
		thread.destroy(patch_job.thread) // the worker has returned, so this does not wait
		patch_job.thread = nil
		defer virtual.arena_destroy(&patch_job.arena)
		if patch_job.err != nil {
			return true, patch_job.err
		}
		context.temp_allocator = virtual.arena_allocator(&patch_job.arena)
		return true, apply_patch(patch_job.pending)
	}

	patch_job: struct {
		thread:  ^thread.Thread,
		arena:   virtual.Arena, // the worker's temp allocations, kept until the apply
		script:  string,
		pending: Pending_Patch,
		err:     Error,
		done:    bool, // pending and err are complete
	}

	patch_worker :: proc() {
		context.temp_allocator = virtual.arena_allocator(&patch_job.arena)
		patch_job.pending, patch_job.err = prepare_patch(patch_job.script)
		sync.atomic_store_explicit(&patch_job.done, true, .Release)
	}

	Pending_Patch :: struct {
		objects:       []Loaded_Object,
		merged:        Merged_Symbols,
		module:        Patch_Module,
		changed_types: []Type_Change,
		build_time, bind_time, link_time, diff_time: time.Duration,
	}

	prepare_patch :: proc(build_script: string) -> (pending: Pending_Patch, err: Error) {
		context.allocator = runtime.heap_allocator()
		ensure_initialized() or_return

		output_dir := build_output_dir() or_return

		remove_objects(output_dir)
		phase_start := time.tick_now()
		run_build(build_script, output_dir) or_return
		pending.build_time = time.tick_since(phase_start)

		phase_start = time.tick_now()
		read_ok: bool
		pending.objects, read_ok = read_objects(output_dir)
		if !read_ok || len(pending.objects) == 0 {
			return pending, No_Objects_Mapped{}
		}

		if len(pending.objects) == 1 {
			return pending, Build_Failed{kind = .No_Separate_Modules}
		}

		pending.merged = merge_symbols(pending.objects)
		if pending.merged.slot_alloc_failed {
			return pending, Load_Failed{kind = .No_Stub_Memory, os_error = last_alloc_error()}
		}
		if grew := pending.merged.grown_global; grew.name != "" {
			return pending, Global_Grew{error_text(grew.name), grew.old_size, grew.new_size}
		}
		resolve_externals(pending.objects, &pending.merged) or_return
		// The patch does not run the startup code, so such a global would stay zero
		if name := startup_initialized_global(pending.objects, pending.merged); name != "" {
			return pending, Global_Needs_Init{error_text(name)}
		}
		for &object in pending.objects {
			failed: string
			object.out, failed = retarget_object_references(&object, &pending.merged)
			if failed != "" {
				return pending, Unresolved_Symbol{error_text(failed), error_text(object.path)}
			}
		}
		if !write_objects(output_dir, pending.objects) {
			return pending, No_Objects_Mapped{}
		}
		pending.bind_time = time.tick_since(phase_start)

		prepare_redirects(pending.merged) or_return

		phase_start = time.tick_now()
		pending.module = link_and_load(output_dir, pending.objects, pending.merged) or_return
		pending.link_time = time.tick_since(phase_start)

		find_bodies(pending.merged.redirects[:], pending.module) or_return
		find_bodies(pending.merged.slot_targets[:], pending.module) or_return
		pending.merged.new_type_table = rawptr(pending.module["runtime::type_table"] or_else 0)

		// Before commit swaps runtime.type_table
		phase_start = time.tick_now()
		if pending.merged.new_type_table != nil {
			pending.changed_types = diff_types(runtime.type_table, (^[]^runtime.Type_Info)(pending.merged.new_type_table)^)
		}
		pending.diff_time = time.tick_since(phase_start)
		return pending, nil
	}

	find_bodies :: proc(redirects: []Redirect, module: Patch_Module) -> Error {
		for &redirect in redirects {
			redirect.body = rawptr(module[redirect.name] or_else 0)
			if redirect.body == nil {
				return Unresolved_Symbol{error_text(redirect.name), error_text("patch DLL map")}
			}
		}
		return nil
	}

	apply_patch :: proc(pending: Pending_Patch) -> Error {
		context.allocator = runtime.heap_allocator()
		phase_start := time.tick_now()
		if !commit_patch(pending.merged, find_hooks_in_exe(HOOK_PRE_SECTION), find_hooks_in_exe(HOOK_POST_SECTION), pending.changed_types) {
			return Commit_Failed{os_error = code_write_error}
		}
		commit_time := time.tick_since(phase_start)

		for name, size in pending.merged.new_globals {
			if address, found := pending.module[name]; found {
				register_added_global(stable_key(pending.merged.static_keys, name), rawptr(address), size)
			}
		}

		report_timings(pending, commit_time)
		show_toast(pending.build_time + pending.bind_time + pending.link_time + pending.diff_time + commit_time)
		return nil
	}

	initialized: bool
	init_error:  Error

	// Makes the exe code and the type_table header writable
	ensure_initialized :: proc() -> Error {
		if !initialized {
			initialized = true
			init_error = initialize()
		}
		return init_error
	}

	initialize :: proc() -> Error {
		exe_path, path_err := os.get_executable_path(context.temp_allocator)
		if path_err != nil {
			return No_Map{}
		}
		exe_file, _ = os.read_entire_file_from_path(exe_path, context.allocator)
		load_exe_symbols(exe_path)
		if len(exe_addresses) == 0 {
			return No_Map{}
		}
		reserve_mirror()
		return make_exe_writable()
	}

	report_timings :: proc(pending: Pending_Patch, commit_time: time.Duration) {
		when LIVEPATCH_TIMINGS {
			ms :: proc(duration: time.Duration) -> f64 {
				return time.duration_milliseconds(duration)
			}
			fmt.eprintf(
				"[livepatch] objects=%d redirects=%d slots=%d\n" +
				"[livepatch]   build    %.1f ms  (compile)\n" +
				"[livepatch]   bind     %.1f ms\n" +
				"[livepatch]   link     %.1f ms  (link + load)\n" +
				"[livepatch]   diff     %.1f ms\n" +
				"[livepatch]   commit   %.1f ms\n",
				len(pending.objects), len(pending.merged.redirects), len(pending.merged.slot_targets),
				ms(pending.build_time), ms(pending.bind_time), ms(pending.link_time), ms(pending.diff_time), ms(commit_time),
			)
			if unpaused := unpaused_thread_count(); unpaused > 0 {
				fmt.eprintf("[livepatch]   %d thread(s) kept running: they block LIVEPATCH_SIGNAL\n", unpaused)
			}
		}
	}

}
