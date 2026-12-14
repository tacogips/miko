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
