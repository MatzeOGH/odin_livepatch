#+build windows amd64
package livepatch

import pe "core:debug/pe"
import "core:mem"
import "core:slice"
import "core:strings"

// One for each symbol index of an object
Symbol_Binding :: struct {
	live_address: uintptr,    // 0 when the symbol stays in the patch
	alias:        Maybe(u32), // symbol index of its `lp$N`. It can be index 0: kept data becomes its own alias.
	call_alias:   u32,        // symbol index of its `lp$cN`, 0 until a call needs it
	debug_cell:   u32,        // symbol index of its `lp$r<name>`, 0 until a debug record needs it
	call_name:    string,     // link name of a symbol that can get an `lp$cN`
}

Coff_Rewrite :: struct {
	object:            ^Loaded_Object,
	added_symbols:     [dynamic]Coff_Symbol,
	added_strings:     [dynamic]u8,
	string_table_size: int, // of the object, before the added strings
}

retarget_object_references :: proc(object: ^Loaded_Object, merged: ^Merged_Symbols) -> (out: []byte, failed: string) {
	data := object.data
	view := object.view

	if view.string_table_offset + 4 > len(data) {
		return nil, "<string table>"
	}
	string_table_size := int((^u32)(raw_data(data[view.string_table_offset:]))^)
	if view.string_table_offset + string_table_size != len(data) {
		return nil, "<string table not at end of object>"
	}

	bindings := make([]Symbol_Binding, view.symbol_count, context.temp_allocator)
	rewrite := Coff_Rewrite{
		object            = object,
		added_symbols     = make([dynamic]Coff_Symbol, context.temp_allocator),
		added_strings     = make([dynamic]u8, context.temp_allocator),
		string_table_size = string_table_size,
	}

	cursor := 0

	for symbol, symbol_index in next_coff_symbol(data, view.symbol_table_offset, view.symbol_count, &cursor) {
		name := coff_symbol_name(symbol, data, view.string_table_offset)
		section_number := coff_symbol_section(symbol)

		if section_number == pe.IMAGE_SYM_UNDEFINED {
			if external_address, found := merged.externals[name]; found {
				bindings[symbol_index].live_address = uintptr(external_address)
			}
		}

		address := merged.bound_addresses[name] or_continue
		if section_number > view.section_count {
			return nil, name
		}

		if section_number > 0 {
			section := coff_section_header(data, view.section_headers_offset, section_number - 1)
			if is_object_local(symbol, name, object_section_name(section, data, view.string_table_offset)) {
				continue
			}
			if section.characteristics & (.MEM_EXECUTE | .LNK_COMDAT) == {} {
				// Data: the definition becomes the undefined `lp$N`.
				bindings[symbol_index] = {live_address = uintptr(address), alias = u32(symbol_index)}
				set_long_name(&rewrite, symbol, get_or_add_alias(&merged.aliases, "lp$", name))
				symbol.section_number = pe.IMAGE_SYM_UNDEFINED
				symbol.value = 0
				symbol.storage_class = .EXTERNAL
				continue
			}
		}

		alias := add_external(&rewrite, get_or_add_alias(&merged.aliases, "lp$", name))
		bindings[symbol_index] = {live_address = uintptr(address), alias = alias, call_name = name}
	}

	// Debug records of kept data point at the live storage (see Debug_Types)
	types := Debug_Types{refs = make(map[u32]u32, context.temp_allocator), records = make([dynamic]u8, context.temp_allocator), section = -1}

	for section_index in 0 ..< view.section_count {
		section := coff_section_header(data, view.section_headers_offset, section_index)
		if coff_section_name(section) == ".debug$T" {
			types.section = section_index
			types.next = CV_FIRST_TYPE + u32(cv_type_count(data, section))
		}
	}

	for section_index in 0 ..< view.section_count {
		section := coff_section_header(data, view.section_headers_offset, section_index)
		if coff_section_name(section) == ".drectve" {
			strip_exports(data, section)
		}
		if coff_section_name(section) == ".debug$S" && types.section >= 0 {
			relocations := coff_section_relocations(data, view.section_headers_offset, section_index)
			for relocation_index in retarget_debug_records(data, section, relocations, bindings, &types) {
				symbol_index := int(relocations[relocation_index].symbol_table_index)
				binding := &bindings[symbol_index]
				if binding.debug_cell == 0 {
					name := strings.concatenate({"lp$r", coff_symbol_name(coff_symbol_at(data, view.symbol_table_offset, symbol_index), data, view.string_table_offset)}, context.temp_allocator)
					merged.debug_cells[name] = rawptr(binding.live_address)
					binding.debug_cell = add_external(&rewrite, name)
				}
				// The SECREL of the offset and the SECTION of the section index
				relocations[relocation_index].symbol_table_index = u32le(binding.debug_cell)
				relocations[relocation_index + 1].symbol_table_index = u32le(binding.debug_cell)
			}
		}

		if is_discarded_section(section) {
			continue
		}

		relocations := coff_section_relocations(data, view.section_headers_offset, section_index)
		raw_offset := int(section.pointer_to_raw_data)
		kept := 0

		for relocation in relocations {
			relocation := relocation
			symbol_index := int(relocation.symbol_table_index)
			site := raw_offset + int(relocation.virtual_address)
			if symbol_index >= view.symbol_count {
				return nil, "<relocation symbol out of range>"
			}
			binding := &bindings[symbol_index]

			switch {
			case relocation.type == .AMD64_SECREL:
				symbol := coff_symbol_at(data, view.symbol_table_offset, symbol_index)
				name := coff_symbol_name(symbol, data, view.string_table_offset)
				tls_target, found := exe_symbol_address(name, merged.static_keys)
				tls_start, have_tls := tls_template_start()
				tls_offset := i64(uintptr(tls_target)) - i64(tls_start)
				if !found || !have_tls || tls_offset < 0 || tls_offset > i64(max(u32)) || site + 4 > len(data) {
					return nil, name
				}
				(^u32)(raw_data(data[site:]))^ += u32(tls_offset)
				continue // removed

			case relocation.type == .AMD64_ADDR64:
				if binding.live_address != 0 {
					if site + 8 > len(data) {
						return nil, "<relocation out of bounds>"
					}
					(^u64)(raw_data(data[site:]))^ += u64(binding.live_address)
					continue // removed
				}

			case relocation.type >= .AMD64_REL32 && relocation.type <= .AMD64_REL32_5:
				is_call := relocation.type == .AMD64_REL32 && section.characteristics & .MEM_EXECUTE != {} && relocation.virtual_address > 0 && (data[site - 1] == 0xE8 || data[site - 1] == 0xE9)
				if is_call && binding.call_name != "" {
					if binding.call_alias == 0 {
						binding.call_alias = add_external(&rewrite, get_or_add_alias(&merged.call_aliases, "lp$c", binding.call_name))
					}
					relocation.symbol_table_index = u32le(binding.call_alias)
				} else if alias_index, aliased := binding.alias.?; aliased {
					relocation.symbol_table_index = u32le(alias_index)
				}
			}
			relocations[kept] = relocation
			kept += 1
		}

		set_section_relocation_count(data, view.section_headers_offset, section_index, kept)
	}

	// New symbols go before the string table, a grown .debug$T after it.
	added_symbols_offset := view.string_table_offset
	new_string_table_offset := added_symbols_offset + len(rewrite.added_symbols) * pe.COFF_SYMBOL_SIZE
	types_offset := mem.align_forward_int(new_string_table_offset + string_table_size + len(rewrite.added_strings), 4)
	old_types: []byte

	if len(types.records) > 0 {
		section := coff_section_header(data, view.section_headers_offset, types.section)
		old_types = data[int(section.pointer_to_raw_data):][:int(section.size_of_raw_data)]
	}

	out = make([]byte, len(old_types) > 0 ? types_offset + len(old_types) + len(types.records) : new_string_table_offset + string_table_size + len(rewrite.added_strings), context.temp_allocator)
	copy(out, data[:added_symbols_offset])
	copy(out[added_symbols_offset:], slice.to_bytes(rewrite.added_symbols[:]))
	copy(out[new_string_table_offset:], data[view.string_table_offset:])
	copy(out[new_string_table_offset + string_table_size:], rewrite.added_strings[:])
	(^u32le)(raw_data(out[new_string_table_offset:]))^ = u32le(string_table_size + len(rewrite.added_strings))
	file_header := (^pe.File_Header)(raw_data(out))
	file_header.number_of_symbols = u32le(view.symbol_count + len(rewrite.added_symbols))

	if len(old_types) > 0 {
		copy(out[types_offset:], old_types)
		copy(out[types_offset + len(old_types):], types.records[:])
		section := coff_section_header(out, view.section_headers_offset, types.section)
		section.pointer_to_raw_data = u32le(types_offset)
		section.size_of_raw_data = u32le(len(old_types) + len(types.records))
	}

	return out, ""
}

