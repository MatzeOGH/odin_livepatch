package main

// A 130 MB file in the program with #load. The program and also each patch module are larger than
// the 128 MB that a jump reaches on macOS. The build script writes the file.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"
import "core:strings"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 3

blob := #load("blob.bin")

last_text :: proc() -> string {
	return string(blob[len(blob) - 4:])
}

// Calls into the C library, so the module has jumps to code that is far from it
text_length :: proc() -> int {
	text := strings.clone_to_cstring(last_text(), context.temp_allocator)
	return len(text) + VERSION
}

setup :: proc() {}

checks :: proc(v: int) {
	check("size", len(blob), 130 << 20 + 4)
	check("end of the file", last_text(), "END.")
	check("calls through the module", text_length(), 4 + v)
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
