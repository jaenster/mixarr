// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Server-rendered HTML. Pages render a <main id="main"> that is both served in full page loads
//! and pushed again over the page's Datastar SSE stream whenever its data changes.
const std = @import("std");
const A = std.mem.Allocator;
const media = @import("media.zig");
const mserver = @import("mserver.zig");
const store_mod = @import("store.zig");
const sys = @import("sys.zig");
const App = @import("app.zig").App;

pub const css = @embedFile("web/app.css");
pub const datastar_js = @embedFile("web/datastar.js");
/// Content hashes for cache busting: assets are served immutable under a versioned URL.
pub const css_ver = blk: {
    @setEvalBranchQuota(10_000_000);
    break :blk std.hash.Fnv1a_32.hash(css);
};
pub const js_ver = blk: {
    @setEvalBranchQuota(100_000_000);
    break :blk std.hash.Fnv1a_32.hash(datastar_js);
};

pub const H = struct {
    a: A,
    buf: std.ArrayList(u8) = .empty,

    pub fn raw(h: *H, s: []const u8) void {
        h.buf.appendSlice(h.a, s) catch @panic("oom");
    }

    pub fn f(h: *H, comptime fmt: []const u8, args: anytype) void {
        h.buf.print(h.a, fmt, args) catch @panic("oom");
    }

    pub fn esc(h: *H, s: []const u8) void {
        for (s) |c| switch (c) {
            '<' => h.raw("&lt;"),
            '>' => h.raw("&gt;"),
            '&' => h.raw("&amp;"),
            '"' => h.raw("&quot;"),
            '\'' => h.raw("&#39;"),
            else => h.buf.append(h.a, c) catch @panic("oom"),
        };
    }

    /// raw + escaped + raw, the common case for attributes and cells.
    pub fn wrap(h: *H, before: []const u8, s: []const u8, after: []const u8) void {
        h.raw(before);
        h.esc(s);
        h.raw(after);
    }
};

pub const Page = enum { movies, series, item, queue, history, workers, connections, profiles, general, security };

pub fn pageTitle(p: Page) []const u8 {
    return switch (p) {
        .movies => "Movies",
        .series => "Series",
        .item => "Files",
        .queue => "Queue",
        .history => "History",
        .workers => "Workers",
        .connections => "Connections",
        .profiles => "Profiles",
        .general => "General",
        .security => "Security",
    };
}

pub fn pagePath(p: Page) []const u8 {
    return switch (p) {
        .movies => "/movies",
        .series => "/series",
        .item => "/library/item",
        .queue => "/activity/queue",
        .history => "/activity/history",
        .workers => "/workers",
        .connections => "/settings/connections",
        .profiles => "/settings/profiles",
        .general => "/settings/general",
        .security => "/settings/security",
    };
}

