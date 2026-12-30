//! Which cell of a table is where, and which headers belong to it. Nothing
//! here knows about GTK.
//!
//! Programs say where a cell is with `row` and `col`, which count from 0.
//! Where they don't, a cell comes after the one before it. A column header
//! heads every cell in its column, and a row header every cell in its row.
//! The protocol has no cells that span several rows or columns, and no other
//! way to name a header.
//!
//! Sync with: `SemanticTable` in the macOS app.
const std = @import("std");
const Allocator = std.mem.Allocator;

const osc508 = @import("../../../terminal/main.zig").osc508;
const Node = osc508.Node;

const Nodes = std.AutoHashMapUnmanaged(u32, *const Node);
const Parents = std.AutoHashMapUnmanaged(u32, u32);

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isTable(node: *const Node) bool {
    return eql(node.role, "table") or eql(node.role, "grid");
}

fn isCell(node: *const Node) bool {
    return eql(node.role, "cell") or eql(node.role, "gridcell") or
        eql(node.role, "columnheader") or eql(node.role, "rowheader");
}

const Table = struct {
    alloc: Allocator,
    by_id: *const Nodes,
    /// In the order of the tree.
    cells: std.ArrayList(Cell) = .empty,
    next_row: u32 = 0,

    const Cell = struct {
        node: *const Node,
        row: u32,
        col: u32,

        fn heads(self: Cell, role: []const u8) bool {
            return eql(self.node.role, role);
        }
    };

    /// The table that a cell is in.
    fn around(by_id: *const Nodes, parent_of: *const Parents, id: u32) ?*const Node {
        const cell = by_id.get(id) orelse return null;
        if (!isCell(cell)) return null;
        var next = parent_of.get(id);
        while (next) |parent| : (next = parent_of.get(parent)) {
            const node = by_id.get(parent) orelse return null;
            if (isCell(node)) return null;
            if (isTable(node)) return node;
        }
        return null;
    }

    fn init(alloc: Allocator, by_id: *const Nodes, node: *const Node) Allocator.Error!Table {
        var self: Table = .{ .alloc = alloc, .by_id = by_id };
        try self.addRows(node);
        return self;
    }

    fn find(self: *const Table, id: u32) ?Cell {
        for (self.cells.items) |cell| if (cell.node.id == id) return cell;
        return null;
    }

    /// Rows can be in groups. What's inside a cell, such as another table,
    /// isn't part of this one.
    fn addRows(self: *Table, node: *const Node) Allocator.Error!void {
        for (node.children) |id| {
            const child = self.by_id.get(id) orelse continue;
            if (child.hidden) continue;
            if (eql(child.role, "row")) {
                try self.addRow(child);
            } else if (eql(child.role, "rowgroup") or eql(child.role, "group") or eql(child.role, "generic")) {
                try self.addRows(child);
            }
        }
    }

    fn addRow(self: *Table, node: *const Node) Allocator.Error!void {
        var found: std.ArrayList(*const Node) = .empty;
        try self.findCells(node, &found);
        const row = node.row orelse for (found.items) |cell| {
            if (cell.row) |row| break row;
        } else self.next_row;
        self.next_row = row +| 1;
        var next_col: u32 = 0;
        for (found.items) |cell| {
            const col = cell.col orelse next_col;
            next_col = col +| 1;
            try self.cells.append(self.alloc, .{ .node = cell, .row = cell.row orelse row, .col = col });
        }
    }

    fn findCells(self: *Table, node: *const Node, found: *std.ArrayList(*const Node)) Allocator.Error!void {
        for (node.children) |id| {
            const child = self.by_id.get(id) orelse continue;
            if (child.hidden) continue;
            if (isCell(child)) {
                try found.append(self.alloc, child);
            } else if (eql(child.role, "group") or eql(child.role, "generic")) {
                try self.findCells(child, found);
            }
        }
    }
};

