package httpturn

// Request shape per vendor. Every body is built with keys in sorted byte order
// and every string escaped. Unsupported inputs are rejected, never dropped.
// Fixed messages only: nothing from the request is echoed into diagnostics.

import "core:mem"
import "../agent"

MODEL_LIMIT :: agent.MODEL_LIMIT
SESSION_ID_LIMIT :: 256

invalid :: proc(message: string) -> agent.Agent_Error {
	return {kind = .InvalidParams, message = message}
}

unsupported :: proc(message: string) -> agent.Agent_Error {
	return {kind = .UnsupportedCapability, message = message}
}

Built :: struct {
	target:           string,
	body:             []u8,
	protocol_version: string,
}

// Open time checks of the session configuration against the grant. Credentials,
// environments and launch fields have no meaning for this driver and are refused.
validate_config :: proc(o: ^Options, config: agent.Session_Config) -> agent.Agent_Error {
	if o == nil || o.operation != .Turn {
		return invalid("httpturn options are not a turn grant")
	}
	switch o.vendor {
	case .CursorApi, .OpenAi, .Anthropic, .Gemini, .OpenRouter:
	case .ClaudeCode, .Codex, .Cursor, .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp, .PiRpc, .Antigravity:
		return invalid("httpturn does not serve this vendor")
	}
	if config.vendor != o.vendor {
		return invalid("configured vendor differs from the driver vendor")
	}
	if config.access != .Locked {
		return unsupported("an HTTP driver has no tools to grant")
	}
	if !grant_valid(o.grant, o.vendor, .Turn) {
		return invalid("endpoint grant is not valid for this vendor")
	}
	if o.transport.send == nil || o.clock.now_ms == nil || o.deadline_ms == 0 {
		return invalid("driver needs a transport, a clock and a deadline")
	}
	if !base_matches(config.base_url, o.grant.base) {
		return invalid("configured base differs from the endpoint grant")
	}
	if config.provider_name != "" && config.provider_name != o.grant.provider {
		return invalid("configured provider differs from the endpoint grant")
	}
	if config.api_key_env != "" || len(config.env) > 0 || len(config.extra_env) > 0 {
		return invalid("credential fields are not accepted, the host applies authorization")
	}
	if config.executable != "" || len(config.arguments) > 0 || config.working_dir != "" {
		return invalid("launch fields do not apply to an HTTP driver")
	}
	if config.effort != .Unset {
		return unsupported("effort is not available to this driver")
	}
	if config.vendor_session_id != "" && o.vendor != .OpenAi {
		return unsupported("session resume is not available to this vendor")
	}
	if config.session_reuse {
		return unsupported("an HTTP driver runs one turn per session")
	}
	if o.vendor == .CursorApi && o.web_search {
		return unsupported("Cursor API does not support web search")
	}
	if len(config.vendor_session_id) > SESSION_ID_LIMIT || !valid_utf8(config.vendor_session_id) {
		return invalid("session identifier is not acceptable")
	}
	if o.vendor == .CursorApi {
		return agent.limits_error({}, {.Tools}, config.accept_unproven_limits)
	}
	return {}
}

// RFC 3986 unreserved bytes stay, every other byte becomes %XX.
@(private = "file")
unreserved :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '.' || b == '_' || b == '~'
}

// The Gemini target with the model as one path segment, sized exactly first.
@(private = "file")
gemini_target :: proc(a: mem.Allocator, base, model: string) -> (string, bool) {
	HEX := "0123456789ABCDEF"
	HEAD :: "/models/"
	TAIL :: ":streamGenerateContent?alt=sse"
	n := len(base) + len(HEAD) + len(TAIL)
	for i in 0 ..< len(model) {
		n += 1 if unreserved(model[i]) else 3
	}
	buf, err := make([]u8, n, a)
	if err != nil {
		return "", false
	}
	at := copy(buf, base)
	at += copy(buf[at:], HEAD)
	for i in 0 ..< len(model) {
		b := model[i]
		if unreserved(b) {
			buf[at] = b
			at += 1
		} else {
			buf[at], buf[at + 1], buf[at + 2] = '%', HEX[b >> 4], HEX[b & 15]
			at += 3
		}
	}
	at += copy(buf[at:], TAIL)
	return string(buf), at == n
}

CURSOR_IMAGE_REFUSAL :: "Cursor API does not support images"

