// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Persistent state: schema and typed queries.
const std = @import("std");
const Db = @import("db.zig").Db;
const media = @import("media.zig");
const sys = @import("sys.zig");
const A = std.mem.Allocator;

const schema =
    \\CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS profiles(
    \\  id INTEGER PRIMARY KEY, name TEXT NOT NULL, playable TEXT NOT NULL, max_channels INTEGER NOT NULL,
    \\  target_codec TEXT NOT NULL, target_bitrate INTEGER NOT NULL, ensure_stereo INTEGER NOT NULL,
    \\  stereo_bitrate INTEGER NOT NULL, make_default INTEGER NOT NULL, place_first INTEGER NOT NULL);
    \\CREATE TABLE IF NOT EXISTS instances(
    \\  id INTEGER PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, url TEXT NOT NULL, api_key TEXT NOT NULL,
    \\  remote_prefix TEXT NOT NULL DEFAULT '', local_prefix TEXT NOT NULL DEFAULT '',
    \\  profile_id INTEGER NOT NULL, auto INTEGER NOT NULL DEFAULT 1);
    \\CREATE TABLE IF NOT EXISTS media(
    \\  id INTEGER PRIMARY KEY, instance_id INTEGER NOT NULL, arr_item_id INTEGER NOT NULL DEFAULT 0,
    \\  title TEXT NOT NULL, path TEXT NOT NULL UNIQUE, status TEXT NOT NULL,
    \\  audio TEXT NOT NULL DEFAULT '', plan TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT '',
    \\  updated INTEGER NOT NULL);
    \\CREATE INDEX IF NOT EXISTS media_status ON media(status);
    \\CREATE TABLE IF NOT EXISTS jobs(
    \\  id INTEGER PRIMARY KEY, media_id INTEGER NOT NULL, state TEXT NOT NULL, worker TEXT NOT NULL DEFAULT '',
    \\  progress INTEGER NOT NULL DEFAULT 0, error TEXT NOT NULL DEFAULT '', created INTEGER NOT NULL,
    \\  started INTEGER NOT NULL DEFAULT 0, finished INTEGER NOT NULL DEFAULT 0);
    \\CREATE INDEX IF NOT EXISTS jobs_state ON jobs(state);
;

pub const Instance = struct {
    id: i64,
    kind: []const u8,
    name: []const u8,
    url: []const u8,
    api_key: []const u8,
    remote_prefix: []const u8,
    local_prefix: []const u8,
    profile_id: i64,
    auto: bool,

    pub fn isSonarr(self: Instance) bool {
        return std.mem.eql(u8, self.kind, "sonarr");
    }

    /// Map a path as the *arr sees it to the path inside this container.
    pub fn localPath(self: Instance, a: A, remote: []const u8) ![]const u8 {
        if (self.remote_prefix.len == 0 or !std.mem.startsWith(u8, remote, self.remote_prefix)) return remote;
        return std.fmt.allocPrint(a, "{s}{s}", .{ self.local_prefix, remote[self.remote_prefix.len..] });
    }
};

pub const Media = struct {
    id: i64,
    instance_id: i64,
    arr_item_id: i64,
    title: []const u8,
    path: []const u8,
    status: []const u8,
    audio: []const u8,
    plan: []const u8,
    note: []const u8,
    updated: i64,
    season: i64 = -1,
    episode: i64 = 0,
    ep_label: []const u8 = "",
    ep_title: []const u8 = "",
};

pub const Job = struct {
    id: i64,
    media_id: i64,
    state: []const u8,
    worker: []const u8,
    progress: i64,
    err: []const u8,
    created: i64,
    started: i64,
    finished: i64,
    title: []const u8,
};

