//! Scrolls along with a screen reader that says where it is.
//!
//! A screen reader such as Orca doesn't ask an application to scroll to
//! what it's reading, but tells everyone on the accessibility bus where it
//! is, for magnifiers. That's how text that's scrolled out of view can come
//! into view as it's read.
//!
//! GTK keeps the D-Bus paths of its objects to itself, so they're told from
//! others by their accessible ids, which it has had since 4.22. With an older
//! one, nothing here happens.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");

const gtk_version = @import("../gtk_version.zig");
const Application = @import("application.zig").Application;
const Surface = @import("surface.zig").Surface;

const log = std.log.scoped(.gtk_ghostty_semantic_reader);

/// Where the reader is in one surface.
pub const Place = struct {
    /// Tells the surface from others. It's 0 until it has something that can
    /// be scrolled to.
    serial: u32 = 0,
    node: ?u32 = null,
};

/// Everything here runs on the main thread.
var surfaces: std.AutoHashMapUnmanaged(u32, *Surface) = .empty;
var last_serial: u32 = 0;
var started = false;
var by_pointer = false;

/// Call when a surface has something that can be scrolled to.
pub fn follow(surface: *Surface, place: *Place) void {
    if (place.serial != 0 or !gtk_version.atLeast(4, 22, 0)) return;
    const serial = last_serial +% 1;
    surfaces.put(Application.default().allocator(), serial, surface) catch return;
    last_serial = serial;
    place.serial = serial;
    start();
}

pub fn unfollow(place: *Place) void {
    if (place.serial != 0) _ = surfaces.remove(place.serial);
    place.* = .{};
}

/// The accessible id of a node, which GTK frees.
pub fn accessibleId(serial: u32, node: u32) ?[*:0]u8 {
    if (serial == 0) return null;
    var buf: [64]u8 = undefined;
    const id = std.fmt.bufPrintSentinel(&buf, "ghostty-osc508-{d}-{d}-{d}", .{
        std.c.getpid(),
        serial,
        node,
    }, 0) catch return null;
    return glib.strdup(id.ptr);
}

const At = struct { serial: u32, node: u32 };

fn parse(id: []const u8, pid: i64) ?At {
    var it = std.mem.splitScalar(u8, id, '-');
    if (!std.mem.eql(u8, it.next() orelse return null, "ghostty")) return null;
    if (!std.mem.eql(u8, it.next() orelse return null, "osc508")) return null;
    if ((std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null) != pid) return null;
    const serial = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const node = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    return .{ .serial = serial, .node = node };
}

fn start() void {
    if (started) return;
    started = true;
    const session = gio.busGetSync(.session, null, null) orelse return;
    defer session.unref();
    session.call(
        "org.a11y.Bus",
        "/org/a11y/bus",
        "org.a11y.Bus",
        "GetAddress",
        null,
        null,
        .{},
        -1,
        null,
        &addressed,
        null,
    );
}

fn addressed(source: ?*gobject.Object, res: *gio.AsyncResult, _: ?*anyopaque) callconv(.c) void {
    const reply = finish(source, res) orelse return;
    defer reply.unref();
    if (!isType(reply, "(s)")) return;
    const address = reply.getChildValue(0);
    defer address.unref();
    gio.DBusConnection.newForAddress(
        address.getString(null),
        .{ .authentication_client = true, .message_bus_connection = true },
        null,
        null,
        &connected,
        null,
    );
}

/// The connection stays for as long as the process does.
fn connected(_: ?*gobject.Object, res: *gio.AsyncResult, _: ?*anyopaque) callconv(.c) void {
    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();
    const bus = gio.DBusConnection.newForAddressFinish(res, &err) orelse {
        log.warn("unable to connect to the accessibility bus", .{});
        return;
    };
    bus.setExitOnClose(@intFromBool(false));
    _ = bus.signalSubscribe(
        null,
        "org.a11y.atspi.Event.ScreenReader",
        null,
        null,
        null,
        .{},
        &moved,
        null,
        null,
    );
}

fn moved(
    bus: *gio.DBusConnection,
    _: ?[*:0]const u8,
    _: [*:0]const u8,
    _: [*:0]const u8,
    signal: [*:0]const u8,
    params: *glib.Variant,
    _: ?*anyopaque,
) callconv(.c) void {
    if (surfaces.count() == 0 or !isType(params, "(siiva{sv})")) return;

    // What the pointer is over is in view already.
    if (std.mem.eql(u8, std.mem.span(signal), "ModeChanged")) {
        const mode = params.getChildValue(0);
        defer mode.unref();
        by_pointer = std.mem.startsWith(u8, std.mem.span(mode.getString(null)), "mouse");
        return;
    }
    if (by_pointer) return;

    const boxed = params.getChildValue(3);
    defer boxed.unref();
    const where = boxed.getVariant();
    defer where.unref();
    if (!isType(where, "(so)")) return;
    const name = where.getChildValue(0);
    defer name.unref();
    const path = where.getChildValue(1);
    defer path.unref();

    const args = [_]*glib.Variant{
        glib.Variant.newString("org.a11y.atspi.Accessible"),
        glib.Variant.newString("AccessibleId"),
    };
    bus.call(
        name.getString(null),
        path.getString(null),
        "org.freedesktop.DBus.Properties",
        "Get",
        glib.Variant.newTuple(&args, args.len),
        null,
        .{ .no_auto_start = true },
        1000,
        null,
        &answered,
        null,
    );
}

fn answered(source: ?*gobject.Object, res: *gio.AsyncResult, _: ?*anyopaque) callconv(.c) void {
    const reply = finish(source, res) orelse return;
    defer reply.unref();
    if (!isType(reply, "(v)")) return;
    const boxed = reply.getChildValue(0);
    defer boxed.unref();
    const id = boxed.getVariant();
    defer id.unref();
    if (!isType(id, "s")) return;

    const at = parse(std.mem.span(id.getString(null)), std.c.getpid());
    var it = surfaces.iterator();
    while (it.next()) |entry| {
        const node = if (at) |v| (if (v.serial == entry.key_ptr.*) v.node else null) else null;
        entry.value_ptr.*.semanticTree().readerAt(node);
    }
}

fn finish(source: ?*gobject.Object, res: *gio.AsyncResult) ?*glib.Variant {
    const bus = gobject.ext.cast(gio.DBusConnection, source orelse return null) orelse return null;
    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();
    return bus.callFinish(res, &err);
}

fn isType(value: *glib.Variant, name: [:0]const u8) bool {
    return std.mem.eql(u8, std.mem.span(value.getTypeString()), name);
}

test parse {
    const testing = std.testing;
    try testing.expectEqual(At{ .serial = 2, .node = 30 }, parse("ghostty-osc508-7-2-30", 7).?);
    try testing.expectEqual(null, parse("ghostty-osc508-8-2-30", 7));
    try testing.expectEqual(null, parse("ghostty-osc508-7-2", 7));
    try testing.expectEqual(null, parse("ghostty-osc508-7-2-30-1", 7));
    try testing.expectEqual(null, parse("vte-osc508-7-2-30", 7));
    try testing.expectEqual(null, parse("", 7));
}
