# Codex WebUI · Flutter

This directory contains a native Flutter client for the HTTP and WebSocket server in the parent repository. It uses the **original project and thread IDs**. It does not run Codex on the phone or duplicate its conversation store. The web client can stay online at the same time.

## Connect

1. Start the parent WebUI using a compatible Codex App Server. When connecting remotely, use a trusted HTTPS origin, not the raw App Server. Only loopback addresses accept HTTP. On an actual phone localhost is the phone.
2. Open **Codex WebUI**, enter the origin without a path, and provide the WebUI password if required. A server that still needs password setup shows a separate confirmation field.
3. If Cloudflare Access challenges the request, complete the existing site's sign-in in the dedicated authorization window. Check the site and any identity-provider host before continuing. No Cloudflare API key, machine credential, tunnel configuration, or shared service token belongs on a client. The WebUI password is never posted to the identity provider.
4. On return to the exact origin and `/api/auth/status`, the client obtains its own application authorization through the platform web cookie store, then verifies application login separately. The native client uses the original origin for JSON, attachments, images, events, `/ws` and `/terminal`. The preview browser is not the sign-in UI. An expired Access session reopens the interactive flow; a valid browser session may finish without another prompt. This is **not** a Managed OAuth refresh-token grant. Identity providers that forbid embedded login may not work. Never weaken an Access policy as a workaround.
5. Device session storage uses the OS secure store where available. The last origin and UI preferences use platform preferences. Disconnect is separate from signing the host out of Codex. If a network failure leaves a write unconfirmed, inspect the conversation before resending. The app does not replay writes on reconnect.

## Reading history and desktop handoff

The app keeps a bounded, encrypted reading copy for each saved WebUI origin. Reopening a chat paints the local copy while a network refresh runs. During an outage you can browse previously opened text histories without sending or acknowledging anything. An offline copy is not a backup: it contains up to 120 loaded turns per chat within a size budget and 500 recent chat summaries, with a 32 MiB per-origin cache limit. Attachments, tool payloads, approval state and unsent drafts are not archived. Removing the account clears the key and its local cache. The OS can reclaim cache storage. An unavailable secure vault disables caching rather than falling back to plaintext.

The phone follows verified native settings on existing threads. Desktop Full Access still requires explicit confirmation for that conversation and workspace before remote use. An external writer may accept a confirmed plain-text queue request for a future turn; a queue acknowledgement is not execution or Steer. Only the active owner can steer or interrupt. After a completed turn the bridge checks for pending work before dropping its own subscription.

## Composer attachments

Use **+** to choose photos or files, or take a photo on mobile. Preview or remove an item above the editable text before sending. Each draft accepts up to 8 items totaling 25 MiB. JPEG, PNG, GIF and WebP uploads are sent as native `localImage` input, including image-only messages. Other files use the host’s existing file-reference convention. Update the server together with the clients: a text-only server cannot send native images. A failed send keeps the draft; if the outcome is uncertain, check the thread before retrying.

## Saved connections

On launch, the app tries the last successful WebUI origin and restores its selected thread. Select **Switch account** beside Settings or in the Settings toolbar to change connections without logging the server out. Use **Add account** for a new origin. The list is sorted by last successful use. Cancel while connecting to stop automatic entry and select another connection. Removing or disconnecting an account removes its local sign-in data; it does not delete remote threads.

- The WebUI is a **single-user service**. A saved account is one server origin (scheme, host and port), not another model-provider login or a parallel identity at one address. The login window can use the identity provider’s normal SSO policy.
- An existing WebUI session and the application’s unexpired Access grant are tried before interactive sign-in. **Remember password** is optional, HTTPS-only and off by default. It stores a successfully verified WebUI password in OS secure storage, never in preferences. If rejected, the saved password is cleared instead of repeatedly retrying. Use the account menu to forget it. Cloudflare challenges still require the owner when the policy demands it.
- Drafts remain in memory across account switches. Switching away closes the client connection (including a terminal, with a warning), not the running Codex task. Each server has its own selected thread and collapsed projects. A fresh process does not restore unsent drafts.

## Run and verify

```sh
flutter pub get
flutter analyze
flutter test
flutter devices
flutter run -d macos --dart-define=WEBUI_URL=http://127.0.0.1:8899
flutter build ios --simulator --debug
```

For iPhone, select your developer team locally in Xcode and run a signed build. Do not commit signing material or team identifiers. Windows requires Flutter's Windows toolchain, WebView2 and the plugin build prerequisites; run `flutter build windows` on Windows. `WEBUI_URL` only sets the initial origin and must not contain credentials. The test suite uses disposable HTTP/WebSocket streams, test-only TLS certificates (OpenSSL), and synthetic threads. Do not point mutation tests at personal sessions.

## Server contract

A single-user server and its reverse proxy must enforce authentication **before** upgrades or API dispatch. Do not expose raw PTYs or the Codex App Server. Terminal gives the authenticated operator real shell access. Review writes require a server-side recorded diff and an eligible Git workspace. File roots, policy profiles, access to account identity, and mutation methods depend on the host allowlist. The client must report restrictions, never silently remove them. See [PARITY.md](PARITY.md) for coverage and limits.
