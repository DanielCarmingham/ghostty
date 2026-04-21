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
