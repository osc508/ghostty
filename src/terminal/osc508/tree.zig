//! The OSC 508 tree model and how updates change it (§7 and §8 of the
//! specification).
//!
//! A tree is text that a program wrote, so nothing here trusts it: every
//! limit in §13 is enforced, and a message that breaks one is discarded
//! whole, leaving the previous tree untouched.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

pub const max_nodes = 10_000;
pub const max_depth = 64;
pub const max_children = 2000;
pub const max_text_bytes = 1024;
pub const max_value_bytes = 16 * 1024;
pub const max_custom_actions = 16;

pub const Checked = enum {
    false,
    true,
    mixed,

    /// On the wire this is a boolean or the string "mixed".
    pub fn jsonParse(
        alloc: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Checked {
        return switch (try source.nextAlloc(alloc, options.allocate orelse .alloc_if_needed)) {
            .true => .true,
            .false => .false,
            inline .string, .allocated_string => |s| if (std.mem.eql(u8, s, "mixed"))
                .mixed
            else
                error.UnexpectedToken,
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonStringify(self: Checked, jw: anytype) !void {
        switch (self) {
            .false => try jw.write(false),
            .true => try jw.write(true),
            .mixed => try jw.write("mixed"),
        }
    }
};

pub const Live = enum { off, polite, assertive };

pub const CustomAction = struct {
    id: u16,
    label: []const u8,
};

/// A caret or selection, in code points into the node's value (§7.8).
pub const Selection = struct {
    anchor: u32,
    focus: u32,
};

/// A node as sent (§7.3). Field names match the wire format.
pub const Node = struct {
    id: u32,
    role: []const u8,
    label: ?[]const u8 = null,
    value: ?[]const u8 = null,
    description: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    children: []const u32 = &.{},
    actions: []const []const u8 = &.{},
    custom_actions: []const CustomAction = &.{},
    selected: ?bool = null,
    checked: ?Checked = null,
    expanded: ?bool = null,
    pressed: ?bool = null,
    busy: bool = false,
    disabled: bool = false,
    hidden: bool = false,
    required: bool = false,
    invalid: bool = false,
    protected: bool = false,
    multiline: bool = false,
    multiselectable: bool = false,
    readonly: bool = false,
    num: ?f64 = null,
    min: ?f64 = null,
    max: ?f64 = null,
    step: ?f64 = null,
    pos: ?u32 = null,
    size: ?u32 = null,
    level: ?u32 = null,
    rows: ?u32 = null,
    cols: ?u32 = null,
    row: ?u32 = null,
    col: ?u32 = null,
    live: ?Live = null,
    labelled_by: []const u32 = &.{},
    described_by: []const u32 = &.{},
    controls: []const u32 = &.{},
    active: ?u32 = null,
    sel: ?Selection = null,
    /// `[col, row, cols, rows]` in cells, relative to the region.
    bounds: ?[4]i32 = null,
    lang: ?[]const u8 = null,

    /// Whether the node lists a standard action.
    pub fn accepts(self: *const Node, action: []const u8) bool {
        for (self.actions) |a| if (std.mem.eql(u8, a, action)) return true;
        return false;
    }

    pub fn acceptsCustom(self: *const Node, id: u16) bool {
        for (self.custom_actions) |a| if (a.id == id) return true;
        return false;
    }

    /// Enforce the limits (§13) and make the text safe to present
    /// (§12.1). Replacement text is allocated with `alloc`.
    fn sanitize(self: *Node, alloc: Allocator) (Allocator.Error || Error)!void {
        if (self.id == 0) return error.InvalidNode;
        if (self.children.len > max_children) return error.LimitExceeded;

        if (self.custom_actions.len > max_custom_actions) return error.LimitExceeded;
        if (self.custom_actions.len > 0) {
            const actions = try alloc.dupe(CustomAction, self.custom_actions);
            for (actions) |*a| {
                if (a.id == 0) return error.InvalidNode;
                a.label = try cleanText(alloc, a.label);
            }
            self.custom_actions = actions;
        }

        inline for (.{ "label", "description", "placeholder", "lang" }) |name| {
            if (@field(self, name)) |text| {
                @field(self, name) = try cleanText(alloc, text);
            }
        }

        // A protected node must not carry its value (§12.3). Drop it if
        // the program got that wrong.
        if (self.protected) {
            self.value = null;
            self.sel = null;
        }
        if (self.value) |value| {
            if (value.len > max_value_bytes) return error.LimitExceeded;
            const multiline = self.multiline or for ([_][]const u8{
                "document", "code", "log",
            }) |role| {
                if (std.mem.eql(u8, self.role, role)) break true;
            } else false;
            self.value = try clean(alloc, value, multiline);
        }
    }
};

pub const Error = error{
    /// The payload isn't the JSON we expect.
    Malformed,
    /// An incremental update that doesn't follow the last one applied.
    OutOfSequence,
    /// A full update without `root`, `focus` or `name`.
    MissingField,
    LimitExceeded,
    /// A control character where there shouldn't be one.
    ControlCharacter,
    /// A bad id, or one node sent twice in the same update.
    InvalidNode,
    /// The nodes don't form a tree: a child that doesn't exist, or a node
    /// with more than one parent.
    InvalidShape,
};

/// Clean a short string (§13), such as a label.
pub fn cleanText(alloc: Allocator, text: []const u8) (Allocator.Error || Error)![]const u8 {
    if (text.len > max_text_bytes) return error.LimitExceeded;
    return try clean(alloc, text, false);
}

/// Reject control characters, and replace each bidirectional override or
/// isolate with a zero width space. They're replaced one for one, never
/// removed, so `sel` offsets still line up (§12.1). Returns `text` itself
/// when there is nothing to replace.
fn clean(
    alloc: Allocator,
    text: []const u8,
    multiline: bool,
) (Allocator.Error || Error)![]const u8 {
    const view = std.unicode.Utf8View.init(text) catch return error.Malformed;
    var bidi = false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        '\n', '\t' => if (!multiline) return error.ControlCharacter,
        0x00...0x08, 0x0B...0x1F, 0x7F...0x9F => return error.ControlCharacter,
        0x202A...0x202E, 0x2066...0x2069 => bidi = true,
        else => {},
    };
    if (!bidi) return text;

    // Every character replaced and U+200B are all three bytes long.
    const result = try alloc.dupe(u8, text);
    it = view.iterator();
    while (true) {
        const start = it.i;
        switch (it.nextCodepoint() orelse break) {
            0x202A...0x202E, 0x2066...0x2069 => @memcpy(result[start..][0..3], "\u{200B}"),
            else => {},
        }
    }
    return result;
}

pub const Presentation = enum {
    /// The tree stands in for the surface's cells.
    replace,
    /// The tree adds to the surface's cells.
    supplement,
};

/// An inline program's part of the screen: `rows` rows, with the cursor on
/// row `cursor` of them once a frame is drawn, the last one if it's null
/// (§7.5).
pub const Region = struct {
    rows: u32,
    cursor: ?u32 = null,

    /// How many rows above the cursor's the region starts.
    pub fn above(self: Region) u32 {
        return self.cursor orelse self.rows -| 1;
    }
};

/// An update as sent (§8.1).
pub const Update = struct {
    seq: u64,
    full: bool = false,
    root: ?u32 = null,
    focus: ?u32 = null,
    name: ?[]const u8 = null,
    presentation: ?Presentation = null,
    region: RegionChange = .unchanged,
    nodes: []Node = &.{},
    removed: []const u32 = &.{},

    /// An absent `region` leaves it alone, while null clears it.
    pub const RegionChange = union(enum) {
        unchanged,
        set: ?Region,

        pub fn jsonParse(
            alloc: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) !RegionChange {
            return .{ .set = try std.json.innerParse(?Region, alloc, source, options) };
        }
    };

    /// Everything in the result is allocated with `arena`, and may also
    /// point into `json`.
    pub fn parse(arena: Allocator, json: []const u8) (Allocator.Error || Error)!Update {
        return std.json.parseFromSliceLeaky(Update, arena, json, .{
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .use_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Malformed,
        };
    }
};

/// A node kept by one or more trees. Nodes are immutable once stored, so an
/// update shares every node it doesn't replace with the tree before it.
const Stored = struct {
    refs: usize,
    arena: ArenaAllocator.State,
    node: Node,

    fn create(gpa: Allocator, node: *const Node) (Allocator.Error || Error)!*Stored {
        const self = try gpa.create(Stored);
        errdefer gpa.destroy(self);
        var arena: ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        // Check before copying, so an oversized node costs nothing.
        var copy = node.*;
        try copy.sanitize(alloc);
        copy = try dupe(Node, alloc, copy);
        self.* = .{ .refs = 1, .arena = arena.state, .node = copy };
        return self;
    }

    fn unref(self: *Stored, gpa: Allocator) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        self.arena.promote(gpa).deinit();
        gpa.destroy(self);
    }
};

/// Deep copy a value made of structs, optionals, slices and scalars.
fn dupe(comptime T: type, alloc: Allocator, value: T) Allocator.Error!T {
    switch (@typeInfo(T)) {
        .optional => |info| return if (value) |v| try dupe(info.child, alloc, v) else null,
        .pointer => |info| {
            const result = try alloc.alloc(info.child, value.len);
            for (result, value) |*to, from| to.* = try dupe(info.child, alloc, from);
            return result;
        },
        .@"struct" => {
            var result = value;
            inline for (comptime std.meta.fieldNames(T)) |name| {
                @field(result, name) = try dupe(
                    @TypeOf(@field(value, name)),
                    alloc,
                    @field(value, name),
                );
            }
            return result;
        },
        else => return value,
    }
}

/// A program's whole tree. Every node is reachable from `root`, has one
/// parent, and lists only children that exist.
pub const Tree = struct {
    gpa: Allocator,
    name: []const u8,
    seq: u64,
    root: u32,
    /// The focused node, or the root if the program named one it hasn't
    /// got.
    focus: u32,
    presentation: Presentation,
    region: ?Region,
    nodes: Map,

    const Map = std.AutoHashMapUnmanaged(u32, *Stored);

    pub fn deinit(self: *Tree) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |stored| stored.*.unref(self.gpa);
        self.nodes.deinit(self.gpa);
        self.gpa.free(self.name);
        self.* = undefined;
    }

    pub fn get(self: *const Tree, id: u32) ?*const Node {
        const stored = self.nodes.get(id) orelse return null;
        return &stored.node;
    }

    /// The tree after `update`, given the tree before it. The old tree is
    /// left alone, so a rejected update changes nothing.
    pub fn apply(
        gpa: Allocator,
        old: ?*const Tree,
        update: *const Update,
    ) (Allocator.Error || Error)!Tree {
        const base: ?*const Tree = if (update.full) null else base: {
            const tree = old orelse return error.OutOfSequence;
            if (update.seq != tree.seq +% 1) return error.OutOfSequence;
            break :base tree;
        };
        if (update.nodes.len > max_nodes) return error.LimitExceeded;

        const name = update.name orelse if (base) |b| b.name else return error.MissingField;
        var tree: Tree = .{
            .gpa = gpa,
            .name = undefined,
            .seq = update.seq,
            .root = update.root orelse if (base) |b| b.root else return error.MissingField,
            .focus = update.focus orelse if (base) |b| b.focus else return error.MissingField,
            .presentation = update.presentation orelse if (base) |b| b.presentation else .replace,
            .region = switch (update.region) {
                .unchanged => if (base) |b| b.region else null,
                .set => |region| region,
            },
            .nodes = .empty,
        };
        const owned_name = try gpa.dupe(u8, name);
        tree.name = owned_name;
        errdefer tree.deinit();
        const cleaned = try cleanText(gpa, owned_name);
        if (cleaned.ptr != owned_name.ptr) {
            gpa.free(owned_name);
            tree.name = cleaned;
        }

        if (base) |b| {
            try tree.nodes.ensureTotalCapacity(gpa, b.nodes.count());
            var it = b.nodes.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.*.refs += 1;
                tree.nodes.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
            }
        }

        var sent: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer sent.deinit(gpa);
        for (update.nodes) |*node| {
            if ((try sent.getOrPut(gpa, node.id)).found_existing) return error.InvalidNode;
            try tree.nodes.ensureUnusedCapacity(gpa, 1);
            const stored = try Stored.create(gpa, node);
            if (tree.nodes.fetchPutAssumeCapacity(node.id, stored)) |previous| {
                previous.value.unref(gpa);
            }
        }
        for (update.removed) |id| tree.remove(id);

        try tree.prune();
        if (tree.nodes.count() > max_nodes) return error.LimitExceeded;
        if (!tree.nodes.contains(tree.focus)) tree.focus = tree.root;
        return tree;
    }

    fn remove(self: *Tree, id: u32) void {
        if (self.nodes.fetchRemove(id)) |entry| entry.value.unref(self.gpa);
    }

    /// Check the tree's shape and drop every node the root doesn't reach.
    /// Accessibility APIs can't take a node with two parents, or a cycle.
    fn prune(self: *Tree) (Allocator.Error || Error)!void {
        const gpa = self.gpa;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(gpa);
        var todo: std.ArrayList(struct { id: u32, depth: usize }) = .empty;
        defer todo.deinit(gpa);

        try seen.put(gpa, self.root, {});
        try todo.append(gpa, .{ .id = self.root, .depth = 1 });
        while (todo.pop()) |next| {
            const node = self.get(next.id) orelse return error.InvalidShape;
            if (next.depth > max_depth) return error.LimitExceeded;
            for (node.children) |child| {
                if ((try seen.getOrPut(gpa, child)).found_existing) return error.InvalidShape;
                try todo.append(gpa, .{ .id = child, .depth = next.depth + 1 });
            }
        }
        if (seen.count() == self.nodes.count()) return;

        var unreachable_ids: std.ArrayList(u32) = .empty;
        defer unreachable_ids.deinit(gpa);
        var it = self.nodes.keyIterator();
        while (it.next()) |id| {
            if (!seen.contains(id.*)) try unreachable_ids.append(gpa, id.*);
        }
        for (unreachable_ids.items) |id| self.remove(id);
    }

    /// The tree as plain data, for consumers outside the core such as the
    /// apprt. As JSON it has the fields of a full update.
    pub const Snapshot = struct {
        name: []const u8,
        seq: u64,
        root: u32,
        focus: u32,
        presentation: Presentation,
        region: ?Region,
        nodes: []const Node,
    };

    /// Copy the tree. Everything in the result is allocated with `arena`.
    pub fn snapshot(self: *const Tree, arena: Allocator) Allocator.Error!Snapshot {
        const nodes = try arena.alloc(Node, self.nodes.count());
        var it = self.nodes.valueIterator();
        for (nodes) |*node| node.* = try dupe(Node, arena, it.next().?.*.node);
        return .{
            .name = try arena.dupe(u8, self.name),
            .seq = self.seq,
            .root = self.root,
            .focus = self.focus,
            .presentation = self.presentation,
            .region = self.region,
            .nodes = nodes,
        };
    }
};

