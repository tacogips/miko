#+build darwin
package claude

// Minimal macOS libc surface for direct process launch. These are the exact C
// signatures; variadic C functions use #c_vararg so the arm64 Darwin calling
// convention is respected. No shell, no PATH lookup, no fork.

import "core:c"

foreign import libc "system:c"

POLLIN :: 0x0001
POLLOUT :: 0x0004
POLLERR :: 0x0008
POLLHUP :: 0x0010
POLLNVAL :: 0x0020

EPERM :: 1
ENOENT :: 2
ESRCH :: 3
EINTR :: 4
EIO :: 5
ECHILD :: 10
ENOMEM :: 12
EACCES :: 13
EMFILE :: 24
ENFILE :: 23
EAGAIN :: 35
EPIPE :: 32
ETIMEDOUT :: 60

SIGKILL :: 9
SIGTERM :: 15

F_GETFD :: 1
F_SETFD :: 2
F_GETFL :: 3
F_SETFL :: 4
F_DUPFD_CLOEXEC :: 67
FD_CLOEXEC :: 1
O_NONBLOCK :: 0x0004
O_WRONLY :: 0x0001
X_OK :: 1


P_PID :: 1
WNOHANG :: 0x0001
WEXITED :: 0x0004
WNOWAIT :: 0x0020
CLD_EXITED :: 1

POSIX_SPAWN_SETPGROUP :: 0x0002
POSIX_SPAWN_SETSIGDEF :: 0x0004
POSIX_SPAWN_SETSIGMASK :: 0x0008
POSIX_SPAWN_CLOEXEC_DEFAULT :: 0x4000

CLOCK_MONOTONIC_RAW :: 4

S_IFMT :: 0o170000
S_IFDIR :: 0o040000
S_IFREG :: 0o100000

// Darwin struct stat is 144 bytes with st_mode (u16) at offset 4; only the
// mode is read. The tail is opaque padding of the exact remaining size.
Stat_Buf :: struct #align(8) {
	dev:  i32,
	mode: u16,
	rest: [138]u8,
}

// file_type returns the S_IFMT bits of path, following symlinks.
file_type :: proc(path: cstring) -> (kind: u16, ok: bool) {
	st: Stat_Buf
	if c_stat(path, &st) != 0 {
		return 0, false
	}
	return st.mode & S_IFMT, true
}

Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

// Darwin siginfo_t is 104 bytes; the tail is padded generously.
Siginfo :: struct {
	signo:  c.int,
	errno_: c.int,
	code:   c.int,
	pid:    c.int,
	uid:    c.uint,
	status: c.int,
	rest:   [16]u64,
}

