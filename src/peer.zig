// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Framed, flow-controlled socket shared by the controller (per worker slot) and the worker.
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");
const proto = @import("proto.zig");

pub const Handler = struct {
    ctx: *anyopaque,
    on_frame: *const fn (ctx: *anyopaque, f: proto.Frame) void,
    /// The connection is gone; the owner may free the Peer after this returns (use the graveyard).
    on_close: *const fn (ctx: *anyopaque) void,
    /// Output buffer dropped below the low-water mark.
    on_drain: ?*const fn (ctx: *anyopaque) void = null,
};

pub const Peer = struct {
    loop: *lp.Loop,
    gpa: std.mem.Allocator,
    w: lp.Watch,
    h: Handler,
    reader: proto.Reader = .{},
    out: std.ArrayList(u8) = .empty,
    out_off: usize = 0,
    paused: bool = false,
    closed: bool = false,
    registered: u32 = 0,

    pub fn init(self: *Peer, loop: *lp.Loop, gpa: std.mem.Allocator, fd: sys.fd_t, h: Handler) !void {
        self.* = .{ .loop = loop, .gpa = gpa, .w = .{ .fd = fd, .cb = onEvent }, .h = h };
        sys.setKeepalive(fd);
        self.registered = lp.IN | lp.RDHUP;
        try loop.add(&self.w, self.registered);
    }

    fn wantEvents(self: *Peer) void {
        var ev: u32 = 0;
        if (!self.paused) ev |= lp.IN | lp.RDHUP;
        if (self.pending() > 0) ev |= lp.OUT;
        if (ev != self.registered) {
            self.registered = ev;
            self.loop.mod(&self.w, ev);
        }
    }

    pub fn pending(self: *Peer) usize {
        return self.out.items.len - self.out_off;
    }

    pub fn send(self: *Peer, t: proto.Type, payload: []const u8) void {
        if (self.closed) return;
        proto.appendChunked(self.gpa, &self.out, t, payload) catch return self.close();
        if (payload.len == 0) proto.append(self.gpa, &self.out, t, "") catch return self.close();
        self.flush();
    }

    pub fn pauseRead(self: *Peer) void {
        if (self.closed or self.paused) return;
        self.paused = true;
        self.wantEvents();
    }

    pub fn resumeRead(self: *Peer) void {
        if (self.closed or !self.paused) return;
        self.paused = false;
        self.pump();
        if (!self.closed) self.wantEvents();
    }

    fn flush(self: *Peer) void {
        const before = self.pending();
        while (self.out_off < self.out.items.len) {
            const n = sys.send(self.w.fd, self.out.items[self.out_off..]) catch |e| switch (e) {
                error.WouldBlock => break,
                else => return self.close(),
            };
            self.out_off += n;
        }
        if (self.out_off == self.out.items.len) {
            self.out.clearRetainingCapacity();
            self.out_off = 0;
        } else if (self.out_off > (4 << 20)) {
            const rest = self.out.items.len - self.out_off;
            std.mem.copyForwards(u8, self.out.items[0..rest], self.out.items[self.out_off..]);
            self.out.shrinkRetainingCapacity(rest);
            self.out_off = 0;
        }
        self.wantEvents();
        if (before >= proto.low_water and self.pending() < proto.low_water) {
            if (self.h.on_drain) |f| f(self.h.ctx);
        }
    }

    fn pump(self: *Peer) void {
        while (!self.paused and !self.closed) {
            const f = (self.reader.next() catch return self.close()) orelse break;
            self.h.on_frame(self.h.ctx, f);
        }
        if (!self.closed) self.reader.compact();
    }

    fn onEvent(w: *lp.Watch, ev: u32) void {
        const self: *Peer = @fieldParentPtr("w", w);
        if (ev & lp.OUT != 0) self.flush();
        if (self.closed) return;
        if (ev & lp.IN != 0 and !self.paused) {
            var buf: [262144]u8 = undefined;
            const n = sys.read(w.fd, &buf) catch |e| switch (e) {
                error.WouldBlock => return,
                else => return self.close(),
            };
            if (n == 0) return self.close();
            self.reader.feed(self.gpa, buf[0..n]) catch return self.close();
            self.pump();
            return;
        }
        if (ev & (lp.HUP | lp.ERR) != 0 or (ev & lp.RDHUP != 0 and !self.paused)) self.close();
    }

    pub fn close(self: *Peer) void {
        if (self.closed) return;
        self.closed = true;
        self.loop.remove(&self.w);
        self.h.on_close(self.h.ctx);
    }

    /// Free buffers (call from the owner's destroy).
    pub fn deinit(self: *Peer) void {
        self.reader.deinit(self.gpa);
        self.out.deinit(self.gpa);
    }
};
