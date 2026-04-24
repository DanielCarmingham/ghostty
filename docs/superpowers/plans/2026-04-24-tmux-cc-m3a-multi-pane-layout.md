# tmux -CC Integration — M3a: Multi-Pane Layout

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** When tmux has multiple panes in a window (not just the first), render all of them as Ghostty splits in a single Ghostty window. Handle pane add + pane remove across `%layout-change` events via a simple diff against `Session.pane_termios`.

**Architecture:** `Session.onWindows` iterates all panes, not just the first. The first new pane creates a Ghostty window via the existing `.tmux_new_window` action; subsequent panes create splits via a new `.tmux_new_split` action attached to any existing PaneSurface in the same tmux-session → Ghostty-window. Pane-remove is handled by diffing the prior `pane_termios` keys against the new layout: any pane id in the old set but not the new is destroyed by requesting `close_surface` on the corresponding Surface via a new `App.Message.tmux_close_pane_request`. Layout/orientation is rendered using Ghostty's default split direction (right) for M3a; faithful tmux-layout replication lands in M5 (sizing).

**Tech Stack:** Zig 0.15.2, existing apprt action pattern, `std.AutoHashMapUnmanaged` diff.

**Spec:** `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md`.

---

## File Structure

**Modify:**
- `src/terminal/tmux/session.zig` — rewrite `onWindows` to iterate all panes, track which are new vs known, request splits for subsequent panes, request closes for gone panes.
- `src/apprt/action.zig` — add `.tmux_new_split` and `.tmux_close_pane` action variants + payloads.
- `src/apprt/embedded.zig` — stub both new actions (macOS, log+false).
- `src/apprt/gtk/class/application.zig` — implement both new actions: `.tmux_new_split` creates a split tied to an existing anchor Surface; `.tmux_close_pane` requests surface close.
- `src/App.zig` — add `App.Message.tmux_new_split_request` and `App.Message.tmux_close_pane_request` variants + drain handlers.
- `src/Surface.zig` — `initTmux` needs a variant that spawns as a split rather than a new window. Or: factor out a common `bindTmuxPane(session, pane_id)` so surface construction details are shared. For M3a simplicity: GTK's split path uses `Surface.initTmux` on the Surface widget that's newly inserted into the SplitTree (same Surface type, just a different container).

**No new files.**

---

## Task 1: Session pane-id tracking on onWindows

**Files:**
- Modify: `src/terminal/tmux/session.zig`

### Steps

- [ ] **Step 1: Read current `Session.onWindows`.** Notes the current body — picks the first pane of the first window, posts `tmux_new_window_request`.

- [ ] **Step 2: Rewrite onWindows to iterate all panes.** Replace the current body with:

```zig
pub fn onWindows(self: *Session, windows: anytype) void {
    if (windows.len == 0) return;
    const first_window = windows[0];

    // Gather all pane ids in the current layout.
    var current_panes = std.ArrayListUnmanaged(u32){};
    defer current_panes.deinit(self.alloc);
    collectPaneIds(&first_window.layout, self.alloc, &current_panes) catch |err| {
        log.warn("tmux onWindows: failed to collect pane ids err={}", .{err});
        return;
    };

    if (current_panes.items.len == 0) return;

    // Detect new panes (not in pane_termios yet) and closed panes
    // (in pane_termios but not in current layout).

    // New panes: dispatch either a new_window (if we have no panes yet)
    // or a new_split (attach to any existing pane).
    var anchor_pane_id: ?u32 = blk: {
        var it = self.pane_termios.keyIterator();
        if (it.next()) |k| break :blk k.*;
        break :blk null;
    };

    for (current_panes.items) |pane_id| {
        if (self.pane_termios.contains(pane_id)) continue;

        const App = @import("../../App.zig");
        const queue: *App.Mailbox.Queue = @ptrCast(@alignCast(self.app_mailbox_queue));

        if (anchor_pane_id == null) {
            // No existing PaneSurface — spawn a whole new window.
            _ = queue.push(.{
                .tmux_new_window_request = .{
                    .session_id = self.id,
                    .pane_id = pane_id,
                },
            }, .{ .instant = {} });
            // Once the window appears and registers its Termio, this
            // pane becomes eligible to anchor future splits. But the
            // registration is async (goes through main thread). For
            // M3a we naively set anchor here so subsequent panes get
            // dispatched as splits immediately.
            anchor_pane_id = pane_id;
        } else {
            _ = queue.push(.{
                .tmux_new_split_request = .{
                    .session_id = self.id,
                    .pane_id = pane_id,
                    .anchor_pane_id = anchor_pane_id.?,
                },
            }, .{ .instant = {} });
        }
    }

    // Closed panes: iterate pane_termios and find keys not in current_panes.
    var to_close = std.ArrayListUnmanaged(u32){};
    defer to_close.deinit(self.alloc);

    var pt_it = self.pane_termios.keyIterator();
    while (pt_it.next()) |old_key| {
        const id = old_key.*;
        var found = false;
        for (current_panes.items) |cur| {
            if (cur == id) { found = true; break; }
        }
        if (!found) to_close.append(self.alloc, id) catch continue;
    }

    for (to_close.items) |pane_id| {
        const App = @import("../../App.zig");
        const queue: *App.Mailbox.Queue = @ptrCast(@alignCast(self.app_mailbox_queue));
        _ = queue.push(.{
            .tmux_close_pane_request = .{
                .session_id = self.id,
                .pane_id = pane_id,
            },
        }, .{ .instant = {} });
    }
}

/// Recursively walk a Layout tree and collect leaf pane ids.
fn collectPaneIds(
    layout: anytype,
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u32),
) !void {
    switch (layout.content) {
        .pane => |p| try out.append(alloc, @intCast(p.pane_id)),
        .horizontal, .vertical => |branches| {
            for (branches.items) |*branch| {
                try collectPaneIds(branch, alloc, out);
            }
        },
    }
}
```

