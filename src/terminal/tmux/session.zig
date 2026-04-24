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

/// Bytes buffered for panes whose Termio hasn't registered yet.
/// Flushed (and freed) on registerPaneTermio for the matching id.
/// Essential for capturing pane_history output that arrives before
/// the PaneSurface is constructed.
pane_output_buffers: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(u8)) = .{},

/// Per-tmux-window anchor pane id, keyed by tmux window id (usize).
/// Tracks the first pane seen in each tmux window so that subsequent
/// panes in the same window can split off it. Entries are added when
/// a new window is first processed and removed when the window disappears.
window_anchors: std.AutoHashMapUnmanaged(usize, u32) = .{},

/// Authoritative dimensions for each pane, as reported by tmux layout strings.
/// Updated on every onWindows call. Columns and rows are in terminal cell units.
pane_sizes: std.AutoHashMapUnmanaged(u32, PaneSize) = .{},

/// Whether we have already sent session-level options (window-size latest, etc.)
/// Set to true after the first onWindows call that sends these options.
configured: bool = false,

/// Authoritative pane dimensions as reported by tmux.
pub const PaneSize = struct { cols: u32, rows: u32 };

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
        .window_anchors = .{},
        .pane_output_buffers = .{},
        .pane_sizes = .{},
        .configured = false,
    };
}

pub fn deinit(self: *Session) void {
    var buf_it = self.pane_output_buffers.valueIterator();
    while (buf_it.next()) |buf| buf.*.deinit(self.alloc);
    self.pane_output_buffers.deinit(self.alloc);
    self.pane_termios.deinit(self.alloc);
    self.window_anchors.deinit(self.alloc);
    self.pane_sizes.deinit(self.alloc);
}

/// Register a PaneSurface's Termio so %output bytes for `pane_id` can
/// be routed. Called by Surface.initTmux after the Termio is live.
pub fn registerPaneTermio(
    self: *Session,
    pane_id: u32,
    termio_ptr: *anyopaque,
) !void {
    try self.pane_termios.put(self.alloc, pane_id, termio_ptr);

    // Flush any bytes we buffered while this pane was not registered.
    if (self.pane_output_buffers.fetchRemove(pane_id)) |entry| {
        var buf = entry.value;
        defer buf.deinit(self.alloc);
        const termio = @import("../../termio.zig");
        const t: *termio.Termio = @ptrCast(@alignCast(termio_ptr));
        if (buf.items.len > 0) {
            log.info("tmux flushing {d} buffered bytes for pane {d} on registration", .{ buf.items.len, pane_id });
            t.processOutput(buf.items);
        }
    }
}

/// Remove a pane's Termio from the routing map. Idempotent.
/// Called when the PaneSurface is being torn down.
pub fn unregisterPaneTermio(self: *Session, pane_id: u32) void {
    _ = self.pane_termios.remove(pane_id);
}

