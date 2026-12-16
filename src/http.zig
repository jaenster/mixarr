// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Minimal HTTP/1.1 server on the epoll loop: keep-alive, Content-Length bodies,
//! and long-lived chunked SSE streams for Datastar.
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");

const max_head = 16 * 1024;
const max_body = 8 * 1024 * 1024;
/// A stream client this far behind is dropped rather than buffered forever.
const max_out = 8 * 1024 * 1024;

pub const Request = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    body: []const u8,
    headers: [][2][]const u8,
    arena: std.mem.Allocator,
    /// IPv4 address of the TCP peer (the proxy, when there is one).
    peer: [4]u8 = .{ 0, 0, 0, 0 },

    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h[0], name)) return h[1];
        return null;
    }

    pub fn cookie(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h[0], "cookie")) continue;
            var it = std.mem.splitScalar(u8, h[1], ';');
            while (it.next()) |part| {
                const kv = std.mem.trim(u8, part, " ");
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
            }
        }
        return null;
    }

    pub fn queryParam(self: *const Request, name: []const u8) ?[]const u8 {
        return findParam(self.arena, self.query, name);
    }

    /// application/x-www-form-urlencoded body field.
    pub fn form(self: *const Request, name: []const u8) ?[]const u8 {
        return findParam(self.arena, self.body, name);
    }

    pub fn formOr(self: *const Request, name: []const u8, default: []const u8) []const u8 {
        return self.form(name) orelse default;
    }

    pub fn formInt(self: *const Request, name: []const u8, default: i64) i64 {
        const v = self.form(name) orelse return default;
        return std.fmt.parseInt(i64, std.mem.trim(u8, v, " "), 10) catch default;
    }

    pub fn formBool(self: *const Request, name: []const u8) bool {
        const v = self.form(name) orelse return false;
        return std.mem.eql(u8, v, "on") or std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
    }
};

pub fn findParam(a: std.mem.Allocator, qs: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, qs, '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
        const k = urlDecode(a, kv[0..eq]) catch continue;
        if (!std.mem.eql(u8, k, name)) continue;
        return urlDecode(a, if (eq < kv.len) kv[eq + 1 ..] else "") catch null;
    }
    return null;
}

pub fn urlDecode(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, s, "%+") == null) return s;
    var out = try a.alloc(u8, s.len);
    var i: usize = 0;
    var o: usize = 0;
    while (i < s.len) : (o += 1) {
        if (s[i] == '+') {
            out[o] = ' ';
            i += 1;
        } else if (s[i] == '%' and i + 2 < s.len) {
            out[o] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch '?';
            i += 3;
        } else {
            out[o] = s[i];
            i += 1;
        }
    }
    return out[0..o];
}

pub const Handler = struct {
    ctx: *anyopaque,
    handle: *const fn (ctx: *anyopaque, c: *Conn, r: *Request) void,
    /// Called when a streaming connection goes away.
    on_stream_close: ?*const fn (ctx: *anyopaque, c: *Conn) void = null,
};

pub const Server = struct {
    loop: *lp.Loop,
    gpa: std.mem.Allocator,
    h: Handler,
    listen_w: lp.Watch,
    streams: std.ArrayList(*Conn) = .empty,
    /// Connections whose response comes later (see Conn.hold).
    held: std.ArrayList(*Conn) = .empty,
    next_serial: u64 = 1,

    pub fn init(self: *Server, loop: *lp.Loop, gpa: std.mem.Allocator, port: u16, h: Handler) !void {
        self.* = .{ .loop = loop, .gpa = gpa, .h = h, .listen_w = .{ .fd = try sys.listenTcp(port), .cb = onAccept } };
        try loop.add(&self.listen_w, lp.IN);
    }

    /// The held connection with this serial, if it is still open. It is no longer held afterwards:
    /// respond on it and then call `resumeInput`.
    pub fn take(self: *Server, serial: u64) ?*Conn {
        for (self.held.items, 0..) |c, i| if (c.serial == serial) {
            _ = self.held.swapRemove(i);
            c.held = false;
            return c;
        };
        return null;
    }

    fn onAccept(w: *lp.Watch, _: u32) void {
        const self: *Server = @fieldParentPtr("listen_w", w);
        while (true) {
            const acc = sys.acceptPeer(w.fd) catch return;
            const fd = acc.fd;
            const c = self.gpa.create(Conn) catch {
                sys.close(fd);
                continue;
            };
            c.* = .{ .srv = self, .w = .{ .fd = fd, .cb = Conn.onEvent }, .peer = acc.ip };
            self.loop.add(&c.w, lp.IN | lp.RDHUP) catch {
                sys.close(fd);
                self.gpa.destroy(c);
            };
        }
    }
};

