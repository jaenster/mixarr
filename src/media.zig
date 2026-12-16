// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Pure media logic: ffprobe parsing, device profiles, track planning and ffmpeg argument building.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Track = struct {
    /// Audio-relative index, as in `0:a:N`.
    index: u32,
    codec: []const u8,
    profile: []const u8 = "",
    channels: u32,
    lang: []const u8 = "und",
    title: []const u8 = "",
    default: bool = false,
    /// Commentary / descriptive / impaired: never used as source, never counts as "playable main audio".
    extra: bool = false,
};

pub const Probe = struct {
    tracks: []Track,
    duration: f64,
    /// Streams that a remux keeps (everything except data streams).
    kept_streams: u32,
    format: []const u8,
};

fn str(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const x = v.object.get(key) orelse return "";
    return if (x == .string) x.string else "";
}

fn int(v: std.json.Value, key: []const u8) i64 {
    if (v != .object) return 0;
    const x = v.object.get(key) orelse return 0;
    return switch (x) {
        .integer => x.integer,
        .float => @intFromFloat(x.float),
        .string => std.fmt.parseInt(i64, x.string, 10) catch 0,
        else => 0,
    };
}

fn float(v: std.json.Value, key: []const u8) f64 {
    if (v != .object) return 0;
    const x = v.object.get(key) orelse return 0;
    return switch (x) {
        .integer => @floatFromInt(x.integer),
        .float => x.float,
        .string => std.fmt.parseFloat(f64, x.string) catch 0,
        else => 0,
    };
}

fn obj(v: std.json.Value, key: []const u8) std.json.Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

/// Parse `ffprobe -print_format json -show_format -show_streams`. All memory from `arena`.
pub fn parseProbe(arena: Allocator, json: []const u8) !Probe {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    var tracks: std.ArrayList(Track) = .empty;
    var kept: u32 = 0;
    const streams = obj(root, "streams");
    if (streams == .array) {
        var a_idx: u32 = 0;
        for (streams.array.items) |s| {
            const kind = str(s, "codec_type");
            if (!std.mem.eql(u8, kind, "data")) kept += 1;
            if (!std.mem.eql(u8, kind, "audio")) continue;
            const tags = obj(s, "tags");
            const disp = obj(s, "disposition");
            const title = str(tags, "title");
            var lower_buf: [256]u8 = undefined;
            const n = @min(title.len, lower_buf.len);
            const lower = std.ascii.lowerString(lower_buf[0..n], title[0..n]);
            const extra = int(disp, "comment") != 0 or int(disp, "visual_impaired") != 0 or
                int(disp, "hearing_impaired") != 0 or int(disp, "descriptions") != 0 or
                std.mem.indexOf(u8, lower, "commentary") != null;
            var lang = str(tags, "language");
            if (lang.len == 0) lang = "und";
            try tracks.append(arena, .{
                .index = a_idx,
                .codec = str(s, "codec_name"),
                .profile = str(s, "profile"),
                .channels = @intCast(@max(0, int(s, "channels"))),
                .lang = lang,
                .title = title,
                .default = int(disp, "default") != 0,
                .extra = extra,
            });
            a_idx += 1;
        }
    }
    const fmt = obj(root, "format");
    return .{
        .tracks = try tracks.toOwnedSlice(arena),
        .duration = float(fmt, "duration"),
        .kept_streams = kept,
        .format = str(fmt, "format_name"),
    };
}

pub const Profile = struct {
    id: i64 = 0,
    name: []const u8,
    /// Comma separated ffprobe codec names the device plays natively.
    playable: []const u8,
    max_channels: u32,
    /// ac3 | eac3 | aac
    target_codec: []const u8,
    /// kbps for multichannel targets
    target_bitrate: u32,
    ensure_stereo: bool,
    stereo_bitrate: u32,
    make_default: bool,
    place_first: bool,

    pub fn plays(self: Profile, t: Track) bool {
        if (t.channels > self.max_channels) return false;
        var it = std.mem.tokenizeAny(u8, self.playable, ", ");
        while (it.next()) |c| {
            if (std.mem.eql(u8, c, t.codec)) return true;
            // "pcm" covers pcm_s16le, pcm_s24le, ...
            if (std.mem.eql(u8, c, "pcm") and std.mem.startsWith(u8, t.codec, "pcm_")) return true;
        }
        return false;
    }
};

