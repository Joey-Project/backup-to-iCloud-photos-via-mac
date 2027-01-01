# LAN-first backup design

An installed PWA should be able to back up to a paired Mac on the same reachable
LAN while the WAN is down. The PWA loads over HTTPS and precaches its application
shell. The Mac advertises its normal Bonjour hostname. Pairing records the
explicit `.local` host and port, so the browser does not have to enumerate
devices or use public DNS to find the Mac. LAN signaling and the photo transfer
use separate channels.

## Pairing and connection

1. Pair while the HTTPS PWA is reachable. Verify the Mac out of band and record
   its signaling endpoint and device credential. After pairing, the installed
   PWA can use the cached shell and reconnect to the recorded endpoint.
2. Try to connect automatically when the paired PWA starts or becomes active
   again. If Safari blocks opening the signaling window without user activation,
   offer a single **Connect** action that opens it in the click handler. A
   transient WebRTC interruption can recover while the existing peer is alive.
   If it cannot recover, make a bounded new attempt and surface the same action
   when the browser requires it.
3. Open the Mac's top-level `.local` HTTP page. It forwards opaque, authenticated
   and encrypted WebRTC offers and answers between the HTTPS PWA and the Mac.
   Validate the exact origin and window for each `postMessage`. Treat the HTTP
   page and LAN as untrusted. Keep the pairing credential, photos, API tokens
   and application data out of the page. The HTTPS PWA remains the UI for
   pairing, connection status and file selection. Close the helper once it
   returns the answer.
4. WebRTC carries the encrypted DataChannel directly to the Mac. The LAN path
   configures no STUN or TURN server. If the Mac or LAN is unavailable, preserve
   pending work. The Cloudflare Access pilot retains its synthetic-only scope.

## Synthetic signaling pilot

The pilot in [`tools/lan-signaling-pilot`](../tools/lan-signaling-pilot/) runs
beside the existing receiver. It accepts only the fixed 22-byte probe on a
DataChannel and echoes it. It has an independent `.local` HTTP listener, no
vault storage or Photos access, and no route from Cloudflare. The pilot is a
standalone test PWA and is not part of the build published for the vault.

The operator provisions a random 32-byte pilot key out of band. The PWA imports
it into Web Crypto, stores the endpoint and non-extractable derived keys in
IndexedDB, and precaches only its public shell. The bridge handles ciphertext
and short-lived server-issued challenges. Pairing keys stay out of URLs, cached
responses and logs. A challenge binds each offer to a fresh server
session and is consumed once after authentication. The authenticated answer
must match both the offer session and the challenge. Restarting the pilot
invalidates issued challenges. The two directions use independently derived
AES-256-GCM keys via HKDF-SHA256; the WebRTC implementation handles DTLS.
The HTTP helper still exposes connection timing and must be allowed to open as
a top-level window. Test a network-modified helper and verify that it cannot
authenticate a session or receive application data.

### Run in an isolated test environment

Use a distinct test HTTPS origin for the static `tools/lan-signaling-pilot/client/`
directory. It must be trusted by the test browser. The LAN relay itself uses
HTTP and does not require a certificate. Use new temporary pairing material for
each test environment. Run the Mac peer from the repository root:

```sh
pilot_dir="$(mktemp -d)"
python3 -m venv "$pilot_dir/venv"
"$pilot_dir/venv/bin/python" -m pip install -r tools/lan-signaling-pilot/requirements.txt
"$pilot_dir/venv/bin/python" tools/lan-signaling-pilot/peer.py --generate-key "$pilot_dir/pairing.key"
"$pilot_dir/venv/bin/python" tools/lan-signaling-pilot/peer.py \
  --bind "$pilot_lan_ip" --relay-host "$pilot_relay_host" --port 8765 \
  --app-origin "$pilot_https_origin" --key-file "$pilot_dir/pairing.key"
```

Set `pilot_lan_ip` to the Mac's private interface address, `pilot_relay_host`
to its Bonjour `.local` hostname, and `pilot_https_origin` to the dedicated
HTTPS origin. In the pilot app, enter the relay hostname and port and the
generated key using a trusted local channel. Stop the listener and discard
the temporary key when testing is complete. Production enrollment and WebRTC
photo upload are subsequent work.

Run the focused tests with the same dependencies. The Python suite uses a
loopback listener and synthetic WebRTC peers. The Node suite checks browser
connection behavior and that browser and Mac envelopes interoperate.

```sh
"$pilot_dir/venv/bin/python" -m unittest discover -s tools/lan-signaling-pilot -p test_peer.py
LAN_PILOT_PYTHON="$pilot_dir/venv/bin/python" node --test tools/lan-signaling-pilot/*.test.mjs
```

## Backup integration after signaling acceptance

Keep file selection and incremental rescans explicit. A restart or transport
interruption retains the upload queue. When the foreground PWA reconnects and
still has the matching source bytes, fetch the Mac's durable progress and
automatically continue missing chunks. When a fresh browser grant or source
selection is required, offer a **Resume** action and match the selected bytes
before continuing. A received DataChannel message never counts as a durable
chunk acknowledgment. Keep no-replace publication, full-file verification and
Mac receipt verification as defined in the [upload contract](upload-contract.md).

## Acceptance and review

- Verify a successful encrypted offer and answer and the exact synthetic echo.
  Verify rejection of altered packets, expired or replayed challenges, wrong
  origins and unrelated windows. Inspect the HTTP bridge, browser storage,
  cache and logs for leaked secrets or SDP.
- Check automatic and manual connection paths. Interrupt a session, test
  recovery, and confirm that failed or superseded attempts release resources
  and leave a usable manual recovery action.
- On an actual iPhone XS, install the pilot on the Home Screen and pair while
  online. Leave Wi-Fi connected, disconnect WAN access and prevent cellular
  fallback. Terminate and reopen the installed PWA, verify the cached shell,
  and record whether connection was automatic or required a click. Confirm
  that the Mac received the probe through WebRTC. Repeat after reconnecting.
- Keep the results of the earlier iOS 27.2 Simulator experiment distinct from
  the installed iPhone test. The earlier Safari-tab experiment exchanged
  authenticated plaintext signaling and received the 22-byte echo. The
  Home Screen experiment verified only the two-way window message path.

The encrypted pilot was exercised in an iOS 27.2 Simulator Safari tab with a
locally trusted test frontend. The default attempt fell back to the Connect
button, and one click completed the encrypted offer and answer and the synthetic
echo. Mac telemetry confirmed both steps. This run kept the WAN up and the app
in a Safari tab. The installed iPhone XS offline check remains open.

Use this acceptance list and the [repository review rules](../AGENTS.md) for
`@codex review`. Review the signaling pilot before attaching the real upload
queue. Separately verify automatic resume, fallback when source access is lost,
and unchanged original bytes on the Mac for that next delivery.
