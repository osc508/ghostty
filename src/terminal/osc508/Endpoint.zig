//! Connects one terminal's output to an OSC 508 session. The owner
//! reports what happens in the terminal, and afterwards sends what
//! `takeReplies` returns and presents what changed.
//!
//! Times are in milliseconds on any clock that never goes backwards.

const Endpoint = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const inbandpkg = @import("inband.zig");
const sessionpkg = @import("session.zig");
const Inband = inbandpkg.Inband;
const Session = sessionpkg.Session;

/// The DEC private modes that control a session (§6.2).
pub const Mode = enum(u16) {
    session = 2508,
    numeric_actions = 2509,
    text_actions = 2510,

    pub fn fromInt(value: u16) ?Mode {
        return std.enums.fromInt(Mode, value);
    }
};

/// Where a session started, for the rules in §6.5.
pub const Context = struct {
    /// Whether the alternate screen is active.
    alt_screen: bool = false,
    /// The foreground process group. Null until the first `poll`.
    foreground: ?u64 = null,
};

session: Session,
inband: Inband,

/// Where the current session started.
context: Context = .{},

/// The tree generation last seen by `takeChanged`.
seen_generation: u64 = 0,

pub fn init(gpa: Allocator, flags: sessionpkg.Flags) Endpoint {
    return .{ .session = .init(gpa, flags), .inband = .init(gpa) };
}

pub fn deinit(self: *Endpoint) void {
    self.inband.deinit();
    self.session.deinit();
}

/// Whether the terminal has a mode at all. The action modes are left out
/// where nothing could ever ask for an action.
pub fn supports(self: *const Endpoint, mode: Mode) bool {
    return switch (mode) {
        .session => true,
        .numeric_actions => self.session.flags.numeric_actions,
        .text_actions => self.session.flags.text_actions,
    };
}

pub fn setMode(
    self: *Endpoint,
    mode: Mode,
    enabled: bool,
    context: Context,
    now: u64,
) Allocator.Error!void {
    if (!self.supports(mode)) return;
    switch (mode) {
        .session => {
            self.end();
            if (!enabled) return;
            self.context = context;
            try self.session.enable(now);
        },
        .numeric_actions => {
            var accepts = self.session.accepts;
            accepts.numeric = enabled;
            self.session.setAccepts(accepts);
        },
        .text_actions => {
            var accepts = self.session.accepts;
            accepts.text = enabled;
            self.session.setAccepts(accepts);
        },
    }
}

pub fn getMode(self: *const Endpoint, mode: Mode) bool {
    return switch (mode) {
        .session => self.session.enabled,
        .numeric_actions => self.session.accepts.numeric,
        .text_actions => self.session.accepts.text,
    };
}

/// End the session because the program is gone or the terminal was reset.
pub fn end(self: *Endpoint) void {
    self.session.end();
    self.inband.reset();
}

/// The terminal switched screens. Leaving the alternate screen ends a
/// session that started on it.
pub fn screenChanged(self: *Endpoint, alt_screen: bool) void {
    if (self.session.enabled and self.context.alt_screen and !alt_screen) self.end();
}

/// Call this as soon as a session is enabled, and then about once a second
/// while it is. `foreground` is the foreground process group, if known.
pub fn poll(self: *Endpoint, foreground: ?u64, now: u64) Allocator.Error!void {
    if (!self.session.enabled) return;
    if (self.context.foreground) |then| {
        if (foreground != then) return self.end();
    } else self.context.foreground = foreground;
    try self.session.poll(now);
}

/// The bytes to send to the program, or null if there are none. The caller
/// owns them.
pub fn takeReplies(self: *Endpoint, alloc: Allocator) Allocator.Error!?[]u8 {
    if (self.session.replies.items.len == 0) return null;
    defer self.session.clearReplies();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (self.session.replies.items) |reply| {
        reply.encode(&out.writer) catch return error.OutOfMemory;
    }
    return try out.toOwnedSlice();
}

