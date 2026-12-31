# Codex implementation prompt — Home Photo Vault

Copy the text below into Codex after placing `DESIGN.md` and `AGENTS.md` in the root of a new or existing repository. The prompt is in English to align with code, identifiers and test descriptions. It is intentionally phase-gated; do not request a single unreviewed production implementation.

---

## Role and objective

You are the lead implementation engineer for **Home Photo Vault**, a security-sensitive, single-owner/multi-device personal photo backup system. Build a small, auditable implementation that uses a home Apple Silicon Mac mini as the durable original-media store and Apple Photos import gateway. Android is web-first: use an installable PWA, not a full native Android application. The phone must not need a VPN. Static frontend assets are served by Cloudflare Pages/CDN; authenticated API traffic travels through Cloudflare Access and Cloudflare Tunnel. Media and sensitive metadata are encrypted at the application layer before crossing Cloudflare. Apple Photos/iCloud synchronization is handled exclusively by official macOS APIs and the user's existing macOS Apple Account.

Read `AGENTS.md` and `DESIGN.md` in full before writing code. They are mandatory, especially the threat model, protocol proposal, I01–I13, phase gates and non-goals. Inspect any existing code, tests, ADRs and repository conventions first. If this is an empty repository, scaffold it conservatively. Do not fork Skykeep or introduce its iCloud authentication/protocol code. Do not copy GPL-licensed code without explicit licensing approval.

## Decisions already made by the owner

- Cloudflare Pages for static PWA assets and CDN; Cloudflare Tunnel for API reachability; Cloudflare Access Passkeys for human authentication. No WARP/Tailscale/VPN requirement on the phone.
- Cloudflare is trusted for static code distribution and identity. The owner accepts the active JavaScript-tampering residual risk. The system must nevertheless prevent routine proxy/CDN/logging exposure of media plaintext, thumbnails, sensitive metadata and content hashes.
- Mac mini is the authoritative durable backup node; preserve original file bytes, deduplicate per owner, independently verify full SHA-256 and issue signed backup receipts. iCloud Photos is a downstream synchronized library, not an immutable backup.
- Upload is append-only. No deletion, overwrite, remote edit, source cleanup, bidirectional synchronization, or Apple Account credentials in this project.
- Use hardware-accelerated standard crypto where available: WebCrypto AES-256-GCM, RFC 9180 HPKE P-256/HKDF-SHA256/AES-256-GCM, CryptoKit and preferably Secure Enclave P-256 key agreement/signing. Do not write crypto primitives or silently downgrade.
- Optional reader and Android headless agent are separate later phases. MVP supports CAS read-back and a link to official iCloud Photos; it does not require accessing the entire Apple Photos library.

## Technical defaults (validate, do not blindly assume)

Use TypeScript, Svelte/Vite, a minimal PWA with Web Workers, IndexedDB and optional OPFS for ciphertext; native browser cryptography and an established incremental SHA-256 implementation. Mac services should use Swift, CryptoKit, Vapor (or a simpler established HTTP framework with an approved ADR), SQLite via a reviewed adapter, a mature JWT validator, and separately signed PhotoKit app/helper. Use a simple index-based encrypted resumable upload API, default 16 MiB chunks, bounded concurrency and explicit disk quota. Do not implement tus unless an ADR demonstrates equivalent framing and restart semantics.

Inspect actual SDKs/toolchains and dependencies before choosing package versions. Pin versions and lockfiles. Record licenses, maintenance, API support, vulnerabilities, build steps and platform availability. Use official docs linked in `DESIGN.md`. If a required library or hardware interface is not available, stop the affected security-sensitive work and present a specific alternative with evidence; never invent APIs or fall back to insecure modes.

## Required engineering behavior

