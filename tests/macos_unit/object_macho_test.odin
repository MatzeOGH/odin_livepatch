#+build darwin arm64
package macos_unit

import lp "../../livepatch"
import "core:log"
import "core:testing"

@(test)
test_macho_object :: proc(t: ^testing.T) {
	merged: lp.Merged_Symbols
	merged.externals = make(map[string]rawptr, context.temp_allocator)
	merged.externals["test_external"] = rawptr(uintptr(0x1234_5678))
	merged.externals["test_other"] = rawptr(uintptr(0x9_8765_4320))
	data := lp.absolute_symbols_object(merged)
	log.infof("absolute_symbols_object: %d bytes", len(data))

	object, ok := lp.parse_object("lp_abs.o", data)
	testing.expect(t, ok, "the object parses")
	if !ok {
		return
	}
	testing.expect_value(t, object.view.header.filetype, lp.MH_OBJECT)
	testing.expect_value(t, len(object.view.sections), 1)
	testing.expect_value(t, len(object.view.symbols), 1 + len(merged.externals))

	found := make(map[string]bool, context.temp_allocator)
	cursor := 0
	for symbol in lp.next_object_symbol(object, &cursor) {
		log.infof("  next_object_symbol: %-20s kind=%v local=%v exported=%v size=%d", symbol.name, symbol.kind, symbol.local, symbol.exported, symbol.size)
		found[symbol.name] = true
		switch symbol.name {
		case lp.ENTRY_SYMBOL:
			testing.expect_value(t, symbol.kind, lp.Symbol_Kind.Code)
			testing.expect(t, symbol.exported, "the entry symbol is a definition")
			testing.expect(t, !symbol.local, "the entry symbol is external")
		case "test_external", "test_other":
			testing.expect_value(t, symbol.kind, lp.Symbol_Kind.Skipped) // absolute
		}
	}
	testing.expect(t, found[lp.ENTRY_SYMBOL], "the object has the entry symbol")
	testing.expect(t, found["test_external"], "the object has test_external")
	testing.expect(t, found["test_other"], "the object has test_other")
	for symbol in object.view.symbols {
		name := lp.macho_symbol_name(object.view, symbol)
		if want, is_external := merged.externals[name]; is_external {
			testing.expect_value(t, symbol.n_type & lp.N_TYPE, lp.N_ABS)
			testing.expect_value(t, symbol.n_value, u64(uintptr(want)))
		}
	}
	testing.expect(t, lp.object_max_image_size(object) > 0, "the object needs room in the image")
}

// A __DATA,__data section at address 0x100 with the given symbols, and a live address for `kept` names
@(private = "file")
test_rewrite :: proc(symbols: []lp.Nlist_64, names: string, merged: ^lp.Merged_Symbols, object: ^lp.Loaded_Object, section: ^lp.Section_64) -> lp.Macho_Rewrite {
	copy(section.sectname[:], "__data")
	copy(section.segname[:], "__DATA")
	section.addr, section.size = 0x100, 0x100
	object.view.sections = make([dynamic]^lp.Section_64, context.temp_allocator)
	append(&object.view.sections, section)
	object.view.symbols = symbols
	object.view.string_table = transmute([]u8)names
	object.fixups = make([dynamic]lp.Fixup, context.temp_allocator)
	merged.bound_addresses = make(map[string]rawptr, context.temp_allocator)
	return lp.make_macho_rewrite(object, merged)
}

@(test)
test_macho_outside_address :: proc(t: ^testing.T) {
	// ltmp1 marks the start of the section, where _a is. l_x is private data between _a and _b.
	names := "\x00ltmp1\x00_a\x00l_x\x00_b\x00"
	symbols := []lp.Nlist_64{
		{n_strx = 1,  n_type = lp.N_SECT, n_sect = 1, n_value = 0x100},
		{n_strx = 7,  n_type = lp.N_SECT, n_sect = 1, n_value = 0x100},
		{n_strx = 10, n_type = lp.N_SECT, n_sect = 1, n_value = 0x120},
		{n_strx = 14, n_type = lp.N_SECT, n_sect = 1, n_value = 0x140},
	}
	object: lp.Loaded_Object
	merged: lp.Merged_Symbols
	section: lp.Section_64
	rewrite := test_rewrite(symbols, names, &merged, &object, &section)
	merged.bound_addresses["a"] = rawptr(uintptr(0x5000))
	merged.bound_addresses["b"] = rawptr(uintptr(0x9000))

	Case :: struct {symbol: u32, addend: i64, want: uintptr, found: bool}
	cases := []Case{
		{1, 0, 0x5000, true},     // _a
		{1, 8, 0x5008, true},     // in _a
		{0, 0, 0x5000, true},     // ltmp1, where _a is
		{0, 8, 0x5008, true},     // in _a, from ltmp1
		{0, 0x48, 0x9008, true},  // in _b, from ltmp1
		{3, -8, 0x8FF8, true},    // before _b, as in b[i - 1]: from _b, not from l_x
		{1, 0x40, 0x5040, true},  // after _a, as an end pointer: from _a, not from _b
		{2, 0, 0, false},         // l_x: the patch has its own copy
		{0, 0x20, 0, false},      // l_x, from ltmp1
	}
	for c in cases {
		relocation := lp.Relocation_Info{symbolnum = c.symbol, is_extern = true, type = .ARM64_RELOC_PAGE21}
		address, _, found := lp.address_outside_module(rewrite, relocation, c.addend)
		testing.expectf(t, found == c.found && address == c.want, "symbol %d + %d: got %x %v, want %x %v", c.symbol, c.addend, address, found, c.want, c.found)
	}
}

@(test)
test_macho_marker_at_atom_start :: proc(t: ^testing.T) {
	// _c is an alternate entry in the atom of _a. A marker at _c would split the atom.
	names := "\x00_a\x00_c\x00"
	symbols := []lp.Nlist_64{
		{n_strx = 1, n_type = lp.N_SECT, n_sect = 1, n_value = 0x110},
		{n_strx = 4, n_type = lp.N_SECT, n_sect = 1, n_value = 0x120, n_desc = lp.N_ALT_ENTRY},
	}
	object: lp.Loaded_Object
	merged: lp.Merged_Symbols
	section: lp.Section_64
	rewrite := test_rewrite(symbols, names, &merged, &object, &section)
	lp.add_fixup(&rewrite, 0, 0x28, {}) // in _c
	lp.add_fixup(&rewrite, 0, 0x10, {}) // the start of _a
	lp.add_fixup(&rewrite, 0, 0x08, {}) // before each symbol: the atom of the section start
	testing.expect_value(t, len(rewrite.markers), 2)
	testing.expect_value(t, rewrite.markers[0].n_value, 0x110)
	testing.expect_value(t, rewrite.markers[1].n_value, 0x100)
	offsets := [3]u32{0x18, 0, 8}
	for fixup, index in object.fixups {
		testing.expect_value(t, fixup.offset, offsets[index])
	}
}
