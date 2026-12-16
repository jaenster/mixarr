// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Controller-side job execution.
//! probe -> plan -> encode (local single pass, or remote: extract | worker | mux) -> verify -> atomic replace.
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");
const proto = @import("proto.zig");
const Peer = @import("peer.zig").Peer;
const proc = @import("proc.zig");
const media = @import("media.zig");
const store_mod = @import("store.zig");
const App = @import("app.zig").App;

const log = std.log.scoped(.jobs);

/// A connected remote worker slot.
pub const Remote = struct {
    r: *Runner,
    peer: Peer,
    name: []const u8 = "",
    ready: bool = false,
    run: ?*Run = null,
    /// Job was aborted on our side; the worker still owes us its `done`.
    draining: bool = false,
    connected_at: i64,
    done_jobs: u32 = 0,

    fn onFrame(ctx: *anyopaque, f: proto.Frame) void {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        if (!self.ready) return self.handshake(f);
        if (self.draining and f.t == .done) {
            self.draining = false;
            self.r.kick();
            return;
        }
        const run = self.run orelse return;
        switch (f.t) {
            .out => run.remoteOut(f.payload),
            .progress => run.remoteProgress(std.fmt.parseInt(i64, f.payload, 10) catch return),
            .done => run.remoteDone(f.payload),
            else => {},
        }
    }

    fn handshake(self: *Remote, f: proto.Frame) void {
        if (f.t != .hello) return self.peer.close();
        var arena = std.heap.ArenaAllocator.init(self.r.app.gpa);
        defer arena.deinit();
        const Hello = struct { token: []const u8 = "", name: []const u8 = "worker", version: []const u8 = "" };
        const h = std.json.parseFromSliceLeaky(Hello, arena.allocator(), f.payload, .{ .ignore_unknown_fields = true }) catch return self.peer.close();
        const token = self.r.app.store.secret(arena.allocator(), "worker_token") catch return self.peer.close();
        if (!proto.constantTimeEql(h.token, token)) {
            log.warn("worker '{s}' rejected: bad token", .{h.name});
            self.peer.send(.reject, "bad token");
            return;
        }
        if (!std.mem.eql(u8, h.version, proto.version)) {
            self.peer.send(.reject, "protocol version mismatch; run the same mixarr version on controller and workers");
            return;
        }
        self.name = self.r.app.gpa.dupe(u8, h.name) catch return self.peer.close();
        self.ready = true;
        self.peer.send(.welcome, "");
        log.info("worker '{s}' connected", .{self.name});
        self.r.app.notify(.workers);
        self.r.kick();
    }

    fn onClose(ctx: *anyopaque) void {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        if (self.ready) log.info("worker '{s}' disconnected", .{self.name});
        for (self.r.remotes.items, 0..) |x, i| if (x == self) {
            _ = self.r.remotes.swapRemove(i);
            break;
        };
        if (self.run) |run| run.fail("worker disconnected");
        self.r.app.notify(.workers);
        self.r.app.loop.deferFree(self, destroy);
    }

    fn onDrain(ctx: *anyopaque) void {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        if (self.run) |run| if (run.extract) |p| p.resumeStdout();
    }

    fn destroy(ctx: *anyopaque) void {
        const self: *Remote = @ptrCast(@alignCast(ctx));
        self.peer.deinit();
        if (self.name.len > 0) self.r.app.gpa.free(self.name);
        self.r.app.gpa.destroy(self);
    }
};

