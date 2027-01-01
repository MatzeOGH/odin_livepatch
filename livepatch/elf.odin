#+build linux amd64
package livepatch

import "core:slice"
import "core:strings"

Elf64_Ehdr :: struct #packed {
	ident:     [16]u8,
	type:      u16,
	machine:   u16,
	version:   u32,
	entry:     u64,
	phoff:     u64,
	shoff:     u64,
	flags:     u32,
	ehsize:    u16,
	phentsize: u16,
	phnum:     u16,
	shentsize: u16,
	shnum:     u16,
	shstrndx:  u16,
}

Elf64_Shdr :: struct #packed {
	name:      u32,
	type:      u32,
	flags:     u64,
	addr:      u64,
	offset:    u64,
	size:      u64,
	link:      u32,
	info:      u32,
	addralign: u64,
	entsize:   u64,
}

Elf64_Phdr :: struct #packed {
	type:   u32,
	flags:  u32,
	offset: u64,
	vaddr:  u64,
	paddr:  u64,
	filesz: u64,
	memsz:  u64,
	align:  u64,
}

Elf64_Sym :: struct #packed {
	name:  u32,
	info:  Elf_Symbol_Info,
	other: u8,
	shndx: u16,
	value: u64,
	size:  u64,
}

Elf64_Rela :: struct #packed {
	offset: u64,
	info:   Elf_Rela_Info,
	addend: i64,
}

Elf_Symbol_Info :: bit_field u8 {
	type:    u8 | 4,
	binding: u8 | 4,
}

Elf_Rela_Info :: bit_field u64 {
	type:   Elf_Relocation_Type | 32,
	symbol: u32                 | 32,
}

ET_REL  :: 1
ET_EXEC :: 2
ET_DYN  :: 3

EM_X86_64 :: 62
ELF_MACHINE :: EM_X86_64

SHT_PROGBITS :: 1
SHT_SYMTAB   :: 2
SHT_STRTAB   :: 3
SHT_RELA     :: 4
SHT_NOBITS   :: 8

SHF_WRITE     :: 0x1
SHF_ALLOC     :: 0x2
SHF_EXECINSTR :: 0x4
SHF_TLS       :: 0x400

SHN_UNDEF  :: 0
SHN_ABS    :: 0xFFF1
SHN_COMMON :: 0xFFF2
SHN_XINDEX :: 0xFFFF

STB_LOCAL  :: 0
STB_GLOBAL :: 1
STB_WEAK   :: 2

STT_NOTYPE  :: 0
STT_OBJECT  :: 1
STT_FUNC    :: 2
STT_SECTION :: 3
STT_FILE    :: 4
STT_TLS     :: 6

PT_LOAD :: 1
PT_TLS  :: 7

PF_X :: 0x1
PF_W :: 0x2
PF_R :: 0x4

Elf_Relocation_Type :: enum u32 {
	R_X86_64_NONE          = 0,
	R_X86_64_64            = 1,
	R_X86_64_PC32          = 2,
	R_X86_64_GOT32         = 3,
	R_X86_64_PLT32         = 4,
	R_X86_64_GOTPCREL      = 9,
	R_X86_64_32            = 10,
	R_X86_64_32S           = 11,
	R_X86_64_DTPMOD64      = 16,
	R_X86_64_DTPOFF64      = 17,
	R_X86_64_TPOFF64       = 18,
	R_X86_64_TLSGD         = 19,
	R_X86_64_TLSLD         = 20,
	R_X86_64_DTPOFF32      = 21,
	R_X86_64_GOTTPOFF      = 22,
	R_X86_64_TPOFF32       = 23,
	R_X86_64_PC64          = 24,
	R_X86_64_GOTPCRELX     = 41,
	R_X86_64_REX_GOTPCRELX = 42,
}

Elf_View :: struct {
	header:             ^Elf64_Ehdr,
	sections:           []Elf64_Shdr,
	segments:           []Elf64_Phdr,
	section_name_table: []u8,
	symbol_table:       int, // index of the .symtab section, 0 if none
	symbols:            []Elf64_Sym,
	string_table:       []u8, // the names of symbols
}