pub const Preset = struct { key: []const u8, profile: Profile, note: []const u8 };

fn preset(key: []const u8, name: []const u8, playable: []const u8, max_ch: u32, codec: []const u8, br: u32, note: []const u8) Preset {
    return .{ .key = key, .note = note, .profile = .{
        .name = name,
        .playable = playable,
        .max_channels = max_ch,
        .target_codec = codec,
        .target_bitrate = br,
        .ensure_stereo = false,
        .stereo_bitrate = 192,
        .make_default = false,
        .place_first = false,
    } };
}

/// Approximate capabilities of the TVs' built-in players. Edit to taste.
pub const presets = [_]Preset{
    preset("lg-2025", "LG OLED/QNED 2025 (webOS 25)", "aac,ac3,eac3,mp3", 6, "ac3", 640, "LG dropped DTS again in 2025 (G5/C5/B5). No 7.1."),
    preset("lg-2022", "LG 2022-2024 (webOS)", "aac,ac3,eac3,dts,mp3", 6, "ac3", 640, "DTS decode is back on these models; no TrueHD in the built-in player."),
    preset("lg-2020", "LG 2020-2021 (webOS, no DTS)", "aac,ac3,eac3,mp3", 6, "ac3", 640, "2020/2021 models shipped without DTS."),
    preset("samsung", "Samsung Tizen (2018+)", "aac,ac3,eac3,mp3,opus", 6, "eac3", 640, "Samsung has no DTS since 2018."),
    preset("sony", "Sony Bravia / Google TV", "aac,ac3,eac3,dts,flac,opus,mp3", 6, "eac3", 640, "Many Bravias decode DTS core; HD/MA passes only via eARC."),
    preset("apple-tv", "Apple TV 4K (native apps)", "aac,ac3,eac3,flac,alac,mp3,pcm", 8, "eac3", 768, "No DTS or TrueHD in native players."),
    preset("chromecast", "Chromecast / Google TV Streamer", "aac,ac3,eac3,opus,flac,mp3", 6, "eac3", 640, "DD/DD+ passthrough; no DTS without a capable receiver."),
    preset("arc-soundbar", "TV + soundbar over (non-e)ARC", "ac3,eac3,aac", 6, "ac3", 640, "Plain ARC carries DD/DD+ 5.1 and stereo PCM only."),
    preset("stereo", "Stereo only (TV speakers, phones, browsers)", "aac,mp3,opus", 2, "aac", 192, "Downmix everything to stereo AAC."),
};

pub fn findPreset(key: []const u8) ?Preset {
    for (presets) |p| if (std.mem.eql(u8, p.key, key)) return p;
    return null;
}

pub const Add = struct {
    src: u32,
    codec: []const u8,
    channels: u32,
    bitrate: u32,
    lang: []const u8,
    title: []const u8,
};

fn codecMaxChannels(codec: []const u8) u32 {
    return if (std.mem.eql(u8, codec, "ac3")) 6 else 8;
}

fn codecMaxBitrate(codec: []const u8, ch: u32) u32 {
    if (std.mem.eql(u8, codec, "ac3")) return 640;
    if (std.mem.eql(u8, codec, "eac3")) return if (ch > 6) 1536 else 1024;
    return 64 * ch + 128;
}

/// Lossless/higher-quality sources rank higher.
fn sourceRank(t: Track) u32 {
    var r: u32 = t.channels * 10;
    if (std.mem.eql(u8, t.codec, "truehd") or std.mem.eql(u8, t.codec, "flac") or std.mem.startsWith(u8, t.codec, "pcm_")) r += 5;
    if (std.mem.eql(u8, t.codec, "dts") and std.mem.indexOf(u8, t.profile, "MA") != null) r += 5;
    if (std.mem.eql(u8, t.codec, "dts") or std.mem.eql(u8, t.codec, "eac3")) r += 2;
    return r;
}