/// The headers to say as the focus moves through a table: those of the column
/// if that's another one than before, those of the row if that is, and both
/// for the first cell.
pub const News = struct {
    /// Where the focus was the last time. Owns both texts.
    place: ?Place = null,

    /// What to add to the description of the node with this id, owned.
    id: u32 = 0,
    text: []const u8 = "",

    const Place = struct {
        table: u32,
        id: u32,
        row: u32,
        col: u32,
        column_text: []const u8,
        row_text: []const u8,

        fn deinit(self: Place, alloc: Allocator) void {
            alloc.free(self.column_text);
            alloc.free(self.row_text);
        }
    };

    /// All headers of a column or row can't be longer than this.
    const max_text = 1024;

    pub fn deinit(self: *News, alloc: Allocator) void {
        self.leave(alloc);
        alloc.free(self.text);
        self.* = .{};
    }

    /// The surface lost the focus. What was said stays, so that nothing
    /// changes on the way out, but coming back is like the first time.
    pub fn leave(self: *News, alloc: Allocator) void {
        if (self.place) |place| place.deinit(alloc);
        self.place = null;
    }

    pub fn textFor(self: *const News, id: u32) []const u8 {
        return if (id == self.id) self.text else "";
    }

    /// The focus is on `id` now, or still.
    pub fn focus(
        self: *News,
        alloc: Allocator,
        tmp: Allocator,
        by_id: *const Nodes,
        parent_of: *const Parents,
        id: u32,
    ) Allocator.Error!void {
        const node = Table.around(by_id, parent_of, id) orelse return self.deinit(alloc);
        const table: Table = try .init(tmp, by_id, node);
        const cell = table.find(id) orelse return self.deinit(alloc);

        var column_text: std.ArrayList(u8) = .empty;
        var row_text: std.ArrayList(u8) = .empty;
        for (table.cells.items) |other| {
            if (other.heads("columnheader") and other.col == cell.col)
                try add(tmp, &column_text, try textOf(tmp, by_id, other.node, 0));
            if (other.heads("rowheader") and other.row == cell.row)
                try add(tmp, &row_text, try textOf(tmp, by_id, other.node, 0));
        }

        var column = true;
        var row = true;
        const same = if (self.place) |old| old.table == node.id and old.id == id else false;
        if (self.place) |old| if (old.table == node.id) {
            // Rows that come or go can move the cell the focus was on, and
            // the one it's on.
            const before = table.find(old.id);
            const old_col = if (before) |b| b.col else old.col;
            const old_row = if (before) |b| b.row else old.row;
            column = (!same and old_col != cell.col) or !eql(old.column_text, column_text.items);
            row = (!same and old_row != cell.row) or !eql(old.row_text, row_text.items);
        };

        const place: Place = place: {
            const column_copy = try alloc.dupe(u8, column_text.items);
            errdefer alloc.free(column_copy);
            break :place .{
                .table = node.id,
                .id = id,
                .row = cell.row,
                .col = cell.col,
                .column_text = column_copy,
                .row_text = try alloc.dupe(u8, row_text.items),
            };
        };
        self.leave(alloc);
        self.place = place;
        if (same and !column and !row) return;

        // A header isn't its own.
        var text: std.ArrayList(u8) = .empty;
        if (column and !cell.heads("columnheader")) try add(tmp, &text, column_text.items);
        if (row and !cell.heads("rowheader")) try add(tmp, &text, row_text.items);
        const copy = try alloc.dupe(u8, text.items);
        alloc.free(self.text);
        self.text = copy;
        self.id = id;
    }

    fn add(alloc: Allocator, all: *std.ArrayList(u8), part: []const u8) Allocator.Error!void {
        if (part.len == 0 or all.items.len >= 2 * max_text) return;
        if (all.items.len > 0) try all.appendSlice(alloc, ", ");
        try all.appendSlice(alloc, osc508.clip(part, max_text));
    }

    /// A header can have its text in the nodes that name it, or inside it.
    fn textOf(alloc: Allocator, by_id: *const Nodes, node: *const Node, depth: usize) Allocator.Error![]const u8 {
        if (node.label) |label| return label;
        var text: std.ArrayList(u8) = .empty;
        for (node.labelled_by) |id| {
            const other = by_id.get(id) orelse continue;
            try add(alloc, &text, other.label orelse if (other.protected) "" else other.value orelse "");
        }
        if (text.items.len > 0) return text.items;
        if (!node.protected) if (node.value) |value| if (value.len > 0) return value;
        if (depth < 32) for (node.children) |id| {
            const child = by_id.get(id) orelse continue;
            if (!child.hidden) try add(alloc, &text, try textOf(alloc, by_id, child, depth + 1));
        };
        return text.items;
    }
};

//---------------------------------------------------------------

const testing = std.testing;

const TestTable = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    news: News = .{},

    fn deinit(self: *TestTable) void {
        self.news.deinit(testing.allocator);
        self.arena.deinit();
    }

    /// What's said when the focus goes to `id`.
    fn expect(self: *TestTable, nodes: []const Node, id: u32, expected: []const u8) !void {
        const tmp = self.arena.allocator();
        var by_id: Nodes = .empty;
        var parent_of: Parents = .empty;
        for (nodes) |*node| {
            try by_id.put(tmp, node.id, node);
            for (node.children) |child| try parent_of.put(tmp, child, node.id);
        }
        try self.news.focus(testing.allocator, tmp, &by_id, &parent_of, id);
        try testing.expectEqualStrings(expected, self.news.textFor(id));
    }
};

