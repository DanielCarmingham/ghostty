# Native tmux -CC (Control Mode) Integration

**Status:** Design
**Date:** 2026-04-19
**Scope:** v1 — transparent per-attach session mirroring (one session per `tmux -CC attach` invocation, N sessions concurrently supported) with full layout mirroring and multi-client size arbitration.

---

## Goal

When a user types `tmux -CC attach` in a Ghostty surface, Ghostty transforms the tmux server's session state into native Ghostty windows/tabs/splits, and Ghostty's own creation/resize/close actions drive the underlying tmux server. Multiple Ghostty clients can attach to the same tmux session concurrently; the focused client wins pane sizing, with oversized viewers rendering crosshatch fill in the out-of-bounds region.

## Non-Goals

- Embedding tmux inside Ghostty as a library. Ghostty always talks to a real external `tmux` process via the documented `-CC` control protocol.
- Supporting non-tmux multiplexers (screen, Zellij) under the same abstraction.
- Auto-discovering and attaching all sessions on a server (deferred to v2).
- Replacing tmux's copy-mode with a Ghostty-native one.
- Ghostty-originated session creation UI outside the `new_window` → `new-session` mapping.

## Current State (What Exists)

Ghostty already has substantial scaffolding for tmux control mode:

- `src/terminal/tmux/control.zig` — full DCS-1000p protocol parser.
- `src/terminal/tmux/viewer.zig` — ~2,300-line state machine walking the full attach lifecycle (`startup_block → startup_session → command_queue → syncLayouts → pane_history → pane_visible → pane_state → ready`). Each `Viewer.Pane` already owns its own `Terminal` state machine.
- `src/terminal/tmux/layout.zig` — layout string parser.
- `src/terminal/dcs.zig:54` — DCS hook recognizes `\x1bP1000p` and emits `.tmux = .enter`.
- `src/termio/stream_handler.zig:74` — `tmux_viewer: ?*terminal.tmux.Viewer` on the StreamHandler; DCS commands already create/destroy the Viewer and feed it notifications.
- `src/termio/stream_handler.zig:446` — `// TODO` at the `.windows` Viewer event. **This is the primary integration seam** — where Ghostty needs to actually create tabs/splits.
- Build flag: `terminal.options.tmux_control_mode` (synthesized from `oniguruma` in `src/terminal/build_options.zig:46`). The dependency is real — `src/terminal/tmux/control.zig` uses Oniguruma regex for parsing tmux control protocol messages. We keep the existing coupling.

Everything protocol-level works. The missing pieces are: GUI spawning on layout events, a Termio backend that sources bytes from the Session instead of a PTY, multi-client size arbitration with crosshatch rendering, a status-view render mode on the controller Surface, and the bidirectional command-translation layer for Ghostty actions.

## Key Architectural Decisions

### 1. Trigger — transparent DCS recognition

When the user types `tmux -CC attach` in an ordinary surface, the DCS `\x1bP1000p` handshake triggers the integration. No explicit Ghostty action, no config required beyond the feature being enabled. Matches how the existing `Viewer` scaffolding is already oriented.

### 2. Entity mapping — full mirror

- tmux session → Ghostty window
- tmux window → Ghostty tab
- tmux pane → Ghostty split

Each `tmux -CC attach` invocation corresponds to exactly one tmux session and produces one Ghostty window. Attaching multiple sessions is done by running multiple attach commands. The architecture supports N concurrent sessions simultaneously.

### 3. Controller architecture — dedicated Session + visible status surface

A `tmux.Session` object owns one attached client connection, registered in `App.tmux_sessions`. The original Surface `S` where `tmux -CC attach` was typed retains its PTY (holding `tmux -CC attach` as its subprocess) and continues to exist as a Surface — its render mode flips to `.tmux_status`, replacing the terminal grid with an informational status panel (tmux socket path, session name, window/pane count, Detach/Kill/Logs buttons). This preserves the Surface↔Terminal↔PTY ownership invariant and gives the user a tangible artifact to close or inspect. A "hide status surface" (revealable-on-demand) variant can be added later if the always-visible surface proves intrusive.