pub fn codecLabel(codec: []const u8, profile: []const u8) []const u8 {
    if (std.mem.eql(u8, codec, "dts")) {
        if (std.mem.indexOf(u8, profile, "MA") != null) return "DTS-HD MA";
        if (std.mem.indexOf(u8, profile, "HRA") != null) return "DTS-HD HRA";
        if (std.mem.indexOf(u8, profile, "X") != null) return "DTS:X";
        return "DTS";
    }
    const map = [_][2][]const u8{
        .{ "ac3", "AC3" },   .{ "eac3", "E-AC3" }, .{ "truehd", "TrueHD" }, .{ "aac", "AAC" },
        .{ "flac", "FLAC" }, .{ "opus", "Opus" },  .{ "mp3", "MP3" },       .{ "vorbis", "Vorbis" },
        .{ "alac", "ALAC" }, .{ "mp2", "MP2" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], codec)) return m[1];
    if (std.mem.startsWith(u8, codec, "pcm_")) return "PCM";
    return codec;
}

pub fn layoutLabel(buf: []u8, ch: u32) []const u8 {
    return switch (ch) {
        1 => "1.0",
        2 => "2.0",
        3 => "2.1",
        6 => "5.1",
        7 => "6.1",
        8 => "7.1",
        else => std.fmt.bufPrint(buf, "{d}ch", .{ch}) catch "?",
    };
}

/// Decide which tracks to add so that every language present has a track the device plays.
pub fn plan(arena: Allocator, tracks: []const Track, p: Profile) ![]Add {
    var adds: std.ArrayList(Add) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (tracks) |t| {
        if (t.extra) continue;
        var dup = false;
        for (seen.items) |l| {
            if (std.mem.eql(u8, l, t.lang)) dup = true;
        }
        if (dup) continue;
        try seen.append(arena, t.lang);

        var best: ?Track = null;
        var has_playable = false;
        var has_stereo = false;
        for (tracks) |u| {
            if (u.extra or !std.mem.eql(u8, u.lang, t.lang)) continue;
            if (p.plays(u)) {
                has_playable = true;
                if (u.channels <= 2) has_stereo = true;
            }
            if (best == null or sourceRank(u) > sourceRank(best.?)) best = u;
        }
        const src = best.?;
        var lb: [16]u8 = undefined;
        if (!has_playable) {
            const ch = @min(src.channels, p.max_channels, codecMaxChannels(p.target_codec));
            const want = if (ch <= 2) p.stereo_bitrate else p.target_bitrate;
            try adds.append(arena, .{
                .src = src.index,
                .codec = p.target_codec,
                .channels = ch,
                .bitrate = @min(want, codecMaxBitrate(p.target_codec, ch)),
                .lang = t.lang,
                .title = try std.fmt.allocPrint(arena, "{s} {s}", .{ codecLabel(p.target_codec, ""), layoutLabel(&lb, ch) }),
            });
            if (ch <= 2) has_stereo = true;
        }
        if (p.ensure_stereo and !has_stereo) {
            try adds.append(arena, .{
                .src = src.index,
                .codec = "aac",
                .channels = 2,
                .bitrate = p.stereo_bitrate,
                .lang = t.lang,
                .title = "AAC Stereo",
            });
        }
    }
    return adds.toOwnedSlice(arena);
}

pub fn describeTracks(arena: Allocator, tracks: []const Track) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (tracks, 0..) |t, i| {
        if (i > 0) try out.appendSlice(arena, " | ");
        var lb: [16]u8 = undefined;
        try out.print(arena, "{s} {s} {s}{s}", .{ codecLabel(t.codec, t.profile), layoutLabel(&lb, t.channels), t.lang, if (t.extra) " (extra)" else "" });
    }
    return out.toOwnedSlice(arena);
}

