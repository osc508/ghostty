//! The text of a terminal viewport as accessibility clients read it:
//! one line per row, with the width of each character and the caret.
//! The text comes from the plain-text formatter.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");
const formatter = terminal.formatter;
const unicode = @import("../unicode/main.zig");
const offsets = @import("offsets.zig");

/// One viewport snapshot. `build` reuses its buffers.
pub const Snapshot = struct {
    /// One line per viewport row.
    text: std.ArrayList(u8) = .empty,

    /// Columns covered by each codepoint of `text`; see
    /// `offsets.CellWidths`. A newline covers 0.
    widths: std.ArrayList(u8) = .empty,

    /// The caret, as a codepoint offset. The end of the text when the
    /// cursor is outside the viewport.
    caret: offsets.CodepointOffset = 0,

    /// Kept only to reuse its memory.
    pin_map: formatter.PinMap.Map = .empty,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        self.text.deinit(alloc);
        self.widths.deinit(alloc);
        self.pin_map.deinit(alloc);
        self.* = undefined;
    }

    /// Empty it, but keep its memory.
    pub fn clear(self: *Snapshot) void {
        self.text.clearRetainingCapacity();
        self.widths.clearRetainingCapacity();
        self.pin_map.clearRetainingCapacity();
        self.caret = 0;
    }

    pub fn cellWidths(self: *const Snapshot) offsets.CellWidths {
        return .{ .per_cp = self.widths.items };
    }

    /// Compares the text and the caret.
    pub fn eql(self: *const Snapshot, other: *const Snapshot) bool {
        return self.caret == other.caret and
            std.mem.eql(u8, self.text.items, other.text.items);
    }
};

/// Some of the cells of the active area. There's always at least one.
pub const Area = struct {
    col: usize,
    row: usize,
    cols: usize,
    rows: usize,

    /// The part of `[col, row, cols, rows]` that's on a screen with this
    /// many cells, or null if none is. `top` is the row of the screen that
    /// rows are counted from, which can be above it.
    pub fn clip(
        bounds: [4]i32,
        top: i64,
        screen_cols: usize,
        screen_rows: usize,
    ) ?Area {
        const left: i64 = @max(bounds[0], 0);
        const right: i64 = @min(@as(i64, bounds[0]) + bounds[2], @as(i64, @intCast(screen_cols)));
        const upper: i64 = @max(top + bounds[1], 0);
        const lower: i64 = @min(top + bounds[1] + bounds[3], @as(i64, @intCast(screen_rows)));
        if (left >= right or upper >= lower) return null;
        return .{
            .col = @intCast(left),
            .row = @intCast(upper),
            .cols = @intCast(right - left),
            .rows = @intCast(lower - upper),
        };
    }
};

/// Build the snapshot of the viewport of `screen` into `snap`,
/// replacing what it held.
pub fn build(
    alloc: Allocator,
    snap: *Snapshot,
    screen: *const terminal.Screen,
) Allocator.Error!void {
    const pages = &screen.pages;
    try buildRows(alloc, snap, screen, .{
        .top_left = pages.getTopLeft(.viewport),
        .bottom_right = pages.getBottomRight(.viewport),
        .rows = pages.rows,
        .cols = pages.cols,
    });
    snap.caret = caretOffset(snap, screen);
}

