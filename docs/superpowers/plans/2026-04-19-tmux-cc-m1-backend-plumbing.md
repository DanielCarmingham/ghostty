# tmux -CC Integration — M1: Backend Plumbing

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a `.tmux` variant to the `termio.backend` union, introduce stub `termio.Tmux` backend and `tmux.Session` types, add a `tmux-integration` runtime config option, and wire the `// TODO` at `src/termio/stream_handler.zig:446` to log the `.windows` event. No GUI spawning, no actual pane surfaces — this milestone just proves the plumbing compiles, links, and hands control to the right place when a user types `tmux -CC attach`.

**Architecture:** The new `.tmux` variant mirrors the existing `.exec` variant structurally — same `Backend` interface (`threadEnter`, `threadExit`, `focusGained`, `resize`, `queueWrite`, `childExitedAbnormally`), but with empty/stubbed bodies. A new `tmux.Session` type is a skeleton placeholder that future milestones will flesh out; for M1 it only has `init` / `deinit`. The `stream_handler.zig:446` hole gets a `log.info` call that future milestones will replace with `Session.onWindows()`.

**Tech Stack:** Zig (Zig stdlib, `std.log`, `std.testing`, `std.heap.ArenaAllocator`). Build driven by `build.zig`. Existing `terminal.options.tmux_control_mode` build flag (synthesized from `oniguruma`) gates compilation.

**Spec:** `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md`

---

## File Structure

Each file has one clear responsibility. Small and focused.

**Create:**
- `src/terminal/tmux/session.zig` — `Session` skeleton (init/deinit + allocator + placeholder registry id). ~40 lines in M1; grows in M3+.
- `src/termio/backend/Tmux.zig` — Backend interface stub for the `.tmux` kind. Implements all 7 methods required by `termio.backend.Backend` union dispatch. ~80 lines.

**Modify:**
- `src/terminal/tmux.zig` — re-export `Session`.
- `src/termio/backend.zig` — add `.tmux` to `Kind`, `Config`, `Backend` union + its methods, `ThreadData`.
- `src/termio/main.zig` — re-export `Tmux` backend (if `termio` module exports backends by name).
- `src/config/Config.zig` — add `@"tmux-integration"` field + `TmuxIntegration` enum.
- `src/termio/stream_handler.zig:446` — replace `// TODO` with `log.info`.

