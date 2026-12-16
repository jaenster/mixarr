// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Login, logout, sessions and the OpenID Connect redirect flow for the web UI.
//! Everything except /ping, /static, /hook (own token) and the login routes needs a session,
//! or a user header from a trusted proxy when that is configured.
const std = @import("std");
const sys = @import("sys.zig");
const http = @import("http.zig");
const hclient = @import("hclient.zig");
const auth = @import("auth.zig");
const ui = @import("ui.zig");
const App = @import("app.zig").App;

const log = std.log.scoped(.auth);
const A = std.mem.Allocator;

/// An OpenID Connect login between the redirect to the provider and its callback.
pub const Pending = struct {
    state: []u8,
    verifier: []u8,
    nonce: []u8,
    next: []u8,
    created: i64,

    fn deinit(p: Pending, gpa: A) void {
        gpa.free(p.state);
        gpa.free(p.verifier);
        gpa.free(p.nonce);
        gpa.free(p.next);
    }
};

pub const Fail = struct { count: u32 = 0, until: i64 = 0 };

const max_fails = 5;
const lockout_s = 300;
const max_pending = 64;

/// Set up password login on first start: MIXARR_PASSWORD, or a random password written to the log.
pub fn init(app: *App, a: A, initial_password: []const u8) !void {
    if (try app.store.setting(a, "auth_hash") != null) return;
    if (initial_password.len > 0) {
        try app.store.setSetting("auth_hash", try auth.hashPassword(a, initial_password, app.io));
        if (try app.store.setting(a, "auth_user") == null) try app.store.setSetting("auth_user", "admin");
        log.info("password login set up from MIXARR_PASSWORD", .{});
        return;
    }
    const pw = try auth.resetPassword(a, &app.store, app.io);
    log.warn("first start: sign in as admin with password {s} and change it under Settings > Security", .{pw});
}

// ---------------------------------------------------------------- request helpers

fn setting(app: *App, a: A, key: []const u8) []const u8 {
    return (app.store.setting(a, key) catch null) orelse "";
}

pub fn isHttps(app: *App, r: *const http.Request) bool {
    if (auth.fromTrustedProxy(r.peer, app.trusted)) {
        if (r.header("x-forwarded-proto")) |p| return std.ascii.eqlIgnoreCase(p, "https");
    }
    return false;
}

/// Base URL the browser uses: the configured public URL, or derived from this request.
pub fn publicBase(app: *App, a: A, r: *const http.Request) ![]const u8 {
    const configured = std.mem.trimEnd(u8, setting(app, a, "public_url"), "/");
    if (configured.len > 0) return configured;
    return std.fmt.allocPrint(a, "{s}://{s}", .{ if (isHttps(app, r)) "https" else "http", r.header("host") orelse "localhost" });
}

fn cookieAttrs(app: *App, a: A, r: *const http.Request) bool {
    return isHttps(app, r) or std.mem.startsWith(u8, setting(app, a, "public_url"), "https://");
}

fn sessionCookie(app: *App, a: A, r: *const http.Request, token: []const u8, max_age: i64) ![]const u8 {
    return std.fmt.allocPrint(a, "Set-Cookie: {s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}\r\n", .{
        auth.session_cookie, token, max_age, if (cookieAttrs(app, a, r)) "; Secure" else "",
    });
}

/// The signed-in user, or null.
pub fn user(app: *App, r: *const http.Request) !?[]const u8 {
    const a = r.arena;
    if (r.cookie(auth.session_cookie)) |tok| {
        const h = auth.tokenHash(tok);
        if (try app.store.sessionUser(a, &h, auth.session_ttl)) |u| return u;
    }
    const hdr = setting(app, a, "proxy_header");
    if (hdr.len > 0 and auth.fromTrustedProxy(r.peer, app.trusted)) {
        if (r.header(hdr)) |u| if (u.len > 0) return u;
    }
    return null;
}

/// Datastar event that sends the page to the login form, coming back to where it was.
pub fn toLoginEvent(a: A) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try @import("ds.zig").patchElements(a, &out, "<script data-effect=\"el.remove()\">location.href='/login?next='+encodeURIComponent(location.pathname+location.search)</script>", .{ .selector = "body", .mode = .append });
    return out.items;
}

