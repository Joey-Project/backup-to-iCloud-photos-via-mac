# Home Photo Vault

Read [the phase-one upload contract](docs/upload-contract.md) before changing the PWA, Mac receiver, storage, or importer. Use generated media and ephemeral local credentials in tests. Real Photos library access, external deployment, and real Cloudflare configuration each require explicit operator authorization.

The [design](docs/design/DESIGN.md), [implementation brief](docs/design/CODEX_PROMPT.md), and [agent guidance](docs/design/AGENTS.reference.md) capture the original project roadmap. Follow the phase-one contract for current scope and validation. In particular, keep the mock API isolated when application-layer encryption is deferred.

## Code Review Rules

- Protect original bytes and the durable ledger. Flag any path that overwrites or deletes an original, acknowledges a chunk before its bytes and ledger entry are durable, or reports a verified backup before independent full-file verification, no-replace publication, ledger commit, and client receipt verification. Trace retry, restart, changed-source, and disk failure paths.
- Preserve the trust and permission boundaries. Every API operation requires its authenticated owner and scope. The mock receiver is loopback-only. The receiver has no Photos permission. The isolated importer only creates assets with add-only permission. Report any unauthorized ingress, private data in logs or caches, or mock authentication reachable in production.
- Check the claims against the evidence. Review the current PR diff against the phase contract and relevant regression tests. Report severity, file and line, concrete trigger, impact, and missing regression coverage. Distinguish static, mock, browser, and real Mac Photos results. `DURABLE`, `IMPORTED`, and independent iCloud verification are separate claims.