**Important:** the Viewer's `Layout` struct has content union `{ pane: Pane, horizontal: ArrayList(Layout), vertical: ArrayList(Layout) }`. The exact field names may differ — inspect `src/terminal/tmux/layout.zig` if the above doesn't compile. The existing `findFirstPane` helper in session.zig (added in M2b) is a reference for the correct shape.

- [ ] **Step 3: Build.** `nix develop -c zig build` — expect errors for missing `App.Message.tmux_new_split_request` and `App.Message.tmux_close_pane_request` variants (added in Task 2).

- [ ] **Step 4: Commit placeholder.** Don't commit yet — this task's code depends on Task 2. Continue to Task 2.

---

## Task 2: New App.Message variants + drain handlers

**Files:**
- Modify: `src/App.zig`

- [ ] **Step 1: Add variants.** In App.Message union:

```zig
tmux_new_split_request: TmuxNewSplitRequest,
tmux_close_pane_request: TmuxClosePaneRequest,

pub const TmuxNewSplitRequest = struct {
    session_id: terminal.tmux.Session.Id,
    pane_id: u32,
    anchor_pane_id: u32,  // an existing mapped pane whose Surface we split off
};

pub const TmuxClosePaneRequest = struct {
    session_id: terminal.tmux.Session.Id,
    pane_id: u32,
};
```

- [ ] **Step 2: Add drain handlers.** In the drain's switch, alongside existing tmux variants:

```zig
.tmux_new_split_request => |msg| {
    const result = rt_app.performAction(
        .{ .app = {} },
        .tmux_new_split,
        .{ .session_id = msg.session_id, .pane_id = msg.pane_id, .anchor_pane_id = msg.anchor_pane_id },
    ) catch |err| {
        log.warn("tmux_new_split performAction failed err={}", .{err});
        continue;
    };
    if (!result) {
        log.warn("tmux_new_split declined by apprt; session_id={d} pane_id={d}",
            .{ msg.session_id, msg.pane_id });
    }
},

.tmux_close_pane_request => |msg| {
    const session = self.tmux_sessions.get(msg.session_id) orelse {
        log.warn("tmux_close_pane_request: session {d} not found", .{msg.session_id});
        continue;
    };
    const opaque_ptr = session.pane_termios.get(msg.pane_id) orelse {
        log.warn("tmux_close_pane_request: pane {d} not registered; may already be closing", .{msg.pane_id});
        continue;
    };
    const termio_ptr: *termio.Termio = @ptrCast(@alignCast(opaque_ptr));

    // Walk back to the owning Surface. Termio is held by Surface.io (value field)
    // so the Surface pointer is @fieldParentPtr offset. Use @fieldParentPtr to
    // recover *Surface:
    const Surface = @import("Surface.zig");
    const surface: *Surface = @fieldParentPtr("io", termio_ptr);
    // Request the surface close through the normal apprt path.
    _ = rt_app.performAction(
        .{ .surface = surface },
        .close_surface,
        {},
    ) catch |err| {
        log.warn("close_surface during tmux_close_pane failed err={}", .{err});
    };
},
```