const testing = std.testing;

const test_full =
    \\{"full":true,"seq":1,"root":1,"focus":3,"name":"t","nodes":[
    \\{"id":1,"role":"group","children":[2,3]},{"id":2,"role":"text","children":[4]},
    \\{"id":3,"role":"option"},{"id":4,"role":"text"}]}
;

fn testApply(old: ?*const Tree, json: []const u8) !Tree {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const update = try Update.parse(arena.allocator(), json);
    return try Tree.apply(testing.allocator, old, &update);
}

test "incremental updates replace whole nodes and keep the rest" {
    var one = try testApply(null, test_full);
    defer one.deinit();
    var two = try testApply(&one,
        \\{"seq":2,"focus":2,"nodes":[{"id":3,"role":"option","selected":true,"later":[1]}]}
    );
    defer two.deinit();
    try testing.expectEqual(2, two.seq);
    try testing.expectEqual(2, two.focus);
    try testing.expectEqual(4, two.nodes.count());
    try testing.expectEqual(true, two.get(3).?.selected);
    try testing.expectEqual(null, one.get(3).?.selected);
    var three = try testApply(&two, "{\"seq\":3,\"nodes\":[{\"id\":3,\"role\":\"option\"}]}");
    defer three.deinit();
    try testing.expectEqual(null, three.get(3).?.selected);
}