pub fn describePlan(arena: Allocator, adds: []const Add) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (adds, 0..) |a, i| {
        if (i > 0) try out.appendSlice(arena, " | ");
        try out.print(arena, "+ {s} {d}k {s} (from #{d})", .{ a.title, a.bitrate, a.lang, a.src + 1 });
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- ffmpeg argv

pub fn probeArgs(path: []const u8) [8][]const u8 {
    return .{ "ffprobe", "-v", "error", "-print_format", "json", "-show_format", "-show_streams", path };
}

const Argv = struct {
    list: std.ArrayList([]const u8) = .empty,
    a: Allocator,
    fn add(self: *Argv, s: []const u8) !void {
        try self.list.append(self.a, s);
    }
    fn addf(self: *Argv, comptime f: []const u8, args: anytype) !void {
        try self.list.append(self.a, try std.fmt.allocPrint(self.a, f, args));
    }
    fn addAll(self: *Argv, items: []const []const u8) !void {
        for (items) |s| try self.add(s);
    }
};

fn encodeOpts(v: *Argv, o: usize, codec: []const u8, channels: u32, bitrate: u32) !void {
    try v.addf("-c:a:{d}", .{o});
    try v.add(codec);
    try v.addf("-ac:a:{d}", .{o});
    try v.addf("{d}", .{channels});
    try v.addf("-b:a:{d}", .{o});
    try v.addf("{d}k", .{bitrate});
}

/// mkvmerge statistics tags that would be stale on a re-encoded track. An empty value deletes the tag.
/// (`-map_metadata:s:a:N -1` is not usable: any explicit stream mapping disables the automatic
/// per-stream tag copy for every other stream, wiping their languages.)
const stale_tags = [_][]const u8{ "BPS", "DURATION", "NUMBER_OF_FRAMES", "NUMBER_OF_BYTES", "_STATISTICS_TAGS", "_STATISTICS_WRITING_APP", "_STATISTICS_WRITING_DATE_UTC" };

/// Replace per-stream tags inherited from the source track with ours.
fn addedMeta(v: *Argv, o: usize, a: Add) !void {
    for (stale_tags) |t| {
        try v.addf("-metadata:s:a:{d}", .{o});
        try v.addf("{s}=", .{t});
        try v.addf("-metadata:s:a:{d}", .{o});
        try v.addf("{s}-eng=", .{t});
    }
    try v.addf("-metadata:s:a:{d}", .{o});
    try v.addf("language={s}", .{a.lang});
    try v.addf("-metadata:s:a:{d}", .{o});
    try v.addf("title={s}", .{a.title});
}

/// Output container. Always the source's own, chosen by file extension, so the
/// *arr's file record stays valid; the probed format must agree with it.
pub const Container = enum {
    mkv,
    mp4,
    mov,
    // No AVI: ffmpeg writes a wrong stream length for AC3 into AVI headers, so players show a bogus runtime.
    mpegts,
    m2ts,
    mpeg_ps,
    asf,

    pub fn fromPath(path: []const u8) ?Container {
        const e = std.fs.path.extension(path);
        const map = [_]struct { e: []const u8, c: Container }{
            .{ .e = ".mkv", .c = .mkv },     .{ .e = ".mp4", .c = .mp4 },     .{ .e = ".m4v", .c = .mp4 },
            .{ .e = ".mov", .c = .mov },     .{ .e = ".ts", .c = .mpegts },
            .{ .e = ".m2ts", .c = .m2ts },   .{ .e = ".mts", .c = .m2ts },    .{ .e = ".mpg", .c = .mpeg_ps },
            .{ .e = ".mpeg", .c = .mpeg_ps }, .{ .e = ".vob", .c = .mpeg_ps }, .{ .e = ".wmv", .c = .asf },
            .{ .e = ".asf", .c = .asf },
        };
        for (map) |m| if (std.ascii.eqlIgnoreCase(e, m.e)) return m.c;
        return null;
    }

    /// Does ffprobe's format_name match this container?
    pub fn matches(c: Container, format: []const u8) bool {
        const want: []const u8 = switch (c) {
            .mkv => "matroska",
            .mp4, .mov => "mp4",
            .mpegts, .m2ts => "mpegts",
            .mpeg_ps => "mpeg",
            .asf => "asf",
        };
        return std.mem.indexOf(u8, format, want) != null;
    }

    /// Muxer arguments, placed right before the output path.
    pub fn muxer(c: Container) []const []const u8 {
        return switch (c) {
            .mkv => &.{ "-f", "matroska" },
            // Index at the front so TVs and players can start streaming without reading to the end.
            .mp4 => &.{ "-movflags", "+faststart", "-f", "mp4" },
            .mov => &.{ "-movflags", "+faststart", "-f", "mov" },
            .mpegts => &.{ "-f", "mpegts" },
            .m2ts => &.{ "-mpegts_m2ts_mode", "1", "-f", "mpegts" },
            .mpeg_ps => &.{ "-f", "vob" },
            .asf => &.{ "-f", "asf" },
        };
    }
};

pub const MuxSource = enum {
    /// Encode directly from the source file (single pass, local).
    encode_from_source,
    /// Added tracks come pre-encoded in a second input (remote worker output).
    second_input,
};

fn isAddedSlot(p: Profile, o: usize, n_orig: usize, n_add: usize) ?usize {
    if (p.place_first) return if (o < n_add) o else null;
    return if (o >= n_orig) o - n_orig else null;
}

/// One ffmpeg invocation producing `out` with all original streams plus `adds`.
/// With `.second_input`, `enc` holds the encoded tracks in plan order.
pub fn muxArgs(arena: Allocator, src: []const u8, enc: ?[]const u8, mode: MuxSource, tracks: []const Track, adds: []const Add, p: Profile, container: Container, out: []const u8) ![]const []const u8 {
    var v = Argv{ .a = arena };
    try v.addAll(&.{ "ffmpeg", "-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-copyts", "-i", src });
    if (mode == .second_input) try v.addAll(&.{ "-i", enc.? });
    try v.addAll(&.{ "-map", "0:v?" });

    const n_out = tracks.len + adds.len;
    for (0..n_out) |o| {
        try v.add("-map");
        if (isAddedSlot(p, o, tracks.len, adds.len)) |k| {
            if (mode == .second_input) try v.addf("1:a:{d}", .{k}) else try v.addf("0:a:{d}", .{adds[k].src});
        } else {
            const t = if (p.place_first) o - adds.len else o;
            try v.addf("0:a:{d}", .{tracks[t].index});
        }
    }
    try v.addAll(&.{ "-map", "0:s?" });
    // Only MKV carries attachments (fonts).
    if (container == .mkv) try v.addAll(&.{ "-map", "0:t?" });
    try v.addAll(&.{ "-map_metadata", "0", "-map_chapters", "0", "-c", "copy" });

    for (0..n_out) |o| {
        if (isAddedSlot(p, o, tracks.len, adds.len)) |k| {
            if (mode == .encode_from_source) try encodeOpts(&v, o, adds[k].codec, adds[k].channels, adds[k].bitrate);
            try addedMeta(&v, o, adds[k]);
            try v.addf("-disposition:a:{d}", .{o});
            try v.add(if (p.make_default and k == 0) "default" else "0");
        } else if (p.make_default) {
            try v.addf("-disposition:a:{d}", .{o});
            try v.add("-default");
        }
    }
    // Default interleaving (flush after 10 s): "-max_interleave_delta 0" waits for every stream,
    // so a sparse subtitle track makes ffmpeg buffer minutes of 4K video in memory.
    try v.addAll(&.{ "-progress", "pipe:3", "-stats_period", "2", "-nostats" });
    try v.addAll(container.muxer());
    try v.add(out);
    return v.list.toOwnedSlice(arena);
}

pub const HashSide = enum { source, output };

/// Packet-level MD5 of every original stream (video, original audio, subtitles), in a
/// fixed order, so the source and the result can be compared: only the added tracks may differ.
pub fn hashArgs(arena: Allocator, path: []const u8, side: HashSide, tracks: []const Track, adds: []const Add, p: Profile) ![]const []const u8 {
    var v = Argv{ .a = arena };
    try v.addAll(&.{ "ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-i", path, "-map", "0:v?" });
    for (tracks, 0..) |t, i| {
        try v.add("-map");
        switch (side) {
            .source => try v.addf("0:a:{d}", .{t.index}),
            // Original track i sits after the added ones when they are placed first.
            .output => try v.addf("0:a:{d}", .{if (p.place_first) i + adds.len else i}),
        }
    }
    try v.addAll(&.{ "-map", "0:s?", "-c", "copy", "-f", "streamhash", "-hash", "md5", "pipe:1" });
    return v.list.toOwnedSlice(arena);
}

/// The hash values of streamhash output, without the stream labels ("0,v,MD5=..." -> "MD5=...").
pub fn hashValues(arena: Allocator, out: []const u8) ![]const u8 {
    var r: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, out, '\n');
    while (it.next()) |line| {
        const eq = std.mem.indexOf(u8, line, "MD5=") orelse continue;
        try r.appendSlice(arena, std.mem.trim(u8, line[eq..], " \r"));
        try r.append(arena, '\n');
    }
    return r.items;
}

