package main

// macOS: no free memory within 160 MB of the program before each patch, as in a program that loads
// large data first. The jumps must not need such memory, and the module goes to a place behind it.

import lp "../../../livepatch"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:sys/posix"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 4

PAGE   :: 0x4000
AROUND :: 160 << 20

filled: int

// Takes each free page near the program
fill :: proc() {
	middle := uintptr(&filled) &~ (PAGE - 1)
	for size := 1 << 20; size >= PAGE; size /= 8 {
		for address := middle - AROUND; address < middle + AROUND; address += uintptr(size) {
			memory := posix.mmap(rawptr(address), uint(size), {}, {.PRIVATE, .ANONYMOUS})
			if memory == posix.MAP_FAILED {
				continue
			}
			if uintptr(memory) == address {
				filled += 1
			} else {
				posix.munmap(memory, uint(size))
			}
		}
	}
}

value :: proc() -> int {
	return VERSION * 10
}

stored := value

when VERSION >= 2 {
	added :: proc() -> int {
		return int(libc.strtol("12", nil, 10)) + VERSION // the exe does not call strtol
	}
} else {
	added :: proc() -> int {
		return 13
	}
}

setup :: proc() {
	fill()
	check("took memory near the program", filled > 0, true)
}

checks :: proc(v: int) {
	check("direct call", value(), v * 10)
	check("stored pointer", stored(), v * 10)
	check("new call into the C library", added(), 12 + v)
	fill() // the patch before this one freed memory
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
