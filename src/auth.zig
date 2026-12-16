// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Authentication building blocks: password hashing, session tokens, trusted proxies and the
//! OpenID Connect authorization code flow (with PKCE). No I/O besides hashing.
const std = @import("std");
const sys = @import("sys.zig");
const Store = @import("store.zig").Store;
const A = std.mem.Allocator;
const Value = std.json.Value;
const argon2 = std.crypto.pwhash.argon2;
const b64url = std.base64.url_safe_no_pad;

pub const session_cookie = "mixarr_session";
pub const state_cookie = "mixarr_oidc";
pub const session_ttl: i64 = 30 * 86400;
pub const state_ttl: i64 = 600;

// ---------------------------------------------------------------- passwords

/// argon2id with the OWASP baseline (19 MiB, 2 passes): about 50 ms per login.
const params: argon2.Params = .{ .t = 2, .m = 19456, .p = 1 };

pub fn hashPassword(a: A, pw: []const u8, io: std.Io) ![]u8 {
    var buf: [128]u8 = undefined;
    return a.dupe(u8, try argon2.strHash(pw, .{ .allocator = a, .params = params }, &buf, io));
}

pub fn verifyPassword(a: A, hash: []const u8, pw: []const u8, io: std.Io) bool {
    if (hash.len == 0) return false;
    argon2.strVerify(hash, pw, .{ .allocator = a }, io) catch return false;
    return true;
}

pub fn randomHex(a: A, comptime n: usize) ![]u8 {
    var raw: [n]u8 = undefined;
    sys.randomBytes(&raw);
    return std.fmt.allocPrint(a, "{x}", .{&raw});
}

/// 20 characters without look-alikes (0/O, 1/l/I).
pub fn randomPassword(a: A) ![]u8 {
    const alphabet = "abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    var raw: [20]u8 = undefined;
    sys.randomBytes(&raw);
    const out = try a.alloc(u8, raw.len);
    for (raw, 0..) |r, i| out[i] = alphabet[r % alphabet.len];
    return out;
}

/// Sessions are stored by the SHA-256 of their token, so a leaked database holds no usable cookies.
pub fn tokenHash(token: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// Turn password login on with a new random password; returns it.
pub fn resetPassword(a: A, st: *Store, io: std.Io) ![]u8 {
    const pw = try randomPassword(a);
    try st.setSetting("auth_hash", try hashPassword(a, pw, io));
    try st.setSetting("auth_password_login", "1");
    if (try st.setting(a, "auth_user") == null) try st.setSetting("auth_user", "admin");
    return pw;
}

// ---------------------------------------------------------------- trusted proxies

pub const Cidr = struct {
    addr: u32,
    mask: u32,

    pub fn parse(s: []const u8) ?Cidr {
        const slash = std.mem.indexOfScalar(u8, s, '/');
        const ip = parseIp4(if (slash) |i| s[0..i] else s) orelse return null;
        const bits: u6 = if (slash) |i| std.fmt.parseInt(u6, s[i + 1 ..], 10) catch return null else 32;
        if (bits > 32) return null;
        const mask: u32 = if (bits == 0) 0 else ~@as(u32, 0) << @intCast(32 - @as(u32, bits));
        return .{ .addr = std.mem.readInt(u32, &ip, .big) & mask, .mask = mask };
    }

    pub fn contains(self: Cidr, ip: [4]u8) bool {
        return std.mem.readInt(u32, &ip, .big) & self.mask == self.addr;
    }
};

pub fn parseIp4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    for (&out) |*o| o.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    return out;
}

/// Comma, space or newline separated list; invalid entries are skipped.
pub fn parseCidrs(a: A, list: []const u8) ![]Cidr {
    var out: std.ArrayList(Cidr) = .empty;
    var it = std.mem.tokenizeAny(u8, list, ", \r\n\t");
    while (it.next()) |tok| if (Cidr.parse(tok)) |c| try out.append(a, c);
    return out.items;
}