/// Controller side of a remote job: stream-copy the needed source tracks to stdout.
pub fn extractArgs(arena: Allocator, src: []const u8, srcs: []const u32) ![]const []const u8 {
    var v = Argv{ .a = arena };
    try v.addAll(&.{ "ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-copyts", "-i", src, "-vn", "-sn", "-dn" });
    for (srcs) |s| {
        try v.add("-map");
        try v.addf("0:a:{d}", .{s});
    }
    try v.addAll(&.{ "-c", "copy", "-progress", "pipe:3", "-stats_period", "2", "-nostats", "-f", "matroska", "pipe:1" });
    return v.list.toOwnedSlice(arena);
}

/// One output of a remote encode: `input` indexes the extracted stream set.
pub const EncodeSpec = struct { input: u32, codec: []const u8, channels: u32, bitrate: u32 };

/// Worker side: encode from stdin (the extracted tracks) to stdout.
pub fn encodeArgs(arena: Allocator, specs: []const EncodeSpec) ![]const []const u8 {
    var v = Argv{ .a = arena };
    try v.addAll(&.{ "ffmpeg", "-hide_banner", "-loglevel", "error", "-copyts", "-f", "matroska", "-i", "pipe:0" });
    for (specs) |s| {
        try v.add("-map");
        try v.addf("0:a:{d}", .{s.input});
    }
    try v.addAll(&.{ "-map_metadata", "-1" });
    for (specs, 0..) |s, o| {
        if (!isAllowedEncoder(s.codec) or s.channels == 0 or s.channels > 8 or s.bitrate == 0 or s.bitrate > 1536) return error.BadSpec;
        try encodeOpts(&v, o, s.codec, s.channels, s.bitrate);
    }
    try v.addAll(&.{ "-progress", "pipe:3", "-stats_period", "2", "-nostats", "-f", "matroska", "pipe:1" });
    return v.list.toOwnedSlice(arena);
}

