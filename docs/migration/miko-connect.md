# Miko connect: find, prepare and log in a local AI program
Base: `ab1073b` on `integration/miko-connect`. Status: implemented for scripted macOS connections. Live checks remain open in section 14. No vendor program was started and no login, key or credential file was read.

* **[help]** the program's help text, in the notes folder. **[static]** text inside the installed binary, read without starting it.
* **[run]** checked on this Mac. **[remembered]** known about a program, not checked. The chosen rule is safe if it is wrong.

## 1. Decision
1. A new package `connect` with one owner value, `Connection`, and one call set for all nine local programs.
2. It imports `agent`, `process` and `wire`, never a driver. It fills driver options by field name at compile time.
3. Every call is synchronous on the caller's thread, like the drivers. There is no thread, timer or retry inside.
4. A command of a program runs through `process.launch` and `process.shutdown`. `process` gets one new launch field (stderr) and three file calls. There is no second launcher.
5. Status, login and logout exist only where a documented command exists: Codex, Claude Code, Antigravity (no logout).
6. "Connected" is only ever the program's own answer, obtained after the last login or logout.

## 2. Verified gaps at the base commit
| Fact | Where |
|---|---|
| The Codex host must name an absolute program; nothing searches | `codex/options.odin:226` |
| Claude alone searches, and only a `PATH` the host supplies | `claude/options.odin:176`, `process/path.odin:153` |
| Codex needs `HOME`, `CODEX_HOME` and, if given, `TMPDIR` at or below the work folder; the comparison is textual | `codex/options.odin:302-312`, `codex/options.odin:248` |
| Codex refuses an answer whose `codexHome` differs in bytes, so a path through a symlink fails | `codex/frames.odin:181` |
| ACP keeps a home only for Create and Resume; Ephemeral gets an empty one and refuses `conversation_home` | `acp/driver.odin:102-107`, `acp/options.odin:148` |
| ACP home and scratch folder must lie outside the work folder; Cursor wants three unrelated folders | `acp/options.odin:150`, `acp/driver.odin:90`, `cursor/options.odin:59` |
| Pi makes and removes its own home each turn and refuses `executable` in the session | `pi_rpc/driver.odin:814`, `pi_rpc/options.odin:245` |
| A child's stderr always goes to `/dev/null`. Codex prints its login link and status there [remembered] | `process/sys_darwin.odin:279` |
| `process` exists for macOS only, reads only the file mode, and on Intel links the old `stat`, whose layout differs | `process/sys_darwin.odin:1,96,148` |

Facts about the installed programs that shape `find` [run]:
* A mise shim is a link to the `mise` program itself. Its real path is `mise`, not the AI program.
* mise can hold one program twice: `pi` and `aqua-earendil-works-pi` both contain `pi`.
* `/opt/homebrew/bin/agent` is another product here, not Cursor. A name proves nothing, so the host shows the real path.
* `agy` and `cursor-agent` are scripts (`#!/bin/bash`, `#!/usr/bin/env bash`).

## 3. Where a login is kept with an isolated HOME
| Program | Store | What logout removes |
|---|---|---|
| Codex | `CODEX_HOME/auth.json`. The store setting defaults to `"file"` [static]; the file name is [remembered] | the stored login of that `CODEX_HOME` ("Remove stored authentication credentials" [help]) |
| Claude Code | It tries the macOS keychain through `security`. With an isolated `HOME` there is no default keychain: `security default-keychain` fails and only the System keychain is listed [run]. It then has a plaintext fallback, `.credentials.json` [static], below `HOME/.claude` [remembered] | the login it finds in that `HOME`. The person's login keychain is not on the search list |
| Antigravity | Keyring first, then a file ("falling back to file" [static]) below `HOME` [remembered]. The keyring uses the same search list | no logout command in the help or the binary: **unsupported** |

Consequences for the README: the login is a file in the prepared home, readable by the same user. Whoever deletes that home deletes the local login, but the vendor's server may still hold the session. Miko names the folder and never opens it. `HOME` is what separates this login from the person's own. Miko therefore never starts a command without it.

