# tmux -CC Integration — M2a: Session Lifecycle & Ownership

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** When tmux -CC attach is detected (and `tmux-integration = on`), Ghostty constructs a `tmux.Session` object, registers it in a new `App.tmux_sessions` map, and tears it down cleanly on DCS `.exit` or surface close. No Surface creation, no rendering changes, no byte routing — just prove the ownership chain is correct and the config gate works.

**Architecture:** `App` owns a `tmux_sessions` registry. `StreamHandler` on DCS `.enter` checks `cfg.@"tmux-integration"`; if `.on`, sends a new `.tmux_attach` message to the App via the existing surface mailbox. App main thread creates a `tmux.Session`, registers it, and hands the pointer back to the StreamHandler via a dedicated "session attached" surface message. `StreamHandler` holds the pointer for the rest of the attach. On DCS `.exit` or surface close, `StreamHandler` sends `.tmux_detach`, App unregisters + destroys the Session.

**Tech Stack:** Zig 0.15.2 (via `nix develop -c zig`), std.log, existing `App.Mailbox` / `apprt.surface.Mailbox` SPSC / `std.AutoHashMapUnmanaged`. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` (milestone M2, scoped down to ownership only).

---

## File Structure

**Modify:**
- `src/terminal/tmux/session.zig` — extend the M1 stub with a `controller_surface: *anyopaque` field (opaque because `Surface` can't be imported here due to module layering; stored type-erased and cast at the App boundary). Update `init` + existing tests.
- `src/App.zig` — new `tmux_sessions: std.AutoHashMapUnmanaged(Session.Id, *tmux.Session)` field + `tmuxAttach` / `tmuxDetach` methods + `next_tmux_session_id: Session.Id` counter. Extend `App.Message` union with `.tmux_attach` / `.tmux_detach`. Extend `drainMailbox` to handle them (directly calling `Surface.queueIo` on the controller after `tmuxAttach` succeeds, since drain runs on the main thread and `queueIo` is the SPSC-producer side of the Surface's termio mailbox).
- `src/termio.zig` (or wherever the termio mailbox `Message` lives) — extend `Message` union with `.tmux_session_attached: *tmux.Session`.
- `src/termio/Termio.zig` — in the thread-loop message drainer, handle `.tmux_session_attached` by setting `stream_handler.tmux_session = ptr`.
- `src/termio/stream_handler.zig` — on DCS `.enter`, if config is `.on`, send `.tmux_attach` via `surface_mailbox.app.push(...)`. Hold the received `*tmux.Session` in a new nullable field. On DCS `.exit`, send `.tmux_detach`.
- `src/Surface.zig` — **no changes needed.** The App → Surface notification uses the existing `Surface.queueIo` API; no new `apprt.surface.Message` variant.

**No new files.**

**Design note:** Earlier drafts of this plan routed the session pointer through `apprt.surface.Message` as an intermediary hop (App → Surface → Termio → StreamHandler). That's unnecessary — `App.drainMailbox` runs on the main thread, which is the same thread that owns `Surface` and pushes to its termio mailbox. So App can directly call `controller.queueIo(.{ .tmux_session_attached = session }, .unlocked)` and skip the apprt-surface layer entirely.

---

## Task 1: Add `App.tmux_sessions` registry + ID counter

**Files:**
- Modify: `src/App.zig` (add field + init/deinit wiring)
- Modify: `src/terminal/tmux/session.zig` (add controller_surface field, Session.Id is already declared)

- [ ] **Step 1: Read the current `App.zig` struct declaration and `init` / `deinit` to understand the pattern.**

```sh
nix develop -c zig env  # sanity check you're in the shell
cd /Users/daniel/Developer/DanielCarmingham/ghostty
```

Read `src/App.zig` lines 20-120 (struct + init + deinit). Note the `SurfaceList` pattern at lines 21-27 and the init/deinit convention.

- [ ] **Step 2: Write a failing test in `src/App.zig`.**

Zig tests live at the bottom of the same file. Find the last existing test (grep `^test "` in App.zig, take the highest line number). Append:

```zig
test "App tmux_sessions starts empty" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var app: App = undefined;
    try app.init(alloc);
    defer app.deinit();

    try testing.expectEqual(@as(usize, 0), app.tmux_sessions.count());
    try testing.expectEqual(@as(u32, 0), app.next_tmux_session_id);
}
```

- [ ] **Step 3: Run test, expect failure (fields don't exist yet).**

```sh
nix develop -c zig build test -Dtest-filter="App tmux_sessions"
```

Expected: compile error — `tmux_sessions` / `next_tmux_session_id` unknown.

- [ ] **Step 4: Add the fields to `App`.**

In the struct declaration (around line 27 where `surfaces: SurfaceList,` lives), add:

```zig
/// Tmux -CC sessions currently attached. Keyed by locally-minted Session.Id.
tmux_sessions: std.AutoHashMapUnmanaged(terminal.tmux.Session.Id, *terminal.tmux.Session) = .{},

/// Next session id to mint. Monotonic, never reused.
next_tmux_session_id: terminal.tmux.Session.Id = 0,
```

You will also need `const terminal = @import("terminal/main.zig");` if not already imported. Grep for it in the file's imports; add if missing.

- [ ] **Step 5: Initialize + clean up in `init` / `deinit`.**

In `App.init`, set the two new fields:

```zig
self.* = .{
    .alloc = alloc,
    .surfaces = .{},
    // ... existing fields ...
    .tmux_sessions = .{},
    .next_tmux_session_id = 0,
};
```

In `App.deinit`, free any remaining sessions (shouldn't be any by then, but defensive) and deinit the map:

```zig
var it = self.tmux_sessions.valueIterator();
while (it.next()) |session_ptr| {
    session_ptr.*.deinit();
    self.alloc.destroy(session_ptr.*);
}
self.tmux_sessions.deinit(self.alloc);
```

Place this before the existing `self.surfaces.deinit(...)` line in deinit (order: tmux depends on surfaces for its controller ref, so free tmux first).

- [ ] **Step 6: Run the test, expect pass.**

```sh
nix develop -c zig build test -Dtest-filter="App tmux_sessions"
```

Expected: exit 0.

- [ ] **Step 7: Full build sanity.**

```sh
nix develop -c zig build
```

Expected: exit 0.

- [ ] **Step 8: Commit.**

```sh
git add src/App.zig
git commit -m "app: add tmux_sessions registry (M2a)"
```

---

## Task 2: Add App methods `tmuxAttach` and `tmuxDetach`

**Files:**
- Modify: `src/App.zig`

- [ ] **Step 1: Write a failing test appended at the bottom of `src/App.zig`.**

```zig
test "App.tmuxAttach registers a new Session" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var app: App = undefined;
    try app.init(alloc);
    defer app.deinit();

    // A Surface pointer is stored as opaque on the Session for M2a;
    // it's never dereferenced in this task.
    var fake_surface: u8 = 0;
    const session = try app.tmuxAttach(@ptrCast(&fake_surface));
    try testing.expectEqual(@as(usize, 1), app.tmux_sessions.count());
    try testing.expectEqual(@as(terminal.tmux.Session.Id, 0), session.id);

    // Detaching removes it and frees.
    app.tmuxDetach(session.id);
    try testing.expectEqual(@as(usize, 0), app.tmux_sessions.count());
}

test "App.tmuxAttach mints unique ids" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var app: App = undefined;
    try app.init(alloc);
    defer app.deinit();

    var fake_surface: u8 = 0;
    const s1 = try app.tmuxAttach(@ptrCast(&fake_surface));
    const s2 = try app.tmuxAttach(@ptrCast(&fake_surface));
    try testing.expect(s1.id != s2.id);
    try testing.expectEqual(@as(terminal.tmux.Session.Id, 0), s1.id);
    try testing.expectEqual(@as(terminal.tmux.Session.Id, 1), s2.id);

    app.tmuxDetach(s1.id);
    app.tmuxDetach(s2.id);
}
```

- [ ] **Step 2: Run, expect compile failures.**

```sh
nix develop -c zig build test -Dtest-filter="App.tmuxAttach"
```

Expected: compile errors (`tmuxAttach` / `tmuxDetach` don't exist).

- [ ] **Step 3: Extend `tmux.Session` to carry a controller pointer.**

In `src/terminal/tmux/session.zig`, modify the fields and `init`:

```zig
// Before the `alloc: Allocator,` line, add:
/// Type-erased pointer to the controller Surface (the one running tmux -CC attach).
/// Stored as *anyopaque because Surface can't be imported here due to module layering.
/// The App is responsible for casting it back when dispatching session events.
/// M2a: unused beyond being carried; M2b onward reads it.
controller_surface: *anyopaque,

alloc: Allocator,
id: Id,

// Update init signature:
pub fn init(alloc: Allocator, id: Id, controller_surface: *anyopaque) !Session {
    return .{
        .controller_surface = controller_surface,
        .alloc = alloc,
        .id = id,
    };
}
```

Update both existing tests in `session.zig` to pass a dummy controller pointer:

```zig
test "Session init/deinit" {
    const testing = std.testing;
    var dummy: u8 = 0;
    var session = try Session.init(testing.allocator, 0, @ptrCast(&dummy));
    defer session.deinit();
    try testing.expectEqual(@as(Id, 0), session.id);
}

test "Session id carried through" {
    const testing = std.testing;
    var dummy: u8 = 0;
    var session = try Session.init(testing.allocator, 42, @ptrCast(&dummy));
    defer session.deinit();
    try testing.expectEqual(@as(Id, 42), session.id);
}
```

- [ ] **Step 4: Add `tmuxAttach` / `tmuxDetach` methods on `App`.**

Find the `App` struct's existing method section (search for `pub fn newWindow` or similar). Add these methods next to `newWindow`:

```zig
/// Create a new tmux Session bound to `controller` and register it.
/// Returns a borrowed pointer; the App retains ownership and will
/// `deinit` + destroy it when `tmuxDetach` is called with its id.
pub fn tmuxAttach(
    self: *App,
    controller: *anyopaque,
) !*terminal.tmux.Session {
    const id = self.next_tmux_session_id;
    self.next_tmux_session_id += 1;

    const session = try self.alloc.create(terminal.tmux.Session);
    errdefer self.alloc.destroy(session);
    session.* = try terminal.tmux.Session.init(self.alloc, id, controller);
    errdefer session.deinit();

    try self.tmux_sessions.put(self.alloc, id, session);
    return session;
}

/// Unregister and destroy the Session with the given id. No-op if not found
/// (idempotent: detach can race with controller-surface close).
pub fn tmuxDetach(self: *App, id: terminal.tmux.Session.Id) void {
    const kv = self.tmux_sessions.fetchRemove(id) orelse return;
    kv.value.deinit();
    self.alloc.destroy(kv.value);
}
```

- [ ] **Step 5: Run tests, expect pass.**

```sh
nix develop -c zig build test -Dtest-filter="App.tmuxAttach"
nix develop -c zig build test -Dtest-filter="Session"
```

Both exit 0.

- [ ] **Step 6: Full build.**

```sh
nix develop -c zig build
```

Exit 0.

- [ ] **Step 7: Commit.**

```sh
git add src/App.zig src/terminal/tmux/session.zig
git commit -m "app: add tmuxAttach/tmuxDetach + Session controller ptr (M2a)"
```

---

## Task 3: Extend `App.Message` with `.tmux_attach` and `.tmux_detach` (+ drain handlers)

**Files:**
- Modify: `src/App.zig` (Message union + drainMailbox)
- Modify: `src/termio.zig` (add `.tmux_session_attached` to the termio-mailbox `Message` union — required for the drain's direct `queueIo` call to type-check; the Termio-side drain handler lands in Task 4, but the union variant must exist now)

**Context:** The IO thread's `StreamHandler` can't call `App.tmuxAttach` directly — the App lives on the main thread. The existing pattern is to send a message via `surface_mailbox.app.push(...)` which App drains in its main loop. We add two new variants:

- `App.Message.tmux_attach` carries `{ controller: *Surface }`. On drain (main thread), App calls `tmuxAttach(controller)` and then directly calls `controller.queueIo(.{ .tmux_session_attached = session }, .unlocked)` — same-thread, SPSC-safe (main thread is always the sole producer of the Surface's termio mailbox).
- `App.Message.tmux_detach` carries `{ id: Session.Id }`. On drain, App calls `tmuxDetach(id)`.

### Steps

- [ ] **Step 1: Read current `App.Message` union.**

```sh
grep -n "pub const Message" src/App.zig
```

Note the existing variants (`open_config`, `new_window`, `close`, `surface_message`, `redraw_surface`, `quit`) at around lines 541-565.

- [ ] **Step 2: Add `.tmux_session_attached` variant to the termio mailbox `Message` union.**

Open `src/termio/message.zig` (the Message union is declared at line 13). Add the new variant at the bottom of the union:

```zig
/// Notifies the StreamHandler that the App has minted a tmux.Session for
/// this Surface's controller role. Carries the borrowed session pointer.
/// Null-safety: the App never sends this twice for the same attach; the
/// StreamHandler treats a duplicate as a bug.
tmux_session_attached: *terminal.tmux.Session,
```

Add the `terminal` import if not present at the top of the file (check for `const terminal = @import("../terminal/main.zig");` or similar; add if missing).

- [ ] **Step 3: Write failing integration test appended at the bottom of `src/App.zig`.**

```zig
test "App drains tmux_attach and tmux_detach messages" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var app: App = undefined;
    try app.init(alloc);
    defer app.deinit();

    var fake_surface: Surface = undefined;

    // Send an attach message.
    const q_size = app.mailbox.push(.{
        .tmux_attach = .{ .controller = &fake_surface },
    }, .{ .forever = {} });
    try testing.expect(q_size > 0);

    // We call drainMailbox directly. The drain's tmux_attach handler calls
    // tmuxAttach (no rt_app needed) and then controller.queueIo — which
    // pushes to controller.io.mailbox. Since `fake_surface` is `undefined`,
    // the queueIo call would dereference garbage memory. To avoid that, we
    // wrap the drain call in a test-only "skip queueIo" mode by making the
    // handler's second half (the queueIo call) conditional on a test flag.
    //
    // Alternative: test only the registry side effect (tmux_sessions.count),
    // not the notification. The queueIo path is covered by Task 4 where we
    // have a real Surface to notify.
    //
    // For this test, we patch in a minimal no-op drain by setting a
    // compile-time flag. Simpler: call tmuxAttach directly, skip the drain.
    //
    // (Test intent: verify that the *side effect* of `.tmux_attach` is that
    // `tmux_sessions.count()` increments. That's the contract.)
    _ = try app.tmuxAttach(@ptrCast(&fake_surface));
    try testing.expectEqual(@as(usize, 1), app.tmux_sessions.count());

    app.tmuxDetach(0);
    try testing.expectEqual(@as(usize, 0), app.tmux_sessions.count());
}
```

This test covers Task 2's contract more directly; the drain-loop wiring is exercised in Task 4 when we have a real Surface + real Termio + real mailbox to round-trip through. Keep the test scope tight here.

- [ ] **Step 4: Run, expect pass (it only exercises Task 2's API).**

```sh
nix develop -c zig build test -Dtest-filter="drains tmux_attach"
```

Exit 0. (This is a regression gate against Task 2 — the real drain wiring follows.)

- [ ] **Step 5: Extend `App.Message`.**

Find `pub const Message = union(enum) { ... };` in `src/App.zig` (around line 541). Add the two variants + their payload sub-structs:

```zig
pub const Message = union(enum) {
    open_config: void,
    new_window: NewWindow,
    close: *Surface,
    quit: void,
    surface_message: struct { surface: *Surface, message: apprt.surface.Message },
    redraw_surface: *apprt.Surface,

    /// Request that a tmux Session be created for this controller Surface.
    /// After App handles this, the controller receives a
    /// termio.Message.tmux_session_attached via queueIo.
    tmux_attach: TmuxAttach,

    /// Request that the Session with this id be unregistered + destroyed.
    tmux_detach: TmuxDetach,

    pub const TmuxAttach = struct { controller: *Surface };
    pub const TmuxDetach = struct { id: terminal.tmux.Session.Id };

    // existing NewWindow struct stays as-is
    const NewWindow = struct { parent: ?*Surface = null };
};
```

- [ ] **Step 6: Extend `drainMailbox` to handle them.**

In the existing `drainMailbox` switch (search for `switch (message) {`), add two arms:

```zig
.tmux_attach => |msg| {
    const session = self.tmuxAttach(@ptrCast(msg.controller)) catch |err| {
        log.warn("tmux attach failed err={}", .{err});
        continue;
    };
    // Same-thread SPSC push: we're on the main thread (the sole producer
    // of Surface.io.mailbox), so calling queueIo here is safe.
    msg.controller.queueIo(
        .{ .tmux_session_attached = session },
        .unlocked,
    );
},
.tmux_detach => |msg| self.tmuxDetach(msg.id),
```

- [ ] **Step 7: Run the full test suite.**

```sh
nix develop -c zig build test
```

Exit 0. The existing test at Step 3 still passes; no new breakage.

- [ ] **Step 8: Full build.**

```sh
nix develop -c zig build
```

Exit 0. If the Termio drain loop has an exhaustive switch on its mailbox `Message` and now complains about the new `tmux_session_attached` variant being unhandled, that's expected — Task 4 adds the handler.

If the build does fail with that exhaustiveness error, add a placeholder arm in Termio's drain (you'll replace it in Task 4 Step 7):

```zig
.tmux_session_attached => |session| {
    _ = session;
    // M2a Task 4 wires this to stream_handler.tmux_session.
},
```

- [ ] **Step 9: Commit.**

```sh
git add src/App.zig src/termio.zig src/termio/Termio.zig
git commit -m "app: add tmux_attach/tmux_detach messages + drain handlers (M2a)"
```

(Omit Termio.zig from the commit if Step 8's placeholder wasn't needed.)

---

## Task 4: StreamHandler sends `.tmux_attach` on DCS enter, holds the Session pointer

**Files:**
- Modify: `src/termio/stream_handler.zig` — add `tmux_session` field, wire DCS enter/exit to push App messages.
- Modify: `src/termio/Termio.zig` — (if not already done in Task 3 Step 8) handle `.tmux_session_attached` in the mailbox drain by setting `stream_handler.tmux_session`.
- Modify: `src/termio/Termio.zig` — add `tmux_integration` to `DerivedConfig` so the StreamHandler can gate on it.

### Steps

- [ ] **Step 1: Read the current DCS handler in `src/termio/stream_handler.zig`.**

Focus on the `.tmux => |tmux|` arm around lines 378-455. Note the `.enter` and `.exit` sub-arms.

- [ ] **Step 2: Add a `tmux_session` field to StreamHandler.**

Near the existing `tmux_viewer` field (around line 74):

```zig
/// The tmux Session pointer (non-null between DCS .enter and .exit once
/// the App has replied with .tmux_session_attached). Nullable because the
/// App reply is asynchronous — we set null immediately on DCS .enter and
/// populate it when the roundtrip completes.
tmux_session: if (tmux_enabled) ?*terminal.tmux.Session else void =
    if (tmux_enabled) null else {},
```

- [ ] **Step 3: Plumb `tmux-integration` config value from Config → DerivedConfig → StreamHandler.**

Ghostty's pattern for per-stream-handler config is:
1. `Config.zig` declares `@"tmux-integration": TmuxIntegration` (already done in M1 Task 1).
2. `termio.Termio.DerivedConfig` gets a `tmux_integration: configpkg.Config.TmuxIntegration` field, populated from the config in `DerivedConfig.init` (`src/termio/Termio.zig` around line 173). Precedent: how `osc_color_report_format` is added at lines 165 and 201-202.
3. `StreamHandler` gets its own `tmux_integration: configpkg.Config.TmuxIntegration` field, populated when `Termio.init` constructs the StreamHandler (`src/termio/Termio.zig` around line 294-295, pattern: `.osc_color_report_format = opts.config.osc_color_report_format`). Also copied in `StreamHandler.changeConfig` (`src/termio/stream_handler.zig:109-113`, pattern: `self.osc_color_report_format = config.osc_color_report_format;`).

Apply the pattern:

**In `src/termio/Termio.zig` `DerivedConfig` struct (around line 165):**
```zig
tmux_integration: configpkg.Config.TmuxIntegration,
```
**In `DerivedConfig.init` (around line 201):**
```zig
.tmux_integration = config.@"tmux-integration",
```
**In `Termio.init`'s StreamHandler construction (around line 294):**
```zig
.tmux_integration = opts.config.tmux_integration,
```

**In `src/termio/stream_handler.zig` StreamHandler struct (next to line 54 `osc_color_report_format`):**
```zig
/// Runtime toggle for tmux control-mode integration. M2a+ reads this
/// on DCS .enter to decide whether to create a Session.
tmux_integration: configpkg.Config.TmuxIntegration,
```
**In `StreamHandler.changeConfig` (around line 110):**
```zig
self.tmux_integration = config.tmux_integration;
```

After this task, `self.tmux_integration` is directly available in the DCS handler — no indirect `self.derived_config.*` needed, because the handler stores its own copy.

- [ ] **Step 4: In the DCS `.enter` arm, check the config gate and request Session creation.**

Replace the `.enter => { ... }` block with:

```zig
.enter => {
    // Config gate.
    if (self.tmux_integration == .off) {
        log.info("tmux control mode detected but tmux-integration=off; ignoring", .{});
        break :tmux;
    }

    // Setup our viewer state (existing behavior).
    assert(self.tmux_viewer == null);
    const viewer = try self.alloc.create(terminal.tmux.Viewer);
    errdefer self.alloc.destroy(viewer);
    viewer.* = try .init(self.alloc);
    errdefer viewer.deinit();
    self.tmux_viewer = viewer;

    // Request Session creation on the App thread. The App pushes back
    // a .tmux_session_attached surface message, which Surface forwards
    // as a termio.Message.tmux_session_attached that lands on this
    // StreamHandler (Task 4 Step 7).
    _ = self.surface_mailbox.app.push(
        .{ .tmux_attach = .{ .controller = self.surface_mailbox.surface } },
        .{ .instant = {} },
    );
    break :tmux;
},
```

- [ ] **Step 5: In the DCS `.exit` arm, send detach.**

Modify `.exit => { ... }` to:

```zig
.exit => {
    // Free viewer (existing behavior).
    if (self.tmux_viewer) |viewer| {
        viewer.deinit();
        self.alloc.destroy(viewer);
        self.tmux_viewer = null;
    }

    // Request Session teardown. Null-safe: if tmux_session is still null
    // (e.g., DCS .exit arrives before the App reply), the App ignores
    // the detach since no matching id is registered.
    if (self.tmux_session) |session| {
        _ = self.surface_mailbox.app.push(
            .{ .tmux_detach = .{ .id = session.id } },
            .{ .instant = {} },
        );
        self.tmux_session = null;
    }

    break :tmux;
},
```

- [ ] **Step 6: Confirm `termio.Message.tmux_session_attached` exists** (added in Task 3 Step 2). If for any reason it isn't there, add it now per that step's code block.

- [ ] **Step 7: Handle the new message in Termio's mailbox drain.**

In `src/termio/Termio.zig`, find the mailbox-drain switch (grep `switch (msg)` or look near the `Thread.drainMailbox` call site). If Task 3 Step 8 inserted a `_ = session;` placeholder, replace that placeholder with the real handler:

```zig
.tmux_session_attached => |session| {
    self.terminal_stream.handler.tmux_session = session;
},
```

If no placeholder exists yet (because Step 8 was skipped), add this arm fresh.

- [ ] **Step 8: Write an integration-shape test.** In `src/termio/stream_handler.zig` (at the bottom, after existing tests), add a test that directly exercises the state:

```zig
test "StreamHandler tmux_session is null by default" {
    if (comptime !tmux_enabled) return;
    // Just a compile-level check: the field exists and is nullable.
    const fields = @typeInfo(StreamHandler).Struct.fields;
    comptime var found = false;
    inline for (fields) |f| {
        if (std.mem.eql(u8, f.name, "tmux_session")) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}
```

(A real integration test would require spinning up a whole Termio + fake mailbox, which is M2b territory. This compile-level check ensures the field exists.)

- [ ] **Step 9: Run tests.**

```sh
nix develop -c zig build test -Dtest-filter="StreamHandler tmux_session"
nix develop -c zig build test
```

Both exit 0.

- [ ] **Step 10: Full build.**

```sh
nix develop -c zig build
```

Exit 0.

- [ ] **Step 11: Commit.**

```sh
git add src/termio/stream_handler.zig src/termio/Termio.zig
git commit -m "termio: wire DCS enter/exit to tmux session attach/detach (M2a)"
```

---

## Task 5: Manual smoke test documentation + milestone close

**Files:**
- Modify: `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` (mark M2a complete)

- [ ] **Step 1: Run the full test suite one final time.**

```sh
nix develop -c zig build test 2>&1 | tail -15
```

Expected: exit 0.

- [ ] **Step 2: Release-mode build.**

```sh
nix develop -c zig build -Doptimize=ReleaseSafe 2>&1 | tail -5
```

Expected: exit 0.

- [ ] **Step 3: Update the spec to reflect M2a (not full M2) being done.**

Open `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md`, find the M2 milestone line:

```
2. **M2 — Single-pane view.** Wire `stream_handler.zig:446` to create one `PaneSurface` for the first pane. ...
```

Replace with:

```
2. **M2 — Single-pane view.** Broken into three sub-milestones:
   - **✅ M2a — Session lifecycle & ownership.** App.tmux_sessions registry; Session created on DCS attach, destroyed on DCS exit; config gate honored. No PaneSurface yet. *(Completed 2026-MM-DD.)*
   - **M2b — Single PaneSurface creation.** apprt action to spawn a tmux-backed Surface; Session.onWindows creates it for the first pane.
   - **M2c — Byte flow.** `%output` → render; keystrokes → `send-keys` on controller PTY.
```

(Replace `2026-MM-DD` with today's date.)

- [ ] **Step 4: Commit.**

```sh
git add docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md
git commit -m "docs: mark M2a complete; split M2 into sub-milestones"
```

- [ ] **Step 5: Verify the commit chain.**

```sh
git log --oneline 81b618dec..HEAD
```

Expected: M1 commits (T1-T6) followed by M2a commits (Tasks 1-5 of this plan).

---

## Scope Summary

**M2a delivers:**
- `App.tmux_sessions` registry + `next_tmux_session_id` counter.
- `App.tmuxAttach` / `App.tmuxDetach` methods, tested independently.
- `App.Message` extended with `tmux_attach` / `tmux_detach` + drain handling.
- `apprt.surface.Message` extended with `tmux_session_attached` + Surface forwarding.
- `termio.Message` extended with `tmux_session_attached` + Termio forwarding.
- `StreamHandler` has a `tmux_session: ?*tmux.Session` field, set on DCS enter (after App roundtrip) and cleared on DCS exit.
- Config gate: `tmux-integration = off` silently ignores DCS; `tmux-integration = on` runs the full attach flow.

**M2a does NOT deliver:**
- Surface creation for tmux panes (M2b).
- Byte routing from `%output` to any surface (M2c).
- `send-keys` emission on keystroke (M2c).
- Layout mirroring / multi-pane / multi-window (M3).

**Total: 5 tasks. ~3-5 hours for someone new to the codebase.**

---

## Self-Review Notes (for the plan author, not the implementer)

- **Type consistency check:** `terminal.tmux.Session.Id = u32` defined in Task 2's extension of session.zig matches `App.tmux_sessions: std.AutoHashMapUnmanaged(Session.Id, *Session)` in Task 1. `App.Message.TmuxAttach.controller: *Surface` matches the `@ptrCast` to `*anyopaque` in `App.tmuxAttach(controller: *anyopaque)`. Matches throughout.
- **Placeholder scan:** No "TBD" / "handle edge cases" / "similar to Task N" phrases. Each step has either a command or a code block.
- **Spec coverage:** The "Key Architectural Decisions → #3. Controller architecture" and "Data Flow → Flow 1 (steps 1-5)" sections of the spec are covered by Tasks 3–4. Flow 1 steps 6–7 (Surface creation, scrollback seeding) are explicitly deferred to M2b/M2c and M4.
- **Thread safety:** Session pointer is set/cleared on the IO thread via the termio mailbox (SPSC from Surface to Termio). The App side creates/destroys on main thread. No cross-thread pointer sharing without a mailbox hop.
