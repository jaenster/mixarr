// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Tiny async HTTP/1.1 client. One request per connection. Plain http is handled on the loop;
//! https runs in a short-lived `mixarr fetch` child (std.http.Client with system CAs).
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");
const proc = @import("proc.zig");

/// status 0 means a network-level failure; `body` then holds the reason.
pub const Callback = *const fn (ctx: *anyopaque, status: u16, body: []const u8) void;

pub const Url = struct { host: []const u8, port: u16, base: []const u8 };

pub fn parseUrl(url: []const u8) !Url {
    const rest = if (std.mem.startsWith(u8, url, "http://")) url[7..] else if (std.mem.startsWith(u8, url, "https://")) return error.HttpsUnsupported else url;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const hostport = rest[0..slash];
    const base = std.mem.trimEnd(u8, rest[slash..], "/");
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| {
        return .{ .host = hostport[0..c], .port = try std.fmt.parseInt(u16, hostport[c + 1 ..], 10), .base = base };
    }
    return .{ .host = hostport, .port = 80, .base = base };
}

const Req = struct {
    loop: *lp.Loop,
    gpa: std.mem.Allocator,
    w: lp.Watch,
    timer: lp.Watch,
    connected: bool = false,
    out: []u8,
    out_off: usize = 0,
    in: std.ArrayList(u8) = .empty,
    ctx: *anyopaque,
    cb: Callback,
    done: bool = false,

    fn onSock(w: *lp.Watch, ev: u32) void {
        const r: *Req = @fieldParentPtr("w", w);
        if (!r.connected) {
            if (!sys.connectResult(w.fd)) return r.finish(0, "connection refused");
            r.connected = true;
        }
        if (ev & lp.OUT != 0 and r.out_off < r.out.len) {
            while (r.out_off < r.out.len) {
                r.out_off += sys.send(w.fd, r.out[r.out_off..]) catch |e| switch (e) {
                    error.WouldBlock => return,
                    else => return r.finish(0, "send failed"),
                };
            }
            r.loop.mod(w, lp.IN | lp.RDHUP);
        }
        if (ev & (lp.IN | lp.HUP | lp.RDHUP | lp.ERR) == 0) return;
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = sys.read(w.fd, &buf) catch |e| switch (e) {
                error.WouldBlock => return,
                else => return r.finish(0, "read failed"),
            };
            if (n == 0) return r.complete();
            r.in.appendSlice(r.gpa, buf[0..n]) catch return r.finish(0, "out of memory");
            if (r.in.items.len > 256 * 1024 * 1024) return r.finish(0, "response too large");
        }
    }

    fn onTimer(w: *lp.Watch, _: u32) void {
        const r: *Req = @fieldParentPtr("timer", w);
        r.finish(0, "timed out");
    }

    fn complete(r: *Req) void {
        const resp = parseResponse(r.gpa, r.in.items) catch return r.finish(0, "bad response");
        defer r.gpa.free(resp.body);
        r.finish(resp.status, resp.body);
    }

    fn finish(r: *Req, status: u16, body: []const u8) void {
        if (r.done) return;
        r.done = true;
        r.loop.remove(&r.w);
        r.loop.remove(&r.timer);
        r.cb(r.ctx, status, body);
        r.loop.deferFree(r, destroy);
    }

    fn destroy(ctx: *anyopaque) void {
        const r: *Req = @ptrCast(@alignCast(ctx));
        r.gpa.free(r.out);
        r.in.deinit(r.gpa);
        r.gpa.destroy(r);
    }
};

/// Request authenticated with Sonarr/Radarr's X-Api-Key header.
pub fn request(loop: *lp.Loop, gpa: std.mem.Allocator, method: []const u8, url: []const u8, path: []const u8, api_key: []const u8, body: ?[]const u8, timeout_s: i64, ctx: *anyopaque, cb: Callback) void {
    requestAuth(loop, gpa, method, url, path, "X-Api-Key", api_key, body, timeout_s, ctx, cb);
}

/// Request with a custom auth header (X-Emby-Token, X-Plex-Token, ...).
pub fn requestAuth(loop: *lp.Loop, gpa: std.mem.Allocator, method: []const u8, url: []const u8, path: []const u8, auth_header: []const u8, token: []const u8, body: ?[]const u8, timeout_s: i64, ctx: *anyopaque, cb: Callback) void {
    const full = std.fmt.allocPrint(gpa, "{s}{s}", .{ std.mem.trimEnd(u8, url, "/"), path }) catch return cb(ctx, 0, "out of memory");
    defer gpa.free(full);
    fetch(loop, gpa, .{ .method = method, .url = full, .headers = &.{.{ auth_header, token }}, .body = body }, timeout_s, ctx, cb);
}

pub const Fetch = struct {
    method: []const u8 = "GET",
    /// Full URL including the path and query.
    url: []const u8,
    headers: []const [2][]const u8 = &.{},
    body: ?[]const u8 = null,
    content_type: []const u8 = "application/json",
};

