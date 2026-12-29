package main

// Seven patches in a row while four threads call procedures without a pause and two threads
// allocate and free large blocks, which can take the address range that a patch needs.

import lp "../../../livepatch"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

VERSION :: #config(VERSION, 1)
LAST_VERSION :: 8
CALLERS :: 4

calls: [CALLERS]int
bad:   int
blocks: int

leaf :: #force_no_inline proc(x: int) -> int {
	return x * 1000 + VERSION
}

// Both calls must see a whole version, but a commit can come between them
pair :: #force_no_inline proc(x: int) -> (first, second: int) {
	return leaf(x), leaf(x + 1)
}

stored := leaf

valid :: proc(got, x: int) -> bool {
	version := got - x * 1000
	return version >= 1 && version <= 8
}

// Stays in its first body through all patches
@(optimization_mode="none")
caller :: proc(index: int) {
	for x := 0; ; x = (x + 1) % 5000 {
		first, second := pair(x)
		if !valid(first, x) || !valid(second, x + 1) || !valid(stored(x), x) {
			sync.atomic_add(&bad, 1)
		}
		sync.atomic_add(&calls[index], 1)
	}
}

@(optimization_mode="none")
allocator_load :: proc() {
	kept: [16][]u8
	for i := 0; ; i += 1 {
		slot := i * 7 % len(kept)
		delete(kept[slot])
		kept[slot] = make([]u8, (1 + i * 5 % 12) << 20)
		kept[slot][len(kept[slot]) - 1] = u8(i)
		sync.atomic_add(&blocks, 1)
		time.sleep(100 * time.Microsecond)
	}
}

// A different set of procedures is new in each version
when VERSION % 2 == 0 {
	even_only :: proc(x: int) -> int {return x + VERSION}
	extra :: proc(x: int) -> int {return even_only(x)}
} else {
	odd_only :: proc(x: int) -> int {return x + VERSION}
	extra :: proc(x: int) -> int {return odd_only(x)}
}

setup :: proc() {
	for index in 0 ..< CALLERS {
		thread.create_and_start_with_poly_data(index, caller)
	}
	for _ in 0 ..< 2 {
		thread.create_and_start(allocator_load)
	}
}

checks :: proc(v: int) {
	check("direct call", leaf(3), 3000 + v)
	check("stored pointer", stored(4), 4000 + v)
	check("procedure of this version", extra(100), 100 + v)
	before, blocks_before := calls, sync.atomic_load(&blocks)
	running := 0
	for start := time.tick_now(); running < CALLERS && time.tick_since(start) < 10 * time.Second; {
		time.sleep(time.Millisecond)
		running = 0
		for &count, i in calls {
			running += int(sync.atomic_load(&count) > before[i])
		}
	}
	check("all callers still run", running, CALLERS)
	for start := time.tick_now(); sync.atomic_load(&blocks) == blocks_before && time.tick_since(start) < 10 * time.Second; {
		time.sleep(time.Millisecond)
	}
	check("the allocations still run", sync.atomic_load(&blocks) > blocks_before, true)
	check("calls that saw no whole version", sync.atomic_load(&bad), 0)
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
