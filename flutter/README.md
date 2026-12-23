# Codex WebUI · Flutter client

Native Flutter controls for the HTTP and WebSocket endpoints in the parent repository. The server still runs Codex, owns project membership and stores the original threads. This is a first client, not a complete port. The existing browser remains available.

## Run

Use a compatible Codex CLI and start the server as described in the root README. Use Flutter 3.47.1 or a compatible SDK. Run from this directory:

```sh
flutter pub get
flutter run -d macos --dart-define=WEBUI_URL=http://127.0.0.1:8899
```

Use `flutter devices` to select an iOS simulator, or `flutter run -d windows` on Windows. `WEBUI_URL` only prefills the address; never pass a password there. For remote servers enter the HTTPS origin and WebUI password in the app. HTTP is only accepted for loopback. On a physical phone localhost refers to the phone, not your server. WebUI credentials are not saved to disk by the client. An upstream Access challenge requires a separate authorization flow that is not yet implemented. Do not disable authentication to make it work.

## Current scope

- Drawer or persistent sidebar, on-demand history, older pages, existing projects and standalone chats. Search filters loaded sessions. Drafts live in memory, per thread.
- Text turns, streaming, steering, scoped stop, compact, model and effort, per-thread access selection and basic approvals. Full access requires explicit confirmation and removes sandbox and approval restrictions. A running turn cannot be upgraded to full access in place.
- Attachment upload as WebUI file references, basic Markdown, local image previews, read receipts, error state, resizable read-only Subagents panel. Child detail is a snapshot; refresh it manually.
- No terminal, file browser, diff review, speech input, push notifications, persistent offline cache or full settings parity yet. Windows/Android runners are included but not validated here. iOS device installation requires signing.

## Verify

```sh
flutter analyze
flutter test
flutter build ios --simulator --debug
flutter build macos --debug
```

Keep tests independent of user data. Use an isolated WebUI, disposable HOME and CODEX_HOME, and an offline model endpoint for manual smoke tests. Verify that browsing does not resume a thread, that child navigation leaves the parent draft intact, and that reconnecting after stop shows one interrupted turn with no duplicate input. Never use real conversations or gateway credentials as fixtures.
