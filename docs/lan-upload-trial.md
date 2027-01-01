# Paired LAN upload trial

Use an isolated Vault root and generated media for the first run. The Mac and
phone must be on a LAN that lets them reach each other. Normal internet access
can stay on. The phone opens the PWA in Chrome over HTTPS. The Mac needs a
reachable Bonjour `.local` hostname, a private interface address, and permission
for the peer to listen on the LAN. A wired Mac can use the same path if the
phone's Wi-Fi can reach it.

## Build and start the Mac services

From the repository root, build the receiver and the LAN PWA. Serve `web/dist`
at an approved HTTPS origin. Set `app_origin` to the exact URL origin without a
trailing slash. Use a fresh browser profile or a dedicated origin for the trial.

```sh
swift build --package-path services/mac
npm --prefix web ci
VITE_VAULT_TRANSPORT=lan npm --prefix web run build

trial="$(mktemp -d /private/tmp/pv-lan.XXXXXXXX)"
python3 -m venv "$trial/venv"
"$trial/venv/bin/python" -m pip install -r tools/lan-signaling-pilot/requirements.txt
"$trial/venv/bin/python" tools/lan-signaling-pilot/peer.py --generate-key "$trial/pairing.key"
owner="lan-$(uuidgen | tr '[:upper:]' '[:lower:]')"
(umask 077; openssl rand -hex 32 | tr -d '\n' > "$trial/receiver.token")
```

Run `VaultReceiver` in the first terminal. Keep the same owner ID and Vault root
on restart. Record the printed `PUBLIC_KEY_SHA256` pin to verify pairing on the
phone. The receiver and peer run as the same Mac account. Their Unix socket
lives inside the private trial directory. Use a short absolute socket path.
If a previous run leaves a socket entry behind, use a fresh socket filename
in both commands and keep the same Vault root and owner ID.

```sh
services/mac/.build/debug/VaultReceiver serve-lan \
  --owner-id "$owner" --data-root "$trial/vault" \
  --socket "$trial/receiver.sock" --token-file "$trial/receiver.token"
```

Run the signaling peer in a second terminal using the same `trial` path. Set
`mac_lan_ip` to the Mac's private IPv4 address and `mac_bonjour` to its lowercase
`.local` hostname. Keep the listener on the private interface. Use an approved
HTTPS origin for `app_origin`.

```sh
"$trial/venv/bin/python" tools/lan-signaling-pilot/peer.py \
  --bind "$mac_lan_ip" --relay-host "$mac_bonjour" --port 8765 \
  --app-origin "$app_origin" --key-file "$trial/pairing.key" \
  --receiver-socket "$trial/receiver.sock" --receiver-token-file "$trial/receiver.token"
```

## Pair and check Android Chrome

1. Open the HTTPS PWA in Chrome with the phone on the same reachable LAN.
   Enter the `.local` hostname, port `8765`, the contents of `pairing.key`
   and the receipt fingerprint. Transfer the pairing key privately to the
   phone. Use only the key approved for that Vault. Keep both credential files
   out of builds, issue reports, URLs and shared logs.
2. Tap **Connect** and complete any browser prompts for local network access
   or the signaling tab. If the browser blocks the connection, reopen the PWA
   from a regular Chrome tab, check its site permissions and tap **Connect**.
   [Chrome local network access](https://developer.chrome.com/docs/modern-web-guidance/guides/security/local-network-access).
3. Select a synthetic photo. Wait for **Durable receipt verified**. Select it
   again, then select a changed version or a new photo. The unchanged bytes
   should reuse the stored object, and changed bytes should create a new object.
4. While transferring a synthetic file larger than 4 MiB, interrupt the LAN
   connection briefly, then reconnect to the same LAN. Keep Chrome in the
   foreground and allow the queue to resume. Use **Connect** again if Chrome
   requires a tap. After a reload, use **Reselect** with the matching source.
5. Record an upload ID shown in Chrome. Stop the services before offline
   export. Export to a path that does not exist, then compare the bytes with
   the selected fixture. The JSON reports the backed-up upload and object IDs,
   size and digest.

```sh
services/mac/.build/debug/VaultReceiver export-lan \
  --owner-id "$owner" --data-root "$trial/vault" \
  "$upload_id" "$trial/recovered-original" --json
cmp "$original_fixture" "$trial/recovered-original"
```

## Automated check

The automated test serves the LAN build from scoped test HTTPS on loopback and
uses a temporary muted desktop Chrome profile with the real peer and Swift
receiver. It checks pin rejection, recovery after a dropped data channel and
original read-back. Physical Android acceptance is separate.

```sh
VAULT_LAN_WEB_ROOT="$PWD/web/dist" \
VAULT_RECEIVER_BIN="$PWD/services/mac/.build/debug/VaultReceiver" \
LAN_PILOT_PYTHON="$trial/venv/bin/python" \
CHROME_BINARY="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
node --test test/lan-upload.node-test.mjs
```
