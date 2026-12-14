package process

// Explicit child environments. A child never inherits the caller's
// environment: drivers select names, this package validates the layers,
// counts storage with saturating arithmetic before allocating, and builds
// NUL-terminated copies. Entry slices are any type with `name` and `value`
// string fields (agent.Env_Entry); they are only borrowed while validating and
// copying.

import "core:mem"

Env_Fault :: enum u8 {
	None,
	Too_Many, // more than ARG_ENV_ENTRY_LIMIT entries in one layer
	Invalid, // empty or '='-bearing name, NUL or non-UTF-8 text
	Duplicate, // two entries of one layer share a name
}

// check_env validates one layer: unique, nonempty, '='-free names and NUL-free
// UTF-8 names and values.
check_env :: proc(entries: []$E) -> Env_Fault {
	if len(entries) > ARG_ENV_ENTRY_LIMIT {
		return .Too_Many
	}
	for e, i in entries {
		if len(e.name) == 0 || !valid_text(e.name) || !valid_text(e.value) {
			return .Invalid
		}
		for j in 0 ..< len(e.name) {
			if e.name[j] == '=' {
				return .Invalid
			}
		}
		for k in 0 ..< i {
			if entries[k].name == e.name {
				return .Duplicate
			}
		}
	}
	return .None
}

// lookup_env finds name in overrides first, then base.
lookup_env :: proc(overrides, base: []$E, name: string) -> (value: string, found: bool) {
	for e in overrides {
		if e.name == name {
			return e.value, true
		}
	}
	for e in base {
		if e.name == name {
			return e.value, true
		}
	}
	return "", false
}

ENV_SELECT_MAX :: 8

// Env_Plan is the selected, sized environment. It borrows the caller's
// strings; nothing is allocated until build_envp.
Env_Plan :: struct {
	names:  [ENV_SELECT_MAX]string,
	values: [ENV_SELECT_MAX]string,
	count:  int,
	bytes:  int, // envp storage including the NULL terminator, saturating
}

@(private)
sat_add :: proc(a, b: int) -> int {
	if b > max(int) - a {
		return max(int)
	}
	return a + b
}

// plan_env selects the allowed names that are present (overrides win) and
// sizes the storage: each entry is its text, '=', NUL and one pointer, plus the
// terminating pointer. It fails only when selected cannot be planned.
plan_env :: proc(selected: []string, overrides, base: []$E) -> (plan: Env_Plan, ok: bool) {
	if len(selected) > ENV_SELECT_MAX {
		return plan, false
	}
	plan.bytes = size_of(cstring)
	for name in selected {
		value, present := lookup_env(overrides, base, name)
		if !present {
			continue
		}
		plan.names[plan.count] = name
		plan.values[plan.count] = value
		plan.count += 1
		entry := sat_add(sat_add(len(name), 1), sat_add(len(value), 1))
		plan.bytes = sat_add(plan.bytes, sat_add(entry, size_of(cstring)))
	}
	return plan, true
}

// build_envp allocates one exact entry per planned name plus the vector. On
// failure everything already copied is wiped before the failure is reported.
build_envp :: proc(plan: ^Env_Plan, a: mem.Allocator) -> (envp: [^]cstring, ok: bool) {
	vec, verr := make([]cstring, plan.count + 1, a)
	if verr != nil {
		return nil, false
	}
	for i in 0 ..< plan.count {
		name, value := plan.names[i], plan.values[i]
		entry, eerr := make([]u8, len(name) + 1 + len(value) + 1, a)
		if eerr != nil {
			wipe_envp(raw_data(vec))
			return nil, false
		}
		copy(entry, name)
		entry[len(name)] = '='
		copy(entry[len(name) + 1:], value)
		vec[i] = cstring(raw_data(entry))
	}
	return raw_data(vec), true
}

// wipe_envp zeroes every entry text of a NULL-terminated vector in place.
wipe_envp :: proc(envp: [^]cstring) {
	if envp == nil {
		return
	}
	for i := 0; envp[i] != nil; i += 1 {
		s := string(envp[i])
		if len(s) > 0 {
			mem.zero_explicit(raw_data(s), len(s))
		}
	}
}
