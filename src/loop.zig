// SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT
//! Single-threaded epoll event loop. Blocks indefinitely in epoll_wait when idle:
//! no timers, no polling, zero wakeups unless an fd becomes ready.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

pub const Watch = struct {
    fd: sys.fd_t,
    cb: *const fn (w: *Watch, events: u32) void,
    /// Set when the owner is torn down; pending events for it in the current batch are skipped.
    dead: bool = false,
};

pub const IN = linux.EPOLL.IN;
pub const OUT = linux.EPOLL.OUT;
pub const RDHUP = linux.EPOLL.RDHUP;
pub const HUP = linux.EPOLL.HUP;
pub const ERR = linux.EPOLL.ERR;

const Deferred = struct { ctx: *anyopaque, f: *const fn (*anyopaque) void };

pub const Loop = struct {
    epfd: sys.fd_t,
    gpa: std.mem.Allocator,
    /// Frees postponed until the current event batch has been dispatched.
    graveyard: std.ArrayList(Deferred) = .empty,
    /// Hooks run once after every batch (used to coalesce UI pushes).
    after_batch: std.ArrayList(Deferred) = .empty,

    pub fn init(gpa: std.mem.Allocator) !Loop {
        return .{ .epfd = @intCast(try sys.check(linux.epoll_create1(linux.EPOLL.CLOEXEC))), .gpa = gpa };
    }

    pub fn add(self: *Loop, w: *Watch, events: u32) !void {
        w.dead = false;
        var ev = linux.epoll_event{ .events = events, .data = .{ .ptr = @intFromPtr(w) } };
        _ = try sys.check(linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, w.fd, &ev));
    }

    pub fn mod(self: *Loop, w: *Watch, events: u32) void {
        var ev = linux.epoll_event{ .events = events, .data = .{ .ptr = @intFromPtr(w) } };
        _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_MOD, w.fd, &ev);
    }

    /// Unregister without closing (the fd changes owner).
    pub fn forget(self: *Loop, w: *Watch) void {
        _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, w.fd, null);
        w.dead = true;
    }

    /// Unregister and close the fd, and mark the watch dead for the rest of this batch.
    pub fn remove(self: *Loop, w: *Watch) void {
        _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, w.fd, null);
        sys.close(w.fd);
        w.dead = true;
    }

    pub fn deferFree(self: *Loop, ctx: *anyopaque, f: *const fn (*anyopaque) void) void {
        self.graveyard.append(self.gpa, .{ .ctx = ctx, .f = f }) catch f(ctx);
    }

    pub fn onAfterBatch(self: *Loop, ctx: *anyopaque, f: *const fn (*anyopaque) void) !void {
        try self.after_batch.append(self.gpa, .{ .ctx = ctx, .f = f });
    }

    pub fn run(self: *Loop) void {
        var events: [64]linux.epoll_event = undefined;
        while (true) {
            const rc = linux.epoll_wait(self.epfd, &events, events.len, -1);
            const n = sys.check(rc) catch continue;
            for (events[0..n]) |ev| {
                const w: *Watch = @ptrFromInt(ev.data.ptr);
                if (w.dead) continue;
                w.cb(w, ev.events);
            }
            for (self.after_batch.items) |h| h.f(h.ctx);
            // Hooks may schedule more frees; drain until empty.
            while (self.graveyard.items.len > 0) {
                const d = self.graveyard.pop().?;
                d.f(d.ctx);
            }
        }
    }
};
