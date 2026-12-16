// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Thin, error-returning wrappers over raw Linux syscalls.
const std = @import("std");
pub const linux = std.os.linux;
pub const fd_t = linux.fd_t;

pub const Error = error{ WouldBlock, Interrupted, NotFound, Exists, InProgress, Syscall };

/// errno of the last failed syscall (single-threaded process).
pub var last_errno: linux.E = .SUCCESS;

pub fn check(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    last_errno = e;
    return switch (e) {
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .NOENT => error.NotFound,
        .EXIST => error.Exists,
        .INPROGRESS => error.InProgress,
        else => error.Syscall,
    };
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) {
        return check(linux.read(fd, buf.ptr, buf.len)) catch |e| switch (e) {
            error.Interrupted => continue,
            else => e,
        };
    }
}

pub fn write(fd: fd_t, buf: []const u8) Error!usize {
    while (true) {
        return check(linux.write(fd, buf.ptr, buf.len)) catch |e| switch (e) {
            error.Interrupted => continue,
            else => e,
        };
    }
}

/// Blocking write of the whole buffer (for regular files).
pub fn writeAll(fd: fd_t, buf: []const u8) Error!void {
    var off: usize = 0;
    while (off < buf.len) off += try write(fd, buf[off..]);
}

/// send() without SIGPIPE.
pub fn send(fd: fd_t, buf: []const u8) Error!usize {
    while (true) {
        return check(linux.sendto(fd, buf.ptr, buf.len, linux.MSG.NOSIGNAL, null, 0)) catch |e| switch (e) {
            error.Interrupted => continue,
            else => e,
        };
    }
}

pub fn nowSec() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

pub fn randomBytes(buf: []u8) void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = check(linux.getrandom(buf[off..].ptr, buf.len - off, 0)) catch continue;
        off += n;
    }
}

pub fn setNonBlock(fd: fd_t) void {
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    _ = linux.fcntl(fd, linux.F.SETFL, fl | (1 << @bitOffsetOf(linux.O, "NONBLOCK")));
}

pub fn setCloexec(fd: fd_t) void {
    _ = linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC);
}

fn setIntOpt(fd: fd_t, level: i32, opt: u32, v: c_int) void {
    _ = linux.setsockopt(fd, level, opt, std.mem.asBytes(&v), @sizeOf(c_int));
}

/// Kernel-level liveness detection: no userspace wakeups while idle.
pub fn setKeepalive(fd: fd_t) void {
    setIntOpt(fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE, 1);
    setIntOpt(fd, linux.IPPROTO.TCP, linux.TCP.KEEPIDLE, 60);
    setIntOpt(fd, linux.IPPROTO.TCP, linux.TCP.KEEPINTVL, 15);
    setIntOpt(fd, linux.IPPROTO.TCP, linux.TCP.KEEPCNT, 4);
    setIntOpt(fd, linux.IPPROTO.TCP, linux.TCP.USER_TIMEOUT, 120_000);
    setIntOpt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, 1);
}

/// Listening TCP socket on 0.0.0.0:port, non-blocking.
pub fn listenTcp(port: u16) !fd_t {
    const fd: fd_t = @intCast(try check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0)));
    errdefer close(fd);
    setIntOpt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, 1);
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    _ = try check(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
    _ = try check(linux.listen(fd, 128));
    return fd;
}

pub fn accept(fd: fd_t) Error!fd_t {
    return @intCast(try check(linux.accept4(fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC)));
}

/// Accept with the peer's IPv4 address.
pub fn acceptPeer(fd: fd_t) Error!struct { fd: fd_t, ip: [4]u8 } {
    var sa: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    const c: fd_t = @intCast(try check(linux.accept4(fd, @ptrCast(&sa), &len, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC)));
    return .{ .fd = c, .ip = @bitCast(sa.addr) };
}

