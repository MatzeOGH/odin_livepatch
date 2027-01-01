package main

// macOS: the program takes all free memory within 2 GB before each patch, as a large program does.
// livepatch must hold the memory for its modules from the start.

import lp "../../../livepatch"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:sys/posix"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 4

PAGE   :: 0x4000
REACH  :: 2 << 30

anchor: int

// Takes each free page near the program. Returns the number of blocks that it got.
fill :: proc() -> (filled: int) {
	start := uintptr(&anchor) &~ (PAGE - 1)
	for size := 64 << 20; size >= PAGE; size /= 16 {
		for address := start; address < start + REACH; address += uintptr(size) {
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
	return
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
	check("free memory near the program", fill(), 0)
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
