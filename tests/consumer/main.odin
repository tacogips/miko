package main

import "core:fmt"
import "core:strings"
import a "../../agent"

// Exercise the public API as a consumer. This binary never starts a provider.
main :: proc() {
	check_turns()
	for v, i in a.vendor_all() {
		info := a.vendor_info(v)
		round_trip, ok := a.parse_vendor(info.id)
		assert(ok && round_trip == v && len(info.id) > 0)
		for other, j in a.vendor_all() {
			if i != j {assert(a.vendor_info(other).id != info.id)}
		}
		cfg := a.default_config(v)
		assert(cfg.vendor == v && cfg.permissions == .None && cfg.tool_policy == .NoTools)
		assert(!cfg.web_search && len(cfg.env) == 0 && len(cfg.extra_env) == 0)
		keys, valid := a.pricing_lookup_keys(v,"example",context.allocator)
		assert(valid && len(keys) > 0)
		defer a.free_pricing_keys(keys,context.allocator)
		fmt.printfln("%s\t%s\t%s\t%t\t%t\t%t\t%t\t%t\t%s", info.id, info.default_executable,
		             info.default_api_key_env, info.is_cli, info.supports_mcp, info.supports_models,
		             info.supports_usage, info.supports_transcription, strings.join(keys,",",context.temp_allocator))
	}
	assert(a.next_delay(1<<63, max(u64)) == max(u64))
	assert(a.next_delay((1<<63)-1, max(u64)) == max(u64)-1)
	assert(a.retry_delay({10, 1, max(u64)}, max(u32)) == max(u64))
	assert(a.retry_delay({10, 0, 60000}, max(u32)) == 0)
	for attempts in ([]u32{0,1,2,9,10,11,max(u32)}) {
		for start in ([]u64{0,1,500,60000,60001,max(u64)}) {
			for bound in ([]u64{0,1,4096,60000,60001,max(u64)}) {
				p := a.clamp_retry({attempts,start,bound})
				assert(a.clamp_retry(p) == p)
				assert(p.max_attempts >= 1 && p.max_attempts <= 10)
				assert(p.initial_delay_ms <= p.max_delay_ms && p.max_delay_ms <= 60000)
				for n in 1..=p.max_attempts {
					assert(a.retry_delay(p,n) == min(p.initial_delay_ms << (n-1),p.max_delay_ms))
					assert(a.remaining_attempts(p,n) == p.max_attempts-n)
				}
			}
		}
	}
}