pub const Store = struct {
    db: Db,

    pub fn open(path: [:0]const u8) !Store {
        var s = Store{ .db = try Db.open(path) };
        try s.db.exec(schema);
        // Migrations for columns added after the first release.
        try s.addColumn("item_title", "ALTER TABLE media ADD COLUMN item_title TEXT NOT NULL DEFAULT ''");
        try s.addColumn("season", "ALTER TABLE media ADD COLUMN season INTEGER NOT NULL DEFAULT -1");
        try s.addColumn("episode", "ALTER TABLE media ADD COLUMN episode INTEGER NOT NULL DEFAULT 0");
        try s.addColumn("ep_label", "ALTER TABLE media ADD COLUMN ep_label TEXT NOT NULL DEFAULT ''");
        try s.addColumn("ep_title", "ALTER TABLE media ADD COLUMN ep_title TEXT NOT NULL DEFAULT ''");
        try s.db.exec("CREATE INDEX IF NOT EXISTS media_item ON media(instance_id, arr_item_id)");
        try s.db.exec(
            \\CREATE TABLE IF NOT EXISTS servers(
            \\  id INTEGER PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, url TEXT NOT NULL,
            \\  token TEXT NOT NULL, path_map TEXT NOT NULL DEFAULT '')
        );
        try s.db.exec(
            \\CREATE TABLE IF NOT EXISTS sessions(
            \\  token_hash TEXT PRIMARY KEY, user TEXT NOT NULL, method TEXT NOT NULL,
            \\  created INTEGER NOT NULL, expires INTEGER NOT NULL)
        );
        try s.db.run("DELETE FROM sessions WHERE expires < ?", .{sys.nowSec()});
        // Work interrupted by a restart is picked up again.
        try s.db.run("UPDATE jobs SET state='queued', worker='', progress=0 WHERE state='running'", .{});
        try s.db.run("UPDATE media SET status='probe' WHERE status='probing'", .{});
        return s;
    }

    fn addColumn(self: *Store, name: []const u8, ddl: [:0]const u8) !void {
        if ((try self.db.int("SELECT count(*) FROM pragma_table_info('media') WHERE name=?", .{name})).? == 0) try self.db.exec(ddl);
    }

    // ------------------------------------------------------------ settings

    pub fn setting(self: *Store, a: A, key: []const u8) !?[]const u8 {
        return self.db.text(a, "SELECT value FROM settings WHERE key=?", .{key});
    }

    pub fn setSetting(self: *Store, key: []const u8, value: []const u8) !void {
        try self.db.run("INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", .{ key, value });
    }

    /// Setting with a generated random hex default on first use.
    pub fn secret(self: *Store, a: A, key: []const u8) ![]const u8 {
        if (try self.setting(a, key)) |v| return v;
        var raw: [16]u8 = undefined;
        sys.randomBytes(&raw);
        const hex = try std.fmt.allocPrint(a, "{x}", .{&raw});
        try self.setSetting(key, hex);
        return hex;
    }

    pub fn settingInt(self: *Store, a: A, key: []const u8, default: i64) !i64 {
        const v = (try self.setting(a, key)) orelse return default;
        return std.fmt.parseInt(i64, v, 10) catch default;
    }

    // ------------------------------------------------------------ sessions

    pub fn createSession(self: *Store, token_hash: []const u8, user: []const u8, method: []const u8, ttl: i64) !void {
        const now = sys.nowSec();
        try self.db.run("INSERT INTO sessions(token_hash,user,method,created,expires) VALUES(?,?,?,?,?)", .{ token_hash, user, method, now, now + ttl });
    }

    /// The session's user, extending the session when less than half its lifetime is left.
    pub fn sessionUser(self: *Store, a: A, token_hash: []const u8, ttl: i64) !?[]const u8 {
        const now = sys.nowSec();
        var st = try self.db.prepare("SELECT user, expires FROM sessions WHERE token_hash=?", .{token_hash});
        defer st.deinit();
        if (!try st.step()) return null;
        const exp = st.int(1);
        if (exp < now) return null;
        const user = try a.dupe(u8, st.text(0));
        if (exp - now < @divTrunc(ttl, 2)) try self.db.run("UPDATE sessions SET expires=? WHERE token_hash=?", .{ now + ttl, token_hash });
        return user;
    }

    pub fn deleteSession(self: *Store, token_hash: []const u8) !void {
        try self.db.run("DELETE FROM sessions WHERE token_hash=?", .{token_hash});
    }

    pub fn deleteSessions(self: *Store, method: []const u8) !void {
        try self.db.run("DELETE FROM sessions WHERE method=?", .{method});
    }

    // ------------------------------------------------------------ profiles

    const profile_cols = "id,name,playable,max_channels,target_codec,target_bitrate,ensure_stereo,stereo_bitrate,make_default,place_first";

    fn rowProfile(a: A, st: anytype) !media.Profile {
        return .{
            .id = st.int(0),
            .name = try a.dupe(u8, st.text(1)),
            .playable = try a.dupe(u8, st.text(2)),
            .max_channels = @intCast(st.int(3)),
            .target_codec = try a.dupe(u8, st.text(4)),
            .target_bitrate = @intCast(st.int(5)),
            .ensure_stereo = st.int(6) != 0,
            .stereo_bitrate = @intCast(st.int(7)),
            .make_default = st.int(8) != 0,
            .place_first = st.int(9) != 0,
        };
    }

    pub fn profiles(self: *Store, a: A) ![]media.Profile {
        var st = try self.db.prepare("SELECT " ++ profile_cols ++ " FROM profiles ORDER BY name", .{});
        defer st.deinit();
        var out: std.ArrayList(media.Profile) = .empty;
        while (try st.step()) try out.append(a, try rowProfile(a, &st));
        return out.items;
    }

    pub fn profile(self: *Store, a: A, id: i64) !?media.Profile {
        var st = try self.db.prepare("SELECT " ++ profile_cols ++ " FROM profiles WHERE id=?", .{id});
        defer st.deinit();
        if (try st.step()) return try rowProfile(a, &st);
        return null;
    }

    pub fn saveProfile(self: *Store, p: media.Profile) !i64 {
        if (p.id == 0) {
            try self.db.run("INSERT INTO profiles(name,playable,max_channels,target_codec,target_bitrate,ensure_stereo,stereo_bitrate,make_default,place_first) VALUES(?,?,?,?,?,?,?,?,?)", .{ p.name, p.playable, p.max_channels, p.target_codec, p.target_bitrate, p.ensure_stereo, p.stereo_bitrate, p.make_default, p.place_first });
            return self.db.lastId();
        }
        try self.db.run("UPDATE profiles SET name=?,playable=?,max_channels=?,target_codec=?,target_bitrate=?,ensure_stereo=?,stereo_bitrate=?,make_default=?,place_first=? WHERE id=?", .{ p.name, p.playable, p.max_channels, p.target_codec, p.target_bitrate, p.ensure_stereo, p.stereo_bitrate, p.make_default, p.place_first, p.id });
        return p.id;
    }

    pub fn deleteProfile(self: *Store, id: i64) !bool {
        if ((try self.db.int("SELECT count(*) FROM instances WHERE profile_id=?", .{id})).? > 0) return false;
        try self.db.run("DELETE FROM profiles WHERE id=?", .{id});
        return true;
    }

    // ------------------------------------------------------------ instances

    const inst_cols = "id,kind,name,url,api_key,remote_prefix,local_prefix,profile_id,auto";

    fn rowInstance(a: A, st: anytype) !Instance {
        return .{
            .id = st.int(0),
            .kind = try a.dupe(u8, st.text(1)),
            .name = try a.dupe(u8, st.text(2)),
            .url = try a.dupe(u8, st.text(3)),
            .api_key = try a.dupe(u8, st.text(4)),
            .remote_prefix = try a.dupe(u8, st.text(5)),
            .local_prefix = try a.dupe(u8, st.text(6)),
            .profile_id = st.int(7),
            .auto = st.int(8) != 0,
        };
    }

    pub fn instances(self: *Store, a: A) ![]Instance {
        var st = try self.db.prepare("SELECT " ++ inst_cols ++ " FROM instances ORDER BY name", .{});
        defer st.deinit();
        var out: std.ArrayList(Instance) = .empty;
        while (try st.step()) try out.append(a, try rowInstance(a, &st));
        return out.items;
    }

    pub fn instance(self: *Store, a: A, id: i64) !?Instance {
        var st = try self.db.prepare("SELECT " ++ inst_cols ++ " FROM instances WHERE id=?", .{id});
        defer st.deinit();
        if (try st.step()) return try rowInstance(a, &st);
        return null;
    }

    pub fn saveInstance(self: *Store, i: Instance) !i64 {
        if (i.id == 0) {
            try self.db.run("INSERT INTO instances(kind,name,url,api_key,remote_prefix,local_prefix,profile_id,auto) VALUES(?,?,?,?,?,?,?,?)", .{ i.kind, i.name, i.url, i.api_key, i.remote_prefix, i.local_prefix, i.profile_id, i.auto });
            return self.db.lastId();
        }
        try self.db.run("UPDATE instances SET kind=?,name=?,url=?,api_key=?,remote_prefix=?,local_prefix=?,profile_id=?,auto=? WHERE id=?", .{ i.kind, i.name, i.url, i.api_key, i.remote_prefix, i.local_prefix, i.profile_id, i.auto, i.id });
        return i.id;
    }

    pub fn deleteInstance(self: *Store, id: i64) !void {
        try self.db.run("DELETE FROM jobs WHERE media_id IN (SELECT id FROM media WHERE instance_id=?)", .{id});
        try self.db.run("DELETE FROM media WHERE instance_id=?", .{id});
        try self.db.run("DELETE FROM instances WHERE id=?", .{id});
    }

    // ------------------------------------------------------------ media servers

    const srv_cols = "id,kind,name,url,token,path_map";

    fn rowServer(a: A, st: anytype) !Server {
        return .{
            .id = st.int(0),
            .kind = try a.dupe(u8, st.text(1)),
            .name = try a.dupe(u8, st.text(2)),
            .url = try a.dupe(u8, st.text(3)),
            .token = try a.dupe(u8, st.text(4)),
            .path_map = try a.dupe(u8, st.text(5)),
        };
    }

    pub fn servers(self: *Store, a: A) ![]Server {
        var st = try self.db.prepare("SELECT " ++ srv_cols ++ " FROM servers ORDER BY name", .{});
        defer st.deinit();
        var out: std.ArrayList(Server) = .empty;
        while (try st.step()) try out.append(a, try rowServer(a, &st));
        return out.items;
    }

    pub fn server(self: *Store, a: A, id: i64) !?Server {
        var st = try self.db.prepare("SELECT " ++ srv_cols ++ " FROM servers WHERE id=?", .{id});
        defer st.deinit();
        if (try st.step()) return try rowServer(a, &st);
        return null;
    }

    pub fn saveServer(self: *Store, s: Server) !i64 {
        if (s.id == 0) {
            try self.db.run("INSERT INTO servers(kind,name,url,token,path_map) VALUES(?,?,?,?,?)", .{ s.kind, s.name, s.url, s.token, s.path_map });
            return self.db.lastId();
        }
        try self.db.run("UPDATE servers SET kind=?,name=?,url=?,token=?,path_map=? WHERE id=?", .{ s.kind, s.name, s.url, s.token, s.path_map, s.id });
        return s.id;
    }

    pub fn deleteServer(self: *Store, id: i64) !void {
        try self.db.run("DELETE FROM servers WHERE id=?", .{id});
    }

    // ------------------------------------------------------------ media

    const media_cols = "id,instance_id,arr_item_id,title,path,status,audio,plan,note,updated,season,episode,ep_label,ep_title";

    fn rowMedia(a: A, st: anytype) !Media {
        return .{
            .id = st.int(0),
            .instance_id = st.int(1),
            .arr_item_id = st.int(2),
            .title = try a.dupe(u8, st.text(3)),
            .path = try a.dupe(u8, st.text(4)),
            .status = try a.dupe(u8, st.text(5)),
            .audio = try a.dupe(u8, st.text(6)),
            .plan = try a.dupe(u8, st.text(7)),
            .note = try a.dupe(u8, st.text(8)),
            .updated = st.int(9),
            .season = st.int(10),
            .episode = st.int(11),
            .ep_label = try a.dupe(u8, st.text(12)),
            .ep_title = try a.dupe(u8, st.text(13)),
        };
    }

    pub fn mediaById(self: *Store, a: A, id: i64) !?Media {
        var st = try self.db.prepare("SELECT " ++ media_cols ++ " FROM media WHERE id=?", .{id});
        defer st.deinit();
        if (try st.step()) return try rowMedia(a, &st);
        return null;
    }

    pub fn mediaByPath(self: *Store, a: A, path: []const u8) !?Media {
        var st = try self.db.prepare("SELECT " ++ media_cols ++ " FROM media WHERE path=?", .{path});
        defer st.deinit();
        if (try st.step()) return try rowMedia(a, &st);
        return null;
    }

    /// Insert or refresh a media row; returns its id. Keeps it out of the way of a running job.
    pub fn upsertMedia(self: *Store, instance_id: i64, arr_item_id: i64, item_title: []const u8, title: []const u8, path: []const u8, status: []const u8, note: []const u8) !i64 {
        try self.db.run(
            \\INSERT INTO media(instance_id,arr_item_id,item_title,title,path,status,note,updated) VALUES(?,?,?,?,?,?,?,?)
            \\ON CONFLICT(path) DO UPDATE SET instance_id=excluded.instance_id, arr_item_id=excluded.arr_item_id,
            \\  item_title=excluded.item_title, title=excluded.title, note=excluded.note, updated=excluded.updated,
            \\  status=CASE WHEN media.status IN ('queued','processing') THEN media.status ELSE excluded.status END
        , .{ instance_id, arr_item_id, item_title, title, path, status, note, sys.nowSec() });
        return (try self.db.int("SELECT id FROM media WHERE path=?", .{path})).?;
    }

    /// Refresh which movie/series a known file belongs to, without touching its status.
    pub fn setMediaItem(self: *Store, path: []const u8, arr_item_id: i64, item_title: []const u8) !void {
        try self.db.run("UPDATE media SET arr_item_id=?, item_title=? WHERE path=?", .{ arr_item_id, item_title, path });
    }

    pub fn setMediaEpisode(self: *Store, path: []const u8, season: i64, episode: i64, label: []const u8, title: []const u8) !void {
        if (season < 0 and label.len == 0) return;
        try self.db.run("UPDATE media SET season=?, episode=?, ep_label=?, ep_title=? WHERE path=?", .{ season, episode, label, title, path });
    }

    pub fn setMediaStatus(self: *Store, id: i64, status: []const u8, note: []const u8) !void {
        try self.db.run("UPDATE media SET status=?, note=?, updated=? WHERE id=?", .{ status, note, sys.nowSec(), id });
    }

    pub fn setMediaProbe(self: *Store, id: i64, status: []const u8, audio: []const u8, plan: []const u8, note: []const u8) !void {
        try self.db.run("UPDATE media SET status=?, audio=?, plan=?, note=?, updated=? WHERE id=?", .{ status, audio, plan, note, sys.nowSec(), id });
    }

    pub fn deleteMediaByPath(self: *Store, path: []const u8) !void {
        try self.db.run("DELETE FROM jobs WHERE state='queued' AND media_id IN (SELECT id FROM media WHERE path=?)", .{path});
        try self.db.run("DELETE FROM media WHERE path=? AND status NOT IN ('processing')", .{path});
    }

    pub fn renameMedia(self: *Store, old: []const u8, new: []const u8) !void {
        try self.db.run("UPDATE OR REPLACE media SET path=?, updated=? WHERE path=?", .{ new, sys.nowSec(), old });
    }

    /// Next media row waiting for a probe.
    pub fn nextProbe(self: *Store, a: A) !?Media {
        var st = try self.db.prepare("SELECT " ++ media_cols ++ " FROM media WHERE status='probe' ORDER BY updated DESC LIMIT 1", .{});
        defer st.deinit();
        if (try st.step()) return try rowMedia(a, &st);
        return null;
    }

    pub const MediaFilter = enum { all, needs, queued, ok, skipped, @"error" };

    /// A movie or series: all files of one *arr item.
    pub const Group = struct {
        instance_id: i64,
        item_id: i64,
        title: []const u8,
        files: i64,
        needs: i64,
        busy: i64,
        ok: i64,
        skipped: i64,
        errors: i64,
        /// Audio/plan of the file when the group has exactly one (typical for movies).
        audio: []const u8,
        plan: []const u8,
    };

    const group_select =
        \\SELECT m.instance_id, m.arr_item_id, max(CASE WHEN m.item_title<>'' THEN m.item_title ELSE m.title END) AS t, count(*),
        \\  sum(m.status='needs'), sum(m.status IN ('queued','processing','probe','probing')), sum(m.status IN ('ok','done')),
        \\  sum(m.status='skipped'), sum(m.status='error'),
        \\  CASE WHEN count(*)=1 THEN max(m.audio) ELSE '' END, CASE WHEN count(*)=1 THEN max(m.plan) ELSE '' END
        \\FROM media m JOIN instances i ON i.id=m.instance_id
        \\WHERE i.kind=? AND (m.item_title LIKE ? OR m.title LIKE ?)
        \\GROUP BY m.instance_id, m.arr_item_id
    ;

    fn havingSql(f: MediaFilter) []const u8 {
        return switch (f) {
            .all => "1=1",
            .needs => "sum(m.status='needs')>0",
            .queued => "sum(m.status IN ('queued','processing','probe','probing'))>0",
            .ok => "sum(m.status IN ('ok','done'))=count(*)",
            .skipped => "sum(m.status='skipped')>0",
            .@"error" => "sum(m.status='error')>0",
        };
    }

    pub fn groups(self: *Store, a: A, kind: []const u8, f: MediaFilter, search: []const u8, offset: i64, limit: i64) ![]Group {
        const like = try std.fmt.allocPrint(a, "%{s}%", .{search});
        const sql = try std.fmt.allocPrint(a, group_select ++ " HAVING {s} ORDER BY t COLLATE NOCASE LIMIT ? OFFSET ?", .{havingSql(f)});
        var st = try self.db.prepare(sql, .{ kind, like, like, limit, offset });
        defer st.deinit();
        var out: std.ArrayList(Group) = .empty;
        while (try st.step()) try out.append(a, .{
            .instance_id = st.int(0),
            .item_id = st.int(1),
            .title = try a.dupe(u8, st.text(2)),
            .files = st.int(3),
            .needs = st.int(4),
            .busy = st.int(5),
            .ok = st.int(6),
            .skipped = st.int(7),
            .errors = st.int(8),
            .audio = try a.dupe(u8, st.text(9)),
            .plan = try a.dupe(u8, st.text(10)),
        });
        return out.items;
    }

    pub fn groupCount(self: *Store, a: A, kind: []const u8, f: MediaFilter, search: []const u8) !i64 {
        const like = try std.fmt.allocPrint(a, "%{s}%", .{search});
        const sql = try std.fmt.allocPrint(a, "SELECT count(*) FROM (" ++ group_select ++ " HAVING {s})", .{havingSql(f)});
        return (try self.db.int(sql, .{ kind, like, like })).?;
    }

    /// Files of one movie/series, in path order (seasons and episodes sort naturally).
    pub fn itemFiles(self: *Store, a: A, instance_id: i64, item_id: i64) ![]Media {
        var st = try self.db.prepare("SELECT " ++ media_cols ++ " FROM media WHERE instance_id=? AND arr_item_id=? ORDER BY season<=0, season DESC, episode, path", .{ instance_id, item_id });
        defer st.deinit();
        var out: std.ArrayList(Media) = .empty;
        while (try st.step()) try out.append(a, try rowMedia(a, &st));
        return out.items;
    }

    pub fn itemTitle(self: *Store, a: A, instance_id: i64, item_id: i64) ![]const u8 {
        return (try self.db.text(a, "SELECT max(CASE WHEN item_title<>'' THEN item_title ELSE title END) FROM media WHERE instance_id=? AND arr_item_id=?", .{ instance_id, item_id })) orelse "";
    }

    /// Queue every file needing tracks; optionally limited to one movie/series, or one season of it.
    pub fn enqueueNeeds(self: *Store, instance_id: ?i64, item_id: ?i64, season: ?i64) !void {
        const now = sys.nowSec();
        if (instance_id) |iid| {
            const s: i64 = season orelse -2;
            try self.db.run("INSERT INTO jobs(media_id,state,created) SELECT id,'queued',? FROM media WHERE status='needs' AND instance_id=? AND arr_item_id=? AND (?=-2 OR season=?)", .{ now, iid, item_id.?, s, s });
            try self.db.run("UPDATE media SET status='queued' WHERE status='needs' AND instance_id=? AND arr_item_id=? AND (?=-2 OR season=?)", .{ iid, item_id.?, s, s });
        } else {
            try self.db.run("INSERT INTO jobs(media_id,state,created) SELECT id,'queued',? FROM media WHERE status='needs'", .{now});
            try self.db.run("UPDATE media SET status='queued' WHERE status='needs'", .{});
        }
    }

    // ------------------------------------------------------------ jobs

    const job_cols = "j.id,j.media_id,j.state,j.worker,j.progress,j.error,j.created,j.started,j.finished,m.title";

    fn rowJob(a: A, st: anytype) !Job {
        return .{
            .id = st.int(0),
            .media_id = st.int(1),
            .state = try a.dupe(u8, st.text(2)),
            .worker = try a.dupe(u8, st.text(3)),
            .progress = st.int(4),
            .err = try a.dupe(u8, st.text(5)),
            .created = st.int(6),
            .started = st.int(7),
            .finished = st.int(8),
            .title = try a.dupe(u8, st.text(9)),
        };
    }

    pub fn enqueueJob(self: *Store, media_id: i64) !void {
        if ((try self.db.int("SELECT count(*) FROM jobs WHERE media_id=? AND state IN ('queued','running')", .{media_id})).? > 0) return;
        try self.db.run("INSERT INTO jobs(media_id,state,created) VALUES(?, 'queued', ?)", .{ media_id, sys.nowSec() });
        try self.setMediaStatus(media_id, "queued", "");
    }

    pub fn activeJobs(self: *Store, a: A) ![]Job {
        var st = try self.db.prepare("SELECT " ++ job_cols ++ " FROM jobs j JOIN media m ON m.id=j.media_id WHERE j.state IN ('queued','running') ORDER BY j.state DESC, j.id", .{});
        defer st.deinit();
        var out: std.ArrayList(Job) = .empty;
        while (try st.step()) try out.append(a, try rowJob(a, &st));
        return out.items;
    }

    pub fn history(self: *Store, a: A, limit: i64) ![]Job {
        var st = try self.db.prepare("SELECT " ++ job_cols ++ " FROM jobs j JOIN media m ON m.id=j.media_id WHERE j.state IN ('done','failed','cancelled') ORDER BY j.finished DESC LIMIT ?", .{limit});
        defer st.deinit();
        var out: std.ArrayList(Job) = .empty;
        while (try st.step()) try out.append(a, try rowJob(a, &st));
        return out.items;
    }

    pub fn nextQueuedJob(self: *Store, a: A) !?Job {
        var st = try self.db.prepare("SELECT " ++ job_cols ++ " FROM jobs j JOIN media m ON m.id=j.media_id WHERE j.state='queued' ORDER BY j.id LIMIT 1", .{});
        defer st.deinit();
        if (try st.step()) return try rowJob(a, &st);
        return null;
    }

    pub fn jobStarted(self: *Store, id: i64, worker: []const u8) !void {
        try self.db.run("UPDATE jobs SET state='running', worker=?, started=?, progress=0, error='' WHERE id=?", .{ worker, sys.nowSec(), id });
    }

    pub fn jobProgress(self: *Store, id: i64, permille: i64) !void {
        try self.db.run("UPDATE jobs SET progress=? WHERE id=?", .{ permille, id });
    }

    pub fn jobFinished(self: *Store, id: i64, state: []const u8, err: []const u8) !void {
        try self.db.run("UPDATE jobs SET state=?, error=?, finished=?, progress=CASE WHEN ?='done' THEN 1000 ELSE progress END WHERE id=?", .{ state, err, sys.nowSec(), state, id });
    }

    pub fn retryJob(self: *Store, id: i64) !void {
        const mid = (try self.db.int("SELECT media_id FROM jobs WHERE id=?", .{id})) orelse return;
        try self.enqueueJob(mid);
    }

    pub fn cancelQueued(self: *Store, id: i64) !void {
        const mid = (try self.db.int("SELECT media_id FROM jobs WHERE id=? AND state='queued'", .{id})) orelse return;
        try self.db.run("UPDATE jobs SET state='cancelled', finished=? WHERE id=?", .{ sys.nowSec(), id });
        try self.setMediaStatus(mid, "needs", "cancelled");
    }

    /// Emby, Jellyfin or Plex, told to rescan a file after Mixarr changed it.
pub const Server = struct {
    id: i64,
    kind: []const u8,
    name: []const u8,
    url: []const u8,
    token: []const u8,
    /// One "mixarr-prefix=server-prefix" per line.
    path_map: []const u8,
};

pub const Counts = struct { queued: i64 = 0, running: i64 = 0, needs: i64 = 0, errors: i64 = 0, needs_movies: i64 = 0, needs_series: i64 = 0 };

    pub fn counts(self: *Store) !Counts {
        return .{
            .queued = (try self.db.int("SELECT count(*) FROM jobs WHERE state='queued'", .{})).?,
            .running = (try self.db.int("SELECT count(*) FROM jobs WHERE state='running'", .{})).?,
            .needs = (try self.db.int("SELECT count(*) FROM media WHERE status='needs'", .{})).?,
            .errors = (try self.db.int("SELECT count(*) FROM media WHERE status='error'", .{})).?,
            .needs_movies = (try self.db.int("SELECT count(*) FROM media m JOIN instances i ON i.id=m.instance_id WHERE m.status='needs' AND i.kind='radarr'", .{})).?,
            .needs_series = (try self.db.int("SELECT count(*) FROM media m JOIN instances i ON i.id=m.instance_id WHERE m.status='needs' AND i.kind='sonarr'", .{})).?,
        };
    }
};

