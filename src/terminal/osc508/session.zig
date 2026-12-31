//! One program's OSC 508 session (§6).
//!
//! Nothing here reads a clock. Every function that depends on time takes
//! `now`, in milliseconds on any clock that never goes backwards.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const treepkg = @import("tree.zig");
const Tree = treepkg.Tree;
const Update = treepkg.Update;

const log = std.log.scoped(.osc508);

pub const version = 1;

/// The largest single sequence we accept, from ESC to ST inclusive.
pub const max_sequence_bytes = 4096;

/// The largest message we accept, as decoded JSON.
pub const max_message_bytes = 1024 * 1024;

/// How long to wait for the full update a demand asks for before asking
/// again. This doubles each time, up to the maximum (§8.4).
const demand_retry_ms = 2 * std.time.ms_per_s;
const max_demand_retry_ms = 60 * std.time.ms_per_s;

/// How long to leave a program that sent a bad full update before asking
/// for another, and how many times to do so in one session. It would most
/// likely build the same tree again, so asking at once would loop forever.
const bad_tree_retry_ms = 10 * std.time.ms_per_s;
const bad_tree_tries = 3;

/// Limits how often a program's announcements are passed on (§12.7).
const Limiter = struct {
    /// When the current second began, and how many were passed on in it.
    start: u64 = 0,
    count: usize = 0,

    const per_second = 4;

    /// Whether another one can be passed on now. If so, it counts.
    fn take(self: *Limiter, now: u64) bool {
        if (now >= self.next()) self.* = .{ .start = now };
        if (self.count >= per_second) return false;
        self.count += 1;
        return true;
    }

    /// When the current second is over.
    fn next(self: *const Limiter) u64 {
        return self.start +| std.time.ms_per_s;
    }
};

/// What the terminal supports, sent as part of the capabilities (§5.1).
pub const Flags = packed struct(u3) {
    numeric_actions: bool = false,
    text_actions: bool = false,
    bounds: bool = false,
};

/// Tells the program that started a session from text that is only printed,
/// such as a file or a log. It's sent to the program with the capabilities,
/// where printed text can't see it, and every sequence has to repeat it
/// (§6.2). Never log it or show it.
pub const Key = struct {
    parts: [3]u16,

    pub const for_tests: Key = .{ .parts = .{ 12345, 54321, 33333 } };

    /// The longest key as text.
    const max_len = "65535.65535.65535".len;

    /// A new key. No part of one is 0, because an empty parameter counts as
    /// 0 (§5).
    pub fn random(io: std.Io) std.Io.RandomSecureError!Key {
        while (true) {
            var parts: [3]u16 = undefined;
            try io.randomSecure(@ptrCast(&parts));
            if (std.mem.indexOfScalar(u16, &parts, 0) == null) return .{ .parts = parts };
        }
    }

    /// Whether `text` is this key, written exactly as it should be.
    pub fn matches(self: Key, text: []const u8) bool {
        var buf: [max_len]u8 = undefined;
        const want = std.fmt.bufPrint(&buf, "{}.{}.{}", .{
            self.parts[0], self.parts[1], self.parts[2],
        }) catch unreachable;
        return std.mem.eql(u8, want, text);
    }
};

/// The actions without parameters, and their codes on the wire (§9.1).
pub const Standard = enum(u16) {
    click = 1,
    focus = 2,
    expand = 3,
    collapse = 4,
    increment = 5,
    decrement = 6,
    scroll_into_view = 7,
    scroll_up = 8,
    scroll_down = 9,
    show_context_menu = 10,
    dismiss = 11,
};

const custom_action_code = 12;

