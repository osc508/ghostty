//! The OSC 508 tree model and how updates change it (§7 and §8 of the
//! specification).
//!
//! A tree is text that a program wrote, so nothing here trusts it: every
//! limit in §13 is enforced, and a message that breaks one is discarded
//! whole. A field that can't be used is ignored instead (§8.6).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

pub const max_nodes = 10_000;
pub const max_depth = 64;
pub const max_children = 2000;
pub const max_text_bytes = 1024;
pub const max_value_bytes = 16 * 1024;
pub const max_custom_actions = 16;
/// How many ids of `labelled_by`, `described_by` and `controls` count.
pub const max_related = 16;
/// How much text a name or description made from other nodes can have.
pub const max_related_text_bytes = 4096;

/// The start of a text that fits in a number of bytes, cut between
/// characters.
pub fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

pub const Checked = enum {
    false,
    true,
    mixed,

    fn parse(value: Value) ?Checked {
        return switch (value) {
            .bool => |b| if (b) .true else .false,
            .string => |s| if (std.mem.eql(u8, s, "mixed")) .mixed else null,
            else => null,
        };
    }

    /// On the wire this is a boolean or the string "mixed".
    pub fn jsonStringify(self: Checked, jw: anytype) !void {
        switch (self) {
            .false => try jw.write(false),
            .true => try jw.write(true),
            .mixed => try jw.write("mixed"),
        }
    }
};

pub const Live = enum { off, polite, assertive };

/// What an element opens, such as a button that opens a menu.
pub const HasPopup = enum { menu, listbox, tree, grid, dialog };
pub const Orientation = enum { horizontal, vertical };

pub const CustomAction = struct {
    id: u16,
    label: []const u8,
};

/// The actions a node can list (§9.1). Any other is from a later version of
/// the protocol, and could never be sent.
const Action = enum {
    click,
    focus,
    expand,
    collapse,
    increment,
    decrement,
    scroll_into_view,
    scroll_up,
    scroll_down,
    show_context_menu,
    dismiss,
    set_value,
    set_selection,
};

/// A number without a fraction, however it's written: `2.0` is 2.
fn integer(value: Value) ?i64 {
    return switch (value) {
        .integer => |n| n,
        .float => |n| if (@trunc(n) == n and @abs(n) < 1 << 53) @trunc(n) else null,
        else => null,
    };
}

/// An integer from `min` to `max`, or null.
fn ranged(comptime T: type, value: Value, min: T, max: T) ?T {
    const n = std.math.cast(T, integer(value) orelse return null) orelse return null;
    return if (n >= min and n <= max) n else null;
}

fn nodeId(value: Value) ?u32 {
    return ranged(u32, value, 1, std.math.maxInt(u32));
}

fn number(value: Value) ?f64 {
    const n: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        // Too large for the others, though it may still fit a double.
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(n)) n else null;
}