set_long_name :: proc(rewrite: ^Coff_Rewrite, symbol: ^Coff_Symbol, name: string) {
	symbol.name = {}
	(^u32le)(&symbol.name[4])^ = u32le(rewrite.string_table_size + len(rewrite.added_strings))
	append(&rewrite.added_strings, name)
	append(&rewrite.added_strings, 0)
}

add_external :: proc(rewrite: ^Coff_Rewrite, name: string) -> u32 {
	symbol := Coff_Symbol{storage_class = .EXTERNAL}
	set_long_name(rewrite, &symbol, name)
	append(&rewrite.added_symbols, symbol)
	return u32(rewrite.object.view.symbol_count + len(rewrite.added_symbols) - 1)
}

// A debug record of kept data becomes a reference through a cell `lp$r<name>` that holds the live address.
CV_FIRST_TYPE :: 0x1000
CV_S_SKIP :: 0x0007
CV_S_LDATA32 :: 0x110C
CV_S_GDATA32 :: 0x110D
CV_S_LTHREAD32 :: 0x1112
CV_S_GTHREAD32 :: 0x1113
CV_LF_POINTER :: 0x1002
// CV_PTR_64 (0x0C), mode CV_PTR_MODE_LVREF (1 << 5), size 8 (8 << 13)
CV_REFERENCE_64 :: 0x0C | 1 << 5 | 8 << 13