/// Like `build`, but for some of the cells of the active area, such as a pane
/// that a program shows a shell in. Returns whether the cursor is in there.
/// If it isn't, the caret is at the end of the text.
///
/// Programs often fill such a pane with spaces, so those at the end of a row
/// are dropped, except for any before the cursor.
pub fn buildArea(
    alloc: Allocator,
    snap: *Snapshot,
    screen: *const terminal.Screen,
    area: Area,
) Allocator.Error!bool {
    const pages = &screen.pages;
    assert(area.cols > 0 and area.col + area.cols <= pages.cols);
    assert(area.rows > 0 and area.row + area.rows <= pages.rows);
    try buildRows(alloc, snap, screen, .{
        .top_left = pages.pin(.{ .active = .{
            .x = @intCast(area.col),
            .y = @intCast(area.row),
        } }).?,
        .bottom_right = pages.pin(.{ .active = .{
            .x = @intCast(area.col + area.cols - 1),
            .y = @intCast(area.row + area.rows - 1),
        } }),
        .rows = area.rows,
        .col = area.col,
        .cols = area.cols,
    });

    const x: usize = screen.cursor.x;
    const y: usize = screen.cursor.y;
    const cursor: ?offsets.GridPos = if (x >= area.col and x < area.col + area.cols and
        y >= area.row and y < area.row + area.rows)
        .{ .row = @intCast(y - area.row), .col = @intCast(x - area.col) }
    else
        null;
    trimRows(snap, cursor);

    snap.caret = snap.widths.items.len;
    const pos = cursor orelse return false;
    if (offsets.rowColToCp(
        snap.text.items,
        snap.cellWidths(),
        pos.row,
        pos.col,
    )) |cp| snap.caret = cp;
    return true;
}

/// Which cells to read.
const Rows = struct {
    top_left: terminal.Pin,
    bottom_right: ?terminal.Pin,
    rows: usize,
    col: usize = 0,
    cols: usize,
};

/// Build everything but the caret.
fn buildRows(
    alloc: Allocator,
    snap: *Snapshot,
    screen: *const terminal.Screen,
    cells: Rows,
) Allocator.Error!void {
    snap.clear();

    const pages = &screen.pages;

    {
        // Keep spaces printed at the end of a row, such as the one after
        // a prompt, so that typing a space changes the text. Empty cells
        // are still dropped.
        var f: formatter.PageListFormatter = .init(pages, .{
            .emit = .plain,
            .trim = false,
        });
        f.top_left = cells.top_left;
        f.bottom_right = cells.bottom_right;
        f.rectangle = cells.cols < pages.cols;
        f.pin_map = .{ .alloc = alloc, .map = &snap.pin_map };

        var aw: std.Io.Writer.Allocating = .fromArrayList(alloc, &snap.text);
        defer snap.text = aw.toArrayList();
        f.format(&aw.writer) catch return error.OutOfMemory;
    }

    // The formatter drops blank rows at the bottom. Add them back so that
    // line N of the text is row N of what's read.
    const newlines = std.mem.countScalar(u8, snap.text.items, '\n');
    if (newlines + 1 < cells.rows) {
        try snap.text.appendNTimes(alloc, '\n', cells.rows - 1 - newlines);
    }

    try recordWidths(alloc, snap, cells);
}

/// Drop the spaces at the end of each row, but none before the cursor: after
/// a prompt, or a space that was just typed, the cursor isn't at the word.
fn trimRows(snap: *Snapshot, cursor: ?offsets.GridPos) void {
    const text = snap.text.items;
    const widths = snap.widths.items;
    var byte: usize = 0;
    var cp: usize = 0;
    var out_byte: usize = 0;
    var out_cp: usize = 0;
    var row: usize = 0;
    while (true) : (row += 1) {
        const end = std.mem.indexOfScalarPos(u8, text, byte, '\n') orelse text.len;
        const cps = unicode.utf8.cpCount(text[byte..end]);

        var cols: usize = 0;
        for (widths[cp..][0..cps]) |w| cols += w;
        const keep: usize = if (cursor) |c| (if (c.row == row) c.col else 0) else 0;
        var spaces: usize = 0;
        while (byte + spaces < end and text[end - 1 - spaces] == ' ' and cols > keep) {
            spaces += 1;
            cols -= 1;
        }

        // The newline, if there is one, has a width too.
        const newline = @intFromBool(end < text.len);
        const len = end - byte - spaces;
        const count = cps - spaces;
        std.mem.copyForwards(u8, text[out_byte..], text[byte..][0..len]);
        std.mem.copyForwards(u8, widths[out_cp..], widths[cp..][0..count]);
        out_byte += len;
        out_cp += count;
        if (newline == 0) break;
        text[out_byte] = '\n';
        widths[out_cp] = 0;
        out_byte += 1;
        out_cp += 1;
        byte = end + 1;
        cp += cps + 1;
    }
    snap.text.shrinkRetainingCapacity(out_byte);
    snap.widths.shrinkRetainingCapacity(out_cp);
}

