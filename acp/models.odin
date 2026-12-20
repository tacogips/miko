package acp

import "../agent"
import "../wire"

// Selection decisions are pure so the replay can call the production code
// without I/O. Only the session/set_model route is ever used.

MODEL_LIST_LIMIT :: 1024

Selection :: enum u8 { Authorized, Unsupported, Malformed }

// selection_evidence inspects one session/new or session/load result. Only a
// models object whose availableModels lists the exact grant exactly once confers
// authority. Presence of models, currentModelId, or any other mechanism does not.
selection_evidence :: proc(result: wire.Json, grant: string) -> Selection {
	if result.kind != .Object { return .Unsupported }
	models, has := wire.json_get(result, "models")
	if !has { return .Unsupported }
	if models.kind != .Object { return .Malformed }
	list, has_list := wire.json_get(models, "availableModels")
	if !has_list { return .Unsupported }
	if list.kind != .Array || len(list.items) > MODEL_LIST_LIMIT { return .Malformed }
	matches := 0
	for entry in list.items {
		if entry.kind != .Object { return .Malformed }
		id, present, ok := wire.json_string(entry, "modelId")
		if !present || !ok || id == "" { return .Malformed }
		if id == grant { matches += 1 }
	}
	if matches > 1 { return .Malformed }
	if matches == 0 { return .Unsupported }
	return .Authorized
}

selection_error :: proc(s: Selection) -> agent.Agent_Error {
	switch s {
	case .Authorized: return {}
	case .Unsupported: return {kind = .UnsupportedCapability, message = "ACP model selection unavailable for the granted model"}
	case .Malformed: return {kind = .Protocol, message = "malformed ACP model list"}
	}
	return {kind = .Internal}
}

// selection_ack validates the success result of session/set_model. A result may
// echo the session or model, and any echo must equal this request.
selection_ack :: proc(result: wire.Json, session, grant: string) -> bool {
	if result.kind == .Null { return true }
	if result.kind != .Object { return false }
	for want in ([2][2]string{{"sessionId", session}, {"modelId", grant}}) {
		item, found := wire.json_get(result, want[0])
		if !found { continue }
		if item.kind != .String || item.text != want[1] { return false }
	}
	return true
}