/// Something a consumer asks a node to do.
pub const Action = union(enum) {
    standard: Standard,
    custom: u16,
    set_value: []const u8,
    set_number: f64,
    set_selection: treepkg.Selection,

    /// Read an action from JSON with `do` and `data`, the form the app
    /// runtime passes it in. Returns null if it isn't one. Strings may
    /// point into `json`.
    pub fn parse(arena: Allocator, json: []const u8) Allocator.Error!?Action {
        const Wire = struct {
            do: []const u8,
            data: struct {
                id: ?u16 = null,
                value: ?[]const u8 = null,
                num: ?f64 = null,
                anchor: ?u32 = null,
                focus: ?u32 = null,
            } = .{},
        };
        const wire = std.json.parseFromSliceLeaky(Wire, arena, json, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        if (std.meta.stringToEnum(Standard, wire.do)) |v| return .{ .standard = v };
        if (std.mem.eql(u8, wire.do, "custom")) return .{ .custom = wire.data.id orelse return null };
        if (std.mem.eql(u8, wire.do, "set_value")) {
            if (wire.data.value) |v| return .{ .set_value = v };
            return .{ .set_number = wire.data.num orelse return null };
        }
        if (std.mem.eql(u8, wire.do, "set_selection")) return .{ .set_selection = .{
            .anchor = wire.data.anchor orelse return null,
            .focus = wire.data.focus orelse return null,
        } };
        return null;
    }

    /// The name nodes list this action by, or null for a custom action.
    fn name(self: Action) ?[]const u8 {
        return switch (self) {
            .standard => |v| @tagName(v),
            .custom => null,
            .set_value, .set_number => "set_value",
            .set_selection => "set_selection",
        };
    }

    /// Whether it has to be sent as an OSC, which a program opts in to.
    fn isText(self: Action) bool {
        return switch (self) {
            .standard, .custom => false,
            .set_value, .set_number, .set_selection => true,
        };
    }

    fn writeData(self: Action, jw: *std.json.Stringify) !void {
        switch (self) {
            .standard => unreachable,
            .custom => |id| try jw.write(.{ .id = id }),
            .set_value => |value| try jw.write(.{ .value = value }),
            .set_number => |num| try jw.write(.{ .num = num }),
            .set_selection => |sel| try jw.write(sel),
        }
    }
};

/// A message to the program (§5).
pub const Reply = union(enum) {
    capabilities: struct { flags: Flags, key: Key },
    /// Whether it's resynchronising after a rejected update (reason 1),
    /// rather than a consumer starting to want trees (reason 0) (§5).
    demand: bool,
    idle,
    action: struct { node: u32, action: Action },

    /// Write this as escape sequences (§3.2, §9.3).
    pub fn encode(self: Reply, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .capabilities => |v| try writer.print("\x1b[?508;1;{};{};{};{};{};{};{};{}y", .{
                version,
                max_sequence_bytes / 1024,
                max_message_bytes / 1024,
                treepkg.max_nodes,
                @as(u3, @bitCast(v.flags)),
                v.key.parts[0],
                v.key.parts[1],
                v.key.parts[2],
            }),
            .demand => |resync| try writer.writeAll(if (resync) "\x1b[?508;2;1y" else "\x1b[?508;2y"),
            .idle => try writer.writeAll("\x1b[?508;3y"),
            .action => |v| switch (v.action) {
                // Some parsers clamp parameters to 16 bits, so ids are
                // sent as two.
                .standard => |action| try writer.print("\x1b[?508;4;{};{};{}y", .{
                    v.node >> 16, v.node & 0xffff, @backingInt(action),
                }),
                .custom => |id| try writer.print("\x1b[?508;4;{};{};{};{}y", .{
                    v.node >> 16, v.node & 0xffff, custom_action_code, id,
                }),
                else => {
                    try writer.print("\x1b]508;t=action:node={}:do={s};", .{
                        v.node, v.action.name().?,
                    });
                    try self.encodeBase64Data(writer);
                    try writer.writeAll("\x1b\\");
                },
            },
        }
    }

    fn encodeBase64Data(self: Reply, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        // Encode three bytes at a time, so no allocation is needed
        // however long the value is.
        var buf: [3 * 64]u8 = undefined;
        var base64: Base64Writer = .{ .out = writer, .interface = .{
            .vtable = &.{ .drain = Base64Writer.drain },
            .buffer = &buf,
        } };
        var jw: std.json.Stringify = .{ .writer = &base64.interface };
        try self.action.action.writeData(&jw);
        try base64.finish();
    }
};

