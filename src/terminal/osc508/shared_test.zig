//! The shared examples of OSC 508 messages, copied from `tests/` in
//! https://github.com/osc508/spec, which describes the format.

const std = @import("std");
const testing = std.testing;
const Value = std.json.Value;
const Inband = @import("inband.zig").Inband;
const Session = @import("session.zig").Session;
const treepkg = @import("tree.zig");
const Tree = treepkg.Tree;

fn load(arena: std.mem.Allocator, json: []const u8) ![]const Value {
    return (try std.json.parseFromSliceLeaky(Value, arena, json, .{})).array.items;
}

fn apply(arena: std.mem.Allocator, old: ?*const Tree, json: []const u8) !Tree {
    const update = try treepkg.Update.parse(arena, json);
    return try Tree.apply(testing.allocator, old, &update);
}

/// The tree in the form the examples use.
fn asValue(arena: std.mem.Allocator, tree: *const Tree) !Value {
    const json = try std.json.Stringify.valueAlloc(arena, try tree.snapshot(arena), .{});
    var value = try std.json.parseFromSliceLeaky(Value, arena, json, .{});
    var nodes: std.json.ObjectMap = .empty;
    for (value.object.get("nodes").?.array.items) |node| {
        const id = try std.fmt.allocPrint(arena, "{}", .{node.object.get("id").?.integer});
        try nodes.put(arena, id, node);
    }
    try value.object.put(arena, "nodes", .{ .object = nodes });
    if (tree.region) |region| {
        try value.object.getPtr("region").?.object.put(arena, "cursor", .{ .integer = region.above() });
    }
    return value;
}

/// Whether `got` has what `want` lists. A field that's absent, false or
/// empty matches null.
fn matches(want: Value, got: Value) bool {
    switch (want) {
        .null => return switch (got) {
            .null => true,
            .bool => |b| !b,
            .array => |a| a.items.len == 0,
            else => false,
        },
        .object => |fields| {
            if (got != .object) return false;
            var it = fields.iterator();
            while (it.next()) |entry| {
                const value = got.object.get(entry.key_ptr.*) orelse .null;
                if (!matches(entry.value_ptr.*, value)) return false;
            }
            return true;
        },
        .array => |items| {
            if (got != .array or got.array.items.len != items.items.len) return false;
            for (items.items, got.array.items) |a, b| if (!matches(a, b)) return false;
            return true;
        },
        .bool => |b| return got == .bool and got.bool == b,
        .string => |s| return got == .string and std.mem.eql(u8, got.string, s),
        else => {
            const a = asFloat(want) orelse return false;
            return a == asFloat(got) orelse return false;
        },
    }
}

fn asFloat(value: Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => null,
    };
}

test "shared updates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failed: usize = 0;
    for (try load(arena, @embedFile("testdata/updates.json"))) |case| {
        var before: ?Tree = null;
        defer if (before) |*t| t.deinit();
        if (case.object.get("before")) |updates| for (updates.array.items) |json| {
            const next = try apply(arena, if (before) |*t| t else null, json.string);
            if (before) |*t| t.deinit();
            before = next;
        };

        const want = case.object.get("result").?.string;
        var got: []const u8 = "applied";
        var ok = true;
        if (apply(arena, if (before) |*t| t else null, case.object.get("update").?.string)) |result| {
            var tree = result;
            defer tree.deinit();
            if (case.object.get("expect")) |expect| ok = matches(expect, try asValue(arena, &tree));
        } else |err| got = if (err == error.Incomplete) "incomplete" else "rejected";
        if (!ok or !std.mem.eql(u8, want, got)) {
            std.debug.print("{s}: want {s}, got {s}\n", .{ case.object.get("name").?.string, want, got });
            failed += 1;
        }
    }
    try testing.expectEqual(0, failed);
}

test "shared messages" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failed: usize = 0;
    for (try load(arena, @embedFile("testdata/messages.json"))) |case| {
        var session: Session = .init(testing.allocator, .{});
        defer session.deinit();
        try session.setWanted(true, 0);
        try session.enable(.for_tests, 0);
        var inband: Inband = .init(testing.allocator);
        defer inband.deinit();
        var stream: Stream = .init(.{
            .allocator = testing.allocator,
            .handler = .{ .inband = &inband, .session = &session },
        });
        defer stream.deinit();
        for (case.object.get("writes").?.array.items) |write| {
            stream.handler.now += @intCast(write.object.get("after").?.integer);
            stream.nextSlice(write.object.get("bytes").?.string);
        }

        const expect = case.object.get("expect").?.object;
        const seq: Value = if (session.tree) |t| .{ .integer = @intCast(t.seq) } else .null;
        const announced = expect.get("announced").?.array.items;
        var ok = !stream.handler.failed and matches(expect.get("seq").?, seq) and
            announced.len == session.announcements.items.len;
        if (ok) for (announced, session.announcements.items) |want, got| {
            const assertive = std.mem.eql(u8, want.object.get("priority").?.string, "assertive");
            ok = ok and assertive == got.assertive and
                std.mem.eql(u8, want.object.get("text").?.string, got.text);
        };
        if (!ok) {
            std.debug.print("{s}\n", .{case.object.get("name").?.string});
            failed += 1;
        }
    }
    try testing.expectEqual(0, failed);
}

const Stream = @import("../stream.zig").Stream(Handler);

/// Passes on the OSC 508 sequences in a stream of bytes.
const Handler = struct {
    inband: *Inband,
    session: *Session,
    now: u64 = 0,
    failed: bool = false,

    const Action = @import("../stream.zig").Action;

    pub fn deinit(_: *Handler) void {}

    pub fn vt(self: *Handler, comptime action: Action.Tag, value: Action.Value(action)) void {
        if (action != .semantic_tree) return;
        self.inband.sequence(self.session, .{
            .len = value.len,
            .params = value.params,
            .payload = value.payload,
        }, self.now) catch {
            self.failed = true;
        };
    }
};