pub fn fetch(loop: *lp.Loop, gpa: std.mem.Allocator, f: Fetch, timeout_s: i64, ctx: *anyopaque, cb: Callback) void {
    const r = if (std.mem.startsWith(u8, f.url, "https://")) startTls(loop, gpa, f, timeout_s, ctx, cb) else start(loop, gpa, f, timeout_s, ctx, cb);
    r catch |e| cb(ctx, 0, @errorName(e));
}

fn start(loop: *lp.Loop, gpa: std.mem.Allocator, f: Fetch, timeout_s: i64, ctx: *anyopaque, cb: Callback) !void {
    const u = try parseUrl(f.url);
    const b = f.body orelse "";
    var hdrs: std.ArrayList(u8) = .empty;
    defer hdrs.deinit(gpa);
    for (f.headers) |h| try hdrs.print(gpa, "{s}: {s}\r\n", .{ h[0], h[1] });
    if (f.body != null) try hdrs.print(gpa, "Content-Type: {s}\r\n", .{f.content_type});
    var port_buf: [8]u8 = undefined;
    const port = if (u.port == 80) "" else try std.fmt.bufPrint(&port_buf, ":{d}", .{u.port});
    const out = try std.fmt.allocPrint(gpa, "{s} {s} HTTP/1.1\r\nHost: {s}{s}\r\nAccept: application/json\r\nConnection: close\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{
        f.method, if (u.base.len == 0) "/" else u.base, u.host, port, hdrs.items, b.len, b,
    });
    errdefer gpa.free(out);
    const fd = try sys.connectStart(u.host, u.port);
    errdefer sys.close(fd);
    const tfd = try sys.timerOnce(timeout_s);
    errdefer sys.close(tfd);
    const r = try gpa.create(Req);
    r.* = .{ .loop = loop, .gpa = gpa, .w = .{ .fd = fd, .cb = Req.onSock }, .timer = .{ .fd = tfd, .cb = Req.onTimer }, .out = out, .ctx = ctx, .cb = cb };
    try loop.add(&r.w, lp.OUT | lp.IN | lp.RDHUP);
    try loop.add(&r.timer, lp.IN);
}

/// An https request carried out by a `mixarr fetch` child process.
const TlsReq = struct {
    loop: *lp.Loop,
    gpa: std.mem.Allocator,
    p: *proc.Proc = undefined,
    timer: lp.Watch,
    out: std.ArrayList(u8) = .empty,
    ctx: *anyopaque,
    cb: Callback,
    timed_out: bool = false,

    fn onStdout(ctx: *anyopaque, data: []const u8) void {
        const r: *TlsReq = @ptrCast(@alignCast(ctx));
        if (r.out.items.len + data.len > 64 * 1024 * 1024) return r.p.kill();
        r.out.appendSlice(r.gpa, data) catch r.p.kill();
    }

    fn onTimer(w: *lp.Watch, _: u32) void {
        const r: *TlsReq = @fieldParentPtr("timer", w);
        r.timed_out = true;
        r.loop.remove(&r.timer);
        r.p.kill();
    }

    fn onExit(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const r: *TlsReq = @ptrCast(@alignCast(ctx));
        if (!r.timed_out) r.loop.remove(&r.timer);
        sys.close(r.timer.fd);
        if (r.timed_out) {
            r.cb(r.ctx, 0, "timed out");
        } else if (!ok) {
            r.cb(r.ctx, 0, std.mem.trim(u8, err, " \r\n"));
        } else {
            const nl = std.mem.indexOfScalar(u8, r.out.items, '\n') orelse r.out.items.len;
            const status = std.fmt.parseInt(u16, r.out.items[0..nl], 10) catch 0;
            r.cb(r.ctx, status, if (status == 0) "bad response from fetch" else r.out.items[@min(nl + 1, r.out.items.len)..]);
        }
        r.out.deinit(r.gpa);
        r.gpa.destroy(r);
    }
};

fn startTls(loop: *lp.Loop, gpa: std.mem.Allocator, f: Fetch, timeout_s: i64, ctx: *anyopaque, cb: Callback) !void {
    var spec: std.ArrayList(u8) = .empty;
    defer spec.deinit(gpa);
    try writeSpec(gpa, &spec, f);
    const tfd = try sys.timerOnce(timeout_s);
    errdefer sys.close(tfd);
    const r = try gpa.create(TlsReq);
    errdefer gpa.destroy(r);
    r.* = .{ .loop = loop, .gpa = gpa, .timer = .{ .fd = tfd, .cb = TlsReq.onTimer }, .ctx = ctx, .cb = cb };
    r.p = try proc.Proc.spawn(loop, gpa, &.{ "/proc/self/exe", "fetch" }, .{ .stdin = true, .stdout = true, .background = false }, .{
        .ctx = r,
        .on_stdout = TlsReq.onStdout,
        .on_exit = TlsReq.onExit,
    });
    try loop.add(&r.timer, lp.IN);
    r.p.writeStdin(spec.items);
    r.p.closeStdin();
}