/// Encodes everything written to it as base64.
const Base64Writer = struct {
    out: *std.Io.Writer,
    interface: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Base64Writer = @alignCast(@fieldParentPtr("interface", w));
        // Only whole groups of three can be encoded before the end.
        const whole = w.end - w.end % 3;
        try std.base64.standard.Encoder.encodeWriter(self.out, w.buffer[0..whole]);
        const left = w.end - whole;
        std.mem.copyForwards(u8, w.buffer[0..left], w.buffer[whole..w.end]);
        w.end = left;

        const source = for (data[0 .. data.len - 1]) |d| {
            if (d.len > 0) break d;
        } else if (splat > 0) data[data.len - 1] else "";
        const n = @min(source.len, w.buffer.len - w.end);
        @memcpy(w.buffer[w.end..][0..n], source[0..n]);
        w.end += n;
        return n;
    }

    fn finish(self: *Base64Writer) std.Io.Writer.Error!void {
        const w = &self.interface;
        try std.base64.standard.Encoder.encodeWriter(self.out, w.buffer[0..w.end]);
        w.end = 0;
    }
};

/// Something to say that has no node (§4).
pub const Announcement = struct {
    text: []const u8,
    assertive: bool,
};

/// A message from the program, reassembled and decoded.
pub const Message = union(enum) {
    update: struct {
        json: []const u8,
        /// Whether the sequence said it's full (§3.1). It's discarded if
        /// the JSON doesn't agree.
        full: bool,
    },
    clear,
    announce: []const u8,
};

/// Which actions the program can be sent.
pub const Accepts = struct {
    numeric: bool = false,
    text: bool = false,
};

