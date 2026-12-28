package main

// Under a debugger (debugger.ps1, debugger_gdb.sh, debugger_lldb.sh): a breakpoint on a source
// line of a procedure that the exe has and that each patch changes, set before the program starts.
// It must stop in the body of the exe, then in the body of v2, then in the body of v3, and never
// in an old body. The local body_version tells which body stopped. Without a debugger, the test
// checks the values only.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"
import "core:time"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 3

work :: proc(n: int) -> int {
	body_version := VERSION
	scaled := n * VERSION
	return scaled + body_version // the debugger breaks here
}

setup :: proc() {}

checks :: proc(v: int) {
	check("work(10)", work(10), 10 * v + v)
}

// The test harness. Each test has its own copy. A test defines LAST_VERSION, setup and checks, or its own main.

// The build script that patch() runs
BUILD_SCRIPT :: "build.bat" when ODIN_OS == .Windows else "build.sh"

failures: int

check :: proc(label: string, got, want: $T) {
	ok := got == want
	if !ok {
		failures += 1
	}
	fmt.printfln("  %-44s %v (want %v) %s", label, got, want, ok ? "OK" : "FAIL")
}

// Builds version v and patches it in. patch() runs the build script with the environment of this process.
patch_to :: proc(v: int) -> lp.Error {
	fmt.printfln("v%d", v)
	os.set_env("VERSION", fmt.tprint(v))
	return lp.patch(BUILD_SCRIPT)
}

// Checks that the code that runs is version v. A patch that does not apply, or a call that the
// optimizer removed, then fails instead of passing with the old code.
version_check :: proc(v: int) {
	check("the running code is version", VERSION, v)
}

// main stays in its v1 body through all patches, so it does no checks itself. At -o:speed,
// LLVM can fold a result of v1 code into it. checks() is a new call after each patch.
@(optimization_mode="none")
main :: proc() {
	fmt.println("v1")
	setup()
	checks(1)
	version_check(1)
	for v in 2 ..= LAST_VERSION {
		check("patch", patch_to(v), nil)
		if os.get_env("RADDBG_WAIT", context.temp_allocator) != "" {
			time.sleep(4 * time.Second) // debugger_raddbg.ps1 refreshes the breakpoints in this time
		}
		checks(v)
		version_check(v)
	}
	fmt.println(failures == 0 ? "ALL OK" : "FAILED")
	os.exit(failures == 0 ? 0 : 1)
}
