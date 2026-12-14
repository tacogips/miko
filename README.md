# Miko

A native Odin AI agent library for Bukko. The compatibility baseline is
[Noko AI Agents](https://github.com/tacogips/noko/tree/3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7/crates/ai-agents/noko-ai-agents),
protocol 1.0. The initial catalog fixture covers all 14 vendors. Catalog
membership does not imply an implemented live provider.

## Development

Use Odin dev-2026-12. Initialize the verification tool with
`git submodule update --init --checkout vendor/raven` when running formal
checks. Generated binaries and traces go in `.raven`.

Run `mise run test:reference` with a sibling Noko checkout to compare
`tests/vendors.tsv` byte for byte with the original Rust implementation.
The reference generator is test-only. No provider credentials are needed.

Bukko owns OCR, document access and the user's decision to request AI.
Miko must receive only the content selected for a turn. Automatic OCR and
deterministic knowledge extraction must work offline.