pub const Session = struct {
    gpa: Allocator,
    flags: Flags,
    enabled: bool = false,
    /// What every sequence has to repeat. Only set while enabled.
    key: Key = undefined,
    accepts: Accepts = .{},
    /// Whether a consumer is attached. This outlives each session.
    wanted: bool = false,
    tree: ?Tree = null,
    /// Counts changes to `tree`, so a consumer can tell whether the one it
    /// has is still current.
    generation: u64 = 0,
    waiting: ?Waiting = null,
    bad_trees: usize = 0,
    replies: std.ArrayList(Reply) = .empty,
    announcements: std.ArrayList(Announcement) = .empty,
    announce_limit: Limiter = .{},
    /// The latest polite and the latest assertive announcement over the limit.
    /// They're passed on when the second is over, so that what a burst ends
    /// with is heard.
    held: [2]?Announcement = .{ null, null },

    /// Waiting for a full update. Incremental ones are ignored meanwhile,
    /// so those already on their way don't each ask for another.
    const Waiting = struct {
        /// When to ask again, if ever.
        retry_at: ?u64,
        delay: u64,
        /// The reason to give when asking again.
        resync: bool,
    };

    pub fn init(gpa: Allocator, flags: Flags) Session {
        return .{ .gpa = gpa, .flags = flags };
    }

    pub fn deinit(self: *Session) void {
        self.end();
        self.replies.deinit(self.gpa);
        self.announcements.deinit(self.gpa);
        self.* = undefined;
    }

    /// Start a session, replacing any that the last program left behind.
    /// The action modes start off, so a program is never sent an OSC
    /// because one that crashed asked for them (§6.2). Every session needs a
    /// new key, also if the mode was already set.
    pub fn enable(self: *Session, key: Key, now: u64) Allocator.Error!void {
        self.end();
        try self.replies.append(self.gpa, .{ .capabilities = .{ .flags = self.flags, .key = key } });
        self.key = key;
        self.enabled = true;
        if (self.wanted) try self.demand(demand_retry_ms, now, false);
    }

    /// End the session and drop the tree. The program isn't told: it has
    /// usually gone, and a shell would take a reply for typing (§6.5).
    pub fn end(self: *Session) void {
        self.enabled = false;
        self.accepts = .{};
        self.setTree(null);
        self.waiting = null;
        self.bad_trees = 0;
        self.clearReplies();
        self.clearAnnouncements();
        for (&self.held) |*held| if (held.*) |a| {
            self.gpa.free(a.text);
            held.* = null;
        };
    }

    /// Ignored outside a session.
    pub fn setAccepts(self: *Session, accepts: Accepts) void {
        if (self.enabled) self.accepts = accepts;
    }

    /// Say whether any consumer wants trees, which sends a demand or idle
    /// when that changes (§6.3).
    pub fn setWanted(self: *Session, wanted: bool, now: u64) Allocator.Error!void {
        if (self.wanted == wanted) return;
        self.wanted = wanted;
        if (!self.enabled) return;
        if (wanted) {
            try self.demand(demand_retry_ms, now, false);
        } else {
            self.waiting = null;
            try self.replies.append(self.gpa, .idle);
        }
    }

    fn demand(self: *Session, delay: u64, now: u64, resync: bool) Allocator.Error!void {
        self.waiting = .{ .retry_at = now + delay, .delay = delay, .resync = resync };
        try self.replies.append(self.gpa, .{ .demand = resync });
    }

    /// Ask again for a full update that's overdue, and pass on announcements
    /// that were held back. Call this every second or so while a session is
    /// enabled, and at `heldUntil`.
    pub fn poll(self: *Session, now: u64) Allocator.Error!void {
        try self.releaseHeld(now);
        const waiting = self.waiting orelse return;
        if (now < waiting.retry_at orelse return) return;
        try self.demand(@min(waiting.delay * 2, max_demand_retry_ms), now, waiting.resync);
    }

    /// Part of a full update has arrived, so it isn't overdue yet. If the
    /// rest never comes, the retry still does.
    pub fn arriving(self: *Session, now: u64) void {
        const waiting = if (self.waiting) |*v| v else return;
        const at = waiting.retry_at orelse return;
        waiting.retry_at = @max(at, now + demand_retry_ms);
    }

    pub fn receive(self: *Session, message: Message, now: u64) Allocator.Error!void {
        if (!self.enabled) return;
        switch (message) {
            .update => |v| try self.update(v.json, v.full, now),
            .clear => {
                self.setTree(null);
                self.waiting = null;
            },
            .announce => |json| try self.announce(json, now),
        }
    }

    fn update(
        self: *Session,
        json: []const u8,
        flagged: bool,
        now: u64,
    ) Allocator.Error!void {
        var arena: ArenaAllocator = .init(self.gpa);
        defer arena.deinit();

        const parsed: treepkg.Error!Update = Update.parse(arena.allocator(), json) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // As if it never came: the tree stays, and so does the retry.
            error.Incomplete => return log.warn("discarded an update that isn't JSON", .{}),
            else => |e| e,
        };
        const full = if (parsed) |v| v.full else |_| flagged;
        if (flagged != full) {
            log.warn("rejected update: f doesn't match full", .{});
            return;
        }

        // Until the full update comes, only a full one can be used.
        if (!full and self.waiting != null) return;

        const result: treepkg.Error!Tree = if (parsed) |v| Tree.apply(
            self.gpa,
            if (self.tree) |*t| t else null,
            &v,
        ) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => |e| e,
        } else |err| err;

        if (result) |tree| {
            if (full) self.waiting = null;
            self.setTree(tree);
        } else |err| {
            // Never log what's in the tree (§12.4).
            log.warn("rejected update full={} err={}", .{ full, err });
            if (full) {
                self.setTree(null);
                self.bad_trees += 1;
                self.waiting = .{
                    .retry_at = if (self.wanted and self.bad_trees <= bad_tree_tries)
                        now + bad_tree_retry_ms
                    else
                        null,
                    .delay = bad_tree_retry_ms,
                    .resync = true,
                };
            } else if (self.wanted) try self.demand(demand_retry_ms, now, true);
        }
    }

    fn announce(self: *Session, json: []const u8, now: u64) Allocator.Error!void {
        var arena: ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const payload = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{
            .duplicate_field_behavior = .use_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return log.warn("discarded an announcement that isn't JSON", .{}),
        };
        const sent: std.json.Value = if (payload == .object) payload.object.get("text") orelse .null else .null;
        if (sent != .string) return log.warn("rejected an announcement without text", .{});
        const text = treepkg.cleanText(arena.allocator(), sent.string) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return log.warn("rejected announcement err={}", .{err}),
        };
        const priority: std.json.Value = payload.object.get("priority") orelse .null;
        const assertive = priority == .string and std.mem.eql(u8, priority.string, "assertive");

        // What was held back came first.
        try self.releaseHeld(now);
        try self.announcements.ensureUnusedCapacity(self.gpa, 1);
        const announcement: Announcement = .{
            .text = try self.gpa.dupe(u8, text),
            .assertive = assertive,
        };
        if (self.announce_limit.take(now)) {
            self.announcements.appendAssumeCapacity(announcement);
        } else {
            const held = &self.held[@intFromBool(assertive)];
            if (held.*) |old| self.gpa.free(old.text);
            held.* = announcement;
        }
    }

    /// When to call `poll` for an announcement that's held back, or null if
    /// there's none.
    pub fn heldUntil(self: *const Session) ?u64 {
        for (self.held) |held| if (held != null) return self.announce_limit.next();
        return null;
    }

    /// Pass on the announcements that were held back, once the second is over.
    /// The assertive one goes first.
    fn releaseHeld(self: *Session, now: u64) Allocator.Error!void {
        if (now < self.heldUntil() orelse return) return;
        try self.announcements.ensureUnusedCapacity(self.gpa, self.held.len);
        for ([_]usize{ 1, 0 }) |i| {
            const announcement = self.held[i] orelse continue;
            _ = self.announce_limit.take(now);
            self.announcements.appendAssumeCapacity(announcement);
            self.held[i] = null;
        }
    }

    /// Whether the tree has the node, the node lists the action, and the
    /// program can receive it (§9).
    pub fn canAct(self: *const Session, id: u32, action: Action) bool {
        const tree = if (self.tree) |*t| t else return false;
        const node = tree.get(id) orelse return false;
        if (!(if (action.isText()) self.accepts.text else self.accepts.numeric)) return false;
        return if (action.name()) |name| node.accepts(name) else node.acceptsCustom(action.custom);
    }

    /// The text without the control characters that a value can't have
    /// (§9.3). It comes from outside the program.
    fn withoutControls(alloc: Allocator, text: []const u8, lines: bool) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = try .initCapacity(alloc, text.len);
        errdefer out.deinit(alloc);
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepointSlice()) |char| switch (std.unicode.utf8Decode(char) catch continue) {
            '\n', '\t' => if (lines) out.appendSliceAssumeCapacity(char),
            0x00...0x08, 0x0B...0x1F, 0x7F...0x9F => {},
            else => out.appendSliceAssumeCapacity(char),
        };
        return try out.toOwnedSlice(alloc);
    }

    /// Pass on an action if `canAct` allows it. Returns whether it did.
    pub fn act(self: *Session, id: u32, action: Action) Allocator.Error!bool {
        if (!self.canAct(id, action)) return false;
        if (action == .set_number and !std.math.isFinite(action.set_number)) return false;
        if (action == .set_value and !std.unicode.utf8ValidateSlice(action.set_value)) return false;
        try self.replies.ensureUnusedCapacity(self.gpa, 1);
        const owned: Action = switch (action) {
            .set_value => |value| .{ .set_value = try withoutControls(self.gpa, value, self.tree.?.get(id).?.hasLines()) },
            else => action,
        };
        self.replies.appendAssumeCapacity(.{ .action = .{ .node = id, .action = owned } });
        return true;
    }

    fn setTree(self: *Session, tree: ?Tree) void {
        if (self.tree == null and tree == null) return;
        if (self.tree) |*old| old.deinit();
        self.tree = tree;
        self.generation += 1;
    }

    /// Drop the replies, once they've been sent.
    pub fn clearReplies(self: *Session) void {
        for (self.replies.items) |reply| switch (reply) {
            .action => |v| switch (v.action) {
                .set_value => |value| self.gpa.free(value),
                else => {},
            },
            else => {},
        };
        self.replies.clearRetainingCapacity();
    }

    /// Drop the announcements, once they've been presented.
    pub fn clearAnnouncements(self: *Session) void {
        for (self.announcements.items) |a| self.gpa.free(a.text);
        self.announcements.clearRetainingCapacity();
    }
};