pub fn isAllowedEncoder(c: []const u8) bool {
    return std.mem.eql(u8, c, "ac3") or std.mem.eql(u8, c, "eac3") or std.mem.eql(u8, c, "aac");
}

/// Quick verdict from *arr mediaInfo (describes only the primary audio track).
/// Returns true when that track is clearly playable; null means "probe it".
pub fn hintPlayable(p: Profile, codec_hint: []const u8, channels_hint: f64) ?bool {
    if (codec_hint.len == 0) return null;
    const map = [_][2][]const u8{
        .{ "EAC3", "eac3" },     .{ "AC3", "ac3" },    .{ "AAC", "aac" },  .{ "DTS", "dts" }, .{ "TrueHD", "truehd" },
        .{ "FLAC", "flac" },     .{ "Opus", "opus" },  .{ "MP3", "mp3" },  .{ "PCM", "pcm_s16le" },
        .{ "Vorbis", "vorbis" }, .{ "ALAC", "alac" },
    };
    var codec: ?[]const u8 = null;
    for (map) |m| {
        if (std.mem.startsWith(u8, codec_hint, m[0])) {
            codec = m[1];
            break;
        }
    }
    const c = codec orelse return null;
    // 5.1 -> 6, 7.1 -> 8, 2.0 -> 2
    const whole: u32 = @intFromFloat(@floor(channels_hint));
    const frac: u32 = @intFromFloat(@round((channels_hint - @floor(channels_hint)) * 10));
    const ch = whole + frac;
    if (ch == 0) return null;
    if (p.plays(.{ .index = 0, .codec = c, .channels = ch })) return true;
    return null;
}

// ---------------------------------------------------------------- tests

const probe_json =
    \\{"streams":[
    \\ {"index":0,"codec_type":"video","codec_name":"hevc"},
    \\ {"index":1,"codec_type":"audio","codec_name":"dts","profile":"DTS-HD MA","channels":8,"tags":{"language":"eng","title":"DTS-HD MA 7.1"},"disposition":{"default":1}},
    \\ {"index":2,"codec_type":"audio","codec_name":"ac3","channels":2,"tags":{"language":"eng","title":"Director's Commentary"},"disposition":{"default":0,"comment":0}},
    \\ {"index":3,"codec_type":"audio","codec_name":"dts","profile":"DTS","channels":6,"tags":{"language":"nld"},"disposition":{"default":0}},
    \\ {"index":4,"codec_type":"subtitle","codec_name":"subrip"},
    \\ {"index":5,"codec_type":"data","codec_name":"bin_data"}
    \\],"format":{"duration":"7200.5","format_name":"matroska,webm"}}