- [ ] **Step 3: Build.** `nix develop -c zig build` — now expect errors in apprt implementations for missing `.tmux_new_split` + `.tmux_close_pane` action variants (added in Task 3).

---

## Task 3: apprt.Action variants

**Files:**
- Modify: `src/apprt/action.zig`, `include/ghostty.h`, `src/apprt/embedded.zig` (stub), `src/apprt/gtk/class/application.zig` (stub; real impl in Task 4).

- [ ] **Step 1: Add to Action union and Key enum in `src/apprt/action.zig`:**

```zig
tmux_new_split: TmuxNewSplit,
tmux_close_pane: TmuxClosePane,

// nested payloads:
pub const TmuxNewSplit = extern struct {
    session_id: u32,
    pane_id: u32,
    anchor_pane_id: u32,
};

pub const TmuxClosePane = extern struct {
    session_id: u32,
    pane_id: u32,
};
```

- [ ] **Step 2: Sync `include/ghostty.h`.** Ghostty enforces Key-enum parity between Zig and C via `checkGhosttyHEnum`. Add:
  - `GHOSTTY_ACTION_TMUX_NEW_SPLIT,` and `GHOSTTY_ACTION_TMUX_CLOSE_PANE,` to the enum.
  - `ghostty_action_tmux_new_split_s` and `ghostty_action_tmux_close_pane_s` typedefs.
  - Matching union members.

- [ ] **Step 3: Add stubs to `src/apprt/embedded.zig`** (macOS path):

```zig
.tmux_new_split => {
    log.warn("tmux_new_split not yet implemented on embedded apprt; session={d} pane={d}", .{ value.session_id, value.pane_id });
    return false;
},
.tmux_close_pane => {
    log.warn("tmux_close_pane not yet implemented on embedded apprt; session={d} pane={d}", .{ value.session_id, value.pane_id });
    return false;
},
```

- [ ] **Step 4: Add temporary GTK stubs** in `src/apprt/gtk/class/application.zig` (real impl in Task 4):

```zig
.tmux_new_split => {
    log.warn("tmux_new_split GTK stub; session={d} pane={d}", .{ value.session_id, value.pane_id });
    return false;
},
.tmux_close_pane => {
    log.warn("tmux_close_pane GTK stub; session={d} pane={d}", .{ value.session_id, value.pane_id });
    return false;
},
```

- [ ] **Step 5: Build.** `nix develop -c zig build` exit 0.

- [ ] **Step 6: Commit Tasks 1–3 together.**

```sh
git add src/terminal/tmux/session.zig src/App.zig src/apprt/action.zig include/ghostty.h src/apprt/embedded.zig src/apprt/gtk/class/application.zig
git commit -m "tmux: multi-pane iteration + new_split/close_pane actions (M3a T1-3)"
```

---

## Task 4: GTK handler for `.tmux_new_split`