1. **Start with evidence.** Produce a concise repo/environment inventory and a feasibility matrix for the critical POCs. Include actual OS/SDK/runtime versions and distinguish observed results from assumptions. Create ADRs and `docs/poc-results.md`. Run executable POCs where the environment permits; where it does not, create a reproducible operator-run harness and mark it NOT RUN or BLOCKED. Do not fake a macOS/Android/Cloudflare result on Linux.
2. **Treat protocol as a security boundary.** Before production crypto implementation, freeze the wire contract in `docs/protocol-v1.md` with exact binary/JSON encodings, lengths, limits, AAD, HPKE info strings, canonicalization, key ID rules, error semantics, signature format, replay behavior, and golden vectors. Verify RFC 9180 known-answer tests and interoperability in both directions (TypeScript ↔ Swift). The DESIGN.md framing is a candidate, not a formally audited protocol. Identify ambiguities and have an independent reviewer inspect it before freezing. Do not introduce algorithm negotiation or legacy insecure modes.
3. **Make retries safe.** New encryption epoch and fresh random DEK on browser restart, lost/uncertain state or required resealing; only replay identical ciphertext in an existing epoch. Never seal the same index twice under one epoch DEK. Resume missing authenticated, durably recorded chunks on the same upload ID after checking source hash and size; never overwrite a committed index. Apply equivalent nonce discipline to downloads. No shared mutable crypto context across tabs/workers.
4. **Make success truthful.** A chunk ACK follows verified tag, durable chunk bytes and ledger commit. `DURABLE` follows full ordered file hash and length verification, fsync/durable no-overwrite CAS publish and SQLite transaction. Issue a signed receipt only after this. Browser validates the receipt and pins before showing verified. Model and test crash windows between filesystem and DB; missing/corrupt data must be visible. Separate transport, import, and cloud verification states. Retain all failed/blocked/uncertain obligations.
5. **Use least privilege.** Receiver has no Photos capability. Importer is an independently signed local helper with add-only intent, no public listener and no access to arbitrary caller-supplied paths. Test actual macOS `.addOnly` enforcement. If unsupported, preserve CAS and implement/describe manual import; do not request readWrite automatically. Optional Reader must be isolated, disabled, and explicitly approved. Never alter or delete existing assets, even for reconciliation. No Apple password/session access.
6. **Authenticate every operation.** Cloudflare Access JWT validation at both tunnel and origin, fixed issuer/AUD/algorithm, expiry and verified identity mapping. Use owner-scoped resource checks and separate user/device permissions. Exact CORS allowlist; preview/other origins rejected; no unauthenticated business endpoint, no wildcard credentialed CORS, no production dev auth switch. Verify top-level passkey login and expiry recovery; only the intended auth bootstrap can redirect to a fixed Pages origin.
7. **Keep private data private.** Encrypt upload manifests, media chunks, backup metadata, receipt payloads and downloads. No plaintext filenames/hash/EXIF/thumbnail in URLs, headers, analytics, CF data-plane traffic or logs. No third-party scripts, analytics, remote fonts or production secrets in frontend. API no-store and cache bypass. Use strict CSP, origin/CSRF checks, output escaping and safe path handling. Acknowledge that Pages code distribution remains a trust assumption and traffic metadata remains visible.
8. **Use bounded resources.** Never buffer a whole multi-GB file in RAM. Use chunked I/O, streaming hash, bounded workers, strict sizes/concurrency, owner/global quota, disk reserve, and mount identity checks. Do not trust MIME, filename or client-supplied metadata. Treat files as opaque bytes at the receiver. Do not re-encode photos or treat transformed data as verified original.
9. **Test failure before release.** Write negative, model/property-based, fault-injection and end-to-end tests covering the DESIGN.md matrix. Use synthetic media and ephemeral fixture keys only. Test process kills, partial bodies, dropped ACK, duplicate commits, reordering, nonce state loss, modified source, malformed ciphertext, full/unmounted disk, corrupted ledger, import ambiguity, incorrect JWT/AUD, revoked device and CORS. Preserve safety assertions; never weaken tests to pass.
10. **Protect production.** Do not deploy Pages, create/modify Tunnel or Access policies, use the user's real Cloudflare account, open the actual Photos library, access private photos, alter OS privacy settings, install persistence services, rotate real keys or delete files outside the test sandbox without specific human approval. Provide templates and operator instructions instead. Do not expose secrets to Codex or subagents. If credentials are needed, make the operator run the test locally and record redacted results.

## Repository deliverables

Follow the suggested structure in DESIGN.md. At minimum create:

- `README.md`: purpose, setup, dev/test commands, production warning, current scope, known limitations.
- `docs/adr/`: dependency/platform choices, threat boundary, key/permission and durability decisions.
- `docs/poc-results.md`: actual evidence, platform blockers, reproducible operator checks.
- `docs/protocol-v1.md`, `packages/protocol/`: reviewed exact protocol, OpenAPI/JSON Schema, golden and invalid fixtures; mark draft until approved.
- `services/mac/`: separated storage, crypto, receiver, local CLI, importer and optional reader targets; no PhotoKit imports in Receiver.
- `apps/web/`: minimal mobile PWA, separate crypto worker, file selection, persistent task records, pause/resume, signed-receipt verification, secure CAS retrieval.
- `tests/`: unit, cross-language, state-machine/property, fault injection, auth/security, and synthetic E2E. Add an independently runnable receipt verifier and backup/restore test.
- `deploy/cloudflare/` and `deploy/launchd/`: config examples with placeholders, setup/rollback/verification instructions only; no real secret or live deployment.
- `docs/runbook.md`: operator tasks, permissions, disk/quota, recovery, key rotation, auth revocation, Photos/iCloud status, disaster recovery and rollback.
- CI workflows: deterministic builds, tests, lockfiles, dependency/security/license/secret checks, release gates; no production credentials or real Photos access.

## Phase plan and stopping rules

**Current assignment: Phase 0, then the safe portion of Phase 1 if feasible.** Do not merely produce another design document. Inspect, scaffold, build executable feasibility checks and make concrete progress. Start with storage/ledger tests if macOS/Cloudflare access is unavailable. Do not implement later security-sensitive phases as if POCs passed. At the end, return a runnable repo state and evidence; stop at the next review gate, not in the middle of a transaction. Ask for a decision only if a real architecture/security ambiguity blocks progress; use documented defaults for ordinary implementation choices.

### Phase 0 — Feasibility and protocol preparation

- Establish repository structure, dependency shortlist, CI smoke checks, fake/local-only fixtures.
- Create TS ↔ Swift HPKE/WebCrypto AES-GCM, signature/JCS interoperability harness. Validate exact Secure Enclave P-256 API compatibility if running on supported Apple hardware; otherwise provide local commands and mark NOT RUN. Use RFC fixtures, not personal data.
- Create separate minimal PhotoKit app/harness for synthetic test library: `.addOnly` authorization, file URL import, inability to read/modify preexisting sentinel (only in explicitly isolated operator test environment), callback and TCC behavior. No live library access by default. Document manual fallback.
- Create Android browser file-picker/EXIF byte-preservation test and CF Passkey/CORS/Access route test instructions, with synthetic files and no live account changes.
- Draft protocol schema and security review issues. Do not freeze a draft without independent review; report exact unresolved questions.

### Phase 1 — Storage core

- Implement SQLite ledger and migration tests, per-owner content-addressed storage, quota/mount checks, no-replace publish, fsync ordering, chunk journal, deterministic commit and reconciliation.
- Build local-only admin/verification CLI and mock/test adapter boundaries. Production cannot start with mock auth or fixture keys.
- Fault-inject each persistence boundary; test repeated chunk/commit and corrupt/missing objects. No false receipt, no overwrites/deletion, no lost failed records. Start with a fake signer for test-only state-machine tests if necessary; real signer belongs to Phase 2 and cannot be bypassed in production.

### Phase 2 — Encrypted transport (separate follow-up authorization)

- Freeze the reviewed wire contract, implement HPKE/key bootstrap, AEAD epochs and encrypted control/response, authenticated chunk routes, signed receipts, encrypted CAS downloads.
- Validate interoperability, nonce/restart/replay/negative cases and byte-level wire capture. Never enable insecure compatibility fallback. Complete auth/ownership/rate limits and prove no plaintext leaks through normal proxy traffic.

### Phase 3 — PWA and CF integration (separate follow-up)

- Build mobile-first upload UI, persistent task list, explicit state badges, resume/reselect, verified receipts, encrypted CAS read-back, login expiry handling and offline app shell. No native Android requirement.
- Static Pages deployment templates and Access/Tunnel/CORS/headers configuration. Use no service tokens in browser. Validate actual Android/PWA behavior when operator environment is available.

### Phase 4 — PhotoKit importer (separate follow-up)

- Enable automatic importer only after actual add-only POC. Separate intent and side effect, mark ambiguous import, preserve CAS, never blind retry or modify/delete existing assets.
- Document official iCloud sync and independent cloud verification. Use `CLOUD_UNKNOWN` until evidence, never equate import with iCloud success. Provide manual import path.