test "unreachable nodes go with their parent" {
    var one = try testApply(null, test_full);
    defer one.deinit();
    var two = try testApply(&one, "{\"seq\":2,\"nodes\":[{\"id\":1,\"role\":\"group\",\"children\":[3]}]}");
    defer two.deinit();
    try testing.expectEqual(2, two.nodes.count());
    try testing.expect(two.get(1) != null and two.get(3) != null);
}

test "a missing focus falls back to the root" {
    var one = try testApply(null, test_full);
    defer one.deinit();
    var two = try testApply(&one,
        \\{"seq":2,"nodes":[{"id":1,"role":"group","children":[2]}],"removed":[3]}
    );
    defer two.deinit();
    try testing.expectEqual(1, two.focus);
}

test "broken updates are rejected" {
    var one = try testApply(null, test_full);
    defer one.deinit();
    for ([_]struct { []const u8, anyerror }{
        .{ "{\"seq\":2,\"nodes\":[{\"id\":3,\"role\":\"option\",\"children\":[9]}]}", error.InvalidShape },
        .{ "{\"seq\":2,\"removed\":[4]}", error.InvalidShape },
        .{ "{\"seq\":2,\"nodes\":[{\"id\":3,\"role\":\"option\",\"children\":[4]}]}", error.InvalidShape },
        .{ "{\"seq\":2,\"nodes\":[{\"id\":4,\"role\":\"text\",\"children\":[1]}]}", error.InvalidShape },
        .{ "{\"seq\":2,\"nodes\":[{\"id\":3,\"role\":\"a\"},{\"id\":3,\"role\":\"b\"}]}", error.InvalidNode },
        .{ "{\"seq\":2,\"nodes\":[{\"id\":0,\"role\":\"a\"}]}", error.InvalidNode },
        .{ "{\"seq\":3}", error.OutOfSequence },
        .{ "{\"seq\":9,\"full\":true,\"root\":1,\"focus\":1}", error.MissingField },
        .{ "{\"seq\":2,\"name\":\"a\\u0007\"}", error.ControlCharacter },
        .{ "{\"seq\":", error.Malformed },
    }) |case| try testing.expectError(case[1], testApply(&one, case[0]));
    try testing.expectEqual(4, one.nodes.count());
}