vendor_image_support :: proc(vendor: agent.Vendor, cap: u64) -> agent.Image_Support {
 limits := agent.default_image_limits()
 limits.total, limits.each = cap, cap
 #partial switch vendor {
 case .CursorApi:
  return {answer = .No, reason = CURSOR_IMAGE_REFUSAL}
 case .Anthropic:
  limits.each = min(cap, u64(agent.IMAGE_EACH_LIMIT))
 case .OpenAi:
  limits.each = min(cap, u64(IMAGE_LIMIT))
  limits.other_types = true
 case .Gemini, .OpenRouter:
  limits.other_types = true
 case:
  return {reason = "HTTP vendor does not state image support"}
 }
 return {answer = .Yes, limits = limits}
}

@(private = "file")
out_data_url :: proc(o: ^Out, img: agent.Image_Input) {
	out_raw(o, "\"data:")
	out_raw(o, img.mime_type)
	out_raw(o, ";base64,")
	out_raw(o, img.data_base64)
	out_byte(o, '"')
}

@(private = "file")
join_target :: proc(a: mem.Allocator, parts: ..string) -> (string, bool) {
	n := 0
	for p in parts {
		n += len(p)
	}
	buf, err := make([]u8, n, a)
	if err != nil {
		return "", false
	}
	at := 0
	for p in parts {
		copy(buf[at:], p)
		at += len(p)
	}
	return string(buf), true
}

