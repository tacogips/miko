package agent

// Frozen public declarations, protocol 1.0. See design.md.

import "core:mem"

AGENT_PROTOCOL_VERSION :: "1.0"

Vendor :: enum u8 {
	ClaudeCode,
	Codex,
	Cursor,
	CursorAcp,
	KiroAcp,
	OpenCodeAcp,
	MuseAcp,
	PiRpc,
	Antigravity,
	CursorApi,
	OpenAi,
	Anthropic,
	Gemini,
	OpenRouter,
}

Vendor_Info :: struct {
	id, default_executable, default_api_key_env:                                  string,
	is_cli, supports_mcp, supports_models, supports_usage, supports_transcription: bool,
}

Effort :: enum u8 {
	Unset,
	None,
	Low,
	Medium,
	High,
	XHigh,
	Max,
}
Tool_Policy :: enum u8 {
	NoTools,
	WebSearch,
	ShellReadonly,
}
Permission_Mode :: enum u8 {
	None,
	Ask,
}
// What the caller allows the agent to do. The zero value is the locked mode with no
// tools. A driver that cannot express a level refuses it before launch.
Access_Level :: enum u8 {
	Locked,
	ReadOnly,
	WorkspaceWrite,
	DangerFullAccess,
}
Env_Entry :: struct {
	name, value: string,
}
Retry_Policy :: struct {
	max_attempts:                  u32,
	initial_delay_ms, max_delay_ms: u64,
}

Session_Config :: struct {
	vendor:                                                              Vendor,
	protocol_version, model, system_prompt, working_dir, executable:     string,
	arguments:                                                           []string,
	env, extra_env:                                                      []Env_Entry,
	base_url, provider_name, api_key_env:                                string,
	effort:                                                              Effort,
	tool_policy:                                                         Tool_Policy,
	permissions:                                                         Permission_Mode,
	web_search:                                                          bool,
	vendor_session_id:                                                   string,
	session_reuse:                                                       bool,
	retry:                                                               Retry_Policy,
	access:                                                              Access_Level,
	// The host knows that the provider cannot confirm every limit of access and accepts that.
	// It says nothing about the program itself. Contradicted limits are still refused.
	accept_unproven_limits: bool,
}

Image_Input :: struct {
	mime_type, data_base64, local_path: string,
}
Turn_Input :: struct {
	prompt:                             string,
	images:                             []Image_Input,
	output_schema_json, model_override: string,
	effort_override:                    Effort,
}

Usage_Field :: enum u8 {
	Input,
	Output,
	Cached_Input,
	Total,
	Reasoning_Output,
	Context_Used,
	Context_Window,
	Cost_USD,
}
Usage :: struct {
	present:                                                bit_set[Usage_Field],
	input_tokens, output_tokens, cached_input_tokens, total_tokens: u64,
	reasoning_output_tokens, context_used, context_window:  u64,
	cost_usd:                                               f64,
}
Turn_Result :: struct {
	result_text, vendor_session_id, stop_reason: string,
	usage:                                      Usage,
	allow_empty_text:                           bool,
	tools:                                      Tool_Counts,
	// Limits nobody confirmed. The host accepted them.
	unproven: Limits,
}

Error_Kind :: enum u8 {
	None,
	UnsupportedProtocolVersion,
	EnvNotProvided,
	EnvConflict,
	InvalidParams,
	UnsupportedCapability,
	InterruptUnsupported,
	Cancelled,
	CloseTimeout,
	Process,
	Transport,
	Codex,
	Protocol,
	Internal,
	OutOfMemory,
	EmptyResponse,
}
Agent_Error :: struct {
	kind:                      Error_Kind,
	code:                      i64,
	message:                   string,
	unknown_outcome, retryable: bool,
	// The vendor refused the conversation operation before any prompt was written.
	conversation_refused: bool,
}

Event_Kind :: enum u8 {
	TextDelta,
	ThinkingDelta,
	ResponseSnapshot,
	Warning,
	Usage,
	PermissionDenied,
}
Event :: struct {
	kind:  Event_Kind,
	text:  string,
	usage: Usage,
}
Emit_Proc :: #type proc(ctx: rawptr, event: Event) -> bool
Event_Sink :: struct {
	ctx:  rawptr,
	emit: Emit_Proc,
 protect: proc(ctx: rawptr, value: string) -> bool,
}
Cancel :: struct {
	ctx:       rawptr,
	requested: proc(ctx: rawptr) -> bool,
}
Wait_Proc :: #type proc(ctx: rawptr, ms: u64, cancel: Cancel) -> bool

Open_Proc :: #type proc(
	ctx: rawptr,
	config: Session_Config,
	cancel: Cancel,
	scratch: mem.Allocator,
) -> (
	handle: rawptr,
	err: Agent_Error,
)
Prompt_Proc :: #type proc(
	handle: rawptr,
	input: Turn_Input,
	attempt: u32,
	sink: Event_Sink,
	cancel: Cancel,
	scratch: mem.Allocator,
) -> (
	result: Turn_Result,
	err: Agent_Error,
)
Close_Proc :: #type proc(handle: rawptr, scratch: mem.Allocator) -> Agent_Error
Driver :: struct {
	ctx:    rawptr,
	open:   Open_Proc,
	prompt: Prompt_Proc,
	close:  Close_Proc,
	wait:   Wait_Proc,
	image_request_check: Image_Request_Check_Proc, // optional shared request budget
	images: Images_Proc, // what image input the driver takes; nil: not stated
}
Outcome :: struct {
	result:             Turn_Result,
	err, close_error:   Agent_Error,
	attempts:           u32,
}

Script_Kind :: enum u8 {
	Emit,
	Delay,
	Fail,
	Finish,
}
Script_Step :: struct {
	kind:     Script_Kind,
	event:    Event,
	delay_ms: u64,
	err:      Agent_Error,
	result:   Turn_Result,
}
Script :: struct {
	steps:                         []Script_Step,
	open_error, close_error:       Agent_Error,
	cursor, opens, prompts, closes: int,
	elapsed_ms:                    u64,
}