const testing = std.testing;

test "actions parse from JSON" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqual(Action{ .standard = .show_context_menu }, (try Action.parse(alloc, "{\"do\":\"show_context_menu\"}")).?);
    try testing.expectEqual(Action{ .custom = 3 }, (try Action.parse(alloc, "{\"do\":\"custom\",\"data\":{\"id\":3}}")).?);
    try testing.expectEqual(Action{ .set_number = 4.5 }, (try Action.parse(alloc, "{\"do\":\"set_value\",\"data\":{\"num\":4.5}}")).?);
    try testing.expectEqualStrings("é", (try Action.parse(alloc, "{\"do\":\"set_value\",\"data\":{\"value\":\"é\"}}")).?.set_value);
    try testing.expectEqual(Action{ .set_selection = .{ .anchor = 1, .focus = 2 } }, (try Action.parse(alloc, "{\"do\":\"set_selection\",\"data\":{\"anchor\":1,\"focus\":2}}")).?);
    for ([_][]const u8{ "", "{}", "{\"do\":\"explode\"}", "{\"do\":\"custom\"}", "{\"do\":\"set_selection\",\"data\":{\"anchor\":1}}" }) |json| {
        try testing.expect(try Action.parse(alloc, json) == null);
    }
}

const test_full =
    \\{"full":true,"seq":1,"root":1,"focus":2,"name":"t","nodes":[
    \\{"id":1,"role":"group","children":[2,65538]},
    \\{"id":2,"role":"textbox","value":"x","actions":["click","set_value"]},
    \\{"id":65538,"role":"button","custom_actions":[{"id":3,"label":"Stage"}]}]}
