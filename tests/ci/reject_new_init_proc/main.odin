package main

// A patch that adds an @(init) procedure is rejected: a patch does not run the startup code. The
// old code keeps running, and the next patch works.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"
import "core:strings"

VERSION :: #config(VERSION, 1)

ready: int

@(init)
old_init :: proc "contextless" () {
	ready += 1
}

when VERSION == 3 {
	@(init, private = "file")
	new_init :: proc "contextless" () {
		ready += 10
	}
}

value :: proc() -> int {
	return VERSION
}

checks :: proc(v: int) {
	check("value", value(), v)
	check("the init procedure ran one time", ready, 1)
}

@(optimization_mode="none")
main :: proc() {
	fmt.println("v1")
	checks(1)
	check("patch", patch_to(2), nil)
	checks(2)
	added, rejected := patch_to(3).(lp.Init_Proc_Added)
	check("rejected: Init_Proc_Added", rejected, true)
	check("the name of the procedure", strings.contains(added.name, "new_init"), true)
	checks(2)
	check("patch", patch_to(4), nil)
	checks(4)
	os.exit(failures == 0 ? 0 : 1)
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