pub fn inAny(cidrs: []const Cidr, ip: [4]u8) bool {
    for (cidrs) |c| if (c.contains(ip)) return true;
    return false;
}

/// The client's address. Forwarded headers count only when the TCP peer is a trusted proxy, and
/// then the right-most X-Forwarded-For entry that is not itself a trusted proxy is the client
/// (entries further left are whatever the client chose to send).
pub fn clientIp(peer: [4]u8, xff: ?[]const u8, trusted: []const Cidr) [4]u8 {
    if (!inAny(trusted, peer)) return peer;
    const list = xff orelse return peer;
    var it = std.mem.splitBackwardsScalar(u8, list, ',');
    while (it.next()) |raw| {
        const ip = parseIp4(std.mem.trim(u8, raw, " ")) orelse return peer;
        if (!inAny(trusted, ip)) return ip;
    }
    return peer;
}

pub fn fromTrustedProxy(peer: [4]u8, trusted: []const Cidr) bool {
    return inAny(trusted, peer);
}

// ---------------------------------------------------------------- OpenID Connect

pub const Provider = struct {
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    end_session_endpoint: []const u8 = "",
};

pub fn discoveryUrl(a: A, issuer: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/.well-known/openid-configuration", .{std.mem.trimEnd(u8, issuer, "/")});
}

pub fn parseDiscovery(a: A, body: []const u8) !Provider {
    const root = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    if (root != .object) return error.BadDiscovery;
    return .{
        .issuer = str(root, "issuer") orelse return error.BadDiscovery,
        .authorization_endpoint = str(root, "authorization_endpoint") orelse return error.BadDiscovery,
        .token_endpoint = str(root, "token_endpoint") orelse return error.BadDiscovery,
        .end_session_endpoint = str(root, "end_session_endpoint") orelse "",
    };
}

/// PKCE S256 code challenge for a verifier.
pub fn pkceChallenge(verifier: []const u8) [43]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &d, .{});
    var out: [43]u8 = undefined;
    _ = b64url.Encoder.encode(&out, &d);
    return out;
}

pub fn urlEncode(a: A, s: []const u8) ![]u8 {
    var q: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') try q.append(a, ch) else try q.print(a, "%{X:0>2}", .{ch});
    }
    return q.items;
}

pub fn formEncode(a: A, pairs: []const [2][]const u8) ![]u8 {
    var q: std.ArrayList(u8) = .empty;
    for (pairs, 0..) |p, i| {
        if (i > 0) try q.append(a, '&');
        try q.print(a, "{s}={s}", .{ try urlEncode(a, p[0]), try urlEncode(a, p[1]) });
    }
    return q.items;
}

pub fn authorizeUrl(a: A, p: Provider, client_id: []const u8, redirect_uri: []const u8, state: []const u8, nonce: []const u8, challenge: []const u8) ![]u8 {
    const sep: u8 = if (std.mem.indexOfScalar(u8, p.authorization_endpoint, '?') != null) '&' else '?';
    return std.fmt.allocPrint(a, "{s}{c}{s}", .{ p.authorization_endpoint, sep, try formEncode(a, &.{
        .{ "response_type", "code" },
        .{ "client_id", client_id },
        .{ "redirect_uri", redirect_uri },
        .{ "scope", "openid profile email" },
        .{ "state", state },
        .{ "nonce", nonce },
        .{ "code_challenge", challenge },
        .{ "code_challenge_method", "S256" },
    }) });
}

pub const Claims = struct {
    sub: []const u8,
    email: []const u8 = "",
    username: []const u8 = "",
    groups: []const []const u8 = &.{},

    /// The name shown in the UI and stored with the session.
    pub fn display(self: Claims) []const u8 {
        if (self.username.len > 0) return self.username;
        if (self.email.len > 0) return self.email;
        return self.sub;
    }
};