;

fn testReceive(s: *Session, json: []const u8, now: u64) !void {
    const full = std.mem.startsWith(u8, json, "{\"full\":true");
    try s.receive(.{ .update = .{ .json = json, .full = full } }, now);
}

fn testStarted() !Session {
    var s: Session = .init(testing.allocator, .{ .numeric_actions = true });
    errdefer s.deinit();
    try s.setWanted(true, 0);
    try s.enable(.for_tests, 0);
    try expectReplies(&s, "\x1b[?508;1;1;4;1024;10000;1;12345;54321;33333y\x1b[?508;2y");
    try testReceive(&s, test_full, 0);
    try testing.expect(s.tree != null);
    return s;
}

fn expectReplies(s: *Session, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (s.replies.items) |reply| try reply.encode(&out.writer);
    s.clearReplies();
    try testing.expectEqualStrings(expected, out.written());
}

test "keys are random, and compared exactly" {
    const a: Key = try .random(testing.io);
    const b: Key = try .random(testing.io);
    try testing.expect(!std.mem.eql(u16, &a.parts, &b.parts));
    for (a.parts) |part| try testing.expect(part != 0);

    const key: Key = .{ .parts = .{ 1, 65535, 20 } };
    try testing.expect(key.matches("1.65535.20"));
    for ([_][]const u8{
        "",            "1.65535",    "1.65535.2",  "1.65535.20.", "1.65535.20.1",            "01.65535.20",
        "+1.65535.20", "1.65535.21", "1;65535;20", " 1.65535.20", "65535.65535.65535.65535",
    }) |text| try testing.expect(!key.matches(text));
}

test "nothing happens before enable" {
    var s: Session = .init(testing.allocator, .{});
    defer s.deinit();
    try testReceive(&s, test_full, 0);
    try s.setWanted(true, 0);
    try testing.expect(s.tree == null);
    try expectReplies(&s, "");
}

test "consumers coming and going send demand and idle" {
    var s: Session = .init(testing.allocator, .{});
    defer s.deinit();
    try s.enable(.for_tests, 0);
    s.clearReplies();
    try s.setWanted(true, 0);
    try s.setWanted(true, 0);
    try s.setWanted(false, 0);
    try expectReplies(&s, "\x1b[?508;2y\x1b[?508;3y");
}

