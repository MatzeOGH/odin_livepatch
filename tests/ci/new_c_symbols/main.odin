package main

// A patch uses C procedures and a C variable that the exe does not use.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 3

text: cstring = "hello" // a variable, so that LLVM cannot fold the length

when VERSION == 1 {
	length :: proc() -> int {
		return 5
	}
	stdout_number :: proc() -> int {
		return 1
	}
} else when ODIN_OS == .Windows {
	foreign import kernel32 "system:kernel32.lib"
	foreign kernel32 {
		lstrlenA :: proc "system" (s: cstring) -> i32 ---
	}
	length :: proc() -> int {
		return int(lstrlenA(text))
	}
	stdout_number :: proc() -> int {
		return 1 // Windows: no C variable to import
	}
} else {
	foreign import libc "system:c"
	foreign libc {
		strcspn :: proc "c" (s, reject: cstring) -> uint ---
		fileno  :: proc "c" (file: rawptr) -> i32 ---
		@(link_name = "__stdoutp" when ODIN_OS == .Darwin else "stdout")
		c_stdout: rawptr
	}
	length :: proc() -> int {
		return int(strcspn(text, "xyz"))
	}
	stdout_number :: proc() -> int {
		return int(fileno(c_stdout))
	}
}

setup :: proc() {}

checks :: proc(v: int) {
	check("C procedure", length() + VERSION * 1000, 5 + v * 1000)
	check("C variable", stdout_number() + VERSION * 1000, 1 + v * 1000)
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
		checks(v)
		version_check(v)
	}
	os.exit(failures == 0 ? 0 : 1)
}
