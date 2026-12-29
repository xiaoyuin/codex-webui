# Browser → Flutter acceptance map

Baseline: the repository's `public/app.js`, `public/index.html`, `public/style.css`, `public/rendering.js` and server contracts. A build is not evidence of feature parity. Exercise UI tests with synthetic sessions and a live smoke test on an isolated host. Track private deployment settings outside this repository.

| Browser surface | Native implementation | Acceptance path |
| --- | --- | --- |
| Login, first password setup, Access challenge | `main.dart`, `access.dart`, `bridge.dart` | Verify exact app origin after login, independent application session, cancel and expiration. `access_test.dart`, `access_tls_test.dart` use synthetic credentials. A real identity check is separate. |
| Saved connections | `connections.dart`, `main.dart`, `access.dart` | Start from a legacy address, cancel a delayed connection, switch A → B → A, restart, restore the correct thread, and exercise bad password and expired Access separately. Test cases: `login_flow_test.dart`, `connections_test.dart`, `access_tls_test.dart`. |
| Cached reading and scrolling | `reading_history.dart`, `history_cache.dart`, `transcript/reading_anchor.dart` | Reopen offline after a cold start, switch chats and accounts, delete cached chats, then reconnect without resending or acknowledging cached content. Hold a line steady during streaming, layout changes and history refresh, and resume following only at bottom. |
| Desktop owner | `session.dart`, `workspace.dart`, `../native.mjs` | Check inherited settings, explicit Full confirmation, next-turn queue receipt vs. real Steer, and prompt release when no active work remains. |
| Connection and reconnect | `bridge.dart`, `session.dart` | `/ws`, `/api/events`, `/api/rpc`, `/api/codex/respond`. Block WS in isolation and confirm only one submission. Reopen original ID; no automatic mutation replay. |
| Sidebar, projects, independent threads, search | `workspace.dart`, `session.dart` | Select and collapse a project, check the standalone list, search beyond page one, check archived read-only behavior, require confirmation before deletion. |
| Composer and project picker | `workspace.dart`, `commands.dart` | Test small phone, keyboard, desktop, `@` references, slash menu, project creation and choice, draft isolation, paste text, upload and drop files. Plan is a composer mode, not a claim of a new server protocol. |
| Attachments | `composer_attachments.dart`, `workspace.dart`, `session.dart`, `upload_reference.dart` | Select photos, camera or files from the upward menu. Check thumbnails above text, zoom, removal, limits, draft isolation and retry. Verify image-only and mixed input at the provider boundary and again after reopening the conversation. Do not put host paths in editable text. |
| Turn lifecycle | `session.dart`, `live_items.dart` | Receive ordered events and recover missed snapshots, keep failures in history, scope interrupt/steer to the writable turn. Compact without synthetic user turns and read through the compact boundary. |
| Model, effort, access, approvals | `session.dart`, `workspace.dart`, `commands.dart` | Inherit until explicitly changed. Per-thread confirmation before full access. Require a pending current-thread request and explicit decision. Named profiles may be unavailable on the server. |
| Transcript, activity and images | `transcript.dart`, `transcript/`, `file_actions.dart` | Compare user bubbles, streamed Markdown, code, tables, math, command and file activity, scoped images, image zoom, quoting, error states and file references. |
| Conversation detail | `transcript/activity.dart`, `work_status.dart` | Compact, standard (default), detailed. Preserve manual disclosure across streamed snapshots. Never auto-open tool output, imply completion while generating, or hide failures/approval requests. Respect reduced motion. |
| Diagrams and video | `diagram.dart`, `video_preview.dart`, `../public/transcript-media.js` | Render Mermaid and classic flowchart fences locally; retain code fallback and zoom. Tap before loading videos. Project downloads keep the authenticated root check and a 100 MiB preview cap. Direct HTTPS playback depends on codec and origin support. No server route or raw file access added. |
| Summary and Subagents | `workspace.dart`, `transcript/` | Child directory and per-turn entries lead to the same read-only panel. Back keeps parent draft and scroll. No child send, stop, approval or read receipt. |
| Launcher and resizable panels | `workspace.dart` | Ctrl/Cmd+J toggles, Ctrl/Cmd+K starts a chat, Esc dismisses overlays before stopping; drag and double-click the resize handle. |
| Review | `files_review.dart`, `files_review/diff.dart` | Inspect per-turn changes, review modes, server-validated undo/reapply, stale acknowledgment and unavailable states. |
| Files | `files_review/tree.dart`, `file_actions.dart` | Expand a workspace, preview a file, export via platform picker/share sheet. No arbitrary device path selected by server. |
| Terminal | `terminal_pane.dart` | Resize, input, ANSI output, control keys, reconnect without replay. Must be authorized on the server. |
| Browser | `browser_pane.dart` | URL validation, back/forward, reload and external opening. Never pass the chat authorization headers to preview sites. |
| Settings and account | `preferences.dart`, `preferences/`, `labels.dart` | Phone opens categories, filter and navigate, change language, theme, font, shortcuts, task notifications. Account identity may be local-only. Distinguish disconnect and host logout. |
| Completion notifications | `alerts.dart` | Successful background completions only. Requires OS permission and a running client receiving events. No remote push service. |

## Verification boundaries

- The mobile workflow was exercised on an iOS simulator using an isolated WebUI and a real Codex App Server with no external model response. The live Access sign-in page was checked separately. End-to-end identity verification requires the operator, not an automated test account.
- iOS and macOS builds are distinct from Windows/Android validation. Do not infer a device installation from a simulator screenshot or a signed build.
- Dictation uses the system keyboard; the browser's native-only MCP status action is not a separate MCP control service. Host restrictions (for example, local-only account data, missing worktrees and unsupported permission profiles) are not bypassed.
- Inventory checks establish correspondence, not pixel-level equivalence. Report unsupported gestures, missing translations, untested platforms and live service restrictions separately.