test "a gap asks once, then less and less often" {
    var s = try testStarted();
    defer s.deinit();
    for ([_][]const u8{ "{\"seq\":3}", "{\"seq\":4}", "{\"seq\":5}" }) |json| try testReceive(&s, json, 0);
    try expectReplies(&s, "\x1b[?508;2;1y");
    try testing.expectEqual(1, s.tree.?.seq);

    var asked: std.ArrayList(u64) = .empty;
    defer asked.deinit(testing.allocator);
    for (0..200) |second| {
        try s.poll(second * 1000);
        if (s.replies.items.len > 0) try asked.append(testing.allocator, second);
        s.clearReplies();
    }
    try testing.expectEqualSlices(u64, &.{ 2, 6, 14, 30, 62, 122, 182 }, asked.items);

    try testReceive(&s, test_full, 0);
    try testReceive(&s, "{\"seq\":2}", 0);
    try expectReplies(&s, "");
    try testing.expectEqual(2, s.tree.?.seq);
}

test "a bad full update does not loop" {
    var s = try testStarted();
    defer s.deinit();
    const bad = "{\"full\":true,\"seq\":2,\"root\":1,\"focus\":1,\"name\":\"t\"}";
    try testReceive(&s, bad, 0);
    try testReceive(&s, "{\"seq\":3}", 0);
    try testing.expect(s.tree == null);
    try expectReplies(&s, "");

    // A program that answers every demand with the same tree.
    var asked: std.ArrayList(u64) = .empty;
    defer asked.deinit(testing.allocator);
    for (0..600) |second| {
        try s.poll(second * 1000);
        if (s.replies.items.len == 0) continue;
        s.clearReplies();
        try asked.append(testing.allocator, second);
        try testReceive(&s, bad, second * 1000);
    }
    try testing.expectEqualSlices(u64, &.{ 10, 20, 30 }, asked.items);
    try testReceive(&s, test_full, 0);
    try testing.expect(s.tree != null);
}

test "a slow answer is not asked for again" {
    var s = try testStarted();
    defer s.deinit();
    try testReceive(&s, "{\"seq\":9}", 0);
    s.clearReplies();
    s.arriving(1900);
    try s.poll(2500);
    try expectReplies(&s, "");
    try s.poll(4000);
    try expectReplies(&s, "\x1b[?508;2;1y");
}

test "nothing is sent or kept once a session ends" {
    var s = try testStarted();
    defer s.deinit();
    s.setAccepts(.{ .numeric = true, .text = true });
    try testing.expect(try s.act(2, .{ .set_value = "y" }));
    const generation = s.generation;
    s.end();
    try s.poll(9000);
    try expectReplies(&s, "");
    try testing.expect(s.tree == null and s.generation != generation);
    try s.enable(.for_tests, 0);
    try testing.expectEqual(Accepts{}, s.accepts);
}

test "actions need a node that lists them and a program that takes them" {
    var s = try testStarted();
    defer s.deinit();
    try testing.expect(!try s.act(2, .{ .standard = .click }));
    s.setAccepts(.{ .numeric = true });
    try testing.expect(try s.act(2, .{ .standard = .click }));
    try testing.expect(try s.act(65538, .{ .custom = 3 }));
    try testing.expect(!try s.act(65538, .{ .custom = 4 }));
    try testing.expect(!try s.act(65538, .{ .standard = .click }));
    try testing.expect(!try s.act(9, .{ .standard = .click }));
    try testing.expect(!try s.act(2, .{ .set_value = "y" }));
    try expectReplies(&s, "\x1b[?508;4;0;2;1y\x1b[?508;4;1;2;12;3y");
}

test "text actions are encoded as OSC" {
    const reply: Reply = .{ .action = .{ .node = 2, .action = .{ .set_value = "cargo t" } } };
    var buf: [256]u8 = undefined;
    // The example in §9.3, with padding.
    var w: std.Io.Writer = .fixed(&buf);
    try reply.encode(&w);
    try testing.expectEqualStrings(
        "\x1b]508;t=action:node=2:do=set_value;eyJ2YWx1ZSI6ImNhcmdvIHQifQ==\x1b\\",
        w.buffered(),
    );
}

