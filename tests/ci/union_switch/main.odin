package main

// A patched procedure that switches on a union.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 3

Value :: union {
	int,
	string,
	f64,
}

describe :: proc(v: Value) -> string {
	switch x in v {
	case int:
		return fmt.tprintf("v%d int %d", VERSION, x)
	case string:
		return fmt.tprintf("v%d string %s", VERSION, x)
	case f64:
		return fmt.tprintf("v%d f64 %.1f", VERSION, x)
	}
	return "nil"
}

setup :: proc() {}

checks :: proc(v: int) {
	check("int", describe(42), fmt.tprintf("v%d int 42", v))
	check("string", describe("x"), fmt.tprintf("v%d string x", v))
	check("f64", describe(2.5), fmt.tprintf("v%d f64 2.5", v))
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
	return lp.patch(#directory+BUILD_SCRIPT)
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
		checks(v)
		version_check(v)
	}
	os.exit(failures == 0 ? 0 : 1)
}
