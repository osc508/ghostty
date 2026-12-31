//! What to tell a screen reader about the text of the nodes that a program
//! describes its interface with (OSC 508), and about its changes.
//!
//! All positions count codepoints.
const std = @import("std");
const Allocator = std.mem.Allocator;
const glib = @import("glib");
const gtk = @import("gtk");
const pango = @import("pango");

const unicode = @import("../../../unicode/main.zig");

/// The codepoints of a text. What isn't UTF-8 becomes U+FFFD.
pub fn decode(alloc: Allocator, text: []const u8) Allocator.Error![]u21 {
    var out: std.ArrayList(u21) = try .initCapacity(alloc, text.len);
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        const end = @min(i + unicode.utf8.cpLen(text[i]), text.len);
        out.appendAssumeCapacity(std.unicode.utf8Decode(text[i..end]) catch 0xFFFD);
        i = end;
    }
    return try out.toOwnedSlice(alloc);
}

/// Where a text changed.
pub const Edit = struct {
    start: usize = 0,
    removed: usize = 0,
    inserted: usize = 0,
};

/// What changed between two texts. The caret is that of the new one.
pub fn findEdit(before: []const u21, after: []const u21, caret: usize) Edit {
    const shorter = @min(before.len, after.len);
    // Typing and deleting both leave the caret where the change ends, so
    // what's after it goes first. If the change was somewhere else, more than
    // that may be the same.
    const after_caret = sameEnd(before, after, @min(shorter, after.len -| caret));
    const most = shorter - after_caret;
    const start = std.mem.findDiff(u21, before[0..most], after[0..most]) orelse most;
    const end = sameEnd(before, after, shorter - start);
    return .{
        .start = start,
        .removed = before.len - start - end,
        .inserted = after.len - start - end,
    };
}

fn sameEnd(a: []const u21, b: []const u21, most: usize) usize {
    var n: usize = 0;
    while (n < most and a[a.len - 1 - n] == b[b.len - 1 - n]) n += 1;
    return n;
}

/// How far the caret moved, the furthest last.
pub const Move = enum { none, character, word, line, scrolled };

/// How the caret moved between two states of a text.
pub fn findMove(
    alloc: Allocator,
    before: []const u21,
    old_caret: usize,
    after: []const u21,
    new_caret: usize,
) Allocator.Error!Move {
    if (!std.mem.eql(u21, before, after)) {
        // Typing among lines that are alike can look like scrolling, but it
        // stays within its line.
        const edit = findEdit(before, after, new_caret);
        if (!hasNewline(before[edit.start..][0..edit.removed]) and
            !hasNewline(after[edit.start..][0..edit.inserted])) return .none;
        return if (try isScrolled(alloc, before, after)) .scrolled else .none;
    }
    const a = @min(old_caret, before.len);
    const b = @min(new_caret, after.len);
    if (a == b) return .none;
    const passed = after[@min(a, b)..@max(a, b)];
    if (hasNewline(passed)) return .line;
    return if (passed.len == 1) .character else .word;
}

fn hasNewline(text: []const u21) bool {
    return std.mem.findScalar(u21, text, '\n') != null;
}

/// Whether `after` is another part of the text that `before` is a part of: the
/// same lines, further up or down, or none of them after a jump.
fn isScrolled(alloc: Allocator, before: []const u21, after: []const u21) Allocator.Error!bool {
    const a = try splitLines(alloc, before) orelse return false;
    defer alloc.free(a);
    const b = try splitLines(alloc, after) orelse return false;
    defer alloc.free(b);

    const most = @max(a.len, b.len);
    if (overlaps(a, b, most) or overlaps(b, a, most)) return true;

    // A jump further away leaves nothing in common but lines that a text has
    // many of, such as a closing bracket. An edit leaves most lines, if
    // perhaps in other places.
    if (a.len < 3 or b.len < 3) return false;
    var filled: usize = 0;
    var same: usize = 0;
    for (b) |line| {
        if (line.len == 0) continue;
        filled += 1;
        for (a) |other| if (std.mem.eql(u21, line, other)) {
            same += 1;
            break;
        };
    }
    return same * 4 < filled;
}

/// Null if there are more lines than any window shows. That keeps comparing
/// them from taking long.
fn splitLines(alloc: Allocator, text: []const u21) Allocator.Error!?[]const []const u21 {
    var lines: std.ArrayList([]const u21) = .empty;
    errdefer lines.deinit(alloc);
    // The end of the last line isn't one more.
    const trimmed = if (std.mem.endsWith(u21, text, &.{'\n'})) text[0 .. text.len - 1] else text;
    var it = std.mem.splitScalar(u21, trimmed, '\n');
    while (it.next()) |line| {
        if (lines.items.len == 1000) {
            lines.deinit(alloc);
            return null;
        }
        try lines.append(alloc, line);
    }
    return try lines.toOwnedSlice(alloc);
}

