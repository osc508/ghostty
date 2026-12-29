//! Reads messages from OSC 508 sequences, which may be split into chunks
//! (§3.3) or arrive partway through a synchronized frame (§8.5).

const std = @import("std");
const Allocator = std.mem.Allocator;
const sessionpkg = @import("session.zig");
const Session = sessionpkg.Session;
const Message = sessionpkg.Message;

const log = std.log.scoped(.osc508);

/// The longest gap between one chunk of a message and the next. The whole
/// message may take longer.
const chunk_timeout_ms = 1 * std.time.ms_per_s;

/// The most to hold back while output is synchronized. A program that
/// sends more than this in one frame gets its updates applied early.
const max_held_bytes = 2 * 1024 * 1024;

const max_encoded_bytes = std.base64.standard.Encoder.calcSize(sessionpkg.max_message_bytes);

/// One OSC 508 sequence.
pub const Sequence = struct {
    /// The length from ESC to the end of the terminator.
    len: usize,
    params: []const u8,
    payload: []const u8,

    const Kind = enum { update, clear, announce };

    const Params = struct {
        kind: Kind,
        id: ?u31 = null,
        /// Which chunk of the message this is. Null if it isn't in chunks.
        index: ?u32 = null,
        more: bool = false,
        full: bool = false,
        /// The session key (§6.2), or empty if there isn't one.
        key: []const u8 = "",

        fn parse(text: []const u8) ?Params {
            var kind: ?Kind = null;
            var result: Params = .{ .kind = undefined };
            var it = std.mem.splitScalar(u8, text, ':');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const value = pair[eq + 1 ..];
                // Every key we know is one letter, and the rest are ignored.
                if (eq != 1) continue;
                switch (pair[0]) {
                    't' => kind = std.meta.stringToEnum(Kind, value),
                    'i' => result.id = digits(u31, value),
                    'n' => result.index = digits(u32, value),
                    'm' => result.more = std.mem.eql(u8, value, "1"),
                    'f' => result.full = std.mem.eql(u8, value, "1"),
                    'k' => result.key = value,
                    else => {},
                }
            }
            result.kind = kind orelse return null;
            if (result.kind != .update) result.full = false;
            return result;
        }

        /// `parseInt` would also take a sign and underscores.
        fn digits(comptime T: type, text: []const u8) ?T {
            for (text) |c| if (!std.ascii.isDigit(c)) return null;
            return std.fmt.parseInt(T, text, 10) catch null;
        }
    };
};