;

test "parse probe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try parseProbe(arena.allocator(), probe_json);
    try std.testing.expectEqual(@as(usize, 3), p.tracks.len);
    try std.testing.expectEqual(@as(u32, 5), p.kept_streams);
    try std.testing.expect(p.tracks[1].extra);
    try std.testing.expectEqualStrings("nld", p.tracks[2].lang);
    try std.testing.expectEqual(@as(u32, 2), p.tracks[2].index);
    try std.testing.expectApproxEqAbs(@as(f64, 7200.5), p.duration, 0.01);
}

test "plan for LG 2025: commentary ignored, one AC3 5.1 per language" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parseProbe(a, probe_json);
    const adds = try plan(a, p.tracks, findPreset("lg-2025").?.profile);
    try std.testing.expectEqual(@as(usize, 2), adds.len);
    try std.testing.expectEqual(@as(u32, 0), adds[0].src);
    try std.testing.expectEqual(@as(u32, 6), adds[0].channels);
    try std.testing.expectEqualStrings("AC3 5.1", adds[0].title);
    try std.testing.expectEqualStrings("nld", adds[1].lang);
    try std.testing.expectEqual(@as(u32, 2), adds[1].src);
}

test "plan: already playable means nothing to add" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tracks = [_]Track{.{ .index = 0, .codec = "eac3", .channels = 6, .lang = "eng" }};
    const adds = try plan(arena.allocator(), &tracks, findPreset("lg-2025").?.profile);
    try std.testing.expectEqual(@as(usize, 0), adds.len);
}

test "plan: 7.1 E-AC3 is not playable on a 5.1 device; stereo profile downmixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tracks = [_]Track{.{ .index = 0, .codec = "eac3", .channels = 8, .lang = "eng" }};
    const adds = try plan(arena.allocator(), &tracks, findPreset("lg-2025").?.profile);
    try std.testing.expectEqual(@as(usize, 1), adds.len);
    const st = try plan(arena.allocator(), &tracks, findPreset("stereo").?.profile);
    try std.testing.expectEqual(@as(u32, 2), st[0].channels);
    try std.testing.expectEqualStrings("aac", st[0].codec);
}

test "mux args, place last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parseProbe(a, probe_json);
    const prof = findPreset("lg-2025").?.profile;
    const adds = try plan(a, p.tracks, prof);
    const argv = try muxArgs(a, "in.mkv", null, .encode_from_source, p.tracks, adds, prof, .mkv, "out.mkv");
    const mp4 = try muxArgs(a, "in.mp4", null, .encode_from_source, p.tracks, adds, prof, .mp4, "out.mp4");
    try std.testing.expectEqualStrings("mp4", mp4[mp4.len - 2]);
    for (mp4) |x| try std.testing.expect(!std.mem.eql(u8, x, "0:t?"));
    try std.testing.expect(Container.mp4.matches("mov,mp4,m4a,3gp,3g2,mj2"));
    try std.testing.expect(!Container.mkv.matches("mov,mp4,m4a,3gp,3g2,mj2"));
    try std.testing.expectEqual(Container.m2ts, Container.fromPath("/m/a.M2TS").?);
    try std.testing.expectEqual(Container.mp4, Container.fromPath("/m/X.MP4").?);
    try std.testing.expect(Container.fromPath("/m/x.iso") == null);
    try std.testing.expect(Container.fromPath("/m/x.avi") == null);
    const joined = try std.mem.join(a, " ", argv);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-map 0:a:0 -map 0:a:1 -map 0:a:2 -map 0:a:0 -map 0:a:2") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-c:a:3 ac3 -ac:a:3 6 -b:a:3 640k") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-metadata:s:a:4 language=nld") != null);
}

test "hint" {
    const prof = findPreset("lg-2025").?.profile;
    try std.testing.expectEqual(@as(?bool, true), hintPlayable(prof, "EAC3", 5.1));
    try std.testing.expectEqual(@as(?bool, null), hintPlayable(prof, "DTS-HD MA", 7.1));
    try std.testing.expectEqual(@as(?bool, null), hintPlayable(prof, "EAC3 Atmos", 7.1));
}