/// Whether `lower` starts with the lines that `upper` ends with. Half of the
/// lines have to be the same, or two that aren't empty, as paging leaves little
/// more. Empty lines alone say nothing about where they're from.
fn overlaps(upper: []const []const u21, lower: []const []const u21, most: usize) bool {
    var by: usize = 1;
    next: while (by < upper.len) : (by += 1) {
        const same = @min(upper.len - by, lower.len);
        var filled: usize = 0;
        for (upper[by..][0..same], lower[0..same]) |x, y| {
            if (!std.mem.eql(u21, x, y)) continue :next;
            if (x.len > 0) filled += 1;
        }
        if (filled >= @as(usize, if (same * 2 >= most) 1 else 2)) return true;
    }
    return false;
}

/// Whether Orca would take a new name for the old one and say nothing. It
/// compares them as Python's difflib does, and skips names that are 85% the
/// same, such as those of numbered rows.
pub fn orcaSkips(alloc: Allocator, before: []const u8, after: []const u8) Allocator.Error!bool {
    const a = try fold(alloc, before);
    defer alloc.free(a);
    const b = try fold(alloc, after);
    defer alloc.free(b);
    if (a.len == 0 or b.len == 0) return a.len == b.len;
    if (a.len > 500 or b.len > 500) return true;
    const same: f64 = @floatFromInt(2 * matching(a, b));
    // A little under Orca's limit: hearing a name twice beats not at all.
    return same / @as(f64, @floatFromInt(a.len + b.len)) >= 0.84;
}

fn fold(alloc: Allocator, text: []const u8) Allocator.Error![]u21 {
    const out = try decode(alloc, text);
    for (out) |*cp| cp.* = std.math.cast(u21, glib.unicharTolower(cp.*)) orelse cp.*;
    return out;
}

/// The characters in the longest text that both have, and in the longest ones
/// on either side of it, and so on. Neither has more than 500.
fn matching(a: []const u21, b: []const u21) usize {
    var lengths: [501]u16 = @splat(0);
    var best: usize = 0;
    var at_a: usize = 0;
    var at_b: usize = 0;
    for (a, 0..) |x, i| {
        var j = b.len;
        while (j > 0) : (j -= 1) {
            lengths[j] = if (x == b[j - 1]) lengths[j - 1] + 1 else 0;
            if (lengths[j] > best) {
                best = lengths[j];
                at_a = i + 1 - best;
                at_b = j - best;
            }
        }
    }
    if (best == 0) return 0;
    return best + matching(a[0..at_a], b[0..at_b]) +
        matching(a[at_a + best ..], b[at_b + best ..]);
}

/// A part of a text.
pub const Span = struct { start: usize, end: usize };

/// The line, word or sentence around a position. As in GTK's own text view, a
/// word or sentence runs up to the next one, all of them stop at the end of the
/// line, and a line is given without its newline.
///
/// Text without a caret has no current line, so all of it is given for one.
pub fn around(
    alloc: Allocator,
    text: []const u8,
    offset: usize,
    granularity: gtk.AccessibleTextGranularity,
    has_caret: bool,
) Allocator.Error!Span {
    const cps = try decode(alloc, text);
    defer alloc.free(cps);
    const at = @min(offset, cps.len);
    if (granularity == .character) return .{ .start = at, .end = @min(at + 1, cps.len) };
    const unit = granularity == .word or granularity == .sentence;
    if (!unit and !has_caret) return .{ .start = 0, .end = cps.len };

    const first = if (std.mem.findScalarLast(u21, cps[0..at], '\n')) |i| i + 1 else 0;
    const last = std.mem.findScalarPos(u21, cps, at, '\n') orelse cps.len;
    if (!unit or first == last) return .{ .start = first, .end = last };

    const line = try alloc.dupeSentinel(
        u8,
        text[unicode.utf8.cpToByte(text, first)..unicode.utf8.cpToByte(text, last)],
        0,
    );
    defer alloc.free(line);
    const attrs = try alloc.alloc(pango.LogAttr, last - first + 1);
    defer alloc.free(attrs);
    @memset(attrs, std.mem.zeroes(pango.LogAttr));
    pango.getLogAttrs(
        line,
        @intCast(line.len),
        -1,
        pango.Language.getDefault(),
        attrs.ptr,
        @intCast(attrs.len),
    );
    // At the end of the line, it's the last one.
    var start = @min(at, last - 1);
    var end = start + 1;
    while (start > first and !begins(attrs[start - first], granularity)) start -= 1;
    while (end < last and !begins(attrs[end - first], granularity)) end += 1;
    return .{ .start = start, .end = end };
}

