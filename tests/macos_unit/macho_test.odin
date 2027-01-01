#+build darwin arm64
package macos_unit

// Run: odin test tests/macos_unit -use-separate-modules -define:ODIN_TEST_LOG_LEVEL=debug -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_THREADS=1

import lp "../../livepatch"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

@(thread_local) test_thread_local: int

test_probe: u8

// Not file-private: that would add `[macho_test.odin]::` to its link name
test_generic :: proc(x: $T) -> T {
	return x * 2
}

@(test)
test_macho_exe :: proc(t: ^testing.T) {
	test_thread_local = 1 // keeps the variable in the exe

	exe_path, path_err := os.get_executable_path(context.temp_allocator)
	testing.expect_value(t, path_err, nil)
	data, read_err := os.read_entire_file_from_path(exe_path, context.temp_allocator)
	testing.expect_value(t, read_err, nil)
	log.infof("exe: %s, %d bytes", exe_path, len(data))

	view, ok := lp.parse_macho(data)
	testing.expect(t, ok, "the exe parses")
	if !ok {
		return
	}
	log_view(view)
	testing.expect_value(t, view.header.magic, lp.MH_MAGIC_64)
	testing.expect_value(t, view.header.filetype, lp.MH_EXECUTE)
	testing.expect_value(t, view.header.cputype, lp.CPU_TYPE_ARM64)
	testing.expect(t, view.symbol_table != nil, "the exe has LC_SYMTAB")
	testing.expect(t, view.dynamic_symbol_table != nil, "the exe has LC_DYSYMTAB")
	testing.expect(t, len(view.symbols) > 0, "the exe has a symbol table")
	testing.expect(t, len(view.segments) == int(count_commands(data, view, lp.LC_SEGMENT_64)), "each LC_SEGMENT_64 is in segments")

	has_page_zero, has_text := false, false
	for segment in view.segments {
		if lp.fixed_name(&segment.segname) == "__PAGEZERO" {
			has_page_zero = true
			testing.expect_value(t, segment.initprot, 0)
		}
	}
	for section in view.sections {
		if lp.fixed_name(&section.segname) == "__TEXT" && lp.fixed_name(&section.sectname) == "__text" {
			has_text = true
			testing.expect(t, lp.macho_is_code(section), "__TEXT,__text holds code")
			bytes, bytes_ok := lp.macho_section_bytes(data, section)
			testing.expect(t, bytes_ok && len(bytes) == int(section.size), "the bytes of __TEXT,__text are in the file")
		}
	}
	testing.expect(t, has_page_zero, "the exe has __PAGEZERO")
	testing.expect(t, has_text, "the exe has __TEXT,__text")

	probe_value: uintptr
	for symbol in view.symbols {
		if lp.macho_symbol_section(view, symbol) != nil && lp.macho_raw_name(view, symbol) == "_macos_unit::test_probe" {
			probe_value = uintptr(symbol.n_value)
			testing.expect_value(t, lp.macho_symbol_name(view, symbol), "macos_unit::test_probe")
			testing.expect(t, !lp.macho_is_temporary(lp.macho_raw_name(view, symbol)), "a name with _ is not a temporary")
		}
	}
	testing.expect(t, probe_value != 0, "the exe has the symbol _macos_unit::test_probe")
	slide := uintptr(&test_probe) - probe_value
	log.infof("slide: 0x%x (live &test_probe 0x%x - n_value 0x%x)", slide, uintptr(&test_probe), probe_value)

	symbols := lp.read_macho_symbols(view, slide, allocator = context.temp_allocator)
	log.infof("read_macho_symbols: %d keys, %d starts", len(symbols.symbols), len(symbols.starts))
	for key, address in symbols.symbols {
		if strings.has_prefix(key, "livepatch::") {
			log.debugf("  symbol %-50s 0x%x", key, address)
		}
	}

	expect_address(t, symbols.symbols, "macos_unit::test_probe", uintptr(&test_probe))
	expect_address(t, symbols.symbols, "macos_unit::test_macho_exe", uintptr(rawptr(test_macho_exe)))
	expect_address(t, symbols.symbols, "livepatch::parse_macho", uintptr(rawptr(lp.parse_macho)))

	instances := 0
	testing.expect_value(t, test_generic(1), 2)
	testing.expect_value(t, test_generic(1.5), 3.0)
	for key, address in symbols.symbols {
		if strings.has_prefix(key, "macos_unit::test_generic") {
			log.infof("generic instance %s 0x%x", key, address)
			instances += 1
		}
	}
	testing.expect_value(t, instances, 2)
	testing.expect(t, len(symbols.starts) >= len(symbols.symbols), "each symbol has a start")
	testing.expect_value(t, slide & (0x4000 - 1), 0)

	if dynamic_symbol_table := view.dynamic_symbol_table; dynamic_symbol_table != nil {
		testing.expect_value(t, len(symbols.starts), int(dynamic_symbol_table.nlocalsym + dynamic_symbol_table.nextdefsym))
	}

	// Each 24-byte TLV descriptor in __thread_vars has a key
	for section in view.sections {
		if section.flags & lp.SECTION_TYPE != lp.S_THREAD_LOCAL_VARIABLES {
			continue
		}
		start := slide + uintptr(section.addr)
		descriptors := 0
		for key, address in symbols.symbols {
			if address >= start && address < start + uintptr(section.size) {
				log.debugf("  TLV descriptor %-42s 0x%x", key, address)
				descriptors += 1
			}
		}
		log.infof("__thread_vars: 0x%x bytes = %d descriptors, %d found", section.size, section.size / 24, descriptors)
		testing.expect_value(t, descriptors, int(section.size / 24))
		descriptor, found := symbols.symbols["macos_unit::test_thread_local"]
		testing.expect(t, found && descriptor >= start && descriptor < start + uintptr(section.size), "the thread-local has a TLV descriptor")
	}

	// Only compiler helpers have internal linkage under -use-separate-modules, so only they repeat
	addresses := make(map[string]uintptr, context.temp_allocator)
	ambiguous := make(map[string]int, context.temp_allocator)
	for symbol in view.symbols {
		raw_name := lp.macho_raw_name(view, symbol)
		if lp.macho_symbol_section(view, symbol) == nil || lp.macho_is_temporary(raw_name) {
			continue
		}
		name := lp.macho_symbol_name(view, symbol)
		if address, found := addresses[name]; found && address != uintptr(symbol.n_value) {
			ambiguous[name] += 1
		}
		addresses[name] = uintptr(symbol.n_value)
	}
	for name, extra in ambiguous {
		log.debugf("  ambiguous %-60s %d more definitions", name, extra)
		testing.expect(t, name not_in symbols.symbols, "an ambiguous name has no key")
		testing.expectf(t, strings.has_prefix(name, "__$"), "only compiler helpers repeat, but %s does", name)
	}
	log.infof("%d names, %d of them ambiguous", len(addresses), len(ambiguous))

	for section in view.sections {
		start := uintptr(section.addr)
		if lp.macho_is_code(section) && uintptr(rawptr(test_macho_exe)) - slide >= start && uintptr(rawptr(test_macho_exe)) - slide < start + uintptr(section.size) {
			bytes, _ := lp.macho_section_bytes(data, section)
			offset := int(uintptr(rawptr(test_macho_exe)) - slide - start)
			file_word := (^u32)(&bytes[offset])^
			live_word := (^u32)(rawptr(test_macho_exe))^
			log.infof("first instruction of test_macho_exe: file 0x%08x, live 0x%08x", file_word, live_word)
			testing.expect_value(t, live_word, file_word)
		}
	}
}