/// Route a tmux %output payload to the target pane's Termio. Looks up
/// the registered Termio by pane_id and calls processOutput on it —
/// which acquires its own mutex, so this is safe to call from any
/// thread. If the pane isn't registered yet (e.g., %output arrives
/// before Surface.initTmux finishes), bytes are buffered per-pane and
/// flushed automatically when registerPaneTermio is called.
pub fn routeOutput(self: *Session, pane_id: u32, bytes: []const u8) void {
    if (self.pane_termios.get(pane_id)) |opaque_ptr| {
        const termio = @import("../../termio.zig");
        const termio_ptr: *termio.Termio = @ptrCast(@alignCast(opaque_ptr));
        termio_ptr.processOutput(bytes);
        return;
    }

    // No registered termio — buffer for later flush on registerPaneTermio.
    const gop = self.pane_output_buffers.getOrPut(self.alloc, pane_id) catch |err| {
        log.warn("tmux routeOutput: buffer alloc failed err={} dropping {d} bytes", .{ err, bytes.len });
        return;
    };
    if (!gop.found_existing) gop.value_ptr.* = .{};
    gop.value_ptr.appendSlice(self.alloc, bytes) catch |err| {
        log.warn("tmux routeOutput: buffer append failed err={} dropping {d} bytes", .{ err, bytes.len });
        return;
    };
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

/// Send a bare tmux control-mode command (not send-keys). Used for
/// session-level commands like set-option, refresh-client, etc.
pub fn sendCommand(self: *Session, comptime fmt: []const u8, args: anytype) !void {
    const total = std.fmt.count(fmt, args);
    const buf = try self.alloc.alloc(u8, total + 1);
    defer self.alloc.free(buf);
    var stream = std.io.fixedBufferStream(buf);
    try stream.writer().print(fmt, args);
    try stream.writer().writeByte('\n');
    try self.sendToController(stream.getWritten());
}

/// Return the last-known authoritative size for a pane, or null if unknown.
pub fn getPaneAuthoritativeSize(self: *const Session, pane_id: u32) ?PaneSize {
    return self.pane_sizes.get(pane_id);
}

/// Called by the StreamHandler when the Viewer emits a `.windows` action.
/// Iterates all windows and their pane layout trees.
///
/// For the first tmux window whose first pane is not yet known:
///   - If no Ghostty window exists yet (empty pane_termios + window_anchors)
///     → post `tmux_new_window_request` to spawn a fresh Ghostty window.
///   - Otherwise → post `tmux_new_tab_request` to create a new tab in the
///     existing Ghostty window, using any already-registered anchor pane.
///
/// For subsequent panes within each tmux window → post `tmux_new_split_request`
/// anchored to that window's first pane.
///
/// For panes that have vanished → post `tmux_close_pane_request`.
/// For windows that have vanished → remove their entry from `window_anchors`.
///
/// `windows` is `[]const terminal.tmux.Viewer.Window`. We accept `anytype`
/// to avoid importing the Window struct shape here.
pub fn onWindows(self: *Session, windows: anytype) void {
    // On first call, send session-level options. Failure is non-fatal.
    if (!self.configured) {
        self.configured = true;
        // Ask tmux to use the latest-active client's size for pane arbitration.
        // Omit -t: each tmux -CC client is attached to exactly one session, so
        // set-option without -t targets the current session implicitly.
        self.sendCommand("set-option window-size latest", .{}) catch |err| {
            log.warn("tmux: failed to set window-size=latest err={}", .{err});
        };
    }

    if (windows.len == 0) {
        log.info("tmux onWindows: no windows", .{});
        // Clean up all window_anchors since there are no windows.
        self.window_anchors.clearRetainingCapacity();
        return;
    }

    // Lazy import to avoid top-level circular dependency: Session → App.
    const App = @import("../../App.zig");
    const apprt = @import("../../apprt.zig");

    // Reconstruct App.Mailbox from the two stored opaque pointers.
    const queue_ptr: *App.Mailbox.Queue = @ptrCast(@alignCast(self.app_mailbox_queue));
    const rt_app_ptr: *apprt.App = @ptrCast(@alignCast(self.app_rt_app));
    const mailbox: App.Mailbox = .{ .rt_app = rt_app_ptr, .mailbox = queue_ptr };

    // Collect all pane ids across all windows for the close-diff later.
    var all_current_panes = std.ArrayListUnmanaged(u32){};
    defer all_current_panes.deinit(self.alloc);

    // Track current window ids so we can prune stale window_anchors entries.
    var current_window_ids = std.AutoHashMapUnmanaged(usize, void){};
    defer current_window_ids.deinit(self.alloc);

    for (windows) |window| {
        // Collect pane ids for this window.
        var window_panes = std.ArrayListUnmanaged(u32){};
        defer window_panes.deinit(self.alloc);
        collectPaneIds(window.layout, self.alloc, &window_panes, &self.pane_sizes, self.alloc) catch |err| {
            log.warn(
                "tmux onWindows: failed to collect pane ids for window={} err={}",
                .{ window.id, err },
            );
            continue;
        };

        if (window_panes.items.len == 0) {
            log.info("tmux onWindows: window={} has no panes in layout", .{window.id});
            continue;
        }

        // Track this window id.
        current_window_ids.put(self.alloc, window.id, {}) catch {};

        // Accumulate into the all-panes set for the close-diff.
        all_current_panes.appendSlice(self.alloc, window_panes.items) catch {};

        const first_pane = window_panes.items[0];
        const is_new_window_first_pane = !self.pane_termios.contains(first_pane) and
            !self.window_anchors.contains(window.id);

        if (is_new_window_first_pane) {
            const is_first_ever = self.pane_termios.count() == 0 and
                self.window_anchors.count() == 0;

            if (is_first_ever) {
                // No Ghostty surfaces exist yet — spawn a brand-new Ghostty window.
                _ = mailbox.push(.{
                    .tmux_new_window_request = .{
                        .session_id = self.id,
                        .pane_id = first_pane,
                    },
                }, .{ .instant = {} });
                log.info(
                    "tmux onWindows: requested new window session_id={d} pane_id={d}",
                    .{ self.id, first_pane },
                );
            } else {
                // A Ghostty window already exists for this session → open a new tab.
                // Pick the anchor from any existing window_anchors entry.
                const session_anchor: u32 = blk: {
                    var it = self.window_anchors.valueIterator();
                    if (it.next()) |a| break :blk a.*;
                    // Fallback: any registered pane (shouldn't happen in practice).
                    var pit = self.pane_termios.keyIterator();
                    if (pit.next()) |k| break :blk k.*;
                    break :blk first_pane;
                };
                _ = mailbox.push(.{
                    .tmux_new_tab_request = .{
                        .session_id = self.id,
                        .pane_id = first_pane,
                        .anchor_pane_id = session_anchor,
                    },
                }, .{ .instant = {} });
                log.info(
                    "tmux onWindows: requested new tab session_id={d} pane_id={d} anchor={d}",
                    .{ self.id, first_pane, session_anchor },
                );
            }
        }

        // Record (or confirm) this window's anchor pane.
        self.window_anchors.put(self.alloc, window.id, first_pane) catch {};

        // Remaining panes in this window → splits anchored to the first pane.
        for (window_panes.items[1..]) |pane_id| {
            if (self.pane_termios.contains(pane_id)) continue;
            _ = mailbox.push(.{
                .tmux_new_split_request = .{
                    .session_id = self.id,
                    .pane_id = pane_id,
                    .anchor_pane_id = first_pane,
                },
            }, .{ .instant = {} });
            log.info(
                "tmux onWindows: requested split session_id={d} pane_id={d} anchor={d}",
                .{ self.id, pane_id, first_pane },
            );
        }
    }

    // Closed panes: collect ids in pane_termios not present in any current window.
    var to_close = std.ArrayListUnmanaged(u32){};
    defer to_close.deinit(self.alloc);

    var pt_it = self.pane_termios.keyIterator();
    while (pt_it.next()) |old_key| {
        const id = old_key.*;
        var found = false;
        for (all_current_panes.items) |cur| {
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

    // Prune stale window_anchors entries for windows that no longer exist.
    var stale_windows = std.ArrayListUnmanaged(usize){};
    defer stale_windows.deinit(self.alloc);
    var wa_it = self.window_anchors.keyIterator();
    while (wa_it.next()) |wid| {
        if (!current_window_ids.contains(wid.*)) {
            stale_windows.append(self.alloc, wid.*) catch continue;
        }
    }
    for (stale_windows.items) |wid| {
        _ = self.window_anchors.remove(wid);
        log.info("tmux onWindows: removed stale window_anchor window_id={d}", .{wid});
    }
}

/// Recursively walk a Layout tree and collect leaf pane ids into `out`.
/// If `sizes` is non-null, also records each pane's authoritative dimensions.
fn collectPaneIds(
    layout: anytype,
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u32),
    sizes: ?*std.AutoHashMapUnmanaged(u32, PaneSize),
    sizes_alloc: Allocator,
) !void {
    switch (layout.content) {
        .pane => |pane_id| {
            const pid: u32 = @intCast(pane_id);
            try out.append(alloc, pid);
            if (sizes) |s| {
                try s.put(sizes_alloc, pid, .{
                    .cols = @intCast(layout.width),
                    .rows = @intCast(layout.height),
                });
            }
        },
        .horizontal => |children| {
            for (children) |child| {
                try collectPaneIds(child, alloc, out, sizes, sizes_alloc);
            }
        },
        .vertical => |children| {
            for (children) |child| {
                try collectPaneIds(child, alloc, out, sizes, sizes_alloc);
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

test "Session buffers routeOutput bytes before register" {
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

    // Route output for an unregistered pane — buffered, not dropped.
    session.routeOutput(7, "hello");
    session.routeOutput(7, " world");
    try testing.expect(session.pane_output_buffers.contains(7));
    const buf = session.pane_output_buffers.get(7).?;
    try testing.expectEqualStrings("hello world", buf.items);
    // (flush-on-register is tested via integration; here we just verify buffering happens.)
}

test "Session tracks pane sizes after onWindows-like update" {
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

    // Simulate a direct size insert (unit test path; full integration is
    // via the Viewer dispatching through onWindows, which we can't easily
    // mock here).
    try session.pane_sizes.put(testing.allocator, 5, .{ .cols = 80, .rows = 24 });
    try testing.expectEqual(@as(?PaneSize, .{ .cols = 80, .rows = 24 }), session.getPaneAuthoritativeSize(5));
    try testing.expectEqual(@as(?PaneSize, null), session.getPaneAuthoritativeSize(99));
}

test "Multiple Sessions have independent state" {
    const testing = std.testing;
    var dummy: u8 = 0;
    var s1 = try Session.init(
        testing.allocator,
        0,
        @ptrCast(&dummy),
        @ptrCast(&dummy),
        @ptrCast(&dummy),
    );
    defer s1.deinit();
    var s2 = try Session.init(
        testing.allocator,
        1,
        @ptrCast(&dummy),
        @ptrCast(&dummy),
        @ptrCast(&dummy),
    );
    defer s2.deinit();

    // Registrations in s1 don't leak into s2.
    var fake_t: u8 = 0;
    try s1.registerPaneTermio(7, @ptrCast(&fake_t));
    try testing.expect(s1.pane_termios.contains(7));
    try testing.expect(!s2.pane_termios.contains(7));

    // Same pane_id in two sessions is fine (they're independent namespaces).
    try s2.registerPaneTermio(7, @ptrCast(&fake_t));
    try testing.expect(s2.pane_termios.contains(7));

    // Size tracking is independent too.
    try s1.pane_sizes.put(testing.allocator, 7, .{ .cols = 80, .rows = 24 });
    try s2.pane_sizes.put(testing.allocator, 7, .{ .cols = 120, .rows = 40 });
    try testing.expectEqual(@as(?PaneSize, .{ .cols = 80, .rows = 24 }), s1.getPaneAuthoritativeSize(7));
    try testing.expectEqual(@as(?PaneSize, .{ .cols = 120, .rows = 40 }), s2.getPaneAuthoritativeSize(7));
}
