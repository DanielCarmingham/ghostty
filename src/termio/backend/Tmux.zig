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

const log = std.log.scoped(.io_tmux);

const Tmux = @This();

/// The owning tmux.Session this backend communicates with.
session: *terminal.tmux.Session,

/// The tmux pane id this backend represents (e.g. 0 for `%0`).
pane_id: u32,

/// Configuration for the Tmux backend.
pub const Config = struct {
    /// The owning tmux.Session this backend communicates with.
    session: *terminal.tmux.Session,

    /// The tmux pane id this backend represents (e.g. 0 for `%0`).
    pane_id: u32,
};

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
    return .{
        .session = cfg.session,
        .pane_id = cfg.pane_id,
    };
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
    _ = screen_size;
    // Tell tmux we're this big. `window-size latest` (set by Session at
    // attach time) causes tmux to pick the last-active client's size
    // for pane arbitration, so this refresh-client effectively claims
    // size ownership when the user resizes the Ghostty window hosting
    // this pane. Failures are non-fatal (size doesn't change; user may
    // see crosshatch).
    self.session.sendCommand(
        "refresh-client -C {d}x{d}",
        .{ grid_size.columns, grid_size.rows },
    ) catch |err| {
        log.warn("tmux resize: refresh-client failed err={}", .{err});
    };
}

pub fn queueWrite(
    self: *Tmux,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = td;
    _ = linefeed;

    // Format: send-keys -t %<pane_id> -l -H <hh> <hh> ...\n
    // -l = literal (tmux won't interpret as tmux keybindings)
    // -H = hex-encoded bytes, space-separated

    // Compute the exact length: "send-keys -t %<digits> -l -H" + " HH" per byte + "\n"
    const header_len = std.fmt.count("send-keys -t %{d} -l -H", .{self.pane_id});
    // Each byte is " HH" = 3 chars; plus the final newline
    const total_len = header_len + (data.len * 3) + 1;

    const buf = try alloc.alloc(u8, total_len);
    defer alloc.free(buf);

    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();
    try w.print("send-keys -t %{d} -l -H", .{self.pane_id});
    for (data) |b| {
        try w.print(" {x:0>2}", .{b});
    }
    try w.writeByte('\n');

    try self.session.sendToController(stream.getWritten());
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

test "Tmux init stores session + pane_id" {
    const testing = std.testing;
    var dummy_surface: u8 = 0;
    var dummy_queue: u8 = 0;
    var dummy_rt: u8 = 0;
    var session = try terminal.tmux.Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy_surface),
        @ptrCast(&dummy_queue),
        @ptrCast(&dummy_rt),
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

test "Tmux ThreadData deinit is safe" {
    const testing = std.testing;
    var td: ThreadData = .{};
    td.deinit(testing.allocator);
}