@(test)
test_macho_rejects :: proc(t: ^testing.T) {
	_, short_ok := lp.parse_macho([]byte{0xCF, 0xFA})
	log.infof("2 bytes: parsed=%v", short_ok)
	testing.expect(t, !short_ok, "refuses data shorter than a header")

	header := lp.Mach_Header_64{magic = lp.MH_MAGIC_64, cputype = 0x0100_0007} // x86-64
	_, x64_ok := lp.parse_macho(([^]byte)(&header)[:size_of(header)])
	log.infof("x86-64 header: parsed=%v", x64_ok)
	testing.expect(t, !x64_ok, "refuses x86-64")

	header.cputype = lp.CPU_TYPE_ARM64
	header.magic = 0xFEED_FACE // 32-bit
	_, magic_ok := lp.parse_macho(([^]byte)(&header)[:size_of(header)])
	log.infof("32-bit magic: parsed=%v", magic_ok)
	testing.expect(t, !magic_ok, "refuses a 32-bit Mach-O")

	header.magic = lp.MH_MAGIC_64
	header.ncmds = 1
	header.sizeofcmds = 1 << 20 // past the end of the data
	_, bad_ok := lp.parse_macho(([^]byte)(&header)[:size_of(header)])
	log.infof("load commands past the end: parsed=%v", bad_ok)
	testing.expect(t, !bad_ok, "refuses load commands past the end")

	header.ncmds = 0
	header.sizeofcmds = 0
	empty, empty_ok := lp.parse_macho(([^]byte)(&header)[:size_of(header)])
	log.infof("header with no load commands: parsed=%v segments=%d sections=%d", empty_ok, len(empty.segments), len(empty.sections))
	testing.expect(t, empty_ok, "accepts a header with no load commands")
}