/// Validate the ID token from a token endpoint response and return its claims.
/// The token comes straight from the token endpoint over TLS, which OpenID Connect Core 3.1.3.7
/// accepts in place of checking its signature; issuer, audience, expiry and nonce are checked.
pub fn parseTokenResponse(a: A, body: []const u8, issuer: []const u8, client_id: []const u8, nonce: []const u8, now: i64) !Claims {
    const root = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    if (root != .object) return error.BadTokenResponse;
    const id_token = str(root, "id_token") orelse return error.NoIdToken;
    var parts = std.mem.splitScalar(u8, id_token, '.');
    _ = parts.next();
    const payload_b64 = parts.next() orelse return error.BadIdToken;
    const payload = try a.alloc(u8, b64url.Decoder.calcSizeForSlice(payload_b64) catch return error.BadIdToken);
    b64url.Decoder.decode(payload, payload_b64) catch return error.BadIdToken;
    const c = try std.json.parseFromSliceLeaky(Value, a, payload, .{});
    if (c != .object) return error.BadIdToken;

    if (!std.mem.eql(u8, str(c, "iss") orelse "", issuer)) return error.WrongIssuer;
    const aud_ok = switch (c.object.get("aud") orelse return error.WrongAudience) {
        .string => |s| std.mem.eql(u8, s, client_id),
        .array => |arr| blk: {
            for (arr.items) |v| if (v == .string and std.mem.eql(u8, v.string, client_id)) break :blk true;
            break :blk false;
        },
        else => false,
    };
    if (!aud_ok) return error.WrongAudience;
    const exp = switch (c.object.get("exp") orelse return error.Expired) {
        .integer => |i| i,
        .float => |f| @as(i64, @intFromFloat(f)),
        else => return error.Expired,
    };
    if (exp + 60 < now) return error.Expired;
    if (!std.mem.eql(u8, str(c, "nonce") orelse "", nonce)) return error.WrongNonce;

    var groups: std.ArrayList([]const u8) = .empty;
    if (c.object.get("groups")) |g| if (g == .array) for (g.array.items) |v| if (v == .string) try groups.append(a, v.string);
    return .{
        .sub = str(c, "sub") orelse return error.BadIdToken,
        .email = str(c, "email") orelse "",
        .username = str(c, "preferred_username") orelse "",
        .groups = groups.items,
    };
}

/// One user, email or group per line; empty means everyone the provider lets through.
pub fn allowed(c: Claims, list: []const u8) bool {
    var any = false;
    var it = std.mem.tokenizeAny(u8, list, "\r\n,");
    while (it.next()) |raw| {
        const e = std.mem.trim(u8, raw, " \t");
        if (e.len == 0) continue;
        any = true;
        if (std.mem.eql(u8, e, c.sub) or std.ascii.eqlIgnoreCase(e, c.email) or std.ascii.eqlIgnoreCase(e, c.username)) return true;
        for (c.groups) |g| if (std.ascii.eqlIgnoreCase(e, g)) return true;
    }
    return !any;
}

/// Only same-site relative paths, so `next` cannot send the browser elsewhere.
pub fn safeNext(next: []const u8) []const u8 {
    if (next.len == 0 or next[0] != '/' or (next.len > 1 and (next[1] == '/' or next[1] == '\\'))) return "/";
    for (next) |ch| if (ch < 0x21 or ch > 0x7e) return "/";
    return next;
}