/// Not signed in: pages go to the login page, live streams get a redirect event, the rest a 401.
pub fn deny(c: *http.Conn, r: *const http.Request) !void {
    const a = r.arena;
    if (std.mem.startsWith(u8, r.path, "/stream/")) {
        c.close_after_flush = true;
        return c.respondHeaders(200, "text/event-stream", try toLoginEvent(a), "Cache-Control: no-cache\r\n");
    }
    if (std.mem.eql(u8, r.method, "GET") and !std.mem.startsWith(u8, r.path, "/stream/")) {
        const next = if (r.query.len > 0) try std.fmt.allocPrint(a, "{s}?{s}", .{ r.path, r.query }) else r.path;
        return c.redirect(try std.fmt.allocPrint(a, "/login?next={s}", .{try auth.urlEncode(a, next)}));
    }
    c.respond(401, "text/plain", "sign in first");
}

/// State-changing requests must come from our own pages: browsers send Origin (or at least
/// Sec-Fetch-Site) on cross-site POSTs, and SameSite=Lax already keeps the cookie off most of them.
pub fn sameOrigin(r: *const http.Request) bool {
    if (r.header("origin")) |o| {
        const host = r.header("host") orelse return false;
        const sep = std.mem.indexOf(u8, o, "://") orelse return false;
        return std.mem.eql(u8, o[sep + 3 ..], host);
    }
    if (r.header("sec-fetch-site")) |s| return std.mem.eql(u8, s, "same-origin") or std.mem.eql(u8, s, "none");
    return true;
}

// ---------------------------------------------------------------- routes

/// Handles the routes that work without a session. Returns false for any other path.
pub fn route(app: *App, c: *http.Conn, r: *http.Request) !bool {
    const get = std.mem.eql(u8, r.method, "GET");
    if (std.mem.eql(u8, r.path, "/login")) {
        if (get) {
            const next = auth.safeNext(try queryParam(r, "next"));
            // Another tab may have signed in meanwhile.
            if (try user(app, r) != null) {
                c.redirect(next);
                return true;
            }
            try loginPage(app, c, r, "", next);
        } else {
            if (!sameOrigin(r)) c.respond(403, "text/plain", "cross-site request refused") else try passwordLogin(app, c, r);
        }
        return true;
    }
    if (get and std.mem.eql(u8, r.path, "/auth/oidc")) {
        try oidcStart(app, c, r);
        return true;
    }
    if (get and std.mem.eql(u8, r.path, "/auth/callback")) {
        try oidcCallback(app, c, r);
        return true;
    }
    return false;
}

fn queryParam(r: *const http.Request, name: []const u8) ![]const u8 {
    const raw = r.queryParam(name) orelse return "";
    return http.urlDecode(r.arena, raw);
}

const LoginOpts = struct { password: bool, oidc_name: []const u8 };

fn loginOpts(app: *App, a: A) LoginOpts {
    const oidc = setting(app, a, "oidc_issuer").len > 0 and setting(app, a, "oidc_client_id").len > 0;
    const pw_setting = setting(app, a, "auth_password_login");
    return .{
        // Password login can only be off while another way in exists.
        .password = !oidc or !std.mem.eql(u8, pw_setting, "0"),
        .oidc_name = if (!oidc) "" else if (setting(app, a, "oidc_name").len > 0) setting(app, a, "oidc_name") else "single sign-on",
    };
}

fn loginPage(app: *App, c: *http.Conn, r: *const http.Request, err: []const u8, next: []const u8) !void {
    const a = r.arena;
    const o = loginOpts(app, a);
    const status: u16 = if (err.len > 0) 401 else 200;
    c.respondHeaders(status, "text/html; charset=utf-8", try ui.loginPage(a, err, next, o.password, setting(app, a, "auth_user"), o.oidc_name), "Cache-Control: no-store\r\n");
}

