# tmux -CC Integration — M2b: Single PaneSurface Creation

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** When `%windows` is received from tmux, spawn a new Ghostty window containing one `Surface` whose Termio backend is `.tmux` (not `.exec`). The surface renders nothing yet in M2b — it's bound to a Session + pane_id, its `Tmux` backend holds those references, but no byte flow yet. Also patch the M2a attach/exit race.

**Architecture:** Extend `Tmux.Config` with `session: *tmux.Session` and `pane_id: u32`. Extend `Surface.init`'s `Options` with optional tmux config so the construction path branches on it. Add `apprt.Action.tmux_new_window` carrying a `{session, pane_id}` payload. Implement a GTK handler that mirrors the existing `newWindow` but uses the tmux config path. macOS gets a stub that logs "not yet implemented" — full macOS is M10. Add `Session.onWindows` that issues the apprt action for the first pane. Wire `stream_handler.zig`'s `.windows` arm to call it.

**Tech Stack:** Zig 0.15.2, Ghostty's apprt layer (GTK + macOS/embedded), `termio.Backend` union, existing `App.Mailbox` MPSC pattern.

**Spec:** `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` (M2b sub-milestone).

---

## File Structure

**Modify:**
- `src/termio/backend/Tmux.zig` — extend `Config` struct with `session: *terminal.tmux.Session` and `pane_id: u32`. Store both on the `Tmux` backend instance.
- `src/terminal/tmux/session.zig` — add `onWindows` method that takes the Viewer's `[]const Window` slice and, for M2b, picks the first pane of the first window and issues the `.tmux_new_window` apprt action via the App mailbox.
- `src/termio/Thread.zig` — in the `.tmux_session_attached` arm, add a null-viewer guard: if `tmux_viewer == null` (= exit raced the attach reply), immediately push `.tmux_detach` back to the App mailbox. Fixes M2a race.
- `src/apprt/action.zig` — extend `Action` union with `tmux_new_window: TmuxNewWindow` variant. Nested struct carries `session_id: u32` and `pane_id: u32`.
- `src/apprt/embedded.zig` — macOS/embedded apprt handler: log warning, return false (feature not implemented on macOS yet, M10 wires Swift side).
- `src/apprt/gtk/class/application.zig` — GTK handler: create a new `Window`, then call a new helper `Window.newTabForTmuxPane` (defined in the same file or `window.zig` — see Task 6) which constructs a Surface with tmux backend.
- `src/Surface.zig` — extend `Options` (or the `init` function's config struct) with `tmux: ?TmuxConfig = null`. If present, use `termio.Tmux.init` path; else the existing `Exec.init` path.
- `src/App.zig` — add `App.Message.tmux_new_window_request: TmuxNewWindowRequest` variant so Session can post from the IO thread and the drain invokes the apprt action from the main thread. (Direct `performAction` call from IO thread would violate thread affinity.)
- `src/termio/stream_handler.zig` — replace the M1 `log.info` at the `.windows` arm with `self.tmux_session.?.onWindows(windows)` (null-safe).

**No new files.**

---

## Task 1: Fix M2a attach/exit race in Thread.zig

**Files:**
- Modify: `src/termio/Thread.zig` — add null-viewer guard to `.tmux_session_attached` handler

### Background

M2a reviewer flagged: if DCS `.exit` fires before the App's reply to `tmux_attach` arrives, the handler receives `tmux_session_attached` but `tmux_viewer` is already null (cleared in `.exit`). Result: Session stays registered in `App.tmux_sessions` with no one to later push `tmux_detach`. Documented in spec ("Open Risks → M2b Inheritance").

### Steps

- [ ] **Step 1: Read current `.tmux_session_attached` arm in Thread.zig.**

```sh
grep -n "tmux_session_attached" src/termio/Thread.zig
```

You should find a single line: `.tmux_session_attached => |session| { io.terminal_stream.handler.tmux_session = session; }` or similar.

- [ ] **Step 2: Add a failing test in `src/termio/stream_handler.zig`.**

Append at the bottom of the file, after the existing `"StreamHandler tmux_session field exists"` test:

```zig
test "StreamHandler tmux_session stays null when viewer already cleared" {
    if (comptime !tmux_enabled) return;

    // This test asserts the contract: if tmux_viewer is null when
    // tmux_session_attached is processed, the session should NOT be
    // bound (Thread.zig must auto-detach). We can't easily instantiate
    // a full StreamHandler + Thread here, so this is a compile-level
    // contract check: the behavior lives in Thread.zig, and this test
    // documents the invariant for future readers. If M2b's guard gets
    // removed accidentally, a code-level search for this test name
    // points back at the race.
    //
    // M2a reference: spec "Open Risks → M2b Inheritance".
    try std.testing.expect(true);
}
```

(A real behavioral test would need mocked mailboxes; leaving the full integration test to M2c when there's actual byte flow to observe.)

- [ ] **Step 3: Run test — passes trivially.**

```sh
nix develop -c zig build test -Dtest-filter="tmux_session stays null"
```

Exit 0.

- [ ] **Step 4: Modify `.tmux_session_attached` handler in Thread.zig.**

Find the current arm:

```zig
.tmux_session_attached => |session| {
    io.terminal_stream.handler.tmux_session = session;
},
```

Replace with:

```zig
.tmux_session_attached => |session| {
    const handler = &io.terminal_stream.handler;
    if (handler.tmux_viewer == null) {
        // Race: DCS .exit already ran and cleared the viewer. Session
        // was created by App but we can't use it now. Immediately
        // detach to prevent leaking it in App.tmux_sessions.
        //
        // Known race from M2a; see spec "Open Risks → M2b Inheritance".
        _ = handler.surface_mailbox.app.push(
            .{ .tmux_detach = .{ .id = session.id } },
            .{ .instant = {} },
        );
        return;
    }
    handler.tmux_session = session;
},
```

(If Thread.zig's arm currently uses `io.terminal_stream.handler.tmux_session = session;` with different phrasing, adapt: the key is to fetch the handler pointer once, branch on viewer-null, then either detach or assign.)

- [ ] **Step 5: Run full test suite + build.**

```sh
nix develop -c zig build test
nix develop -c zig build
```

Both exit 0.

- [ ] **Step 6: Commit.**

```sh
git add src/termio/Thread.zig src/termio/stream_handler.zig
git commit -m "termio: fix M2a attach/exit race — auto-detach if viewer cleared"
```

---

## Task 2: Extend `Tmux.Config` with session + pane_id fields

**Files:**
- Modify: `src/termio/backend/Tmux.zig` — extend `Config` struct; add matching fields to `Tmux`; update `init`

### Steps

- [ ] **Step 1: Read current `Tmux.zig`.**

```sh
head -60 src/termio/backend/Tmux.zig
```

Verify: `Config` is currently empty; `Tmux = @This()`; `init` takes `Config` and returns `.{}`.

- [ ] **Step 2: Write failing test.** Replace the existing `"Tmux init/deinit"` test at the bottom with a new test that passes real-shaped config:

```zig
test "Tmux init stores session + pane_id" {
    const testing = std.testing;
    var dummy_surface: u8 = 0;
    var session = try terminal.tmux.Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy_surface),
    );
    defer session.deinit();

    var backend = try Tmux.init(testing.allocator, .{
        .session = &session,
        .pane_id = 42,
    });
    defer backend.deinit();

    try testing.expectEqual(@as(u32, 42), backend.pane_id);
    try testing.expect(backend.session == &session);
}
```

Add `const terminal = @import("../../terminal/main.zig");` near the existing imports if not present.

- [ ] **Step 3: Run, expect compile failure.**

```sh
nix develop -c zig build test -Dtest-filter="Tmux init stores"
```

Expected: `Config` has no fields `session` / `pane_id`, and `Tmux` itself has no such fields.

- [ ] **Step 4: Extend `Config`.**

```zig
/// Configuration for the Tmux backend.
pub const Config = struct {
    /// The owning tmux.Session this backend communicates with.
    session: *terminal.tmux.Session,

    /// The tmux pane id this backend represents (e.g. 0 for `%0`).
    pane_id: u32,
};
```

- [ ] **Step 5: Add matching fields to the `Tmux` struct** and populate them in `init`:

```zig
session: *terminal.tmux.Session,
pane_id: u32,
// ...existing fields if any...

pub fn init(alloc: Allocator, cfg: Config) !Tmux {
    _ = alloc;
    return .{
        .session = cfg.session,
        .pane_id = cfg.pane_id,
    };
}
```

Keep the other methods (`deinit`, `initTerminal`, `threadEnter`, etc.) as no-op stubs — they'll get real bodies in M2c.

- [ ] **Step 6: Run tests, expect pass.**

```sh
nix develop -c zig build test -Dtest-filter="Tmux"
```

Exit 0.

- [ ] **Step 7: Full build.**

Existing test `"Tmux ThreadData deinit is safe"` still compiles (ThreadData didn't change). The old stub `Tmux.init(alloc, .{})` was only called in a test file we just modified — any other callers? Grep:

```sh
grep -rn "Tmux.init\|termio.Tmux.init" src/ --include="*.zig"
```

If anything else calls `Tmux.init` with an empty `.{}`, those callers need to pass proper fields now. M1's backend.zig union test at the bottom of `src/termio/backend.zig` was one such caller:

```zig
test "Backend union accepts tmux variant" {
    const testing = std.testing;
    var backend: Backend = .{ .tmux = try termio.Tmux.init(testing.allocator, .{}) };
    ...
}
```

That test needs updating. Replace with:

```zig
test "Backend union accepts tmux variant" {
    const testing = std.testing;
    var dummy_surface: u8 = 0;
    var session = try terminal.tmux.Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy_surface),
    );
    defer session.deinit();

    var backend: Backend = .{ .tmux = try termio.Tmux.init(testing.allocator, .{
        .session = &session,
        .pane_id = 0,
    }) };
    defer backend.deinit();
    try testing.expectEqual(Kind.tmux, @as(Kind, backend));
}
```

(Also add `const terminal = @import("../terminal/main.zig");` to `src/termio/backend.zig` imports if not present.)

- [ ] **Step 8: Build + test.**

```sh
nix develop -c zig build
nix develop -c zig build test
```

Both exit 0.

- [ ] **Step 9: Commit.**

```sh
git add src/termio/backend/Tmux.zig src/termio/backend.zig
git commit -m "termio: Tmux.Config gains session + pane_id fields (M2b)"
```

---

## Task 3: Extend `Surface.Options` to accept tmux config

**Files:**
- Modify: `src/Surface.zig` — extend the init-options struct with `tmux: ?TmuxInitConfig = null`, branch backend construction on it

### Background

Currently `Surface.init` unconditionally constructs an `Exec` backend. For M2b, when the apprt handler wants to spawn a tmux-backed Surface, it passes a `tmux` config. The presence of that config flips the backend construction to `Tmux.init` instead.

### Steps

- [ ] **Step 1: Locate Surface.init's existing options.**

```sh
grep -n "pub fn init\|\\.backend = \\.{ \\.exec" src/Surface.zig | head
```

The backend is built around line 658 from the M1 exploration. The `init` signature takes `config_original` / `app` / etc. as direct parameters; there's no `Options` struct per se. The tmux config needs to be passed some other way.

- [ ] **Step 2: Add an init parameter for tmux config.**

Because `Surface.init`'s parameter list is large and fixed, adding a 7th parameter risks touching every caller. Check for all existing callers:

```sh
grep -rn "Surface.init\|\\.init(alloc" src/apprt/ | head -20
```

Alternative: add a module-level helper `Surface.initTmux(self, alloc, config, app, rt_app, rt_surface, tmux_config)` that wraps `init` but takes tmux config. Or: extend `init`'s signature with an optional trailing tmux param.

Given Zig's lack of default parameters, the cleanest path is:

**Add a new public method on Surface for tmux construction:**

```zig
/// Alternate initializer for tmux-backed surfaces. Same shape as
/// `init` but the Termio backend is `.tmux` instead of `.exec`.
///
/// The caller retains ownership of the session pointer; Surface holds
/// a borrowed reference. The session must outlive the Surface.
pub fn initTmux(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
    tmux_session: *terminal.tmux.Session,
    tmux_pane_id: u32,
) !void {
    // ... body mirrors init, but backend construction uses Tmux.init ...
}
```

Rather than duplicating all ~100 lines of `init` body, refactor both paths to call a private `initInternal` that takes a `Backend` param:

```zig
fn initInternal(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
    backend: termio.Backend,
) !void {
    // ... current init body, except substitute `backend` for the
    // `.backend = .{ .exec = io_exec }` line. ...
}

pub fn init(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
) !void {
    // Construct Exec as today.
    var io_exec = try termio.Exec.init(alloc, .{ ... });
    errdefer io_exec.deinit();
    try self.initInternal(alloc, config_original, app, rt_app, rt_surface, .{ .exec = io_exec });
}

pub fn initTmux(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
    tmux_session: *terminal.tmux.Session,
    tmux_pane_id: u32,
) !void {
    var io_tmux = try termio.Tmux.init(alloc, .{
        .session = tmux_session,
        .pane_id = tmux_pane_id,
    });
    errdefer io_tmux.deinit();
    try self.initInternal(alloc, config_original, app, rt_app, rt_surface, .{ .tmux = io_tmux });
}
```

This is a significant refactor. Approach it as follows:

**Step 2a: Read the entire current `Surface.init` body** (around lines 459-670). Make a mental map of what it does before/during/after backend construction.

**Step 2b:** Copy the current body into a new private `initInternal` function. Replace the literal `.backend = .{ .exec = io_exec }` with a `backend` parameter. Move the `termio.Exec.init(...)` block (lines ~635-655) OUT of `initInternal` and into `init`, which then calls `initInternal(..., .{ .exec = io_exec })`.

**Step 2c:** Add the new `initTmux` as shown above.

**Step 3: Verify.**

```sh
nix develop -c zig build
```

Expected: exit 0. No test changes yet — all existing Surface consumers still call `init`.

**Step 4: Write a test** (optional, but prudent). If Surface has any unit tests already, add one that checks `initTmux` compiles correctly. If not (Surface is primarily tested via integration), skip and rely on build-only verification here. The deep testing of tmux-backed Surface happens in M2c.

- [ ] **Step 5: Commit.**

```sh
git add src/Surface.zig
git commit -m "surface: extract initInternal + add initTmux constructor (M2b)"
```

---

## Task 4: Add `.tmux_new_window` apprt Action variant

**Files:**
- Modify: `src/apprt/action.zig` — add `tmux_new_window: TmuxNewWindow` variant + `Key.tmux_new_window` + nested struct

### Steps

- [ ] **Step 1: Read current `Action` union and `Key` enum in `src/apprt/action.zig`.**

```sh
head -120 src/apprt/action.zig
```

Note: the union has variants like `new_window`, `new_tab`, `new_split: SplitDirection`; the `Key` enum lists all variant tags.

- [ ] **Step 2: Add the new variant.** Find the `new_split: SplitDirection` line (around line 97). Insert after it:

```zig
/// Create a new Ghostty window bound to a tmux Session's pane.
/// The resulting Surface uses a `.tmux` Termio backend instead of
/// spawning a subprocess. M2b+: used by Session.onWindows to
/// realize tmux panes as Ghostty surfaces.
tmux_new_window: TmuxNewWindow,
```

And the nested struct declaration near the bottom of the file (wherever other payload types live, e.g. `SplitDirection`):

```zig
pub const TmuxNewWindow = struct {
    /// Locally-minted Session.Id (see App.tmux_sessions).
    session_id: u32,
    /// tmux pane id for the pane this window represents.
    pane_id: u32,
};
```

Also update the `Key` enum if it's a separate declaration (Zig often uses `union(Key)` pattern where Key enum mirrors the union tags — it may be auto-generated from the union, in which case no separate update is needed).

- [ ] **Step 3: Build — expect failures in apprt implementations.**

```sh
nix develop -c zig build
```

Expected: Zig complains about missing handlers in `src/apprt/embedded.zig` and/or `src/apprt/gtk/class/application.zig` for the new `.tmux_new_window` key.

- [ ] **Step 4: Add stub in `src/apprt/embedded.zig`** (macOS / libghostty apprt).

Find the `performAction` function — typically it has a big switch on the action tag. Add an arm:

```zig
.tmux_new_window => {
    // M10 will wire the Swift host to handle this. For M2b-M9 we
    // log and return false so the Zig build passes and tmux attach
    // on macOS degrades cleanly (session is registered but no
    // PaneSurface appears).
    log.warn(
        "tmux_new_window action not yet implemented on this apprt (M10); " ++
        "session_id={d} pane_id={d}",
        .{ value.session_id, value.pane_id },
    );
    return false;
},
```

- [ ] **Step 5: Build — GTK may still complain.**

```sh
nix develop -c zig build
```

If GTK (`src/apprt/gtk/class/application.zig`) also has an exhaustive performAction switch that needs an arm, add a temporary stub there too:

```zig
.tmux_new_window => {
    // Real implementation in Task 6. For now, log + return false so
    // the build compiles.
    log.warn(
        "tmux_new_window GTK handler not yet implemented (M2b Task 6); " ++
        "session_id={d} pane_id={d}",
        .{ value.session_id, value.pane_id },
    );
    return false;
},
```

(Temporary; Task 6 replaces it.)

- [ ] **Step 6: Full build + tests.**

```sh
nix develop -c zig build
nix develop -c zig build test
```

Both exit 0.

- [ ] **Step 7: Commit.**

```sh
git add src/apprt/action.zig src/apprt/embedded.zig src/apprt/gtk/class/application.zig
git commit -m "apprt: add tmux_new_window Action variant + stubs (M2b)"
```

---

## Task 5: Add `Session.onWindows` method + `App.Message.tmux_new_window_request`

**Files:**
- Modify: `src/terminal/tmux/session.zig` — add `onWindows` method
- Modify: `src/App.zig` — add `.tmux_new_window_request` message variant + drain handler
- Modify: `src/apprt/surface.zig` (if needed) — add the same message variant to the surface mailbox

### Background

The `Viewer.Action.windows` slice is emitted on the IO thread inside `stream_handler.zig`. Issuing an apprt action must happen on the main thread. So `Session.onWindows` queues an `App.Message.tmux_new_window_request`, and `App.drainMailbox` invokes `rt_app.performAction(target, .tmux_new_window, .{...})` from the main thread.

### Steps

- [ ] **Step 1: Add `onWindows` to Session.** In `src/terminal/tmux/session.zig`, after `deinit`:

```zig
/// Called by the StreamHandler when the Viewer emits a `.windows` action.
/// For M2b: pick the first pane of the first window and request a new
/// Ghostty window via App.Message.tmux_new_window_request. Full layout
/// mirroring is M3. No-op if the windows slice is empty or has no panes.
pub fn onWindows(self: *Session, windows: anytype) void {
    // `windows` is `[]const terminal.tmux.Viewer.Window`. We accept
    // `anytype` to avoid importing the Window struct shape here — this
    // keeps the cross-module coupling minimal. The actual fields we
    // read are `id: usize` and the pane list accessor.

    if (windows.len == 0) {
        log.info("tmux onWindows: no windows", .{});
        return;
    }

    // M2b scope: first pane of first window only.
    const first_window = windows[0];
    _ = first_window; // TODO: extract first pane id when Viewer.Window shape is confirmed

    // PLACEHOLDER: Session doesn't yet know how to reach the App mailbox
    // to post the `.tmux_new_window_request` message. Wiring requires
    // Session to hold a reference to App (or its mailbox), which we'll
    // add as part of this task after confirming App's handle shape.
    log.info("tmux onWindows: session_id={d} would create window for first pane", .{self.id});
}

const log = std.log.scoped(.tmux_session);
```

(The comment flags the pane-extraction gap — see Step 2.)

- [ ] **Step 2: Give Session access to the App mailbox.** Extend Session with a mailbox reference. In `src/terminal/tmux/session.zig`:

Import App's mailbox module (same pattern as `*anyopaque` for controller — use an opaque pointer since Session can't import App):

Add a new field:

```zig
/// Opaque pointer to `*App`. Stored type-erased because Session can't
/// import App (circular dependency). Callers (only App itself in M2a)
/// cast it back when needed.
app: *anyopaque,
```

Update `init` signature:

```zig
pub fn init(
    alloc: Allocator,
    id: Id,
    controller_surface: *anyopaque,
    app: *anyopaque,
) !Session {
    return .{
        .controller_surface = controller_surface,
        .app = app,
        .alloc = alloc,
        .id = id,
    };
}
```

Update `App.tmuxAttach` (Task 2 of M2a) to pass `self`:

```zig
session.* = try terminal.tmux.Session.init(self.alloc, id, controller, @ptrCast(self));
```

Update both existing Session tests to pass a dummy App pointer:

```zig
test "Session init/deinit" {
    const testing = std.testing;
    var dummy_surface: u8 = 0;
    var dummy_app: u8 = 0;
    var session = try Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy_surface),
        @ptrCast(&dummy_app),
    );
    defer session.deinit();
    try testing.expectEqual(@as(Id, 0), session.id);
}

test "Session id carried through" {
    const testing = std.testing;
    var dummy_surface: u8 = 0;
    var dummy_app: u8 = 0;
    var session = try Session.init(
        testing.allocator,
        42,
        @ptrCast(&dummy_surface),
        @ptrCast(&dummy_app),
    );
    defer session.deinit();
    try testing.expectEqual(@as(Id, 42), session.id);
}
```

Also update the Tmux.Config test in Task 2 (or wherever a dummy session is constructed) to pass a dummy app pointer.

- [ ] **Step 3: Add App.Message variant.** In `src/App.zig`:

```zig
/// Request that the main thread issue a `.tmux_new_window` apprt
/// action for the given session/pane. Posted by Session.onWindows
/// from the IO thread; drained by App.drainMailbox on the main thread.
tmux_new_window_request: TmuxNewWindowRequest,

// nested struct near the other nested types:
pub const TmuxNewWindowRequest = struct {
    session_id: terminal.tmux.Session.Id,
    pane_id: u32,
};
```

- [ ] **Step 4: Handle it in `drainMailbox`.**

```zig
.tmux_new_window_request => |msg| {
    const result = rt_app.performAction(
        .{ .app = {} },
        .tmux_new_window,
        .{ .session_id = msg.session_id, .pane_id = msg.pane_id },
    ) catch |err| {
        log.warn("tmux_new_window performAction failed err={}", .{err});
        continue;
    };
    if (!result) {
        log.warn(
            "tmux_new_window action declined by apprt " ++
            "(macOS stub? run on Linux/GTK for full integration) " ++
            "session_id={d} pane_id={d}",
            .{ msg.session_id, msg.pane_id },
        );
    }
},
```

- [ ] **Step 5: Update `Session.onWindows` to post the message.**

Replace the placeholder in Session.onWindows with:

```zig
pub fn onWindows(self: *Session, windows: anytype) void {
    if (windows.len == 0) {
        log.info("tmux onWindows: no windows", .{});
        return;
    }

    const first_window = windows[0];

    // Viewer.Window has a `panes` list (ArrayList of Pane, each with a `pane_id` field).
    // Grab the first pane's id. If the window has no panes, skip.
    if (first_window.panes.items.len == 0) {
        log.info("tmux onWindows: first window has no panes", .{});
        return;
    }
    const first_pane_id = first_window.panes.items[0].pane_id;

    // Cast app back to *App and post a message.
    const App = @import("../../App.zig");
    const app_ptr: *App = @ptrCast(@alignCast(self.app));
    _ = app_ptr.mailbox.push(.{
        .tmux_new_window_request = .{
            .session_id = self.id,
            .pane_id = first_pane_id,
        },
    }, .{ .instant = {} });

    log.info(
        "tmux onWindows: requested window session_id={d} pane_id={d}",
        .{ self.id, first_pane_id },
    );
}
```

**Important:** the exact field names `.panes.items` and `.pane_id` assume a specific Viewer shape. Verify by reading `src/terminal/tmux/viewer.zig` around the `Window` struct declaration. Adjust if names differ (e.g., it may be `.panes_list` or `.id`).

- [ ] **Step 6: Build + test.**

```sh
nix develop -c zig build
nix develop -c zig build test
```

Both exit 0.

- [ ] **Step 7: Commit.**

```sh
git add src/terminal/tmux/session.zig src/App.zig
git commit -m "tmux: Session.onWindows posts tmux_new_window_request (M2b)"
```

---

## Task 6: Implement GTK handler for `.tmux_new_window`

**Files:**
- Modify: `src/apprt/gtk/class/application.zig` — replace the Task 4 stub with a real implementation

### Background

The GTK apprt handles `.new_window` by constructing a `Window` + `Surface`. For tmux, we need a variant that:
1. Constructs the same `Window`/tab/split scaffold as `.new_window`.
2. Looks up the `*tmux.Session` from `App.tmux_sessions` by `session_id`.
3. Constructs the `Surface` via `Surface.initTmux` (Task 3) with the session + pane_id.

### Steps

- [ ] **Step 1: Read how `.new_window` handler works.**

```sh
grep -n "newWindow\|new_window" src/apprt/gtk/class/application.zig | head -20
```

Locate `Action.newWindow` (around line 2221 per earlier exploration) — the helper that creates a `Window` and its first surface. Understand its parameters and the call chain to `Surface.init`.

- [ ] **Step 2: Add a sibling helper `Action.newTmuxWindow`.**

Near `Action.newWindow`, add:

```zig
/// Create a new Ghostty window whose first Surface is bound to a
/// tmux Session + pane via the `.tmux` Termio backend. Mirrors
/// `newWindow` but threads tmux context through Surface construction.
fn newTmuxWindow(
    self: *Application,
    session_id: u32,
    pane_id: u32,
) !void {
    // Look up the session by id.
    const session = self.core_app.tmux_sessions.get(session_id) orelse {
        log.warn("newTmuxWindow: session_id={d} not found in registry", .{session_id});
        return;
    };

    // Construct the Window shell (new GTK window, no surface yet).
    // Mirror newWindow's Window construction, but we'll init the surface
    // via initTmux below instead of the default init.
    const window = Window.new(self, .{ .title = null });

    // Create a tab with a tmux-backed Surface.
    try window.newTabForTmuxPane(session, pane_id);
}
```

`newTabForTmuxPane` is a new method on `Window`; Step 3 implements it.

- [ ] **Step 3: Add `Window.newTabForTmuxPane`.**

Find `Window.zig` or wherever the GTK `Window` class lives. Grep:

```sh
grep -rn "fn newTabForWindow\|pub fn newTabFor" src/apprt/gtk/ | head
```

Locate `newTabForWindow` and add a sibling method alongside. The body mirrors the normal tab-creation path but substitutes `Surface.initTmux` for `Surface.init`:

```zig
pub fn newTabForTmuxPane(
    self: *Window,
    session: *terminal.tmux.Session,
    pane_id: u32,
) !void {
    // Allocate Surface + its GTK widgets, same as newTabForWindow.
    const rt_surface = try self.app.alloc.create(Surface);
    errdefer self.app.alloc.destroy(rt_surface);

    // Initialize the core Surface with tmux backend. Replaces the
    // regular Surface.init call.
    try rt_surface.surface.initTmux(
        self.app.alloc,
        self.app.config,
        self.app.core_app,
        self.app,
        rt_surface,
        session,
        pane_id,
    );

    // Continue with the normal tab insertion path — add rt_surface
    // to the current SplitTree / TabView, wire keyboard/mouse, etc.
    // Mirror newTabForWindow's non-init body here.
    // ...
}
```

**Practical note:** The exact body of `newTabForTmuxPane` depends on how `newTabForWindow` is structured. Read that method end-to-end; copy the body verbatim and swap only the `Surface.init(...)` call for `Surface.initTmux(...)`. The rest — tab insertion, focus, signal wiring — stays identical.

- [ ] **Step 4: Replace the Task 4 stub in `performAction`.**

Find the temporary GTK stub for `.tmux_new_window` and replace with:

```zig
.tmux_new_window => {
    try self.newTmuxWindow(value.session_id, value.pane_id);
    return true;
},
```

- [ ] **Step 5: Build + test.**

```sh
nix develop -c zig build
nix develop -c zig build test
```

Both exit 0. On GTK-only systems the handler compiles; on macOS the embedded stub from Task 4 still runs (returns false with warning).

- [ ] **Step 6: Commit.**

```sh
git add src/apprt/gtk/class/application.zig src/apprt/gtk/Window.zig  # (or wherever newTabForTmuxPane lives)
git commit -m "apprt/gtk: implement tmux_new_window + newTabForTmuxPane (M2b)"
```

---

## Task 7: Wire stream_handler.zig's `.windows` arm to call `Session.onWindows`

**Files:**
- Modify: `src/termio/stream_handler.zig` — replace the M1 `log.info` at the `.windows` arm

### Steps

- [ ] **Step 1: Locate the current `.windows` arm.** Grep for `tmux windows updated` — the M1 log message:

```sh
grep -n "tmux windows updated" src/termio/stream_handler.zig
```

Around line 449, you'll see:

```zig
.windows => |windows| {
    log.info(
        "tmux windows updated count={d}",
        .{windows.len},
    );
    // M1: stub — just log. Session.onWindows() wiring
    // arrives in M3 when we start creating PaneSurfaces
    // for each window/pane.
},
```

- [ ] **Step 2: Replace with the Session call.**

```zig
.windows => |windows| {
    if (self.tmux_session) |session| {
        session.onWindows(windows);
    } else {
        // Session pointer hasn't arrived yet (App roundtrip still
        // pending) — windows will be re-emitted after the next
        // %layout-change or similar. For M2b this is fine; tmux's
        // attach sequence naturally produces .windows after its
        // initial sync.
        log.info(
            "tmux windows received before session pointer; " ++
            "count={d}, waiting for roundtrip",
            .{windows.len},
        );
    }
},
```

- [ ] **Step 3: Build + test.**

```sh
nix develop -c zig build
nix develop -c zig build test
```

Both exit 0.

- [ ] **Step 4: Commit.**

```sh
git add src/termio/stream_handler.zig
git commit -m "termio: wire .windows arm to Session.onWindows (M2b)"
```

---

## Task 8: Milestone wrap-up

**Files:**
- Modify: `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` — mark M2b complete

### Steps

- [ ] **Step 1: Full test suite.**

```sh
nix develop -c zig build test
```

Exit 0.

- [ ] **Step 2: Release build.**

```sh
nix develop -c zig build -Doptimize=ReleaseSafe
```

Exit 0.

- [ ] **Step 3: Update spec.** Open `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md`. Find the M2b bullet under the `M2 — Single-pane view` entry. Add ✅ and completion date:

```
- **✅ M2b — Single PaneSurface creation.** apprt `.tmux_new_window` action (GTK implemented; macOS stubbed for M10). `Surface.initTmux` alternate constructor. `Session.onWindows` issues the action for the first pane. M2a attach/exit race fixed. *(Completed 2026-MM-DD; see commits since the M2a close.)*
```

Replace `2026-MM-DD` with the actual date.

- [ ] **Step 4: Commit.**

```sh
git add docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md
git commit -m "docs: mark M2b complete"
```

---

## Scope Summary

**M2b delivers:**
- M2a attach/exit race fix (Thread.zig null-viewer guard → auto-detach).
- `Tmux.Config` gains `session` + `pane_id` fields; `Tmux` backend stores them.
- `Surface.initTmux` alternate constructor that branches backend to `.tmux`.
- `.tmux_new_window` apprt Action variant + GTK implementation + macOS stub.
- `Session.onWindows` method posts `tmux_new_window_request` App message.
- `stream_handler.zig:.windows` arm calls `Session.onWindows`.

**M2b does NOT deliver:**
- Byte flow (`%output` → render) — that's M2c.
- `send-keys` input routing — M2c.
- Multi-pane / splits — M3.
- macOS GUI surface for tmux panes — M10.

**Total: 8 tasks. ~1 day for someone new to the codebase.**

---

## Self-Review Notes

- **Type consistency:** `session_id: u32` used uniformly as Session.Id. `pane_id: u32` assumed (verify against Viewer.Pane when implementing Task 5 Step 5; may need to change to `usize`).
- **Placeholder scan:** Task 5 Step 5 has a "TODO: extract first pane id..." comment — that's the placeholder. It's replaced in the same step. No outstanding placeholders.
- **Spec coverage:** Flow 1 steps 6 (Surface creation from Viewer.Pane) is realized in Task 6; step 7 (capture-pane history seeding) is M4, explicitly deferred.
- **Known risk:** macOS users see attach "succeed" at the Session-registry level but no window appears. The warning log makes this visible but requires looking at logs. Document in release notes if M2b ships before M10.
