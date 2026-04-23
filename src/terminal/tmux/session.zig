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

/// Opaque pointer to the App's mailbox queue (`*App.Mailbox.Queue`).
/// Stored type-erased because Session can't import App (circular dependency).
/// Used by onWindows to post messages to the main thread.
app_mailbox_queue: *anyopaque,

/// Opaque pointer to the apprt App (`*apprt.App`).
/// Used alongside app_mailbox_queue to wake up the main event loop after
/// posting a message.
app_rt_app: *anyopaque,

pub fn init(
    alloc: Allocator,
    id: Id,
    controller_surface: *anyopaque,
    app_mailbox_queue: *anyopaque,
    app_rt_app: *anyopaque,
) !Session {
    return .{
        .controller_surface = controller_surface,
        .alloc = alloc,
        .id = id,
        .app_mailbox_queue = app_mailbox_queue,
        .app_rt_app = app_rt_app,
    };
}

pub fn deinit(self: *Session) void {
    // M1: nothing owned yet. deinit kept so callers can use
    // `defer session.deinit()` without a conditional compilation break
    // when M3 adds owned allocations.
    _ = self;
}

/// Called by the StreamHandler when the Viewer emits a `.windows` action.
/// For M2b: pick the first pane of the first window and request a new
/// Ghostty window via App.Message.tmux_new_window_request. Full layout
/// mirroring is M3. No-op if the windows slice is empty or the first
/// window has no pane in its layout tree.
///
/// `windows` is `[]const terminal.tmux.Viewer.Window`. We accept `anytype`
/// to avoid importing the Window struct shape here — this keeps cross-module
/// coupling minimal. The actual fields we access are `.layout.content` from
/// the tmux.Layout tree.
pub fn onWindows(self: *Session, windows: anytype) void {
    if (windows.len == 0) {
        log.info("tmux onWindows: no windows", .{});
        return;
    }

    // M2b scope: first pane of first window only.
    const first_window = windows[0];

    // Traverse the layout tree to find the first leaf pane.
    // Layout.Content is a union: .pane (usize pane_id), .horizontal, .vertical.
    const first_pane_id: usize = findFirstPane(first_window.layout) orelse {
        log.info("tmux onWindows: first window has no panes in layout", .{});
        return;
    };

    // Lazy import to avoid top-level circular dependency: Session → App.
    const App = @import("../../App.zig");
    const apprt = @import("../../apprt.zig");

    // Reconstruct App.Mailbox from the two stored opaque pointers.
    const queue_ptr: *App.Mailbox.Queue = @ptrCast(@alignCast(self.app_mailbox_queue));
    const rt_app_ptr: *apprt.App = @ptrCast(@alignCast(self.app_rt_app));
    const mailbox: App.Mailbox = .{ .rt_app = rt_app_ptr, .mailbox = queue_ptr };

    _ = mailbox.push(.{
        .tmux_new_window_request = .{
            .session_id = self.id,
            .pane_id = @intCast(first_pane_id),
        },
    }, .{ .instant = {} });

    log.info(
        "tmux onWindows: requested window session_id={d} pane_id={d}",
        .{ self.id, first_pane_id },
    );
}

/// Traverse a Layout tree and return the first leaf pane id found,
/// or null if the tree has no pane leaves.
fn findFirstPane(layout: anytype) ?usize {
    return switch (layout.content) {
        .pane => |pane_id| pane_id,
        .horizontal => |children| if (children.len > 0) findFirstPane(children[0]) else null,
        .vertical => |children| if (children.len > 0) findFirstPane(children[0]) else null,
    };
}

const log = std.log.scoped(.tmux_session);

test "Session init/deinit" {
    const testing = std.testing;
    var dummy_surface: u8 = 0;
    var dummy_queue: u8 = 0;
    var dummy_rt: u8 = 0;
    var session = try Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy_surface),
        @ptrCast(&dummy_queue),
        @ptrCast(&dummy_rt),
    );
    defer session.deinit();
    try testing.expectEqual(@as(Id, 0), session.id);
}

test "Session id carried through" {
    const testing = std.testing;
    var dummy_surface: u8 = 0;
    var dummy_queue: u8 = 0;
    var dummy_rt: u8 = 0;
    var session = try Session.init(
        testing.allocator,
        42,
        @ptrCast(&dummy_surface),
        @ptrCast(&dummy_queue),
        @ptrCast(&dummy_rt),
    );
    defer session.deinit();
    try testing.expectEqual(@as(Id, 42), session.id);
}