test "depth is limited" {
    for ([_]usize{ 64, 65 }) |depth| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll("{\"full\":true,\"seq\":1,\"root\":1,\"focus\":1,\"name\":\"t\",\"nodes\":[");
        for (1..depth) |i| try w.print("{{\"id\":{},\"role\":\"group\",\"children\":[{}]}},", .{ i, i + 1 });
        try w.print("{{\"id\":{},\"role\":\"group\"}}]}}", .{depth});
        if (depth <= max_depth) {
            var tree = try testApply(null, out.written());
            tree.deinit();
        } else try testing.expectError(error.LimitExceeded, testApply(null, out.written()));
    }
}

test "text is checked" {
    const S = struct {
        fn node(comptime rest: []const u8) !Tree {
            return try testApply(null, "{\"full\":true,\"seq\":1,\"root\":1,\"focus\":1,\"name\":\"t\",\"nodes\":[{\"id\":1," ++ rest ++ "}]}");
        }
    };
    try testing.expectError(error.ControlCharacter, S.node("\"role\":\"textbox\",\"label\":\"a\\u001b[31m\""));
    try testing.expectError(error.ControlCharacter, S.node("\"role\":\"textbox\",\"label\":\"a\\u009b\""));
    try testing.expectError(error.ControlCharacter, S.node("\"role\":\"textbox\",\"value\":\"a\\nb\""));
    try testing.expectError(error.ControlCharacter, S.node("\"role\":\"textbox\",\"multiline\":true,\"label\":\"a\\tb\""));
    try testing.expectError(error.LimitExceeded, S.node("\"role\":\"textbox\",\"label\":\"" ++ @as([1025]u8, @splat('x')) ++ "\""));
    inline for (.{ "document", "code", "log" }) |role| {
        var tree = try S.node("\"role\":\"" ++ role ++ "\",\"value\":\"a\\n\\tb\"");
        tree.deinit();
    }
    {
        var tree = try S.node("\"role\":\"text\",\"label\":\"a\\u202eb\\u2066\"");
        defer tree.deinit();
        try testing.expectEqualStrings("a\u{200B}b\u{200B}", tree.get(1).?.label.?);
    }
    {
        var tree = try S.node("\"role\":\"textbox\",\"value\":\"hunter2\",\"protected\":true");
        defer tree.deinit();
        try testing.expectEqual(null, tree.get(1).?.value);
    }
}