test "store roundtrip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try Store.open(":memory:");
    var p = media.findPreset("lg-2025").?.profile;
    p.id = try s.saveProfile(p);
    const iid = try s.saveInstance(.{ .id = 0, .kind = "radarr", .name = "Radarr", .url = "http://radarr:7878", .api_key = "k", .remote_prefix = "/movies", .local_prefix = "/media/lib/movies", .profile_id = p.id, .auto = true });
    const inst = (try s.instance(a, iid)).?;
    try std.testing.expectEqualStrings("/media/lib/movies/X (2020)/x.mkv", try inst.localPath(a, "/movies/X (2020)/x.mkv"));
    const mid = try s.upsertMedia(iid, 5, "X (2020)", "X (2020)", "/media/lib/movies/X (2020)/x.mkv", "probe", "");
    try std.testing.expectEqual(mid, try s.upsertMedia(iid, 5, "X (2020)", "X (2020)", "/media/lib/movies/X (2020)/x.mkv", "probe", ""));
    try s.enqueueJob(mid);
    try s.enqueueJob(mid);
    try std.testing.expectEqual(@as(usize, 1), (try s.activeJobs(a)).len);
    // A webhook during processing must not reset the status.
    try s.setMediaStatus(mid, "processing", "");
    _ = try s.upsertMedia(iid, 5, "X (2020)", "X (2020)", "/media/lib/movies/X (2020)/x.mkv", "probe", "");
    try std.testing.expectEqualStrings("processing", (try s.mediaById(a, mid)).?.status);
    _ = try s.upsertMedia(iid, 5, "X (2020)", "X (2020)", "/media/lib/movies/X (2020)/x2.mkv", "needs", "");
    const g = try s.groups(a, "radarr", .all, "", 0, 10);
    try std.testing.expectEqual(@as(usize, 1), g.len);
    try std.testing.expectEqual(@as(i64, 2), g[0].files);
    try std.testing.expectEqual(@as(i64, 1), g[0].needs);
    try std.testing.expectEqual(@as(i64, 1), try s.groupCount(a, "radarr", .needs, "X"));
    try std.testing.expectEqual(@as(i64, 0), try s.groupCount(a, "sonarr", .all, ""));
    try std.testing.expectEqual(@as(usize, 2), (try s.itemFiles(a, iid, 5)).len);
    try std.testing.expect(!(try s.deleteProfile(p.id)));
    const k1 = try s.secret(a, "api_key");
    try std.testing.expectEqualStrings(k1, try s.secret(a, "api_key"));
    try std.testing.expectEqual(@as(usize, 32), k1.len);
}
