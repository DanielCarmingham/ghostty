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
/// Assigned by App.tmuxAttach (M2a); monotonic, never reused.
pub const Id = u32;

/// Type-erased pointer to the controller Surface (the one running tmux -CC attach).
/// Stored as *anyopaque because Surface can't be imported here due to module layering.
/// The App is responsible for casting it back when dispatching session events.
/// M2a: unused beyond being carried; M2b onward reads it.
controller_surface: *anyopaque,
alloc: Allocator,
id: Id,

pub fn init(alloc: Allocator, id: Id, controller_surface: *anyopaque) !Session {
    return .{
        .controller_surface = controller_surface,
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
