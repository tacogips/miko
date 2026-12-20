# Miko

A native Odin AI agent library for Bukko. Design references include
[Noko AI Agents](https://github.com/tacogips/noko/tree/3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7/crates/ai-agents/noko-ai-agents),
and the Riela AgentGateway adapter. Miko may break legacy interfaces. The initial catalog fixture covers all 14 vendors. Catalog
membership does not imply an implemented live provider.

## Development

Use Odin dev-2026-12. Clone recursively or run
`git submodule update --init --checkout vendor/raven` before mise tasks.
Raven provides the per-checkout output directory and verification tools. Generated binaries and traces go in `.raven`.

Run `mise run test:reference` with a sibling Noko checkout to compare
`tests/vendors.tsv` byte for byte with the original Rust implementation.
The reference generator is test-only. No provider credentials are needed.

Bukko owns OCR, document access and the user's decision to request AI.
Miko must receive only the content selected for a turn. Automatic OCR and
deterministic knowledge extraction must work offline.


## Turn ownership

Use a typed driver for each backend. Keep model discovery separate from
availability. The caller owns cancellation and the output sink. The driver
must stop and join local work before close returns. Do not replay an
uncertain request or a turn that has already emitted user-visible output.
Treat a prompt acknowledgement and terminal completion as separate events
when a provider uses that distinction. See Riela's `GatewayTurnLifetime`
and `AgentGatewayACPV2Turn` for the two lifecycle cases.

The Rust fixture is a historical comparison. Adding a backend or changing
a policy does not require retaining an obsolete alias or legacy behavior.

## Offline verification

Run `mise run test` on macOS after checking out the Raven submodule. Tests
exercise a scripted agent and a local child executable with a temporary
working directory. The process tests use the Claude Code driver with synthetic
stream frames and a deadline. They never launch an installed provider.
A live provider session has not yet been validated.

## ACP driver

The ACP driver supports the Cursor, Kiro, OpenCode and Muse ACP profiles through
`agent.run_turn`. It implements newline-delimited JSON-RPC, session creation or
authorized loading, prompt updates, and ACP v1 and v2 completion. Permission
requests are denied; peer operations are not executed. Images, schemas and
interactive permissions are unsupported. Model selection requires the configured
grant where applicable. The caller owns the driver options and their referenced
storage until close.

ACP verification uses synthetic local fixtures; live provider compatibility has
not yet been validated. Run `mise run test:acp` for the offline consumer fixture
and `mise run verify:packages` for package dependency checks. These fixtures do
not establish interoperability with installed provider executables.