fn passwordLogin(app: *App, c: *http.Conn, r: *http.Request) !void {
    const a = r.arena;
    const next = auth.safeNext(r.formOr("next", "/"));
    if (!loginOpts(app, a).password) return loginPage(app, c, r, "Password login is turned off.", next);
    const ip = auth.clientIp(r.peer, r.header("x-forwarded-for"), app.trusted);
    const key = std.mem.readInt(u32, &ip, .big);
    const now = sys.nowSec();
    const f = app.fails.getPtr(key);
    if (f) |x| if (x.until > now) {
        return loginPage(app, c, r, try std.fmt.allocPrint(a, "Too many failed attempts. Try again in {d} minutes.", .{@divTrunc(x.until - now + 59, 60)}), next);
    };
    const want_user = setting(app, a, "auth_user");
    const user_ok = std.ascii.eqlIgnoreCase(r.formOr("user", ""), want_user);
    // Verify even for a wrong user name so the response time does not tell them apart.
    const pw_ok = auth.verifyPassword(a, setting(app, a, "auth_hash"), r.formOr("password", ""), app.io);
    if (!user_ok or !pw_ok) {
        const e = app.fails.getOrPut(app.gpa, key) catch return loginPage(app, c, r, "Wrong user name or password.", next);
        if (!e.found_existing or e.value_ptr.until > 0) e.value_ptr.* = .{};
        e.value_ptr.count += 1;
        if (e.value_ptr.count >= max_fails) e.value_ptr.until = now + lockout_s;
        log.warn("failed password login from {d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] });
        return loginPage(app, c, r, "Wrong user name or password.", next);
    }
    _ = app.fails.remove(key);
    return startSession(app, c, r, want_user, "password", next, "");
}

fn startSession(app: *App, c: *http.Conn, r: *const http.Request, name: []const u8, method: []const u8, next: []const u8, extra: []const u8) !void {
    const a = r.arena;
    const tok = try auth.randomHex(a, 32);
    const h = auth.tokenHash(tok);
    try app.store.createSession(&h, name, method, auth.session_ttl);
    log.info("{s} signed in ({s})", .{ name, method });
    const hdrs = try std.fmt.allocPrint(a, "{s}{s}Cache-Control: no-store\r\n", .{ try sessionCookie(app, a, r, tok, auth.session_ttl), extra });
    c.redirectHeaders(next, hdrs);
}

pub fn logout(app: *App, c: *http.Conn, r: *const http.Request) !void {
    const a = r.arena;
    if (r.cookie(auth.session_cookie)) |tok| {
        const h = auth.tokenHash(tok);
        try app.store.deleteSession(&h);
        app.endStaleStreams();
    }
    c.redirectHeaders("/login", try sessionCookie(app, a, r, "", 0));
}

// ---------------------------------------------------------------- OpenID Connect

const OidcConfig = struct { issuer: []const u8, client_id: []const u8, secret: []const u8 };

fn oidcConfig(app: *App, a: A) ?OidcConfig {
    const cfg: OidcConfig = .{
        .issuer = setting(app, a, "oidc_issuer"),
        .client_id = setting(app, a, "oidc_client_id"),
        .secret = setting(app, a, "oidc_client_secret"),
    };
    if (cfg.issuer.len == 0 or cfg.client_id.len == 0) return null;
    return cfg;
}

/// Forget the cached discovery document (after the provider settings change).
pub fn resetProvider(app: *App) void {
    app.provider = null;
    _ = app.provider_arena.reset(.free_all);
}

/// A request waiting for the provider: discovery before the redirect, or the code exchange.
const Wait = struct {
    app: *App,
    serial: u64,
    next: []u8,
    /// Code exchange: the nonce the ID token must carry.
    nonce: []u8 = &.{},
    /// Discovery: the public base URL for the redirect URI.
    base: []u8 = &.{},
    /// Code exchange: the ID token while the provider's keys are fetched.
    id_token: []u8 = &.{},
    https: bool,

    fn create(app: *App, c: *http.Conn, next: []const u8, https: bool) !*Wait {
        const w = try app.gpa.create(Wait);
        w.* = .{ .app = app, .serial = c.hold(), .next = try app.gpa.dupe(u8, next), .https = https };
        return w;
    }

    fn destroy(w: *Wait) void {
        w.app.gpa.free(w.next);
        w.app.gpa.free(w.nonce);
        w.app.gpa.free(w.base);
        w.app.gpa.free(w.id_token);
        w.app.gpa.destroy(w);
    }
};

fn oidcStart(app: *App, c: *http.Conn, r: *const http.Request) !void {
    const a = r.arena;
    const next = auth.safeNext(try queryParam(r, "next"));
    const cfg = oidcConfig(app, a) orelse return loginPage(app, c, r, "Single sign-on is not set up.", next);
    if (app.provider) |p| return redirectToProvider(app, c, a, p, cfg, try publicBase(app, a, r), next, cookieAttrs(app, a, r));

    // First use since start or a settings change: fetch the discovery document, then redirect.
    const w = try Wait.create(app, c, next, cookieAttrs(app, a, r));
    w.base = try app.gpa.dupe(u8, try publicBase(app, a, r));
    hclient.fetch(&app.loop, app.gpa, .{ .url = try auth.discoveryUrl(a, cfg.issuer) }, 15, w, onDiscovery);
}

fn onDiscovery(ctx: *anyopaque, status: u16, body: []const u8) void {
    const w: *Wait = @ptrCast(@alignCast(ctx));
    defer w.destroy();
    const app = w.app;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = app.server.take(w.serial) orelse return;
    defer c.resumeInput();
    const err: []const u8 = blk: {
        if (status != 200) break :blk std.fmt.allocPrint(a, "The identity provider could not be reached ({s}).", .{if (status == 0) body else "HTTP error"}) catch "The identity provider could not be reached.";
        const p = auth.parseDiscovery(app.provider_arena.allocator(), body) catch break :blk "The identity provider sent an invalid discovery document.";
        const cfg = oidcConfig(app, a) orelse break :blk "Single sign-on is not set up.";
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, p.issuer, "/"), std.mem.trimEnd(u8, cfg.issuer, "/"))) break :blk "The provider's issuer does not match the configured issuer URL.";
        app.provider = p;
        redirectToProvider(app, c, a, p, cfg, w.base, w.next, w.https) catch break :blk "Could not start single sign-on.";
        return;
    };
    log.warn("oidc discovery failed: {s}", .{err});
    c.respondHeaders(502, "text/html; charset=utf-8", ui.loginPage(a, err, w.next, loginOpts(app, a).password, setting(app, a, "auth_user"), loginOpts(app, a).oidc_name) catch "error", "Cache-Control: no-store\r\n");
}

