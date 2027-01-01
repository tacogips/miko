package connect

Phase :: enum u8 {Absent, Found, Connecting, Cancelled, Connected, Expired, Replaced}
Command :: enum u8 {None, Login, Status, Logout}
State :: struct {
	phase: Phase,
	command: Command,
	verify, mark, confirmed: bool,
	open_runs: int,
}

Operation :: enum {
	find_ok, find_none, replace, login_start, status_start, logout_start,
	login_ok, login_fail, login_cancel, logout_ok, logout_fail,
	yes, no, expired, unknown, refuse,
}

// Pure transitions used by the public calls and by replay.
step :: proc(s: ^State, op: Operation) -> bool {
	idle := s.command == .None
	normal := s.phase == .Found || s.phase == .Cancelled || s.phase == .Connected || s.phase == .Expired
	back := Phase.Expired if s.mark else Phase.Found
	switch op {
	case .find_ok, .find_none:
		if !idle || s.verify do return false
		s^ = {phase = .Found if op == .find_ok else .Absent}
	case .replace:
		if !idle || s.phase == .Absent || s.phase == .Replaced do return false
		s^ = {phase = .Replaced}
	case .login_start:
		if !idle || !normal || s.phase == .Connected do return false
		s.phase, s.command, s.confirmed = .Connecting, .Login, false
		s.open_runs += 1
	case .status_start:
		if !idle || !(normal || s.verify) do return false
		s.command = .Status
		s.open_runs += 1
	case .logout_start:
		if !idle || !normal do return false
		s.phase, s.command, s.confirmed = .Found, .Logout, false
		s.open_runs += 1
	case .refuse:
		if !idle || s.phase != .Connected do return false
		s.phase, s.mark, s.confirmed = .Expired, true, false
	case .login_ok, .login_fail, .login_cancel:
		if s.command != .Login do return false
		#partial switch op {
		case .login_ok: s.verify, s.mark = true, false
		case .login_fail: s.phase = back
		case .login_cancel: s.phase = .Cancelled
		case: unreachable()
		}
		close_run(s)
	case .logout_ok, .logout_fail:
		if s.command != .Logout do return false
		if op == .logout_ok {
			s.mark = false
		} else {
			s.phase = back
		}
		close_run(s)
	case .yes, .no, .expired, .unknown:
		if s.command != .Status do return false
		s.phase, s.verify, s.confirmed = back, false, false
		#partial switch op {
		case .yes:
			if !s.mark do s.phase, s.confirmed = .Connected, true
		case .no: s.phase, s.mark = .Found, false
		case .expired: s.phase, s.mark = .Expired, true
		case .unknown:
		case: unreachable()
		}
		close_run(s)
	}
	return true
}

@(private)
close_run :: proc(s: ^State) {
	s.command = .None
	s.open_runs -= 1
}
