#+build windows amd64, linux amd64, darwin arm64
package livepatch

import "core:strings"

added_globals: map[string]rawptr // stable key -> live address

register_added_global :: proc(key: string, address: rawptr, size: int) {
	if key != "" && key not_in added_globals {
		added_globals[strings.clone(key)] = address
		if size > 0 {
			variable_sizes[uintptr(address)] = size
		}
	}
}
