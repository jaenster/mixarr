//! Sonarr/Radarr payloads: webhooks (Connect -> Webhook) and API listings for backfill.
const std = @import("std");
const A = std.mem.Allocator;
const Value = std.json.Value;

pub const File = struct {
    path: []const u8,
    prev_path: []const u8 = "",
    title: []const u8,
    /// Movie "Title (Year)" or series title: what the file is grouped under.
    item_title: []const u8 = "",
    item_id: i64,
    codec_hint: []const u8 = "",
    channels_hint: f64 = 0,
};

pub const Kind = enum { @"test", import, rename, delete, ignore };

pub const Event = struct { kind: Kind, files: []File };

fn get(v: Value, key: []const u8) Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

fn str(v: Value, key: []const u8) []const u8 {
    const x = get(v, key);
    return if (x == .string) x.string else "";
}

fn int(v: Value, key: []const u8) i64 {
    const x = get(v, key);
    return switch (x) {
        .integer => x.integer,
        .float => @intFromFloat(x.float),
        else => 0,
    };
}

fn float(v: Value, key: []const u8) f64 {
    const x = get(v, key);
    return switch (x) {
        .integer => @floatFromInt(x.integer),
        .float => x.float,
        .number_string => std.fmt.parseFloat(f64, x.number_string) catch 0,
        else => 0,
    };
}

fn movieTitle(a: A, movie: Value) ![]const u8 {
    const y = int(movie, "year");
    if (y > 0) return std.fmt.allocPrint(a, "{s} ({d})", .{ str(movie, "title"), y });
    return str(movie, "title");
}

fn episodeTitle(a: A, series: Value, episodes: Value, file: Value) ![]const u8 {
    if (episodes == .array and episodes.array.items.len > 0) {
        const first = episodes.array.items[0];
        const last = episodes.array.items[episodes.array.items.len - 1];
        if (episodes.array.items.len > 1) {
            return std.fmt.allocPrint(a, "{s} - S{d:0>2}E{d:0>2}-E{d:0>2}", .{ str(series, "title"), @as(u64, @intCast(int(first, "seasonNumber"))), @as(u64, @intCast(int(first, "episodeNumber"))), @as(u64, @intCast(int(last, "episodeNumber"))) });
        }
        return std.fmt.allocPrint(a, "{s} - S{d:0>2}E{d:0>2}", .{ str(series, "title"), @as(u64, @intCast(int(first, "seasonNumber"))), @as(u64, @intCast(int(first, "episodeNumber"))) });
    }
    return fileTitle(a, str(series, "title"), file);
}