/// Resolve host (IPv4) via libc getaddrinfo. Blocking, but only used for rare outbound calls.
pub fn resolve4(host: []const u8) !u32 {
    var buf: [256]u8 = undefined;
    if (host.len >= buf.len) return error.HostTooLong;
    @memcpy(buf[0..host.len], host);
    buf[host.len] = 0;
    const hints: std.c.addrinfo = .{
        .flags = .{},
        .family = linux.AF.INET,
        .socktype = linux.SOCK.STREAM,
        .protocol = 0,
        .addrlen = 0,
        .addr = null,
        .canonname = null,
        .next = null,
    };
    var res: ?*std.c.addrinfo = null;
    if (@intFromEnum(std.c.getaddrinfo(@ptrCast(&buf), null, &hints, &res)) != 0) return error.ResolveFailed;
    defer std.c.freeaddrinfo(res.?);
    const sa: *const linux.sockaddr.in = @ptrCast(@alignCast(res.?.addr.?));
    return sa.addr;
}

/// Start a non-blocking connect. Completion is signalled by EPOLLOUT; then call connectResult.
pub fn connectStart(host: []const u8, port: u16) !fd_t {
    const ip = try resolve4(host);
    const fd: fd_t = @intCast(try check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0)));
    errdefer close(fd);
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = ip };
    _ = check(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) catch |e| switch (e) {
        error.InProgress => {},
        else => return e,
    };
    return fd;
}

pub fn connectResult(fd: fd_t) bool {
    var err: c_int = 0;
    var len: linux.socklen_t = @sizeOf(c_int);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&err), &len)) != .SUCCESS) return false;
    return err == 0;
}

pub fn ignoreSigpipe() void {
    const act: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.PIPE, &act, null);
}

/// Null-terminated copy into a caller buffer.
pub fn z(buf: []u8, s: []const u8) ![*:0]const u8 {
    if (s.len + 1 > buf.len) return error.PathTooLong;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

pub const Stat = struct { size: u64, mtime: i64, mode: u32, uid: u32, gid: u32 };

pub fn stat(path: []const u8) !Stat {
    var pb: [4096]u8 = undefined;
    var sx: linux.Statx = undefined;
    _ = try check(linux.statx(linux.AT.FDCWD, try z(&pb, path), 0, .{ .SIZE = true, .MTIME = true, .MODE = true, .UID = true, .GID = true }, &sx));
    return .{ .size = sx.size, .mtime = sx.mtime.sec, .mode = sx.mode, .uid = sx.uid, .gid = sx.gid };
}

pub fn unlink(path: []const u8) void {
    var pb: [4096]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, z(&pb, path) catch return, 0);
}

pub fn rename(from: []const u8, to: []const u8) !void {
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    _ = try check(linux.renameat(linux.AT.FDCWD, try z(&a, from), linux.AT.FDCWD, try z(&b, to)));
}

/// Copy permissions/ownership from `st` onto `path`; failures are ignored (e.g. not root).
pub fn copyOwnership(path: []const u8, st: Stat) void {
    var pb: [4096]u8 = undefined;
    const p = z(&pb, path) catch return;
    _ = linux.fchmodat(linux.AT.FDCWD, p, @intCast(st.mode & 0o7777));
    _ = linux.fchownat(linux.AT.FDCWD, p, st.uid, st.gid, 0);
}

pub fn fsyncPath(path: []const u8) void {
    var pb: [4096]u8 = undefined;
    const fd = check(linux.openat(linux.AT.FDCWD, z(&pb, path) catch return, .{ .CLOEXEC = true }, 0)) catch return;
    _ = linux.fsync(@intCast(fd));
    close(@intCast(fd));
}

pub fn openWrite(path: []const u8) !fd_t {
    var pb: [4096]u8 = undefined;
    return @intCast(try check(linux.openat(linux.AT.FDCWD, try z(&pb, path), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644)));
}

pub fn exists(path: []const u8) bool {
    _ = stat(path) catch return false;
    return true;
}

/// One-shot monotonic timer fd that becomes readable after `seconds`. Exists only while armed.
pub fn timerOnce(seconds: i64) !fd_t {
    const fd: fd_t = @intCast(try check(linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true })));
    const spec = linux.itimerspec{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = @intCast(seconds), .nsec = 0 } };
    _ = try check(linux.timerfd_settime(fd, .{}, &spec, null));
    return fd;
}
