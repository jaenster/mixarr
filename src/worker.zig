// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Worker mode: connects out to the controller, receives source audio, encodes, streams the result back.
//! Needs no access to the media share. Each slot is its own connection.
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");
const proto = @import("proto.zig");
const Peer = @import("peer.zig").Peer;
const proc = @import("proc.zig");
const media = @import("media.zig");

const log = std.log.scoped(.worker);

pub const Config = struct {
    host: []const u8,
    port: u16,
    token: []const u8,
    name: []const u8,
};

pub const Slot = struct {
    loop: *lp.Loop,
    gpa: std.mem.Allocator,
    cfg: Config,
    index: usize,
    connect_w: lp.Watch = .{ .fd = -1, .cb = onConnect },
    retry_w: lp.Watch = .{ .fd = -1, .cb = onRetry },
    peer: Peer = undefined,
    connected: bool = false,
    p: ?*proc.Proc = null,
    job: i64 = 0,

    pub fn start(self: *Slot) void {
        const fd = sys.connectStart(self.cfg.host, self.cfg.port) catch |e| {
            log.warn("slot {d}: connect {s}:{d}: {s}", .{ self.index, self.cfg.host, self.cfg.port, @errorName(e) });
            return self.retryLater(5);
        };
        self.connect_w.fd = fd;
        self.loop.add(&self.connect_w, lp.OUT) catch {
            sys.close(fd);
            return self.retryLater(5);
        };
    }

    fn retryLater(self: *Slot, seconds: i64) void {
        const fd = sys.timerOnce(seconds) catch return;
        self.retry_w.fd = fd;
        self.loop.add(&self.retry_w, lp.IN) catch sys.close(fd);
    }

    fn onRetry(w: *lp.Watch, _: u32) void {
        const self: *Slot = @fieldParentPtr("retry_w", w);
        self.loop.remove(w);
        self.start();
    }

    fn onConnect(w: *lp.Watch, _: u32) void {
        const self: *Slot = @fieldParentPtr("connect_w", w);
        if (!sys.connectResult(w.fd)) {
            self.loop.remove(w);
            return self.retryLater(5);
        }
        self.loop.forget(w);
        self.peer.init(self.loop, self.gpa, w.fd, .{ .ctx = self, .on_frame = onFrame, .on_close = onClose, .on_drain = onDrain }) catch {
            sys.close(w.fd);
            return self.retryLater(5);
        };
        self.connected = true;
        var buf: [512]u8 = undefined;
        const hello = std.fmt.bufPrint(&buf, "{{\"token\":\"{s}\",\"name\":\"{s}#{d}\",\"version\":\"{s}\"}}", .{ self.cfg.token, self.cfg.name, self.index + 1, proto.version }) catch return;
        self.peer.send(.hello, hello);
    }

    fn onClose(ctx: *anyopaque) void {
        const self: *Slot = @ptrCast(@alignCast(ctx));
        log.warn("slot {d}: disconnected from controller", .{self.index});
        self.connected = false;
        if (self.p) |p| p.kill();
        self.peer.deinit();
        self.retryLater(5);
    }

    fn onDrain(ctx: *anyopaque) void {
        const self: *Slot = @ptrCast(@alignCast(ctx));
        if (self.p) |p| p.resumeStdout();
    }

    fn onFrame(ctx: *anyopaque, f: proto.Frame) void {
        const self: *Slot = @ptrCast(@alignCast(ctx));
        switch (f.t) {
            .welcome => log.info("slot {d}: connected to {s}:{d}", .{ self.index, self.cfg.host, self.cfg.port }),
            .reject => {
                log.err("slot {d}: rejected by controller: {s}", .{ self.index, f.payload });
                self.peer.close();
            },
            .job => self.startJob(f.payload) catch |e| {
                var buf: [256]u8 = undefined;
                self.peer.send(.done, std.fmt.bufPrint(&buf, "{{\"ok\":false,\"error\":\"worker: {s}\"}}", .{@errorName(e)}) catch "{}");
            },
            .data => if (self.p) |p| {
                p.writeStdin(f.payload);
                if (p.stdinPending() > proto.high_water) self.peer.pauseRead();
            },
            .eof => if (self.p) |p| p.closeStdin(),
            .cancel => if (self.p) |p| p.kill(),
            else => {},
        }
    }

    const JobMsg = struct { job: i64, specs: []media.EncodeSpec };

    fn startJob(self: *Slot, payload: []const u8) !void {
        if (self.p != null) return error.Busy;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const msg = try std.json.parseFromSliceLeaky(JobMsg, a, payload, .{ .ignore_unknown_fields = true });
        const argv = try media.encodeArgs(a, msg.specs);
        self.job = msg.job;
        log.info("slot {d}: job {d}: encoding {d} track(s)", .{ self.index, msg.job, msg.specs.len });
        self.p = try proc.Proc.spawn(self.loop, self.gpa, argv, .{ .stdin = true, .stdout = true }, .{
            .ctx = self,
            .on_stdout = onStdout,
            .on_stdin_drained = onStdinDrained,
            .on_progress = onProgress,
            .on_exit = onExit,
        });
    }

    fn onStdout(ctx: *anyopaque, data: []const u8) void {
        const self: *Slot = @ptrCast(@alignCast(ctx));
        if (!self.connected) return;
        self.peer.send(.out, data);
        if (self.peer.pending() > proto.high_water) if (self.p) |p| p.pauseStdout();
    }

    fn onStdinDrained(ctx: *anyopaque) void {
        const self: *Slot = @ptrCast(@alignCast(ctx));
        if (self.connected) self.peer.resumeRead();
    }

    fn onProgress(ctx: *anyopaque, us: i64) void {
        const self: *Slot = @ptrCast(@alignCast(ctx));
        if (!self.connected) return;
        var buf: [32]u8 = undefined;
        self.peer.send(.progress, std.fmt.bufPrint(&buf, "{d}", .{us}) catch return);
    }

    fn onExit(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const self: *Slot = @ptrCast(@alignCast(ctx));
        self.p = null;
        log.info("slot {d}: job {d} {s}", .{ self.index, self.job, if (ok) "done" else "failed" });
        if (!self.connected) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const msg = std.json.Stringify.valueAlloc(arena.allocator(), .{ .ok = ok, .@"error" = err }, .{}) catch return;
        self.peer.send(.done, msg);
        self.peer.resumeRead();
    }
};

pub fn run(gpa: std.mem.Allocator, cfg: Config, slots: usize) !void {
    var loop = try lp.Loop.init(gpa);
    const all = try gpa.alloc(Slot, slots);
    for (all, 0..) |*s, i| {
        s.* = .{ .loop = &loop, .gpa = gpa, .cfg = cfg, .index = i };
        s.start();
    }
    log.info("worker '{s}' with {d} slot(s) -> {s}:{d}", .{ cfg.name, slots, cfg.host, cfg.port });
    loop.run();
}