fn string(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

/// A list where whatever can't be used is ignored.
fn list(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

/// A list the tree depends on, so it can't be ignored if it's wrong.
fn requiredList(object: *const Object, name: []const u8) Error![]const Value {
    const value = object.get(name) orelse return &.{};
    return switch (value) {
        .null => &.{},
        .array => |array| array.items,
        else => error.Malformed,
    };
}

/// A caret or selection, in code points into the node's value (§7.8).
pub const Selection = struct {
    anchor: u32,
    focus: u32,

    fn parse(value: Value) ?Selection {
        if (value != .object) return null;
        const max = std.math.maxInt(u32);
        return .{
            .anchor = ranged(u32, value.object.get("anchor") orelse return null, 0, max) orelse return null,
            .focus = ranged(u32, value.object.get("focus") orelse return null, 0, max) orelse return null,
        };
    }
};

/// A node (§7.3), without the fields that couldn't be used (§8.6). Field
/// names match the wire format, except `active`, `sel` and `protected`,
/// which are now `active_descendant`, `selection` and `secret`.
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
    has_popup: ?HasPopup = null,
    /// Which way it goes, if the program says so. Only on the roles that have one.
    orientation: ?Orientation = null,
    pressed: ?bool = null,
    busy: bool = false,
    disabled: bool = false,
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

    /// Read a node, leaving out what can't be used. Only a mistake in what
    /// the tree's shape depends on, a broken limit or a control character
    /// is an error. Text is checked later, by `sanitize`.
    fn parse(arena: Allocator, value: Value) (Allocator.Error || Error)!Node {
        if (value != .object) return error.Malformed;
        const object = &value.object;
        var node: Node = .{
            .id = nodeId(object.get("id") orelse return error.InvalidNode) orelse return error.InvalidNode,
            .role = string(object.get("role") orelse .null) orelse "generic",
        };

        const children = try requiredList(object, "children");
        if (children.len > max_children) return error.LimitExceeded;
        const child_ids = try arena.alloc(u32, children.len);
        for (child_ids, children) |*id, child| id.* = nodeId(child) orelse return error.Malformed;
        node.children = child_ids;

        inline for (comptime std.meta.fieldNames(Node)) |name| {
            if (comptime std.mem.eql(u8, name, "id") or
                std.mem.eql(u8, name, "role") or
                std.mem.eql(u8, name, "children")) continue;
            if (get(object, name)) |v| @field(node, name) = switch (@TypeOf(@field(node, name))) {
                ?[]const u8 => string(v),
                []const u32 => ids: {
                    var ids: std.ArrayList(u32) = .empty;
                    for (list(v)) |item| {
                        const id = nodeId(item) orelse continue;
                        if (std.mem.indexOfScalar(u32, ids.items, id) != null) continue;
                        try ids.append(arena, id);
                        if (ids.items.len == max_related) break;
                    }
                    break :ids ids.items;
                },
                []const []const u8 => try parseActions(arena, list(v)),
                []const CustomAction => try parseCustomActions(arena, list(v)),
                ?bool => if (v == .bool) v.bool else null,
                bool => if (comptime std.mem.eql(u8, name, "protected"))
                    hides(v)
                else
                    v == .bool and v.bool,
                ?Checked => Checked.parse(v),
                ?Live => if (string(v)) |s| std.meta.stringToEnum(Live, s) else null,
                ?HasPopup => if (string(v)) |s| std.meta.stringToEnum(HasPopup, s) else null,
                ?Orientation => if (string(v)) |s| std.meta.stringToEnum(Orientation, s) else null,
                ?f64 => number(v),
                ?u32 => ranged(u32, v, if (comptime std.mem.eql(u8, name, "pos") or
                    std.mem.eql(u8, name, "level") or
                    std.mem.eql(u8, name, "active")) 1 else 0, std.math.maxInt(u32)),
                ?Selection => Selection.parse(v),
                ?[4]i32 => parseBounds(list(v)),
                else => comptime unreachable,
            };
        }
        if (object.get("secret")) |v| node.protected = node.protected or hides(v);
        // Only something that stands for several others can be partly checked.
        if (node.checked == .mixed) for ([_][]const u8{ "radio", "menuitemradio", "switch" }) |role| {
            if (std.mem.eql(u8, node.role, role)) node.checked = .false;
        };
        // On any other role it means nothing.
        for ([_][]const u8{
            "slider",    "tablist", "toolbar", "menubar", "separator",
            "scrollbar", "listbox", "menu",    "tree",    "radiogroup",
        }) |role| {
            if (std.mem.eql(u8, node.role, role)) break;
        } else node.orientation = null;
        return node;
    }

    /// A field by its name here. Two of them have other names since draft
    /// 0.3.22, but programs that are already out still send the old ones.
    fn get(object: *const std.json.ObjectMap, comptime name: []const u8) ?Value {
        const renamed: ?[]const u8 = comptime if (std.mem.eql(u8, name, "active"))
            "active_descendant"
        else if (std.mem.eql(u8, name, "sel"))
            "selection"
        else
            null;
        if (renamed) |new| if (object.get(new)) |v| if (v != .null) return v;
        return object.get(name);
    }

    /// Whether a value of `secret`, or `protected` as it used to be called,
    /// hides the node's value. Any mistake counts as true, so it can't
    /// expose a password.
    fn hides(v: Value) bool {
        return v != .null and !(v == .bool and !v.bool);
    }

    fn parseActions(arena: Allocator, items: []const Value) (Allocator.Error || Error)![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            const name = string(item) orelse continue;
            _ = try clean(arena, name, false);
            if (std.meta.stringToEnum(Action, name) != null) try result.append(arena, name);
        }
        return result.items;
    }

    fn parseCustomActions(arena: Allocator, items: []const Value) (Allocator.Error || Error)![]const CustomAction {
        if (items.len > max_custom_actions) return error.LimitExceeded;
        var result: std.ArrayList(CustomAction) = .empty;
        for (items) |item| {
            if (item != .object) continue;
            try result.append(arena, .{
                .id = ranged(u16, item.object.get("id") orelse continue, 1, std.math.maxInt(u16)) orelse continue,
                .label = string(item.object.get("label") orelse continue) orelse continue,
            });
        }
        return result.items;
    }

    fn parseBounds(items: []const Value) ?[4]i32 {
        if (items.len != 4) return null;
        var result: [4]i32 = undefined;
        for (&result, items, [_]i32{ -65535, -65535, 0, 0 }) |*cell, item, min| {
            cell.* = ranged(i32, item, min, 65535) orelse return null;
        }
        return result;
    }

    /// Whether the node lists a standard action.
    pub fn accepts(self: *const Node, action: []const u8) bool {
        for (self.actions) |a| if (std.mem.eql(u8, a, action)) return true;
        return false;
    }

    /// Whether the value can have newlines and tabs (§12.1).
    pub fn hasLines(self: *const Node) bool {
        if (self.multiline) return true;
        for ([_][]const u8{ "document", "code", "log" }) |role| {
            if (std.mem.eql(u8, self.role, role)) return true;
        }
        return false;
    }

    pub fn acceptsCustom(self: *const Node, id: u16) bool {
        for (self.custom_actions) |a| if (a.id == id) return true;
        return false;
    }

    /// Enforce the limits on text (§13) and make it safe to present
    /// (§12.1). Replacement text is allocated with `alloc`.
    fn sanitize(self: *Node, alloc: Allocator) (Allocator.Error || Error)!void {
        self.role = try clean(alloc, self.role, false);
        if (self.custom_actions.len > 0) {
            const actions = try alloc.dupe(CustomAction, self.custom_actions);
            for (actions) |*a| a.label = try cleanText(alloc, a.label);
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
            self.value = try clean(alloc, value, self.hasLines());
        }
    }
};

