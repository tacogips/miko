package httpturn

// Admission of the caller granted endpoint. The host names one exact base, its
// provider and its destination class. Nothing is resolved here, so the host
// must recheck the class when it connects. A rejected base is never echoed.

import "core:unicode/utf8"
import "../agent"

Host_Kind :: enum u8 {
	Invalid,
	Domain,
	Ipv4,
	Ipv6_Loopback,
}

@(private = "file")
is_lower_alnum :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9')
}

@(private = "file")
parse_octets :: proc(host: string) -> (o: [4]u8, ok: bool) {
	idx := 0
	for part in 0 ..< 4 {
		start := idx
		value := 0
		for idx < len(host) && host[idx] >= '0' && host[idx] <= '9' {
			value = value * 10 + int(host[idx] - '0')
			if value > 255 {
				return o, false
			}
			idx += 1
		}
		digits := idx - start
		// A leading zero is ambiguous (octal in some resolvers) and is rejected.
		if digits == 0 || digits > 3 || (digits > 1 && host[start] == '0') {
			return o, false
		}
		o[part] = u8(value)
		if part < 3 {
			if idx >= len(host) || host[idx] != '.' {
				return o, false
			}
			idx += 1
		}
	}
	return o, idx == len(host)
}

@(private = "file")
ipv4_public :: proc(o: [4]u8) -> bool {
	a, b := o[0], o[1]
	switch {
	case a == 0, a == 10, a == 127, a >= 224:
		return false
	case a == 100 && b >= 64 && b <= 127:
		return false
	case a == 169 && b == 254:
		return false
	case a == 172 && b >= 16 && b <= 31:
		return false
	case a == 192 && b == 168:
		return false
	case a == 192 && b == 0 && o[2] == 0:
		return false
	case a == 192 && b == 0 && o[2] == 2:
		return false
	case a == 198 && (b == 18 || b == 19):
		return false
	case a == 198 && b == 51 && o[2] == 100:
		return false
	case a == 203 && b == 0 && o[2] == 113:
		return false
	}
	return true
}

@(private = "file")
domain_valid :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > 253 {
		return false
	}
	label_len := 0
	for i in 0 ..< len(host) {
		b := host[i]
		if b == '.' {
			if label_len == 0 || host[i - 1] == '-' {
				return false
			}
			label_len = 0
			continue
		}
		if !(is_lower_alnum(b) || b == '-') {
			return false
		}
		if label_len == 0 && b == '-' {
			return false
		}
		label_len += 1
		if label_len > 63 {
			return false
		}
	}
	// A trailing dot, or digits and dots that are not a strict IPv4 address.
	if label_len == 0 || host[len(host) - 1] == '-' {
		return false
	}
	return true
}

// Splits a grant base into scheme, authority host, optional port and path.
// Only lowercase ASCII is admitted so that equal strings mean equal endpoints.
parse_base :: proc(base: string) -> (scheme_https: bool, host: string, kind: Host_Kind, ok: bool) {
	if len(base) == 0 || len(base) > 2048 {
		return
	}
	for i in 0 ..< len(base) {
		b := base[i]
		if b <= 0x20 || b >= 0x7f || b == '?' || b == '#' || b == '@' || b == '\\' || b == '%' {
			return
		}
		if b >= 'A' && b <= 'Z' {
			return
		}
	}
	rest: string
	switch {
	case len(base) > 8 && base[:8] == "https://":
		scheme_https = true
		rest = base[8:]
	case len(base) > 7 && base[:7] == "http://":
		rest = base[7:]
	case:
		return
	}
	slash := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' {
			slash = i
			break
		}
	}
	authority := rest[:slash]
	path := rest[slash:]
	if len(authority) == 0 {
		return
	}
	// Path: no trailing slash, no empty, dot or dot-dot segments.
	if len(path) > 0 {
		if path[len(path) - 1] == '/' {
			return
		}
		seg := 0
		for i in 1 ..= len(path) {
			if i == len(path) || path[i] == '/' {
				s := path[seg + 1:i]
				if len(s) == 0 || s == "." || s == ".." {
					return
				}
				seg = i
			}
		}
	}
	hostpart := authority
	if authority[0] == '[' {
		rb := -1
		for i in 0 ..< len(authority) {
			if authority[i] == ']' {
				rb = i
				break
			}
		}
		if rb < 0 {
			return
		}
		hostpart = authority[:rb + 1]
		if rb + 1 < len(authority) && !port_valid(authority[rb + 1:]) {
			return
		}
		if hostpart == "[::1]" {
			return scheme_https, hostpart, .Ipv6_Loopback, true
		}
		// Other IPv6 literals are not admitted, public or otherwise.
		return
	}
	colon := -1
	for i in 0 ..< len(authority) {
		if authority[i] == ':' {
			colon = i
			break
		}
	}
	if colon >= 0 {
		if !port_valid(authority[colon:]) {
			return
		}
		hostpart = authority[:colon]
	}
	if len(hostpart) == 0 {
		return
	}
	numeric := true
	for i in 0 ..< len(hostpart) {
		b := hostpart[i]
		if !((b >= '0' && b <= '9') || b == '.') {
			numeric = false
			break
		}
	}
	if numeric {
		if _, v4 := parse_octets(hostpart); !v4 {
			return
		}
		return scheme_https, hostpart, .Ipv4, true
	}
	if !domain_valid(hostpart) {
		return
	}
	return scheme_https, hostpart, .Domain, true
}

@(private = "file")
port_valid :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > 6 || s[0] != ':' {
		return false
	}
	v := 0
	for i in 1 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
		v = v * 10 + int(s[i] - '0')
	}
	return v >= 1 && v <= 65535 && !(len(s) > 2 && s[1] == '0')
}

// Classifies a base. Public needs HTTPS and a public name or literal. Loopback
// is localhost, a .localhost name, 127.0.0.0/8 or [::1] over HTTP or HTTPS.
classify_base :: proc(base: string) -> Destination {
	https, host, kind, ok := parse_base(base)
	if !ok {
		return .None
	}
	loopback := false
	switch kind {
	case .Invalid:
		return .None
	case .Ipv6_Loopback:
		loopback = true
	case .Ipv4:
		o, _ := parse_octets(host)
		if o[0] == 127 {
			loopback = true
		} else if !ipv4_public(o) {
			return .None
		}
	case .Domain:
		loopback = host == "localhost" || (len(host) > 10 && host[len(host) - 10:] == ".localhost")
	}
	if loopback {
		return .Loopback
	}
	if https {
		return .Public
	}
	return .None
}

// The grant must name this vendor, its own identifier and an exact base whose
// verified class equals the declared class.
grant_valid :: proc(g: Grant, vendor: agent.Vendor, operation: Operation) -> bool {
	if g.vendor != vendor || g.revoked == nil || g.class == .None {
		return false
	}
	if operation == .Decisions && vendor != .OpenRouter {
		return false
	}
	info := agent.vendor_info(vendor)
	if info.id == "" || info.is_cli || g.provider != info.id {
		return false
	}
	return classify_base(g.base) == g.class
}

// The configured base, when set, must equal the grant exactly.
base_matches :: proc(config_base, granted: string) -> bool {
	if config_base == "" {
		return true
	}
	return config_base == granted
}

valid_utf8 :: proc(s: string) -> bool {
	return utf8.valid_string(s)
}