fn begins(attr: pango.LogAttr, granularity: gtk.AccessibleTextGranularity) bool {
    const bits = attr.bitfields0;
    return (if (granularity == .word) bits.f_is_word_start else bits.f_is_sentence_start) != 0;
}

/// Whether there's anything in a text but spaces and the like.
pub fn isBlank(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const end = @min(i + unicode.utf8.cpLen(text[i]), text.len);
        const cp = std.unicode.utf8Decode(text[i..end]) catch return false;
        if (glib.unicharIsspace(cp) == 0) return false;
        i = end;
    }
    return true;
}

//---------------------------------------------------------------
// Tests

const testing = std.testing;

fn testEdit(before: []const u8, after: []const u8, caret: usize) !Edit {
    const a = try decode(testing.allocator, before);
    defer testing.allocator.free(a);
    const b = try decode(testing.allocator, after);
    defer testing.allocator.free(b);
    return findEdit(a, b, caret);
}

fn testMove(before: []const u8, old_caret: usize, after: []const u8, caret: usize) !Move {
    const a = try decode(testing.allocator, before);
    defer testing.allocator.free(a);
    const b = try decode(testing.allocator, after);
    defer testing.allocator.free(b);
    return findMove(testing.allocator, a, old_caret, b, caret);
}

test "an edit is where the caret is" {
    try testing.expectEqual(Edit{ .start = 2, .inserted = 1 }, try testEdit("aa", "aaa", 3));
    try testing.expectEqual(Edit{ .start = 0, .inserted = 1 }, try testEdit("aa", "aaa", 1));
    try testing.expectEqual(Edit{ .start = 1, .removed = 1 }, try testEdit("aå", "a", 1));
    try testing.expectEqual(Edit{ .start = 1, .removed = 1, .inserted = 2 }, try testEdit("abc", "axyc", 3));
    // The caret is somewhere else.
    try testing.expectEqual(Edit{ .start = 1, .removed = 1 }, try testEdit("abc", "ac", 0));
    try testing.expectEqual(Edit{ .start = 3 }, try testEdit("abc", "abc", 1));
}

test "how the caret moved" {
    const text = "one two\nthree";
    try testing.expectEqual(.none, try testMove(text, 3, text, 3));
    try testing.expectEqual(.character, try testMove(text, 3, text, 4));
    try testing.expectEqual(.word, try testMove(text, 4, text, 0));
    try testing.expectEqual(.line, try testMove(text, 7, text, 8));
    // Typing isn't moving, and nor is a new line.
    try testing.expectEqual(.none, try testMove("one", 3, "ones", 4));
    try testing.expectEqual(.none, try testMove("a\nb\nc\nd", 1, "a\n\nb\nc\nd", 2));
    // Other lines of the same text are.
    try testing.expectEqual(.scrolled, try testMove("a\nb\nc\nd", 6, "b\nc\nd\ne", 6));
    try testing.expectEqual(.scrolled, try testMove("b\nc\nd\ne", 0, "a\nb\nc\nd", 0));
    try testing.expectEqual(.scrolled, try testMove("a\nb\nc\nd", 6, "k\nl\nm\nn", 6));
}

test "names that Orca takes for the same" {
    const alloc = testing.allocator;
    try testing.expect(try orcaSkips(alloc, "Item number 1 of the list", "Item number 2 of the list"));
    try testing.expect(try orcaSkips(alloc, "Save", "SAVE"));
    try testing.expect(!try orcaSkips(alloc, "Play", "Pause"));
    try testing.expect(!try orcaSkips(alloc, "", "Pause"));
}

test "the line, word and character around a position" {
    const alloc = testing.allocator;
    const text = "én två\n\nthree";
    try testing.expectEqual(Span{ .start = 0, .end = 6 }, try around(alloc, text, 6, .line, true));
    try testing.expectEqual(Span{ .start = 7, .end = 7 }, try around(alloc, text, 7, .line, true));
    try testing.expectEqual(Span{ .start = 8, .end = 13 }, try around(alloc, text, 99, .line, true));
    try testing.expectEqual(Span{ .start = 0, .end = 13 }, try around(alloc, text, 3, .line, false));
    try testing.expectEqual(Span{ .start = 0, .end = 3 }, try around(alloc, text, 1, .word, true));
    try testing.expectEqual(Span{ .start = 3, .end = 6 }, try around(alloc, text, 6, .word, true));
    try testing.expectEqual(Span{ .start = 5, .end = 6 }, try around(alloc, text, 5, .character, true));
    try testing.expectEqual(Span{ .start = 13, .end = 13 }, try around(alloc, text, 13, .character, true));
}

test "what counts as blank" {
    try testing.expect(isBlank(""));
    try testing.expect(isBlank(" \t\u{3000}"));
    try testing.expect(!isBlank(" å"));
}
