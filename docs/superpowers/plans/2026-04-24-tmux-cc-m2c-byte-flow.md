# tmux -CC Integration — M2c: Bidirectional Byte Flow

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the M2b tmux-backed Surface actually render tmux output and accept keystrokes. `%output` bytes from tmux arrive at the Viewer → Session → the right PaneSurface's Termio.processOutput; user keystrokes in that Surface → Tmux.queueWrite → Session → controller Surface → tmux server as `send-keys`.

**Architecture:** `Session` gets a `pane_termios: std.AutoHashMap(pane_id, *termio.Termio)` map. `Surface.initTmux` registers its `*Termio` with the session at the end of init. When the Viewer emits a `.output` action, StreamHandler calls `session.routeOutput(pane_id, bytes)` which calls the target `Termio.processOutput(bytes)` (thread-safe; takes the mutex internally). For input: `Tmux.queueWrite` formats `send-keys -t %<id> -H <hex>\n` and posts `App.Message.tmux_send_command` (allocator-owned bytes); App drain-thread calls `controller.queueIo(.write_alloc, bytes)` so the controller's Exec backend writes to the tmux control PTY. Uses the existing App-mailbox MPSC + Surface-queueIo SPSC pattern.

**Tech Stack:** Zig 0.15.2, `std.AutoHashMapUnmanaged`, `std.fmt.bufPrint`, existing `termio.Message.WriteReq` write path.

**Spec:** `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` (M2c sub-milestone).

---

## File Structure

**Modify:**
- `src/terminal/tmux/session.zig` — add `pane_termios` map + `registerPaneTermio` / `unregisterPaneTermio` / `routeOutput` / `sendToController` methods. Extend init + deinit.
- `src/Surface.zig` — in `initTmux`, after `initInternal` completes, call `tmux_session.registerPaneTermio(pane_id, &self.io)`. In `deinit` (or the tmux teardown path), call `unregisterPaneTermio`. A failure path during `initTmux` needs to NOT leave a dangling entry.
- `src/termio/backend/Tmux.zig` — implement `queueWrite`: format `send-keys -t %<pane_id> -l -H <hex>\n` and call `session.sendToController(bytes)`. Still a stub for `threadEnter`/`threadExit`/`focusGained`/`resize` — those arrive in M5.
- `src/App.zig` — add `App.Message.tmux_send_command: TmuxSendCommand` variant (heap-allocated bytes, session_id target). Drain: look up controller surface via `tmux_sessions.get(session_id).?.controller_surface`, cast to `*Surface`, call `controller.queueIo(.{ .write_alloc = bytes }, .unlocked)`. Transfers ownership.
- `src/termio/stream_handler.zig` — Viewer actions other than `.exit` / `.command` / `.windows` currently hit a no-op `else => {}`. Extract the `%output` action into `.output => |out| session.routeOutput(out.pane_id, out.bytes);` (actual variant name depends on `Viewer.Action` enum — verify before writing).

---

## Task 1: Session.pane_termios map + registerPaneTermio / unregisterPaneTermio

**Files:**
- Modify: `src/terminal/tmux/session.zig`

### Steps

- [ ] **Step 1: Read current Session.zig.** Note fields (controller_surface, app_mailbox_queue, app_rt_app, alloc, id).

- [ ] **Step 2: Write failing tests** at the bottom of session.zig:

```zig
test "Session registerPaneTermio tracks the termio" {
    const testing = std.testing;
    var dummy: u8 = 0;
    var session = try Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy),
        @ptrCast(&dummy),
        @ptrCast(&dummy),
    );
    defer session.deinit();

    // *anyopaque cast here is fine for the test — we only check the map.
    const fake_termio: *anyopaque = @ptrCast(&dummy);
    try session.registerPaneTermio(42, @ptrCast(fake_termio));
    try testing.expectEqual(@as(usize, 1), session.pane_termios.count());
    try testing.expect(session.pane_termios.contains(42));

    session.unregisterPaneTermio(42);
    try testing.expectEqual(@as(usize, 0), session.pane_termios.count());
}

test "Session unregisterPaneTermio is idempotent" {
    const testing = std.testing;
    var dummy: u8 = 0;
    var session = try Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy),
        @ptrCast(&dummy),
        @ptrCast(&dummy),
    );
    defer session.deinit();

    session.unregisterPaneTermio(99);  // never registered; no crash
    try testing.expectEqual(@as(usize, 0), session.pane_termios.count());
}
```

- [ ] **Step 3: Run, expect compile failure.** `nix develop -c zig build test -Dtest-filter="registerPaneTermio"` — compile errors about missing methods.