## 4. User journey
1. The person opens the AI settings. The host calls `find` and shows the real path, or the typed reason.
2. The person chooses "Connect". The host calls `prepare` with its own folder, then `status`.
3. `Not_Connected`: after the person agrees, the host calls `login` on a worker thread. The program opens the browser. A link arrives through `notice`, in case the browser did not open.
4. `login` returns `Connected` only after the program confirmed it. Cancel or the time limit ends the child first.
5. For a question the host calls `fill_session` and `fill_options`, then `agent.run_turn` as today.
6. If a turn shows that the login no longer works, the host calls `note_login_refused`. The state is `Expired` until a new login.
7. After an update of the program every call says `Replaced`. The host calls `find` again; the prepared home stays.

## 5. Invariants
1. Nothing starts in `find`, `prepare`, `fill_*`, `support` or `note_login_refused`.
2. No command starts unless phase, identity and prepared home are valid at that moment.
3. At most one child exists per connection, and every call joins it before it returns.
4. `Connected` implies a yes from the same identity and the same home since the last `find`, `prepare`, login or logout start, and no expiry mark.
5. An expiry mark is removed only by a successful login or logout, a "no", or a new `find` or `prepare`. A later "yes" does not remove it, because a program can report a stored login that the server refuses.
6. Exactly the environment names of section 8 reach the child. The host's environment is never read.
7. The prepared home is never the person's home, an ancestor of it, or inside `~/.codex`, `~/.claude` or `~/.gemini`.
8. No output text of a status call leaves the package. Other text leaves only as a `Notice` or a filtered `Message`.
9. Miko never writes to the child's stdin: no code, key or token passes through it.

## 6. State machine and what is verified
`connect/machine.odin` is pure. `connect/connection.qnt` states the same table independently. Fields: `phase` (`Absent Found Connecting Cancelled Connected Expired Replaced`), `command` (`None Login Status Logout`), `verify` (login ended well, answer pending), `mark` (expired), `confirmed`, `open_runs`. *idle* = no command. *back* = `Expired` if `mark`, else `Found`. Only the named fields change.

| Operation | Enabled when | Effect |
|---|---|---|
| `find_ok` (also `prepare`) / `find_none` | idle, not `verify` | `Found` / `Absent`; `mark`, `confirmed` false |
| `replace` | idle, phase not `Absent`, `Replaced` | `Replaced`; `verify`, `mark`, `confirmed` false |
| `login_start` | idle; `Found`, `Cancelled`, `Expired` | `Connecting`, command `Login`, `confirmed` false, run +1 |
| `status_start` | idle; `Found`, `Cancelled`, `Connected`, `Expired`, or `verify` | command `Status`, run +1 |
| `logout_start` | idle; `Found`, `Cancelled`, `Connected`, `Expired` | `Found`, command `Logout`, `confirmed` false, run +1 |
| `login_ok` | command `Login` | stays `Connecting`; `verify` true, `mark` false, run -1 |
| `login_fail` / `login_cancel` | command `Login` | *back* / `Cancelled`; run -1 |
| `logout_ok` / `logout_fail` | command `Logout` | `Found` with `mark` false / *back*; run -1 |
| `yes` | command `Status` | `Expired` if `mark`, else `Connected`; `confirmed` = not `mark`; `verify` false, run -1 |
| `no` | command `Status` | `Found`; `mark`, `verify`, `confirmed` false, run -1 |
| `expired` | command `Status` | `Expired`, `mark` true; `verify`, `confirmed` false, run -1 |
| `unknown` | command `Status` | *back*; `verify`, `confirmed` false, run -1 |
| `refuse` | idle, `Connected` | `Expired`, `mark` true, `confirmed` false |

Every ending sets the command to `None`. A failed spawn ends with the matching `_fail` or `unknown`. An exhaustive scratch run of this table [run] gave 18 states and 70 steps, no violation and no dead end.

`safe`: `open_runs == (1 if a command runs else 0)`; `Absent` and `Replaced` have no command, `verify` or `mark`; `Connected` needs `confirmed`, no `mark`, and command `None` or `Status`; `Cancelled` has command `None` or `Status`; `Expired` needs `mark`; `Connecting` exactly when command is `Login` or `verify`. `progress`: some operation is enabled. **Lean: none.** There is no arithmetic beyond a counter of 0 or 1, and no unbounded rule.

## 7. Package boundary and public API
`connect` requires `agent`, `process`, `wire`. No package imports `connect`; hosts do.