/// Fill `snap.widths` from the cells the formatter mapped each byte to.
fn recordWidths(alloc: Allocator, snap: *Snapshot, cells: Rows) Allocator.Error!void {
    const text = snap.text.items;
    const map = &snap.pin_map;

    try snap.widths.ensureTotalCapacity(alloc, text.len);

    // Later codepoints of a grapheme map to the same cell as the first
    // one, and cover no columns.
    var prev: ?terminal.Pin = null;

    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        defer i += len;

        if (text[i] == '\n') {
            snap.widths.appendAssumeCapacity(0);
            prev = null;
            continue;
        }

        const pin = map.get(i) orelse {
            snap.widths.appendAssumeCapacity(1);
            prev = null;
            continue;
        };

        if (prev) |p| if (p.eql(pin)) {
            snap.widths.appendAssumeCapacity(0);
            continue;
        };
        prev = pin;

        // The formatter skips the spacer cell after a wide character.
        const wide = pin.rowAndCell().cell.wide == .wide;
        // Half of one can be outside what's read.
        const start = @max(pin.x, cells.col);
        const end = @min(@as(usize, pin.x) + if (wide) @as(usize, 2) else 1, cells.col + cells.cols);
        snap.widths.appendAssumeCapacity(@intCast(end -| start));
    }
}

/// The codepoint under the cursor. Past the end of its row, the end of
/// that row.
fn caretOffset(snap: *const Snapshot, screen: *const terminal.Screen) offsets.CodepointOffset {
    const text = snap.text.items;
    const widths = snap.widths.items;
    const cp_count = widths.len;

    const pt = screen.pages.pointFromPin(
        .viewport,
        screen.cursor.page_pin.*,
    ) orelse return cp_count;
    const cursor = pt.coord();
    if (cursor.y >= screen.pages.rows) return cp_count;

    var cp: usize = 0;
    var byte: usize = 0;
    var row: usize = 0;
    while (row < cursor.y) : (cp += 1) {
        if (byte >= text.len) return cp_count;
        if (text[byte] == '\n') row += 1;
        byte += std.unicode.utf8ByteSequenceLength(text[byte]) catch 1;
    }

    var col: usize = 0;
    while (byte < text.len and text[byte] != '\n') : (cp += 1) {
        const w = widths[cp];
        if (w > 0 and cursor.x < col + w) return cp;
        col += w;
        byte += std.unicode.utf8ByteSequenceLength(text[byte]) catch 1;
    }
    return cp;
}

const testing = std.testing;

fn testBuild(t: *terminal.Terminal, snap: *Snapshot) !void {
    try build(testing.allocator, snap, t.screens.active);
    try testing.expectEqual(
        unicode.utf8.cpCount(snap.text.items),
        snap.widths.items.len,
    );
}

test "a11y text: rows joined by newline, trailing blanks trimmed" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);

    try t.printString("hello");
    t.carriageReturn();
    try t.linefeed();
    try t.printString("world");

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    // Row 3 is blank but still has a line.
    try testing.expectEqualStrings("hello\nworld\n", snap.text.items);
}

test "a11y text: printed trailing spaces are text" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 1 });
    defer t.deinit(alloc);

    // A prompt, and a space typed after a word at the end of the line.
    try t.printString("$ ls ");

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    try testing.expectEqualStrings("$ ls ", snap.text.items);
    try testing.expectEqual(5, snap.caret);
}

test "a11y text: every viewport row has a line, even blank ones" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);

    t.setCursorPos(2, 1);
    try t.printString("mid");
    t.setCursorPos(5, 3);

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    try testing.expectEqualStrings("\nmid\n\n\n", snap.text.items);
    try testing.expectEqual(snap.widths.items.len, snap.caret);
}