**What M1 does NOT touch:**
- `src/Surface.zig` — no backend selection branch yet (that's M2).
- `src/App.zig` — no `tmux_sessions` registry yet (that's M3).
- `src/apprt/*` — no new actions yet (that's M7).

---

## Task 1: Add `TmuxIntegration` config enum + `@"tmux-integration"` field

**Files:**
- Modify: `src/config/Config.zig` (field declaration near line 2781; enum near line 8600)

- [ ] **Step 1: Locate the `shell-integration` field and its enum**

Open `src/config/Config.zig`. Confirm the existing patterns:
- Line ~2781: `@"shell-integration": ShellIntegration = .detect,`
- Line ~8600: `pub const ShellIntegration = enum { none, detect, bash, elvish, fish, nushell, zsh };`

- [ ] **Step 2: Write the failing test**

Append at the end of `src/config/Config.zig`'s test block (search for the last existing `test "..." { ... }` — around line 10487 in the current file). The idiom the file uses is `Config.default(alloc)` + direct field access; there is no `loadFromString` helper.

```zig
test "tmux-integration defaults to off" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try testing.expectEqual(TmuxIntegration.off, cfg.@"tmux-integration");
}

test "tmux-integration field can be set to on" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    cfg.@"tmux-integration" = .on;
    try testing.expectEqual(TmuxIntegration.on, cfg.@"tmux-integration");
}
```

Parsing-from-text is exercised by the CLI/file loaders and is not unit-tested per-field; the above is sufficient coverage for M1.

- [ ] **Step 3: Run the test and watch it fail**

```sh
zig build test -Dtest-filter="tmux-integration"
```

Expected: compile error — `TmuxIntegration` doesn't exist, field `@"tmux-integration"` not declared.

- [ ] **Step 4: Add the field**

Near line 2781, after the `shell-integration` field and its comment block, add:

```zig
/// Enable native tmux -CC control-mode integration. When `on`, the DCS
/// handshake from `tmux -CC attach` is recognized and Ghostty begins
/// mirroring the tmux session. Requires a build with `oniguruma`
/// (controls `tmux_control_mode`); without it, setting this to `on`
/// logs a warning at startup and has no effect.
///
/// See docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md
/// for the full design.
@"tmux-integration": TmuxIntegration = .off,
```

- [ ] **Step 5: Add the enum**

Near line 8600, after the `ShellIntegration` declaration, add:

```zig
pub const TmuxIntegration = enum {
    off,
    on,
};
```

- [ ] **Step 6: Run the tests — expect pass**

```sh
zig build test -Dtest-filter="tmux-integration"
```

Expected: both tests pass.

- [ ] **Step 7: Run the full build to catch cross-references**

```sh
zig build
```

Expected: success (no broken config consumers).

- [ ] **Step 8: Commit**

```sh
git add src/config/Config.zig
git commit -m "config: add tmux-integration option (default off)"
```

---

## Task 2: Stub `tmux.Session` type

**Files:**
- Create: `src/terminal/tmux/session.zig`
- Modify: `src/terminal/tmux.zig` (re-export)

- [ ] **Step 1: Create `src/terminal/tmux/session.zig` with a failing test shell**

Write this file:

```zig
//! tmux control-mode Session.
//!
//! A Session owns one attached `tmux -CC` client connection and is
//! responsible for coordinating the protocol Viewer, the pane-view
//! Surfaces the Session creates (M3+), and the Termio.Tmux backends
//! bound to those surfaces (M2+).
//!
//! M1: skeleton only. Holds an allocator and a locally-minted id.
//! Future milestones will add:
//!   - a *Viewer pointer (moved in from StreamHandler on attach)
//!   - pane_id -> *PaneSurface map
//!   - window_id -> *Tab map
//!   - focus-claim tracking + refresh-client dispatch
//!   - command writer API (sendKeys, splitWindow, ...)

const std = @import("std");
const Allocator = std.mem.Allocator;

const Session = @This();

/// Locally-minted session id, unique within the App process.
/// M1: always 0 until App.tmux_sessions is added in M3.
pub const Id = u32;

alloc: Allocator,
id: Id,

pub fn init(alloc: Allocator, id: Id) !Session {
    return .{
        .alloc = alloc,
        .id = id,
    };
}

pub fn deinit(self: *Session) void {
    // M1: nothing owned yet. deinit kept so callers can use
    // `defer session.deinit()` without a conditional compilation break
    // when M3 adds owned allocations.
    _ = self;
}

test "Session init/deinit" {
    const testing = std.testing;
    var session = try Session.init(testing.allocator, 0);
    defer session.deinit();
    try testing.expectEqual(@as(Id, 0), session.id);
}

test "Session id carried through" {
    const testing = std.testing;
    var session = try Session.init(testing.allocator, 42);
    defer session.deinit();
    try testing.expectEqual(@as(Id, 42), session.id);
}
```

- [ ] **Step 2: Re-export from `src/terminal/tmux.zig`**

Open `src/terminal/tmux.zig` and add the `Session` re-export. Current file:

```zig
pub const ControlParser = control.Parser;
pub const ControlNotification = control.Notification;
pub const Layout = layout.Layout;
pub const Viewer = @import("tmux/viewer.zig").Viewer;

test {
    @import("std").testing.refAllDecls(@This());
}
```

Add after the `Viewer` line:

```zig
pub const Session = @import("tmux/session.zig");
```

This matches the idiom already used for `termio.Exec` in `src/termio.zig:25` (which imports `Exec.zig`, a file that declares `const Exec = @This();`). Callers write `terminal.tmux.Session.init(...)` — the module-as-struct resolves to the Session type via `@This()`.

- [ ] **Step 3: Run the tests**

```sh
zig build test -Dtest-filter="Session"
```

Expected: both tests pass. `refAllDecls` in `tmux.zig` pulls in the new file's tests.

- [ ] **Step 4: Verify the full build**

```sh
zig build
```

Expected: success.

- [ ] **Step 5: Commit**

```sh
git add src/terminal/tmux/session.zig src/terminal/tmux.zig
git commit -m "terminal/tmux: add Session skeleton (M1 stub)"
```

---

## Task 3: Stub `termio.Tmux` backend

**Files:**
- Create: `src/termio/backend/Tmux.zig`

**Context:** This file must implement the same method signatures `termio.Exec` exposes, so that the upcoming `Backend` union (Task 4) can dispatch to it. See `src/termio/Exec.zig` for reference signatures — this task mirrors them but with stub bodies.

- [ ] **Step 1: Confirm `src/termio/backend/` exists, or create it**

```sh
ls src/termio/backend 2>/dev/null || mkdir -p src/termio/backend
```

If the directory didn't already exist, note that this change introduces a new subdirectory; future tmux backend splits (e.g., writer, layout-diff) can live alongside.

- [ ] **Step 2: Write the stub with tests**

Create `src/termio/backend/Tmux.zig`:

```zig
//! tmux -CC backend for Termio.
//!
//! Unlike the Exec backend, a Tmux backend has no PTY of its own.
//! Its bytes come from a tmux.Session (which owns the controller PTY)
//! via pushBytes, and its writes are serialized into tmux `send-keys`
//! commands and forwarded to the Session for emission on the
//! controller connection.
//!
//! M1: all methods are stubs. The Backend union dispatches to them
//! but no real data flows yet — this just establishes the shape.

const std = @import("std");
const Allocator = std.mem.Allocator;
const renderer = @import("../../renderer.zig");
const terminal = @import("../../terminal/main.zig");
const termio = @import("../../termio.zig");

const log = std.log.scoped(.termio_tmux);

const Tmux = @This();

/// Configuration for the Tmux backend.
///
/// M1: empty. Future milestones add:
///   - session: *tmux.Session  (the owning session)
///   - pane_id: u32            (tmux pane id this backend represents)
pub const Config = struct {};

/// ThreadData for the Tmux backend.
///
/// Exec uses its ThreadData to own an xev-based write stream, a
/// process waiter, and an IO read thread. Tmux needs none of those
/// — writes go via the Session's controller connection, and reads
/// are delivered via pushBytes on the IO thread.
///
/// M1: empty placeholder.
pub const ThreadData = struct {
    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        _ = self;
        _ = alloc;
    }
};

pub fn init(alloc: Allocator, cfg: Config) !Tmux {
    _ = alloc;
    _ = cfg;
    return .{};
}

pub fn deinit(self: *Tmux) void {
    _ = self;
}

pub fn initTerminal(self: *Tmux, t: *terminal.Terminal) void {
    _ = self;
    _ = t;
    // M1: no-op. Future milestones may want to seed terminal state
    // (e.g. scrollback capacity) from the Session.
}

pub fn threadEnter(
    self: *Tmux,
    alloc: Allocator,
    io: *termio.Termio,
    td: *termio.Termio.ThreadData,
) !void {
    _ = self;
    _ = alloc;
    _ = io;
    _ = td;
    log.debug("tmux backend threadEnter (stub)", .{});
}

pub fn threadExit(self: *Tmux, td: *termio.Termio.ThreadData) void {
    _ = self;
    _ = td;
    log.debug("tmux backend threadExit (stub)", .{});
}

pub fn focusGained(
    self: *Tmux,
    td: *termio.Termio.ThreadData,
    focused: bool,
) !void {
    _ = self;
    _ = td;
    _ = focused;
    // M1: no-op. Focus-claim via click-in-pane is M5.
}

pub fn resize(
    self: *Tmux,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) !void {
    _ = self;
    _ = grid_size;
    _ = screen_size;
    // M1: no-op. refresh-client -C dispatch is M5.
}

pub fn queueWrite(
    self: *Tmux,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = self;
    _ = alloc;
    _ = td;
    _ = data;
    _ = linefeed;
    // M1: no-op. send-keys dispatch is M2.
}

pub fn childExitedAbnormally(
    self: *Tmux,
    gpa: Allocator,
    t: *terminal.Terminal,
    exit_code: u32,
    runtime_ms: u64,
) !void {
    _ = self;
    _ = gpa;
    _ = t;
    _ = exit_code;
    _ = runtime_ms;
    // M1: no-op. A tmux-backed surface has no subprocess; this
    // method is only present to satisfy the Backend union interface.
    // When a tmux pane is removed, the Session tears down the
    // surface directly (M3+), never via this path.
}

test "Tmux init/deinit" {
    const testing = std.testing;
    var backend = try Tmux.init(testing.allocator, .{});
    defer backend.deinit();
}

test "Tmux ThreadData deinit is safe" {
    const testing = std.testing;
    var td: ThreadData = .{};
    td.deinit(testing.allocator);
}
```

- [ ] **Step 3: Run the tests**

```sh
zig build test -Dtest-filter="Tmux"
```

Expected: both tests pass.

- [ ] **Step 4: Full build — nothing else should reference `termio.Tmux` yet (Task 4 does that)**

```sh
zig build
```

Expected: success. The new file compiles on its own but isn't reachable from `termio.zig` yet.

- [ ] **Step 5: Commit**

```sh
git add src/termio/backend/Tmux.zig
git commit -m "termio: add Tmux backend skeleton (M1 stub)"
```

---

## Task 4: Wire `.tmux` into `termio.backend` union

**Files:**
- Modify: `src/termio.zig` (add `Tmux` re-export at line 25–26, right after the existing `Exec` export)
- Modify: `src/termio/backend.zig` (the entire union + its 7 dispatch methods)

- [ ] **Step 1: Add the Tmux re-export to `src/termio.zig`**

Find the line `pub const Exec = @import("termio/Exec.zig");` (currently line 25). Immediately after it, add:

```zig
pub const Tmux = @import("termio/backend/Tmux.zig");
```

- [ ] **Step 2: Write failing tests for Backend union dispatch**

Add at the bottom of `src/termio/backend.zig`:

```zig
test "Backend union accepts tmux variant" {
    const testing = std.testing;
    var backend: Backend = .{ .tmux = try termio.Tmux.init(testing.allocator, .{}) };
    defer backend.deinit();
    try testing.expectEqual(Kind.tmux, @as(Kind, backend));
}

test "ThreadData union accepts tmux variant" {
    const testing = std.testing;
    var td: ThreadData = .{ .tmux = .{} };
    td.deinit(testing.allocator);
}
```

- [ ] **Step 3: Run tests — expect failure**

```sh
zig build test -Dtest-filter="Backend union"
```

Expected: compile error — `Kind.tmux` / `Backend.tmux` / `ThreadData.tmux` do not exist.

- [ ] **Step 4: Extend `Kind`**

Line 13 changes from:

```zig
pub const Kind = enum { exec };
```

to:

```zig
pub const Kind = enum { exec, tmux };
```

- [ ] **Step 5: Extend `Config` union**

Current lines 16–19:

```zig
pub const Config = union(Kind) {
    exec: termio.Exec.Config,
};
```

Become:

```zig
pub const Config = union(Kind) {
    exec: termio.Exec.Config,
    tmux: termio.Tmux.Config,
};
```

- [ ] **Step 6: Extend `Backend` union + each method**

Current lines 23–103 get a `.tmux` arm added to every switch. The full modified block:

```zig
pub const Backend = union(Kind) {
    exec: termio.Exec,
    tmux: termio.Tmux,

    pub fn deinit(self: *Backend) void {
        switch (self.*) {
            .exec => |*exec| exec.deinit(),
            .tmux => |*tmux| tmux.deinit(),
        }
    }

    pub fn initTerminal(self: *Backend, t: *terminal.Terminal) void {
        switch (self.*) {
            .exec => |*exec| exec.initTerminal(t),
            .tmux => |*tmux| tmux.initTerminal(t),
        }
    }

    pub fn threadEnter(
        self: *Backend,
        alloc: Allocator,
        io: *termio.Termio,
        td: *termio.Termio.ThreadData,
    ) !void {
        switch (self.*) {
            .exec => |*exec| try exec.threadEnter(alloc, io, td),
            .tmux => |*tmux| try tmux.threadEnter(alloc, io, td),
        }
    }

    pub fn threadExit(self: *Backend, td: *termio.Termio.ThreadData) void {
        switch (self.*) {
            .exec => |*exec| exec.threadExit(td),
            .tmux => |*tmux| tmux.threadExit(td),
        }
    }

    pub fn focusGained(
        self: *Backend,
        td: *termio.Termio.ThreadData,
        focused: bool,
    ) !void {
        switch (self.*) {
            .exec => |*exec| try exec.focusGained(td, focused),
            .tmux => |*tmux| try tmux.focusGained(td, focused),
        }
    }

    pub fn resize(
        self: *Backend,
        grid_size: renderer.GridSize,
        screen_size: renderer.ScreenSize,
    ) !void {
        switch (self.*) {
            .exec => |*exec| try exec.resize(grid_size, screen_size),
            .tmux => |*tmux| try tmux.resize(grid_size, screen_size),
        }
    }

    pub fn queueWrite(
        self: *Backend,
        alloc: Allocator,
        td: *termio.Termio.ThreadData,
        data: []const u8,
        linefeed: bool,
    ) !void {
        switch (self.*) {
            .exec => |*exec| try exec.queueWrite(alloc, td, data, linefeed),
            .tmux => |*tmux| try tmux.queueWrite(alloc, td, data, linefeed),
        }
    }

    pub fn childExitedAbnormally(
        self: *Backend,
        gpa: Allocator,
        t: *terminal.Terminal,
        exit_code: u32,
        runtime_ms: u64,
    ) !void {
        switch (self.*) {
            .exec => |*exec| try exec.childExitedAbnormally(
                gpa,
                t,
                exit_code,
                runtime_ms,
            ),
            .tmux => |*tmux| try tmux.childExitedAbnormally(
                gpa,
                t,
                exit_code,
                runtime_ms,
            ),
        }
    }
};
```

- [ ] **Step 7: Extend `ThreadData` union**

Current lines 106–119:

```zig
pub const ThreadData = union(Kind) {
    exec: termio.Exec.ThreadData,

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        switch (self.*) {
            .exec => |*exec| exec.deinit(alloc),
        }
    }

    pub fn changeConfig(self: *ThreadData, config: *termio.DerivedConfig) void {
        _ = self;
        _ = config;
    }
};
```

Become:

```zig
pub const ThreadData = union(Kind) {
    exec: termio.Exec.ThreadData,
    tmux: termio.Tmux.ThreadData,

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        switch (self.*) {
            .exec => |*exec| exec.deinit(alloc),
            .tmux => |*tmux| tmux.deinit(alloc),
        }
    }

    pub fn changeConfig(self: *ThreadData, config: *termio.DerivedConfig) void {
        _ = self;
        _ = config;
    }
};
```

- [ ] **Step 8: Note — `src/termio/Exec.zig` is missing `childExitedAbnormally`**

The upstream `Backend.childExitedAbnormally` at `backend.zig:87` calls `exec.childExitedAbnormally(...)` but `Exec` does not actually define this method (verified via grep). This is a pre-existing bug/dead reference.

**Do not fix it in M1.** If the method does get called somewhere and fails to compile, open a follow-up. The Tmux stub above matches the (already-broken) signature so the union stays symmetric.

- [ ] **Step 9: Run tests**

```sh
zig build test -Dtest-filter="Backend union"
zig build test -Dtest-filter="ThreadData union"
```

Expected: both new tests pass. Also run:

```sh
zig build test
```

Expected: the full test suite still passes (no regression to existing `.exec` paths).

- [ ] **Step 10: Full build**

```sh
zig build
```

Expected: success. All existing consumers of `termio.Backend` (like `Termio.zig`, `Surface.zig`) still work because they only match on `.exec` and we haven't added tmux construction sites yet.

- [ ] **Step 11: Commit**

```sh
git add src/termio/backend.zig src/termio.zig
git commit -m "termio: add .tmux variant to Backend union (stub dispatch)"
```

---

## Task 5: Wire `stream_handler.zig:446` `.windows` event to log

**Files:**
- Modify: `src/termio/stream_handler.zig` (line 446, the `// TODO`)

- [ ] **Step 1: Locate and inspect the site**

Open `src/termio/stream_handler.zig` and confirm the existing block around line 446 matches the spec:

```zig
for (viewer.next(.{ .tmux = tmux })) |action| {
    log.info("tmux viewer action={f}", .{action});
    switch (action) {
        .exit => { ... },
        .command => |command| { ... },
        .windows => {
            // TODO
        },
    }
}
```

- [ ] **Step 2: Replace the `// TODO` with a log call**

Change:

```zig
        .windows => {
            // TODO
        },
```

to:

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

- [ ] **Step 3: Build and run the full test suite**

```sh
zig build
zig build test
```

Expected: success. No new tests here — the log call is a trivial side-effect that's painful to unit-test, and the Viewer path that produces `.windows` is already exercised by existing `viewer.zig` tests.

- [ ] **Step 4: Manual smoke test (optional but recommended before commit)**

In a local Ghostty build, in a surface:

```sh
tmux -CC new-session -s m1test
```

Check the Ghostty log output (`~/.config/ghostty/ghostty.log` or wherever logs go on your platform). You should see `tmux viewer action=...` lines followed by at least one `tmux windows updated count=...` line. This confirms the DCS → Viewer → `.windows` pipeline reaches the new log call.

If the smoke test is skipped (e.g., no tmux available), state this explicitly in the commit body so reviewers know.

- [ ] **Step 5: Commit**

```sh
git add src/termio/stream_handler.zig
git commit -m "termio: log tmux .windows actions (M1 scaffolding)"
```

---

## Task 6: Milestone wrap-up verification

**Files:** (no changes; this is a verification task)

- [ ] **Step 1: Re-run the full test suite one final time**

```sh
zig build test
```

Expected: all tests pass.

- [ ] **Step 2: Re-build in release mode to catch safety-dependent compile errors**

```sh
zig build -Doptimize=ReleaseSafe
```

Expected: success.

- [ ] **Step 3: Confirm the spec's M1 checklist is satisfied**

Cross-check against the spec (`docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` — Milestones section, M1):

- [x] `.tmux` variant added to `termio.backend` union
- [x] `TmuxBackend` stubbed (Task 3)
- [x] `Session` stubbed (Task 2)
- [x] Config gate `tmux-integration` wired (Task 1)
- [x] No GUI yet
- [x] Bytes flow to a log (Task 5: `.windows` → `log.info`)

- [ ] **Step 4: Update milestone progress in the spec (optional but helpful)**

Open `docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md` and mark M1 as done. For example, prefix the M1 bullet with `✅`:

```
1. **✅ M1 — Backend plumbing.** Add `.tmux` variant...
```

Commit this as a separate commit so the milestone record is visible in history:

```sh
git add docs/superpowers/specs/2026-04-19-tmux-cc-integration-design.md
git commit -m "docs: mark M1 complete"
```

- [ ] **Step 5: Tag the milestone (optional)**

If the project uses tags for milestones:

```sh
git tag tmux-cc/m1
```

Otherwise skip.

---

## Scope Summary

**M1 delivers:**
- Runtime `tmux-integration` config option.
- `tmux.Session` skeleton (init/deinit).
- `termio.Tmux` backend skeleton (full Backend interface, all stubs).
- `.tmux` added to the `Backend` union's `Kind`, `Config`, `Backend`, and `ThreadData` dispatch.
- `stream_handler.zig:446` replaced with a log call.

**M1 does not deliver:**
- Any Surface backend selection (M2 wires `config.@"tmux-integration"` to actually pick `.tmux` in `Surface.zig`).
- Any `Session.onWindows()` call or real PaneSurface creation (M3).
- Any pane-byte flow through `pushBytes()` (M2).
- Any `send-keys` dispatch (M2).
- Any layout mirroring (M3).
- Any scrollback seeding (M4).
- Any rendering work (M5+).

**Total: 6 tasks. Expect ~4–6 hours of work for someone new to the codebase.**