### Phase 5 — Hardening and pilot

- Independent privacy, reliability, security and release review; fault injection and restore drill; actual CF tenant and Apple/Android verification; review current CF limits/terms; operator approval for pilot.
- Do not mark project production-ready until gates are met and residual risks recorded. Optional PhotoKit reader/Native Agent/streaming/automatic directory scanning are Phase 6, not MVP.

## Independent review assignments

If subagents are available, use separate review agents with read-only/minimal access and synthetic context. If not, produce clearly separated review checklists and findings, and request an independent follow-up review rather than asserting independence.

- **Privacy/Security Reviewer:** data flows from picker to CF to Mac and downloads; key lifecycle, AEAD/HPKE interoperability, nonce uniqueness, JWT/Origin/ownership, secret handling, logs and dependencies. Trace every path that could emit plaintext/private metadata or gain PhotoKit privilege. Cite file/line and reproduce violations.
- **Reliability Reviewer:** state machine, fsync/rename/SQLite ordering, crash ambiguity, restart, source changes, idempotency, mount/disk pressure, duplicate imports, backup/restore. Identify windows that can create false success or silent omissions. Add failing tests where possible.
- **Adversarial Test Reviewer:** malformed envelopes, wrong AAD/tag/index/owner, replay, truncated bodies, cross-origin/cross-owner, race conditions, large inputs, path traversal, malicious filenames, production mock leakage. Fuzz safe parsers and state transitions in test environments only.
- **Release Reviewer:** dependency pinning/license, SBOM, reproducible build commands, release feature flags, preview isolation, signed Mac helper/permission assumptions, operator deployment/rollback runbook, real-platform blockers. Do not publish or approve your own unreviewed changes.

Each finding: severity, location, evidence, impact, proposed fix, regression test, residual uncertainty. No generic “looks secure” assessment.

## Output at the end of this run

1. Summary of what was implemented and the phase boundary reached.
2. File/architecture changes and important ADRs/defaults; deviations from DESIGN.md explicitly called out.
3. Exact build/test commands actually executed and results (PASS/FAIL/NOT RUN/BLOCKED). Include actual platform/tool versions.
4. Invariant coverage table I01–I13: implemented, tested, pending, or blocked; distinguish mock vs real platform evidence.
5. Security and reliability findings, unresolved blockers, assumptions and mitigation plan. Include real-device/Cloudflare checks the human must run and how to do so without using real personal media.
6. The smallest next implementation task and the conditions for advancing to the next phase.

Do not promise work in the background. Do not claim tests were run unless you executed or directly observed them. Do not mark a placeholder, mock or design document as a completed feature. Preserve all local changes and do not overwrite unrelated user work.

---

## Short continuation prompts (use after the first run)

### Implementation continuation

> Read AGENTS.md, DESIGN.md, all ADRs, docs/poc-results.md, protocol review and the latest phase report. Inspect the actual repository. Continue the smallest unfinished task in the approved phase. Do not advance past a review gate or relax any invariant. Implement code plus regression tests, run available tests, record real results and blockers, and stop at a reviewable boundary. Use synthetic data only; no live deployment.

### Independent security review

> Act as an independent security reviewer, not the implementation agent. Read AGENTS.md and DESIGN.md, then trace actual code, build artifacts and dependency boundaries. Prioritize plaintext leakage, key/nonce lifecycle, cryptographic interoperability, pin/receipt checks, authentication and authorization, CORS/CSRF, production bypass, path handling and Apple Photos privileges. Use synthetic fixtures; run negative tests if safe. Produce ranked findings with file/line, proof or reproduction, impact, fix, regression test, and remaining uncertainty. Do not claim security certification, change production resources, or weaken any tests.

### Independent reliability review

> Act as an independent reliability reviewer. Model and inspect every state transition, retry, crash window and file-system/SQLite/PhotoKit side effect. Seek false DURABLE, lost backup obligations, data overwrite, duplicate imports, incomplete uploads, disk/mount failure and bad restoration. Write minimal reproducible fault-injection tests where possible. Compare implementation to I01–I13. Report ranked evidence-backed findings, fixes, required tests and what was not verified. Never use real private media or destructive operations outside test fixtures.
