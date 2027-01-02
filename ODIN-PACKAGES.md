# Miko package decisions

The agent package owns driver contracts, stream ordering, cancellation
and retry decisions. Only the host selects a driver. Importing agent
must not pull in a provider.

Each driver owns one process.Child per launch. Keep descriptor closure,
process-group shutdown, deadlines and reaping in process. Use the public
stdin_open and stdout_open queries in tests so changes to the descriptor
representation remain local. The driver must release the child before
returning on every terminal path.

Shared JSON, bounded byte accounting and memory wiping live in wire.
Keep protocol-specific event validation in the selected driver. Claude
stream events and Codex request IDs and turn correlation have different
completion rules. A successful write alone cannot establish completion.

Run the following from the repository root.

```sh
mise run verify:packages
mise run verify:formal
mise run test:isolated
mise run test:neutral
mise run test
```

The compiler check rejects an import of either driver from a neutral
package and rejects imports between drivers. The isolation test copies
only one provider and its dependencies to a fresh directory, compiles a
consumer and checks the public driver callbacks. Both isolated builds
passed after the split. They exercise no credentials or network access.
Use the full fixture and replay suites to check process behavior.

The connect package depends on agent, process and wire. Only hosts import it.
It owns executable discovery, isolated layout and the lifecycle of each auth
child through process. The caller owns consent and selects the driver.
Configuration filled from a Connection borrows its paths and environment until
the connection changes or is destroyed. Driver options are filled structurally
without importing the driver packages. The standalone replay drives the same
pure transitions as the public calls. The external fixture consumer exercises
Codex, Claude, ACP, Cursor and Pi options. Run `mise run test:connect`.

The pi_rpc driver depends only on agent, process and wire. Neutral packages and
the other drivers must not import it, and it imports none of them
(`verify:packages` enforces both directions). It is not part of
`test:isolated`, which copies only the Claude and Codex pair. Its offline suite
is `mise run test:pi-rpc`.

The cursor driver depends only on agent, process and wire. Neutral packages
and the other drivers must not import it, and it imports none of them
(`verify:packages` enforces both directions). Its public surface is
`cursor.Options` and `cursor.driver`. Only the pure settlement core in
`machine.odin` stays visible so that `cursor/replay` can drive the production
transitions from a separate package. Run `mise run test:cursor`.

The httpturn driver depends only on agent and wire. Neutral packages and the
other drivers must not import it, and it imports none of them
(`verify:packages` enforces both directions). It has no process, file, socket,
environment or credential access. The host supplies the synchronous transport,
owns real sockets and applies authorization out of band. Its isolated build with
only agent, wire and httpturn runs inside `mise run test:httpturn`.

Access levels (`agent.Access_Level`) and the tool ledger live in `agent`; each
driver owns its vendor mapping and its own refusal. `process` and `wire` know
nothing about them. No package or import edge was added. `mise run
verify:full-access` builds a consumer of all five CLI drivers against one
offline fixture and runs mutation controls on a copy of the sources.

The model string rule (`agent.valid_model`, `agent.MODEL_LIMIT`) lives in
`agent`, which every driver already imports; `httpturn` still does not import
`process`. No package or import edge was added. `mise run verify:custom-models`
rejects a model name or a model comparison in production code, delivers custom
models through every driver and runs mutation controls on a copy.


Image input limits, route capability and preflight live in `agent/images.odin`.
Codex supplies the workspace rule from `process`. ACP, Codex and Pi RPC discard
unused echoed image strings through `wire/elide.odin` before buffering frames.
The package dependency graph is unchanged. `mise run verify:image-input`
exercises the public query and driver delivery with offline fixtures.

Conversation options and the pre-prompt refusal field belong to `agent`.
Claude re-exports its original type names. Codex, ACP and Cursor own their
vendor confirmation and storage rules. The Codex end operation shares turn
admission and process ownership and releases its private allocator before
returning. `test:conversations` exercises the public APIs offline. The
production package graph is unchanged.


The shared activity rule and limit codes live in `agent/limits.odin` with
the `Session_Config` acceptance option and `Turn_Result` limit set. Drivers
own the vendor-specific item lists and reply validation. The rule adds no
imports, memory ownership or process resources. `verify:strict-limits`
exercises the public drivers with CLI fixtures and a scripted HTTP transport.