fn str(v: Value, key: []const u8) ?[]const u8 {
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "cidr and client ip" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const trusted = try parseCidrs(arena.allocator(), "10.42.0.0/16, 127.0.0.1 bogus");
    try t.expectEqual(@as(usize, 2), trusted.len);
    try t.expect(trusted[0].contains(.{ 10, 42, 3, 4 }));
    try t.expect(!trusted[0].contains(.{ 10, 43, 0, 1 }));
    // Untrusted peer: headers are ignored.
    try t.expectEqual([4]u8{ 192, 168, 1, 5 }, clientIp(.{ 192, 168, 1, 5 }, "1.2.3.4", trusted));
    // Trusted peer: right-most untrusted entry wins, spoofed left entries are ignored.
    try t.expectEqual([4]u8{ 8, 8, 8, 8 }, clientIp(.{ 10, 42, 0, 9 }, "127.0.0.9, 8.8.8.8, 10.42.1.1", trusted));
    try t.expectEqual([4]u8{ 10, 42, 0, 9 }, clientIp(.{ 10, 42, 0, 9 }, "garbage", trusted));
    try t.expect(Cidr.parse("0.0.0.0/0").?.contains(.{ 1, 2, 3, 4 }));
    try t.expect(Cidr.parse("1.2.3.4/33") == null);
}

test "pkce, authorize url, next" {
    // RFC 7636 appendix B.
    try t.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &pkceChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const u = try authorizeUrl(arena.allocator(), .{ .issuer = "x", .authorization_endpoint = "https://idp/authorize/", .token_endpoint = "" }, "cid", "https://m.example/auth/callback", "st", "no", "ch");
    try t.expectEqualStrings("https://idp/authorize/?response_type=code&client_id=cid&redirect_uri=https%3A%2F%2Fm.example%2Fauth%2Fcallback&scope=openid%20profile%20email&state=st&nonce=no&code_challenge=ch&code_challenge_method=S256", u);
    try t.expectEqualStrings("/movies?x=1", safeNext("/movies?x=1"));
    try t.expectEqualStrings("/", safeNext("//evil.example"));
    try t.expectEqualStrings("/", safeNext("/\\evil.example"));
    try t.expectEqualStrings("/", safeNext("https://evil.example"));
}

test "id token validation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const payload = "{\"iss\":\"https://idp/app/\",\"aud\":\"cid\",\"exp\":2000,\"nonce\":\"n1\",\"sub\":\"abc\",\"preferred_username\":\"jan\",\"email\":\"j@x\",\"groups\":[\"media\"]}";
    var enc: [512]u8 = undefined;
    const p64 = b64url.Encoder.encode(&enc, payload);
    const body = try std.fmt.allocPrint(a, "{{\"access_token\":\"x\",\"id_token\":\"eyJhbGciOiJSUzI1NiJ9.{s}.sig\"}}", .{p64});
    const c = try parseTokenResponse(a, body, "https://idp/app/", "cid", "n1", 1000);
    try t.expectEqualStrings("jan", c.display());
    try t.expect(allowed(c, ""));
    try t.expect(allowed(c, "someone\nMedia"));
    try t.expect(allowed(c, "J@X"));
    try t.expect(!allowed(c, "admins\nother"));
    try t.expectError(error.WrongIssuer, parseTokenResponse(a, body, "https://evil/", "cid", "n1", 1000));
    try t.expectError(error.WrongAudience, parseTokenResponse(a, body, "https://idp/app/", "other", "n1", 1000));
    try t.expectError(error.WrongNonce, parseTokenResponse(a, body, "https://idp/app/", "cid", "n2", 1000));
    try t.expectError(error.Expired, parseTokenResponse(a, body, "https://idp/app/", "cid", "n1", 3000));
}

test "discovery" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const p = try parseDiscovery(arena.allocator(), "{\"issuer\":\"https://idp/application/o/mixarr/\",\"authorization_endpoint\":\"https://idp/application/o/authorize/\",\"token_endpoint\":\"https://idp/application/o/token/\",\"end_session_endpoint\":\"https://idp/application/o/mixarr/end-session/\"}");
    try t.expectEqualStrings("https://idp/application/o/token/", p.token_endpoint);
    try t.expectEqualStrings("https://idp/application/o/mixarr/.well-known/openid-configuration", try discoveryUrl(arena.allocator(), "https://idp/application/o/mixarr/"));
}