// Validates one turn's input and encodes the request. Nothing is sent here.
build_turn :: proc(
	o: ^Options,
	config: agent.Session_Config,
	input: agent.Turn_Input,
	a: mem.Allocator,
	cap: u64,
) -> (
	built: Built,
	err: agent.Agent_Error,
) {
	if input.output_schema_json != "" {
		return {}, unsupported("structured output schemas are not available to this driver")
	}
	if input.effort_override != .Unset {
		return {}, unsupported("effort is not available to this driver")
	}
	model := input.model_override if len(input.model_override) > 0 else config.model
	if o.vendor != .CursorApi && agent.is_blank(model) {
		return {}, invalid("a model is required")
	}
	if !agent.is_blank(model) && !agent.valid_model(model) {
		return {}, invalid("model is not acceptable")
	}
	if o.vendor == .Gemini && (model == "." || model == "..") {
		return {}, invalid("model is not a safe path segment")
	}
	web := o.web_search
	if o.vendor == .CursorApi && web {
		return {}, unsupported("Cursor API does not support images or web search")
	}
	if len(input.images) != 0 {
		support := vendor_image_support(o.vendor, cap)
		if support.answer == .No {
			return {}, unsupported(support.reason)
		}
		if e := agent.check_images(input.images, support.limits, ""); e.kind != .None {
			return {}, e
		}
	}
	out: Out
	out_init(&out, a, cap)
	if len(input.images) != 0 {
		// Bound escaped text and image framing before storing encoded data.
		estimate := 8192 + 6 * (u64(len(input.prompt)) + u64(len(config.system_prompt)))
		for img in input.images {
			estimate += 256 + u64(len(img.data_base64))
		}
		if err := reserve(&out.b, int(min(estimate, cap))); err != nil {
			return {}, {kind = .OutOfMemory}
		}
	}
	base := o.grant.base
	path := ""
	system := config.system_prompt
	switch o.vendor {
	case .OpenAi:
		path = "/responses"
		out_raw(&out, "{\"input\":[{\"content\":[{\"text\":")
		out_str(&out, input.prompt)
		out_raw(&out, ",\"type\":\"input_text\"}")
		for img in input.images {
			out_raw(&out, ",{\"image_url\":")
			out_data_url(&out, img)
			out_raw(&out, ",\"type\":\"input_image\"}")
		}
		out_raw(&out, "],\"role\":\"user\"}]")
		if system != "" {
			out_raw(&out, ",\"instructions\":")
			out_str(&out, system)
		}
		out_raw(&out, ",\"model\":")
		out_str(&out, model)
		if config.vendor_session_id != "" {
			out_raw(&out, ",\"previous_response_id\":")
			out_str(&out, config.vendor_session_id)
		}
		out_raw(&out, ",\"stream\":true")
		if web {
			out_raw(&out, ",\"tools\":[{\"type\":\"web_search\"}]")
		}
		out_byte(&out, '}')
	case .Anthropic:
		path = "/messages"
		built.protocol_version = ANTHROPIC_VERSION
		out_raw(&out, "{\"max_tokens\":4096,\"messages\":[{\"content\":[{\"text\":")
		out_str(&out, input.prompt)
		out_raw(&out, ",\"type\":\"text\"}")
		for img in input.images {
			out_raw(&out, ",{\"source\":{\"data\":")
			out_byte(&out, '"')
			out_raw(&out, img.data_base64)
			out_byte(&out, '"')
			out_raw(&out, ",\"media_type\":")
			out_str(&out, img.mime_type)
			out_raw(&out, ",\"type\":\"base64\"},\"type\":\"image\"}")
		}
		out_raw(&out, "],\"role\":\"user\"}],\"model\":")
		out_str(&out, model)
		out_raw(&out, ",\"stream\":true")
		if system != "" {
			out_raw(&out, ",\"system\":")
			out_str(&out, system)
		}
		if web {
			out_raw(&out, ",\"tools\":[{\"name\":\"web_search\",\"type\":\"web_search_20250305\"}]")
		}
		out_byte(&out, '}')
	case .Gemini:
		out_raw(&out, "{\"contents\":[{\"parts\":[{\"text\":")
		out_str(&out, input.prompt)
		out_byte(&out, '}')
		for img in input.images {
			out_raw(&out, ",{\"inlineData\":{\"data\":")
			out_byte(&out, '"')
			out_raw(&out, img.data_base64)
			out_byte(&out, '"')
			out_raw(&out, ",\"mimeType\":")
			out_str(&out, img.mime_type)
			out_raw(&out, "}}")
		}
		out_raw(&out, "],\"role\":\"user\"}]")
		if system != "" {
			out_raw(&out, ",\"systemInstruction\":{\"parts\":[{\"text\":")
			out_str(&out, system)
			out_raw(&out, "}]}")
		}
		if web {
			out_raw(&out, ",\"tools\":[{\"google_search\":{}}]")
		}
		out_byte(&out, '}')
	case .OpenRouter:
		path = "/chat/completions"
		out_raw(&out, "{\"messages\":[")
		if system != "" {
			out_raw(&out, "{\"content\":")
			out_str(&out, system)
			out_raw(&out, ",\"role\":\"system\"},")
		}
		out_raw(&out, "{\"content\":[{\"text\":")
		out_str(&out, input.prompt)
		out_raw(&out, ",\"type\":\"text\"}")
		for img in input.images {
			out_raw(&out, ",{\"image_url\":{\"url\":")
			out_data_url(&out, img)
			out_raw(&out, "},\"type\":\"image_url\"}")
		}
		out_raw(&out, "],\"role\":\"user\"}],\"model\":")
		out_str(&out, model)
		if web {
			out_raw(&out, ",\"plugins\":[{\"id\":\"web\"}]")
		}
		out_raw(&out, ",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"usage\":{\"include\":true}}")
	case .CursorApi:
		path = "/agents"
		cs := o.cursor
		out_byte(&out, '{')
		first := true
		if cs.auto_create_pr != .Unset {
			out_raw(&out, "\"autoCreatePr\":")
			out_bool(&out, cs.auto_create_pr == .True)
			first = false
		}
		if !agent.is_blank(model) {
			if !first {
				out_byte(&out, ',')
			}
			out_raw(&out, "\"model\":")
			out_str(&out, model)
			first = false
		}
		if !first {
			out_byte(&out, ',')
		}
		out_raw(&out, "\"prompt\":{\"text\":")
		out_str(&out, input.prompt)
		out_byte(&out, '}')
		if cs.repository_url != "" {
			out_raw(&out, ",\"repos\":[{")
			if cs.starting_ref != "" {
				out_raw(&out, "\"startingRef\":")
				out_str(&out, cs.starting_ref)
				out_byte(&out, ',')
			}
			out_raw(&out, "\"url\":")
			out_str(&out, cs.repository_url)
			out_raw(&out, "}]")
		}
		if cs.work_on_current_branch != .Unset {
			out_raw(&out, ",\"workOnCurrentBranch\":")
			out_bool(&out, cs.work_on_current_branch == .True)
		}
		out_byte(&out, '}')
	case .ClaudeCode, .Codex, .Cursor, .CursorAcp, .KiroAcp, .OpenCodeAcp, .MuseAcp, .PiRpc, .Antigravity:
		return {}, invalid("httpturn does not serve this vendor")
	}
	if !out_ok(&out) {
		if out.oom {
			return {}, {kind = .OutOfMemory}
		}
		if out.big {
			return {}, invalid("request exceeds the byte limit")
		}
		return {}, invalid("request text is not valid UTF-8")
	}
	ok: bool
	if o.vendor == .Gemini {
		built.target, ok = gemini_target(a, base, model)
	} else {
		built.target, ok = join_target(a, base, path)
	}
	if !ok {
		return {}, {kind = .OutOfMemory}
	}
	built.body = out_bytes(&out)
	return built, {}
}
