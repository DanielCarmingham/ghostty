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

/// Per-pane Termio pointers, keyed by tmux pane id. Used to route
/// %output bytes from the Viewer to the right PaneSurface's Terminal.
/// Stored as *anyopaque to avoid a circular terminal→termio→terminal import.
pane_termios: std.AutoHashMapUnmanaged(u32, *anyopaque) = .{},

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
        .pane_termios = .{},
    };
}

pub fn deinit(self: *Session) void {
    self.pane_termios.deinit(self.alloc);
}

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
    const termio = @import("../../termio.zig");
    const termio_ptr: *termio.Termio = @ptrCast(@alignCast(opaque_ptr));
    termio_ptr.processOutput(bytes);
}

/// Post raw bytes to the controller Surface's termio mailbox via
/// the App.Message.tmux_send_command route. Allocates a copy of
/// `bytes` that the App drain handler takes ownership of.
pub fn sendToController(self: *Session, bytes: []const u8) !void {
    const copy = try self.alloc.dupe(u8, bytes);
    errdefer self.alloc.free(copy);

    // Lazy import to avoid top-level circular dependency: Session → App.
    const App = @import("../../App.zig");
    const apprt = @import("../../apprt.zig");

    const queue_ptr: *App.Mailbox.Queue = @ptrCast(@alignCast(self.app_mailbox_queue));
    const rt_app_ptr: *apprt.App = @ptrCast(@alignCast(self.app_rt_app));
    const mailbox: App.Mailbox = .{ .rt_app = rt_app_ptr, .mailbox = queue_ptr };

    _ = mailbox.push(.{
        .tmux_send_command = .{
            .session_id = self.id,
            .bytes = copy,
        },
    }, .{ .instant = {} });
}

/// Called by the StreamHandler when the Viewer emits a `.windows` action.
/// Iterates all panes in the first window's layout tree. For each pane id not
/// yet in `pane_termios`, posts either `tmux_new_window_request` (if no
/// anchor exists yet) or `tmux_new_split_request` (attached to an existing
/// pane). For each pane id in `pane_termios` but absent from the current
/// layout, posts `tmux_close_pane_request`.
///
/// NOTE: On multi-pane startup, the first new-window request is async —
/// the anchor pane's Termio is registered only after the main thread creates
/// and binds the Surface. Subsequent split requests in the same `.windows`
/// event will be dropped because the anchor isn't in `pane_termios` yet.
/// This is intentional: the next `.windows` event (re-fired on %layout-change)
/// will succeed once the first pane's Termio IS registered. This provides
/// eventual consistency for multi-pane startup; reliable under %layout-change
/// re-fire.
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

    const first_window = windows[0];

    // Gather all pane ids in the current layout.
    var current_panes = std.ArrayListUnmanaged(u32){};
    defer current_panes.deinit(self.alloc);
    collectPaneIds(first_window.layout, self.alloc, &current_panes) catch |err| {
        log.warn("tmux onWindows: failed to collect pane ids err={}", .{err});
        return;
    };

    if (current_panes.items.len == 0) {
        log.info("tmux onWindows: first window has no panes in layout", .{});
        return;
    }

    // Lazy import to avoid top-level circular dependency: Session → App.
    const App = @import("../../App.zig");
    const apprt = @import("../../apprt.zig");

    // Reconstruct App.Mailbox from the two stored opaque pointers.
    const queue_ptr: *App.Mailbox.Queue = @ptrCast(@alignCast(self.app_mailbox_queue));
    const rt_app_ptr: *apprt.App = @ptrCast(@alignCast(self.app_rt_app));
    const mailbox: App.Mailbox = .{ .rt_app = rt_app_ptr, .mailbox = queue_ptr };

    // Determine the anchor: any already-registered pane in this session.
    // If none exists yet, the first new pane will become the anchor (as a
    // new window); subsequent panes will split off it.
    var anchor_pane_id: ?u32 = blk: {
        var it = self.pane_termios.keyIterator();
        if (it.next()) |k| break :blk k.*;
        break :blk null;
    };

    // New panes: dispatch either a new_window or a new_split.
    for (current_panes.items) |pane_id| {
        if (self.pane_termios.contains(pane_id)) continue;

        if (anchor_pane_id == null) {
            // No existing PaneSurface — spawn a whole new window.
            _ = mailbox.push(.{
                .tmux_new_window_request = .{
                    .session_id = self.id,
                    .pane_id = pane_id,
                },
            }, .{ .instant = {} });
            log.info(
                "tmux onWindows: requested new window session_id={d} pane_id={d}",
                .{ self.id, pane_id },
            );
            // Set anchor_pane_id eagerly so subsequent panes in this same
            // event dispatch as splits. The registration is async — if the
            // anchor Termio isn't registered yet when the split request
            // arrives, the GTK handler will drop it and wait for the next
            // %layout-change re-fire (eventual consistency).
            anchor_pane_id = pane_id;
        } else {
            _ = mailbox.push(.{
                .tmux_new_split_request = .{
                    .session_id = self.id,
                    .pane_id = pane_id,
                    .anchor_pane_id = anchor_pane_id.?,
                },
            }, .{ .instant = {} });
            log.info(
                "tmux onWindows: requested split session_id={d} pane_id={d} anchor={d}",
                .{ self.id, pane_id, anchor_pane_id.? },
            );
        }
    }

    // Closed panes: collect ids in pane_termios not present in current layout.
    var to_close = std.ArrayListUnmanaged(u32){};
    defer to_close.deinit(self.alloc);

    var pt_it = self.pane_termios.keyIterator();
    while (pt_it.next()) |old_key| {
        const id = old_key.*;
        var found = false;
        for (current_panes.items) |cur| {
            if (cur == id) {
                found = true;
                break;
            }
        }
        if (!found) to_close.append(self.alloc, id) catch continue;
    }

    for (to_close.items) |pane_id| {
        _ = mailbox.push(.{
            .tmux_close_pane_request = .{
                .session_id = self.id,
                .pane_id = pane_id,
            },
        }, .{ .instant = {} });
        log.info(
            "tmux onWindows: requested close session_id={d} pane_id={d}",
            .{ self.id, pane_id },
        );
    }
}

/// Recursively walk a Layout tree and collect leaf pane ids into `out`.
fn collectPaneIds(
    layout: anytype,
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u32),
) !void {
    switch (layout.content) {
        .pane => |pane_id| try out.append(alloc, @intCast(pane_id)),
        .horizontal => |children| {
            for (children) |child| {
                try collectPaneIds(child, alloc, out);
            }
        },
        .vertical => |children| {
            for (children) |child| {
                try collectPaneIds(child, alloc, out);
            }
        },
    }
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

test "Session.routeOutput signature" {
    const testing = std.testing;
    const found = comptime blk: {
        const decls = @typeInfo(Session).@"struct".decls;
        for (decls) |d| {
            if (std.mem.eql(u8, d.name, "routeOutput")) break :blk true;
        }
        break :blk false;
    };
    try testing.expect(found);
}
