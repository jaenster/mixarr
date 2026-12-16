// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Minimal SQLite binding (hand-written externs, no translate-c).
const std = @import("std");

const sqlite3 = opaque {};
const stmt_t = opaque {};
const SQLITE_OK = 0;
const SQLITE_ROW = 100;
const SQLITE_DONE = 101;
const SQLITE_NULL = 5;
const OPEN_READWRITE = 0x2;
const OPEN_CREATE = 0x4;
const OPEN_NOMUTEX = 0x8000;
/// SQLITE_TRANSIENT: sqlite copies the bound value.
const TRANSIENT: isize = -1;

extern fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*sqlite3, flags: c_int, vfs: ?[*:0]const u8) c_int;
extern fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*anyopaque, arg: ?*anyopaque, err: ?*?[*:0]u8) c_int;
extern fn sqlite3_prepare_v2(db: *sqlite3, sql: [*]const u8, n: c_int, stmt: *?*stmt_t, tail: ?*[*]const u8) c_int;
extern fn sqlite3_step(s: *stmt_t) c_int;
extern fn sqlite3_finalize(s: *stmt_t) c_int;
extern fn sqlite3_bind_int64(s: *stmt_t, i: c_int, v: i64) c_int;
extern fn sqlite3_bind_text(s: *stmt_t, i: c_int, v: [*]const u8, n: c_int, d: isize) c_int;
extern fn sqlite3_bind_null(s: *stmt_t, i: c_int) c_int;
extern fn sqlite3_column_int64(s: *stmt_t, i: c_int) i64;
extern fn sqlite3_column_text(s: *stmt_t, i: c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(s: *stmt_t, i: c_int) c_int;
extern fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
extern fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
extern fn sqlite3_changes(db: *sqlite3) c_int;

pub const Db = struct {
    h: *sqlite3,

    pub fn open(path: [:0]const u8) !Db {
        var h: ?*sqlite3 = null;
        if (sqlite3_open_v2(path.ptr, &h, OPEN_READWRITE | OPEN_CREATE | OPEN_NOMUTEX, null) != SQLITE_OK) {
            if (h) |hh| std.log.err("sqlite open: {s}", .{sqlite3_errmsg(hh)});
            return error.SqliteOpen;
        }
        var db = Db{ .h = h.? };
        // WAL + no automatic background work: checkpoints only happen on writes.
        try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000;");
        return db;
    }

    pub fn exec(self: *Db, sql: [:0]const u8) !void {
        var err: ?[*:0]u8 = null;
        if (sqlite3_exec(self.h, sql.ptr, null, null, &err) != SQLITE_OK) {
            std.log.err("sqlite exec: {s}", .{sqlite3_errmsg(self.h)});
            return error.SqliteExec;
        }
    }

    pub fn prepare(self: *Db, sql: []const u8, args: anytype) !Stmt {
        var s: ?*stmt_t = null;
        if (sqlite3_prepare_v2(self.h, sql.ptr, @intCast(sql.len), &s, null) != SQLITE_OK) {
            std.log.err("sqlite prepare: {s}: {s}", .{ sqlite3_errmsg(self.h), sql });
            return error.SqlitePrepare;
        }
        var st = Stmt{ .s = s.?, .db = self };
        inline for (args, 0..) |a, i| st.bind(i + 1, a);
        return st;
    }

    /// Execute a statement that returns no rows.
    pub fn run(self: *Db, sql: []const u8, args: anytype) !void {
        var st = try self.prepare(sql, args);
        defer st.deinit();
        _ = try st.step();
    }

    pub fn lastId(self: *Db) i64 {
        return sqlite3_last_insert_rowid(self.h);
    }

    pub fn changes(self: *Db) i64 {
        return sqlite3_changes(self.h);
    }

    /// Single integer from the first row, or null.
    pub fn int(self: *Db, sql: []const u8, args: anytype) !?i64 {
        var st = try self.prepare(sql, args);
        defer st.deinit();
        if (try st.step()) return st.int(0);
        return null;
    }

    /// Single text value (duplicated with `gpa`), or null.
    pub fn text(self: *Db, gpa: std.mem.Allocator, sql: []const u8, args: anytype) !?[]u8 {
        var st = try self.prepare(sql, args);
        defer st.deinit();
        if (try st.step()) return try gpa.dupe(u8, st.text(0));
        return null;
    }
};

pub const Stmt = struct {
    s: *stmt_t,
    db: *Db,

    fn bind(self: *Stmt, i: usize, a: anytype) void {
        const T = @TypeOf(a);
        const idx: c_int = @intCast(i);
        switch (@typeInfo(T)) {
            .int, .comptime_int => _ = sqlite3_bind_int64(self.s, idx, @intCast(a)),
            .bool => _ = sqlite3_bind_int64(self.s, idx, @intFromBool(a)),
            .null => _ = sqlite3_bind_null(self.s, idx),
            .optional => if (a) |v| self.bind(i, v) else {
                _ = sqlite3_bind_null(self.s, idx);
            },
            .pointer => {
                const sl: []const u8 = a;
                _ = sqlite3_bind_text(self.s, idx, sl.ptr, @intCast(sl.len), TRANSIENT);
            },
            else => @compileError("unsupported bind type " ++ @typeName(T)),
        }
    }

    /// Returns true when a row is available.
    pub fn step(self: *Stmt) !bool {
        return switch (sqlite3_step(self.s)) {
            SQLITE_ROW => true,
            SQLITE_DONE => false,
            else => {
                std.log.err("sqlite step: {s}", .{sqlite3_errmsg(self.db.h)});
                return error.SqliteStep;
            },
        };
    }

    pub fn int(self: *Stmt, col: usize) i64 {
        return sqlite3_column_int64(self.s, @intCast(col));
    }

    /// Valid until the next step/deinit.
    pub fn text(self: *Stmt, col: usize) []const u8 {
        const p = sqlite3_column_text(self.s, @intCast(col)) orelse return "";
        const n = sqlite3_column_bytes(self.s, @intCast(col));
        return p[0..@intCast(n)];
    }

    pub fn deinit(self: *Stmt) void {
        _ = sqlite3_finalize(self.s);
    }
};
