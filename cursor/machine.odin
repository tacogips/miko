package cursor

// Pure settlement core for one Cursor turn: admission, one spawn, ordered
// evidence, one terminal result, EOF and exit, one release and one commit.
// No I/O, clock or allocation. driver.qnt models the same operations and
// replay/ drives this code with the model's traces. A rejected operation
// returns false and leaves the state unchanged, and the driver then fails the
// turn. A fresh Machine (the zero value) is the only way to launch again.

Phase :: enum u8 {
	Fresh, // nothing admitted
	Admitted, // configuration and prompt validated, no child
	Streaming, // child spawned, no terminal result yet
	Staged, // one terminal result staged, EOF and exit pending
	Drained, // EOF seen and clean exit observed
	Done, // the single decision was taken
}

Fault :: enum u8 {
	None,
	Invalid, // admission refused before any effect
	Spawn, // setup or spawn failed without a child
	Cancelled,
	Timeout,
	Protocol, // malformed stream, structured CLI error or missing terminal
	Empty, // blank terminal result
	Exit, // abnormal exit
	Release, // shutdown overrun, loss or failed reap
	Memory,
}

Machine :: struct {
	phase:                                                      Phase,
	launches, terminals:                                        u8,
	session:                                                    u8, // 0 none, otherwise the accepted ID class
	spawned, eof, exited, exit_clean, released, release_clean:  bool,
	usage:                                                      bool, // the staged result carried usage
	fault:                                                      Fault,
	success:                                                    bool,
}

// Delivery cannot be ruled out once the child exists and no success settled.
machine_unknown :: proc(m: Machine) -> bool {
	return m.spawned && !m.success
}

machine_admit :: proc(m: ^Machine) -> bool {
	if m.phase != .Fresh {
		return false
	}
	m.phase = .Admitted
	return true
}

// Any failure before the first launch, including a refused admission.
machine_reject :: proc(m: ^Machine, fault: Fault) -> bool {
	if (m.phase != .Fresh && m.phase != .Admitted) || fault == .None {
		return false
	}
	m.phase = .Done
	m.fault = fault
	return true
}

machine_launch_failed :: proc(m: ^Machine) -> bool {
	if m.phase != .Admitted || m.launches != 0 {
		return false
	}
	m.phase = .Done
	m.fault = .Spawn
	return true
}

// The only launch. It is never enabled twice, nor after any failure.
machine_spawn :: proc(m: ^Machine) -> bool {
	if m.phase != .Admitted || m.launches != 0 || m.spawned {
		return false
	}
	m.launches = 1
	m.spawned = true
	m.phase = .Streaming
	return true
}

// Delta, snapshot or tool activity. Nothing may follow the terminal result.
machine_progress :: proc(m: ^Machine) -> bool {
	return m.phase == .Streaming
}

// A consistent session ID class. A different class is a conflict.
machine_session :: proc(m: ^Machine, id: u8) -> bool {
	if (m.phase != .Streaming && m.phase != .Staged) || id == 0 {
		return false
	}
	if m.session != 0 && m.session != id {
		return false
	}
	m.session = id
	return true
}

// The terminal result. A blank answer is an empty response. A second result
// is refused and the driver fails the turn.
machine_result :: proc(m: ^Machine, is_blank, has_usage: bool) -> bool {
	if m.phase != .Streaming || m.terminals != 0 {
		return false
	}
	if is_blank {
		return machine_fail(m, .Empty)
	}
	m.terminals = 1
	m.usage = has_usage
	m.phase = .Staged
	return true
}

// A structured CLI error wins over any staged success.
machine_failure :: proc(m: ^Machine) -> bool {
	if m.phase != .Streaming && m.phase != .Staged {
		return false
	}
	return machine_fail(m, .Protocol)
}

machine_eof :: proc(m: ^Machine) -> bool {
	if m.eof || (m.phase != .Streaming && m.phase != .Staged) {
		return false
	}
	m.eof = true
	if m.phase == .Streaming {
		return machine_fail(m, .Protocol)
	}
	return true
}

machine_exit :: proc(m: ^Machine, clean: bool) -> bool {
	if m.phase != .Staged || !m.eof || m.exited {
		return false
	}
	m.exited = true
	m.exit_clean = clean
	if !clean {
		return machine_fail(m, .Exit)
	}
	m.phase = .Drained
	return true
}

// The first failure is kept: a decided turn never changes its fault.
machine_fail :: proc(m: ^Machine, fault: Fault) -> bool {
	if m.phase == .Fresh || m.phase == .Done || fault == .None {
		return false
	}
	m.phase = .Done
	m.fault = fault
	return true
}

// One shutdown per spawned child, on every path. An unclean release fails an
// undecided turn.
machine_release :: proc(m: ^Machine, clean: bool) -> bool {
	if !m.spawned || m.released {
		return false
	}
	m.released = true
	m.release_clean = clean
	if !clean && m.phase != .Done {
		return machine_fail(m, .Release)
	}
	return true
}

// Success needs every piece of evidence and is never granted twice.
machine_commit :: proc(m: ^Machine) -> bool {
	if m.phase != .Drained || !m.spawned || !m.eof || !m.exited || !m.exit_clean {
		return false
	}
	if !m.released || !m.release_clean || m.terminals != 1 || m.fault != .None {
		return false
	}
	m.phase = .Done
	m.success = true
	return true
}