parse_elf :: proc(data: []byte) -> (view: Elf_View, ok: bool) {
	if len(data) < size_of(Elf64_Ehdr) {
		return
	}
	header := (^Elf64_Ehdr)(raw_data(data))
	if string(header.ident[:4]) != "\x7fELF" || header.ident[4] != 2 || header.ident[5] != 1 || header.machine != ELF_MACHINE {
		return // not ELF64, little endian, for this CPU
	}
	view.header = header
	if header.shnum == 0 || int(header.shentsize) != size_of(Elf64_Shdr) || header.shstrndx == SHN_XINDEX {
		return
	}
	section_headers_offset := int(header.shoff)
	if section_headers_offset <= 0 || section_headers_offset + int(header.shnum) * size_of(Elf64_Shdr) > len(data) {
		return
	}
	view.sections = slice.reinterpret([]Elf64_Shdr, data[section_headers_offset:][:int(header.shnum) * size_of(Elf64_Shdr)])
	if header.phnum > 0 {
		program_headers_offset := int(header.phoff)
		if int(header.phentsize) != size_of(Elf64_Phdr) || program_headers_offset + int(header.phnum) * size_of(Elf64_Phdr) > len(data) {
			return
		}
		view.segments = slice.reinterpret([]Elf64_Phdr, data[program_headers_offset:][:int(header.phnum) * size_of(Elf64_Phdr)])
	}
	view.section_name_table = elf_section_bytes(data, view.sections[header.shstrndx]) or_return
	for &section, section_index in view.sections {
		if section.type == SHT_SYMTAB {
			if int(section.link) >= len(view.sections) || section.entsize != size_of(Elf64_Sym) {
				return
			}
			symbol_table_bytes := elf_section_bytes(data, section) or_return
			view.symbol_table = section_index
			view.symbols = slice.reinterpret([]Elf64_Sym, symbol_table_bytes)
			view.string_table = elf_section_bytes(data, view.sections[section.link]) or_return
			break
		}
	}
	return view, true
}

elf_section_bytes :: proc "contextless" (data: []byte, section: Elf64_Shdr) -> (bytes: []byte, ok: bool) {
	if section.type == SHT_NOBITS {
		return {}, true
	}
	start, size := int(section.offset), int(section.size)
	if start < 0 || size < 0 || start + size > len(data) {
		return
	}
	return data[start:][:size], true
}

elf_section_relocations :: proc "contextless" (data: []byte, section: Elf64_Shdr) -> (relocations: []Elf64_Rela, ok: bool) {
	bytes := elf_section_bytes(data, section) or_return
	if len(bytes) % size_of(Elf64_Rela) != 0 {
		return
	}
	return slice.reinterpret([]Elf64_Rela, bytes), true
}

elf_string_at :: proc "contextless" (table: []u8, offset: u32) -> string {
	if int(offset) >= len(table) {
		return ""
	}
	return strings.truncate_to_byte(string(table[offset:]), 0)
}

elf_section_name :: proc "contextless" (view: Elf_View, section: Elf64_Shdr) -> string {
	return elf_string_at(view.section_name_table, section.name)
}

elf_symbol_name :: proc "contextless" (view: Elf_View, symbol: Elf64_Sym) -> string {
	return elf_string_at(view.string_table, symbol.name)
}

// The index of the section that defines symbol. Not ok for undefined, absolute and common symbols
elf_symbol_section_index :: proc "contextless" (view: Elf_View, symbol: Elf64_Sym) -> (section_index: int, ok: bool) {
	if symbol.shndx == SHN_UNDEF || symbol.shndx >= 0xFF00 || int(symbol.shndx) >= len(view.sections) {
		return
	}
	return int(symbol.shndx), true
}

Elf_Symbols :: struct {
	symbols: map[string]uintptr, // stable_key -> live address
	starts:  [dynamic]uintptr,   // live address of every symbol
	tls:     map[string]uintptr, // stable_key -> offset in the TLS block, for STT_TLS
}

// With `stable_keys`, statics are indexed by stable_key, for lookups from a later build; without,
// by their full link name, for lookups from the same build.
read_elf_symbols :: proc(view: Elf_View, bias: uintptr, stable_keys := true, allocator := context.allocator) -> (out: Elf_Symbols) {
	out.symbols = make(map[string]uintptr, allocator)
	out.starts = make([dynamic]uintptr, allocator)
	out.tls = make(map[string]uintptr, allocator)

	keys: Static_Keys
	if stable_keys {
		names := make([dynamic]string, context.temp_allocator)
		for symbol in view.symbols {
			append(&names, elf_symbol_name(view, symbol))
		}
		keys = make_static_keys(names[:])
	}

	ambiguous := make(map[string]bool, context.temp_allocator)
	for symbol in view.symbols {
		section_index := elf_symbol_section_index(view, symbol) or_continue
		if view.sections[section_index].flags & SHF_ALLOC == 0 {
			continue
		}
		symbol_type := symbol.info.type
		if symbol_type == STT_SECTION || symbol_type == STT_FILE {
			continue
		}
		name := elf_symbol_name(view, symbol)
		if name == "" {
			continue
		}
		key := stable_key(keys, name)
		if symbol_type == STT_TLS {
			add_unambiguous_symbol(&out.tls, &ambiguous, key, uintptr(symbol.value), allocator)
			continue
		}
		live_address := bias + uintptr(symbol.value)
		append(&out.starts, live_address)
		add_unambiguous_symbol(&out.symbols, &ambiguous, key, live_address, allocator)
	}
	return
}