test "region is unchanged when absent and cleared when null" {
    var one = try testApply(null, test_full);
    defer one.deinit();
    var two = try testApply(&one, "{\"seq\":2,\"region\":{\"rows\":5}}");
    defer two.deinit();
    var three = try testApply(&two, "{\"seq\":3}");
    defer three.deinit();
    try testing.expectEqual(5, three.region.?.rows);
    try testing.expectEqual(4, three.region.?.above());
    var cursor = try testApply(&three, "{\"seq\":4,\"region\":{\"rows\":5,\"cursor\":0}}");
    defer cursor.deinit();
    try testing.expectEqual(0, cursor.region.?.above());
    var four = try testApply(&three, "{\"seq\":4,\"region\":null}");
    defer four.deinit();
    try testing.expectEqual(null, four.region);
}

test "a tree written as JSON parses back" {
    var one = try testApply(null,
        \\{"full":true,"seq":7,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"checkbox","checked":"mixed","num":0.5,"bounds":[0,1,2,3],"custom_actions":[{"id":3,"label":"Stage"}]}]}
    );
    defer one.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snapshot = try one.snapshot(arena.allocator());
    const json = try std.json.Stringify.valueAlloc(arena.allocator(), snapshot, .{ .emit_null_optional_fields = false });
    var update = try Update.parse(arena.allocator(), json);
    update.full = true;
    var two = try Tree.apply(testing.allocator, null, &update);
    defer two.deinit();
    try testing.expectEqual(.mixed, two.get(1).?.checked.?);
    try testing.expectEqual([4]i32{ 0, 1, 2, 3 }, two.get(1).?.bounds.?);
    try testing.expect(two.get(1).?.acceptsCustom(3));
}

test "allocation failure leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var arena: ArenaAllocator = .init(alloc);
            defer arena.deinit();
            const full = try Update.parse(arena.allocator(), test_full);
            var one = try Tree.apply(alloc, null, &full);
            defer one.deinit();
            const next = try Update.parse(arena.allocator(),
                \\{"seq":2,"name":"\u202e","nodes":[{"id":1,"role":"group","label":"\u202e","children":[3]}]}
            );
            var two = try Tree.apply(alloc, &one, &next);
            defer two.deinit();
        }
    }.run, .{});
}