test "a value is sent without control characters" {
    const alloc = testing.allocator;
    const text = "caf\u{e9}\n\t\x1b[A\x7f\u{85}";
    for ([_]bool{ false, true }, [_][]const u8{ "caf\u{e9}[A", "caf\u{e9}\n\t[A" }) |lines, want| {
        const got = try Session.withoutControls(alloc, text, lines);
        defer alloc.free(got);
        try testing.expectEqualStrings(want, got);
    }
    var s = try testStarted();
    defer s.deinit();
    s.setAccepts(.{ .numeric = true, .text = true });
    try testing.expect(!try s.act(2, .{ .set_number = std.math.nan(f64) }));
    try testing.expect(!try s.act(2, .{ .set_value = "\xff" }));
}

test "long text actions survive base64" {
    for ([_]usize{ 190, 191, 192, 193, 5000 }) |len| {
        const value = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(value);
        for (value, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
        const reply: Reply = .{ .action = .{ .node = 2, .action = .{ .set_value = value } } };
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try reply.encode(&out.writer);

        const start = std.mem.lastIndexOfScalar(u8, out.written(), ';').? + 1;
        const encoded = out.written()[start .. out.written().len - 2];
        const decoded = try testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
        defer testing.allocator.free(decoded);
        try std.base64.standard.Decoder.decode(decoded, encoded);
        const parsed = try std.json.parseFromSlice(struct { value: []const u8 }, testing.allocator, decoded, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(value, parsed.value.value);
    }
}

fn testAnnounce(s: *Session, text: []const u8, priority: []const u8, now: u64) !void {
    var buf: [128]u8 = undefined;
    const json = try std.fmt.bufPrint(&buf, "{{\"text\":\"{s}\",\"priority\":\"{s}\"}}", .{ text, priority });
    try s.receive(.{ .announce = json }, now);
}

/// Takes the announcements, as a presenter does.
fn expectAnnounced(s: *Session, expected: []const []const u8) !void {
    defer s.clearAnnouncements();
    try testing.expectEqual(expected.len, s.announcements.items.len);
    for (s.announcements.items, expected) |a, text| try testing.expectEqualStrings(text, a.text);
}

test "the last announcement of a burst comes when the second is over" {
    var s = try testStarted();
    defer s.deinit();
    for ([_][]const u8{ "0", "1", "2", "3" }) |text| {
        try testAnnounce(&s, text, "polite", 5000);
        try testing.expect(s.heldUntil() == null);
        try expectAnnounced(&s, &.{text});
    }
    for ([_][]const u8{ "4", "5", "6" }) |text| try testAnnounce(&s, text, "polite", 5400);
    try testing.expectEqual(6000, s.heldUntil().?);
    try s.poll(5999);
    try expectAnnounced(&s, &.{});
    try s.poll(6000);
    try expectAnnounced(&s, &.{"6"});
    try testing.expect(s.heldUntil() == null);
    try s.poll(7000);
    try expectAnnounced(&s, &.{});
}

test "a held announcement comes before a new one, and counts" {
    var s = try testStarted();
    defer s.deinit();
    for ([_][]const u8{ "0", "1", "2", "3", "4" }) |text| try testAnnounce(&s, text, "polite", 5000);
    s.clearAnnouncements();
    for ([_][]const u8{ "5", "6", "7", "8" }) |text| try testAnnounce(&s, text, "polite", 6500);
    try expectAnnounced(&s, &.{ "4", "5", "6", "7" });
    try testing.expectEqual(7500, s.heldUntil().?);
    s.end();
    try testing.expect(s.heldUntil() == null);
}

test "a polite announcement doesn't replace an assertive one that's held" {
    var s = try testStarted();
    defer s.deinit();
    for ([_][]const u8{ "0", "1", "2", "3" }) |text| try testAnnounce(&s, text, "polite", 5000);
    s.clearAnnouncements();
    try testAnnounce(&s, "12 results", "polite", 5100);
    try testAnnounce(&s, "The disk is full", "assertive", 5200);
    try testAnnounce(&s, "13 results", "polite", 5300);
    try s.poll(6000);
    try testing.expect(s.announcements.items[0].assertive);
    try testing.expect(!s.announcements.items[1].assertive);
    try expectAnnounced(&s, &.{ "The disk is full", "13 results" });
}