/// "<series> - <file name without extension>" when episode numbers are not available.
fn fileTitle(a: A, prefix: []const u8, file: Value) ![]const u8 {
    var name = str(file, "relativePath");
    if (name.len == 0) name = str(file, "path");
    if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name = name[i + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name = name[0..i];
    return std.fmt.allocPrint(a, "{s} - {s}", .{ prefix, name });
}

fn fileFrom(f: Value, title: []const u8, item_title: []const u8, item_id: i64) File {
    const mi = get(f, "mediaInfo");
    return .{
        .path = str(f, "path"),
        .prev_path = str(f, "previousPath"),
        .title = title,
        .item_title = item_title,
        .item_id = item_id,
        .codec_hint = str(mi, "audioCodec"),
        .channels_hint = float(mi, "audioChannels"),
    };
}

pub fn parseWebhook(a: A, body: []const u8) !Event {
    const root = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    const et = str(root, "eventType");
    var files: std.ArrayList(File) = .empty;

    const movie = get(root, "movie");
    const series = get(root, "series");
    const is_movie = movie == .object;
    const item_id = if (is_movie) int(movie, "id") else int(series, "id");
    const item_title = if (is_movie) try movieTitle(a, movie) else str(series, "title");

    const kind: Kind = if (std.mem.eql(u8, et, "Test"))
        .@"test"
    else if (std.mem.eql(u8, et, "Download"))
        .import
    else if (std.mem.eql(u8, et, "Rename"))
        .rename
    else if (std.mem.eql(u8, et, "MovieFileDelete") or std.mem.eql(u8, et, "EpisodeFileDelete"))
        .delete
    else
        .ignore;

    switch (kind) {
        .import, .delete => {
            const title = if (is_movie) try movieTitle(a, movie) else try episodeTitle(a, series, get(root, "episodes"), get(root, "episodeFile"));
            const single = get(root, if (is_movie) "movieFile" else "episodeFile");
            if (single == .object) try files.append(a, fileFrom(single, title, item_title, item_id));
            const multi = get(root, "episodeFiles");
            if (multi == .array) for (multi.array.items) |f| {
                if (single == .object and std.mem.eql(u8, str(f, "path"), str(single, "path"))) continue;
                try files.append(a, fileFrom(f, try fileTitle(a, str(series, "title"), f), item_title, item_id));
            };
        },
        .rename => {
            const list = get(root, if (is_movie) "renamedMovieFiles" else "renamedEpisodeFiles");
            if (list == .array) for (list.array.items) |f| {
                const title = if (is_movie) try movieTitle(a, movie) else try fileTitle(a, str(series, "title"), f);
                try files.append(a, fileFrom(f, title, item_title, item_id));
            };
        },
        .@"test", .ignore => {},
    }
    // Entries without a path are useless to us.
    var i: usize = 0;
    while (i < files.items.len) {
        if (files.items[i].path.len == 0) _ = files.orderedRemove(i) else i += 1;
    }
    return .{ .kind = kind, .files = files.items };
}

/// Radarr `GET /api/v3/movie`: every movie that has a file.
pub fn parseMovies(a: A, body: []const u8) ![]File {
    const root = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    var out: std.ArrayList(File) = .empty;
    if (root != .array) return error.UnexpectedResponse;
    for (root.array.items) |m| {
        const f = get(m, "movieFile");
        if (f != .object) continue;
        const t = try movieTitle(a, m);
        const file = fileFrom(f, t, t, int(m, "id"));
        if (file.path.len > 0) try out.append(a, file);
    }
    return out.items;
}

pub const Series = struct { id: i64, title: []const u8 };

/// Sonarr `GET /api/v3/series`.
pub fn parseSeries(a: A, body: []const u8) ![]Series {
    const root = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    var out: std.ArrayList(Series) = .empty;
    if (root != .array) return error.UnexpectedResponse;
    for (root.array.items) |s| try out.append(a, .{ .id = int(s, "id"), .title = str(s, "title") });
    return out.items;
}

/// Sonarr `GET /api/v3/episodefile?seriesId=N`.
pub fn parseEpisodeFiles(a: A, body: []const u8, series: Series) ![]File {
    const root = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    var out: std.ArrayList(File) = .empty;
    if (root != .array) return error.UnexpectedResponse;
    for (root.array.items) |f| {
        const file = fileFrom(f, try fileTitle(a, series.title, f), series.title, series.id);
        if (file.path.len > 0) try out.append(a, file);
    }
    return out.items;
}

/// Body for asking the *arr to re-read a file it manages after we replaced it.
pub fn rescanCommand(a: A, sonarr: bool, item_id: i64) ![]const u8 {
    if (sonarr) return std.fmt.allocPrint(a, "{{\"name\":\"RescanSeries\",\"seriesId\":{d}}}", .{item_id});
    return std.fmt.allocPrint(a, "{{\"name\":\"RescanMovie\",\"movieId\":{d}}}", .{item_id});
}

test "radarr download webhook" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ev = try parseWebhook(arena.allocator(),
        \\{"movie":{"id":12,"title":"Bohemian Rhapsody","year":2018,"folderPath":"/movies/Bohemian Rhapsody (2018)"},
        \\ "movieFile":{"id":99,"relativePath":"x.mkv","path":"/movies/Bohemian Rhapsody (2018)/x.mkv","quality":"Bluray-1080p",
        \\   "mediaInfo":{"audioChannels":7.1,"audioCodec":"DTS-HD MA","audioLanguages":["eng"]}},
        \\ "isUpgrade":false,"eventType":"Download","instanceName":"Radarr"}
    );
    try std.testing.expectEqual(Kind.import, ev.kind);
    try std.testing.expectEqual(@as(usize, 1), ev.files.len);
    try std.testing.expectEqualStrings("Bohemian Rhapsody (2018)", ev.files[0].title);
    try std.testing.expectEqualStrings("DTS-HD MA", ev.files[0].codec_hint);
    try std.testing.expectApproxEqAbs(@as(f64, 7.1), ev.files[0].channels_hint, 0.001);
    try std.testing.expectEqual(@as(i64, 12), ev.files[0].item_id);
}

test "sonarr download and rename webhooks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ev = try parseWebhook(a,
        \\{"series":{"id":3,"title":"Severance","path":"/tv/Severance"},
        \\ "episodes":[{"id":1,"episodeNumber":4,"seasonNumber":2,"title":"Woe's Hollow"}],
        \\ "episodeFile":{"id":7,"relativePath":"Season 02/Severance - S02E04.mkv","path":"/tv/Severance/Season 02/Severance - S02E04.mkv",
        \\   "mediaInfo":{"audioChannels":5.1,"audioCodec":"EAC3 Atmos"}},
        \\ "eventType":"Download"}
    );
    try std.testing.expectEqualStrings("Severance - S02E04", ev.files[0].title);
    try std.testing.expectEqualStrings("Severance", ev.files[0].item_title);
    const rn = try parseWebhook(a,
        \\{"series":{"id":3,"title":"Severance"},"eventType":"Rename",
        \\ "renamedEpisodeFiles":[{"previousPath":"/tv/a.mkv","path":"/tv/b.mkv","relativePath":"b.mkv"}]}
    );
    try std.testing.expectEqual(Kind.rename, rn.kind);
    try std.testing.expectEqualStrings("/tv/a.mkv", rn.files[0].prev_path);
    try std.testing.expectEqualStrings("/tv/b.mkv", rn.files[0].path);
    const t = try parseWebhook(a, "{\"eventType\":\"Test\"}");
    try std.testing.expectEqual(Kind.@"test", t.kind);
}

test "radarr movie listing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = try parseMovies(arena.allocator(),
        \\[{"id":1,"title":"A","year":2001,"hasFile":true,"movieFile":{"path":"/movies/A/a.mkv","mediaInfo":{"audioCodec":"AC3","audioChannels":5.1}}},
        \\ {"id":2,"title":"B","year":2002,"hasFile":false}]
    );
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("A (2001)", files[0].title);
}