- [ ] **Step 4: Add the map field** to Session struct (alongside the other fields):

```zig
/// Per-pane Termio pointers, keyed by tmux pane id. Used to route
/// %output bytes from the Viewer to the right PaneSurface's Terminal.
/// Stored as *anyopaque to avoid a circular terminal→termio→terminal import.
pane_termios: std.AutoHashMapUnmanaged(u32, *anyopaque) = .{},
```

Add `const std = @import("std");` if not imported.

- [ ] **Step 5: Initialize + deinit.** In `Session.init`, add `.pane_termios = .{}` to the struct literal. In `Session.deinit`, add:

```zig
self.pane_termios.deinit(self.alloc);
```

Before the `_ = self;` if it's still there; or just add it.

- [ ] **Step 6: Add the methods.**

```zig
/// Register a PaneSurface's Termio so %output bytes for `pane_id` can
/// be routed. Called by Surface.initTmux after the Termio is live.
pub fn registerPaneTermio(
    self: *Session,
    pane_id: u32,
    termio_ptr: *anyopaque,
) !void {
    try self.pane_termios.put(self.alloc, pane_id, termio_ptr);
}

/// Remove a pane's Termio from the routing map. Idempotent.
/// Called when the PaneSurface is being torn down.
pub fn unregisterPaneTermio(self: *Session, pane_id: u32) void {
    _ = self.pane_termios.remove(pane_id);
}
```

- [ ] **Step 7: Run test, expect pass.** `nix develop -c zig build test -Dtest-filter="registerPaneTermio"` exit 0.

- [ ] **Step 8: Full build.** Exit 0.

- [ ] **Step 9: Commit.**

```sh
git add src/terminal/tmux/session.zig
git commit -m "tmux: Session.pane_termios map + register/unregister (M2c)"
```

---

## Task 2: Session.routeOutput — call target Termio.processOutput

**Files:**
- Modify: `src/terminal/tmux/session.zig`

### Steps

- [ ] **Step 1: Write failing test** at the bottom of session.zig. This one's harder to test cleanly because `processOutput` touches Termio state. Use a compile-level signature test:

```zig
test "Session.routeOutput signature" {
    const testing = std.testing;
    const fields = @typeInfo(Session).Struct.decls;
    comptime var found = false;
    inline for (fields) |d| {
        if (std.mem.eql(u8, d.name, "routeOutput")) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}
```

- [ ] **Step 2: Run, expect fail.** `nix develop -c zig build test -Dtest-filter="routeOutput"` — fail because method doesn't exist.

- [ ] **Step 3: Add the method.** Inside Session (any position after `unregisterPaneTermio`):

```zig
/// Route a tmux %output payload to the target pane's Termio. Looks up
/// the registered Termio by pane_id and calls processOutput on it —
/// which acquires its own mutex, so this is safe to call from any
/// thread. No-op if the pane isn't registered (e.g., %output arrives
/// before Surface.initTmux finishes, or after unregister).
pub fn routeOutput(self: *Session, pane_id: u32, bytes: []const u8) void {
    const opaque_ptr = self.pane_termios.get(pane_id) orelse {
        log.info(
            "tmux routeOutput: no termio registered for pane {d}; dropping {d} bytes",
            .{ pane_id, bytes.len },
        );
        return;
    };

    // Cast back to *termio.Termio. We import termio lazily to keep
    // this module's top-level imports free of a termio dependency.
    const termio = @import("../../termio.zig");
    const termio_ptr: *termio.Termio = @ptrCast(@alignCast(opaque_ptr));
    termio_ptr.processOutput(bytes);
}

const log = std.log.scoped(.tmux_session);
```

