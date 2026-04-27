//! Holds tmux Viewer events that arrived on the IO thread before the
//! `*terminal.tmux.Session` pointer was delivered (the M2a startup race:
//! `%output` / `.windows` events can be parsed faster than the App's
//! `tmux_session_attached` mailbox roundtrip). Drained on the IO thread
//! the moment the session pointer arrives, in arrival order.
//!
//! Owned by `StreamHandler`; lives for one DCS session (cleared on `.exit`
//! and on handler `deinit`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const TmuxPending = @This();

/// Buffered `%output` event. Bytes are owned by the allocator passed to
/// `bufferOutput`; freed in `drain` (after handoff) or `deinit`.
pub const BufferedOutput = struct {
    pane_id: usize,
    bytes: []u8,
};

/// True when at least one `.windows` action arrived before the session
/// pointer was set. We don't snapshot the slice — instead the drainer
/// re-reads `viewer.windows.items`, which is the canonical source.
pending_windows: bool = false,

/// FIFO of buffered output events. Cloned bytes live until drain or deinit.
pending_output: std.ArrayList(BufferedOutput) = .empty,

pub fn deinit(self: *TmuxPending, alloc: Allocator) void {
    for (self.pending_output.items) |buf| alloc.free(buf.bytes);
    self.pending_output.deinit(alloc);
    self.* = .{};
}

/// Note that a `.windows` action was received without a session pointer.
/// The drainer will re-read viewer state, so no payload is captured here.
pub fn markWindows(self: *TmuxPending) void {
    self.pending_windows = true;
}

/// Buffer a `.windows` arrival and a copy of the output bytes for later
/// replay. Bytes are duplicated via `alloc` because the caller's slice
/// is borrowed from the Viewer's transient arena.
pub fn bufferOutput(
    self: *TmuxPending,
    alloc: Allocator,
    pane_id: usize,
    bytes: []const u8,
) Allocator.Error!void {
    const copy = try alloc.dupe(u8, bytes);
    errdefer alloc.free(copy);
    try self.pending_output.append(alloc, .{ .pane_id = pane_id, .bytes = copy });
}

/// Hand each buffered event off to the caller-provided closure in arrival
/// order, then free the buffer. The windows flag and output queue are both
/// cleared after the call returns.
///
/// `Ctx` is anything that implements:
///   `fn flushWindows(ctx: Ctx) void`
///   `fn flushOutput(ctx: Ctx, pane_id: usize, bytes: []const u8) void`
pub fn drain(self: *TmuxPending, alloc: Allocator, ctx: anytype) void {
    if (self.pending_windows) {
        ctx.flushWindows();
        self.pending_windows = false;
    }

    for (self.pending_output.items) |buf| {
        ctx.flushOutput(buf.pane_id, buf.bytes);
        alloc.free(buf.bytes);
    }
    self.pending_output.clearRetainingCapacity();
}

test "TmuxPending starts empty" {
    const testing = std.testing;
    var p: TmuxPending = .{};
    defer p.deinit(testing.allocator);
    try testing.expectEqual(false, p.pending_windows);
    try testing.expectEqual(@as(usize, 0), p.pending_output.items.len);
}

test "TmuxPending markWindows sets the flag" {
    const testing = std.testing;
    var p: TmuxPending = .{};
    defer p.deinit(testing.allocator);
    p.markWindows();
    try testing.expectEqual(true, p.pending_windows);
    p.markWindows();
    try testing.expectEqual(true, p.pending_windows);
}

test "TmuxPending bufferOutput clones bytes" {
    const testing = std.testing;
    var p: TmuxPending = .{};
    defer p.deinit(testing.allocator);

    var src = [_]u8{ 1, 2, 3 };
    try p.bufferOutput(testing.allocator, 7, &src);
    try testing.expectEqual(@as(usize, 1), p.pending_output.items.len);
    try testing.expectEqual(@as(usize, 7), p.pending_output.items[0].pane_id);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, p.pending_output.items[0].bytes);

    // Mutating the source must not affect the buffered copy.
    src[0] = 99;
    try testing.expectEqual(@as(u8, 1), p.pending_output.items[0].bytes[0]);
}

const RecordedOutput = struct { pane_id: usize, bytes: []const u8 };

test "TmuxPending drain replays in arrival order and clears state" {
    const testing = std.testing;
    var p: TmuxPending = .{};
    defer p.deinit(testing.allocator);

    p.markWindows();
    try p.bufferOutput(testing.allocator, 1, "abc");
    try p.bufferOutput(testing.allocator, 2, "de");

    const Recorder = struct {
        windows_calls: *usize,
        output_calls: *std.ArrayList(RecordedOutput),
        alloc: Allocator,

        fn flushWindows(self: @This()) void {
            self.windows_calls.* += 1;
        }
        fn flushOutput(self: @This(), pane_id: usize, bytes: []const u8) void {
            const dup = self.alloc.dupe(u8, bytes) catch unreachable;
            self.output_calls.append(self.alloc, .{ .pane_id = pane_id, .bytes = dup }) catch unreachable;
        }
    };

    var windows_calls: usize = 0;
    var output_calls: std.ArrayList(RecordedOutput) = .empty;
    defer {
        for (output_calls.items) |o| testing.allocator.free(o.bytes);
        output_calls.deinit(testing.allocator);
    }

    p.drain(testing.allocator, Recorder{
        .windows_calls = &windows_calls,
        .output_calls = &output_calls,
        .alloc = testing.allocator,
    });

    try testing.expectEqual(@as(usize, 1), windows_calls);
    try testing.expectEqual(@as(usize, 2), output_calls.items.len);
    try testing.expectEqual(@as(usize, 1), output_calls.items[0].pane_id);
    try testing.expectEqualSlices(u8, "abc", output_calls.items[0].bytes);
    try testing.expectEqual(@as(usize, 2), output_calls.items[1].pane_id);
    try testing.expectEqualSlices(u8, "de", output_calls.items[1].bytes);

    // Drained: state is back to empty.
    try testing.expectEqual(false, p.pending_windows);
    try testing.expectEqual(@as(usize, 0), p.pending_output.items.len);
}

test "TmuxPending drain without windows flag skips flushWindows" {
    const testing = std.testing;
    var p: TmuxPending = .{};
    defer p.deinit(testing.allocator);

    try p.bufferOutput(testing.allocator, 0, "x");

    const Recorder = struct {
        windows_calls: *usize,
        output_calls: *usize,

        fn flushWindows(self: @This()) void {
            self.windows_calls.* += 1;
        }
        fn flushOutput(self: @This(), pane_id: usize, bytes: []const u8) void {
            _ = pane_id;
            _ = bytes;
            self.output_calls.* += 1;
        }
    };

    var windows_calls: usize = 0;
    var output_calls: usize = 0;
    p.drain(testing.allocator, Recorder{
        .windows_calls = &windows_calls,
        .output_calls = &output_calls,
    });

    try testing.expectEqual(@as(usize, 0), windows_calls);
    try testing.expectEqual(@as(usize, 1), output_calls);
}

test "TmuxPending deinit frees buffered bytes" {
    // Detected by the testing allocator if we leak.
    const testing = std.testing;
    var p: TmuxPending = .{};
    try p.bufferOutput(testing.allocator, 0, "leak-detector");
    p.deinit(testing.allocator);
}