/// Full HTML document around a rendered <main>.
pub fn document(a: A, app: *App, p: Page, query: []const u8, main_html: []const u8, user: []const u8) ![]u8 {
    var h = H{ .a = a };
    h.raw("<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">");
    h.f("<title>{s} - Mixarr</title>", .{pageTitle(p)});
    h.f("<link rel=\"stylesheet\" href=\"/static/app.css?v={x}\"><script type=\"module\" src=\"/static/datastar.js?v={x}\"></script></head><body>", .{ css_ver, js_ver });
    h.raw("<header class=\"top\"><a class=\"logo\" href=\"/movies\">Mixarr</a><span class=\"tag\">adds the audio tracks your devices can play</span>");
    h.wrap("<form class=\"who\" method=\"post\" action=\"/logout\"><span>", user, "</span><button type=\"submit\">Sign out</button></form></header>");
    h.raw("<nav class=\"side\">");
    const c = app.store.counts() catch store_mod.Store.Counts{};
    navItem(&h, if (p == .item) .movies else p, .movies, "Movies", c.needs_movies);
    navItem(&h, p, .series, "Series", c.needs_series);
    h.raw("<div class=\"navgroup\">Activity</div>");
    navItem(&h, p, .queue, "Queue", c.queued + c.running);
    navItem(&h, p, .history, "History", 0);
    navItem(&h, p, .workers, "Workers", 0);
    h.raw("<div class=\"navgroup\">Settings</div>");
    navItem(&h, p, .connections, "Connections", 0);
    navItem(&h, p, .profiles, "Profiles", 0);
    navItem(&h, p, .general, "General", 0);
    navItem(&h, p, .security, "Security", 0);
    h.raw("</nav>");
    // The live stream: re-renders #main on server-side changes. Closed by Datastar while the tab is hidden.
    h.f("<div id=\"live\" data-init=\"@get('/stream{s}?{s}')\"></div>", .{ pagePath(p), query });
    h.raw(main_html);
    h.raw("</body></html>");
    return h.buf.items;
}

fn navItem(h: *H, cur: Page, p: Page, label: []const u8, badge: i64) void {
    h.f("<a href=\"{s}\" class=\"{s}\">{s}", .{ pagePath(p), if (cur == p) "active" else "", label });
    if (badge > 0) h.f("<span class=\"badge\">{d}</span>", .{badge});
    h.raw("</a>");
}

fn ago(h: *H, t: i64) void {
    if (t == 0) return h.raw("-");
    const d = sys.nowSec() - t;
    if (d < 60) return h.f("{d}s ago", .{d});
    if (d < 3600) return h.f("{d}m ago", .{@divTrunc(d, 60)});
    if (d < 86400) return h.f("{d}h ago", .{@divTrunc(d, 3600)});
    h.f("{d}d ago", .{@divTrunc(d, 86400)});
}

fn statusPill(h: *H, s: []const u8) void {
    const label = if (std.mem.eql(u8, s, "ok"))
        "OK"
    else if (std.mem.eql(u8, s, "needs"))
        "Needs tracks"
    else if (std.mem.eql(u8, s, "probe") or std.mem.eql(u8, s, "probing"))
        "Scanning"
    else if (std.mem.eql(u8, s, "queued"))
        "Queued"
    else if (std.mem.eql(u8, s, "processing"))
        "Processing"
    else if (std.mem.eql(u8, s, "skipped"))
        "Unsupported"
    else if (std.mem.eql(u8, s, "error"))
        "Error"
    else
        s;
    h.f("<span class=\"pill {s}\">{s}</span>", .{ s, label });
}

fn post(h: *H, url: []const u8, label: []const u8, class: []const u8, confirm: ?[]const u8) void {
    h.f("<button class=\"{s}\" data-on:click=\"", .{class});
    if (confirm) |c| {
        h.raw("confirm('");
        h.esc(c);
        h.raw("') &amp;&amp; ");
    }
    h.f("@post('{s}')\">{s}</button>", .{ url, label });
}

// ------------------------------------------------------------------ pages

pub const Params = struct {
    filter: store_mod.Store.MediaFilter = .all,
    search: []const u8 = "",
    page: i64 = 0,
    edit: i64 = -1,
    inst: i64 = 0,
    item: i64 = 0,
    server: i64 = -1,
    msg: []const u8 = "",
};

/// origin: scheme://host[:port] the browser used for this page.
pub fn render(a: A, app: *App, p: Page, q: Params, origin: []const u8) ![]u8 {
    var h = H{ .a = a };
    h.f("<main id=\"main\" class=\"page-{s}\">", .{@tagName(p)});
    switch (p) {
        .movies => try groupsPage(&h, app, q, .movies),
        .series => try groupsPage(&h, app, q, .series),
        .item => try itemPage(&h, app, q),
        .queue => try queue(&h, app),
        .history => try historyPage(&h, app),
        .workers => try workers(&h, app, origin),
        .connections => try connections(&h, app, q, origin),
        .profiles => try profiles(&h, app, q),
        .general => try general(&h, app),
        .security => try security(&h, app, q, origin),
    }
    h.raw("</main>");
    return h.buf.items;
}

const page_size = 100;

fn filterLink(h: *H, p: Page, cur: Params, f: store_mod.Store.MediaFilter, label: []const u8, n: i64) void {
    h.f("<a class=\"{s}\" href=\"{s}?f={s}&amp;q=", .{ if (f == cur.filter) "on" else "", pagePath(p), @tagName(f) });
    h.esc(cur.search);
    h.f("\">{s} <b>{d}</b></a>", .{ label, n });
}

/// Summary pill for a movie/series: the most actionable state wins.
fn groupPill(h: *H, g: store_mod.Store.Group) void {
    if (g.busy > 0) return h.f("<span class=\"pill processing\">{d} in progress</span>", .{g.busy});
    if (g.needs > 0) return h.f("<span class=\"pill needs\">{d} need{s} tracks</span>", .{ g.needs, if (g.needs == 1) "s" else "" });
    if (g.errors > 0) return h.f("<span class=\"pill error\">{d} error{s}</span>", .{ g.errors, if (g.errors == 1) "" else "s" });
    if (g.ok == g.files) return h.raw("<span class=\"pill ok\">OK</span>");
    if (g.skipped > 0) return h.f("<span class=\"pill skipped\">{d} unsupported</span>", .{g.skipped});
    h.raw("<span class=\"pill\">-</span>");
}

fn groupsPage(h: *H, app: *App, q: Params, p: Page) !void {
    const a = h.a;
    const kind: []const u8 = if (p == .series) "sonarr" else "radarr";
    h.f("<div class=\"toolbar\"><h1>{s}</h1><div class=\"filters\">", .{pageTitle(p)});
    const filters = [_]struct { f: store_mod.Store.MediaFilter, l: []const u8 }{
        .{ .f = .all, .l = "All" },         .{ .f = .needs, .l = "Needs tracks" }, .{ .f = .queued, .l = "In progress" },
        .{ .f = .ok, .l = "OK" },           .{ .f = .skipped, .l = "Unsupported" },    .{ .f = .@"error", .l = "Errors" },
    };
    for (filters) |x| filterLink(h, p, q, x.f, x.l, try app.store.groupCount(a, kind, x.f, q.search));
    h.f("</div><form class=\"search\" method=\"get\" action=\"{s}\">", .{pagePath(p)});
    h.f("<input type=\"hidden\" name=\"f\" value=\"{s}\">", .{@tagName(q.filter)});
    h.wrap("<input type=\"search\" name=\"q\" placeholder=\"Search\" value=\"", q.search, "\"></form>");
    if (q.filter == .needs) post(h, "/act/library/process-all", "Process all", "primary", "Queue every file that needs tracks (movies and series)?");
    h.raw("</div>");

    const total = try app.store.groupCount(a, kind, q.filter, q.search);
    if (total == 0) {
        h.raw("<div class=\"empty\">Nothing here. Connect Sonarr/Radarr under <a href=\"/settings/connections\">Settings &rsaquo; Connections</a> and run a backfill, or pick another filter.</div>");
        return;
    }
    const rows = try app.store.groups(a, kind, q.filter, q.search, q.page * page_size, page_size);
    const insts = try app.store.instances(a);
    const multi = blk: {
        var n: usize = 0;
        for (insts) |i| {
            if (std.mem.eql(u8, i.kind, kind)) n += 1;
        }
        break :blk n > 1;
    };
    h.f("<table class=\"grid\"><thead><tr><th>{s}</th>{s}<th>{s}</th><th>Status</th><th>Plan</th><th></th></tr></thead><tbody>", .{ if (p == .series) "Series" else "Movie", if (multi) "<th>Source</th>" else "", if (p == .series) "Files" else "Audio" });
    for (rows) |g| {
        h.f("<tr><td class=\"title\"><a href=\"/library/item?i={d}&amp;item={d}\">", .{ g.instance_id, g.item_id });
        h.esc(g.title);
        h.raw("</a></td>");
        if (multi) {
            h.raw("<td>");
            for (insts) |i| if (i.id == g.instance_id) h.esc(i.name);
            h.raw("</td>");
        }
        if (g.files == 1) h.wrap("<td class=\"audio\">", g.audio, "</td>") else h.f("<td class=\"audio\">{d} files</td>", .{g.files});
        h.raw("<td>");
        groupPill(h, g);
        h.raw("</td><td class=\"note\">");
        if (g.files == 1 and g.plan.len > 0) h.wrap("<div class=\"plan\">", g.plan, "</div>");
        h.raw("</td><td class=\"actions\">");
        var buf: [96]u8 = undefined;
        if (g.needs > 0) {
            const label = if (g.needs == 1) "Process" else try std.fmt.allocPrint(a, "Process {d}", .{g.needs});
            post(h, try std.fmt.bufPrint(&buf, "/act/group/{d}/{d}/process", .{ g.instance_id, g.item_id }), label, "", null);
        }
        h.raw("</td></tr>");
    }
    h.raw("</tbody></table>");
    pager(h, p, q, total);
}

fn pager(h: *H, p: Page, q: Params, total: i64) void {
    if (total <= page_size) return;
    h.raw("<div class=\"pager\">");
    const pages = @divTrunc(total + page_size - 1, page_size);
    var i: i64 = 0;
    while (i < pages) : (i += 1) {
        h.f("<a class=\"{s}\" href=\"{s}?f={s}&amp;p={d}&amp;q=", .{ if (i == q.page) "on" else "", pagePath(p), @tagName(q.filter), i });
        h.esc(q.search);
        h.f("\">{d}</a>", .{i + 1});
    }
    h.raw("</div>");
}

/// Strip the series/movie prefix from a file title ("Severance - S02E04" -> "S02E04").
fn shortTitle(full: []const u8, item: []const u8) []const u8 {
    if (std.mem.startsWith(u8, full, item) and full.len > item.len + 3 and std.mem.startsWith(u8, full[item.len..], " - ")) return full[item.len + 3 ..];
    return full;
}

fn itemPage(h: *H, app: *App, q: Params) !void {
    const a = h.a;
    const inst = (try app.store.instance(a, q.inst)) orelse return h.raw("<div class=\"empty\">Unknown item.</div>");
    const title = try app.store.itemTitle(a, q.inst, q.item);
    const files = try app.store.itemFiles(a, q.inst, q.item);
    const back: Page = if (inst.isSonarr()) .series else .movies;
    h.f("<div class=\"toolbar\"><a class=\"btn ghost\" href=\"{s}\">&larr; {s}</a><h1>", .{ pagePath(back), pageTitle(back) });
    h.esc(title);
    h.wrap("</h1><span class=\"pill\">", inst.name, "</span>");
    var needs: usize = 0;
    for (files) |m| {
        if (std.mem.eql(u8, m.status, "needs")) needs += 1;
    }
    if (needs > 0) {
        var buf: [96]u8 = undefined;
        const label = if (needs == 1) "Process" else try std.fmt.allocPrint(a, "Process {d}", .{needs});
        post(h, try std.fmt.bufPrint(&buf, "/act/group/{d}/{d}/process", .{ q.inst, q.item }), label, "primary", null);
    }
    h.raw("</div>");
    if (files.len == 0) return h.raw("<div class=\"empty\">No files known for this item.</div>");
    const has_servers = (try app.store.servers(a)).len > 0;
    if (!inst.isSonarr()) {
        h.raw("<table class=\"grid\"><thead><tr><th>File</th><th>Audio</th><th>Status</th><th>Notes</th><th></th></tr></thead><tbody>");
        for (files) |m| try fileRow(h, m, shortTitle(m.title, title), false, has_servers);
        h.raw("</tbody></table>");
        return;
    }
    // Seasons, newest first (files are sorted season DESC, episode ASC). Specials (season 0) last.
    var i: usize = 0;
    var first = true;
    while (i < files.len) {
        const season = files[i].season;
        var j = i;
        var n_needs: usize = 0;
        var n_busy: usize = 0;
        var n_ok: usize = 0;
        while (j < files.len and files[j].season == season) : (j += 1) {
            const st = files[j].status;
            if (std.mem.eql(u8, st, "needs")) n_needs += 1;
            if (std.mem.eql(u8, st, "queued") or std.mem.eql(u8, st, "processing") or std.mem.eql(u8, st, "probe") or std.mem.eql(u8, st, "probing")) n_busy += 1;
            if (std.mem.eql(u8, st, "ok") or std.mem.eql(u8, st, "done")) n_ok += 1;
        }
        const eps = files[i..j];
        // Open seasons that need attention; otherwise only the newest.
        const open = n_needs > 0 or n_busy > 0 or first;
        first = false;
        h.f("<details class=\"season\"{s}><summary><span class=\"chev\"></span><h2>", .{if (open) " open" else ""});
        if (season < 0) h.raw("Other files") else if (season == 0) h.raw("Specials") else h.f("Season {d}", .{season});
        h.f("</h2><span class=\"count\">{d} episode{s}</span>", .{ eps.len, if (eps.len == 1) "" else "s" });
        if (n_busy > 0) h.f("<span class=\"pill processing\">{d} in progress</span>", .{n_busy});
        if (n_needs > 0) h.f("<span class=\"pill needs\">{d} need{s} tracks</span>", .{ n_needs, if (n_needs == 1) "s" else "" });
        if (n_ok == eps.len) h.raw("<span class=\"pill ok\">OK</span>");
        if (n_needs > 0 and season >= 0) {
            var buf: [112]u8 = undefined;
            h.raw("<span class=\"grow\"></span>");
            post(h, try std.fmt.bufPrint(&buf, "/act/group/{d}/{d}/season/{d}/process", .{ q.inst, q.item, season }), "Process season", "", null);
        }
        h.raw("</summary><table class=\"grid episodes\"><thead><tr><th class=\"num\">#</th><th>Title</th><th>Audio</th><th>Status</th><th>Notes</th><th></th></tr></thead><tbody>");
        for (eps) |m| try fileRow(h, m, if (m.ep_title.len > 0) m.ep_title else shortTitle(m.title, title), true, has_servers);
        h.raw("</tbody></table></details>");
        i = j;
    }
}

fn fileRow(h: *H, m: store_mod.Media, label: []const u8, episode: bool, has_servers: bool) !void {
    h.raw("<tr>");
    if (episode) h.wrap("<td class=\"num\">", m.ep_label, "</td>");
    h.wrap("<td class=\"title\" title=\"", m.path, "\">");
    h.esc(label);
    h.wrap("</td><td class=\"audio\">", m.audio, "</td><td>");
    statusPill(h, m.status);
    h.raw("</td><td class=\"note\">");
    if (m.plan.len > 0) h.wrap("<div class=\"plan\">", m.plan, "</div>");
    if (m.note.len > 0) h.wrap("<div>", m.note, "</div>");
    h.raw("</td><td class=\"actions\">");
    var buf: [64]u8 = undefined;
    if (std.mem.eql(u8, m.status, "needs") or std.mem.eql(u8, m.status, "error")) post(h, try std.fmt.bufPrint(&buf, "/act/media/{d}/process", .{m.id}), "Process", "", null);
    if (!std.mem.eql(u8, m.status, "processing") and !std.mem.eql(u8, m.status, "queued")) post(h, try std.fmt.bufPrint(&buf, "/act/media/{d}/rescan", .{m.id}), "Rescan", "ghost", null);
    if (std.mem.eql(u8, m.status, "ok") and has_servers) post(h, try std.fmt.bufPrint(&buf, "/act/media/{d}/notify", .{m.id}), "Refresh media servers", "ghost", null);
    h.raw("</td></tr>");
}

fn queue(h: *H, app: *App) !void {
    const a = h.a;
    const jobs = try app.store.activeJobs(a);
    h.raw("<div class=\"toolbar\"><h1>Queue</h1></div>");
    if (jobs.len == 0) {
        h.raw("<div class=\"empty\">Queue is empty. Nothing to do, nothing running: Mixarr is idle and uses no CPU.</div>");
        return;
    }
    h.raw("<table class=\"grid\"><thead><tr><th>Title</th><th>State</th><th>Worker</th><th class=\"w30\">Progress</th><th></th></tr></thead><tbody>");
    for (jobs) |j| {
        h.wrap("<tr><td class=\"title\">", j.title, "</td><td>");
        if (app.runner.progressOf(j.id)) |run| {
            h.f("<span class=\"pill processing\">{s}</span>", .{@tagName(run.phase)});
        } else statusPill(h, j.state);
        h.wrap("</td><td>", j.worker, "</td><td>");
        const pct = @as(f64, @floatFromInt(j.progress)) / 10.0;
        h.f("<div class=\"bar\"><span style=\"width:{d:.1}%\"></span></div><small>{d:.1}%</small>", .{ pct, pct });
        h.raw("</td><td class=\"actions\">");
        var buf: [64]u8 = undefined;
        post(h, try std.fmt.bufPrint(&buf, "/act/job/{d}/cancel", .{j.id}), "Cancel", "ghost", null);
        h.raw("</td></tr>");
    }
    h.raw("</tbody></table>");
}

fn historyPage(h: *H, app: *App) !void {
    const jobs = try app.store.history(h.a, 200);
    h.raw("<div class=\"toolbar\"><h1>History</h1></div>");
    if (jobs.len == 0) return h.raw("<div class=\"empty\">No finished jobs yet.</div>");
    h.raw("<table class=\"grid\"><thead><tr><th>Title</th><th>Result</th><th>Worker</th><th>Finished</th><th>Details</th><th></th></tr></thead><tbody>");
    for (jobs) |j| {
        h.wrap("<tr><td class=\"title\">", j.title, "</td><td>");
        h.f("<span class=\"pill {s}\">{s}</span>", .{ j.state, j.state });
        h.wrap("</td><td>", j.worker, "</td><td>");
        ago(h, j.finished);
        h.wrap("</td><td class=\"note\">", j.err, "</td><td class=\"actions\">");
        var buf: [64]u8 = undefined;
        if (!std.mem.eql(u8, j.state, "done")) post(h, try std.fmt.bufPrint(&buf, "/act/job/{d}/retry", .{j.id}), "Retry", "ghost", null);
        h.raw("</td></tr>");
    }
    h.raw("</tbody></table>");
}

fn hostOnly(origin: []const u8) []const u8 {
    const host = if (std.mem.indexOf(u8, origin, "://")) |i| origin[i + 3 ..] else origin;
    return if (std.mem.lastIndexOfScalar(u8, host, ':')) |i| host[0..i] else host;
}

fn workers(h: *H, app: *App, host: []const u8) !void {
    const a = h.a;
    h.raw("<div class=\"toolbar\"><h1>Workers</h1></div><table class=\"grid\"><thead><tr><th>Name</th><th>Connected</th><th>Status</th><th>Jobs done</th></tr></thead><tbody>");
    const slots = try app.store.settingInt(a, "local_slots", 1);
    h.f("<tr><td class=\"title\">local (this server)</td><td>-</td><td>{d} of {d} slot(s) busy</td><td>-</td></tr>", .{ app.runner.local_running, slots });
    for (app.runner.remotes.items) |r| {
        if (!r.ready) continue;
        h.wrap("<tr><td class=\"title\">", r.name, "</td><td>");
        ago(h, r.connected_at);
        h.raw("</td><td>");
        if (r.run) |run| h.wrap("<span class=\"pill processing\">busy</span> ", run.media.title, "") else if (r.draining) h.raw("<span class=\"pill queued\">stopping</span>") else h.raw("<span class=\"pill ok\">idle</span>");
        h.f("</td><td>{d}</td></tr>", .{r.done_jobs});
    }
    h.raw("</tbody></table>");
    const token = try app.store.secret(a, "worker_token");
    h.raw("<section class=\"card\"><h2>Add a remote worker</h2><p>Workers dial in to this server and only ever receive the audio track to encode, so they need no access to your media share. Each slot is one parallel job.</p><pre>docker run -d --name mixarr-worker --restart unless-stopped \\\n  -e MIXARR_CONTROLLER=");
    if (app.worker_addr.len > 0) h.esc(app.worker_addr) else {
        h.esc(hostOnly(host));
        h.f(":{d}", .{app.worker_port});
    }
    h.f(" \\\n  -e MIXARR_TOKEN={s} \\\n  -e MIXARR_SLOTS=2 \\\n  mixarr worker</pre></section>", .{token});
}

fn connections(h: *H, app: *App, q: Params, host: []const u8) !void {
    const a = h.a;
    const insts = try app.store.instances(a);
    const profs = try app.store.profiles(a);
    const key = try app.store.secret(a, "api_key");
    h.raw("<div class=\"toolbar\"><h1>Connections</h1>");
    if (q.edit < 0 and q.server < 0) h.raw("<a class=\"btn primary\" href=\"/settings/connections?edit=0\">Add Sonarr / Radarr</a><a class=\"btn\" href=\"/settings/connections?server=0\">Add media server</a>");
    h.raw("</div>");
    if (profs.len == 0) h.raw("<div class=\"warn\">Create a <a href=\"/settings/profiles\">profile</a> first: it tells Mixarr what your devices can play.</div>");
    if (q.edit >= 0) try connectionForm(h, app, q.edit, profs);
    if (insts.len == 0 and q.edit < 0) h.raw("<div class=\"empty\">No Sonarr or Radarr connected yet.</div>");
    for (insts) |i| {
        h.raw("<section class=\"card\"><div class=\"cardhead\"><h2>");
        h.esc(i.name);
        h.wrap("</h2><span class=\"pill\">", i.kind, "</span>");
        if (!i.auto) h.raw("<span class=\"pill skipped\">manual</span>");
        h.raw("<div class=\"spacer\"></div>");
        var buf: [96]u8 = undefined;
        post(h, try std.fmt.bufPrint(&buf, "/act/instance/{d}/test", .{i.id}), "Test", "ghost", null);
        post(h, try std.fmt.bufPrint(&buf, "/act/instance/{d}/backfill", .{i.id}), "Backfill library", "", null);
        h.f("<a class=\"btn ghost\" href=\"/settings/connections?edit={d}\">Edit</a>", .{i.id});
        post(h, try std.fmt.bufPrint(&buf, "/act/instance/{d}/delete", .{i.id}), "Delete", "danger", "Remove this connection and forget its files?");
        h.raw("</div><dl>");
        h.wrap("<dt>URL</dt><dd>", i.url, "</dd>");
        for (profs) |p| if (p.id == i.profile_id) h.wrap("<dt>Profile</dt><dd>", p.name, "</dd>");
        if (i.remote_prefix.len > 0) {
            h.wrap("<dt>Path mapping</dt><dd><code>", i.remote_prefix, "</code> &rarr; ");
            h.wrap("<code>", i.local_prefix, "</code></dd>");
        }
        h.raw("<dt>Webhook URL</dt><dd><code class=\"copy\">");
        if (app.webhook_base.len > 0) h.esc(app.webhook_base) else h.esc(host);
        h.f("/hook/{d}?token={s}</code><br><small>In {s}: Settings &rsaquo; Connect &rsaquo; + &rsaquo; Webhook, method POST, triggers <i>On Import</i>, <i>On Upgrade</i>, <i>On Rename</i> and <i>On File Delete</i>.</small></dd>", .{ i.id, key, if (i.isSonarr()) "Sonarr" else "Radarr" });
        if (app.instStatus(i.id)) |s| h.wrap("<dt>Status</dt><dd>", s, "</dd>");
        h.raw("</dl></section>");
    }
    try mediaServers(h, app, q);
}

fn mediaServers(h: *H, app: *App, q: Params) !void {
    const a = h.a;
    const list = try app.store.servers(a);
    h.raw("<h1 class=\"sub\">Media servers</h1><p class=\"hint\">After a file got its new track, Mixarr asks these servers to rescan exactly that file, so the track shows up right away.</p>");
    if (q.server >= 0) try serverForm(h, app, q.server);
    if (list.len == 0 and q.server < 0) h.raw("<div class=\"empty\">No Emby, Jellyfin or Plex configured.</div>");
    for (list) |s| {
        h.raw("<section class=\"card\"><div class=\"cardhead\"><h2>");
        h.esc(s.name);
        h.wrap("</h2><span class=\"pill\">", s.kind, "</span><div class=\"spacer\"></div>");
        var buf: [64]u8 = undefined;
        post(h, try std.fmt.bufPrint(&buf, "/act/server/{d}/test", .{s.id}), "Test", "ghost", null);
        h.f("<a class=\"btn ghost\" href=\"/settings/connections?server={d}\">Edit</a>", .{s.id});
        post(h, try std.fmt.bufPrint(&buf, "/act/server/{d}/delete", .{s.id}), "Delete", "danger", "Remove this media server?");
        h.raw("</div><dl>");
        h.wrap("<dt>URL</dt><dd>", s.url, "</dd>");
        if (s.path_map.len > 0) h.wrap("<dt>Path mapping</dt><dd><pre class=\"map\">", s.path_map, "</pre></dd>");
        if (app.serverStatus(s.id)) |st| h.wrap("<dt>Status</dt><dd>", st, "</dd>");
        h.raw("</dl></section>");
    }
}

fn serverForm(h: *H, app: *App, id: i64) !void {
    const a = h.a;
    const s: store_mod.Store.Server = if (id > 0) (try app.store.server(a, id)) orelse return else .{ .id = 0, .kind = "emby", .name = "", .url = "http://", .token = "", .path_map = "" };
    h.f("<section class=\"card\"><h2>{s}</h2><form method=\"post\" action=\"/settings/servers/save\" class=\"form\">", .{if (id > 0) "Edit media server" else "Add media server"});
    h.f("<input type=\"hidden\" name=\"id\" value=\"{d}\">", .{s.id});
    h.raw("<label>Type<select name=\"kind\">");
    for (mserver.kinds) |k| h.f("<option value=\"{s}\"{s}>{s}</option>", .{ k, if (std.mem.eql(u8, k, s.kind)) " selected" else "", k });
    h.raw("</select></label>");
    h.wrap("<label>Name<input name=\"name\" required value=\"", s.name, "\" placeholder=\"Emby\"></label>");
    h.wrap("<label>URL<input name=\"url\" required value=\"", s.url, "\" placeholder=\"http://emby:8096\"></label>");
    h.wrap("<label>API key / token<input name=\"token\" required value=\"", s.token, "\"><small>Emby/Jellyfin: Dashboard &rsaquo; API Keys. Plex: your X-Plex-Token.</small></label>");
    h.wrap("<label>Path mapping<textarea name=\"path_map\" rows=\"4\" placeholder=\"/movies=/data/movies&#10;/tv=/data/series\">", s.path_map, "</textarea><small>One <code>path in Mixarr=path on the server</code> per line. Leave empty if both see the same paths.</small></label>");
    h.raw("<div class=\"formactions\"><button class=\"primary\" type=\"submit\">Save</button><a class=\"btn ghost\" href=\"/settings/connections\">Cancel</a></div></form></section>");
}

fn connectionForm(h: *H, app: *App, id: i64, profs: []const media.Profile) !void {
    const a = h.a;
    const i: store_mod.Instance = if (id > 0) (try app.store.instance(a, id)) orelse return else .{
        .id = 0, .kind = "radarr", .name = "", .url = "http://", .api_key = "", .remote_prefix = "", .local_prefix = "", .profile_id = 0, .auto = true,
    };
    h.f("<section class=\"card\"><h2>{s}</h2><form method=\"post\" action=\"/settings/connections/save\" class=\"form\">", .{if (id > 0) "Edit connection" else "Add connection"});
    h.f("<input type=\"hidden\" name=\"id\" value=\"{d}\">", .{i.id});
    h.raw("<label>Type<select name=\"kind\">");
    for ([_][]const u8{ "radarr", "sonarr" }) |k| h.f("<option value=\"{s}\"{s}>{s}</option>", .{ k, if (std.mem.eql(u8, k, i.kind)) " selected" else "", k });
    h.raw("</select></label>");
    h.wrap("<label>Name<input name=\"name\" required value=\"", i.name, "\" placeholder=\"Radarr\"></label>");
    h.wrap("<label>URL<input name=\"url\" required value=\"", i.url, "\" placeholder=\"http://radarr:7878\"></label>");
    h.wrap("<label>API key<input name=\"api_key\" required value=\"", i.api_key, "\"><small>Settings &rsaquo; General in Sonarr/Radarr</small></label>");
    h.wrap("<label>Path as Sonarr/Radarr sees it<input name=\"remote_prefix\" value=\"", i.remote_prefix, "\" placeholder=\"/movies\"></label>");
    h.wrap("<label>Same path inside Mixarr<input name=\"local_prefix\" value=\"", i.local_prefix, "\" placeholder=\"/media/lib/movies\"></label>");
    h.raw("<label>Profile<select name=\"profile_id\">");
    for (profs) |p| {
        h.f("<option value=\"{d}\"{s}>", .{ p.id, if (p.id == i.profile_id) " selected" else "" });
        h.esc(p.name);
        h.raw("</option>");
    }
    h.f("</select></label><label class=\"check\"><input type=\"checkbox\" name=\"auto\"{s}> Process automatically</label>", .{if (i.auto) " checked" else ""});
    h.raw("<div class=\"formactions\"><button class=\"primary\" type=\"submit\">Save</button><a class=\"btn ghost\" href=\"/settings/connections\">Cancel</a></div></form></section>");
}

fn profiles(h: *H, app: *App, q: Params) !void {
    const a = h.a;
    const profs = try app.store.profiles(a);
    h.raw("<div class=\"toolbar\"><h1>Profiles</h1><form method=\"post\" action=\"/settings/profiles/preset\" class=\"inline\"><select name=\"preset\">");
    for (media.presets) |p| {
        h.f("<option value=\"{s}\">", .{p.key});
        h.esc(p.profile.name);
        h.raw("</option>");
    }
    h.raw("</select><button class=\"primary\" type=\"submit\">Add from preset</button></form></div>");
    h.raw("<p class=\"hint\">A profile describes what the player can decode natively. Mixarr makes sure every language in a file has at least one track the profile plays; if not, it adds one encoded from the best source track. Commentary tracks are ignored. Presets are approximations of the TVs' built-in players: adjust to what your device actually does.</p>");
    if (profs.len == 0) h.raw("<div class=\"empty\">No profiles yet. Pick your TV above.</div>");
    for (profs) |p| {
        if (q.edit == p.id) {
            try profileForm(h, p);
            continue;
        }
        h.raw("<section class=\"card\"><div class=\"cardhead\"><h2>");
        h.esc(p.name);
        h.raw("</h2><div class=\"spacer\"></div>");
        h.f("<a class=\"btn ghost\" href=\"/settings/profiles?edit={d}\">Edit</a>", .{p.id});
        var buf: [64]u8 = undefined;
        post(h, try std.fmt.bufPrint(&buf, "/act/profile/{d}/delete", .{p.id}), "Delete", "danger", "Delete this profile?");
        h.raw("</div><dl>");
        h.wrap("<dt>Plays</dt><dd>", p.playable, "");
        h.f(" up to {d} channels</dd>", .{p.max_channels});
        var lb: [16]u8 = undefined;
        h.f("<dt>Adds</dt><dd>{s} {s} at {d} kbps", .{ media.codecLabel(p.target_codec, ""), media.layoutLabel(&lb, @min(p.max_channels, @as(u32, if (std.mem.eql(u8, p.target_codec, "ac3")) 6 else 8))), p.target_bitrate });
        if (p.ensure_stereo) h.f(", plus AAC stereo at {d} kbps", .{p.stereo_bitrate});
        h.f("</dd><dt>Placement</dt><dd>{s}{s}</dd></dl></section>", .{ if (p.place_first) "first" else "after the existing tracks", if (p.make_default) ", marked default" else "" });
    }
}

fn profileForm(h: *H, p: media.Profile) !void {
    h.raw("<section class=\"card\"><h2>Edit profile</h2><form method=\"post\" action=\"/settings/profiles/save\" class=\"form\">");
    h.f("<input type=\"hidden\" name=\"id\" value=\"{d}\">", .{p.id});
    h.wrap("<label>Name<input name=\"name\" required value=\"", p.name, "\"></label>");
    h.wrap("<label>Codecs the device plays<input name=\"playable\" value=\"", p.playable, "\"><small>ffprobe names: aac, ac3, eac3, dts, truehd, flac, opus, mp3, pcm, alac, vorbis</small></label>");
    h.f("<label>Max channels<input type=\"number\" name=\"max_channels\" min=\"1\" max=\"8\" value=\"{d}\"><small>6 = 5.1, 8 = 7.1</small></label>", .{p.max_channels});
    h.raw("<label>Add tracks as<select name=\"target_codec\">");
    for ([_][2][]const u8{ .{ "ac3", "AC3 (Dolby Digital), max 5.1" }, .{ "eac3", "E-AC3 (Dolby Digital Plus)" }, .{ "aac", "AAC" } }) |c| h.f("<option value=\"{s}\"{s}>{s}</option>", .{ c[0], if (std.mem.eql(u8, c[0], p.target_codec)) " selected" else "", c[1] });
    h.raw("</select></label>");
    h.f("<label>Bitrate (kbps, multichannel)<input type=\"number\" name=\"target_bitrate\" min=\"64\" max=\"1536\" value=\"{d}\"></label>", .{p.target_bitrate});
    h.f("<label class=\"check\"><input type=\"checkbox\" name=\"ensure_stereo\"{s}> Also ensure an AAC stereo track</label>", .{if (p.ensure_stereo) " checked" else ""});
    h.f("<label>Stereo bitrate (kbps)<input type=\"number\" name=\"stereo_bitrate\" min=\"64\" max=\"512\" value=\"{d}\"></label>", .{p.stereo_bitrate});
    h.f("<label class=\"check\"><input type=\"checkbox\" name=\"place_first\"{s}> Put added tracks first (for players that ignore the default flag)</label>", .{if (p.place_first) " checked" else ""});
    h.f("<label class=\"check\"><input type=\"checkbox\" name=\"make_default\"{s}> Mark the added track as default</label>", .{if (p.make_default) " checked" else ""});
    h.raw("<div class=\"formactions\"><button class=\"primary\" type=\"submit\">Save</button><a class=\"btn ghost\" href=\"/settings/profiles\">Cancel</a></div></form></section>");
}

fn general(h: *H, app: *App) !void {
    const a = h.a;
    const slots = try app.store.settingInt(a, "local_slots", 1);
    h.raw("<div class=\"toolbar\"><h1>General</h1></div><section class=\"card\"><form method=\"post\" action=\"/settings/general/save\" class=\"form\">");
    h.f("<label>Local job slots<input type=\"number\" name=\"local_slots\" min=\"0\" max=\"16\" value=\"{d}\"><small>Parallel jobs on this server. 0 = only remote workers. Remote workers are always preferred when idle.</small></label>", .{slots});
    h.raw("<div class=\"formactions\"><button class=\"primary\" type=\"submit\">Save</button></div></form></section>");
    h.raw("<section class=\"card\"><h2>Secrets</h2><dl>");
    h.wrap("<dt>Webhook token</dt><dd><code>", try app.store.secret(a, "api_key"), "</code></dd>");
    h.wrap("<dt>Worker token</dt><dd><code>", try app.store.secret(a, "worker_token"), "</code></dd>");
    h.raw("</dl></section>");
}

// ---------------------------------------------------------------- authentication

fn settingOr(app: *App, a: A, key: []const u8) []const u8 {
    return (app.store.setting(a, key) catch null) orelse "";
}

/// Standalone sign-in page (no navigation, no live stream).
pub fn loginPage(a: A, err: []const u8, next: []const u8, password: bool, user: []const u8, oidc_name: []const u8) ![]u8 {
    var h = H{ .a = a };
    h.raw("<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">");
    h.f("<title>Sign in - Mixarr</title><link rel=\"stylesheet\" href=\"/static/app.css?v={x}\"></head><body class=\"login\">", .{css_ver});
    h.raw("<main class=\"login\"><section class=\"card\"><h1>Mixarr</h1>");
    if (err.len > 0) h.wrap("<p class=\"err\">", err, "</p>");
    if (oidc_name.len > 0) {
        h.raw("<a class=\"btn primary sso\" href=\"/auth/oidc?next=");
        h.esc(try @import("auth.zig").urlEncode(a, next));
        h.wrap("\">Sign in with ", oidc_name, "</a>");
    }
    if (password) {
        if (oidc_name.len > 0) h.raw("<p class=\"or\">or</p>");
        h.raw("<form method=\"post\" action=\"/login\" class=\"form\">");
        h.wrap("<input type=\"hidden\" name=\"next\" value=\"", next, "\">");
        h.wrap("<label>User<input name=\"user\" autocomplete=\"username\" required value=\"", user, "\"></label>");
        h.raw("<label>Password<input type=\"password\" name=\"password\" autocomplete=\"current-password\" required autofocus></label>");
        h.raw("<div class=\"formactions\"><button class=\"primary\" type=\"submit\">Sign in</button></div></form>");
    }
    h.raw("</section></main></body></html>");
    return h.buf.items;
}

fn security(h: *H, app: *App, q: Params, host: []const u8) !void {
    const a = h.a;
    h.raw("<div class=\"toolbar\"><h1>Security</h1></div>");
    const msg: []const u8 = if (std.mem.eql(u8, q.msg, "saved")) "Saved." else if (std.mem.eql(u8, q.msg, "pwchanged")) "Password changed. Other password sessions were signed out." else if (std.mem.eql(u8, q.msg, "pwshort")) "Not changed: the password must be at least 8 characters." else if (std.mem.eql(u8, q.msg, "pwmismatch")) "Not changed: the passwords do not match." else if (std.mem.eql(u8, q.msg, "pwstays")) "Password login stays on until single sign-on is set up." else "";
    if (msg.len > 0) h.wrap("<p class=\"warn\">", msg, "</p>");

    const public_url = settingOr(app, a, "public_url");
    const base = if (public_url.len > 0) public_url else host;
    const pw_on = !std.mem.eql(u8, settingOr(app, a, "auth_password_login"), "0");

    h.raw("<form method=\"post\" action=\"/settings/security/save\">");
    h.raw("<section class=\"card form\"><h2>Password</h2>");
    h.wrap("<label>User<input name=\"auth_user\" autocomplete=\"username\" value=\"", settingOr(app, a, "auth_user"), "\"></label>");
    h.raw("<label>New password<input type=\"password\" name=\"password\" autocomplete=\"new-password\" minlength=\"8\"><small>Leave empty to keep the current password. Forgot it? Run <code>mixarr reset-password</code> in the container.</small></label>");
    h.raw("<label>Repeat new password<input type=\"password\" name=\"password2\" autocomplete=\"new-password\"></label>");
    h.f("<label class=\"check\"><input type=\"checkbox\" name=\"password_login\" value=\"1\"{s}> Allow password login<small>Can only be turned off once single sign-on is set up.</small></label>", .{if (pw_on) " checked" else ""});
    h.raw("</section>");

    h.raw("<section class=\"card form\"><h2>Single sign-on (OpenID Connect)</h2>");
    h.raw("<p>Works with Authentik, Authelia, Keycloak, Pocket ID, Zitadel and other OpenID Connect providers. Create a confidential OAuth2/OpenID client there with this redirect URI:</p>");
    h.wrap("<p><code>", base, "/auth/callback</code></p>");
    h.wrap("<label>Public URL<input name=\"public_url\" placeholder=\"https://mixarr.example.com\" value=\"", public_url, "\"><small>The address you open Mixarr at. Needed when it runs behind a reverse proxy; otherwise taken from the request.</small></label>");
    h.wrap("<label>Issuer URL<input name=\"oidc_issuer\" placeholder=\"https://auth.example.com/application/o/mixarr/\" value=\"", settingOr(app, a, "oidc_issuer"), "\"><small>For Authentik: the OpenID Configuration Issuer shown on the provider.</small></label>");
    h.wrap("<label>Client ID<input name=\"oidc_client_id\" value=\"", settingOr(app, a, "oidc_client_id"), "\"></label>");
    const has_secret = settingOr(app, a, "oidc_client_secret").len > 0;
    h.f("<label>Client secret<input type=\"password\" name=\"oidc_client_secret\" autocomplete=\"off\" placeholder=\"{s}\"></label>", .{if (has_secret) "stored, leave empty to keep" else ""});
    if (has_secret) h.raw("<label class=\"check\"><input type=\"checkbox\" name=\"oidc_clear_secret\" value=\"1\"> Remove the stored secret (public client)</label>");
    h.wrap("<label>Button label<input name=\"oidc_name\" placeholder=\"Authentik\" value=\"", settingOr(app, a, "oidc_name"), "\"></label>");
    h.raw("<label>Allowed users and groups<textarea name=\"oidc_allowed\" rows=\"3\" placeholder=\"one user name, email or group per line\">");
    h.esc(settingOr(app, a, "oidc_allowed"));
    h.raw("</textarea><small>Empty: everyone the provider lets through. In Authentik you can also restrict the application with policy bindings.</small></label>");
    h.raw("</section>");

    h.raw("<section class=\"card form\"><h2>Reverse proxy authentication</h2>");
    h.raw("<p>For forward auth (Authentik proxy outpost, Authelia, oauth2-proxy): Mixarr believes a user header only from the proxies listed in <code>MIXARR_TRUSTED_PROXIES</code>.</p>");
    h.raw("<dl><dt>Trusted proxies</dt><dd>");
    if (app.trusted.len == 0) h.raw("none (MIXARR_TRUSTED_PROXIES is not set)") else for (app.trusted, 0..) |c, i| {
        var ip: [4]u8 = undefined;
        std.mem.writeInt(u32, &ip, c.addr, .big);
        h.f("{s}<code>{d}.{d}.{d}.{d}/{d}</code>", .{ if (i > 0) ", " else "", ip[0], ip[1], ip[2], ip[3], @popCount(c.mask) });
    }
    h.raw("</dd></dl>");
    h.wrap("<label>User header<input name=\"proxy_header\" placeholder=\"X-authentik-username\" value=\"", settingOr(app, a, "proxy_header"), "\"><small>Empty turns this off. Requests from other addresses still need to sign in.</small></label>");
    h.raw("</section>");
    h.raw("<div class=\"formactions\"><button class=\"primary\" type=\"submit\">Save</button></div></form>");
}