test "a cell comes with the headers that are news" {
    // The same with and without saying where each cell is.
    inline for (.{ true, false }) |placed| {
        const at = struct {
            fn at(v: u32) ?u32 {
                return if (placed) v else null;
            }
        }.at;
        const nodes = [_]Node{
            .{ .id = 1, .role = "grid", .children = &.{ 10, 2 } },
            .{ .id = 2, .role = "rowgroup", .children = &.{ 20, 30 } },
            .{ .id = 10, .role = "row", .children = &.{ 11, 12, 13 } },
            .{ .id = 11, .role = "columnheader", .label = "Name", .row = at(0), .col = at(0) },
            .{ .id = 12, .role = "columnheader", .children = &.{14}, .row = at(0), .col = at(1) },
            .{ .id = 13, .role = "columnheader", .label = "City", .row = at(0), .col = at(2) },
            .{ .id = 14, .role = "text", .value = "Email" },
            .{ .id = 20, .role = "row", .children = &.{ 21, 22, 23 } },
            .{ .id = 21, .role = "rowheader", .label = "Ada Berg", .row = at(1), .col = at(0) },
            .{ .id = 22, .role = "gridcell", .label = "ada@example.com", .row = at(1), .col = at(1) },
            .{ .id = 23, .role = "gridcell", .label = "Oslo", .row = at(1), .col = at(2) },
            .{ .id = 30, .role = "row", .children = &.{ 31, 32, 33 } },
            .{ .id = 31, .role = "rowheader", .label = "Kim Lee", .row = at(2), .col = at(0) },
            .{ .id = 32, .role = "gridcell", .label = "kim@example.com", .row = at(2), .col = at(1) },
            .{ .id = 33, .role = "gridcell", .label = "Seoul", .row = at(2), .col = at(2) },
        };
        var t: TestTable = .{};
        defer t.deinit();
        // A header isn't its own.
        try t.expect(&nodes, 21, "Name");
        try t.expect(&nodes, 22, "Email");
        try t.expect(&nodes, 23, "City");
        try t.expect(&nodes, 33, "Kim Lee");
        // An update that changes nothing leaves it as it is.
        try t.expect(&nodes, 33, "Kim Lee");
        try t.expect(&nodes, 22, "Email, Ada Berg");
        try t.expect(&nodes, 12, "");
        // Not a cell, and then in from outside.
        try t.expect(&nodes, 20, "");
        try t.expect(&nodes, 33, "City, Kim Lee");
        // The surface lost the focus and has it again.
        t.news.leave(testing.allocator);
        try testing.expectEqualStrings("City, Kim Lee", t.news.textFor(33));
        try t.expect(&nodes, 33, "City, Kim Lee");
        try testing.expectEqualStrings("", t.news.textFor(32));
    }
}

test "headers in tables that aren't so simple" {
    var t: TestTable = .{};
    defer t.deinit();
    // Two header rows and a hidden header, far above the rows that are there,
    // and a table in a cell.
    const nodes = [_]Node{
        .{ .id = 1, .role = "table", .children = &.{ 10, 20, 30 } },
        .{ .id = 10, .role = "row", .children = &.{ 11, 12 } },
        .{ .id = 11, .role = "columnheader", .label = "2026" },
        .{ .id = 12, .role = "columnheader", .label = "2027" },
        .{ .id = 20, .role = "row", .children = &.{ 21, 22 } },
        .{ .id = 21, .role = "columnheader", .label = "May" },
        .{ .id = 22, .role = "columnheader", .label = "June", .hidden = true },
        .{ .id = 30, .role = "row", .row = 900, .children = &.{ 31, 32 } },
        .{ .id = 31, .role = "cell" },
        .{ .id = 32, .role = "cell", .children = &.{40} },
        .{ .id = 40, .role = "table", .children = &.{41} },
        .{ .id = 41, .role = "row", .children = &.{42} },
        .{ .id = 42, .role = "cell" },
    };
    try t.expect(&nodes, 31, "2026, May");
    try t.expect(&nodes, 32, "2027");
    try t.expect(&nodes, 42, "");
}

test "a table that scrolls says a header once" {
    var t: TestTable = .{};
    defer t.deinit();
    const header: Node = .{ .id = 2, .role = "row", .children = &.{3} };
    const name: Node = .{ .id = 3, .role = "columnheader", .label = "Name" };
    // The row the focus was on goes as the next one comes.
    for (0..3) |i| {
        const row: u32 = @intCast(10 * (i + 1));
        const nodes = [_]Node{
            .{ .id = 1, .role = "grid", .children = &.{ 2, row } },
            header,
            name,
            .{ .id = row, .role = "row", .row = row, .children = &.{row + 1} },
            .{ .id = row + 1, .role = "gridcell" },
        };
        try t.expect(&nodes, row + 1, if (i == 0) "Name" else "");
    }
}
