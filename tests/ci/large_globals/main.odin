package main

// A 130 MB global: the program is larger than the 128 MB that a jump reaches on macOS. Each
// patch must still redirect the code, and the global keeps its data and its address.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 3

buffer: [130 << 20]u8
after:  int = 7

first_address: rawptr

store :: proc(i: int) -> u8 {
	buffer[i] += u8(VERSION)
	return buffer[i]
}

when VERSION >= 2 {
	added :: proc() -> int {
		return VERSION * 10 + after
	}
} else {
	added :: proc() -> int {
		return after
	}
}

setup :: proc() {
	first_address = &buffer
}

checks :: proc(v: int) {
	sum := u8(v * (v + 1) / 2)
	check("first byte keeps its value", store(0), sum)
	check("last byte keeps its value", store(len(buffer) - 1), sum)
	check("the address stays", rawptr(&buffer) == first_address, true)
	check("procedure after the global", added(), v == 1 ? 7 : v * 10 + 7)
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
