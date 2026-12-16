// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Controller <-> worker wire format: [u32 LE len][u8 type][payload], len = 1 + payload length.
//! One connection = one worker slot = at most one job at a time.
const std = @import("std");

pub const max_frame = 1 << 20;
/// Stop producing into a socket buffer above this; resume below `low_water`.
pub const high_water = 8 << 20;
pub const low_water = 1 << 20;

pub const Type = enum(u8) {
    /// W->C json {token, name, version}
    hello = 1,
    /// C->W
    welcome = 2,
    /// C->W reason text
    reject = 3,
    /// C->W json {job, specs:[{input,codec,channels,bitrate}]}
    job = 4,
    /// C->W source audio bytes (matroska)
    data = 5,
    /// C->W end of source
    eof = 6,
    /// W->C decimal out_time_us
    progress = 7,
    /// W->C encoded bytes (matroska)
    out = 8,
    /// W->C json {ok, error}
    done = 9,
    /// C->W abort current job
    cancel = 10,
    _,
};

pub const version = "1";

pub fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), t: Type, payload: []const u8) !void {
    var hdr: [5]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], @intCast(payload.len + 1), .little);
    hdr[4] = @intFromEnum(t);
    try out.appendSlice(gpa, &hdr);
    try out.appendSlice(gpa, payload);
}

pub const Frame = struct { t: Type, payload: []const u8 };

/// Accumulates bytes and yields whole frames. Payload slices are valid until `consume`.
pub const Reader = struct {
    buf: std.ArrayList(u8) = .empty,
    off: usize = 0,

    pub fn feed(self: *Reader, gpa: std.mem.Allocator, data: []const u8) !void {
        if (self.off > 0 and self.off == self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            self.off = 0;
        }
        try self.buf.appendSlice(gpa, data);
    }

    pub fn next(self: *Reader) !?Frame {
        const avail = self.buf.items[self.off..];
        if (avail.len < 5) return null;
        const len = std.mem.readInt(u32, avail[0..4], .little);
        if (len == 0 or len > max_frame + 1) return error.BadFrame;
        if (avail.len < 4 + len) return null;
        self.off += 4 + len;
        return .{ .t = @enumFromInt(avail[4]), .payload = avail[5 .. 4 + len] };
    }

    /// Drop consumed bytes (call after the frames from `next` are no longer referenced).
    pub fn compact(self: *Reader) void {
        const rest = self.buf.items.len - self.off;
        std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[self.off..]);
        self.buf.shrinkRetainingCapacity(rest);
        self.off = 0;
    }

    pub fn deinit(self: *Reader, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
    }
};

/// Splits large payloads into max_frame sized frames.
pub fn appendChunked(gpa: std.mem.Allocator, out: *std.ArrayList(u8), t: Type, data: []const u8) !void {
    var rest = data;
    while (rest.len > 0) {
        const n = @min(rest.len, max_frame);
        try append(gpa, out, t, rest[0..n]);
        rest = rest[n..];
    }
}

pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var d: u8 = 0;
    for (a, b) |x, y| d |= x ^ y;
    return d == 0;
}

test "frames roundtrip across partial feeds" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try append(gpa, &out, .hello, "{\"name\":\"w\"}");
    try append(gpa, &out, .eof, "");
    var r = Reader{};
    defer r.deinit(gpa);
    try r.feed(gpa, out.items[0..3]);
    try std.testing.expect((try r.next()) == null);
    try r.feed(gpa, out.items[3..]);
    const f1 = (try r.next()).?;
    try std.testing.expectEqual(Type.hello, f1.t);
    try std.testing.expectEqualStrings("{\"name\":\"w\"}", f1.payload);
    const f2 = (try r.next()).?;
    try std.testing.expectEqual(Type.eof, f2.t);
    try std.testing.expect((try r.next()) == null);
    r.compact();
    try std.testing.expectEqual(@as(usize, 0), r.buf.items.len);
}
