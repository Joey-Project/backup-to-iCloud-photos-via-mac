# Phase one upload contract

## Scope and acceptance

The first checkpoint covers foreground PWA selection or explicit re-selection, incremental uploads, and recovery of verified original bytes on the Mac. Manual directory re-selection can use the browser's directory input where available. The phase also calls for an add-only import check in an isolated macOS Photos library using synthetic media. The [verification record](poc-results.md) tracks the separate iCloud.com readback and live Cloudflare checks. Application-layer encryption is deferred.

The local transport is a development-only, same-origin HTTP service bound to `127.0.0.1`. It uses a runtime-generated mock bearer credential representing the single local account `local-fixture`. The receiver defaults to an OS-assigned port. Use the URL printed by that process in a fresh isolated browser profile before entering credentials. A profile may already contain a service worker for a reused origin. Reuse a port only within that isolated test profile when testing restart. The server accepts only its bound loopback Host and exact Origin when present, exposes no CORS grants, and rejects reverse proxy or Cloudflare identity headers. Every API request authenticates, including status and the session descriptor. The browser holds the bearer in memory only. This local API has no media download, delete, update, or arbitrary-path route.

The browser scans only files the user selects. SHA-256 and length identify the selected bytes. Names and file timestamps are display hints. A repeat with unchanged bytes reuses the same healthy object, while changed bytes become a new immutable object. Keep individual committed upload records for separate observations. A reselected file must match an unfinished upload's full digest and size before sending missing chunks. Browser storage retains pending task metadata only. A missing file, wait for credentials, or failed transfer remains visible. Clearing browser site data can clear its local queue. It never removes Mac objects or implies the source is fully backed up.

## HTTP API

All routes use the `/api/local-v1` prefix, `Authorization: Bearer <mock-credential>`, and `Cache-Control: no-store` on responses. Requests and responses use JSON except raw chunk bodies, which use `application/octet-stream`. Only expected status codes and schemas advance an upload. Object and upload IDs are opaque UUIDs. Digests are 64 lowercase hexadecimal SHA-256 characters. All numbers are integral and within JavaScript's safe range.

| Operation | Input and successful response |
| --- | --- |
| `GET /session` | `200` with `{ownerId, publicKey}`. `ownerId` is `local-fixture`. `publicKey` is an unpadded base64url P-256 X9.63 public key. Verify the SHA-256 fingerprint of its raw bytes against the local operator's pin before accepting receipts. |
| `POST /uploads` | `{requestId, sha256, size}`. `requestId` is a client UUID. Returns `200` with the upload status. A repeated request ID with identical manifest returns the same upload. A mismatched manifest conflicts. The receiver may finish a distinct request immediately if a same-owner object is already independently verified and healthy. |
| `PUT /uploads/{uploadId}/chunks/{index}` | Raw bytes for the zero-based index. Return `200` with `{index}` after publishing bytes and committing the chunk record. Repeated identical bytes return the same ACK. Conflicting bytes never replace an accepted index. |
| `GET /uploads/{uploadId}` | `200` with the upload status scoped to the authenticated owner. |
| `POST /uploads/{uploadId}/commit` | Empty body. `200` with upload status and receipt after durable commit. Missing chunks or invalid full-file bytes leave the task unverified. Idempotent retry returns the same stored receipt. |

An upload status is `{uploadId, sha256, size, chunkSize, received, state, receipt?}`. `received` contains sorted unique chunk indexes. `state` is `RECEIVING`, `DURABLE`, or `FAILED_INTEGRITY`. `DURABLE` with no receipt means the server has committed storage but proof is still pending. The browser resumes using the current server status. Integrity failures are retained and require a new task after re-selection. Zero-length inputs and inputs above 512 MiB are rejected. Chunk size is 4 MiB except the final exact remainder. Bound concurrent work and memory independently of file length.