**Files:**
- Modify: `src/apprt/gtk/class/application.zig` (replace stub)
- Modify: `src/apprt/gtk/class/*.zig` as needed to thread tmux override through split creation (similar to M2b T6's new-window path).

### Approach

Mirror M2b's approach for `.tmux_new_window` but for splits. Key differences:
- Need to find the "anchor" Surface in an existing window (look up via Session's pane_termios → `@fieldParentPtr` → Surface).
- Then call the GTK split-creation path on the anchor's SplitTree, with a tmux override propagated so the new split uses `Surface.initTmux`.

### Steps

- [ ] **Step 1: Look up the anchor Surface.** In the `.tmux_new_split` arm:

```zig
.tmux_new_split => {
    const session = self.core().tmux_sessions.get(value.session_id) orelse {
        log.warn("tmux_new_split: session not found session_id={d}", .{value.session_id});
        return false;
    };
    const anchor_opaque = session.pane_termios.get(value.anchor_pane_id) orelse {
        log.warn("tmux_new_split: anchor pane {d} not mapped yet", .{value.anchor_pane_id});
        return false;
    };
    const termio_ptr: *termio.Termio = @ptrCast(@alignCast(anchor_opaque));
    const CoreSurface = @import("../../../Surface.zig");
    const anchor_core: *CoreSurface = @fieldParentPtr("io", termio_ptr);

    // anchor_core.rt_surface is our apprt.gtk.Surface
    const anchor_surface = anchor_core.rt_surface;

    // Call newSplit with the tmux override.
    try anchor_surface.newSplit(.right, .{
        .tmux = .{ .session = session, .pane_id = value.pane_id },
    });
    return true;
},
```

- [ ] **Step 2: Propagate the `tmux` override through the GTK split path.** Similar to M2b T6's thread-override-through-chain: `Surface.newSplit` → `SplitTree.newSplit` → `Surface.new` → `Surface.initSurface` → branches on `priv.overrides.tmux`. The overrides struct threading was already done in M2b T6 — verify the same path works for splits. If it doesn't (e.g., split creation takes a different path than tab creation), add the same field + branching.

- [ ] **Step 3: Build + test.** Exit 0 on both.

- [ ] **Step 4: Commit.**

```sh
git add src/apprt/gtk/
git commit -m "apprt/gtk: implement tmux_new_split via newSplit with override (M3a T4)"
```

---

## Task 5: GTK handler for `.tmux_close_pane`

**Files:**
- Modify: `src/apprt/gtk/class/application.zig`

### Steps

- [ ] **Step 1: Replace the stub.**

```zig
.tmux_close_pane => {
    const session = self.core().tmux_sessions.get(value.session_id) orelse {
        log.warn("tmux_close_pane: session not found session_id={d}", .{value.session_id});
        return false;
    };
    const pane_opaque = session.pane_termios.get(value.pane_id) orelse {
        log.warn("tmux_close_pane: pane {d} not mapped", .{value.pane_id});
        return false;
    };
    const termio_ptr: *termio.Termio = @ptrCast(@alignCast(pane_opaque));
    const CoreSurface = @import("../../../Surface.zig");
    const core: *CoreSurface = @fieldParentPtr("io", termio_ptr);
    // Route through the Surface's normal close path — the apprt handler
    // for close_surface already knows how to detach and destroy GTK widgets.
    _ = try self.performAction(.{ .surface = core }, .close_surface, {});
    return true;
},
```

Note: we may be calling `performAction` recursively from within `performAction`. Verify GTK's dispatcher handles this. If it doesn't, use a direct internal helper instead.

- [ ] **Step 2: Build + test.** Exit 0.

- [ ] **Step 3: Commit.**

```sh
git add src/apprt/gtk/class/application.zig
git commit -m "apprt/gtk: implement tmux_close_pane (M3a T5)"
```

---

## Task 6: Milestone wrap-up

**Files:**
- Modify: `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md`

- [ ] **Step 1: Full test.** `nix develop -c zig build test` exit 0.

- [ ] **Step 2: Release build.** `nix develop -c zig build -Doptimize=ReleaseSafe` exit 0.

- [ ] **Step 3: Update spec.** Find the M3 entry:

```
3. **M3 — Full layout mirroring.** ...
```

Replace with:

```
3. **M3 — Full layout mirroring.** Broken into:
   - **✅ M3a — Multi-pane layout (single window).** All panes in the first tmux window render as Ghostty splits via new `.tmux_new_split` and `.tmux_close_pane` apprt actions. Layout diff on each `.windows` event creates/destroys Surfaces. *(Completed 2026-MM-DD.)*
   - **M3b — Multi-window tabs.** Multiple tmux windows render as Ghostty tabs. Deferred.
```

- [ ] **Step 4: Commit.** `git commit -m "docs: mark M3a complete; split M3 into a/b"`.

---

## Scope Summary

**M3a delivers:**
- `Session.onWindows` iterates all panes in the first window.
- New apprt actions `.tmux_new_split` and `.tmux_close_pane`.
- GTK handlers implement both.
- macOS stubs log and return false (M10 territory).
- Pane add/remove on `%layout-change`: creates Surfaces for new pane ids, closes Surfaces for gone pane ids.

**M3a does NOT deliver:**
- Multi-window tmux → Ghostty tabs (M3b).
- Faithful layout-string rendering (relative pane sizes, orientation) — M5.
- Moving panes between windows, pane swap, etc. — deferred.

**Total: 6 tasks. ~1 day for someone new.**
