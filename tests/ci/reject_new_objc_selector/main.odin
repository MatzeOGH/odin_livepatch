package main

// A patch with a new Objective-C selector is rejected (only the startup code registers selectors).
// The old code keeps running, and the next patch works.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"
import NS "core:sys/darwin/Foundation"

VERSION :: #config(VERSION, 1)

length :: proc() -> int {
	s := NS.String.alloc()->initWithOdinString("hello")
	defer s->release()
	when VERSION == 3 {
		return len(string(s->UTF8String())) + VERSION * 1000
	} else {
		return int(s->length()) + VERSION * 1000
	}
}

checks :: proc(v: int) {
	check("message to an NSString", length(), 5 + v * 1000)
}

@(optimization_mode="none")
main :: proc() {
	fmt.println("v1")
	checks(1)
	check("patch", patch_to(2), nil)
	checks(2)
	err := patch_to(3)
	needs_init, rejected := err.(lp.Global_Needs_Init)
	check("rejected: Global_Needs_Init", rejected, true)
	check("name", needs_init.name, "__$objc_SEL::UTF8String")
	lp.error_delete(err)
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