Debug_Types :: struct {
	section: int,         // the .debug$T section, or -1
	next:    u32,         // the index of the next new type record
	refs:    map[u32]u32, // type index -> index of its reference type
	records: [dynamic]u8, // the new type records
}

// The number of type records in a .debug$T section, after its 4-byte signature
cv_type_count :: proc(data: []byte, section: ^pe.Section_Header32) -> (count: int) {
	start := int(section.pointer_to_raw_data)
	end := start + int(section.size_of_raw_data)
	if end > len(data) {
		return
	}

	for pos := start + 4; pos + 2 <= end; count += 1 {
		pos += 2 + int((^u16le)(raw_data(data[pos:]))^)
	}

	return
}

// Makes kept data records references and thread-local records S_SKIP. Returns the SECREL index of each data record.
retarget_debug_records :: proc(data: []byte, section: ^pe.Section_Header32, relocations: []Coff_Reloc, bindings: []Symbol_Binding, types: ^Debug_Types) -> []int {
	found := make([dynamic]int, context.temp_allocator)
	start := int(section.pointer_to_raw_data)
	end := start + int(section.size_of_raw_data)

	for relocation, relocation_index in relocations {
		if relocation.type != .AMD64_SECREL || relocation_index + 1 >= len(relocations) {
			continue
		}
		next := relocations[relocation_index + 1]
		if next.type != .AMD64_SECTION || next.symbol_table_index != relocation.symbol_table_index || next.virtual_address != relocation.virtual_address + 4 {
			continue
		}
		// The record: length (2), kind (2), type index (4), then the offset with this relocation
		offset_at := start + int(relocation.virtual_address)
		if offset_at - 8 < start || offset_at + 6 > end || end > len(data) {
			continue
		}
		kind := (^u16le)(raw_data(data[offset_at - 6:]))
		if kind^ == CV_S_LTHREAD32 || kind^ == CV_S_GTHREAD32 {
			kind^ = CV_S_SKIP
			continue
		}
		symbol_index := int(relocation.symbol_table_index)
		if kind^ != CV_S_LDATA32 && kind^ != CV_S_GDATA32 || symbol_index >= len(bindings) || bindings[symbol_index].live_address == 0 {
			continue
		}
		type_index := (^u32le)(raw_data(data[offset_at - 4:]))
		ref, made := types.refs[u32(type_index^)]
		if !made {
			ref = types.next
			types.next += 1
			types.refs[u32(type_index^)] = ref
			record := struct #packed {
				length, kind: u16le,
				referent, attributes: u32le,
			}{10, CV_LF_POINTER, type_index^, CV_REFERENCE_64}
			append(&types.records, ..mem.ptr_to_bytes(&record))
		}
		type_index^ = u32le(ref)
		append(&found, relocation_index)
	}
	return found[:]
}

strip_exports :: proc(data: []byte, section: ^pe.Section_Header32) {
	start := int(section.pointer_to_raw_data)
	end := start + int(section.size_of_raw_data)
	if start <= 0 || end > len(data) {
		return
	}
	text := data[start:end]
	for pos := 0; pos < len(text); {
		if text[pos] != '/' && text[pos] != '-' {
			pos += 1
			continue
		}
		if pos + 8 > len(text) || !strings.equal_fold(string(text[pos + 1:pos + 8]), "export:") {
			pos += 1
			continue
		}
		// The directive ends at the first space outside quotes.
		quoted := false
		directive_end := pos
		for directive_end < len(text) && (quoted || (text[directive_end] != ' ' && text[directive_end] != 0)) {
			if text[directive_end] == '"' {
				quoted = !quoted
			}
			text[directive_end] = ' '
			directive_end += 1
		}
		pos = directive_end
	}
}

set_section_relocation_count :: proc(data: []byte, section_headers_offset, section_index, relocation_count: int) {
	section := coff_section_header(data, section_headers_offset, section_index)

	if section.characteristics & .LNK_NRELOC_OVFL != {} && section.number_of_relocations == 0xFFFF {
		placeholder := (^Coff_Reloc)(raw_data(data[int(section.pointer_to_relocations):]))
		placeholder.virtual_address = u32le(relocation_count + 1)
		return
	}

	section.number_of_relocations = u16le(relocation_count)
}