pub const Runner = struct {
    app: *App,
    listen_w: lp.Watch,
    remotes: std.ArrayList(*Remote) = .empty,
    runs: std.ArrayList(*Run) = .empty,
    local_running: u32 = 0,

    pub fn init(self: *Runner, app: *App, port: u16) !void {
        self.* = .{ .app = app, .listen_w = .{ .fd = try sys.listenTcp(port), .cb = onAccept } };
        try app.loop.add(&self.listen_w, lp.IN);
    }

    fn onAccept(w: *lp.Watch, _: u32) void {
        const self: *Runner = @fieldParentPtr("listen_w", w);
        while (true) {
            const fd = sys.accept(w.fd) catch return;
            const r = self.app.gpa.create(Remote) catch {
                sys.close(fd);
                continue;
            };
            r.* = .{ .r = self, .peer = undefined, .connected_at = sys.nowSec() };
            r.peer.init(&self.app.loop, self.app.gpa, fd, .{ .ctx = r, .on_frame = Remote.onFrame, .on_close = Remote.onClose, .on_drain = Remote.onDrain }) catch {
                sys.close(fd);
                self.app.gpa.destroy(r);
                continue;
            };
            self.remotes.append(self.app.gpa, r) catch r.peer.close();
        }
    }

    fn localSlots(self: *Runner) u32 {
        var buf: [64]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        return @intCast(@max(0, self.app.store.settingInt(fba.allocator(), "local_slots", 1) catch 1));
    }

    /// Start queued jobs while there is capacity. Remote workers are preferred to spare the NAS CPU.
    pub fn kick(self: *Runner) void {
        while (true) {
            var target: ?*Remote = null;
            for (self.remotes.items) |r| if (r.ready and r.run == null and !r.draining) {
                target = r;
                break;
            };
            if (target == null and self.local_running >= self.localSlots()) return;
            var arena = std.heap.ArenaAllocator.init(self.app.gpa);
            defer arena.deinit();
            const job = (self.app.store.nextQueuedJob(arena.allocator()) catch return) orelse return;
            self.startRun(job, target) catch |e| {
                log.err("job {d}: cannot start: {s}", .{ job.id, @errorName(e) });
                self.app.store.jobFinished(job.id, "failed", @errorName(e)) catch {};
                self.app.store.setMediaStatus(job.media_id, "error", @errorName(e)) catch {};
                self.app.notify(.queue);
            };
        }
    }

    fn startRun(self: *Runner, job: store_mod.Job, remote: ?*Remote) !void {
        const gpa = self.app.gpa;
        const run = try gpa.create(Run);
        errdefer gpa.destroy(run);
        run.* = .{ .r = self, .arena = std.heap.ArenaAllocator.init(gpa), .job_id = job.id, .media_id = job.media_id, .remote = remote, .local_slot = remote == null };
        errdefer run.arena.deinit();
        const a = run.arena.allocator();
        const m = (try self.app.store.mediaById(a, job.media_id)) orelse return error.MediaGone;
        const inst = (try self.app.store.instance(a, m.instance_id)) orelse return error.InstanceGone;
        run.media = m;
        run.inst = inst;
        run.profile = (try self.app.store.profile(a, inst.profile_id)) orelse return error.ProfileGone;
        const worker_name = if (remote) |rm| rm.name else "local";
        try self.app.store.jobStarted(job.id, worker_name);
        try self.app.store.setMediaStatus(job.media_id, "processing", "");
        try self.runs.append(gpa, run);
        if (remote) |rm| rm.run = run else self.local_running += 1;
        log.info("job {d}: {s} on {s}", .{ job.id, m.title, worker_name });
        self.app.notify(.queue);
        self.app.notify(.library);
        run.startProbe();
    }

    pub fn cancel(self: *Runner, job_id: i64) void {
        for (self.runs.items) |run| if (run.job_id == job_id) return run.abort("cancelled", "cancelled");
    }

    pub fn progressOf(self: *Runner, job_id: i64) ?*Run {
        for (self.runs.items) |run| if (run.job_id == job_id) return run;
        return null;
    }
};

pub const Phase = enum { probing, encoding, muxing, verifying };