fn redirectToProvider(app: *App, c: *http.Conn, a: A, p: auth.Provider, cfg: OidcConfig, base: []const u8, next: []const u8, secure: bool) !void {
    const now = sys.nowSec();
    // Drop logins that never came back.
    var i: usize = 0;
    while (i < app.logins.items.len) {
        if (app.logins.items[i].created + auth.state_ttl < now or app.logins.items.len >= max_pending) {
            app.logins.orderedRemove(i).deinit(app.gpa);
        } else i += 1;
    }
    const pend: Pending = .{
        .state = try auth.randomHex(app.gpa, 16),
        .verifier = try auth.randomHex(app.gpa, 32),
        .nonce = try auth.randomHex(app.gpa, 16),
        .next = try app.gpa.dupe(u8, next),
        .created = now,
    };
    try app.logins.append(app.gpa, pend);
    const challenge = auth.pkceChallenge(pend.verifier);
    const redirect_uri = try std.fmt.allocPrint(a, "{s}/auth/callback", .{base});
    const url = try auth.authorizeUrl(a, p, cfg.client_id, redirect_uri, pend.state, pend.nonce, &challenge);
    // Ties the callback to this browser, so nobody can complete a login they started elsewhere.
    const cookie = try std.fmt.allocPrint(a, "Set-Cookie: {s}={s}; Path=/auth; HttpOnly; SameSite=Lax; Max-Age={d}{s}\r\nCache-Control: no-store\r\n", .{
        auth.state_cookie, pend.state, auth.state_ttl, if (secure) "; Secure" else "",
    });
    c.redirectHeaders(url, cookie);
}