Error responses are JSON with a stable `{error}` code. Use `401` for missing or incorrect auth, `403` for invalid origin, `404` for unknown or inaccessible upload, `409` for conflicts or missing chunks, `413` for limits, `422` for invalid content or digest, `507` for insufficient space, and `500` or `503` for unexpected or retryable failures. Invalid input uses `400`. Errors, logs, and URLs contain no filenames, digests, or credentials. The PWA never caches API data in the service worker.

## Receipt format

`receipt` is `{payload, signature}`. Both fields use unpadded base64url. `payload` decodes to the exact UTF-8 JSON bytes signed by the Mac. Its fields are `{v, ownerId, uploadId, objectId, sha256, size, state}`, with `v: 1` and `state: "DURABLE"`. `signature` is the 64-byte raw P-256 ECDSA signature over those bytes with SHA-256. Verify the original bytes before interpreting the payload. Check version, owner, upload ID, digest, length, and state against the expected task and the pinned signing key. Persist the signed receipt with the upload so retry returns the same proof. A valid signature represents the receiver's durable commit, while subsequent on-disk integrity is checked independently.

## Cloudflare Access pilot transport

The [Access pilot](cloudflare-access-pilot.md) uses a separate loopback listener
mode and the `/api/access-v1` routes with the same upload payloads and receipts.
The edge handles CORS preflight. Actual API requests require the configured
public Host, exact Pages Origin, `X-Vault-Pilot: 1`, and a verified Access
application JWT for the configured human subject. `GET /access/login` requires
that JWT and redirects only to the configured Pages origin. Only the pilot's
475-byte synthetic PNG can be accepted. The pilot uses its own subject-bound
vault and receipt owner ID. Keep personal media on the local workflow until
the reviewed encrypted transport is available.

## Paired LAN transport

The [LAN upload mode](lan-signaling.md#paired-upload) uses the same operation
payloads, chunk sizes, durable ACKs and receipt format over WebRTC. Only
authenticated paired sessions can open an upload channel. An allowlisted
bridge uses a Unix socket in an account-private directory and supplies a
separate bearer for `/api/lan-v1`. It restricts all operations to one
configured `lan-<uuid>` owner. The PWA checks the pinned
signing key before transferring a source and checks the signed receipt before
marking it verified. Only the HTML, script and other public shell assets are
published to the HTTPS frontend. The Cloudflare upload API remains fixture-only.

## Persistence and Photos

Write bounded chunks to staging on the object volume. Synchronize bytes and directories around no-replace publication, then record the chunk before acknowledging it. Assemble in index order, independently verify length and SHA-256, durably publish without replacement, and commit the object and upload ledger rows before returning a signed receipt. If the process stops between file publication and SQLite commit, recover only an exact verified object. Expose missing or corrupt committed objects as errors. Retain failed records, never delete committed objects automatically, and keep local verification and export separate from the HTTP service.

Run a separate native importer only in an explicitly authorized isolated test account with synthetic media. Use the [verified Vault export](isolated-photos-import.md#import-a-verified-vault-export) as the input. The importer rechecks length and SHA-256 from the export manifest before submitting the staged file to PhotoKit. It journals the deduplicated object ID so another upload observation of the same original does not create another Photos asset. Prove `.addOnly` on actual macOS and record import results independently. An ambiguous PhotoKit side effect must be reconciled before a repeat. No Photos or iCloud result is inferred from the upload receipt.

## Regression evidence

- New input, unchanged re-selection with deduplication, same-name changed bytes, same-length edit, and local read-back all use synthetic fixtures.
- Interrupted uploads survive browser reload and receiver restart. Re-selected content must match. Lost ACKs, repeated commits, conflicts, missing bytes, verification failure, and storage failure cannot mark an incomplete task verified.
- Reject invalid credentials and proxy or cross-origin requests. API responses are neither cached nor accepted as successes solely because they return 2xx. A signature, fingerprint, or manifest mismatch must leave the task unverified.
- Record each platform check as `PASS`, `FAIL`, `BLOCKED`, or `NOT RUN`. CI and browser mocks do not provide real Photos or iCloud evidence.