@(default_calling_convention = "c")
foreign libc {
	@(link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(link_name = "pipe")
	c_pipe :: proc(fds: ^[2]c.int) -> c.int ---
	@(link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "fcntl")
	c_fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "poll")
	c_poll :: proc(fds: [^]Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(link_name = "kill")
	c_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	@(link_name = "waitpid")
	c_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(link_name = "waitid")
	c_waitid :: proc(idtype: c.int, id: c.uint, info: ^Siginfo, options: c.int) -> c.int ---
	@(link_name = "clock_gettime_nsec_np")
	c_clock_nsec :: proc(clock_id: c.int) -> u64 ---
	@(link_name = "access")
	c_access :: proc(path: cstring, mode: c.int) -> c.int ---
	@(link_name = "stat")
	c_stat :: proc(path: cstring, buf: ^Stat_Buf) -> c.int ---
	@(link_name = "mkdir")
	c_mkdir :: proc(path: cstring, mode: u16) -> c.int ---

	@(link_name = "posix_spawn")
	c_posix_spawn :: proc(pid: ^c.int, path: cstring, fa: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(link_name = "posix_spawn_file_actions_init")
	c_fa_init :: proc(fa: ^rawptr) -> c.int ---
	@(link_name = "posix_spawn_file_actions_destroy")
	c_fa_destroy :: proc(fa: ^rawptr) -> c.int ---
	@(link_name = "posix_spawn_file_actions_adddup2")
	c_fa_dup2 :: proc(fa: ^rawptr, fd: c.int, newfd: c.int) -> c.int ---
	@(link_name = "posix_spawn_file_actions_addopen")
	c_fa_open :: proc(fa: ^rawptr, fd: c.int, path: cstring, oflag: c.int, mode: u16) -> c.int ---
	@(link_name = "posix_spawn_file_actions_addchdir_np")
	c_fa_chdir :: proc(fa: ^rawptr, path: cstring) -> c.int ---
	@(link_name = "posix_spawnattr_init")
	c_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(link_name = "posix_spawnattr_destroy")
	c_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(link_name = "posix_spawnattr_setflags")
	c_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
	@(link_name = "posix_spawnattr_setpgroup")
	c_attr_pgroup :: proc(attr: ^rawptr, pgroup: c.int) -> c.int ---
	@(link_name = "posix_spawnattr_setsigdefault")
	c_attr_sigdef :: proc(attr: ^rawptr, set: ^u32) -> c.int ---
	@(link_name = "posix_spawnattr_setsigmask")
	c_attr_sigmask :: proc(attr: ^rawptr, set: ^u32) -> c.int ---
}

sys_errno :: proc() -> c.int {
	return c_errno_loc()^
}

// now_real_ms is the monotonic clock in milliseconds.
now_real_ms :: proc() -> u64 {
	return c_clock_nsec(CLOCK_MONOTONIC_RAW) / 1_000_000
}

sleep_ms :: proc(ms: c.int) {
	c_poll(nil, 0, ms)
}

close_fd :: proc(fd: ^c.int) {
	if fd^ >= 0 {
		c_close(fd^)
		fd^ = -1
	}
}

set_cloexec :: proc(fd: c.int) -> bool {
	return c_fcntl(fd, F_SETFD, c.int(FD_CLOEXEC)) == 0
}

set_nonblock :: proc(fd: c.int) -> bool {
	flags := c_fcntl(fd, F_GETFL)
	if flags < 0 {
		return false
	}
	return c_fcntl(fd, F_SETFL, c.int(flags | O_NONBLOCK)) == 0
}

// raise_fd keeps pipe ends away from the stdio descriptors so file actions
// cannot alias them. The original is closed when it is duplicated.
raise_fd :: proc(fd: c.int) -> c.int {
	if fd >= 3 {
		return fd
	}
	moved := c_fcntl(fd, F_DUPFD_CLOEXEC, c.int(3))
	c_close(fd)
	return moved
}

// make_pipe returns a close-on-exec pipe whose descriptors are >= 3.
make_pipe :: proc() -> (rd, wr: c.int, err: c.int) {
	fds: [2]c.int
	if c_pipe(&fds) != 0 {
		return -1, -1, sys_errno()
	}
	rd = raise_fd(fds[0])
	if rd < 0 {
		e := sys_errno()
		c_close(fds[1])
		return -1, -1, e
	}
	wr = raise_fd(fds[1])
	if wr < 0 {
		e := sys_errno()
		c_close(rd)
		return -1, -1, e
	}
	if !set_cloexec(rd) || !set_cloexec(wr) {
		e := sys_errno()
		c_close(rd)
		c_close(wr)
		return -1, -1, e
	}
	return rd, wr, 0
}

// spawn_child launches exe directly: new process group, no inherited
// descriptors other than stdin/stdout/stderr, default signal state, chdir via
// file actions. Returns an errno-style code (0 on success).
spawn_child :: proc(
	exe: cstring,
	argv, envp: [^]cstring,
	cwd: cstring,
	in_rd, out_wr: c.int,
) -> (
	pid: c.int,
	err: c.int,
) {
	fa: rawptr
	attr: rawptr
	if e := c_fa_init(&fa); e != 0 {
		return 0, e
	}
	defer c_fa_destroy(&fa)
	if e := c_attr_init(&attr); e != 0 {
		return 0, e
	}
	defer c_attr_destroy(&attr)

	if e := c_fa_chdir(&fa, cwd); e != 0 {
		return 0, e
	}
	if e := c_fa_dup2(&fa, in_rd, 0); e != 0 {
		return 0, e
	}
	if e := c_fa_dup2(&fa, out_wr, 1); e != 0 {
		return 0, e
	}
	if e := c_fa_open(&fa, 2, "/dev/null", O_WRONLY, 0); e != 0 {
		return 0, e
	}
	flags := POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
	if e := c_attr_flags(&attr, c.short(flags)); e != 0 {
		return 0, e
	}
	if e := c_attr_pgroup(&attr, 0); e != 0 {
		return 0, e
	}
	all_signals: u32 = 0xFFFF_FFFF
	no_signals: u32 = 0
	if e := c_attr_sigdef(&attr, &all_signals); e != 0 {
		return 0, e
	}
	if e := c_attr_sigmask(&attr, &no_signals); e != 0 {
		return 0, e
	}
	child: c.int
	if e := c_posix_spawn(&child, exe, &fa, &attr, argv, envp); e != 0 {
		return 0, e
	}
	return child, 0
}

Exit_Poll :: enum u8 {
	Running,
	Exited,
	Lost,
}

// poll_exit inspects the child without consuming its exit status, so the
// process group identity stays valid until reap_child.
poll_exit :: proc(pid: c.int) -> (state: Exit_Poll, clean: bool) {
	info: Siginfo
	if c_waitid(P_PID, c.uint(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
		if sys_errno() == EINTR {
			return .Running, false
		}
		return .Lost, false
	}
	if info.pid == 0 {
		return .Running, false
	}
	return .Exited, info.code == CLD_EXITED && info.status == 0
}

// reap_child waits for the direct child exactly once, retrying EINTR.
reap_child :: proc(pid: c.int) -> (status: c.int, ok: bool) {
	for {
		st: c.int
		r := c_waitpid(pid, &st, 0)
		if r == pid {
			return st, true
		}
		if r < 0 && sys_errno() == EINTR {
			continue
		}
		return 0, false
	}
}

// decode_status maps a waitpid status to (exit status | -signal, clean).
decode_status :: proc(st: c.int) -> (code: i64, clean: bool) {
	sig := st & 0x7f
	if sig == 0 {
		exit_code := (st >> 8) & 0xff
		return i64(exit_code), exit_code == 0
	}
	return -i64(sig), false
}

signal_group :: proc(pid: c.int, sig: c.int) {
	if pid > 1 {
		c_kill(-pid, sig)
	}
}

// Darwin sys/fcntl.h. Apply only to the parent writer before launching
// the child. This leaves signal masks and unrelated pipes untouched.
F_SETNOSIGPIPE :: 73
write_nosigpipe :: proc(fd: c.int, p: rawptr, n: int) -> (written: int, err: c.int) {
	r := c_write(fd, p, uint(n))
	if r < 0 {return 0, sys_errno()}
	return r, 0
}
