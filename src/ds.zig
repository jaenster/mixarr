// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Datastar SSE events (hand-rolled; the protocol is two event types).
const std = @import("std");

pub const Mode = enum { outer, inner, replace, prepend, append, before, after, remove };

pub const PatchOpts = struct {
    selector: ?[]const u8 = null,
    mode: Mode = .outer,
};

/// `datastar-patch-elements`: every line of `html` becomes a `data: elements` line.
pub fn patchElements(gpa: std.mem.Allocator, out: *std.ArrayList(u8), html: []const u8, o: PatchOpts) !void {
    try out.appendSlice(gpa, "event: datastar-patch-elements\n");
    if (o.selector) |s| try out.print(gpa, "data: selector {s}\n", .{s});
    if (o.mode != .outer) try out.print(gpa, "data: mode {s}\n", .{@tagName(o.mode)});
    var it = std.mem.splitScalar(u8, html, '\n');
    while (it.next()) |line| {
        const l = std.mem.trimEnd(u8, line, "\r");
        if (l.len == 0) continue;
        try out.print(gpa, "data: elements {s}\n", .{l});
    }
    try out.append(gpa, '\n');
}

/// `datastar-patch-signals` with a JSON object.
pub fn patchSignals(gpa: std.mem.Allocator, out: *std.ArrayList(u8), json: []const u8) !void {
    try out.appendSlice(gpa, "event: datastar-patch-signals\n");
    var it = std.mem.splitScalar(u8, json, '\n');
    while (it.next()) |line| try out.print(gpa, "data: signals {s}\n", .{line});
    try out.append(gpa, '\n');
}

test "patch elements framing" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try patchElements(gpa, &out, "<div id=\"a\">\n  x\n</div>", .{ .selector = "#q", .mode = .inner });
    try std.testing.expectEqualStrings(
        "event: datastar-patch-elements\ndata: selector #q\ndata: mode inner\ndata: elements <div id=\"a\">\ndata: elements   x\ndata: elements </div>\n\n",
        out.items,
    );
}
