# AGENTS.md — Home Photo Vault

Applies to every coding agent working in this repository, including subagents. Read `DESIGN.md`, existing ADRs, and protocol fixtures before making changes. If they conflict, stop the affected work, document the conflict, and request a human decision rather than silently weakening a safety guarantee. `DESIGN.md` is the design baseline; a reviewed and frozen `docs/protocol-v1.md` is the precise wire contract. This is a privacy-sensitive personal backup system, not a generic photo sync app.

## Non-negotiable invariants

1. Never modify or delete source media. Never modify or delete existing Apple Photos assets. No network DELETE, remote arbitrary command, or arbitrary filesystem path operation.
2. Never overwrite or delete committed CAS originals through any automated operation, migration, retry, or cleanup. Garbage collection applies only to proven non-authoritative staging data and must retain an audit/tombstone.
3. A `DURABLE` receipt requires independent full-file byte/hash verification, durable CAS publish, and committed ledger. Client-visible verified state additionally requires checking the signed receipt. Do not equate HTTP success, chunk ACK, Photos import, or iCloud sync.
4. Never discard an unverified/failed upload silently. Persist blocked, unsupported, uncertain and failure states. No finite retry limit may erase a backup obligation.
5. Never reuse a key/nonce for sealing. Retry exact ciphertext, or use a fresh encryption epoch/key/session. Never persist an uncertain nonce state and resume sealing under it. Authenticate every record and verify complete manifest before committing.
6. Do not implement cryptographic primitives. Use reviewed HPKE, WebCrypto, CryptoKit and established hashing/JWT/canonicalization libraries. No silent crypto fallback or custom cipher/KEM/KDF. Test cross-language bytes and negative cases.
7. No Apple Account password, iCloud cookies, private Apple API or private Photos database access. No actual personal media, credentials, private keys, production tokens or production DB in source, fixtures, logs, AI context or CI.
8. Cloudflare is trusted for frontend distribution and identity, not for seeing normal media plaintext. Encrypt original bytes, thumbnails, filenames, EXIF, hashes, sensitive metadata, queries and receipts in API traffic. Never put them in URLs, headers or logs. Document active-code-tampering residual risk honestly.
9. All requests enforce verified authentication, role/scope and resource ownership. No wildcard credentialed CORS, production auth bypass, client-asserted owner, arbitrary upload path or cross-owner dedup side channel. Reject unknown protocol versions or malformed inputs.
10. Receiver has no Photos privilege. Importer creates only new assets and has no public listener. Require verified add-only behavior before enabling automatic import. Never silently request readWrite. Optional Reader is off until explicitly approved; its OS-level readWrite risk must be documented.
11. Photos `IMPORTED` is distinct from iCloud `CLOUD_VERIFIED`. Require independent evidence for cloud verification; otherwise `UNKNOWN`. After ambiguous import side effects, mark `IMPORT_UNCERTAIN` and reconcile, never blindly retry or delete duplicates.
12. Use bounded memory/concurrency, strict sizes, owner quotas and disk reserve. Fail closed on unavailable storage, invalid keys/config/auth, corrupt records and failed verification. A single Mac copy is not a disaster-proof backup.

## Working practices

- Work in small reviewable phases. State assumptions, create ADRs for changes in architecture, trust, crypto framing, permission, persistence or dependencies. No scope creep or changes to these invariants without explicit human approval.
- Before implementing, inspect the actual repository and platform/API docs, verify availability and versions. Distinguish proven behavior from hypothesis. Prefer a minimal reproducible POC over claims inferred from documentation.
- Use synthetic fixtures, ephemeral test keys and test-only identity/PhotoKit adapters. Test adapters must be unavailable in release targets. Production must fail startup if security-critical config is missing.
- Write tests for denied behavior, partial failure and retries, not just happy paths. Do not weaken/remove tests, suppress errors, disable authentication or add elevated entitlements to obtain a passing result. Do not label unrun tests as passing.
- Never connect to the user's real Apple library or Cloudflare account, publish a Pages deployment, create a Tunnel, change Access policies, rotate real keys, delete data, or execute destructive commands without explicit approval for that action. Provide operator-run steps instead.
- Use only approved dependency sources, pin versions and lockfiles, review licenses and security advisories. Do not copy GPL code from Skykeep without an explicit license decision. No runtime third-party scripts/analytics/fonts or unreviewed agent-generated dependencies.
- Use local structured redacted logs. Treat even content hashes, filenames, signed URLs, receipt payloads and device IDs as potentially private; expose only minimal opaque IDs/error codes outside the trusted local system.
- Keep implementation and independent security/reliability review separate when possible. Review findings must have severity, file/line, evidence, impact, fix and regression test. A clean static review is not a runtime security certification.
- Commit/test synthetic data only. For macOS PhotoKit/Secure Enclave, Android PWA and actual CF tenant checks, provide a reproducible operator harness and mark results NOT RUN until observed. Linux mocks do not prove macOS TCC, Apple Photos or CF behavior.

## Definition of done for a phase

- Scope and non-goals stated; code matches frozen design or approved ADR.
- Tests run and commands/results recorded with PASS/FAIL/NOT RUN/BLOCKED; platform limitations explicitly disclosed.
- Invariants mapped to regression tests or inspectable enforcement, including failure paths.
- Changed dependencies/permissions/crypto/network/storage reviewed.
- No production deployment, real secrets or media touched unless separately approved.
- Documentation and runbook updated; unresolved risks and next smallest task listed.
