// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Controller: wires HTTP routes, webhooks, backfill, probing, jobs and live UI pushes together.
const std = @import("std");
const sys = @import("sys.zig");
const lp = @import("loop.zig");
const http = @import("http.zig");
const hclient = @import("hclient.zig");
const mserver = @import("mserver.zig");
const ds = @import("ds.zig");
const ui = @import("ui.zig");
const arr = @import("arr.zig");
const media = @import("media.zig");
const proc = @import("proc.zig");
const store_mod = @import("store.zig");
const jobs = @import("jobs.zig");
const auth = @import("auth.zig");
const login = @import("login.zig");

const log = std.log.scoped(.app);
const A = std.mem.Allocator;

pub const Topic = enum { library, queue, workers, settings };

/// Per open page stream: which page and with which filters.
const StreamState = struct {
    page: ui.Page,
    query: []u8,
    host: []u8,
    last_hash: u64 = 0,
    /// Hash of the session cookie that opened the stream; null for proxy-header users.
    session: ?[64]u8 = null,
};

const max_probes = 2;

pub const App = struct {
    gpa: A,
    loop: lp.Loop,
    store: store_mod.Store,
    server: http.Server = undefined,
    runner: jobs.Runner = undefined,
    worker_port: u16,
    /// Base URL the *arrs use for webhooks (e.g. in-cluster service); empty = derive from the Host header.
    webhook_base: []const u8 = "",
    /// host:port remote workers dial; empty = derive from the Host header and worker port.
    worker_addr: []const u8 = "",
    dirty: std.EnumSet(Topic) = .empty,
    probing: u32 = 0,
    /// Last test/backfill message per instance (in memory only).
    inst_status: std.AutoHashMapUnmanaged(i64, []u8) = .empty,
    /// For password hashing.
    io: std.Io,
    /// Proxies whose X-Forwarded-* and user headers are believed (MIXARR_TRUSTED_PROXIES).
    trusted: []const auth.Cidr = &.{},
    /// OpenID Connect discovery document, fetched on first use.
    provider: ?auth.Provider = null,
    provider_arena: std.heap.ArenaAllocator,
    logins: std.ArrayList(login.Pending) = .empty,
    fails: std.AutoHashMapUnmanaged(u32, login.Fail) = .empty,

    pub fn init(self: *App, gpa: A, io: std.Io, db_path: [:0]const u8, http_port: u16, worker_port: u16) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .loop = try lp.Loop.init(gpa),
            .store = try store_mod.Store.open(db_path),
            .worker_port = worker_port,
            .provider_arena = std.heap.ArenaAllocator.init(gpa),
        };
        try self.server.init(&self.loop, gpa, http_port, .{ .ctx = self, .handle = handle, .on_stream_close = onStreamClose });
        try self.runner.init(self, worker_port);
        try self.loop.onAfterBatch(self, pushUpdates);
        self.kickProbes();
        self.runner.kick();
    }

    pub fn notify(self: *App, t: Topic) void {
        self.dirty.insert(t);
    }

    pub fn instStatus(self: *App, id: i64) ?[]const u8 {
        return self.inst_status.get(id);
    }

    /// Media server statuses share the map with negative keys.
    pub fn serverStatus(self: *App, id: i64) ?[]const u8 {
        return self.inst_status.get(-id);
    }

    fn setInstStatus(self: *App, id: i64, comptime f: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.gpa, f, args) catch return;
        if (self.inst_status.fetchPut(self.gpa, id, msg) catch null) |old| self.gpa.free(old.value);
        self.notify(.settings);
    }

    // ------------------------------------------------------------ live updates

    fn topicsOf(p: ui.Page) []const Topic {
        return switch (p) {
            .movies, .series, .item => &.{ .library, .queue },
            .queue, .history => &.{ .queue, .library },
            .workers => &.{ .workers, .queue },
            .connections, .profiles, .general => &.{.settings},
            // No live updates: they would reset half-typed passwords.
            .security => &.{},
        };
    }

    /// After each event batch: re-render pages whose data changed, push only if the HTML differs.
    fn pushUpdates(ctx: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (self.dirty.count() == 0) return;
        const dirty = self.dirty;
        self.dirty = .empty;
        // Iterate over a copy: a failed send can remove a stream from the list.
        const streams = self.gpa.dupe(*http.Conn, self.server.streams.items) catch return;
        defer self.gpa.free(streams);
        for (streams) |c| {
            if (c.closed) continue;
            const st: *StreamState = @ptrCast(@alignCast(c.user orelse continue));
            var hit = false;
            for (topicsOf(st.page)) |t| hit = hit or dirty.contains(t);
            if (hit) self.pushPage(c, st);
        }
    }

    fn pushPage(self: *App, c: *http.Conn, st: *StreamState) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const html = ui.render(a, self, st.page, parseParams(a, st.query), st.host) catch return;
        const hsh = std.hash.Wyhash.hash(0, html);
        if (hsh == st.last_hash) return;
        st.last_hash = hsh;
        var out: std.ArrayList(u8) = .empty;
        ds.patchElements(a, &out, html, .{}) catch return;
        c.streamSend(out.items);
    }

    /// Close the live streams whose session has ended (logout, password change, expiry); the page
    /// is sent to the login form instead of silently going stale.
    pub fn endStaleStreams(self: *App) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var i: usize = self.server.streams.items.len;
        while (i > 0) {
            i -= 1;
            const c = self.server.streams.items[i];
            const st: *StreamState = @ptrCast(@alignCast(c.user orelse continue));
            const h = st.session orelse continue;
            if ((self.store.sessionUser(a, &h, auth.session_ttl) catch continue) != null) continue;
            c.streamSend(login.toLoginEvent(a) catch continue);
            c.close();
        }
    }

    fn onStreamClose(ctx: *anyopaque, c: *http.Conn) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const st: *StreamState = @ptrCast(@alignCast(c.user orelse return));
        self.gpa.free(st.query);
        self.gpa.free(st.host);
        self.gpa.destroy(st);
        c.user = null;
    }

    // ------------------------------------------------------------ routing

    fn parseParams(a: A, query: []const u8) ui.Params {
        var p = ui.Params{};
        if (http.findParam(a, query, "i")) |v| p.inst = std.fmt.parseInt(i64, v, 10) catch 0;
        if (http.findParam(a, query, "server")) |v| p.server = std.fmt.parseInt(i64, v, 10) catch -1;
        if (http.findParam(a, query, "item")) |v| p.item = std.fmt.parseInt(i64, v, 10) catch 0;
        if (http.findParam(a, query, "f")) |f| p.filter = std.meta.stringToEnum(store_mod.Store.MediaFilter, f) orelse .all;
        if (http.findParam(a, query, "q")) |q| p.search = q;
        if (http.findParam(a, query, "p")) |v| p.page = std.fmt.parseInt(i64, v, 10) catch 0;
        if (http.findParam(a, query, "edit")) |v| p.edit = std.fmt.parseInt(i64, v, 10) catch -1;
        if (http.findParam(a, query, "msg")) |v| p.msg = v;
        return p;
    }

    fn pageFor(path: []const u8) ?ui.Page {
        for (std.enums.values(ui.Page)) |p| {
            if (std.mem.eql(u8, path, ui.pagePath(p))) return p;
        }
        return null;
    }

    /// Our own query string, without Datastar's signal payload.
    fn ownQuery(a: A, q: []const u8) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, q, '&');
        while (it.next()) |kv| {
            if (kv.len == 0 or std.mem.startsWith(u8, kv, "datastar=")) continue;
            if (out.items.len > 0) out.append(a, '&') catch {};
            out.appendSlice(a, kv) catch {};
        }
        return out.items;
    }

    fn handle(ctx: *anyopaque, c: *http.Conn, r: *http.Request) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.route(c, r) catch |e| {
            log.err("{s} {s}: {s}", .{ r.method, r.path, @errorName(e) });
            c.respond(500, "text/plain", "internal error");
        };
    }

    fn route(self: *App, c: *http.Conn, r: *http.Request) !void {
        const a = r.arena;
        const get = std.mem.eql(u8, r.method, "GET");
        const host = try std.fmt.allocPrint(a, "{s}://{s}", .{ if (login.isHttps(self, r)) "https" else "http", r.header("host") orelse "localhost" });
        if (get) {
            if (std.mem.eql(u8, r.path, "/ping")) return c.respond(200, "text/plain", "ok");
            if (std.mem.eql(u8, r.path, "/static/datastar.js")) return c.respondHeaders(200, "text/javascript", ui.datastar_js, "Cache-Control: public, max-age=31536000, immutable\r\n");
            if (std.mem.eql(u8, r.path, "/static/app.css")) return c.respondHeaders(200, "text/css", ui.css, "Cache-Control: public, max-age=31536000, immutable\r\n");
        } else if (std.mem.eql(u8, r.method, "POST") and std.mem.startsWith(u8, r.path, "/hook/")) {
            // Webhooks carry their own token.
            return self.webhook(c, r);
        }
        if (try login.route(self, c, r)) return;
        const user = (try login.user(self, r)) orelse return login.deny(c, r);

        if (get) {
            if (std.mem.eql(u8, r.path, "/") or std.mem.eql(u8, r.path, "/library")) return c.redirect("/movies");
            if (pageFor(r.path)) |p| {
                const main = try ui.render(a, self, p, parseParams(a, r.query), host);
                return c.respondHeaders(200, "text/html; charset=utf-8", try ui.document(a, self, p, r.query, main, user), "Cache-Control: no-store\r\n");
            }
            if (std.mem.startsWith(u8, r.path, "/stream/")) {
                const p = pageFor(r.path["/stream".len..]) orelse return c.respond(404, "text/plain", "no such page");
                const st = try self.gpa.create(StreamState);
                st.* = .{ .page = p, .query = try self.gpa.dupe(u8, ownQuery(a, r.query)), .host = try self.gpa.dupe(u8, host) };
                if (r.cookie(auth.session_cookie)) |tok| st.session = auth.tokenHash(tok);
                c.user = st;
                c.startStream();
                // Send the current state right away: the page may be stale (back/forward cache, reconnect).
                self.pushPage(c, st);
                return;
            }
            return c.respond(404, "text/plain", "not found");
        }
        if (!std.mem.eql(u8, r.method, "POST")) return c.respond(405, "text/plain", "method not allowed");
        if (!login.sameOrigin(r)) return c.respond(403, "text/plain", "cross-site request refused");

        if (std.mem.eql(u8, r.path, "/logout")) return login.logout(self, c, r);
        if (std.mem.eql(u8, r.path, "/settings/security/save")) return login.saveSettings(self, c, r);
        if (std.mem.startsWith(u8, r.path, "/act/")) {
            try self.action(r.path["/act/".len..]);
            return c.respond(204, "text/plain", "");
        }
        if (std.mem.eql(u8, r.path, "/settings/connections/save")) {
            const kind = r.formOr("kind", "radarr");
            _ = try self.store.saveInstance(.{
                .id = r.formInt("id", 0),
                .kind = if (std.mem.eql(u8, kind, "sonarr")) "sonarr" else "radarr",
                .name = std.mem.trim(u8, r.formOr("name", kind), " "),
                .url = std.mem.trimEnd(u8, std.mem.trim(u8, r.formOr("url", ""), " "), "/"),
                .api_key = std.mem.trim(u8, r.formOr("api_key", ""), " "),
                .remote_prefix = std.mem.trimEnd(u8, std.mem.trim(u8, r.formOr("remote_prefix", ""), " "), "/"),
                .local_prefix = std.mem.trimEnd(u8, std.mem.trim(u8, r.formOr("local_prefix", ""), " "), "/"),
                .profile_id = r.formInt("profile_id", 0),
                .auto = r.formBool("auto"),
            });
            self.notify(.settings);
            return c.redirect("/settings/connections");
        }
        if (std.mem.eql(u8, r.path, "/settings/servers/save")) {
            const kind = r.formOr("kind", "emby");
            var k: []const u8 = "emby";
            for (mserver.kinds) |x| if (std.mem.eql(u8, x, kind)) {
                k = x;
            };
            _ = try self.store.saveServer(.{
                .id = r.formInt("id", 0),
                .kind = k,
                .name = std.mem.trim(u8, r.formOr("name", k), " "),
                .url = std.mem.trimEnd(u8, std.mem.trim(u8, r.formOr("url", ""), " "), "/"),
                .token = std.mem.trim(u8, r.formOr("token", ""), " \r\n\t"),
                .path_map = std.mem.trim(u8, r.formOr("path_map", ""), " \r\n"),
            });
            self.notify(.settings);
            return c.redirect("/settings/connections");
        }
        if (std.mem.eql(u8, r.path, "/settings/profiles/preset")) {
            const pre = media.findPreset(r.formOr("preset", "")) orelse return c.redirect("/settings/profiles");
            const id = try self.store.saveProfile(pre.profile);
            self.notify(.settings);
            return c.redirect(try std.fmt.allocPrint(a, "/settings/profiles?edit={d}", .{id}));
        }
        if (std.mem.eql(u8, r.path, "/settings/profiles/save")) {
            const codec = r.formOr("target_codec", "ac3");
            _ = try self.store.saveProfile(.{
                .id = r.formInt("id", 0),
                .name = r.formOr("name", "Profile"),
                .playable = std.mem.trim(u8, r.formOr("playable", "aac,ac3,eac3"), " "),
                .max_channels = @intCast(std.math.clamp(r.formInt("max_channels", 6), 1, 8)),
                .target_codec = if (media.isAllowedEncoder(codec)) codec else "ac3",
                .target_bitrate = @intCast(std.math.clamp(r.formInt("target_bitrate", 640), 64, 1536)),
                .ensure_stereo = r.formBool("ensure_stereo"),
                .stereo_bitrate = @intCast(std.math.clamp(r.formInt("stereo_bitrate", 192), 64, 512)),
                .make_default = r.formBool("make_default"),
                .place_first = r.formBool("place_first"),
            });
            self.notify(.settings);
            return c.redirect("/settings/profiles");
        }
        if (std.mem.eql(u8, r.path, "/settings/general/save")) {
            const n = std.math.clamp(r.formInt("local_slots", 1), 0, 16);
            try self.store.setSetting("local_slots", try std.fmt.allocPrint(a, "{d}", .{n}));
            self.notify(.settings);
            self.notify(.workers);
            self.runner.kick();
            return c.redirect("/settings/general");
        }
        return c.respond(404, "text/plain", "not found");
    }

    /// Datastar button actions: `<object>/<id>/<verb>`. Results show up through the page stream.
    fn action(self: *App, path: []const u8) !void {
        var it = std.mem.splitScalar(u8, path, '/');
        const obj = it.next() orelse return;
        const second = it.next() orelse return;
        if (std.mem.eql(u8, obj, "library") and std.mem.eql(u8, second, "process-all")) {
            try self.store.enqueueNeeds(null, null, null);
            self.notify(.library);
            self.notify(.queue);
            return self.runner.kick();
        }
        // group/<instance>/<item>/process  or  group/<instance>/<item>/season/<n>/process
        if (std.mem.eql(u8, obj, "group")) {
            const iid = std.fmt.parseInt(i64, second, 10) catch return;
            const item = std.fmt.parseInt(i64, it.next() orelse return, 10) catch return;
            var season: ?i64 = null;
            if (it.next()) |w| if (std.mem.eql(u8, w, "season")) {
                season = std.fmt.parseInt(i64, it.next() orelse return, 10) catch return;
            };
            try self.store.enqueueNeeds(iid, item, season);
            self.notify(.library);
            self.notify(.queue);
            return self.runner.kick();
        }
        const id = std.fmt.parseInt(i64, second, 10) catch return;
        const verb = it.next() orelse return;
        const is = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (is(obj, "media") and is(verb, "process")) {
            try self.store.enqueueJob(id);
            self.runner.kick();
        } else if (is(obj, "media") and is(verb, "rescan")) {
            try self.store.setMediaStatus(id, "probe", "");
            self.kickProbes();
        } else if (is(obj, "job") and is(verb, "cancel")) {
            self.runner.cancel(id);
            try self.store.cancelQueued(id);
        } else if (is(obj, "job") and is(verb, "retry")) {
            try self.store.retryJob(id);
            self.runner.kick();
        } else if (is(obj, "instance") and is(verb, "test")) {
            self.testInstance(id);
        } else if (is(obj, "instance") and is(verb, "backfill")) {
            self.backfill(id);
        } else if (is(obj, "instance") and is(verb, "delete")) {
            try self.store.deleteInstance(id);
            self.notify(.settings);
        } else if (is(obj, "media") and is(verb, "notify")) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const m = (try self.store.mediaById(arena.allocator(), id)) orelse return;
            self.notifyServers(m.path);
        } else if (is(obj, "server") and is(verb, "test")) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const srv = (try self.store.server(arena.allocator(), id)) orelse return;
            self.setInstStatus(-id, "Testing...", .{});
            mserver.testServer(&self.loop, self.gpa, srv, self, onServerDone);
        } else if (is(obj, "server") and is(verb, "delete")) {
            try self.store.deleteServer(id);
            self.notify(.settings);
        } else if (is(obj, "profile") and is(verb, "delete")) {
            if (!try self.store.deleteProfile(id)) log.warn("profile {d} is in use", .{id});
            self.notify(.settings);
        }
        self.notify(.library);
        self.notify(.queue);
    }

    // ------------------------------------------------------------ webhooks & ingest

    fn webhook(self: *App, c: *http.Conn, r: *http.Request) !void {
        const a = r.arena;
        const id = std.fmt.parseInt(i64, r.path["/hook/".len..], 10) catch return c.respond(404, "text/plain", "unknown instance");
        const key = try self.store.secret(a, "api_key");
        const token = r.queryParam("token") orelse "";
        if (!@import("proto.zig").constantTimeEql(token, key)) return c.respond(401, "text/plain", "bad token");
        const inst = (try self.store.instance(a, id)) orelse return c.respond(404, "text/plain", "unknown instance");
        const ev = arr.parseWebhook(a, r.body) catch return c.respond(400, "text/plain", "cannot parse payload");
        switch (ev.kind) {
            .@"test" => {
                log.info("webhook test from {s}", .{inst.name});
                self.setInstStatus(id, "Webhook test received {s}", .{"just now"});
            },
            .import => for (ev.files) |f| try self.ingest(a, inst, f, true),
            .rename => for (ev.files) |f| {
                const new = try inst.localPath(a, f.path);
                if (f.prev_path.len > 0) try self.store.renameMedia(try inst.localPath(a, f.prev_path), new);
                if (try self.store.mediaByPath(a, new) == null) try self.ingest(a, inst, f, true);
            },
            .delete => for (ev.files) |f| try self.store.deleteMediaByPath(try inst.localPath(a, f.path)),
            .ignore => {},
        }
        if (ev.kind != .ignore and ev.kind != .@"test") log.info("webhook {s} from {s}: {d} file(s)", .{ @tagName(ev.kind), inst.name, ev.files.len });
        self.notify(.library);
        self.kickProbes();
        c.respond(200, "text/plain", "ok");
    }

    /// Record a file reported by an *arr. `force` re-evaluates files we already know.
    fn ingest(self: *App, a: A, inst: store_mod.Instance, f: arr.File, force: bool) !void {
        const path = try inst.localPath(a, f.path);
        const item_title = if (f.item_title.len > 0) f.item_title else f.title;
        if (!force) {
            if (try self.store.mediaByPath(a, path)) |m| {
                if (!std.mem.eql(u8, m.status, "error") and !std.mem.eql(u8, m.status, "skipped")) {
                    try self.store.setMediaItem(path, f.item_id, item_title);
                    return self.store.setMediaEpisode(path, f.season, f.episode, f.ep_label, f.ep_title);
                }
            }
        }
        defer self.store.setMediaEpisode(path, f.season, f.episode, f.ep_label, f.ep_title) catch {};
        const prof = (try self.store.profile(a, inst.profile_id)) orelse return error.NoProfile;
        // Compatible files are fine in any container; only files needing work must be in one we can remux.
        if (media.hintPlayable(prof, f.codec_hint, f.channels_hint) orelse false) {
            const id = try self.store.upsertMedia(inst.id, f.item_id, item_title, f.title, path, "ok", "compatible according to the *arr");
            try self.store.db.run("UPDATE media SET audio=?, plan='' WHERE id=?", .{ try std.fmt.allocPrint(a, "{s} {d:.1}", .{ f.codec_hint, f.channels_hint }), id });
            return;
        }
        if (media.Container.fromPath(path) == null) {
            _ = try self.store.upsertMedia(inst.id, f.item_id, item_title, f.title, path, "skipped", "unsupported container (supported: mkv, mp4, m4v, mov, ts, m2ts, mpg, wmv)");
            return;
        }
        _ = try self.store.upsertMedia(inst.id, f.item_id, item_title, f.title, path, "probe", "");
    }

    // ------------------------------------------------------------ probing

    const ProbeTask = struct {
        app: *App,
        media_id: i64,
        out: std.ArrayList(u8) = .empty,

        fn onOut(ctx: *anyopaque, d: []const u8) void {
            const t: *ProbeTask = @ptrCast(@alignCast(ctx));
            t.out.appendSlice(t.app.gpa, d) catch {};
        }

        fn onExit(ctx: *anyopaque, ok: bool, err: []const u8) void {
            const t: *ProbeTask = @ptrCast(@alignCast(ctx));
            const self = t.app;
            self.probing -= 1;
            self.probeDone(t.media_id, ok, t.out.items, err) catch |e| log.err("probe {d}: {s}", .{ t.media_id, @errorName(e) });
            t.out.deinit(self.gpa);
            self.gpa.destroy(t);
            self.notify(.library);
            self.kickProbes();
        }
    };

    pub fn kickProbes(self: *App) void {
        while (self.probing < max_probes) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const m = (self.store.nextProbe(arena.allocator()) catch return) orelse return;
            self.store.setMediaStatus(m.id, "probing", "") catch return;
            const t = self.gpa.create(ProbeTask) catch return;
            t.* = .{ .app = self, .media_id = m.id };
            const argv = media.probeArgs(m.path);
            _ = proc.Proc.spawn(&self.loop, self.gpa, &argv, .{ .stdout = true }, .{ .ctx = t, .on_stdout = ProbeTask.onOut, .on_exit = ProbeTask.onExit }) catch {
                self.gpa.destroy(t);
                self.store.setMediaStatus(m.id, "error", "cannot run ffprobe") catch {};
                continue;
            };
            self.probing += 1;
        }
    }

    fn probeDone(self: *App, id: i64, ok: bool, out: []const u8, err: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const m = (try self.store.mediaById(a, id)) orelse return;
        if (!ok) return self.store.setMediaStatus(id, "error", if (err.len > 0) err else "ffprobe failed");
        const inst = (try self.store.instance(a, m.instance_id)) orelse return;
        const prof = (try self.store.profile(a, inst.profile_id)) orelse return self.store.setMediaStatus(id, "error", "instance has no profile");
        const pr = try media.parseProbe(a, out);
        const adds = try media.plan(a, pr.tracks, prof);
        const audio = try media.describeTracks(a, pr.tracks);
        if (adds.len == 0) return self.store.setMediaProbe(id, "ok", audio, "", "");
        const cont = media.Container.fromPath(m.path) orelse return self.store.setMediaProbe(id, "skipped", audio, try media.describePlan(a, adds), "unsupported container (supported: mkv, mp4, m4v, mov, ts, m2ts, mpg, wmv)");
        if (!cont.matches(pr.format)) return self.store.setMediaProbe(id, "skipped", audio, try media.describePlan(a, adds), "file content does not match its extension");
        try self.store.setMediaProbe(id, "needs", audio, try media.describePlan(a, adds), "");
        if (inst.auto) {
            try self.store.enqueueJob(id);
            self.notify(.queue);
            self.runner.kick();
        }
    }

    // ------------------------------------------------------------ *arr API

    /// Ask the *arr to re-read the file we just replaced (fire and forget).
    /// Tell every media server that `path` changed, so it picks up the added track.
    pub fn notifyServers(self: *App, path: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const list = self.store.servers(arena.allocator()) catch return;
        for (list) |srv| mserver.rescanFile(&self.loop, self.gpa, srv, path, self, onServerDone);
    }

    fn onServerDone(ctx: *anyopaque, id: i64, ok: bool, msg: []const u8) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (ok) {
            if (std.mem.startsWith(u8, msg, "Connected")) return self.setInstStatus(-id, "{s}", .{msg});
            log.info("media server {d}: rescan requested for {s}", .{ id, msg });
            self.setInstStatus(-id, "Last rescan request OK: {s}", .{std.fs.path.basename(msg)});
        } else {
            log.warn("media server {d}: {s}", .{ id, msg });
            self.setInstStatus(-id, "Error: {s}", .{msg});
        }
    }

    pub fn rescan(self: *App, inst: store_mod.Instance, item_id: i64) void {
        if (item_id == 0) return;
        var buf: [128]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const body = arr.rescanCommand(fba.allocator(), inst.isSonarr(), item_id) catch return;
        hclient.request(&self.loop, self.gpa, "POST", inst.url, "/api/v3/command", inst.api_key, body, 30, self, onRescanned);
    }

    fn onRescanned(_: *anyopaque, status: u16, body: []const u8) void {
        if (status < 200 or status >= 300) log.warn("rescan request failed: {d} {s}", .{ status, body[0..@min(body.len, 200)] });
    }

    const InstCtx = struct {
        app: *App,
        id: i64,
        arena: std.heap.ArenaAllocator,
        inst: store_mod.Instance = undefined,
        series: []arr.Series = &.{},
        next: usize = 0,
        files: usize = 0,
        pending_files: []u8 = "",

        fn create(app: *App, id: i64) ?*InstCtx {
            const c = app.gpa.create(InstCtx) catch return null;
            c.* = .{ .app = app, .id = id, .arena = std.heap.ArenaAllocator.init(app.gpa) };
            c.inst = (app.store.instance(c.arena.allocator(), id) catch null) orelse {
                c.destroy();
                return null;
            };
            return c;
        }

        fn destroy(c: *InstCtx) void {
            c.arena.deinit();
            c.app.gpa.destroy(c);
        }
    };

    fn testInstance(self: *App, id: i64) void {
        const c = InstCtx.create(self, id) orelse return;
        self.setInstStatus(id, "Testing...", .{});
        hclient.request(&self.loop, self.gpa, "GET", c.inst.url, "/api/v3/system/status", c.inst.api_key, null, 15, c, onTested);
    }

    fn onTested(ctx: *anyopaque, status: u16, body: []const u8) void {
        const c: *InstCtx = @ptrCast(@alignCast(ctx));
        defer c.destroy();
        const Status = struct { appName: []const u8 = "", version: []const u8 = "" };
        if (status == 200) {
            const s = std.json.parseFromSliceLeaky(Status, c.arena.allocator(), body, .{ .ignore_unknown_fields = true }) catch Status{};
            c.app.setInstStatus(c.id, "Connected: {s} {s}", .{ s.appName, s.version });
        } else if (status == 401) {
            c.app.setInstStatus(c.id, "API key rejected (401)", .{});
        } else {
            c.app.setInstStatus(c.id, "Failed: {d} {s}", .{ status, body[0..@min(body.len, 120)] });
        }
    }

    fn backfill(self: *App, id: i64) void {
        const c = InstCtx.create(self, id) orelse return;
        self.setInstStatus(id, "Backfill: fetching library...", .{});
        const path = if (c.inst.isSonarr()) "/api/v3/series" else "/api/v3/movie";
        hclient.request(&self.loop, self.gpa, "GET", c.inst.url, path, c.inst.api_key, null, 120, c, onBackfillList);
    }

    fn onBackfillList(ctx: *anyopaque, status: u16, body: []const u8) void {
        const c: *InstCtx = @ptrCast(@alignCast(ctx));
        const self = c.app;
        if (status != 200) {
            self.setInstStatus(c.id, "Backfill failed: {d} {s}", .{ status, body[0..@min(body.len, 120)] });
            return c.destroy();
        }
        const a = c.arena.allocator();
        if (!c.inst.isSonarr()) {
            const files = arr.parseMovies(a, body) catch {
                self.setInstStatus(c.id, "Backfill failed: unexpected response", .{});
                return c.destroy();
            };
            self.ingestAll(c, files);
            self.finishBackfill(c);
            return;
        }
        c.series = arr.parseSeries(a, body) catch {
            self.setInstStatus(c.id, "Backfill failed: unexpected response", .{});
            return c.destroy();
        };
        self.nextSeries(c);
    }

    fn nextSeries(self: *App, c: *InstCtx) void {
        if (c.next >= c.series.len) return self.finishBackfill(c);
        var buf: [96]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/api/v3/episodefile?seriesId={d}", .{c.series[c.next].id}) catch return;
        self.setInstStatus(c.id, "Backfill: series {d} of {d}", .{ c.next + 1, c.series.len });
        hclient.request(&self.loop, self.gpa, "GET", c.inst.url, path, c.inst.api_key, null, 60, c, onEpisodeFiles);
    }

    fn onEpisodeFiles(ctx: *anyopaque, status: u16, body: []const u8) void {
        const c: *InstCtx = @ptrCast(@alignCast(ctx));
        const self = c.app;
        if (status != 200 or body.len < 3) {
            c.next += 1;
            return self.nextSeries(c);
        }
        // Keep the file list until the episode list (numbers and titles) arrives.
        c.pending_files = self.gpa.dupe(u8, body) catch {
            c.next += 1;
            return self.nextSeries(c);
        };
        var buf: [96]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/api/v3/episode?seriesId={d}", .{c.series[c.next].id}) catch return;
        hclient.request(&self.loop, self.gpa, "GET", c.inst.url, path, c.inst.api_key, null, 60, c, onEpisodes);
    }

    fn onEpisodes(ctx: *anyopaque, status: u16, body: []const u8) void {
        const c: *InstCtx = @ptrCast(@alignCast(ctx));
        const self = c.app;
        const files_body = c.pending_files;
        c.pending_files = "";
        defer self.gpa.free(files_body);
        var tmp = std.heap.ArenaAllocator.init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        if (arr.parseEpisodeFiles(a, files_body, c.series[c.next])) |files| {
            if (status == 200) {
                if (arr.parseEpisodes(a, body)) |eps| arr.attachEpisodes(a, files, eps) catch {} else |_| {}
            }
            self.ingestAll(c, files);
        } else |_| {}
        c.next += 1;
        self.nextSeries(c);
    }

    fn ingestAll(self: *App, c: *InstCtx, files: []const arr.File) void {
        var tmp = std.heap.ArenaAllocator.init(self.gpa);
        defer tmp.deinit();
        self.store.db.exec("BEGIN") catch {};
        for (files) |f| {
            self.ingest(tmp.allocator(), c.inst, f, false) catch |e| log.warn("ingest {s}: {s}", .{ f.path, @errorName(e) });
            c.files += 1;
        }
        self.store.db.exec("COMMIT") catch {};
        self.notify(.library);
        self.kickProbes();
    }

    fn finishBackfill(self: *App, c: *InstCtx) void {
        self.setInstStatus(c.id, "Backfill done: {d} files", .{c.files});
        log.info("backfill {s}: {d} files", .{ c.inst.name, c.files });
        c.destroy();
    }
};