```odin
Can     :: enum u8 {No_Local_Program, Yes, Not_Documented}
Support :: struct {find, prepare, status, login, device_login, logout: Can}
support :: proc(v: agent.Vendor) -> Support
Os :: enum u8 {MacOS, Linux}
default_folders :: proc(os: Os, home: string, a: mem.Allocator) -> (folders: []string, ok: bool)
free_folders    :: proc(folders: []string, a: mem.Allocator)
Find_Input   :: struct {folders: []string, chosen: string} // chosen set: only that path is judged
Find_Reason  :: enum u8 {None, Busy, No_Local_Program, Bad_Path, Not_Found, Not_Executable, Shim_Unresolved, Shim_Ambiguous, Needs_Interpreter, Out_Of_Memory}
Prepare_Input  :: struct {folder, work_dir, person_home: string} // work_dir "" selects the built-in one
Prepare_Reason :: enum u8 {None, Busy, Not_Found_Yet, Bad_Path, Persons_Own_Home, Work_Folder_Conflict, Not_Private, Create_Failed, Out_Of_Memory, Replaced}

Connection :: struct { // one owner, one call at a time; do not copy or move after prepare
	state: State, program: Program, prepared: Prepared, allocator: mem.Allocator,
}
Program  :: struct {vendor: agent.Vendor, path: string, id: process.File_Id}
Prepared :: struct {ready: bool, work, home, tmp, codex_home: string, env: [4]agent.Env_Entry, env_count: int}
init    :: proc(c: ^Connection, a: mem.Allocator)
destroy :: proc(c: ^Connection)            // frees memory; deletes no folder; clears c
find    :: proc(c: ^Connection, v: agent.Vendor, input: Find_Input) -> Find_Reason
prepare :: proc(c: ^Connection, input: Prepare_Input) -> Prepare_Reason
Status      :: enum u8 {Unknown, Connected, Not_Connected, Expired}
Call_Reason :: enum u8 {None, Unsupported, Not_Ready, Replaced, Start_Failed, Timed_Out, Cancelled, Program_Failed, Too_Much_Output, Not_Confirmed, Child_Lost, Out_Of_Memory}
Message     :: struct {data: [400]u8, len: int}
Answer      :: struct {status: Status, reason: Call_Reason, exit_code: i64, overrun: bool, message: Message}
Notice_Kind :: enum u8 {Link, Code}
Notice      :: struct {kind: Notice_Kind, text: string} // borrowed for the call only
Call_Options :: struct {
	timeout_ms: u64, cancel: agent.Cancel, device: bool,
	notice: proc(ctx: rawptr, n: Notice), notice_ctx: rawptr, // lifetime: the host, until the call returns
}
status :: proc(c: ^Connection, o: Call_Options = {}) -> Answer
login  :: proc(c: ^Connection, o: Call_Options = {}) -> Answer
logout :: proc(c: ^Connection, o: Call_Options = {}) -> Answer
note_login_refused :: proc(c: ^Connection) -> bool
Fill_Reason  :: enum u8 {None, Not_Ready, Replaced, Wrong_Options, Needs_Kept_Conversation}
fill_session :: proc(c: ^Connection, s: ^agent.Session_Config) -> Fill_Reason
fill_options :: proc(c: ^Connection, o: ^$T) -> Fill_Reason
```