pub const Error = error{
    /// The payload isn't a JSON object. As if it never came (§3.3).
    Incomplete,
    /// Something the tree depends on is missing or has the wrong type.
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

    fn parse(value: Value) ?Region {
        if (value != .object) return null;
        const rows = ranged(u32, value.object.get("rows") orelse return null, 1, 65535) orelse return null;
        return .{
            .rows = rows,
            .cursor = ranged(u32, value.object.get("cursor") orelse .null, 0, rows - 1),
        };
    }

    /// How many rows above the cursor's the region starts.
    pub fn above(self: Region) u32 {
        return self.cursor orelse self.rows -| 1;
    }
};

/// An update (§8.1), without the fields that couldn't be used (§8.6).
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
    };

    /// Everything in the result is allocated with `arena`, and may also
    /// point into `json`.
    pub fn parse(arena: Allocator, json: []const u8) (Allocator.Error || Error)!Update {
        const payload = std.json.parseFromSliceLeaky(Value, arena, json, .{
            .duplicate_field_behavior = .use_last,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Incomplete,
        };
        if (payload != .object) return error.Incomplete;
        const object = payload.object;

        const nodes = try requiredList(&object, "nodes");
        if (nodes.len > max_nodes) return error.LimitExceeded;
        const parsed = try arena.alloc(Node, nodes.len);
        for (parsed, nodes) |*node, value| node.* = try .parse(arena, value);

        var removed: std.ArrayList(u32) = .empty;
        for (try requiredList(&object, "removed")) |value| {
            // An integer that can't be an id names no node.
            const id = integer(value) orelse return error.Malformed;
            if (std.math.cast(u32, id)) |v| try removed.append(arena, v);
        }

        return .{
            .seq = ranged(u64, object.get("seq") orelse .null, 0, (1 << 53) - 1) orelse return error.Malformed,
            .full = if (object.get("full")) |v| v == .bool and v.bool else false,
            .root = if (object.get("root")) |v| switch (v) {
                .null => null,
                else => nodeId(v) orelse return error.Malformed,
            } else null,
            // One that can't be an id names no node, like 0.
            .focus = if (integer(object.get("focus") orelse .null)) |id| std.math.cast(u32, id) orelse 0 else null,
            .name = string(object.get("name") orelse .null),
            .presentation = if (string(object.get("presentation") orelse .null)) |s|
                std.meta.stringToEnum(Presentation, s)
            else
                null,
            .region = if (object.get("region")) |v| switch (v) {
                .null => .{ .set = null },
                else => if (Region.parse(v)) |region| .{ .set = region } else .unchanged,
            } else .unchanged,
            .nodes = parsed,
            .removed = removed.items,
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
        .{ "{\"seq\":2,\"nodes\":[{\"id\":3,\"role\":\"a\\u0007\"}]}", error.ControlCharacter },
        .{ "{\"seq\":2,\"nodes\":5}", error.Malformed },
        .{ "{\"seq\":", error.Incomplete },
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

test "only the first related nodes count" {
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const update = try Update.parse(arena.allocator(),
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[{"id":1,"role":"group",
        \\"labelled_by":[2,2,0,"x",2],
        \\"described_by":[20,2,3,4,5,6,7,8,2,9,10,11,12,13,14,15,16,17,18],
        \\"controls":[2,3]}]}
    );
    const node = update.nodes[0];
    try testing.expectEqualSlices(u32, &.{2}, node.labelled_by);
    try testing.expectEqualSlices(u32, &.{ 20, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, node.described_by);
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, node.controls);
}

test "joined text is cut between characters" {
    try testing.expectEqualStrings("abc", clip("abc", 3));
    try testing.expectEqualStrings("ab", clip("abc", 2));
    try testing.expectEqualStrings("a", clip("a\u{e9}b", 2));
    try testing.expectEqualStrings("a\u{e9}", clip("a\u{e9}b", 3));
    try testing.expectEqualStrings("", clip("\u{1f600}", 3));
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

test "fields have a new name and an old one" {
    const S = struct {
        fn node(comptime rest: []const u8) !Tree {
            return try testApply(null, "{\"full\":true,\"seq\":1,\"root\":1,\"focus\":1,\"name\":\"t\",\"nodes\":[{\"id\":1,\"role\":\"combobox\",\"value\":\"ab\"," ++ rest ++ "}]}");
        }
    };
    inline for (.{
        "\"active_descendant\":7,\"selection\":{\"anchor\":1,\"focus\":2}",
        "\"active\":7,\"sel\":{\"anchor\":1,\"focus\":2}",
        // The new name wins.
        "\"active_descendant\":7,\"active\":8,\"selection\":{\"anchor\":1,\"focus\":2},\"sel\":{\"anchor\":0,\"focus\":0}",
    }) |fields| {
        var tree = try S.node(fields);
        defer tree.deinit();
        const node = tree.get(1).?;
        try testing.expectEqual(7, node.active);
        try testing.expectEqual(Selection{ .anchor = 1, .focus = 2 }, node.sel);
    }
    // Either one hides a password, whatever the other says.
    inline for (.{
        "\"secret\":true",
        "\"secret\":\"no\"",
        "\"secret\":true,\"protected\":false",
        "\"secret\":false,\"protected\":true",
    }) |fields| {
        var tree = try S.node(fields);
        defer tree.deinit();
        try testing.expect(tree.get(1).?.protected);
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

test "what an element opens" {
    var tree = try testApply(null,
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5]},
        \\{"id":2,"role":"button","expanded":false,"has_popup":"menu"},
        \\{"id":3,"role":"button","has_popup":"dialog"},
        \\{"id":4,"role":"button","has_popup":"tooltip"},
        \\{"id":5,"role":"button","has_popup":true}]}
    );
    defer tree.deinit();
    try testing.expectEqual(.menu, tree.get(2).?.has_popup.?);
    try testing.expectEqual(.dialog, tree.get(3).?.has_popup.?);
    // Anything else is ignored.
    try testing.expectEqual(null, tree.get(4).?.has_popup);
    try testing.expectEqual(null, tree.get(5).?.has_popup);
}

test "which way an element goes" {
    var tree = try testApply(null,
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"group","orientation":"vertical","children":[2,3,4,5,6]},
        \\{"id":2,"role":"slider","orientation":"vertical"},
        \\{"id":3,"role":"listbox","orientation":"horizontal"},
        \\{"id":4,"role":"slider"},
        \\{"id":5,"role":"tablist","orientation":"undefined"},
        \\{"id":6,"role":"tablist","orientation":true}]}
    );
    defer tree.deinit();
    try testing.expectEqual(.vertical, tree.get(2).?.orientation.?);
    try testing.expectEqual(.horizontal, tree.get(3).?.orientation.?);
    // Without the field, with one that is wrong, and on a role that has none.
    for ([_]u32{ 1, 4, 5, 6 }) |id| try testing.expectEqual(null, tree.get(id).?.orientation);
}

test "only a check box can be partly checked" {
    var tree = try testApply(null,
        \\{"full":true,"seq":1,"root":1,"focus":1,"name":"t","nodes":[
        \\{"id":1,"role":"group","children":[2,3,4,5,6]},
        \\{"id":2,"role":"checkbox","checked":"mixed"},
        \\{"id":3,"role":"menuitemcheckbox","checked":"mixed"},
        \\{"id":4,"role":"radio","checked":"mixed"},
        \\{"id":5,"role":"menuitemradio","checked":"mixed"},
        \\{"id":6,"role":"switch","checked":"mixed"}]}
    );
    defer tree.deinit();
    for ([_]u32{ 2, 3 }) |id| try testing.expectEqual(.mixed, tree.get(id).?.checked.?);
    for ([_]u32{ 4, 5, 6 }) |id| try testing.expectEqual(.false, tree.get(id).?.checked.?);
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