/// Request spec for the fetch child: method, url, "Name: value" headers, a blank line, then the body.
pub fn writeSpec(gpa: std.mem.Allocator, out: *std.ArrayList(u8), f: Fetch) !void {
    try out.print(gpa, "{s}\n{s}\n", .{ f.method, f.url });
    for (f.headers) |h| try out.print(gpa, "{s}: {s}\n", .{ h[0], h[1] });
    if (f.body != null) try out.print(gpa, "Content-Type: {s}\n", .{f.content_type});
    try out.appendSlice(gpa, "\n");
    if (f.body) |b| try out.appendSlice(gpa, b);
}

pub const Spec = struct { method: []const u8, url: []const u8, headers: []std.http.Header, body: ?[]const u8 };

pub fn parseSpec(a: std.mem.Allocator, raw: []const u8) !Spec {
    var rest = raw;
    const method = try takeLine(&rest);
    const url = try takeLine(&rest);
    var headers: std.ArrayList(std.http.Header) = .empty;
    while (true) {
        const l = try takeLine(&rest);
        if (l.len == 0) break;
        const c = std.mem.indexOfScalar(u8, l, ':') orelse return error.BadSpec;
        try headers.append(a, .{ .name = l[0..c], .value = std.mem.trim(u8, l[c + 1 ..], " ") });
    }
    return .{ .method = method, .url = url, .headers = headers.items, .body = if (rest.len > 0) rest else null };
}

fn takeLine(rest: *[]const u8) ![]const u8 {
    const nl = std.mem.indexOfScalar(u8, rest.*, '\n') orelse return error.BadSpec;
    const l = rest.*[0..nl];
    rest.* = rest.*[nl + 1 ..];
    return l;
}

const Response = struct { status: u16, body: []u8 };

/// Parse a full response read until EOF; handles chunked and Content-Length bodies.
pub fn parseResponse(gpa: std.mem.Allocator, raw: []const u8) !Response {
    const he = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.Bad;
    const head = raw[0..he];
    var body = raw[he + 4 ..];
    if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.")) return error.Bad;
    const status = try std.fmt.parseInt(u16, head[9..12], 10);
    var chunked = false;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |l| {
        const c = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const k = std.mem.trim(u8, l[0..c], " ");
        const v = std.mem.trim(u8, l[c + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(k, "transfer-encoding") and std.ascii.findIgnoreCase(v, "chunked") != null) chunked = true;
        if (std.ascii.eqlIgnoreCase(k, "content-length")) {
            const n = std.fmt.parseInt(usize, v, 10) catch body.len;
            body = body[0..@min(n, body.len)];
        }
    }
    if (!chunked) return .{ .status = status, .body = try gpa.dupe(u8, body) };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = body;
    while (true) {
        const le = std.mem.indexOf(u8, rest, "\r\n") orelse break;
        const size_s = std.mem.trim(u8, rest[0..le], " ");
        const semi = std.mem.indexOfScalar(u8, size_s, ';') orelse size_s.len;
        const size = std.fmt.parseInt(usize, size_s[0..semi], 16) catch break;
        if (size == 0) break;
        rest = rest[le + 2 ..];
        if (rest.len < size) {
            try out.appendSlice(gpa, rest);
            break;
        }
        try out.appendSlice(gpa, rest[0..size]);
        rest = rest[@min(size + 2, rest.len)..];
    }
    return .{ .status = status, .body = try out.toOwnedSlice(gpa) };
}

test "fetch spec roundtrip" {
    const gpa = std.testing.allocator;
    var spec: std.ArrayList(u8) = .empty;
    defer spec.deinit(gpa);
    try writeSpec(gpa, &spec, .{ .method = "POST", .url = "https://idp/token", .headers = &.{.{ "Authorization", "Basic eA==" }}, .body = "a=1\nb", .content_type = "application/x-www-form-urlencoded" });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const p = try parseSpec(arena.allocator(), spec.items);
    try std.testing.expectEqualStrings("POST", p.method);
    try std.testing.expectEqualStrings("https://idp/token", p.url);
    try std.testing.expectEqual(@as(usize, 2), p.headers.len);
    try std.testing.expectEqualStrings("Basic eA==", p.headers[0].value);
    try std.testing.expectEqualStrings("a=1\nb", p.body.?);
}

test "parse url and response" {
    const u = try parseUrl("http://radarr:7878/radarr/");
    try std.testing.expectEqualStrings("radarr", u.host);
    try std.testing.expectEqual(@as(u16, 7878), u.port);
    try std.testing.expectEqualStrings("/radarr", u.base);
    const gpa = std.testing.allocator;
    const r = try parseResponse(gpa, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n[1,2\r\n2\r\n,3\r\n1\r\n]\r\n0\r\n\r\n");
    defer gpa.free(r.body);
    try std.testing.expectEqualStrings("[1,2,3]", r.body);
    const r2 = try parseResponse(gpa, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\n\r\nno");
    defer gpa.free(r2.body);
    try std.testing.expectEqual(@as(u16, 401), r2.status);
}
