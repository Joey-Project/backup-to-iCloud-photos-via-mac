# Cloudflare Access pilot

This upload path accepts the single checked-in [synthetic PNG](../test/fixtures/photo-import-probe.png).
The Pages build offers that fixture directly. The Mac checks its length and
SHA-256 before creating an upload and checks the bytes again before acknowledging
the chunk. Keep application-layer encryption and real media for a later phase.

## Mac receiver

Build `VaultReceiver` with Swift 6.2 or later as described in the
[local setup](../README.md#local-pwa-and-mac-receiver).
Set these values in the receiver's local environment and use `VaultReceiver serve-access`.

| Variable | Value |
| --- | --- |
| `VAULT_ROOT` | Absolute path to a private local storage directory. |
| `VAULT_PORT` | Fixed loopback port for the Tunnel origin. |
| `VAULT_ACCESS_TEAM_DOMAIN` | The team's `example.cloudflareaccess.com` hostname. |
| `VAULT_ACCESS_AUDIENCE` | Application Audience (AUD) Tag from the API Access application. |
| `VAULT_ACCESS_SUBJECT` | The pilot user's UUID from Access authentication logs or the signed token's `sub` claim. |
| `VAULT_ACCESS_API_HOST` | The API hostname, for example `photos-api.example.com`. |
| `VAULT_ACCESS_WEB_ORIGIN` | The Pages HTTPS origin, for example `https://photos.example.com`. |

The receiver expects a human Access application token signed with RS256 and
checks the configured issuer, audience, time limits, and subject. The authenticated
subject can upload the pilot fixture and check its state in its own vault. The
issuer, AUD, and subject determine that vault's directory below `VAULT_ROOT`.
Keep this directory and its signing key together when moving the receiver.
`serve-access` requires all settings and rejects a configured `VAULT_MOCK_TOKEN`.
Keep the printed `PUBLIC_KEY_SHA256` for browser pairing.

For first-time enrollment, sign in to an existing app or App Launcher for the
same Access team and read the **User ID** from [Access authentication logs][logs].
For a new team without a login entry point, prepare the protected API route from
the dashboard steps below and target an unused loopback port reserved for the
pilot. Sign in at the API hostname to populate the log, then start `serve-access`
on that port using the recorded user UUID. Expect an origin error after sign-in
until the pilot receiver is listening.

## Pages and Cloudflare dashboard

1. Use an exact PWA hostname on Pages and a distinct API hostname under the same
   site. Build the PWA from `web/` with `npm ci` and `npm run build`. Publish
   `web/dist` with the Pages origin as `VITE_VAULT_ACCESS_WEB_ORIGIN` and the
   API HTTPS origin as `VITE_VAULT_ACCESS_API_ORIGIN`. The pilot checks its
   deployed frontend origin before use. The build only needs these public URLs.
2. Protect the entire API hostname with a self-hosted Access application. Allow
   the pilot user by email or an equivalent narrow policy and use RS256.
   See [Access applications][access] and [JWT validation][jwt].
3. In the Access application's CORS settings, let Access answer preflight at
   the edge. Allow the exact Pages HTTPS origin with credentials, the `GET`,
   `POST`, and `PUT` methods, and the `Content-Type` and `X-Vault-Pilot` headers.
   Keep **Bypass OPTIONS requests to origin** off. See [Access CORS][cors].
4. Add an API-host cache rule with **Bypass cache**. The receiver also sends
   `Cache-Control: private, no-store`. See [Cache Rules][cache].
5. Once the pilot receiver is running, add a published application route to the
   selected Tunnel. Map the API hostname to `http://127.0.0.1:<VAULT_PORT>`,
   preserve the public Host header, and enable **Protect with Access** for the
   same team and AUD. A shared Tunnel works when its connectors can reach this
   receiver. Keep onboarding tokens in the connector's local secret storage.
   See [Tunnel routes][routes] and [origin settings][origin].

The connector, Tunnel route, and DNS target are deployment settings. When moving
to a new computer, stop the old receiver, copy the complete vault directory,
and start the new receiver with the same issuer, AUD, and subject. Confirm its
signing-key fingerprint before routing uploads to it. To switch Tunnels, move
the API hostname's published route and DNS target to the new Tunnel. Keeping the
API hostname and Access application preserves the PWA origin, issuer, and AUD
configuration across the cutover. Confirm the new route and remove the
superseded API route if applicable.

## Acceptance

In the PWA, open the Access sign-in link, return to the configured Pages origin,
and connect with the Mac signing-key fingerprint. Run the synthetic upload and
wait for a verified receipt. Confirm that an unauthenticated request and a Pages
preview cannot upload, that a signed-in request from the intended origin can,
and that API responses are uncached. Stop the receiver and run
`VaultReceiver export-access <upload-id> <new-output-path>` with the same receiver
environment. Compare the result with the checked-in fixture using `cmp`.
Record live Cloudflare and mobile browser results separately from local tests.

[access]: https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/self-hosted-public-app/
[jwt]: https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/validating-json/
[logs]: https://developers.cloudflare.com/cloudflare-one/insights/logs/dashboard-logs/access-authentication-logs/
[cors]: https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/cors/
[cache]: https://developers.cloudflare.com/cache/how-to/cache-rules/create-dashboard/
[routes]: https://developers.cloudflare.com/cloudflare-one/networks/routes/add-routes/#add-a-published-application-route
[origin]: https://developers.cloudflare.com/tunnel/reference/origin-parameters/#access-settings
