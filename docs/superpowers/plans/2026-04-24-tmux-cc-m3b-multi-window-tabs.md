# tmux -CC Integration — M3b: Multi-Window Tabs

**Goal:** Tmux windows beyond `[0]` render as Ghostty tabs inside the same Ghostty window (not as separate Ghostty windows).

**Architecture:** Session tracks one anchor pane per tmux window. When a new tmux window appears, its first pane spawns via `.tmux_new_tab` (new action) attached to the *session's* anchor (the first pane of window 0, which became a Ghostty window). Subsequent panes in the new window go through `.tmux_new_split` with their own window's anchor. GTK's `.tmux_new_tab` mirrors `.tmux_new_window` but uses the existing Ghostty window instead of creating a new one.

---

## Task 1: Session tracks per-tmux-window anchor + iterates all windows

**File:** `src/terminal/tmux/session.zig`

- Add `window_anchors: std.AutoHashMapUnmanaged(usize, u32) = .{}` (key: tmux window id, value: first pane id of that window).
- Extend `onWindows` to iterate ALL windows (not just `windows[0]`). For each window:
  - Collect pane ids.
  - First pane: if session has no anchor at all → `tmux_new_window_request`; else → `tmux_new_tab_request` (new variant, anchor = session's overall first pane).
  - Subsequent panes: `tmux_new_split_request` anchored to that tmux-window's first pane.
  - Record window id → first_pane_id in `window_anchors`.
- Diff: close panes that vanish from any window.
- `deinit`: free `window_anchors`.
- Commit.

---

## Task 2: `.tmux_new_tab` action + stubs + App.Message

**Files:** `src/App.zig`, `src/apprt/action.zig`, `include/ghostty.h`, `src/apprt/gtk/class/application.zig`.

- `App.Message.tmux_new_tab_request: TmuxNewTabRequest { session_id, pane_id, anchor_pane_id }` + drain routes to apprt action.
- `apprt.Action.tmux_new_tab: TmuxNewTab { session_id: u32, pane_id: u32, anchor_pane_id: u32 }` + Key tag + extern struct.
- Sync `ghostty.h`: `GHOSTTY_ACTION_TMUX_NEW_TAB` + typedef + union member.
- GTK stub: log-and-return-false (real impl in Task 3).
- Commit.

---

## Task 3: GTK handler for `.tmux_new_tab`

**File:** `src/apprt/gtk/class/application.zig` (+ possibly `window.zig`).

- Look up Session + anchor Surface (same `@fieldParentPtr("io", termio)` pattern as `.tmux_new_split`).
- Find the anchor's parent Ghostty window.
- Call the GTK new-tab path on that window with the `tmux` override. M2b T6 already threaded overrides through the tab creation chain — reuse it.
- `window.newTabWithOverride(.{ .tmux = .{ .session, .pane_id } })` or equivalent — find the actual method on the Window class.
- Commit.

---

## Task 4: Wrap-up

- Full test + release build.
- Mark M3b complete in spec.
- Commit.