(If a `log` declaration already exists elsewhere in session.zig, don't duplicate — reuse.)

- [ ] **Step 4: Run test.** `nix develop -c zig build test -Dtest-filter="routeOutput"` exit 0.

- [ ] **Step 5: Full build.** Exit 0.

- [ ] **Step 6: Commit.** `git commit -m "tmux: Session.routeOutput forwards bytes to pane Termio (M2c)"`.

---

## Task 3: Wire Surface.initTmux to register its Termio with the Session

**Files:**
- Modify: `src/Surface.zig` — at the end of `initTmux`, register. In the Surface's teardown path (`deinit`), unregister.

### Steps

- [ ] **Step 1: Locate the end of `initTmux`.** Should be after the `initInternal` call.

- [ ] **Step 2: Add registration + errdefer.**

After the successful `initInternal` call, add:

```zig
// Register this Termio with the Session so %output bytes for our
// pane id get routed to our Terminal. If this fails, tear down the
// whole Surface (we can't useful-ly operate without routing).
errdefer self.io.deinit();  // already covered by initInternal's errdefers? verify
try tmux_session.registerPaneTermio(tmux_pane_id, @ptrCast(&self.io));
errdefer tmux_session.unregisterPaneTermio(tmux_pane_id);

// Remember the registration so deinit can unregister.
self.tmux_pane = .{
    .session = tmux_session,
    .pane_id = tmux_pane_id,
};
```

And add a corresponding field to the `Surface` struct:

```zig
/// Set when this Surface is tmux-backed. Used by deinit to
/// unregister from the Session's pane_termios map. null for
/// exec-backed surfaces.
tmux_pane: ?struct {
    session: *terminal.tmux.Session,
    pane_id: u32,
} = null,
```

- [ ] **Step 3: Update `Surface.deinit`** to unregister if tmux-backed. Find `pub fn deinit` and before or alongside the existing teardown:

```zig
if (self.tmux_pane) |tp| {
    tp.session.unregisterPaneTermio(tp.pane_id);
    self.tmux_pane = null;
}
```

(Order doesn't critically matter — unregister just removes a map entry; Termio itself is deinit'd later.)

- [ ] **Step 4: Build + test.** `nix develop -c zig build` and `zig build test` both exit 0.

- [ ] **Step 5: Commit.** `git commit -m "surface: register tmux Termio with Session in initTmux (M2c)"`.

---

## Task 4: Wire StreamHandler's `.output` Viewer action to Session.routeOutput

**Files:**
- Modify: `src/termio/stream_handler.zig` — the Viewer action switch has `.exit`, `.command`, `.windows`. Verify the actual variant name for byte output (could be `.output`, `.pane_output`, etc.).

### Steps

- [ ] **Step 1: Find the Viewer.Action enum.**

```sh
grep -n "pub const Action =" src/terminal/tmux/viewer.zig | head
```

Read the variants. For M2c we need whichever carries pane_id + bytes. Likely `.output: struct { pane_id: u32, bytes: []const u8 }` or similar. Note the exact variant name and payload shape.

- [ ] **Step 2: Inspect the current switch in stream_handler.zig.** It's the loop around line 464-492. There's probably an `else => {}` catch-all or specific missing variants.

- [ ] **Step 3: Add a routing arm.**

```zig
.output => |out| {
    if (self.tmux_session) |session| {
        session.routeOutput(out.pane_id, out.bytes);
    } else {
        log.warn(
            "tmux output for pane {d} arrived before session pointer; dropping {d} bytes",
            .{ out.pane_id, out.bytes.len },
        );
    }
},
```

**Adapt variant name and field names to match `Viewer.Action`** — inspect it in Step 1 and adjust.

- [ ] **Step 4: Build + test.** Both exit 0.

- [ ] **Step 5: Commit.** `git commit -m "termio: route tmux Viewer .output actions to Session.routeOutput (M2c)"`.

---

## Task 5: Tmux.queueWrite — format send-keys and call Session.sendToController

**Files:**
- Modify: `src/termio/backend/Tmux.zig` — implement `queueWrite` (currently a no-op).
- Modify: `src/terminal/tmux/session.zig` — add `sendToController` method.
- Modify: `src/App.zig` — add `.tmux_send_command` Message variant + drain handler.

### Steps

- [ ] **Step 1: Add `sendToController` on Session.** Posts a heap-allocated byte slice to the App mailbox:

```zig
/// Emit a raw tmux control-mode command on the controller PTY.
/// Allocates a copy of `bytes` on the Session allocator; ownership
/// transfers to the App.Message, which frees after the controller
/// consumes it. Called from IO-thread contexts (Tmux.queueWrite),
/// so uses the App MPSC mailbox.
pub fn sendToController(self: *Session, bytes: []const u8) !void {
    const copy = try self.alloc.dupe(u8, bytes);
    errdefer self.alloc.free(copy);

    // Lazy-import App to avoid module cycle.
    const App = @import("../../App.zig");
    const app_rt: *@import("../../apprt.zig").App = @ptrCast(@alignCast(self.app_rt_app));
    _ = app_rt;

    const queue: *App.Mailbox.Queue = @ptrCast(@alignCast(self.app_mailbox_queue));
    _ = queue.push(.{
        .tmux_send_command = .{
            .session_id = self.id,
            .bytes = copy,
        },
    }, .{ .instant = {} });
}
```

Note: the exact `Queue` type path may differ. Use the same casting pattern already in Session for `tmux_new_window_request`.

- [ ] **Step 2: Add `App.Message.tmux_send_command` + drain handler.**

```zig
tmux_send_command: TmuxSendCommand,

// nested struct:
pub const TmuxSendCommand = struct {
    session_id: terminal.tmux.Session.Id,
    /// Owned bytes to write to the controller PTY. The drain handler
    /// frees these via the write_alloc termio message path.
    bytes: []u8,
};
```

Drain arm:

```zig
.tmux_send_command => |msg| {
    defer self.alloc.free(msg.bytes);  // in case early-return paths don't transfer
    const session = self.tmux_sessions.get(msg.session_id) orelse {
        log.warn("tmux_send_command: session {d} not found; dropping", .{msg.session_id});
        continue;
    };
    const controller: *Surface = @ptrCast(@alignCast(session.controller_surface));
    // Hand ownership of bytes over. The write_alloc variant expects
    // an allocator-owned slice.
    controller.queueIo(
        .{ .write_alloc = msg.bytes },
        .unlocked,
    );
    // If queueIo succeeds, ownership is transferred — don't double-free.
    // Clear the bytes field so the defer above is a no-op.
    msg.bytes = &[_]u8{};  // may not be mutable — alternative: use a flag or restructure
},
```

The `defer free` + ownership-transfer dance is awkward. Cleaner: let `queueIo` always take ownership of `write_alloc` slices; the defer only runs on the early-return path:

```zig
.tmux_send_command => |msg| {
    const session = self.tmux_sessions.get(msg.session_id) orelse {
        log.warn("tmux_send_command: session {d} not found; dropping {d} bytes", .{msg.session_id, msg.bytes.len});
        self.alloc.free(msg.bytes);
        continue;
    };
    const controller: *Surface = @ptrCast(@alignCast(session.controller_surface));
    controller.queueIo(.{ .write_alloc = msg.bytes }, .unlocked);
    // No free here — ownership transferred.
},
```

(Verify: does `termio.Message.write_alloc` actually free the bytes after writing? Check `src/termio/message.zig` for comments or the write-handling code in `Exec.queueWrite`.)

- [ ] **Step 3: Implement Tmux.queueWrite.** Replace the no-op body:

```zig
pub fn queueWrite(
    self: *Tmux,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = td;
    _ = linefeed;

    // tmux's `send-keys` command with -H accepts space-separated hex
    // pairs. Format: `send-keys -t %<pane_id> -l -H <hh> <hh> ... \n`
    // `-l` means literal — tmux won't interpret escape sequences as
    // tmux keybinds (so C-b stays available as a regular keystroke).

    // Budget: 2 hex chars + 1 space per input byte = 3x. Plus a fixed
    // header (~20 chars). Use a temp buffer from the passed-in alloc.
    const header_fmt = "send-keys -t %{d} -l -H";
    const header_len = std.fmt.count(header_fmt, .{self.pane_id});
    const total_len = header_len + (data.len * 3) + 1;  // +1 for trailing \n

    const buf = try alloc.alloc(u8, total_len);
    errdefer alloc.free(buf);

    var w = std.io.fixedBufferStream(buf);
    try w.writer().print(header_fmt, .{self.pane_id});
    for (data) |b| {
        try w.writer().print(" {x:0>2}", .{b});
    }
    try w.writer().writeByte('\n');
    const written = w.getWritten();

    // Hand off to the Session, which posts to the App mailbox, which
    // lands on the controller Surface's termio queue. The Session
    // allocates its own copy and frees `written` via this function's
    // caller's alloc — so we just hand the slice in, then free.
    defer alloc.free(buf);
    try self.session.sendToController(written);
}
```

(Adjust buffer sizing if there are edge cases. The `fixedBufferStream` pattern is Zig-idiomatic for this kind of format-into-buffer task.)

- [ ] **Step 4: Build + test.**

```sh
nix develop -c zig build
nix develop -c zig build test
```

Both exit 0. No new tests in this task (the interesting behavior needs a full integration test — see Task 7).

- [ ] **Step 5: Commit.** `git commit -m "termio: Tmux.queueWrite formats send-keys + Session.sendToController (M2c)"`.

---

## Task 6: Verify `termio.Message.write_alloc` frees bytes after writing

**Files:**
- Read-only: `src/termio/message.zig` and `src/termio/Exec.zig` to confirm the ownership contract.

### Context

The drain handler in Task 5 assumes `.write_alloc` causes the receiver to free the byte slice. If it doesn't, Tmux.queueWrite → Session.sendToController → App drain → controller.queueIo would leak memory every keystroke.

### Steps

- [ ] **Step 1: Inspect `termio.Message.WriteReq`.**

```sh
grep -n "write_alloc\|WriteReq" src/termio/message.zig
```

Read the surrounding context. Note the union variants: `small` (small inline buffer), `stable` (borrowed static slice, no-free), `alloc` (heap-owned, must free).

- [ ] **Step 2: Inspect `Exec.queueWrite`.**

```sh
grep -n "\\.write_alloc\\|\\.alloc\\|write_req_pool" src/termio/Exec.zig | head
```

Find the code that drains `WriteReq` messages and writes to the PTY. Verify it frees the `alloc` variant's slice after queuing for write.

- [ ] **Step 3: Based on findings, adjust Task 5's drain handler if needed.**

If `write_alloc` already owns-and-frees, Task 5's code is correct.

If NOT, we need to instead use `write_small` for short data (< N bytes) or allocate a write-request in the termio mailbox's write_req_pool directly. This requires more invasive changes to App.drainMailbox.

- [ ] **Step 4: Document the finding as a code comment in App.zig.**

Add a one-line comment above the `.tmux_send_command` drain handler:

```zig
// write_alloc transfers ownership of the slice; see Exec.zig drain path.
```

Or, if the contract is different, fix the code.

- [ ] **Step 5: Commit if changes were needed.**

```sh
git commit -m "app: confirm write_alloc ownership for tmux_send_command (M2c)"
```

If no changes, skip commit.

---

## Task 7: Integration smoke test — tmux -CC end-to-end

**Files:**
- Create: `src/terminal/tmux/session_integration_test.zig` (new test file) OR add a test block to `src/terminal/tmux/session.zig`.

### Notes

A real end-to-end test would require spinning up a tmux process, which isn't ideal for CI. The reasonable compromise: a "mock Viewer emits fake %output; verify it reaches a mock Termio" test that exercises `Session.routeOutput` + `registerPaneTermio` as a contract test.

Since `processOutput` requires a full Termio (too heavy), we use a test-only hook: define a small `*anyopaque` pointer that pretends to be a Termio and have `routeOutput` skip the cast if a test-flag is set. Actually, simpler: just verify the map lookup works (already covered in Task 1). Full integration testing happens in M8.

### Steps

- [ ] **Step 1:** Skip this task's implementation and document the gap. Add a comment in `src/terminal/tmux/session.zig` near `routeOutput`:

```zig
// Integration testing of Session.routeOutput→Termio.processOutput is
// deferred to M8 (error states), which introduces a real fake-Termio
// harness. For M2c, the map-lookup side of routing is covered by the
// Task 1 tests and manual smoke testing via `tmux -CC new-session`
// inside a running Ghostty binary on GTK.
```

- [ ] **Step 2: Commit.**

```sh
git add src/terminal/tmux/session.zig
git commit -m "tmux: note integration test deferred to M8 (M2c)"
```

---

## Task 8: Milestone wrap-up

**Files:**
- Modify: `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` — mark M2c complete.

### Steps

- [ ] **Step 1: Full test suite.** `nix develop -c zig build test` exit 0.

- [ ] **Step 2: Release build.** `nix develop -c zig build -Doptimize=ReleaseSafe` exit 0.

- [ ] **Step 3: Update spec.** Find the M2c entry and mark:

```
- **✅ M2c — Byte flow.** `%output` → `Session.routeOutput` → `Termio.processOutput`. Keystrokes → `Tmux.queueWrite` → `Session.sendToController` → App mailbox → controller `queueIo`. *(Completed 2026-MM-DD.)*
```

- [ ] **Step 4: Commit.** `git commit -m "docs: mark M2c complete"`.

---

## Scope Summary

**M2c delivers:**
- `Session.pane_termios` map + `register/unregister/routeOutput` methods.
- Surface.initTmux registers its Termio on completion; deinit unregisters.
- StreamHandler's `.output` Viewer action calls `Session.routeOutput`.
- `Tmux.queueWrite` formats `send-keys -t %<id> -l -H <hex>\n` and posts via `Session.sendToController`.
- `App.Message.tmux_send_command` variant + drain handler that routes bytes to the controller Surface's termio mailbox via `write_alloc`.

**M2c does NOT deliver:**
- Paste chunking for multi-MB payloads — command-length limits will cut pastes off at ~1 MB. M10 polish.
- Layout changes, multi-pane, multi-window — M3.
- Scrollback seeding from tmux's history — M4.
- Focus-claim / resize — M5.

**Total: 8 tasks. ~4-6 hours for someone new.**