test "a11y text: widths report the columns each codepoint covers" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 20, .rows = 2 });
    defer t.deinit(alloc);

    try t.printString("wide 日本語 tail");

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    // The last 0 is the newline before row 2.
    try testing.expectEqualSlices(
        u8,
        &.{ 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 0 },
        snap.widths.items,
    );

    // 't' of "tail" is codepoint 9 but column 12.
    const text = snap.text.items;
    const t_byte = std.mem.indexOf(u8, text, "tail").?;
    const cp_idx = unicode.utf8.cpCount(text[0..t_byte]);
    try testing.expectEqual(9, cp_idx);
    try testing.expectEqual(12, offsets.cpToGrid(text, snap.cellWidths(), cp_idx).col);
}

test "a11y text: combining marks cover no columns" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 1 });
    defer t.deinit(alloc);

    // 'e' and a combining acute accent: two codepoints in one cell.
    try t.printString("e\u{0301}x");

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    try testing.expectEqualStrings("e\u{0301}x", snap.text.items);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 1 }, snap.widths.items);
}

test "a11y text: intermediate blanks preserved as spaces" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 1 });
    defer t.deinit(alloc);

    try t.printString("ab");
    t.setCursorPos(1, 6);
    try t.printString("cd");

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    try testing.expectEqualStrings("ab   cd", snap.text.items);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 1, 1, 1 }, snap.widths.items);
}

test "a11y text: cursor anchors past trailing blanks" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);

    try t.printString("hi");
    t.carriageReturn();
    try t.linefeed();
    try t.printString("abc");

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    // The cursor is after "abc": the end of its row, not of the text.
    try testing.expectEqualStrings("hi\nabc\n", snap.text.items);
    try testing.expectEqual(6, snap.caret);
}

test "a11y text: cursor inside an interior blank run lands on its column" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 1 });
    defer t.deinit(alloc);

    try t.printString("ab");
    t.setCursorPos(1, 7);
    try t.printString("cd");
    // On the second of the four spaces.
    t.setCursorPos(1, 4);

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    try testing.expectEqualStrings("ab    cd", snap.text.items);
    try testing.expectEqual(3, snap.caret);
}

test "a11y text: cursor on a wide character's spacer lands on the character" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 1 });
    defer t.deinit(alloc);

    // 日 covers columns 2 and 3. The cursor is on column 3.
    try t.printString("ab日cd");
    t.setCursorPos(1, 4);

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    try testing.expectEqualStrings("ab日cd", snap.text.items);
    try testing.expectEqual(2, snap.caret);
}

test "a11y text: the caret follows the cursor's row when scrolled back" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);

    // "1" and "2" scroll into history.
    for (0..5) |i| {
        if (i > 0) {
            t.carriageReturn();
            try t.linefeed();
        }
        try t.print('1' + @as(u21, @intCast(i)));
    }

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);

    try testBuild(&t, &snap);
    try testing.expectEqualStrings("3\n4\n5", snap.text.items);
    try testing.expectEqual(5, snap.caret);

    // The cursor's row is now below the viewport. Counting rows from the
    // top of the active area would put the caret after "4".
    t.scrollViewport(.{ .delta = -1 });
    try testBuild(&t, &snap);
    try testing.expectEqualStrings("2\n3\n4", snap.text.items);
    try testing.expectEqual(snap.widths.items.len, snap.caret);
}