pub const Conn = struct {
    srv: *Server,
    w: lp.Watch,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    out_off: usize = 0,
    want_out: bool = false,
    close_after_flush: bool = false,
    closed: bool = false,
    /// Long-lived SSE stream.
    streaming: bool = false,
    /// Owner data for streams (e.g. which page is open). Freed by the owner in on_stream_close.
    user: ?*anyopaque = null,
    peer: [4]u8 = .{ 0, 0, 0, 0 },
    /// Waiting for an asynchronous response; further input is not processed meanwhile.
    held: bool = false,
    serial: u64 = 0,
    /// Inside process(): a held request answered synchronously must not re-enter it.
    in_process: bool = false,

    fn onEvent(w: *lp.Watch, ev: u32) void {
        const c: *Conn = @fieldParentPtr("w", w);
        if (ev & lp.OUT != 0) c.flush();
        if (c.closed) return;
        if (ev & lp.IN != 0) c.readAll();
        if (c.closed) return;
        if (ev & (lp.HUP | lp.ERR | lp.RDHUP) != 0 and (c.streaming or c.pendingOut() == 0)) c.close();
    }

    fn readAll(c: *Conn) void {
        var buf: [16384]u8 = undefined;
        while (true) {
            const n = sys.read(c.w.fd, &buf) catch |e| switch (e) {
                error.WouldBlock => break,
                else => return c.close(),
            };
            if (n == 0) {
                if (c.streaming or c.pendingOut() == 0) return c.close();
                c.close_after_flush = true;
                break;
            }
            if (c.streaming) continue; // nothing expected from SSE clients
            c.in.appendSlice(c.srv.gpa, buf[0..n]) catch return c.close();
            if (c.in.items.len > max_head + max_body) return c.close();
        }
        c.process();
    }

    /// Answer this request later: returns a serial for `Server.take`. The request arena is freed
    /// when the handler returns, so copy what the response needs.
    pub fn hold(c: *Conn) u64 {
        const s = c.srv.next_serial;
        c.srv.next_serial += 1;
        c.serial = s;
        c.srv.held.append(c.srv.gpa, c) catch {
            c.close();
            return s;
        };
        c.held = true;
        return s;
    }

    /// Continue with pipelined input after a held request was answered.
    pub fn resumeInput(c: *Conn) void {
        if (!c.closed and !c.in_process) c.process();
    }

    fn process(c: *Conn) void {
        c.in_process = true;
        defer c.in_process = false;
        while (!c.closed and !c.streaming and !c.held) {
            const head_end = std.mem.indexOf(u8, c.in.items, "\r\n\r\n") orelse {
                if (c.in.items.len > max_head) c.fail(431);
                return;
            };
            var arena = std.heap.ArenaAllocator.init(c.srv.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var req = parseHead(a, c.in.items[0..head_end]) catch return c.fail(400);
            if (req.header("transfer-encoding") != null) return c.fail(411);
            const clen = std.fmt.parseInt(usize, req.header("content-length") orelse "0", 10) catch return c.fail(400);
            if (clen > max_body) return c.fail(413);
            const total = head_end + 4 + clen;
            if (c.in.items.len < total) return;
            req.body = c.in.items[head_end + 4 .. total];
            req.peer = c.peer;
            if (req.header("connection")) |v| {
                if (std.ascii.eqlIgnoreCase(v, "close")) c.close_after_flush = true;
            }
            c.srv.h.handle(c.srv.h.ctx, c, &req);
            if (c.closed) return;
            const rest = c.in.items.len - total;
            std.mem.copyForwards(u8, c.in.items[0..rest], c.in.items[total..]);
            c.in.shrinkRetainingCapacity(rest);
        }
    }

    fn parseHead(a: std.mem.Allocator, head: []const u8) !Request {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        const first = lines.next() orelse return error.Bad;
        var parts = std.mem.splitScalar(u8, first, ' ');
        const method = parts.next() orelse return error.Bad;
        const target = parts.next() orelse return error.Bad;
        const q = std.mem.indexOfScalar(u8, target, '?');
        var headers: std.ArrayList([2][]const u8) = .empty;
        while (lines.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            try headers.append(a, .{ std.mem.trim(u8, l[0..colon], " "), std.mem.trim(u8, l[colon + 1 ..], " ") });
        }
        return .{
            .method = method,
            .path = try urlDecode(a, if (q) |i| target[0..i] else target),
            .query = if (q) |i| target[i + 1 ..] else "",
            .body = "",
            .headers = headers.items,
            .arena = a,
        };
    }

    fn fail(c: *Conn, status: u16) void {
        c.close_after_flush = true;
        c.respond(status, "text/plain", statusText(status));
    }

    fn pendingOut(c: *Conn) usize {
        return c.out.items.len - c.out_off;
    }

    fn append(c: *Conn, data: []const u8) void {
        if (c.closed) return;
        if (c.pendingOut() + data.len > max_out) return c.close();
        c.out.appendSlice(c.srv.gpa, data) catch return c.close();
    }

    fn print(c: *Conn, comptime f: []const u8, args: anytype) void {
        if (c.closed) return;
        c.out.print(c.srv.gpa, f, args) catch return c.close();
    }

    pub fn respond(c: *Conn, status: u16, ctype: []const u8, body: []const u8) void {
        c.respondHeaders(status, ctype, body, "");
    }

    pub fn respondHeaders(c: *Conn, status: u16, ctype: []const u8, body: []const u8, extra: []const u8) void {
        c.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}{s}\r\n", .{
            status, statusText(status), ctype, body.len, extra, if (c.close_after_flush) "Connection: close\r\n" else "",
        });
        c.append(body);
        c.flush();
    }

    pub fn redirect(c: *Conn, location: []const u8) void {
        c.redirectHeaders(location, "");
    }

    /// 303 with extra header lines (each ending in CRLF), e.g. Set-Cookie.
    pub fn redirectHeaders(c: *Conn, location: []const u8, extra: []const u8) void {
        c.print("HTTP/1.1 303 See Other\r\nLocation: {s}\r\nContent-Length: 0\r\n{s}\r\n", .{ location, extra });
        c.flush();
    }

    /// Switch this connection to a long-lived SSE stream (chunked).
    pub fn startStream(c: *Conn) void {
        c.streaming = true;
        c.srv.streams.append(c.srv.gpa, c) catch return c.close();
        c.append("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n");
        c.flush();
    }

    pub fn streamSend(c: *Conn, data: []const u8) void {
        if (data.len == 0) return;
        c.print("{x}\r\n", .{data.len});
        c.append(data);
        c.append("\r\n");
        c.flush();
    }

    fn flush(c: *Conn) void {
        while (c.out_off < c.out.items.len) {
            const n = sys.send(c.w.fd, c.out.items[c.out_off..]) catch |e| switch (e) {
                error.WouldBlock => {
                    if (!c.want_out) {
                        c.want_out = true;
                        c.srv.loop.mod(&c.w, lp.IN | lp.RDHUP | lp.OUT);
                    }
                    return;
                },
                else => return c.close(),
            };
            c.out_off += n;
        }
        c.out.clearRetainingCapacity();
        c.out_off = 0;
        if (c.want_out) {
            c.want_out = false;
            c.srv.loop.mod(&c.w, lp.IN | lp.RDHUP);
        }
        if (c.close_after_flush) c.close();
    }

    pub fn close(c: *Conn) void {
        if (c.closed) return;
        c.closed = true;
        if (c.held) {
            for (c.srv.held.items, 0..) |s, i| if (s == c) {
                _ = c.srv.held.swapRemove(i);
                break;
            };
            c.held = false;
        }
        if (c.streaming) {
            for (c.srv.streams.items, 0..) |s, i| if (s == c) {
                _ = c.srv.streams.swapRemove(i);
                break;
            };
            if (c.srv.h.on_stream_close) |f| f(c.srv.h.ctx, c);
        }
        c.srv.loop.remove(&c.w);
        c.srv.loop.deferFree(c, destroy);
    }

    fn destroy(ctx: *anyopaque) void {
        const c: *Conn = @ptrCast(@alignCast(ctx));
        c.in.deinit(c.srv.gpa);
        c.out.deinit(c.srv.gpa);
        c.srv.gpa.destroy(c);
    }
};

pub fn statusText(s: u16) []const u8 {
    return switch (s) {
        200 => "OK",
        204 => "No Content",
        303 => "See Other",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        405 => "Method Not Allowed",
        411 => "Length Required",
        413 => "Payload Too Large",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        else => "Unknown",
    };
}

test "url decode and params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a b/c", try urlDecode(a, "a+b%2Fc"));
    try std.testing.expectEqualStrings("/media/lib", findParam(a, "x=1&local=%2Fmedia%2Flib&y", "local").?);
    try std.testing.expectEqualStrings("", findParam(a, "x=1&y", "y").?);
    try std.testing.expect(findParam(a, "x=1", "z") == null);
}
