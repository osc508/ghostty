//! OSC 508: Semantic Tree Protocol
//!
//! A program uses this protocol to describe its interface to the terminal
//! as a tree of controls. This parser only splits a sequence into its
//! parts. `terminal/osc508` puts messages back together and validates
//! them.

const std = @import("std");
const osc = @import("../../osc.zig");

const assert = @import("../../../quirks.zig").inlineAssert;
const Parser = osc.Parser;
const OSCCommand = osc.Command;

/// `ESC ] 508 ; params ; payload ST`
pub const Command = struct {
    pub const C = void;

    /// The length of the whole sequence, from ESC through the terminator.
    len: usize,

    /// `key=value` pairs separated by colons.
    params: []const u8,

    /// Usually base64. Empty if the sequence has none.
    payload: []const u8,

    pub fn cval(_: Command) C {
        return {};
    }
};

pub fn parse(parser: *Parser, terminator_ch: ?u8) ?*OSCCommand {
    assert(parser.state == .@"508");

    const cap = if (parser.capture) |*c| c else {
        parser.state = .invalid;
        return null;
    };

    const data = cap.trailing();
    const terminator_len: usize = if (terminator_ch == 0x07) 1 else 2;
    const end = std.mem.indexOfScalar(u8, data, ';') orelse data.len;
    parser.command = .{ .semantic_tree = .{
        .len = "\x1b]508;".len + data.len + terminator_len,
        .params = data[0..end],
        .payload = if (end < data.len) data[end + 1 ..] else "",
    } };
    return &parser.command;
}

test "OSC 508: params and payload" {
    const testing = std.testing;
    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    const body = "508;t=update:f=1;eyJ9";
    p.nextSlice(body);
    const cmd = p.end('\x1b').?.semantic_tree;
    try testing.expectEqual("\x1b]".len + body.len + "\x1b\\".len, cmd.len);
    try testing.expectEqualStrings("t=update:f=1", cmd.params);
    try testing.expectEqualStrings("eyJ9", cmd.payload);
}

test "OSC 508: no payload" {
    const testing = std.testing;
    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    p.nextSlice("508;t=clear");
    const cmd = p.end(0x07).?.semantic_tree;
    try testing.expectEqualStrings("t=clear", cmd.params);
    try testing.expectEqualStrings("", cmd.payload);
}

test "OSC 508: longer than the fixed buffer" {
    const testing = std.testing;
    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    const payload: [4000]u8 = @splat('A');
    p.nextSlice("508;t=update:i=1:m=1;");
    p.nextSlice(&payload);
    try testing.expectEqualStrings(&payload, p.end('\x1b').?.semantic_tree.payload);
}

test "OSC 508: prefixes and longer numbers aren't it" {
    const testing = std.testing;
    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    for ([_][]const u8{ "50", "50;x", "508", "5080;t=clear" }) |input| {
        p.reset();
        p.nextSlice(input);
        try testing.expect(p.end('\x1b') == null);
    }
}