test "a11y text: an area has only its own cells, one line per row" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 12, .rows = 5 });
    defer t.deinit(alloc);

    // A pane between two borders, filled with spaces up to the right one.
    for ([_][]const u8{ "+----------+", "|$ ls      |", "|          |", "|a  b      |", "+----------+" }, 1..) |line, row| {
        t.setCursorPos(row, 1);
        try t.printString(line);
    }
    t.setCursorPos(2, 6);

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    const area: Area = .{ .col = 1, .row = 1, .cols = 10, .rows = 3 };
    try testing.expect(try buildArea(alloc, &snap, t.screens.active, area));
    try testing.expectEqualStrings("$ ls\n\na  b", snap.text.items);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 0, 0, 1, 1, 1, 1 }, snap.widths.items);
    try testing.expectEqual(4, snap.caret);

    // A typed space moves the cursor, and then it's a part of the text.
    t.setCursorPos(2, 7);
    try testing.expect(try buildArea(alloc, &snap, t.screens.active, area));
    try testing.expectEqualStrings("$ ls \n\na  b", snap.text.items);
    try testing.expectEqual(5, snap.caret);

    // On the border.
    t.setCursorPos(2, 12);
    try testing.expect(!try buildArea(alloc, &snap, t.screens.active, area));
    try testing.expectEqualStrings("$ ls\n\na  b", snap.text.items);
    try testing.expectEqual(10, snap.caret);
}

test "a11y text: an area with wide characters, some of them cut in half" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 12, .rows = 2 });
    defer t.deinit(alloc);

    try t.printString("a日b🎉e\u{0301}語");
    t.setCursorPos(1, 7);

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    // From the second half of 日 to the first half of 語.
    const area: Area = .{ .col = 2, .row = 0, .cols = 6, .rows = 2 };
    try testing.expect(try buildArea(alloc, &snap, t.screens.active, area));
    try testing.expectEqualStrings("日b🎉e\u{0301}語\n", snap.text.items);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 2, 1, 0, 1, 0 }, snap.widths.items);
    // On the e.
    try testing.expectEqual(3, snap.caret);
}

test "a11y text: an area stays on the active screen when scrolled back" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);
    for (0..5) |i| {
        if (i > 0) {
            t.carriageReturn();
            try t.linefeed();
        }
        try t.print('1' + @as(u21, @intCast(i)));
    }
    t.scrollViewport(.{ .delta = -1 });

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testing.expect(try buildArea(alloc, &snap, t.screens.active, .{ .col = 0, .row = 1, .cols = 10, .rows = 2 }));
    try testing.expectEqualStrings("4\n5", snap.text.items);
    try testing.expectEqual(3, snap.caret);
}

test "a11y text: areas are cut off at the edges of the screen" {
    const expect = testing.expectEqual;
    try expect(Area{ .col = 0, .row = 5, .cols = 78, .rows = 10 }, Area.clip(.{ 0, 5, 78, 10 }, 0, 80, 24).?);
    try expect(Area{ .col = 0, .row = 0, .cols = 80, .rows = 24 }, Area.clip(.{ -5, -5, 200, 200 }, 0, 80, 24).?);
    // Rows are counted from above the screen.
    try expect(Area{ .col = 2, .row = 0, .cols = 4, .rows = 1 }, Area.clip(.{ 2, 1, 4, 3 }, -3, 80, 24).?);
    try expect(null, Area.clip(.{ 0, 24, 10, 1 }, 0, 80, 24));
    try expect(null, Area.clip(.{ 80, 0, 10, 1 }, 0, 80, 24));
    try expect(null, Area.clip(.{ 0, 0, 0, 1 }, 0, 80, 24));
    try expect(null, Area.clip(.{ 0, 0, -3, 1 }, 0, 80, 24));
    const max = std.math.maxInt(i32);
    try expect(null, Area.clip(.{ max, max, max, max }, -max, 80, 24));
}

test "a11y text: rebuilding into a used snapshot replaces it" {
    const alloc = testing.allocator;
    var t = try terminal.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    try t.printString("first");

    var snap: Snapshot = .{};
    defer snap.deinit(alloc);
    try testBuild(&t, &snap);

    t.eraseDisplay(.complete, false);
    t.setCursorPos(1, 1);
    try t.printString("2nd");
    try testBuild(&t, &snap);

    try testing.expectEqualStrings("2nd\n", snap.text.items);
}
