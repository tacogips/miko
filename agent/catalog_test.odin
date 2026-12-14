package agent

import "core:os"
import "core:strings"
import "core:testing"

// The coordinator owns tests/vendors.tsv (generated from Rust Vendor::ALL).
// These checks consume it independently of the catalog implementation.
TSV_PATH :: #directory + "../tests/vendors.tsv"

@(private = "file")
parse_bool_cell :: proc(s: string) -> bool {
	return s == "true"
}

@(test)
test_catalog_matches_reference_table :: proc(t: ^testing.T) {
	data, err := os.read_entire_file(TSV_PATH, context.allocator)
	if !testing.expectf(t, err == nil, "cannot read %s: %v", TSV_PATH, err) {
		return
	}
	defer delete(data)
	lines := strings.split(strings.trim_right(string(data), "\r\n"), "\n")
	defer delete(lines)
	all := vendor_all()
	if !testing.expectf(t, len(lines) == 14, "want 14 rows, got %d", len(lines)) {
		return
	}
	seen: [14]string
	for line, i in lines {
		cols := strings.split(line, "\t")
		defer delete(cols)
		if !testing.expectf(t, len(cols) == 9, "row %d has %d columns", i, len(cols)) {
			continue
		}
		for j in 0 ..< i {
			testing.expectf(t, seen[j] != cols[0], "duplicate id %s", cols[0])
		}
		seen[i] = cols[0]
		info := vendor_info(all[i])
		testing.expectf(t, info.id == cols[0], "row %d id %s != %s", i, info.id, cols[0])
		testing.expectf(t, info.default_executable == cols[1], "row %d executable", i)
		testing.expectf(t, info.default_api_key_env == cols[2], "row %d key env", i)
		testing.expectf(t, info.is_cli == parse_bool_cell(cols[3]), "row %d is_cli", i)
		testing.expectf(t, info.supports_mcp == parse_bool_cell(cols[4]), "row %d mcp", i)
		testing.expectf(t, info.supports_models == parse_bool_cell(cols[5]), "row %d models", i)
		testing.expectf(t, info.supports_usage == parse_bool_cell(cols[6]), "row %d usage", i)
		testing.expectf(t, info.supports_transcription == parse_bool_cell(cols[7]), "row %d transcription", i)

		want := strings.split(cols[8], ",")
		defer delete(want)
		keys, ok := pricing_lookup_keys(all[i], "example", context.allocator)
		testing.expect(t, ok)
		if ok {
			testing.expectf(t, len(keys) == len(want), "row %d key count", i)
			if len(keys) == len(want) {
				for k in 0 ..< len(keys) {
					testing.expectf(t, keys[k] == want[k], "row %d key %d: %s != %s", i, k, keys[k], want[k])
				}
			}
			free_pricing_keys(keys, context.allocator)
		}

		// Round trip.
		back, bok := parse_vendor(cols[0])
		testing.expect(t, bok && back == all[i])
	}
}

@(test)
test_parse_rejects_everything_but_exact_ids :: proc(t: ^testing.T) {
	bad := []string {
		"",
		"Claude-Code",
		"CLAUDE-CODE",
		"claude_code",
		"claudecode",
		"claude",
		" claude-code",
		"claude-code ",
		"claude-code\n",
		"claude-code\x00",
		"\x00",
		"claude-cod",
		"claude-codee",
		"open-ai",
		"OpenAI",
		"openrouter/",
		"agent",
		"agy",
	}
	for id in bad {
		_, ok := parse_vendor(id)
		testing.expectf(t, !ok, "accepted %q", id)
	}
	for v in vendor_all() {
		got, ok := parse_vendor(vendor_info(v).id)
		testing.expect(t, ok && got == v)
	}
}

@(test)
test_catalog_ids_are_unique_and_protocol_version :: proc(t: ^testing.T) {
	testing.expect_value(t, AGENT_PROTOCOL_VERSION, "1.0")
	all := vendor_all()
	for a, i in all {
		testing.expect_value(t, int(a), i)
		for j in 0 ..< i {
			testing.expect(t, vendor_info(all[j]).id != vendor_info(a).id)
		}
	}
}

@(test)
test_invalid_vendor_values_are_zero :: proc(t: ^testing.T) {
	bad := Vendor(200)
	testing.expect(t, !vendor_valid(bad))
	info := vendor_info(bad)
	testing.expect_value(t, info, Vendor_Info{})
	keys, ok := pricing_lookup_keys(bad, "m", context.allocator)
	testing.expect(t, !ok)
	testing.expect(t, keys == nil)
}

@(test)
test_pricing_preserves_model_bytes_and_antigravity_order :: proc(t: ^testing.T) {
	models := []string{"", "gemini-2.5-pro", "gemini/gemini-2.5-pro", " spaced ", "UPPER", "a\x00b"}
	for m in models {
		for v in vendor_all() {
			keys, ok := pricing_lookup_keys(v, m, context.allocator)
			testing.expect(t, ok)
			if !ok {
				continue
			}
			if v == .Antigravity {
				testing.expect_value(t, len(keys), 2)
				testing.expectf(t, keys[0] == strings.concatenate({"gemini/", m}, context.temp_allocator), "first key for %q", m)
				testing.expectf(t, keys[1] == m, "second key for %q", m)
			} else {
				testing.expect_value(t, len(keys), 1)
				testing.expectf(t, keys[0] == m, "key for %q", m)
			}
			free_pricing_keys(keys, context.allocator)
		}
	}
	free_all(context.temp_allocator)
}

@(test)
test_pricing_allocation_failure_and_ownership :: proc(t: ^testing.T) {
	for v in vendor_all() {
		for fail_from in 0 ..< 6 {
			g: Leak_Guard
			a := leak_begin(&g, fail_from)
			keys, ok := pricing_lookup_keys(v, "model-x", a)
			if ok {
				testing.expect(t, keys != nil)
				free_pricing_keys(keys, a)
			} else {
				testing.expect(t, keys == nil)
			}
			leak_end(t, &g, "pricing")
		}
	}
	// With no failure the call must succeed.
	g: Leak_Guard
	a := leak_begin(&g)
	keys, ok := pricing_lookup_keys(.Antigravity, "m", a)
	testing.expect(t, ok)
	free_pricing_keys(keys, a)
	leak_end(t, &g, "pricing ok")
}

@(test)
test_default_config_is_closed_and_toolless :: proc(t: ^testing.T) {
	for v in vendor_all() {
		c := default_config(v)
		testing.expect_value(t, c.vendor, v)
		testing.expect_value(t, c.protocol_version, "1.0")
		testing.expect_value(t, c.retry, Retry_Policy{2, 500, 4000})
		testing.expect_value(t, c.tool_policy, Tool_Policy.NoTools)
		testing.expect_value(t, c.permissions, Permission_Mode.None)
		testing.expect(t, !c.web_search)
		testing.expect(t, !c.session_reuse)
		testing.expect_value(t, c.vendor_session_id, "")
		testing.expect_value(t, c.executable, "")
		testing.expect_value(t, c.api_key_env, "")
		testing.expect(t, len(c.env) == 0 && len(c.extra_env) == 0 && len(c.arguments) == 0)
	}
}

@(test)
test_effective_api_key_env :: proc(t: ^testing.T) {
	c := default_config(.OpenAi)
	testing.expect_value(t, effective_api_key_env(c), "OPENAI_API_KEY")
	c.api_key_env = "MY_KEY"
	testing.expect_value(t, effective_api_key_env(c), "MY_KEY")
	testing.expect_value(t, effective_api_key_env(default_config(.Codex)), "")
}