Added to `process`: `Stderr_Mode :: enum u8 {Discard, Merge}` as the last field of `Launch_Spec` (zero keeps today's behaviour); `File_Id :: struct {dev, ino: u64, size, mtime_ns, ctime_ns: i64}`; `file_id(path: cstring) -> (File_Id, bool)`; `real_path(path: string, a: mem.Allocator) -> (string, bool)`; `private_dir(path: cstring) -> Dir_Fault` (`None, Create_Failed, Not_Private`).

## 8. Behaviour
**find.** Folders in order; the first usable entry wins. If none is usable, the first specific fault is returned instead of `Not_Found`. Defaults for macOS: `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/share/mise/shims`. Linux: `~/.local/bin`, `/usr/local/bin`, `/home/linuxbrew/.linuxbrew/bin`, `/usr/bin`, the same shims. For each entry:
1. It must be a regular executable after links. Take its real path.
2. Real name `mise` while another name was asked for: a shim. Installs are `<folder>/../installs`. If `installs/<name>` exists, use only that tool; otherwise every tool (at most 1024). Look at `latest/<name>` and `latest/bin/<name>`. One real file: take it. None: `Shim_Unresolved`. Several: `Shim_Ambiguous`, and the person chooses a path.
3. `#!` scripts: read at most 256 bytes. The interpreter must be an absolute executable. For `/usr/bin/env NAME`, `NAME` must be in `/usr/bin` or `/bin`, otherwise `Needs_Interpreter` (the drivers give no useful `PATH`, so a Node script would fail later).

**prepare.** It needs a found program. A successful `find` keeps the prepared value only for the same vendor. A successful `prepare` applies `find_ok` again, because an answer about another home proves nothing about this one. `folder` must be an existing directory; its real path is used everywhere. Layout below `V = <folder>/<vendor id>`:

| Vendor | work, if `work_dir` is empty | home | tmp | Environment of the driver |
|---|---|---|---|---|
| Codex | `V/work` | `V/work/home`, `V/work/codex-home` | `V/work/tmp` | `HOME CODEX_HOME TMPDIR` |
| Claude Code | `V/work` | `V/home` | `V/tmp` | `PATH HOME TMPDIR` |
| Cursor CLI, all ACP vendors | `V/work` | `V/home` | `V/tmp` | none: the driver builds it |
| Pi | `V/work` | none | `V/tmp` | none |

Created folders are `0700`. An existing one must be a real directory (no link) of this user without group or other rights, else `Not_Private`; Miko never changes the mode. A `work_dir` from the caller must exist; its real path only replaces `Prepared.work`, and Miko creates nothing in it outside `folder`. All other paths of the table stay the same, `V/work` is always created, and so a login made without a `work_dir` is found again with one. For Codex `work_dir` must be `folder` or contain it, which puts home and tmp below `work` as the driver demands; for the others the two must be unrelated; else `Work_Folder_Conflict`. Codex can read its own login at a tool level, because its driver demands this layout. The README says so.

**Commands.** Working directory: `work`. Environment: `HOME`, `TMPDIR`, Codex also `CODEX_HOME`, and `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, so that `open` and `security` are found.

| Vendor | status | login | device login | logout | stderr of status |
|---|---|---|---|---|---|
| Codex | `login status` | `login` | `login --device-auth` | `logout` | merged |
| Claude Code | `auth status --json` | `auth login` | not documented | `auth logout` | discarded |
| Antigravity | `login --status` | `login` | not documented | not documented | discarded |

Login and logout merge stderr. Status and logout close stdin at once; login keeps it open and unwritten.
**Reading a status.** Codex: exit 0 and a line starting `Logged in using ` is yes; exit 1 and the exact line `Not logged in` is no [static]. Claude: one JSON object with a boolean `loggedIn` [remembered]; true with exit 0 is yes, false with exit 0 or 1 is no. Antigravity: exit 0 yes, exit 1 no [help]. Everything else is `Unknown` with `Not_Confirmed`. No documented command reports an expired login, so today `Expired` comes only from `note_login_refused`.

**Limits.** Status and logout 15 s, login 300 s; `timeout_ms` may set 1 to 900 000. Output: one line 8 KiB (the rest of a longer line is dropped), 256 KiB in total, then `Too_Much_Output`. Shutdown: grace 500 ms, reap 2000 ms.

**login** runs the login command, then one status command with its own 15 s. Only yes gives `Connected`. If cancelled while waiting for that status, the answer is `Cancelled` with status `Unknown`: the login may exist, so the host asks again.

**Output.** `lines.odin` removes ANSI sequences and control bytes. A *link* is a word starting `https://`, at most 4096 printable ASCII bytes, with a host and without `@` in it; each distinct link is reported once, at most 4 per login. A *code* is a whole line of 4 to 5 characters `[A-Z0-9]`, `-`, 4 to 5 more, only for device login. The *message* is the last nonblank line, at most 400 bytes, only when the program failed. Overlong lines are omitted to avoid reporting partial links or tokens. In it a link becomes `[link]`, a word with `@` `[address]`, and a word over 24 bytes, a word starting `sk-` or a code `[removed]`. Buffers are wiped.

**fill.** Both calls check the identity first. `fill_session` sets `vendor`, `working_dir`, `executable` (not for Pi) and `env` (Codex, Claude; borrowed from the connection), nothing else. `fill_options` uses `intrinsics.type_has_field` for `executable`, `working_dir`, `home`, `tmp_dir`, `scratch_root`, `conversation_home`. If the vendor needs a field that `T` lacks, the result is `Wrong_Options`. ACP with an Ephemeral conversation returns `Needs_Kept_Conversation`, because that mode has no login by design.

## 9. Ownership and failure paths
* `Connection` owns every string with its allocator. Each call builds locals and publishes once, so a failed call leaves the old value.
* `run_command` owns the child from `launch` to `shutdown`. Every path after a successful launch reaches the one `shutdown`.
* The order is: phase check, identity check, build argv and env, `*_start`, launch, read, shutdown, ending operation.
* Identity differs or the file is gone: operation `replace`, reason `Replaced`, nothing started. A swap between check and spawn stays possible.
* `lost` or `reap_failed`: `Child_Lost`, and login or logout count as failed. `overrun` is reported beside the result.
* A descendant that keeps stdout open cannot delay the end: after the leader's exit, reading stops at the first empty read.

## 10. Files
New: `connect/{support,find,prepare,machine,run,lines,answers,connection,fill}.odin`, `connect/*_test.odin`, `connect/connection.qnt`, `connect/replay/main.odin`, `process/file.odin`, `process/file_test.odin`, `tests/connect/{fixture,consumer}/main.odin`, `tests/connect/{verify,mutations}.py`. Changed: `process/child.odin`, `process/sys_darwin.odin`, `process/child_test.odin`, `mise.toml`, `raven.json`, `README.md`, `ODIN-PACKAGES.md`.

## 11. Acceptance tests
The fixture is one scripted program, copied as `codex`, `claude` and `agy`. It reads its scenario from `$HOME/scenario`, records argv and environment names, and uses an empty `$HOME/session` file as its "login". Expected values are literals written from sections 3 and 8, never computed by `connect`.

| Name | Expectation |
|---|---|
| `find shim` | a tree like mise's (shim links to a file named `mise`): real install path; two tools: `Shim_Ambiguous`; none: `Shim_Unresolved` |
| `find order` | a folder named `codex` and a Node script are skipped; the later binary wins; alone they give their own reasons |
| `prepare private` | modes `0700`; a linked or `0755` home gives `Not_Private` and is unchanged; the person's home is refused |
| `prepare real` | a folder reached through a link: all paths are real, so the Codex driver accepts its `codexHome` |
| `prepare work_dir` | Codex, first without and then with a `work_dir` around `folder`: same home, `codex_home` and tmp, `work` is the real `work_dir`, its entries outside `folder` are unchanged, and the driver accepts the values; a `work_dir` beside `folder`: `Work_Folder_Conflict` |
| `command exact` | argv and environment names equal section 8 for every vendor and command |
| `status table` | every row of "Reading a status", plus garbage, a signal, exit 2 and `loggedIn` as a string: `Unknown` |
| `login confirm` | `Connected` after exit 0 and yes; exit 0 and no gives `Not_Connected`, `Not_Confirmed` |
| `login cancel` | cancel after the first notice: `Cancelled`, phase `Cancelled`, no process of the group left, same descriptor count |
| `login timeout` | a child that ignores TERM: `Timed_Out`, killed and reaped |
| `login link` | the link arrives once and byte for byte on stderr; `http://localhost` and `https://a@b` do not |
| `message filter` | an address, a long token and a code are gone; at most 400 bytes |
| `replaced` | the program is rewritten after `find`: `Replaced`, and the fixture's record shows no new start |
| `expired stays` | after `note_login_refused` a yes keeps `Expired`; a login clears it. A `prepare` with another folder turns `Connected` into `Found` |
| `fill drivers` | real `codex`, `claude`, `acp`, `cursor`, `pi_rpc` options are filled; the Codex and Claude fixture drivers pass admission |
| `allocation` | each constructor fails cleanly at the 1st, 2nd and every later allocation |

**Mutation controls** (each must fail first at the named assertion): `identity` (skip the `File_Id` comparison) at `replaced`; `confirm` (treat login exit 0 as connected) at `login confirm`; `home` (drop `HOME` from the command environment) at `command exact`; `filter` (return the raw line) at `message filter`. They run with `--controls` and in the release check, as `test:conversations` does. The replay is checked every time with `--mutate-runs`, which must be refused.

## 12. mise tasks
Append `"test:connect"` to `[tasks.test] depends`, and add:

```toml
[tasks."test:connect"]
description = "Find, prepare, status, login and logout of local programs, with scripted programs only"
depends = ["build:raven"]
shell = "bin/raven builds run -- sh -e -c"
run = 'python3 -B tests/connect/verify.py "$RAVEN_RUN_DIR"'
```

The script runs Odin tests in the configured modes, replays every `_run` trace, rejects the shifted run count and checks the scripted consumer. It keeps complete exit logs in the Raven run directory.

In `verify:packages` add `--forbid connect` to the neutral loop and to each driver line, and this line: `python "$deps" connect --require agent --require process --require wire --forbid claude --forbid codex --forbid acp --forbid pi_rpc --forbid cursor --forbid httpturn`. In `raven.json` add the model `"connect/connection.qnt": {"verify": ["safe", "progress"]}` and the replay `"connect/replay": {"inputs": []}`.

## 13. Instructions
1. `process/file.odin`: add the three file calls over `core:sys/posix` (`stat`, `lstat`, `realpath`, `geteuid`). Let `file_type` use `posix.stat`; delete `Stat_Buf` and `c_stat`. Check with `odin check process -target:darwin_amd64 -no-entry-point -vet`.
2. Add `Stderr_Mode`. In `spawn_child`, `.Merge` replaces the `/dev/null` action with `c_fa_dup2(&fa, out_wr, 2)`. Test both modes with `/bin/sh`.
3. Write `connection.qnt` from section 6 with at least these runs, each named with the suffix `_run`: `login`, `login_refused`, `cancel`, `expire`, `expire_yes`, `logout`, `logout_failed`, `replace`, `replace_while_verifying`, `unknown`, each ending in `.expect`. Then `machine.odin` and the replay, after `process/replay/main.odin`.
4. `support.odin`: one table by vendor holds the argv words, stderr mode and `Can` values. Use a `switch` without `#partial`, so that a new vendor does not compile.
5. `lines.odin` and `answers.odin`: pure, with unit tests. JSON through `wire.json_parse` in a wiping arena.
6. `find.odin` and `prepare.odin` as in section 8. Use `core:os` only to list `installs` and to read the first 256 bytes.
7. `run.odin`: one `run_command(c, command, options)` for all three commands; model its loop on `cursor/driver.odin`. Then `connection.odin` and `fill.odin`.
8. Fixture, consumer, `verify.py` and `mutations.py`, after `tests/conversations`. The consumer prints `FAIL <name>` with the names of section 11.
9. Tasks, `raven.json`, package notes. README: the vendor table (find, prepare, status, login, logout, or why not), section 3, and the consent rule.
10. Run the prebuild type check after each step, `bin/raven verify connect process`, `mise run test:connect`, `mise run verify:packages`, the safety check and once `tests/connect/verify.py --controls`.

The focused macOS run passed 16 scripted acceptance cases, 4 unit tests and 12 replay traces, including the minimal initial-state regression. It rejected the shifted run count and all four command mutations. Raven verified both connection invariants. The process tests exercised both stderr modes and file identity.

## 14. Left open
* **Live checks by the owner, after consent:** each real login in a prepared home. Above all: does Claude Code or `agy` raise a macOS "keychain not found" dialog, does the login survive a second start, and does the person's own login stay untouched? Until then the README says "not checked live".
* Cursor CLI, Cursor ACP, Kiro, OpenCode, Muse and Pi say `Not_Documented` for status, login and logout: no help text is in the notes. Each needs one table row.
* ACP turns without a kept conversation have no login (section 2). A one-off question to Antigravity must use Create.
* `agy` is a wrapper script: an update of the program behind it does not change the identity of the wrapper.
* Linux: only the folder list exists until `process` is ported. Programs installed by npm need Node and are refused with a reason. Passing a pasted login code to the program is not offered (invariant 9). Logging in with an API key is not part of this slice.
* **Gekko gaps:** none. This slice has no user interface.
