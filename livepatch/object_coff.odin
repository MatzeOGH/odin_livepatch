#+build windows amd64
package livepatch

import pe "core:debug/pe"
import "core:mem"
import "core:slice"
import "core:strings"

Loaded_Object :: struct {
	path: string,
	data: []byte,
	view: Coff_View,
	out:  []byte, // the rewritten object
}

parse_object :: proc(path: string, data: []byte) -> (object: Loaded_Object, ok: bool) {
	view := parse_coff(data) or_return
	if view.section_count == 0 {
		return
	}
	return Loaded_Object{path = path, data = data, view = view}, true
}

object_max_image_size :: proc(object: Loaded_Object) -> (size: int) {
	for section_index in 0 ..< object.view.section_count {
		section := coff_section_header(object.data, object.view.section_headers_offset, section_index)
		if !is_discarded_section(section) {
			size += max(int(section.virtual_size), int(section.size_of_raw_data)) + coff_section_align(section)
		}
	}
	return
}

next_object_symbol :: proc(object: Loaded_Object, cursor: ^int) -> (symbol: Object_Symbol, ok: bool) {
	view := object.view
	coff_symbol, symbol_index := next_coff_symbol(object.data, view.symbol_table_offset, view.symbol_count, cursor) or_return
	symbol.name = coff_symbol_name(coff_symbol, object.data, view.string_table_offset)
	symbol.local = coff_symbol.storage_class == .STATIC

	def_section := coff_symbol_section(coff_symbol)
	if def_section > 0 {
		symbol.exported = coff_symbol.storage_class == .EXTERNAL
	} else if def_section == 0 {
		// A weak external defines its name through its default, the tag symbol.
		aux, weak := coff_weak_external_aux(object.data, view.symbol_table_offset, symbol_index, coff_symbol)
		if weak && int(aux.tag_index) < view.symbol_count {
			symbol.exported = true
			def_section = coff_symbol_section(coff_symbol_at(object.data, view.symbol_table_offset, int(aux.tag_index)))
		} else if coff_symbol.storage_class == .EXTERNAL {
			symbol.kind = .Undefined
			return symbol, true
		}
	}
	if def_section <= 0 || def_section > view.section_count {
		return symbol, true // UNDEF with no default, ABS, DEBUG
	}

	section := coff_section_header(object.data, view.section_headers_offset, def_section - 1)
	section_name := object_section_name(section, object.data, view.string_table_offset)
	switch {
	case is_discarded_section(section),
	     coff_symbol_section(coff_symbol) > 0 && is_object_local(coff_symbol, symbol.name, section_name),
	     strings.has_prefix(symbol.name, ".weak."),
	     section_name == ".tls$":
		symbol.kind = .Skipped
	case section.characteristics & .MEM_EXECUTE != {}:
		symbol.kind = .Code
	case section.characteristics & .MEM_WRITE != {}:
		symbol.kind = .Data
	case:
		symbol.kind = .Skipped
	}
	return symbol, true
}

// Not relevant for windows
Near_References :: struct {}

find_near_references :: proc(objects: []Loaded_Object) -> Near_References {
	return {}
}

needs_near_address :: proc(refs: Near_References, name: string) -> bool {
	return true
}

