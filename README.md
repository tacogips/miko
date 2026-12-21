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

The ACP driver supports the Cursor, Kiro, OpenCode and Muse ACP profiles, and
conditionally Antigravity (see below), through
`agent.run_turn`. It implements newline-delimited JSON-RPC, session creation or
authorized loading, prompt updates, and ACP v1 and v2 completion. Permission
requests are denied; peer operations are not executed. Images, schemas and
interactive permissions are unsupported. Model selection requires the configured
grant where applicable. The caller owns the driver options and their referenced
storage until close.

### Antigravity (conditional)

The `.Antigravity` vendor uses the same ACP path with `<absolute agy> acp` over
stdio and no other argument; it never receives `--model`, `--effort` or other
CLI syntax. Support is conditional on what the peer negotiates in the session
itself, and nothing is claimed beyond the offline fixtures:

* The caller supplies `Options.model_grant`, and `Session_Config.model` must be
  byte-for-byte equal to it (nonblank; no sentinel, normalization or default).
  A turn `model_override` must be absent or identical. There is no implicit or
  default route to any other model.
* After `session/new` or an authorized `session/load`, the peer must advertise a
  `models.availableModels` list that contains the exact model ID once. The
  driver then always sends `session/set_model` for that session and grant, even
  when the model is already current, and sends prompt bytes only after a
  correlated successful acknowledgement. A missing, unlisted, or merely
  "current" model fails with `UnsupportedCapability`; malformed, ambiguous,
  contradictory or stale evidence fails with `Protocol`. Failure of selection
  leaves the outcome known and sends zero prompt bytes.
* Reasoning effort is **not implemented** for ACP profiles. Any non-`Unset`
  `effort` or `effort_override` is rejected with `UnsupportedCapability`
  (`ACP does not implement reasoning effort`); it is never faked, mapped or
  forwarded.
* Permissions must be `.None` with `.NoTools`; permission requests are denied
  noninteractively and reported, and no tool is executed.

Model discovery through `agy` is not guaranteed by this repository's contracts
or documentation. Whether an installed `agy` offers `session/set_model` is
unverified here; if it does not, turns fail closed rather than falling back.

## Claude Code fixed effort

`Session_Config.effort` accepts `.Unset` (unchanged behavior) and `.Medium`.
Medium appends exactly one `--effort medium` pair after the optional model pair
and requires a concrete validated configured model; a turn `model_override`
must be absent or equal to it, and `effort_override` stays `.Unset`. All other
efforts, including `.None` and invalid enum bytes, are rejected before any
process starts. A CLI rejection is never retried without the switch. The
`--effort` flag is verified only against a synthetic executable; live CLI
acceptance has not been validated.

ACP verification uses synthetic local fixtures; live provider compatibility has
not yet been validated. Run `mise run test:acp` for the offline consumer fixture
and `mise run verify:packages` for package dependency checks. These fixtures do
not establish interoperability with installed provider executables.

## Pi RPC driver

Import `pi_rpc` next to `agent` and select it on the host side:

```odin
opts := pi_rpc.Options{
    executable      = host_pinned_pi_launcher, // absolute, chosen by the host
    working_dir     = host_pinned_directory,   // absolute
    allowed_models  = {"vendor/model"},         // exact grants; none means no model switch
    turn_ms         = 120_000,
}
driver := pi_rpc.driver(&opts)
result, err := agent.run_turn(driver, config, input, sink, cancel, allocator)
```

- Protocol: LF-framed JSON commands to the Pi RPC child (`get_state`, optional
  `set_model`, one `prompt`, `abort`), not ACP. Unknown events are rejected.
- The prompt is sent once and never replayed. After its first byte is written the
  outcome is unknown until definitive evidence, so a failed or cancelled turn is
  reported as unknown-outcome and the caller must not resubmit it blindly.
- Success is provisional until stdin close, stdout EOF and a clean exit.
  Recovery from a provider error is accepted only through the full retry
  sequence with no visible failed text.
- Bounds: 16 MiB stdout, 65536 frames, 1 MiB per frame, 4 MiB prompt, 4 MiB
  display text. Exceeding one fails the turn; nothing grows without limit.
- The child gets only a private HOME/TMP scratch directory, plus
  `OPENROUTER_API_KEY` when `live_credential` is granted. Caller `env` is rejected.
- Live Pi compatibility has not been validated; the offline suite uses a
  synthetic child. Run `mise run test:pi-rpc` and `mise run verify:packages`.