/// Whether there's a new tree since the last call, or announcements that
/// haven't been taken.
pub fn takeChanged(self: *Endpoint) bool {
    const changed = self.session.generation != self.seen_generation;
    self.seen_generation = self.session.generation;
    return changed or self.session.announcements.items.len > 0;
}

const testing = std.testing;

const test_update: inbandpkg.Sequence = .{
    .len = 100,
    .params = "t=update:f=1",
    // {"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[{"id":1,"role":"group","actions":["click"]}]}
    .payload = "eyJmdWxsIjp0cnVlLCJzZXEiOjEsInJvb3QiOjEsImZvY3VzIjoxLCJuYW1lIjoidCIsIm5vZGVzIjpbeyJpZCI6MSwicm9sZSI6Imdyb3VwIiwiYWN0aW9ucyI6WyJjbGljayJdfV19",
};

fn testStarted(context: Context) !Endpoint {
    var e: Endpoint = .init(testing.allocator, .{});
    errdefer e.deinit();
    try e.session.setWanted(true, 0);
    try e.setMode(.session, true, context, 0);
    try e.inband.sequence(&e.session, test_update, 0);
    try testing.expect(e.session.tree != null);
    try testing.expect(e.takeChanged());
    try testing.expect(!e.takeChanged());
    const replies = (try e.takeReplies(testing.allocator)).?;
    defer testing.allocator.free(replies);
    try testing.expectEqualStrings("\x1b[?508;1;1;4;1024;10000;0y\x1b[?508;2y", replies);
    try testing.expect(try e.takeReplies(testing.allocator) == null);
    return e;
}

test "action modes aren't there unless the terminal can use them" {
    var e: Endpoint = .init(testing.allocator, .{ .numeric_actions = true });
    defer e.deinit();
    try e.setMode(.session, true, .{}, 0);
    try e.setMode(.numeric_actions, true, .{}, 0);
    try e.setMode(.text_actions, true, .{}, 0);
    try testing.expect(e.supports(.session) and e.supports(.numeric_actions));
    try testing.expect(!e.supports(.text_actions));
    try testing.expectEqual(sessionpkg.Accepts{ .numeric = true }, e.session.accepts);
}

test "action modes need a session and don't outlive it" {
    var e: Endpoint = .init(testing.allocator, .{ .numeric_actions = true, .text_actions = true });
    defer e.deinit();
    const context: Context = .{};
    try e.setMode(.numeric_actions, true, context, 0);
    try testing.expect(!e.getMode(.numeric_actions));
    try e.setMode(.session, true, context, 0);
    try e.setMode(.numeric_actions, true, context, 0);
    try e.setMode(.text_actions, true, context, 0);
    try testing.expect(e.getMode(.numeric_actions) and e.getMode(.text_actions));
    try e.setMode(.session, true, context, 0);
    try testing.expect(e.getMode(.session));
    try testing.expect(!e.getMode(.numeric_actions) and !e.getMode(.text_actions));
}

test "leaving the alternate screen ends only sessions that started on it" {
    var inline_session = try testStarted(.{});
    defer inline_session.deinit();
    inline_session.screenChanged(true);
    inline_session.screenChanged(false);
    try testing.expect(inline_session.getMode(.session));

    var fullscreen = try testStarted(.{ .alt_screen = true });
    defer fullscreen.deinit();
    fullscreen.screenChanged(true);
    try testing.expect(fullscreen.getMode(.session));
    fullscreen.screenChanged(false);
    try testing.expect(!fullscreen.getMode(.session));
    try testing.expect(fullscreen.takeChanged());
    try testing.expect(try fullscreen.takeReplies(testing.allocator) == null);
}

test "a new foreground process ends the session" {
    var e = try testStarted(.{});
    defer e.deinit();
    try e.poll(5, 0);
    try e.poll(5, 1000);
    try testing.expect(e.getMode(.session));
    try e.poll(6, 2000);
    try testing.expect(!e.getMode(.session));

    var unknown = try testStarted(.{});
    defer unknown.deinit();
    try unknown.poll(null, 0);
    try unknown.poll(6, 1000);
    try testing.expect(unknown.getMode(.session));
}