log_view :: proc(view: lp.Macho_View) {
	header := view.header
	log.infof("header: magic=0x%x cputype=0x%x filetype=%d ncmds=%d sizeofcmds=%d flags=0x%x",
		header.magic, header.cputype, header.filetype, header.ncmds, header.sizeofcmds, header.flags)
	for segment in view.segments {
		log.infof("  segment %-16s vmaddr=0x%x vmsize=0x%x fileoff=0x%x filesize=0x%x initprot=%d maxprot=%d nsects=%d",
			lp.fixed_name(&segment.segname), segment.vmaddr, segment.vmsize, segment.fileoff, segment.filesize,
			segment.initprot, segment.maxprot, segment.nsects)
	}
	for section, index in view.sections {
		log.infof("    section %2d %s,%-20s address=0x%x size=0x%x offset=0x%x align=%d nreloc=%d type=0x%x flags=0x%x code=%v thread_local=%v",
			index + 1, lp.fixed_name(&section.segname), lp.fixed_name(&section.sectname), section.addr, section.size, section.offset,
			section.align, section.nreloc, section.flags & lp.SECTION_TYPE, section.flags, lp.macho_is_code(section), lp.macho_is_thread_local(section))
	}
	if symbol_table := view.symbol_table; symbol_table != nil {
		log.infof("  LC_SYMTAB: nsyms=%d symoff=0x%x strsize=%d stroff=0x%x", symbol_table.nsyms, symbol_table.symoff, symbol_table.strsize, symbol_table.stroff)
	}
	if dynamic_symbol_table := view.dynamic_symbol_table; dynamic_symbol_table != nil {
		log.infof("  LC_DYSYMTAB: locals %d+%d, external definitions %d+%d, undefined %d+%d, indirect %d",
			dynamic_symbol_table.ilocalsym, dynamic_symbol_table.nlocalsym, dynamic_symbol_table.iextdefsym, dynamic_symbol_table.nextdefsym,
			dynamic_symbol_table.iundefsym, dynamic_symbol_table.nundefsym, dynamic_symbol_table.nindirectsyms)
	}
	MAX_LOGGED :: 40
	for symbol, index in view.symbols {
		if index == MAX_LOGGED {
			log.debugf("  ... %d more symbols", len(view.symbols) - MAX_LOGGED)
			break
		}
		log.debugf("  nlist %4d %-50s type=0x%02x sect=%d desc=0x%x value=0x%x", index, lp.macho_raw_name(view, symbol), symbol.n_type, symbol.n_sect, symbol.n_desc, symbol.n_value)
	}
}

count_commands :: proc(data: []byte, view: lp.Macho_View, cmd: u32) -> (count: u32) {
	offset := size_of(lp.Mach_Header_64)
	for _ in 0 ..< view.header.ncmds {
		command := (^lp.Load_Command)(raw_data(data[offset:]))
		if command.cmd == cmd {
			count += 1
		}
		offset += int(command.cmdsize)
	}
	return
}

expect_address :: proc(t: ^testing.T, symbols: map[string]uintptr, key: string, want: uintptr, loc := #caller_location) {
	got, found := symbols[key]
	log.infof("%-30s found=%v got=0x%x want=0x%x", key, found, got, want)
	testing.expect(t, found, key, loc = loc)
	testing.expect_value(t, got, want, loc = loc)
}