/// Turns OSC 508 sequences into messages for a session, putting chunks back
/// together and keeping updates in step with synchronized frames.
pub const Inband = struct {
    gpa: Allocator,
    partial: ?Partial = null,
    synchronized: bool = false,
    held: std.ArrayList(Held) = .empty,
    held_bytes: usize = 0,

    const Partial = struct {
        params: Sequence.Params,
        /// The index the next chunk must have.
        next: u32,
        /// When the last chunk arrived.
        last: u64,
        encoded: std.ArrayList(u8),
    };

    /// A whole message, waiting for its frame to be shown (§8.5). The JSON
    /// is owned.
    const Held = struct { message: Message, at: u64 };

    pub fn init(gpa: Allocator) Inband {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Inband) void {
        self.reset();
        self.held.deinit(self.gpa);
        self.* = undefined;
    }

    /// Forget everything unfinished. Call this whenever a session starts
    /// or ends.
    pub fn reset(self: *Inband) void {
        self.dropPartial();
        for (self.held.items) |held| self.freeMessage(held.message);
        self.held.clearRetainingCapacity();
        self.held_bytes = 0;
    }

    /// Drop the unfinished message. Whatever is still to come of it is
    /// dropped too, since its chunks no longer have the index we expect.
    fn dropPartial(self: *Inband) void {
        if (self.partial) |*partial| partial.encoded.deinit(self.gpa);
        self.partial = null;
    }

    fn freeMessage(self: *Inband, message: Message) void {
        switch (message) {
            .update => |v| self.gpa.free(v.json),
            .announce => |json| self.gpa.free(json),
            .clear => {},
        }
    }

    /// Follow DEC mode 2026. Leaving it applies the updates held back.
    pub fn setSynchronized(self: *Inband, session: *Session, enabled: bool) Allocator.Error!void {
        self.synchronized = enabled;
        if (!enabled) try self.flush(session);
    }

    fn flush(self: *Inband, session: *Session) Allocator.Error!void {
        defer {
            for (self.held.items) |held| self.freeMessage(held.message);
            self.held.clearRetainingCapacity();
            self.held_bytes = 0;
        }
        for (self.held.items) |held| try session.receive(held.message, held.at);
    }

    pub fn sequence(
        self: *Inband,
        session: *Session,
        seq: Sequence,
        now: u64,
    ) Allocator.Error!void {
        // A sequence without the session key is text that was only printed,
        // such as a file or a log that contains one. It's as if it wasn't
        // there, so it doesn't interrupt a message in chunks either (§6.2).
        if (!session.enabled) return;
        const params = Sequence.Params.parse(seq.params) orelse return;
        if (!session.key.matches(params.key)) return;

        const message = try self.assemble(seq, params, now) orelse {
            if (self.partial) |p| if (p.params.full) session.arriving(now);
            return;
        };
        if (self.synchronized) {
            errdefer self.freeMessage(message);
            try self.held.append(self.gpa, .{ .message = message, .at = now });
            self.held_bytes += switch (message) {
                .update => |v| v.json.len,
                .announce => |json| json.len,
                .clear => 0,
            };
            if (message == .update and message.update.full) session.arriving(now);
            if (self.held_bytes > max_held_bytes) try self.flush(session);
            return;
        }
        defer self.freeMessage(message);
        try session.receive(message, now);
    }

    /// Returns the message this sequence completes, if it does. The caller
    /// owns its JSON.
    fn assemble(self: *Inband, seq: Sequence, params: Sequence.Params, now: u64) Allocator.Error!?Message {
        // Any sequence that doesn't continue an unfinished message
        // discards it (§3.3).
        if (self.partial) |p| {
            if (params.id == null or
                p.params.id != params.id or
                p.params.kind != params.kind or
                p.params.full != params.full or
                params.index != p.next or
                now - p.last > chunk_timeout_ms) self.dropPartial();
        }

        // Chunks need an id and an index, and only the first can start a
        // message. A message in one sequence can leave both out.
        const chunked = params.more or params.index != null;
        if (chunked and self.partial == null) {
            if (params.id == null or params.index != 0) return null;
        }

        const so_far = if (self.partial) |p| p.encoded.items.len else 0;
        if (seq.len > sessionpkg.max_sequence_bytes or
            so_far + seq.payload.len > max_encoded_bytes)
        {
            log.warn("discarded an oversized message", .{});
            self.dropPartial();
            return null;
        }

        if (params.more) {
            if (self.partial == null) self.partial = .{
                .params = params,
                .next = 0,
                .last = now,
                .encoded = .empty,
            };
            const partial = &self.partial.?;
            partial.last = now;
            partial.next += 1;
            try partial.encoded.appendSlice(self.gpa, seq.payload);
            return null;
        }

        defer self.dropPartial();
        if (params.kind == .clear) return .clear;
        const encoded = if (self.partial) |*partial| encoded: {
            try partial.encoded.appendSlice(self.gpa, seq.payload);
            break :encoded partial.encoded.items;
        } else seq.payload;

        const json = try decode(self.gpa, encoded) orelse {
            log.warn("discarded a message that isn't base64", .{});
            return null;
        };
        return switch (params.kind) {
            .update => .{ .update = .{ .json = json, .full = params.full } },
            .announce => .{ .announce = json },
            .clear => unreachable,
        };
    }
};

/// Decode base64 with or without padding.
fn decode(gpa: Allocator, encoded: []const u8) Allocator.Error!?[]u8 {
    const trimmed = std.mem.trimEnd(u8, encoded, "=");
    const decoder = std.base64.standard_no_pad.Decoder;
    const len = decoder.calcSizeForSlice(trimmed) catch return null;
    if (len > sessionpkg.max_message_bytes) return null;
    const result = try gpa.alloc(u8, len);
    decoder.decode(result, trimmed) catch {
        gpa.free(result);
        return null;
    };
    return result;
}

const testing = std.testing;

const test_full =
    \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[{"id":1,"role":"group","label":"hello"}]}
