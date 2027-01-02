package main

import "core:c"
import stdlib "core:c/libc"
import "core:strings"

// The peer observes the exact turn/interrupt before sending settlement traffic.
// Distinct read-only cases attest the tool-capable negotiation and echo.
receipt_session :: proc(cwd, name: string) {
	if strings.has_prefix(name, "receipt_ro_") {
		expect_line(INIT_LINE)
		line(strings.concatenate({`{"id":1,"result":{"codexHome":"`, codex_home, `"}}`}))
		expect_line(INITIALIZED_LINE)
		expect_line(strings.concatenate({THREAD_PREFIX, cwd, THREAD_MID,
			`,"features":{"web_search_request":false,"apps":false,"collab":false,"multi_agent":false,"dynamic_tools":false}}}}`}))
		line(strings.concatenate({`{"id":2,"result":{"thread":{"id":"thr-1"},"sandbox":"read-only","approvalPolicy":"never","cwd":"`, cwd, `"}}`}))
	} else {
		handshake(cwd)
	}
	if name == "receipt_early_cancel" {
		if _, ok := next_line(); ok {exit(95)}
		sleep_forever()
	}
	expect_line(TURN_PREFIX + `"hello"}]}}`)
	if name == "receipt_rejected" {
		line(`{"id":3,"error":{"code":-32000,"message":"rejected"}}`)
		sleep_forever()
	}

	ACK :: `{"id":4,"result":{}}`
	ERROR_ACK :: `{"id":4,"error":{"code":-32000,"message":"interrupt refused"}}`
	TOOL_END :: `{"method":"item/completed","params":{` + T + `,"item":{"type":"fileChange","id":"c1","status":"completed"}}}`
	COMMAND_OUTPUT :: `{"method":"item/commandExecution/outputDelta","params":{` + T + `,"itemId":"c1","delta":"fixture"}}`
	if name == "receipt_ro_active_tool" {
		line(TOOL) // retained until the turn/start acknowledgement
	}
	if name == "receipt_ro_retained" {
		line(DELTA_HEL)
		line(TOOL_END)
	}
	if name == "receipt_kill" {
		stdlib.signal(15, transmute(proc "c" (c.int))uintptr(1)) // SIG_IGN
	}
	line(REPLY3)
	if name == "receipt_ro_active_output" {
		line(COMMAND_OUTPUT)
	}

	if strings.has_prefix(name, "receipt_steer_") {
		expect_line(`{"jsonrpc":"2.0","id":5,"method":"turn/steer","params":{"threadId":"thr-1","expectedTurnId":"turn-1","input":[{"type":"text","text":"keep \"going\""}]}}`)
		switch name {
		case "receipt_steer_delivered":
			line(`{"id":5,"result":{"turnId":"turn-1"}}`)
			line(`{"id":5,"result":{"turnId":"stale"}}`)
		case "receipt_steer_rejected":
			line(`{"id":5,"error":{"code":-32000,"message":"steer refused"}}`)
		case "receipt_steer_cross":
			write_all(1, `{"id":6,"result":{"turnId":"turn-1"}}` + "\n" + INTERRUPTED + "\n")
			sleep_forever()
		case "receipt_steer_wrong_turn":
			line(`{"id":5,"result":{"turnId":"other"}}`)
			sleep_forever()
		case "receipt_steer_malformed":
			line(`{"id":"5","result":{"turnId":"turn-1"}}`)
			sleep_forever()
		case "receipt_steer_timeout":
			sleep_forever()
		}
	}

	if name != "receipt_ro_retained" {
		line(DELTA_HEL)
	}
	if name == "receipt_spontaneous" {
		line(INTERRUPTED)
		sleep_forever()
	}
	expect_line(INTERRUPT_LINE)
	if name == "receipt_terminal_first" {
		write_all(1, INTERRUPTED + "\n" + ACK + "\n")
		sleep_forever()
	}
	if name == "receipt_error_ack_only" {
		line(ERROR_ACK)
		sleep_forever()
	}
	line(ACK)
	switch name {
	case "receipt_ack_only", "receipt_kill":
		sleep_forever()
	case "receipt_eof":
		exit(0)
	case "receipt_wrong_thread":
		line(`{"method":"turn/completed","params":{"threadId":"other","turn":{"id":"turn-1","status":"interrupted"}}}`)
		sleep_forever()
	case "receipt_wrong_turn":
		line(`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"other","status":"interrupted"}}}`)
		sleep_forever()
	case "receipt_unscoped":
		line(`{"method":"turn/completed","params":{"turn":{"id":"turn-1","status":"interrupted"}}}`)
		sleep_forever()
	case "receipt_conflict":
		line(`{"method":"turn/completed","params":{"threadId":"thr-1","turnId":"other","turn":{"id":"turn-1","status":"interrupted"}}}`)
	case "receipt_bad_terminal":
		line(`{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"interrupted","error":{}}}}`)
	case "receipt_completed":
		line(DONE)
	case "receipt_failed":
		line(FAILED)
	case "receipt_ro_late_tool", "receipt_locked_tool":
		line(TOOL)
	case "receipt_ro_late_end":
		line(TOOL_END)
	case "receipt_ro_command_output":
		line(COMMAND_OUTPUT)
	case "receipt_ro_file_output":
		line(`{"method":"item/fileChange/outputDelta","params":{` + T + `,"itemId":"c1","delta":"fixture"}}`)
	case "receipt_ro_mcp_progress":
		line(`{"method":"item/mcpToolCall/progress","params":{` + T + `,"itemId":"c1","message":"fixture"}}`)
	case "receipt_ro_terminal_interaction":
		line(`{"method":"item/commandExecution/terminalInteraction","params":{` + T + `,"itemId":"c1"}}`)
	case "receipt_ro_foreign":
		line(`{"method":"item/started","params":{"threadId":"thr-1","turnId":"other","item":{"type":"commandExecution","id":"c1"}}}`)
	case "receipt_ro_denied":
		line(`{"id":7,"method":"item/commandExecution/requestApproval","params":{` + T + `}}`)
		expect_line(`{"id":7,"result":{"decision":"denied"}}`)
	case "receipt_ack_first", "receipt_refused", "receipt_ro_active_tool", "receipt_ro_active_output",
	     "receipt_ro_retained", "receipt_steer_delivered", "receipt_steer_rejected", "receipt_steer_pending":
	case:
		exit(93)
	}
	line(INTERRUPTED)
	sleep_forever()
}