fn oidcCallback(app: *App, c: *http.Conn, r: *const http.Request) !void {
    const a = r.arena;
    if (r.queryParam("error") != null) {
        const desc = try queryParam(r, "error_description");
        return loginPage(app, c, r, try std.fmt.allocPrint(a, "The identity provider refused the sign-in: {s}", .{if (desc.len > 0) desc else try queryParam(r, "error")}), "/");
    }
    const state = try queryParam(r, "state");
    const code = try queryParam(r, "code");
    const idx = for (app.logins.items, 0..) |p, i| {
        if (std.mem.eql(u8, p.state, state)) break i;
    } else return loginPage(app, c, r, "This sign-in link expired. Try again.", "/");
    const pend = app.logins.orderedRemove(idx);
    defer pend.deinit(app.gpa);
    const cookie_state = r.cookie(auth.state_cookie) orelse "";
    if (cookie_state.len != pend.state.len or !std.crypto.timing_safe.eql([32]u8, cookie_state[0..32].*, pend.state[0..32].*))
        return loginPage(app, c, r, "This sign-in was started in another browser. Try again.", pend.next);
    if (sys.nowSec() - pend.created > auth.state_ttl) return loginPage(app, c, r, "This sign-in link expired. Try again.", pend.next);
    const cfg = oidcConfig(app, a) orelse return loginPage(app, c, r, "Single sign-on is not set up.", pend.next);
    const p = app.provider orelse return loginPage(app, c, r, "Single sign-on was reconfigured. Try again.", pend.next);

    const redirect_uri = try std.fmt.allocPrint(a, "{s}/auth/callback", .{try publicBase(app, a, r)});
    const body = try auth.formEncode(a, &.{
        .{ "grant_type", "authorization_code" },
        .{ "code", code },
        .{ "redirect_uri", redirect_uri },
        .{ "client_id", cfg.client_id },
        .{ "code_verifier", pend.verifier },
    });
    // client_secret_basic, which every provider supports (Authelia only this by default).
    const cred = try std.fmt.allocPrint(a, "{s}:{s}", .{ try auth.urlEncode(a, cfg.client_id), try auth.urlEncode(a, cfg.secret) });
    const b64 = try a.alloc(u8, std.base64.standard.Encoder.calcSize(cred.len));
    const basic = try std.fmt.allocPrint(a, "Basic {s}", .{std.base64.standard.Encoder.encode(b64, cred)});

    const w = try Wait.create(app, c, pend.next, cookieAttrs(app, a, r));
    w.nonce = try app.gpa.dupe(u8, pend.nonce);
    hclient.fetch(&app.loop, app.gpa, .{
        .method = "POST",
        .url = p.token_endpoint,
        .headers = &.{.{ "Authorization", basic }},
        .body = body,
        .content_type = "application/x-www-form-urlencoded",
    }, 15, w, onToken);
}

fn loginError(app: *App, c: *http.Conn, a: A, status: u16, err: []const u8, next: []const u8) void {
    const o = loginOpts(app, a);
    c.respondHeaders(status, "text/html; charset=utf-8", ui.loginPage(a, err, next, o.password, setting(app, a, "auth_user"), o.oidc_name) catch "error", "Cache-Control: no-store\r\n");
}

/// Token endpoint answered: fetch the provider's current keys to check the ID token's signature.
/// Fetched on every login, so key rotation needs no cache invalidation.
fn onToken(ctx: *anyopaque, status: u16, body: []const u8) void {
    const w: *Wait = @ptrCast(@alignCast(ctx));
    const app = w.app;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const err: []const u8 = blk: {
        if (status != 200) {
            log.warn("oidc token exchange failed: HTTP {d}: {s}", .{ status, body[0..@min(body.len, 300)] });
            break :blk if (status == 0) "The identity provider could not be reached." else "The identity provider did not accept the sign-in (check the client ID, secret and redirect URI).";
        }
        const tok = auth.idToken(a, body) catch break :blk "The identity provider sent no ID token.";
        const p = app.provider orelse break :blk "Single sign-on was reconfigured. Try again.";
        w.id_token = app.gpa.dupe(u8, tok) catch break :blk "out of memory";
        hclient.fetch(&app.loop, app.gpa, .{ .url = p.jwks_uri }, 15, w, onJwks);
        return;
    };
    defer w.destroy();
    const c = app.server.take(w.serial) orelse return;
    defer c.resumeInput();
    loginError(app, c, a, 401, err, w.next);
}