;
const test_encoded = encoded: {
    @setEvalBranchQuota(100_000);
    var buf: [std.base64.standard.Encoder.calcSize(test_full.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&buf, test_full);
    const final = buf;
    break :encoded &final;
};

const Rig = struct {
    inband: Inband,
    session: Session,
    now: u64 = 0,

    fn init() !Rig {
        var session: Session = .init(testing.allocator, .{});
        errdefer session.deinit();
        try session.setWanted(true, 0);
        try session.enable(.for_tests, 0);
        session.clearReplies();
        return .{ .inband = .init(testing.allocator), .session = session };
    }

    fn deinit(self: *Rig) void {
        self.inband.deinit();
        self.session.deinit();
    }

    /// Sends a sequence with the session key.
    fn send(self: *Rig, params: []const u8, payload: []const u8) !void {
        var buf: [128]u8 = undefined;
        try self.sendExactly(try std.fmt.bufPrint(&buf, "{s}:k=12345.54321.33333", .{params}), payload);
    }

    fn sendExactly(self: *Rig, params: []const u8, payload: []const u8) !void {
        try self.inband.sequence(&self.session, .{
            .len = "\x1b]508;;\x1b\\".len + params.len + payload.len,
            .params = params,
            .payload = payload,
        }, self.now);
    }

    fn hasTree(self: *const Rig) bool {
        return self.session.tree != null;
    }
};

test "an update in one sequence, with or without padding" {
    for ([_][]const u8{ test_encoded, std.mem.trimEnd(u8, test_encoded, "=") }) |encoded| {
        var rig: Rig = try .init();
        defer rig.deinit();
        try rig.send("t=update:f=1:later=x:bad", encoded);
        try testing.expect(rig.hasTree());
        try rig.send("t=clear", "");
        try testing.expect(!rig.hasTree());
    }
}

test "sequences outside a session are ignored" {
    var rig: Rig = try .init();
    defer rig.deinit();
    rig.session.end();
    try rig.send("t=update:f=1:i=1:n=0:m=1", test_encoded[0..20]);
    try testing.expect(rig.inband.partial == null);
}

test "sequences without the session's key are ignored" {
    var rig: Rig = try .init();
    defer rig.deinit();
    try rig.sendExactly("t=update:f=1", test_encoded);
    try rig.sendExactly("t=update:f=1:k=1.1.1", test_encoded);
    try testing.expect(!rig.hasTree());

    // They don't interrupt anything, hold off a retry or ask for a new tree.
    try rig.send("t=update:f=1:i=7:n=0:m=1", test_encoded[0..31]);
    try rig.sendExactly("t=clear", "");
    try rig.sendExactly("t=update:f=1:i=7:n=1", "AAAA");
    try rig.send("t=update:f=1:i=7:n=1", test_encoded[31..]);
    try testing.expect(rig.hasTree());
    try rig.sendExactly("t=clear", "");
    try rig.sendExactly("t=update", "eyJzZXEiOjl9"); // {"seq":9}
    try testing.expect(rig.hasTree());
    try testing.expectEqual(0, rig.session.replies.items.len);

    // Each session has its own.
    try rig.session.enable(.{ .parts = .{ 1, 2, 3 } }, 0);
    try rig.send("t=update:f=1", test_encoded);
    try testing.expect(!rig.hasTree());
    try rig.sendExactly("t=update:f=1:k=1.2.3", test_encoded);
    try testing.expect(rig.hasTree());
}

test "chunks are joined before decoding" {
    var rig: Rig = try .init();
    defer rig.deinit();
    try rig.send("t=update:f=1:i=7:n=0:m=1", test_encoded[0..31]);
    try testing.expect(!rig.hasTree());
    try rig.send("t=update:f=1:i=7:n=1", test_encoded[31..]);
    try testing.expect(rig.hasTree());
}

test "chunks out of order, missing or without an index are discarded" {
    const Chunk = struct { []const u8, []const u8 };
    const a = test_encoded[0..32];
    const b = test_encoded[32..64];
    const c = test_encoded[64..];
    for ([_][]const Chunk{
        // The middle one is missing.
        &.{ .{ "t=update:f=1:i=7:n=0:m=1", a }, .{ "t=update:f=1:i=7:n=2", c } },
        // The first one is missing.
        &.{ .{ "t=update:f=1:i=7:n=1:m=1", b }, .{ "t=update:f=1:i=7:n=2", c } },
        // Only the last one came, and it could pass for a whole message.
        &.{.{ "t=update:f=1:i=7:n=2", test_encoded }},
        // One came twice.
        &.{
            .{ "t=update:f=1:i=7:n=0:m=1", a },
            .{ "t=update:f=1:i=7:n=0:m=1", a },
            .{ "t=update:f=1:i=7:n=2", c },
        },
        &.{ .{ "t=update:f=1:i=7:m=1", a }, .{ "t=update:f=1:i=7:n=1", test_encoded[32..] } },
    }) |chunks| {
        var rig: Rig = try .init();
        defer rig.deinit();
        for (chunks) |chunk| try rig.send(chunk[0], chunk[1]);
        try testing.expect(!rig.hasTree());
        try testing.expect(rig.inband.partial == null);
        // None of it counts as a broken tree.
        try testing.expectEqual(0, rig.session.bad_trees);
    }
}

test "interrupted and late chunks are discarded" {
    var rig: Rig = try .init();
    defer rig.deinit();
    try rig.send("t=update:f=1:i=7:n=0:m=1", test_encoded[0..32]);
    try rig.send("t=announce:i=8", "e30=");
    try rig.send("t=update:f=1:i=7:n=1", test_encoded[32..]);
    try testing.expect(!rig.hasTree());

    try rig.send("t=update:f=1:i=7:n=0:m=1", test_encoded[0..32]);
    rig.now += 1100;
    try rig.send("t=update:f=1:i=7:n=1", test_encoded[32..]);
    try testing.expect(!rig.hasTree());
    // The leftovers aren't mistaken for broken trees.
    try testing.expectEqual(0, rig.session.bad_trees);

    // The limit is on each gap, not the whole message.
    try rig.send("t=update:f=1:i=7:n=0:m=1", test_encoded[0..32]);
    rig.now += 900;
    try rig.send("t=update:f=1:i=7:n=1:m=1", test_encoded[32..64]);
    rig.now += 900;
    try rig.send("t=update:f=1:i=7:n=2", test_encoded[64..]);
    try testing.expect(rig.hasTree());
}

test "oversized messages are discarded" {
    var rig: Rig = try .init();
    defer rig.deinit();
    const big = try testing.allocator.alloc(u8, 4000);
    defer testing.allocator.free(big);
    @memset(big, 'A');
    for (0..max_encoded_bytes / big.len + 1) |i| {
        var buf: [64]u8 = undefined;
        try rig.send(try std.fmt.bufPrint(&buf, "t=update:f=1:i=7:n={}:m=1", .{i}), big);
    }
    try testing.expect(rig.inband.partial == null);

    try rig.inband.sequence(&rig.session, .{
        .len = sessionpkg.max_sequence_bytes + 1,
        .params = "t=update:f=1:k=12345.54321.33333",
        .payload = test_encoded,
    }, 0);
    try testing.expect(!rig.hasTree());
}

test "the full flag must match the payload" {
    var rig: Rig = try .init();
    defer rig.deinit();
    try rig.send("t=update", test_encoded);
    try testing.expect(!rig.hasTree());
    try rig.send("t=update:f=1", test_encoded);
    try rig.send("t=update:f=1", "eyJzZXEiOjJ9"); // {"seq":2}
    try testing.expectEqual(1, rig.session.tree.?.seq);
}

test "only a full update arriving holds off the retry" {
    for ([_]struct { []const u8, bool }{
        .{ "t=update:f=1:i=1:n=0:m=1", false },
        .{ "t=update:i=1:n=0:m=1", true },
    }) |case| {
        var rig: Rig = try .init();
        defer rig.deinit();
        rig.now = 1900;
        try rig.send(case[0], "AAAA");
        try rig.session.poll(2500);
        try testing.expectEqual(case[1], rig.session.replies.items.len > 0);
    }
}

test "updates wait for synchronized frames" {
    var rig: Rig = try .init();
    defer rig.deinit();
    try rig.inband.setSynchronized(&rig.session, true);
    try rig.send("t=update:f=1", test_encoded);
    try testing.expect(!rig.hasTree());
    try rig.inband.setSynchronized(&rig.session, false);
    try testing.expect(rig.hasTree());
}
