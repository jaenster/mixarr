// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Child processes (ffmpeg/ffprobe) driven by the event loop.
//! fds: 0 stdin (optional pipe), 1 stdout (optional pipe), 2 stderr (tail kept), 3 `-progress` pipe.
//! Exit is observed through a pidfd in epoll: no SIGCHLD, no polling.
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");
const linux = sys.linux;

pub const Handler = struct {
    ctx: *anyopaque,
    /// stdout data (only when spawned with `.stdout = true`).
    on_stdout: ?*const fn (ctx: *anyopaque, data: []const u8) void = null,
    /// Called when the stdin buffer has fully drained.
    on_stdin_drained: ?*const fn (ctx: *anyopaque) void = null,
    /// ffmpeg `-progress` out_time in microseconds.
    on_progress: ?*const fn (ctx: *anyopaque, out_time_us: i64) void = null,
    /// Process exited and all output was consumed. `err` is the stderr tail.
    on_exit: *const fn (ctx: *anyopaque, ok: bool, err: []const u8) void,
};

pub const Options = struct {
    stdin: bool = false,
    stdout: bool = false,
    /// Lower CPU and IO priority (be nice to the NAS).
    background: bool = true,
};

const tail_cap = 4096;

pub const Proc = struct {
    loop: *lp.Loop,
    gpa: std.mem.Allocator,
    h: Handler,
    pid: linux.pid_t = 0,
    exit_w: lp.Watch,
    err_w: lp.Watch,
    prog_w: lp.Watch,
    out_w: ?lp.Watch = null,
    in_w: ?lp.Watch = null,
    in_buf: std.ArrayList(u8) = .empty,
    in_off: usize = 0,
    in_close_when_drained: bool = false,
    prog_line: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    open_pipes: u8 = 0,
    exited: bool = false,
    status_ok: bool = false,
    done: bool = false,

    /// Heap-allocate and start. The Proc frees itself after `on_exit` (via the loop graveyard).
    pub fn spawn(loop: *lp.Loop, gpa: std.mem.Allocator, argv: []const []const u8, opts: Options, h: Handler) !*Proc {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const exe = try findExe(a, argv[0]);
        const cargv = try a.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |s, i| cargv[i] = (try a.dupeSentinel(u8, s, 0)).ptr;
        const envp = [_:null]?[*:0]const u8{ "PATH=/usr/local/bin:/usr/bin:/bin", "LC_ALL=C" };

        var p_in: [2]sys.fd_t = .{ -1, -1 };
        var p_out: [2]sys.fd_t = .{ -1, -1 };
        var p_err: [2]sys.fd_t = undefined;
        var p_prog: [2]sys.fd_t = undefined;
        const cloexec: linux.O = .{ .CLOEXEC = true };
        if (opts.stdin) _ = try sys.check(linux.pipe2(&p_in, cloexec));
        if (opts.stdout) _ = try sys.check(linux.pipe2(&p_out, cloexec));
        _ = try sys.check(linux.pipe2(&p_err, cloexec));
        _ = try sys.check(linux.pipe2(&p_prog, cloexec));
        const devnull: sys.fd_t = @intCast(try sys.check(linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0)));
        defer sys.close(devnull);

        const rc = try sys.check(linux.fork());
        if (rc == 0) {
            // Child: only async-signal-safe raw syscalls from here.
            _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
            const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
            _ = linux.sigaction(.PIPE, &dfl, null);
            if (opts.background) {
                _ = linux.syscall3(.setpriority, 0, 0, 10); // PRIO_PROCESS, self, nice 10
                _ = linux.syscall3(.ioprio_set, 1, 0, (2 << 13) | 7); // IOPRIO_WHO_PROCESS, best-effort, lowest
            }
            childFd(if (opts.stdin) p_in[0] else devnull, 0);
            childFd(if (opts.stdout) p_out[1] else devnull, 1);
            childFd(p_err[1], 2);
            childFd(p_prog[1], 3);
            _ = linux.execve(exe, cargv.ptr, &envp);
            linux.exit(127);
        }

        const pid: linux.pid_t = @intCast(rc);
        sys.close(p_err[1]);
        sys.close(p_prog[1]);
        if (opts.stdin) sys.close(p_in[0]);
        if (opts.stdout) sys.close(p_out[1]);

        const pidfd: sys.fd_t = @intCast(try sys.check(linux.pidfd_open(pid, 0)));
        const self = try gpa.create(Proc);
        self.* = .{
            .loop = loop,
            .gpa = gpa,
            .h = h,
            .pid = pid,
            .exit_w = .{ .fd = pidfd, .cb = onExitEv },
            .err_w = .{ .fd = p_err[0], .cb = onErrEv },
            .prog_w = .{ .fd = p_prog[0], .cb = onProgEv },
        };
        sys.setNonBlock(p_err[0]);
        sys.setNonBlock(p_prog[0]);
        try loop.add(&self.exit_w, lp.IN);
        try loop.add(&self.err_w, lp.IN);
        try loop.add(&self.prog_w, lp.IN);
        self.open_pipes = 2;
        if (opts.stdout) {
            sys.setNonBlock(p_out[0]);
            self.out_w = .{ .fd = p_out[0], .cb = onOutEv };
            try loop.add(&self.out_w.?, lp.IN);
            self.open_pipes += 1;
        }
        if (opts.stdin) {
            sys.setNonBlock(p_in[1]);
            self.in_w = .{ .fd = p_in[1], .cb = onInEv };
            try loop.add(&self.in_w.?, 0);
        }
        return self;
    }

    fn childFd(from: sys.fd_t, to: sys.fd_t) void {
        if (from == to) {
            _ = linux.fcntl(to, linux.F.SETFD, 0);
        } else {
            _ = linux.dup2(from, to);
        }
    }

    pub fn kill(self: *Proc) void {
        if (!self.exited) _ = linux.kill(self.pid, .KILL);
    }

    /// Queue bytes for the child's stdin.
    pub fn writeStdin(self: *Proc, data: []const u8) void {
        if (self.in_w == null) return;
        self.in_buf.appendSlice(self.gpa, data) catch {
            self.kill();
            return;
        };
        self.flushStdin();
    }

    pub fn stdinPending(self: *Proc) usize {
        return self.in_buf.items.len - self.in_off;
    }

    /// Close stdin once everything queued has been written.
    pub fn closeStdin(self: *Proc) void {
        self.in_close_when_drained = true;
        self.flushStdin();
    }

    pub fn pauseStdout(self: *Proc) void {
        if (self.out_w) |*w| self.loop.mod(w, 0);
    }

    pub fn resumeStdout(self: *Proc) void {
        if (self.out_w) |*w| self.loop.mod(w, lp.IN);
    }

    fn flushStdin(self: *Proc) void {
        const w = &(self.in_w orelse return);
        while (self.in_off < self.in_buf.items.len) {
            const n = sys.write(w.fd, self.in_buf.items[self.in_off..]) catch |e| switch (e) {
                error.WouldBlock => {
                    self.loop.mod(w, lp.OUT);
                    return;
                },
                else => {
                    // Child closed stdin (exited or failed); drop pending input.
                    self.in_buf.clearRetainingCapacity();
                    self.in_off = 0;
                    self.closeIn();
                    return;
                },
            };
            self.in_off += n;
        }
        self.in_buf.clearRetainingCapacity();
        self.in_off = 0;
        self.loop.mod(w, 0);
        if (self.in_close_when_drained) {
            self.closeIn();
        } else if (self.h.on_stdin_drained) |f| f(self.h.ctx);
    }

    fn closeIn(self: *Proc) void {
        if (self.in_w) |*w| {
            self.loop.remove(w);
            self.in_w = null;
        }
    }

    fn onInEv(w: *lp.Watch, _: u32) void {
        const self: *Proc = @fieldParentPtr("in_w", @as(*?lp.Watch, @ptrCast(w)));
        self.flushStdin();
    }

    fn onOutEv(w: *lp.Watch, _: u32) void {
        const self: *Proc = @fieldParentPtr("out_w", @as(*?lp.Watch, @ptrCast(w)));
        var buf: [65536]u8 = undefined;
        const n = sys.read(w.fd, &buf) catch |e| switch (e) {
            error.WouldBlock => return,
            else => 0,
        };
        if (n == 0) {
            self.loop.remove(w);
            self.out_w = null;
            self.pipeClosed();
            return;
        }
        if (self.h.on_stdout) |f| f(self.h.ctx, buf[0..n]);
    }

    fn onErrEv(w: *lp.Watch, _: u32) void {
        const self: *Proc = @fieldParentPtr("err_w", w);
        var buf: [4096]u8 = undefined;
        const n = sys.read(w.fd, &buf) catch |e| switch (e) {
            error.WouldBlock => return,
            else => 0,
        };
        if (n == 0) {
            self.loop.remove(w);
            self.pipeClosed();
            return;
        }
        self.tail.appendSlice(self.gpa, buf[0..n]) catch return;
        if (self.tail.items.len > tail_cap) {
            const drop = self.tail.items.len - tail_cap;
            std.mem.copyForwards(u8, self.tail.items, self.tail.items[drop..]);
            self.tail.shrinkRetainingCapacity(tail_cap);
        }
    }

    fn onProgEv(w: *lp.Watch, _: u32) void {
        const self: *Proc = @fieldParentPtr("prog_w", w);
        var buf: [4096]u8 = undefined;
        const n = sys.read(w.fd, &buf) catch |e| switch (e) {
            error.WouldBlock => return,
            else => 0,
        };
        if (n == 0) {
            self.loop.remove(w);
            self.pipeClosed();
            return;
        }
        for (buf[0..n]) |c| {
            if (c != '\n') {
                if (self.prog_line.items.len < 256) self.prog_line.append(self.gpa, c) catch {};
                continue;
            }
            const line = self.prog_line.items;
            if (std.mem.startsWith(u8, line, "out_time_us=")) {
                const v = std.fmt.parseInt(i64, line["out_time_us=".len..], 10) catch -1;
                if (v >= 0) if (self.h.on_progress) |f| f(self.h.ctx, v);
            }
            self.prog_line.clearRetainingCapacity();
        }
    }

    fn onExitEv(w: *lp.Watch, _: u32) void {
        const self: *Proc = @fieldParentPtr("exit_w", w);
        var status: i32 = 0;
        _ = linux.wait4(self.pid, &status, linux.W.NOHANG, null);
        self.exited = true;
        self.status_ok = linux.W.IFEXITED(@bitCast(status)) and linux.W.EXITSTATUS(@bitCast(status)) == 0;
        self.loop.remove(w);
        self.maybeFinish();
    }

    fn pipeClosed(self: *Proc) void {
        self.open_pipes -= 1;
        self.maybeFinish();
    }

    fn maybeFinish(self: *Proc) void {
        if (self.done or !self.exited or self.open_pipes > 0) return;
        self.done = true;
        self.closeIn();
        const tail = std.mem.trim(u8, self.tail.items, " \r\n");
        self.h.on_exit(self.h.ctx, self.status_ok, tail);
        self.loop.deferFree(self, destroy);
    }

    fn destroy(ctx: *anyopaque) void {
        const self: *Proc = @ptrCast(@alignCast(ctx));
        self.in_buf.deinit(self.gpa);
        self.prog_line.deinit(self.gpa);
        self.tail.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

/// Resolve a bare program name against a fixed search path.
fn findExe(a: std.mem.Allocator, name: []const u8) ![*:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return (try a.dupeSentinel(u8, name, 0)).ptr;
    for ([_][]const u8{ "/usr/local/bin", "/usr/bin", "/bin" }) |dir| {
        const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
        if (sys.exists(p)) return (try a.dupeSentinel(u8, p, 0)).ptr;
    }
    return error.ExecutableNotFound;
}

// ---------------------------------------------------------------- test

const T = struct {
    out: std.ArrayList(u8) = .empty,
    ok: ?bool = null,
    progress: i64 = -1,
    loop: *lp.Loop,
    fn onOut(ctx: *anyopaque, d: []const u8) void {
        const t: *T = @ptrCast(@alignCast(ctx));
        t.out.appendSlice(std.testing.allocator, d) catch unreachable;
    }
    fn onProg(ctx: *anyopaque, us: i64) void {
        const t: *T = @ptrCast(@alignCast(ctx));
        t.progress = us;
    }
    fn onExit(ctx: *anyopaque, ok: bool, _: []const u8) void {
        const t: *T = @ptrCast(@alignCast(ctx));
        t.ok = ok;
    }
};

test "spawn: stdin -> stdout roundtrip, progress fd, exit status" {
    const gpa = std.testing.allocator;
    var loop = try lp.Loop.init(gpa);
    defer loop.graveyard.deinit(gpa);
    var t = T{ .loop = &loop };
    defer t.out.deinit(gpa);
    const h = Handler{ .ctx = &t, .on_stdout = T.onOut, .on_progress = T.onProg, .on_exit = T.onExit };
    const p = try Proc.spawn(&loop, gpa, &.{ "sh", "-c", "echo out_time_us=42 >&3; tr a-z A-Z" }, .{ .stdin = true, .stdout = true }, h);
    p.writeStdin("hello");
    p.closeStdin();
    var events: [16]linux.epoll_event = undefined;
    while (t.ok == null) {
        const n = linux.epoll_wait(loop.epfd, &events, events.len, 5000);
        if (n == 0) return error.Timeout;
        for (events[0..n]) |ev| {
            const w: *lp.Watch = @ptrFromInt(ev.data.ptr);
            if (!w.dead) w.cb(w, ev.events);
        }
    }
    while (loop.graveyard.pop()) |d| d.f(d.ctx);
    try std.testing.expect(t.ok.?);
    try std.testing.expectEqualStrings("HELLO", t.out.items);
    try std.testing.expectEqual(@as(i64, 42), t.progress);
}