absolute_symbols_object :: proc(merged: Merged_Symbols) -> []byte {
	cell_count := len(merged.debug_cells)
	symbol_count := len(merged.aliases) + len(merged.call_aliases) + len(merged.externals) + cell_count
	string_table_size := 4
	for _, alias in merged.aliases      do string_table_size += len(alias) + 1
	for _, alias in merged.call_aliases do string_table_size += len(alias) + 1
	for name in merged.externals        do string_table_size += len(name) + 1
	for name in merged.debug_cells      do string_table_size += len(name) + 1

	section_count := cell_count > 0 ? 1 : 0
	cells_offset := FILE_HEADER_SIZE + section_count * SECTION_HEADER_SIZE
	symbol_table_offset := cells_offset + cell_count * 8
	string_table_offset := symbol_table_offset + symbol_count * pe.COFF_SYMBOL_SIZE
	out := make([]byte, string_table_offset + string_table_size, context.temp_allocator)

	symbols := slice.into_dynamic(slice.reinterpret([]Coff_Symbol, out[symbol_table_offset:string_table_offset]))
	string_table := slice.into_dynamic(out[string_table_offset:])
	append(&string_table, 0, 0, 0, 0)

	add_absolute_symbol :: proc(symbols: ^[dynamic]Coff_Symbol, string_table: ^[dynamic]u8, name: string, address: rawptr, section := i16le(pe.IMAGE_SYM_ABSOLUTE)) {
		symbol := Coff_Symbol{value = u32le(uintptr(address)), section_number = section, storage_class = .EXTERNAL}
		(^u32le)(&symbol.name[4])^ = u32le(len(string_table))
		append(string_table, name)
		append(string_table, 0)
		append(symbols, symbol)
	}

	for name, alias in merged.aliases {
		add_absolute_symbol(&symbols, &string_table, alias, merged.bound_addresses[name])
	}
	for name, alias in merged.call_aliases {
		add_absolute_symbol(&symbols, &string_table, alias, call_target(merged, name))
	}
	for name, address in merged.externals {
		add_absolute_symbol(&symbols, &string_table, name, address)
	}

	cells := slice.into_dynamic(out[cells_offset:symbol_table_offset])
	for name, address in merged.debug_cells {
		add_absolute_symbol(&symbols, &string_table, name, rawptr(uintptr(len(cells))), section = 1)
		cell := u64le(uintptr(address))
		append(&cells, ..mem.ptr_to_bytes(&cell)) // bytes: cells_offset is not 8-aligned
	}
	(^u32le)(raw_data(string_table[:]))^ = u32le(string_table_size)
	assert(len(symbols) == symbol_count && len(string_table) == string_table_size)

	file_header := (^pe.File_Header)(raw_data(out))
	file_header.machine = .AMD64
	file_header.number_of_sections = u16le(section_count)
	file_header.pointer_to_symbol_table = u32le(symbol_table_offset)
	file_header.number_of_symbols = u32le(symbol_count)
	if section_count > 0 {
		section := coff_section_header(out, FILE_HEADER_SIZE, 0)
		copy(section.name[:], ".rdata")
		section.size_of_raw_data = u32le(cell_count * 8)
		section.pointer_to_raw_data = u32le(cells_offset)
		section.characteristics = .CNT_INITIALIZED_DATA | .MEM_READ | .ALIGN_8BYTES
	}
	return out
}

startup_references :: proc(objects: []Loaded_Object) -> []Startup_Reference {
	references := make([dynamic]Startup_Reference, context.temp_allocator)
	Range :: struct {
		section, start, end: int,
		kind:                Startup_Proc_Kind,
	}
	ranges := make([dynamic]Range, context.temp_allocator)
	for &object in objects {
		data, view := object.data, object.view
		clear(&ranges)
		cursor := 0
		for symbol in next_coff_symbol(data, view.symbol_table_offset, view.symbol_count, &cursor) {
			section := coff_symbol_section(symbol)
			if section <= 0 || section > view.section_count {
				continue
			}
			if kind := startup_proc_kind(coff_symbol_name(symbol, data, view.string_table_offset)); kind != .None {
				size := coff_section_header(data, view.section_headers_offset, section - 1).size_of_raw_data
				append(&ranges, Range{section, int(symbol.value), int(size), kind})
			}
		}
		if len(ranges) == 0 {
			continue
		}
		cursor = 0
		for symbol in next_coff_symbol(data, view.symbol_table_offset, view.symbol_count, &cursor) {
			for &init_range in ranges {
				if coff_symbol_section(symbol) == init_range.section && int(symbol.value) > init_range.start {
					init_range.end = min(init_range.end, int(symbol.value))
				}
			}
		}
		for init_range in ranges {
			for relocation in coff_section_relocations(data, view.section_headers_offset, init_range.section - 1) {
				if site := int(relocation.virtual_address); site < init_range.start || site >= init_range.end || int(relocation.symbol_table_index) >= view.symbol_count {
					continue
				}
				name := coff_symbol_name(coff_symbol_at(data, view.symbol_table_offset, int(relocation.symbol_table_index)), data, view.string_table_offset)
				append(&references, Startup_Reference{name, init_range.kind})
			}
		}
	}
	return references[:]
}