fn onJwks(ctx: *anyopaque, status: u16, body: []const u8) void {
    const w: *Wait = @ptrCast(@alignCast(ctx));
    defer w.destroy();
    const app = w.app;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = app.server.take(w.serial) orelse return;
    defer c.resumeInput();
    const err: []const u8 = blk: {
        if (status != 200) break :blk "The identity provider's signing keys could not be fetched.";
        const cfg = oidcConfig(app, a) orelse break :blk "Single sign-on is not set up.";
        const p = app.provider orelse break :blk "Single sign-on was reconfigured. Try again.";
        const claims = auth.validateIdToken(a, w.id_token, body, p.issuer, cfg.client_id, w.nonce, sys.nowSec()) catch |e| {
            log.warn("oidc id token rejected: {s}", .{@errorName(e)});
            break :blk "The identity provider's answer could not be verified.";
        };
        if (!auth.allowed(claims, setting(app, a, "oidc_allowed"))) {
            log.warn("oidc user {s} is not in the allowed list", .{claims.display()});
            break :blk "Your account is not allowed to use Mixarr.";
        }
        // Built without a Request: the cookie flags come from the flow's start.
        const tok = auth.randomHex(a, 32) catch break :blk "out of memory";
        const h = auth.tokenHash(tok);
        app.store.createSession(&h, claims.display(), "oidc", auth.session_ttl) catch break :blk "Could not store the session.";
        log.info("{s} signed in (oidc)", .{claims.display()});
        const sec: []const u8 = if (w.https) "; Secure" else "";
        const hdrs = std.fmt.allocPrint(a, "Set-Cookie: {s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}\r\nSet-Cookie: {s}=; Path=/auth; Max-Age=0\r\nCache-Control: no-store\r\n", .{
            auth.session_cookie, tok, auth.session_ttl, sec, auth.state_cookie,
        }) catch break :blk "out of memory";
        c.redirectHeaders(w.next, hdrs);
        return;
    };
    loginError(app, c, a, 401, err, w.next);
}

// ---------------------------------------------------------------- settings

pub fn saveSettings(app: *App, c: *http.Conn, r: *http.Request) !void {
    const a = r.arena;
    const st = &app.store;
    var msg: []const u8 = "saved";
    var new_cookie: []const u8 = "";

    const name = std.mem.trim(u8, r.formOr("auth_user", ""), " ");
    if (name.len > 0) try st.setSetting("auth_user", name);
    const pw = r.formOr("password", "");
    if (pw.len > 0) {
        if (pw.len < 8) {
            msg = "pwshort";
        } else if (!std.mem.eql(u8, pw, r.formOr("password2", ""))) {
            msg = "pwmismatch";
        } else {
            try st.setSetting("auth_hash", try auth.hashPassword(a, pw, app.io));
            // Sign out every other password session; this browser gets a fresh one.
            try st.deleteSessions("password");
            app.endStaleStreams();
            const tok = try auth.randomHex(a, 32);
            const h = auth.tokenHash(tok);
            try st.createSession(&h, setting(app, a, "auth_user"), "password", auth.session_ttl);
            new_cookie = try sessionCookie(app, a, r, tok, auth.session_ttl);
            msg = "pwchanged";
        }
    }

    const old_issuer = setting(app, a, "oidc_issuer");
    const old_client = setting(app, a, "oidc_client_id");
    const issuer = std.mem.trim(u8, r.formOr("oidc_issuer", ""), " ");
    const client = std.mem.trim(u8, r.formOr("oidc_client_id", ""), " ");
    try st.setSetting("oidc_issuer", issuer);
    try st.setSetting("oidc_client_id", client);
    const secret = std.mem.trim(u8, r.formOr("oidc_client_secret", ""), " \r\n\t");
    if (secret.len > 0) try st.setSetting("oidc_client_secret", secret);
    if (r.formBool("oidc_clear_secret")) try st.setSetting("oidc_client_secret", "");
    try st.setSetting("oidc_name", std.mem.trim(u8, r.formOr("oidc_name", ""), " "));
    try st.setSetting("oidc_allowed", r.formOr("oidc_allowed", ""));
    try st.setSetting("public_url", std.mem.trimEnd(u8, std.mem.trim(u8, r.formOr("public_url", ""), " "), "/"));
    try st.setSetting("proxy_header", std.mem.trim(u8, r.formOr("proxy_header", ""), " "));
    if (!std.mem.eql(u8, issuer, old_issuer) or !std.mem.eql(u8, client, old_client)) resetProvider(app);

    const want_pw = r.formBool("password_login");
    if (!want_pw and (issuer.len == 0 or client.len == 0)) {
        try st.setSetting("auth_password_login", "1");
        msg = "pwstays";
    } else {
        try st.setSetting("auth_password_login", if (want_pw) "1" else "0");
    }

    app.notify(.settings);
    const loc = try std.fmt.allocPrint(a, "/settings/security?msg={s}", .{msg});
    c.redirectHeaders(loc, new_cookie);
}