pub const Run = struct {
    r: *Runner,
    arena: std.heap.ArenaAllocator,
    job_id: i64,
    media_id: i64,
    remote: ?*Remote,
    local_slot: bool,
    media: store_mod.Media = undefined,
    inst: store_mod.Instance = undefined,
    profile: media.Profile = undefined,
    phase: Phase = .probing,
    probe: media.Probe = undefined,
    adds: []media.Add = &.{},
    src_stat: sys.Stat = undefined,
    tmp_path: []const u8 = "",
    container: media.Container = .mkv,
    out_probe: media.Probe = undefined,
    src_hash: []const u8 = "",
    enc_path: []const u8 = "",
    enc_fd: sys.fd_t = -1,
    stdout_buf: std.ArrayList(u8) = .empty,
    p: ?*proc.Proc = null,
    extract: ?*proc.Proc = null,
    permille: i64 = 0,
    finished: bool = false,
    freeing: bool = false,
    remote_done: bool = false,
    extract_done: bool = false,

    fn app(self: *Run) *App {
        return self.r.app;
    }

    fn spawn(self: *Run, argv: []const []const u8, opts: proc.Options, on_exit: *const fn (*anyopaque, bool, []const u8) void) !*proc.Proc {
        return proc.Proc.spawn(&self.app().loop, self.app().gpa, argv, opts, .{
            .ctx = self,
            .on_stdout = collectStdout,
            .on_progress = onProgress,
            .on_exit = on_exit,
        });
    }

    fn collectStdout(ctx: *anyopaque, data: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.stdout_buf.appendSlice(self.arena.allocator(), data) catch {};
    }

    // ---- 1. probe the source and plan

    fn startProbe(self: *Run) void {
        self.src_stat = sys.stat(self.media.path) catch return self.fail("source file not found");
        const argv = media.probeArgs(self.media.path);
        self.stdout_buf = .empty;
        self.p = self.spawn(&argv, .{ .stdout = true }, onProbed) catch return self.fail("cannot run ffprobe");
    }

    fn onProbed(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.p = null;
        if (self.finished) return self.maybeFree();
        if (!ok) return self.failf("ffprobe failed: {s}", .{err});
        const a = self.arena.allocator();
        self.probe = media.parseProbe(a, self.stdout_buf.items) catch return self.fail("cannot parse ffprobe output");
        self.container = media.Container.fromPath(self.media.path) orelse return self.finish("skipped", "unsupported container (supported: mkv, mp4, m4v, mov, ts, m2ts, mpg, wmv)", "");
        if (!self.container.matches(self.probe.format)) return self.finishf("skipped", "file content ({s}) does not match its extension", .{self.probe.format});
        self.adds = media.plan(a, self.probe.tracks, self.profile) catch return self.fail("out of memory");
        if (self.adds.len == 0) return self.finish("done", "", "already compatible");

        const dir = std.fs.path.dirname(self.media.path) orelse ".";
        self.tmp_path = std.fmt.allocPrint(a, "{s}/.mixarr-{d}.tmp{s}", .{ dir, self.job_id, std.fs.path.extension(self.media.path) }) catch return self.fail("oom");
        self.enc_path = std.fmt.allocPrint(a, "{s}/.mixarr-{d}.enc.mka", .{ dir, self.job_id }) catch return self.fail("oom");
        self.phase = .encoding;
        if (self.remote != null) self.startRemote() else self.startLocal();
    }

    // ---- 2a. local: one ffmpeg pass encodes and remuxes

    fn startLocal(self: *Run) void {
        const a = self.arena.allocator();
        const argv = media.muxArgs(a, self.media.path, null, .encode_from_source, self.probe.tracks, self.adds, self.profile, self.container, self.tmp_path) catch return self.fail("oom");
        self.p = self.spawn(argv, .{}, onMuxed) catch return self.fail("cannot run ffmpeg");
    }

    // ---- 2b. remote: extract source tracks -> worker -> encoded file, then mux

    fn startRemote(self: *Run) void {
        const a = self.arena.allocator();
        var srcs: std.ArrayList(u32) = .empty;
        var specs: std.ArrayList(media.EncodeSpec) = .empty;
        for (self.adds) |ad| {
            const k = std.mem.indexOfScalar(u32, srcs.items, ad.src) orelse blk: {
                srcs.append(a, ad.src) catch return self.fail("oom");
                break :blk srcs.items.len - 1;
            };
            specs.append(a, .{ .input = @intCast(k), .codec = ad.codec, .channels = ad.channels, .bitrate = ad.bitrate }) catch return self.fail("oom");
        }
        self.enc_fd = sys.openWrite(self.enc_path) catch return self.fail("cannot create temp file next to the source");
        const msg = std.json.Stringify.valueAlloc(a, .{ .job = self.job_id, .specs = specs.items }, .{}) catch return self.fail("oom");
        self.remote.?.peer.send(.job, msg);
        const argv = media.extractArgs(a, self.media.path, srcs.items) catch return self.fail("oom");
        self.extract = proc.Proc.spawn(&self.app().loop, self.app().gpa, argv, .{ .stdout = true }, .{
            .ctx = self,
            .on_stdout = extractOut,
            .on_exit = extractExit,
        }) catch return self.fail("cannot run ffmpeg");
    }

    fn extractOut(ctx: *anyopaque, data: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        const rm = self.remote orelse return;
        rm.peer.send(.data, data);
        if (rm.peer.pending() > proto.high_water) if (self.extract) |p| p.pauseStdout();
    }

    fn extractExit(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.extract = null;
        if (self.finished) return self.maybeFree();
        if (!ok) return self.failf("extracting audio failed: {s}", .{err});
        self.extract_done = true;
        if (self.remote) |rm| rm.peer.send(.eof, "");
    }

    fn remoteOut(self: *Run, data: []const u8) void {
        if (self.finished or self.enc_fd < 0) return;
        sys.writeAll(self.enc_fd, data) catch return self.fail("writing encoded audio failed");
    }

    fn remoteProgress(self: *Run, us: i64) void {
        self.setProgress(@divTrunc(us * 800, @max(1, self.durationUs())));
    }

    fn remoteDone(self: *Run, payload: []const u8) void {
        if (self.finished) return;
        const Done = struct { ok: bool = false, @"error": []const u8 = "" };
        const d = std.json.parseFromSliceLeaky(Done, self.arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch Done{ .@"error" = "bad reply" };
        if (self.remote) |rm| {
            rm.run = null;
            rm.done_jobs += 1;
        }
        self.remote_done = true;
        if (!d.ok) return self.failf("worker failed: {s}", .{d.@"error"});
        if (!self.extract_done) return self.fail("worker finished before the source was sent");
        sys.close(self.enc_fd);
        self.enc_fd = -1;
        self.phase = .muxing;
        self.setProgress(800);
        const a = self.arena.allocator();
        const argv = media.muxArgs(a, self.media.path, self.enc_path, .second_input, self.probe.tracks, self.adds, self.profile, self.container, self.tmp_path) catch return self.fail("oom");
        self.p = self.spawn(argv, .{}, onMuxed) catch return self.fail("cannot run ffmpeg");
        // The worker slot is free again while we mux.
        self.remote = null;
        self.r.kick();
    }

    // ---- 3. verify the result

    fn onMuxed(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.p = null;
        if (self.finished) return self.maybeFree();
        if (!ok) return self.failf("ffmpeg failed: {s}", .{err});
        self.phase = .verifying;
        const argv = media.probeArgs(self.tmp_path);
        self.stdout_buf = .empty;
        self.p = self.spawn(&argv, .{ .stdout = true }, onVerified) catch return self.fail("cannot run ffprobe");
    }

    fn onVerified(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.p = null;
        if (self.finished) return self.maybeFree();
        if (!ok) return self.failf("verification probe failed: {s}", .{err});
        const a = self.arena.allocator();
        const out = media.parseProbe(a, self.stdout_buf.items) catch return self.fail("cannot parse verification probe");
        const want = self.probe.kept_streams + @as(u32, @intCast(self.adds.len));
        if (out.kept_streams != want) return self.failf("verification: expected {d} streams, got {d}", .{ want, out.kept_streams });
        const tolerance = @max(2.0, self.probe.duration * 0.005);
        if (@abs(out.duration - self.probe.duration) > tolerance) return self.failf("verification: duration {d:.1}s differs from source {d:.1}s", .{ out.duration, self.probe.duration });
        self.out_probe = out;

        // Every original stream must be bit-identical: only tracks were added.
        const argv = media.hashArgs(a, self.media.path, .source, self.probe.tracks, self.adds, self.profile) catch return self.fail("oom");
        self.stdout_buf = .empty;
        self.p = self.spawn(argv, .{ .stdout = true }, onSourceHashed) catch return self.fail("cannot run ffmpeg");
    }

    fn onSourceHashed(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.p = null;
        if (self.finished) return self.maybeFree();
        if (!ok) return self.failf("hashing the source failed: {s}", .{err});
        const a = self.arena.allocator();
        self.src_hash = media.hashValues(a, self.stdout_buf.items) catch return self.fail("oom");
        const argv = media.hashArgs(a, self.tmp_path, .output, self.probe.tracks, self.adds, self.profile) catch return self.fail("oom");
        self.stdout_buf = .empty;
        self.p = self.spawn(argv, .{ .stdout = true }, onOutputHashed) catch return self.fail("cannot run ffmpeg");
    }

    fn onOutputHashed(ctx: *anyopaque, ok: bool, err: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.p = null;
        if (self.finished) return self.maybeFree();
        if (!ok) return self.failf("hashing the result failed: {s}", .{err});
        const a = self.arena.allocator();
        const out_hash = media.hashValues(a, self.stdout_buf.items) catch return self.fail("oom");
        if (self.src_hash.len == 0 or !std.mem.eql(u8, self.src_hash, out_hash)) return self.fail("verification: original streams are not bit-identical; file left untouched");
        const out = self.out_probe;

        // ---- 4. replace atomically, unless the source changed meanwhile (e.g. an upgrade was imported)
        const now = sys.stat(self.media.path) catch return self.fail("source disappeared during processing");
        if (now.size != self.src_stat.size or now.mtime != self.src_stat.mtime) return self.fail("source changed during processing; will be re-evaluated");
        sys.copyOwnership(self.tmp_path, self.src_stat);
        sys.fsyncPath(self.tmp_path);
        sys.rename(self.tmp_path, self.media.path) catch return self.fail("rename over the original failed");
        sys.unlink(self.enc_path);
        self.app().rescan(self.inst, self.media.arr_item_id);
        self.app().notifyServers(self.media.path);
        const audio = media.describeTracks(a, out.tracks) catch "";
        const added = media.describePlan(a, self.adds) catch "";
        self.finish("done", "", added);
        self.app().store.setMediaProbe(self.media_id, "ok", audio, "", added) catch {};
    }

    // ---- bookkeeping

    fn durationUs(self: *Run) i64 {
        return @intFromFloat(@max(1.0, self.probe.duration) * 1_000_000.0);
    }

    fn onProgress(ctx: *anyopaque, us: i64) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        const base: i64 = if (self.phase == .muxing) 800 else 0;
        const span: i64 = if (self.phase == .muxing) 200 else 1000;
        if (self.phase == .muxing or self.phase == .encoding) self.setProgress(base + @divTrunc(us * span, self.durationUs()));
    }

    fn setProgress(self: *Run, permille: i64) void {
        const p = std.math.clamp(permille, 0, 999);
        if (p - self.permille < 5 and p >= self.permille) return;
        self.permille = p;
        self.app().store.jobProgress(self.job_id, p) catch {};
        self.app().notify(.queue);
    }

    fn finishf(self: *Run, state: []const u8, comptime f: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.arena.allocator(), f, args) catch "skipped";
        self.finish(state, msg, "");
    }

    fn failf(self: *Run, comptime f: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.arena.allocator(), f, args) catch "error";
        self.fail(msg);
    }

    fn fail(self: *Run, msg: []const u8) void {
        self.abort("failed", msg);
    }

    fn abort(self: *Run, state: []const u8, msg: []const u8) void {
        if (self.finished) return;
        if (self.p) |p| p.kill();
        if (self.extract) |p| p.kill();
        if (self.remote) |rm| if (!self.remote_done and !rm.peer.closed) {
            rm.peer.send(.cancel, "");
            rm.draining = true;
        };
        const media_status = if (std.mem.eql(u8, state, "cancelled")) "needs" else "error";
        self.finish(state, msg, "");
        self.app().store.setMediaStatus(self.media_id, media_status, msg) catch {};
    }

    fn finish(self: *Run, state: []const u8, err: []const u8, note: []const u8) void {
        if (self.finished) return;
        self.finished = true;
        if (std.mem.eql(u8, state, "failed")) log.err("job {d}: {s}", .{ self.job_id, err }) else log.info("job {d}: {s} {s}", .{ self.job_id, state, note });
        if (self.enc_fd >= 0) sys.close(self.enc_fd);
        if (self.tmp_path.len > 0) sys.unlink(self.tmp_path);
        if (self.enc_path.len > 0) sys.unlink(self.enc_path);
        self.app().store.jobFinished(self.job_id, state, err) catch {};
        if (std.mem.eql(u8, state, "skipped")) {
            self.app().store.setMediaStatus(self.media_id, "skipped", err) catch {};
        } else if (std.mem.eql(u8, state, "done") and self.adds.len == 0) {
            const audio = media.describeTracks(self.arena.allocator(), self.probe.tracks) catch "";
            self.app().store.setMediaProbe(self.media_id, "ok", audio, "", note) catch {};
        }
        if (self.remote) |rm| {
            if (rm.run == self) rm.run = null;
            self.remote = null;
        }
        if (self.local_slot) self.r.local_running -|= 1;
        for (self.r.runs.items, 0..) |x, i| if (x == self) {
            _ = self.r.runs.swapRemove(i);
            break;
        };
        self.app().notify(.queue);
        self.app().notify(.library);
        self.maybeFree();
        self.r.kick();
    }

    /// Free once finished and every child process has reported its exit.
    fn maybeFree(self: *Run) void {
        if (!self.finished or self.p != null or self.extract != null or self.freeing) return;
        self.freeing = true;
        self.app().loop.deferFree(self, destroy);
    }

    fn destroy(ctx: *anyopaque) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        self.arena.deinit();
        self.app().gpa.destroy(self);
    }
};