Pane-view Surfaces are created by the Session and bound to a new `.tmux` Termio backend variant that has no PTY of its own.

### 4. Close semantics — non-destructive by default

- `close_window` (on a session's Ghostty window) → `detach-client`. Session persists on the tmux server.
- `close_tab` / `close_surface` → no-op with a hint notification ("use `exit` / Ctrl-D to close the shell; use Kill Pane to force-kill").
- New default-unbound actions for explicit destruction: `kill_tmux_pane` / `kill_tmux_window` / `kill_tmux_session` (available from command palette / menu).
- Closing the controller status surface `S` → kills the `tmux -CC attach` subprocess → implicit detach.

### 5. Multi-client size arbitration

Each `Session` sends `refresh-client -C <cols>x<rows>` to tmux:
- On initial attach.
- On Ghostty window resize *if* this session currently holds the focus claim.
- On focus claim (triggered by **click-in-pane**, not OS-level window focus — avoids alt-tab churn).

On attach, the Session issues `set-option -t <session> window-size latest` so that tmux honors the last-active client's size. (`window-size` is a session-scoped option, not server-wide, so the blast radius is bounded to sessions a Ghostty client touched.) If the user has manually set a different `window-size` mode, we log and leave it alone; crosshatch behavior will degrade.

Each pane-view Surface tracks two sizes:
- **Natural size** — Ghostty's local cell dimensions.
- **Authoritative size** — the tmux pane's actual grid, updated from `%layout-change`.

When `auth < natural`, the tmux region occupies the top-left `auth_cols × auth_rows` cells of the Surface and the L-shaped remainder renders a crosshatch fill via a new renderer primitive `drawCrosshatch(rect, color)`. When `auth > natural` (viewer smaller than authoritative), cells that fall outside the natural region are simply truncated — the tmux state is correct internally and realigns on refocus.

### 6. Ghostty → tmux command mapping

| Ghostty action | tmux effect |
|---|---|
| `new_split: up/down/left/right` | `split-window -h/-v [-b]` in current pane |
| `new_tab` | `new-window` in current session |
| `new_window` | Session emits `new-session -d -s <new>` on the current controller, then `App.tmuxSpawnController(name)` launches a second `tmux -CC attach -t <new>` subprocess in a fresh Surface; its DCS handshake creates a second `Session` via the normal attach flow |
| `resize_split` | `resize-pane -L/-R/-U/-D N` |
| `goto_tab N` | `select-window -t N` |
| `goto_split` (directional) | `select-pane -L/-R/-U/-D` |
| `zoom_split` | `resize-pane -Z` |
| `equalize_splits` | `select-layout tiled` / `even-horizontal` / `even-vertical` |
| `move_tab_left/right` | `swap-window -t ±1` |
| `close_window` | `detach-client` |
| `close_tab` / `close_surface` | no-op + hint notification |
| `kill_tmux_pane` / `_window` / `_session` | `kill-pane` / `kill-window` / `kill-session` |

### 7. Scrollback — seed from tmux history on attach

On attach, for each pane the Session issues `capture-pane -p -e -N -S -<history-limit>` (the `Viewer` already has a `pane_history` state for this). Captured output replays into the pane Surface's `Terminal`, then live `%output` picks up at a watermark to avoid double-printing. This preserves tmux's core "attach and see your history" value proposition. Ghostty's native scroll (trackpad, wheel, PgUp) scrolls its local buffer; tmux copy-mode remains reachable via the tmux prefix and stays inside tmux's model.

### 8. Performance / compatibility

-CC mode has inherent cost vs. character-mode tmux on the input hot path: `send-keys` goes through tmux's command parser, and hex encoding doubles on-wire byte count. For typing this is negligible; for multi-megabyte pastes it's 2–4× slower than raw-byte streaming. The `load-buffer <path>` + `paste-buffer` escape hatch is available if this becomes a measured bottleneck; v1 uses chunked `send-keys -H`. Output side is effectively parity with character-mode (small escape/framing overhead only).

TUIs work the same as in character-mode — all VT sequences flow through `%output` unchanged. Image support (Kitty graphics, Sixel, OSC 1337) bottoms out in tmux's DCS/APC passthrough story, which is orthogonal to -CC mode (character-mode tmux has the same constraints).

## Components

### New Types

#### `terminal.tmux.Session` (new file: `src/terminal/tmux/session.zig`)

Owns one tmux -CC client connection. Lifetime: from DCS `\x1bP1000p` entry to `%exit`.

Responsibilities:
- Holds the controller PTY (shared with the controller Surface).
- Owns the `tmux.Viewer` (reassigned from `stream_handler` on attach).
- Maintains `pane_id → *PaneSurface` and `window_id → *Tab` maps.
- Dispatches `Viewer` output events (`.windows`, `%layout-change`, `%output`, `%window-add`, `%window-close`, `%session-window-changed`, `%exit`, etc.) to surface-tree mutations and byte delivery.
- Exposes a writer API used by the `.tmux` Termio backend: `sendKeys(pane_id, bytes)`, `splitWindow(...)`, `newWindow(...)`, `newSession(...)`, `resizePane(...)`, `killPane(...)`, `killWindow(...)`, `killSession(...)`, `detach()`.
- Tracks the current focus claimant and emits `refresh-client -C` when the claimant's natural size differs from the last-sent value.
- Chunks large writes (pastes) into `send-keys -H` commands sized for tmux's command-line limit.

Registered in a new `App.tmux_sessions` flat registry keyed by a locally-minted session ID.

#### `termio.backend.Tmux` (new file: `src/termio/backend/Tmux.zig`, add `.tmux` variant to the union at `src/termio/backend.zig:13`)

Implements the existing `Backend` interface (`threadEnter`, `threadExit`, `focusGained`, `resize`, `queueWrite`, `childExitedAbnormally`) but without a PTY. Holds a pointer to its owning `Session` and its tmux pane ID.

- `queueWrite(bytes)` → `session.sendKeys(pane_id, bytes)`.
- `resize(size)` → updates local natural size; if this backend currently holds the focus claim, calls `session.claimFocus(self)` which re-sends `refresh-client -C`.
- `focusGained()` → no-op (focus claim is triggered by click-in-pane, not window focus).
- A new `pushBytes(bytes)` entry point receives bytes from the Session for this pane and feeds them into the backend's owning `Termio.terminal_stream` — the same path PTY bytes would take. This means the existing stream handler, terminal state machine, selection, search, SGR, hyperlinks, etc. all work unchanged.
- `childExitedAbnormally` → triggered on pane removal notifications; cascades surface destruction.

#### `Surface.render_mode: RenderMode` (modification to `src/Surface.zig` + renderer)

New enum field:

```zig
const RenderMode = enum { terminal, tmux_status };
```

Renderer's top-level draw dispatch switches on `render_mode`. `.terminal` is status quo; `.tmux_status` draws an informational UI (tmux socket path, session name, window/pane counts, attached duration, buttons for Detach / Kill / Logs). Implementation uses existing text/cell-drawing primitives — no native widgets, keeps macOS/GTK parity trivial.

Button hit-rects handled in the surface's existing mouse input path.

#### Crosshatch renderer primitive

New `Renderer` method `drawCrosshatch(rect, color)` draws a diagonal-line pattern (tmux-style "out of bounds" indication) within the given cell-grid rectangle. Called during frame render on pane-view surfaces when `authoritative_size < natural_size` for the L-shaped region outside the authoritative rect.

#### Config

Add to `src/config/Config.zig`:

```zig
@"tmux-integration": TmuxIntegration = .off,
@"tmux-crosshatch-color": ?Color = null, // null = theme's dimmed fg
```

Where `TmuxIntegration` is `enum { off, on }`. Default `.off` for v1 (opt-in). Promote to `.on` default once hardened.

#### Build gate

Use the existing `terminal.options.tmux_control_mode` build flag (synthesized from `oniguruma` in `src/terminal/build_options.zig:46`). Oniguruma is required: `src/terminal/tmux/control.zig` uses it for protocol-message parsing regex. No changes to the build flag wiring are needed. The runtime `tmux-integration` config gates the feature on top of the build flag — if Oniguruma is unavailable at build time, `tmux-integration = .on` gracefully degrades to "feature disabled, log at startup."

### Modified Surfaces

- **`src/termio/stream_handler.zig:446`** — wire the `.windows` Viewer event to `Session.onWindows()`. This is the construction point for a `tmux.Session` (fires once per `-CC attach`).
- **`src/terminal/dcs.zig`** — no change expected; existing DCS hook routes correctly.
- **`src/Surface.zig`** — add `render_mode`, status-view input handling, integration with `Session` on attach.
- **`src/apprt/action.zig`** — extend the `Action` union with new variants: `.tmux_new_window`, `.tmux_new_tab`, `.tmux_new_split`, `.tmux_close_pane_surface`, each carrying a `SessionId` + target-pane payload. Reusing the existing `.new_tab` / `.new_split` actions would conflate PTY-backed and tmux-backed spawn paths; the session context must be explicit so both apprts route to the tmux-aware construction path rather than spawning a fresh subprocess.
- **`src/apprt/gtk/*` and `macos/*`** — implement the new action variants: construct the Ghostty window/tab/split and instantiate a `PaneSurface` with `.tmux` backend bound to the referenced Session.
- **Input binding registry** — add new bindings for `kill_tmux_pane` / `kill_tmux_window` / `kill_tmux_session` (default unbound).

## Data Flow

### Flow 1 — Attach

1. User types `tmux -CC attach -t foo` in surface `S`.
2. Bytes arrive at `S.io.termio.stream_handler`. DCS parser sees `\x1bP1000p` → `stream_handler.hook(.{ .tmux = .enter })`.
3. Stream handler creates a `tmux.Viewer` (existing behavior).
4. **New:** on Viewer signaling entry, stream handler creates a `tmux.Session`, registers it in `App.tmux_sessions`, flips `S.render_mode = .tmux_status`, and transfers Viewer ownership to the Session.
5. Session issues `set-option -t <session> window-size latest`. If the user has overridden `window-size` (checked via `show-options -t <session>` or tracked via the `%options` protocol notification), Session logs a warning to the status view's Logs panel and leaves the setting alone; crosshatch behavior degrades but nothing breaks.
6. On `Viewer.next() == .windows`, Session asks `rt_app` to create a new Ghostty window. For each tmux window in the payload, it adds a tab; for each pane, it creates a `PaneSurface` with `.tmux` backend, inserted into the tab's `SplitTree` according to tmux's layout.
7. For each pane, Session issues `capture-pane -p -e -N -S -<history-limit>`. Bytes replay into the PaneSurface's Terminal via `backend.pushBytes()`. Live `%output` takes over at the watermark.

### Flow 2 — tmux output → Ghostty render

`%output %N <bytes>` → Viewer parses → Session looks up `pane_id → PaneSurface` → `PaneSurface.backend.pushBytes(bytes)` → bytes feed into the same `Termio.terminal_stream` a PTY would use → `Terminal` advances → renderer sees dirty cells → draws.

### Flow 3 — User keystroke in a pane

Existing input path ends at `termio.queueWrite(bytes)`. In the `.tmux` backend, this becomes `session.sendKeys(pane_id, bytes)` → Session emits `send-keys -t <pane_id> -l -H <hex>` on the controller PTY. Key-to-byte translation still happens upstream, so tmux sees the same bytes a real terminal would.

### Flow 4 — Focus claim and resize

1. `PaneSurface` receives a click → Surface's focus logic fires → `backend.claimFocus()`.
2. `Tmux.claimFocus()` → `Session.claimFocus(paneSurface)`:
   - Records the new claimant.
   - If claimant's natural size differs from the last-sent claim, emits `refresh-client -C <cols>x<rows>`.
3. tmux responds with `%layout-change` for affected windows.
4. Session re-parses the new layout, updates each affected `PaneSurface.authoritative_size`, and triggers re-render.
5. Renderer sees `auth < natural` on non-claimant surfaces → paints crosshatch in the L-shape outside the tmux region. The claimant's sizes match → no crosshatch.

On `Surface.resize()` without focus claim: update natural size only, redraw (may change crosshatch area), do not send `refresh-client`.

### Flow 5 — Layout change originating from another client

1. Another tmux client runs `split-window` / `kill-pane` / `select-layout`.
2. Server broadcasts `%layout-change` / `%window-add` / `%window-close` to all `-CC` clients including us.
3. Viewer parses.
4. Session diffs old vs. new layout and applies `SplitTree` ops:
   - New pane IDs → create `PaneSurface` + insert into tree.
   - Removed pane IDs → destroy `PaneSurface` + prune.
   - Moved pane IDs → restructure.
5. Same diffing at the window level for tabs.

### Flow 6 — Detach

Trigger: `close_window` on session's Ghostty window, `close` on controller status Surface, or explicit `tmux_detach` action.

1. Session emits `detach-client` on the controller PTY.
2. tmux replies `%exit`.
3. Session destroys every `PaneSurface` it owns (cascading close of their Ghostty windows).
4. Session unregisters from `App.tmux_sessions`.
5. Controller's `tmux -CC attach` subprocess exits; `S`'s Termio observes child-exit; `S` closes per the standard "shell exited" flow.

## Lifetimes and Invariants

1. A `PaneSurface` is owned by exactly one `Session`. Destruction order: `PaneSurface`s first, then `Session`.
2. The controller Surface `S` owns the PTY for the `tmux -CC attach` subprocess. If `S` is force-closed, the subprocess dies → attach ends → all `PaneSurface`s tear down.
3. `Session` is registered in `App.tmux_sessions` on attach, removed on detach. Registry removal is the definitive "this session is gone" signal.
4. `PaneSurface` destruction never needs to talk to tmux — tmux has already told us the pane is gone. Teardown cannot deadlock on a dead control connection.

## Error Handling

- **tmux server crash / socket gone:** controller PTY's subprocess exits unexpectedly, or reads return EOF with pending commands unanswered. Session enters `.lost` state. All its `PaneSurface`s switch to a "disconnected" overlay: last known contents dimmed, with a text line inviting reattach. The controller status view updates to "Disconnected" and retains Logs / Reattach buttons.
- **Protocol errors:** `Viewer` already surfaces them. For v1: log to the status view's Logs panel. Recoverable errors continue; unrecoverable errors (parser desync, unexpected server state) trigger detach. Richer handling is post-v1.
- **`%error` from tmux on a submitted command:** log; do not treat as fatal. Most failures are "pane no longer exists" races that reconcile via subsequent `%layout-change`.
- **Stale keystrokes to a closing pane:** queued briefly in the existing Termio write buffer; discarded when the pane surface is destroyed. Never forwarded to a different pane.
- **History-load failure on attach:** `capture-pane` errors are logged per-pane; attach proceeds with empty scrollback for the failed pane. Live `%output` still works.
- **Focus-claim race:** two Ghostty clients click-in-pane near-simultaneously; tmux serializes. Loser perceives a brief resize flicker. Acceptable.
- **Large pastes:** chunked into `send-keys -H` calls sized for tmux's command-length limit (~64 KB hex, ~32 KB raw). Pipelined — don't synchronously await `%begin/%end` per chunk.
- **Ghostty quit while attached:** normal surface close cascade → controller `S` closes → `detach-client` sent → tmux leaves sessions alive. Sessions are never killed on quit.

## Testing

- **Unit:** `layout.zig` diffing (old → new → tree ops). Pure function, easy to cover.
- **Integration:** spawn real `tmux -CC` in test (CI has tmux on Linux/macOS already). Drive `split-window` / `kill-pane` / `new-window` via a second tmux CLI client, assert Ghostty state via an inspector-like hook.
- **Multi-client:** spin up two `Session`s connected to the same backing tmux socket in-process. Assert focus-claim + crosshatch behavior across clients.
- **Chaos:** kill the tmux server mid-session; assert `.lost` state and reattach flow.
- **Large pastes:** paste N-MB blobs into a tmux pane; assert no data loss, bounded latency.

## Milestones (Implementation Order)

1. **✅ M1 — Backend plumbing.** Add `.tmux` variant to `termio.backend` union. `TmuxBackend` and `Session` stubbed. Config gate (`tmux-integration`) wired on top of the existing `tmux_control_mode` build flag. No GUI yet — prove bytes flow to a log. *(Completed 2026-04-21; see commits 81b618dec..151282d2d.)*
2. **M2 — Single-pane view.** Broken into three sub-milestones:
   - **✅ M2a — Session lifecycle & ownership.** `App.tmux_sessions` registry, `tmuxAttach` / `tmuxDetach` methods, `App.Message.tmux_attach` / `tmux_detach` + drain handlers, `termio.Message.tmux_session_attached`, StreamHandler DCS gate + Session pointer hold. *(Completed 2026-04-22; commits `d8214b272..4150af825`.)*
   - **✅ M2b — Single PaneSurface creation.** `.tmux_new_window` apprt action (GTK implemented; macOS stub for M10). `Surface.initTmux` alternate constructor branches the backend union. `Session.onWindows` posts `tmux_new_window_request`; drain calls `performAction`. GTK threads a `tmux` override through Application → Window → Tab → SplitTree → Surface so the Surface.init call branches to `Surface.initTmux`. M2a attach/exit race fixed in Thread.zig. *(Completed 2026-04-24; commits `aafbd50f1..1b61d756f`.)*
   - **✅ M2c — Byte flow.** Viewer emits `.output` action; StreamHandler → `Session.routeOutput` → `Termio.processOutput`. Input path: `Tmux.queueWrite` → `Session.sendToController` → App mailbox → controller `queueIo` with `write_alloc`. `Surface.initTmux` registers its Termio; `deinit` unregisters. *(Completed 2026-04-24; commits `e005c295b..3d7afe98b`.)*
3. **M3 — Full layout mirroring.** Broken into:
   - **✅ M3a — Multi-pane layout (single window).** All panes in the first tmux window render as splits via new `.tmux_new_split` / `.tmux_close_pane` apprt actions. Session.onWindows diffs panes against `pane_termios` on each `.windows` event. GTK handlers implemented; macOS stubbed. *(Completed 2026-04-24; commits `619ba391a..b10bc7afe`.)*
   - **✅ M3b — Multi-window tabs.** Session tracks per-tmux-window anchors; subsequent tmux windows spawn as Ghostty tabs via new `.tmux_new_tab` apprt action. GTK handler reuses M2b T6's override chain. macOS stubbed. *(Completed 2026-04-24; commits `baae18127..b20bebd28`.)*
4. **✅ M4 — History seeding.** `Viewer.receivedPaneHistory` now emits `.output` actions alongside its internal Terminal write, so capture-pane responses flow through the normal routing pathway. `Session.pane_output_buffers` stores bytes for unregistered panes; `registerPaneTermio` flushes on arrival. PaneSurfaces see scrollback history the moment they attach to the Session. *(Completed 2026-04-24; commits `8d2ea3980..b96a9d91b`.)*
5. **◐ M5 — Sizing (partial).** Session issues `set-option window-size latest` on first `onWindows`; `Tmux.resize` emits `refresh-client -C <cols>x<rows>` on every Surface resize so tmux arbitrates to the most-recently-resized client. `Session.pane_sizes` tracks authoritative dimensions per pane from layout strings. **Visual crosshatch primitive deferred** — renderer integration (Metal on macOS, OpenGL on GTK) for drawing diagonal-line fill in out-of-bounds cells is a cosmetic polish pass that requires renderer-backend changes. *(Sizing arbitration completed 2026-04-24; commits `f7c6e0d36..f92dff510`.)*
6. **M6 — Status view.** `.tmux_status` render mode, Detach / Kill / Logs button hit-handling. **Deferred** — requires renderer-backend integration to paint a non-terminal UI inside a Surface; not an incremental Zig-core-only task.
7. **M7 — Command translation.** Intercept Ghostty's `new_split` / `new_tab` / `resize_split` / `zoom_split` / `close_window` actions when the focused Surface is tmux-backed, re-route to tmux commands via `Session.sendCommand`. **Deferred** — requires action interception at the apprt performAction layer in both GTK and macOS, plus a per-session "command already applied externally" suppression to avoid double-execution. Current state: tmux's native prefix bindings (C-b %, C-b ", etc.) still work within panes; users can manage multi-pane layout via those. Ghostty-native shortcuts only affect Ghostty's UI, not tmux.
8. **M8 — Error states.** `.lost` overlay, `%error` logging, reattach affordance. **Deferred** — controller-subprocess death (tmux server crash, socket gone) is not explicitly handled; Sessions linger in `App.tmux_sessions` until `App.deinit`. Graceful detach (user types `tmux -CC attach` then detaches) IS handled via DCS `.exit`. Fix: in `StreamHandler.deinit` on a tmux-active handler, post `.tmux_detach` to clean up Session before the handler dies.
9. **✅ M9 — Multi-session.** Unit tests verify two concurrent `Session`s in `App.tmux_sessions` maintain independent `pane_termios` / `pane_sizes` state and that detach on one doesn't affect the other. *(Completed 2026-04-24; commit `a366f3337`.)*
10. **M10 — Cross-platform and polish.** GTK apprt parity (crosshatch + status view on both), docs, example config. Swift handlers for the new `tmux_new_window` / `tmux_new_split` / `tmux_close_pane` embedded apprt actions (`ghostty.h` already declares them; macOS host needs to implement them). **Deferred.**

Stopping at M5 is "dogfoodable." M6+ is polish.

## Deferred to v2+

- Auto-discover-all-sessions / "attach all" action.
- tmux `set-option` UI / Ghostty-side tmux config management.
- `display-popup` integration (tmux floating windows).
- Session/window renaming from Ghostty UI.
- OSC 52 / clipboard refinements specific to tmux.
- Reattach on Ghostty startup (restore previous sessions).
- Per-session Ghostty config overrides (color scheme per tmux session, etc.).
- `load-buffer` + `paste-buffer` optimization for huge pastes.
- Status view → revealable (option iii) if the always-visible status surface proves intrusive.

## Open Risks

- **M2b Inheritance: attach/exit race produces orphaned Session.** When DCS `.exit` fires before the App's reply to `tmux_attach` arrives (= the pathological case where a user types `tmux -CC attach` and then immediately exits tmux, or tmux errors out mid-handshake), the sequence is: (1) `.enter` pushes `tmux_attach` to App, (2) `.exit` fires with `tmux_session` still null so no detach is sent, (3) App drains `tmux_attach` and registers the Session, (4) App pushes `tmux_session_attached` back, (5) Thread.zig sets `stream_handler.tmux_session = session`, but there's no viewer left and no subsequent DCS event to trigger cleanup — the Session leaks until `App.deinit`. **Fix for M2b:** in Thread.zig's `.tmux_session_attached` handler, check if `tmux_viewer == null`; if so, immediately push `.tmux_detach` back to the App. Document and test the race case.
- **Oniguruma availability on minimal builds:** existing build flag requires Oniguruma. Builds without it won't have tmux integration. The `tmux-integration` runtime config degrades gracefully (logs "not available in this build" if set to `.on`).
- **Layout diff edge cases:** tmux `join-pane` across windows may break incremental `SplitTree` diffing. Fallback: full subtree rebuild on layout events that can't be incrementally applied.
- **`%output` firehose perf:** multiple panes tailing large logs could strain per-output dispatch. May need Session-level batching if measured.
- **SIGWINCH spam for TUIs in multi-client scenarios:** click-in-pane mitigation covers the common case; rapid focus toggling between differently-sized clients could still trigger redraw storms inside vim/emacs/etc. Debounce the claim send on the Session side if this bites.
