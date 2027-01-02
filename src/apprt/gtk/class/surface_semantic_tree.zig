//! Presents the tree a program describes its interface with (OSC 508) to
//! assistive technologies, as GtkAccessible objects under the surface.
//!
//! Each node of the tree is a `GhosttySemanticNode`, which is a GObject
//! but not a widget. The tree hangs under the surface, ahead of its widget
//! children. GTK has no public way to say that the children of a
//! non-widget accessible changed, but it sends a child-added or
//! child-removed event when the `hidden` state of one changes, so that's
//! what is used here.
//!
//! Sync with: `SemanticTreePresenter` in the macOS app.
const Presenter = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const gdk = @import("gdk");
const glib = @import("glib");
const gio = @import("gio");
const gobject = @import("gobject");
const gtk = @import("gtk");

const osc508 = @import("../../../terminal/main.zig").osc508;
const unicode = @import("../../../unicode/main.zig");
const gtk_version = @import("../gtk_version.zig");
const scale_util = @import("../scale.zig");
const Common = @import("../class.zig").Common;
const Application = @import("application.zig").Application;
const Surface = @import("surface.zig").Surface;
const CoreSurface = @import("../../../Surface.zig");
const Snapshot = CoreSurface.SemanticTreeSnapshot;
const Headers = @import("surface_semantic_headers.zig").News;
const semantic_text = @import("surface_semantic_text.zig");
const semantic_reader = @import("surface_semantic_reader.zig");
const i18n = @import("../../../os/i18n.zig");

const log = std.log.scoped(.gtk_ghostty_semantic_tree);

/// The nodes by id. Each holds a reference.
nodes: std.AutoHashMapUnmanaged(u32, *SemanticNode) = .empty,

/// The node of the root, if there's a tree.
root: ?*SemanticNode = null,

/// The node that has the focus as far as assistive technologies know.
focused: ?*SemanticNode = null,

/// The node the user is at in the program, whether or not the surface
/// has the focus.
focus_id: ?u32 = null,

/// Whether that node was checked, and whether it was open.
focus_checked: @FieldType(osc508.Node, "checked") = null,
focus_expanded: ?bool = null,

/// The headers to say with the table cell that has the focus.
headers: Headers = .{},

/// The item a focused text field said was current, and a hash of what
/// was said about it, so it's read again only when it changes.
active_said: ?struct { id: u32, hash: u64 } = null,

/// What each live region said last time.
live: std.AutoHashMapUnmanaged(u32, LiveText) = .empty,

/// The name and description of the node that the user is at.
name: ?Name = null,

/// Where a screen reader is, if it says so.
reader: semantic_reader.Place = .{},

/// What the description of the focused node had as it got the focus, if it's a
/// combo box that one can type in. Both texts are owned.
entered: ?Entered = null,

/// The text of that node and the caret in it, if it has one.
text: ?CaretText = null,

/// How the caret moved, if a screen reader still has to be told what it moved
/// to, and when that is.
move: semantic_text.Move = .none,
move_due: i64 = 0,
moved_at: i64 = 0,

/// The last key.
key: struct {
    time: i64 = 0,
    /// Nothing has moved since.
    pending: bool = false,
    /// Orca doesn't know what it does.
    unknown: bool = false,
    /// It can add or remove a line.
    edits: bool = false,
} = .{},

/// Whether the tree stands in for the text of the surface.
replaces_text: bool = false,

/// Whether the core has been told that trees are wanted.
wanted: bool = false,

refresh_source: ?c_uint = null,

/// The node that had the focus and went, which stays until `left_until`.
left: ?*SemanticNode = null,
left_until: i64 = 0,

/// Until when only alerts are announced.
quiet_until: i64 = 0,

/// The tree is gone, and until when the last one stays.
end: ?i64 = null,

/// Looks again once something that was held back may be said.
later_source: ?c_uint = null,
later: i64 = 0,

const LiveText = struct {
    text: []const u8,
    /// When it was last announced
    time: i64 = never,
};

/// Longer ago than anything that's waited for, and still far enough from the
/// end of the range to add to.
const never: i64 = -std.time.us_per_day;

const Entered = struct {
    text: []const u8,
    /// What came after it
    description: []const u8,

    fn deinit(self: Entered, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.description);
    }
};

/// All texts are owned.
const Name = struct {
    id: u32,
    text: []const u8,
    description: []const u8,
    /// The last ones that Orca took notice of.
    heard: []const u8,
    noticed: []const u8,
    /// Which of them we have to say.
    name_due: bool = false,
    description_due: bool = false,
    /// When it changed, if there's something to say.
    changed: ?i64 = null,
    /// When a change was last said.
    said: i64 = never,

    fn deinit(self: *Name, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.description);
        alloc.free(self.heard);
        alloc.free(self.noticed);
    }
};

const CaretText = struct {
    id: u32,
    /// Owned
    text: []const u21,
    sel: std.meta.Child(@FieldType(osc508.Node, "sel")),
};

pub fn deinit(self: *Presenter, alloc: Allocator) void {
    semantic_reader.unfollow(&self.reader);
    if (self.refresh_source) |id| {
        if (glib.Source.remove(id) == 0) log.warn("unable to remove the refresh source", .{});
    }
    if (self.later_source) |id| {
        if (glib.Source.remove(id) == 0) log.warn("unable to remove the timer", .{});
    }
    self.dropAll(alloc);
    self.nodes.deinit(alloc);
    self.live.deinit(alloc);
    self.* = .{};
}

fn dropAll(self: *Presenter, alloc: Allocator) void {
    var it = self.nodes.valueIterator();
    while (it.next()) |node| node.*.release();
    self.nodes.clearRetainingCapacity();
    if (self.left) |node| node.release();
    self.left = null;
    self.clearLive(alloc);
    self.clearName(alloc);
    if (self.entered) |entered| entered.deinit(alloc);
    self.entered = null;
    self.clearText(alloc);
    self.move = .none;
    self.headers.deinit(alloc);
    self.root = null;
    self.focused = null;
    self.focus_id = null;
    self.active_said = null;
    self.replaces_text = false;
}

fn clearLive(self: *Presenter, alloc: Allocator) void {
    var it = self.live.valueIterator();
    while (it.next()) |old| alloc.free(old.text);
    self.live.clearRetainingCapacity();
}

fn clearName(self: *Presenter, alloc: Allocator) void {
    if (self.name) |*name| name.deinit(alloc);
    self.name = null;
}

fn clearText(self: *Presenter, alloc: Allocator) void {
    if (self.text) |text| alloc.free(text.text);
    self.text = null;
}

/// Something asked what's in the surface, so ask programs for trees. GTK
/// doesn't say when assistive technologies go away, so this stays on.
pub fn noteQuery(self: *Presenter, surface: *Surface) void {
    if (self.wanted) return;
    const core = surface.core() orelse return;
    self.wanted = true;
    log.debug("semantic trees wanted", .{});
    core.setSemanticTreeWanted(true) catch |err| {
        log.warn("unable to ask for semantic trees err={}", .{err});
        self.wanted = false;
    };
}

/// The first accessible child of the surface, before its widgets.
pub fn firstChild(self: *Presenter) ?*gtk.Accessible {
    const root = self.root orelse return null;
    return root.presented();
}

/// The tree changed, or there's something to announce. Programs can
/// update far more often than anyone can listen, so the latest tree is
/// only read once per pass of the main loop.
pub fn changed(self: *Presenter, surface: *Surface) void {
    if (self.refresh_source != null) return;
    self.refresh_source = glib.idleAddFull(glib.PRIORITY_DEFAULT, refreshCallback, surface, null);
}

/// Presents what is waiting now, so that a tree comes before the text it
/// describes. The core may have it before we are told.
pub fn flush(self: *Presenter, surface: *Surface) void {
    if (self.refresh_source) |id| {
        if (glib.Source.remove(id) == 0) log.warn("unable to remove the refresh source", .{});
        self.refresh_source = null;
    } else {
        if (self.root != null) return;
        const core = surface.core() orelse return;
        if (!core.hasSemanticTree()) return;
    }
    self.present(surface);
}

fn refreshCallback(ud: ?*anyopaque) callconv(.c) c_int {
    const surface: *Surface = @ptrCast(@alignCast(ud orelse return 0));
    const self = surface.semanticTree();
    self.refresh_source = null;
    self.present(surface);
    return 0;
}

fn present(self: *Presenter, surface: *Surface) void {
    self.refresh(surface) catch |err| {
        // The nodes may be half linked, so start again from none.
        log.warn("unable to present the semantic tree err={}", .{err});
        self.dropAll(Application.default().allocator());
    };
}

/// Refreshes again at a time from `glib.getMonotonicTime`.
fn refreshAt(self: *Presenter, surface: *Surface, time: i64) void {
    if (self.later_source) |id| {
        if (self.later <= time) return;
        if (glib.Source.remove(id) == 0) log.warn("unable to remove the timer", .{});
    }
    self.later = time;
    const wait = @divFloor(@max(time - glib.getMonotonicTime(), 0), 1000) + 1;
    self.later_source = glib.timeoutAdd(@intCast(wait), laterCallback, surface);
}

fn laterCallback(ud: ?*anyopaque) callconv(.c) c_int {
    const surface: *Surface = @ptrCast(@alignCast(ud orelse return 0));
    const self = surface.semanticTree();
    self.later_source = null;
    self.changed(surface);
    return 0;
}

/// The surface gained or lost the keyboard focus. The node's focus is
/// sent on the next pass of the main loop, after GTK's for the surface.
pub fn focusChanged(self: *Presenter, surface: *Surface) void {
    if (self.nodes.count() == 0) return;
    self.changed(surface);
}

//---------------------------------------------------------------
// Updates

/// A screen reader got to this node, or to something else. It's scrolled to
/// once each time, or a user who scrolls on would be pulled back.
pub fn readerAt(self: *Presenter, node: ?u32) void {
    if (self.reader.node == node) return;
    self.reader.node = node;
    const at = self.nodes.get(node orelse return) orelse return;
    _ = at.ask(.{ .standard = .scroll_into_view });
}

const Nodes = std.AutoHashMapUnmanaged(u32, *const osc508.Node);
const Ids = std.AutoHashMapUnmanaged(u32, void);

fn refresh(self: *Presenter, surface: *Surface) !void {
    const alloc = Application.default().allocator();
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const tmp = arena.allocator();

    const core = surface.core() orelse return self.dropAll(alloc);
    const snapshot = try core.semanticTreeSnapshot(tmp);
    const snap: ?*const Snapshot = if (snapshot) |*s| s else null;

    // A tree that comes while the last one is kept is another program's. Its
    // nodes can have the same ids, and a screen reader wouldn't notice that a
    // new dialog has taken the place of the old one.
    if (snap != null and self.end != null) {
        if (self.root) |root| setHidden(root.as(gtk.Accessible), true);
        self.dropAll(alloc);
    }

    // What's there when a program appears isn't news.
    const first = self.root == null;

    // Programs take their tree away before they clear the screen, and Orca
    // would read what they had drawn. So the last tree stays for a moment.
    if (snap != null or first) {
        self.end = null;
    } else {
        const end = self.end orelse glib.getMonotonicTime() + 300 * std.time.us_per_ms;
        self.end = end;
        if (glib.getMonotonicTime() < end) {
            self.refreshAt(surface, end);
            return self.announceRequests(core, tmp, surface);
        }
        self.end = null;
    }

    // Index the new nodes and find each one's parent.
    var by_id: Nodes = .empty;
    var parent_of: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    if (snap) |s| {
        for (s.tree.nodes) |*node| {
            try by_id.put(tmp, node.id, node);
            if (lists(node, .scroll_into_view)) semantic_reader.follow(surface, &self.reader);
        }
        for (s.tree.nodes) |*node| for (node.children) |child| {
            try parent_of.put(tmp, child, node.id);
        };
    }

    // The nodes that are shown: all that the root leads to.
    var shown: Ids = .empty;
    if (snap) |s| if (by_id.get(s.tree.root)) |root| {
        var stack: std.ArrayList(*const osc508.Node) = .empty;
        try stack.append(tmp, root);
        while (stack.pop()) |node| {
            if (shown.contains(node.id)) continue;
            try shown.put(tmp, node.id, {});
            for (node.children) |child| if (by_id.get(child)) |c| try stack.append(tmp, c);
        }
    };

    // Take away nodes that went, or whose parent or role changed, while
    // GTK still sees the tree as it was, so that it can say where they were.
    var gone: std.ArrayList(*SemanticNode) = .empty;
    var gone_ids: Ids = .empty;
    {
        var it = self.nodes.iterator();
        while (it.next()) |entry| {
            const obj = entry.value_ptr.*;
            const id = entry.key_ptr.*;
            const keep = shown.contains(id) and blk: {
                const node = by_id.get(id).?;
                const new_parent = parent_of.get(id);
                break :blk platformRole(node) == obj.private().role and
                    isSecret(node) == (obj.private().secret != null) and
                    (node.num != null) == obj.private().range and
                    // One that no longer has actions keeps its place.
                    (obj.private().actor != null or !needsActor(node, snap.?.accepts)) and
                    (obj.private().editable or !needsEditable(node, snap.?.accepts)) and
                    new_parent == obj.private().parent_id;
            };
            if (keep) continue;
            try gone.append(tmp, obj);
            try gone_ids.put(tmp, id, {});
        }
    }
    for (gone.items) |obj| {
        const p = obj.private();
        // Only the top of a subtree that goes needs an event.
        const parent_gone = if (p.parent_id) |pid| gone_ids.contains(pid) else false;
        if (!parent_gone) setHidden(obj.as(gtk.Accessible), true);
    }
    // A screen reader compares where the focus was with where it is now, and
    // only says what's new around it. By the time it does, the node that had
    // the focus can be gone, such as an item that was filtered out or
    // scrolled away, and then it reads everything around the new one again.
    // So it stays for a moment, out of sight, in what's left of where it was.
    const now = glib.getMonotonicTime();
    if (self.left) |node| {
        const parent_gone = if (node.private().parent_id) |id| gone_ids.contains(id) else false;
        if (now >= self.left_until or parent_gone) {
            node.release();
            self.left = null;
        }
    }
    if (self.focused) |f| if (gone_ids.contains(f.private().id)) {
        self.focused = null;
        if (shown.count() > 0) {
            if (self.left) |node| node.release();
            self.left = f;
            self.left_until = now + std.time.us_per_s;
            var parent = f.private().parent_id;
            while (parent) |id| {
                if (!gone_ids.contains(id)) break;
                parent = if (self.nodes.get(id)) |node| node.private().parent_id else null;
            }
            const p = f.private();
            p.parent_id = parent;
            p.first_child = null;
            p.next = null;
            const acc = f.as(gtk.Accessible);
            setHidden(acc, true);
            const kept = if (parent) |id| self.nodes.get(id) else null;
            acc.setAccessibleParent(if (kept) |node| node.as(gtk.Accessible) else surface.as(gtk.Accessible), null);
        }
    };
    if (self.left != null) self.refreshAt(surface, self.left_until);
    for (gone.items) |obj| {
        _ = self.nodes.remove(obj.private().id);
        if (obj != self.left) obj.release();
    }
    log.debug("semantic tree refresh nodes={} shown={} gone={}", .{
        if (snap) |v| v.tree.nodes.len else 0, shown.count(), gone.items.len,
    });
    if (shown.count() == 0) {
        self.dropAll(alloc);
        return self.announceRequests(core, tmp, surface);
    }
    const s = snap.?;
    self.replaces_text = s.tree.presentation == .replace;

    // Make the nodes that are new.
    var added: std.ArrayList(*SemanticNode) = .empty;
    {
        var it = shown.keyIterator();
        while (it.next()) |id| {
            if (self.nodes.contains(id.*)) continue;
            const node = by_id.get(id.*).?;
            const obj = SemanticNode.new(surface, node, s.accepts);
            obj.private().parent_id = parent_of.get(node.id);
            self.nodes.put(alloc, node.id, obj) catch |err| {
                obj.release();
                return err;
            };
            try added.append(tmp, obj);
        }
    }

    self.root = self.nodes.get(s.tree.root);

    // Frames first, since a node without bounds covers its children.
    var frames: std.AutoHashMapUnmanaged(u32, Rect) = .empty;
    const widget = surface.as(gtk.Widget);
    const cells: Cells = .init(
        s,
        scale_util.widgetSurfaceScale(widget),
        .{ .w = widget.getWidth(), .h = widget.getHeight() },
    );
    _ = try cells.frameOf(tmp, s.tree.root, cells.whole, &by_id, &shown, &frames);
    const window_height = if (widget.getRoot()) |root| root.as(gtk.Widget).getHeight() else 0;
    try cells.placeOutside(tmp, s.tree.root, window_height, &by_id, &shown, &frames);

    // A cell's headers are in its description before it has the focus, or a
    // screen reader wouldn't say them. What had the focus loses its own only
    // afterwards, as they would be said on the way out.
    const old_focus = self.focus_id;
    self.focus_id = focusTarget(s, &by_id, &shown);
    const leaving: ?*SemanticNode = if (self.focused) |f|
        if (f.private().id != self.focus_id) f else null
    else
        null;
    const leaving_text = if (leaving) |f| try tmp.dupe(u8, self.headers.textFor(f.private().id)) else "";
    if (!surface.isFocused()) {
        self.headers.leave(alloc);
    } else if (self.focus_id) |id| {
        try self.headers.focus(alloc, tmp, &by_id, &parent_of, id);
    } else {
        self.headers.deinit(alloc);
    }

    const leaving_box = if (leaving) |f| try self.describedText(alloc, tmp, by_id.get(f.private().id).?, &by_id, false) else "";
    const focus_box = if (self.focus_id) |id| box: {
        const entering = if (self.focused) |f| f.private().id != id else true;
        break :box try self.describedText(alloc, tmp, by_id.get(id).?, &by_id, entering);
    } else "";

    // Link the nodes up and bring their attributes up to date.
    var it = self.nodes.iterator();
    while (it.next()) |entry| {
        const obj = entry.value_ptr.*;
        const node = by_id.get(entry.key_ptr.*).?;
        const p = obj.private();

        p.first_child = null;
        var last: ?*SemanticNode = null;
        for (node.children) |child_id| {
            if (!shown.contains(child_id)) continue;
            const child = self.nodes.get(child_id) orelse continue;
            if (last) |l| l.private().next = child.presented() else p.first_child = child;
            last = child;
        }
        if (last) |l| l.private().next = null;

        const frame = frames.get(node.id) orelse Rect{};
        const parent_frame = if (p.parent_id) |pid| frames.get(pid) orelse Rect{} else Rect{};
        p.bounds = .{
            frame.x - parent_frame.x,
            frame.y - parent_frame.y,
            frame.w,
            frame.h,
        };
        // A program can put the focus on anything, such as a list without
        // items.
        p.focusable = isFocusable(node) or node.id == self.focus_id;
        try obj.update(
            tmp,
            node,
            try fullLabel(tmp, &s.tree, node, &by_id),
            try withHeaders(
                tmp,
                if (obj == leaving) leaving_text else self.headers.textFor(node.id),
                try withText(
                    tmp,
                    if (obj == leaving)
                        leaving_box
                    else if (node.id == self.focus_id)
                        focus_box
                    else
                        try comboBoxText(tmp, node, &by_id),
                    try platformDescription(tmp, node, &by_id),
                ),
            ),
            try platformText(tmp, node),
            setSize(node, &by_id),
            s.accepts,
        );
    }

    // The root comes ahead of the surface's own widget children.
    const root = self.root.?;
    root.private().next = next: {
        var child = surface.as(gtk.Widget).getFirstChild();
        while (child) |w| : (child = w.getNextSibling()) {
            if (gobject.ext.cast(SecretField, w) == null and
                gobject.ext.cast(Actor, w) == null) break :next w.as(gtk.Accessible);
        }
        break :next null;
    };
    it = self.nodes.iterator();
    while (it.next()) |entry| {
        const obj = entry.value_ptr.*;
        const p = obj.private();
        const parent: *gtk.Accessible = if (p.parent_id) |pid|
            (self.nodes.get(pid) orelse root).as(gtk.Accessible)
        else
            surface.as(gtk.Accessible);
        obj.as(gtk.Accessible).setAccessibleParent(parent, p.next);
    }

    it = self.nodes.iterator();
    while (it.next()) |entry| {
        var related: std.ArrayList(*gtk.Accessible) = .empty;
        for (by_id.get(entry.key_ptr.*).?.controls) |id| {
            const other = self.nodes.get(id) orelse continue;
            try related.append(tmp, other.presented());
        }
        setNodesRelation(entry.value_ptr.*.as(gtk.Accessible), .controls, related.items);
    }

    // Now that GTK can find them, show the new nodes, which also tells
    // GTK that they were added.
    for (added.items) |obj| setHidden(obj.as(gtk.Accessible), false);

    // Ticking an item often changes a count too, and opening something a
    // status. Orca says those first, unless they come a little later.
    const focus_node = if (self.focus_id) |id| by_id.get(id) else null;
    const checked = if (focus_node) |node| node.checked else null;
    const expanded = if (focus_node) |node| node.expanded else null;
    if (old_focus != null and old_focus == self.focus_id and
        (checked != self.focus_checked or expanded != self.focus_expanded))
    {
        self.quiet_until = now + 150 * std.time.us_per_ms;
    }
    self.focus_checked = checked;
    self.focus_expanded = expanded;
    self.updateFocus(surface);
    if (leaving) |obj| {
        const node = by_id.get(obj.private().id).?;
        const text = try comboBoxText(tmp, node, &by_id);
        if (leaving_text.len > 0 or !eql(leaving_box, text)) setString(
            obj.as(gtk.Accessible),
            .description,
            try withText(tmp, text, try platformDescription(tmp, node, &by_id)),
        );
    }
    try self.findMoved(alloc, tmp, focus_node);
    try self.presentMove(tmp, surface);
    try self.presentName(alloc, tmp, surface, s, &by_id, focus_node);
    try self.announceActive(tmp, surface, s, &by_id, &shown);
    const moved = old_focus != null and old_focus != self.focus_id;
    try self.announceLive(alloc, tmp, surface, first, moved, s, &by_id, &shown);
    try self.announceRequests(core, tmp, surface);
}

/// The node the user is at: the focus, or the item a list that keeps the
/// focus itself says is current. With a text field it's the field.
fn focusTarget(
    s: *const Snapshot,
    by_id: *const Nodes,
    shown: *const Ids,
) ?u32 {
    const node = by_id.get(s.tree.focus) orelse return null;
    if (!isTextField(node)) if (node.active) |active| {
        if (shown.contains(active)) return active;
    };
    return node.id;
}

/// The text that the description of the focused node starts with, if that's a
/// combo box. Orca reads it as the box gets the focus. After that every change
/// of the description would be said over the echo of what the user types. So
/// there's none from the first change on, unless that would have Orca say the
/// rest: then the old one stays.
fn describedText(
    self: *Presenter,
    alloc: Allocator,
    tmp: Allocator,
    node: *const osc508.Node,
    by_id: *const Nodes,
    entering: bool,
) Allocator.Error![]const u8 {
    const now = try comboBoxText(tmp, node, by_id);
    const own = try platformDescription(tmp, node, by_id) orelse "";
    const text = if (entering) now else if (self.entered) |old|
        (if (eql(own, old.description) and (own.len > 0 or eql(now, old.text))) try tmp.dupe(u8, old.text) else "")
    else
        "";
    const new: Entered = new: {
        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        break :new .{ .text = owned, .description = try alloc.dupe(u8, own) };
    };
    if (self.entered) |old| old.deinit(alloc);
    self.entered = new;
    return text;
}

/// Only the node of a focused surface has the focus.
fn updateFocus(self: *Presenter, surface: *Surface) void {
    const target: ?*SemanticNode = if (!surface.isFocused())
        null
    else if (self.focus_id) |id| self.nodes.get(id) else null;
    const old = self.focused;
    if (old == target) return;
    if (old) |o| {
        o.private().focused = false;
        o.as(gtk.Accessible).updatePlatformState(.focused);
    }
    if (target) |t| {
        t.private().focused = true;
        t.as(gtk.Accessible).updatePlatformState(.focused);
    }
    self.focused = target;
}

//---------------------------------------------------------------
// What Orca doesn't say by itself

/// When the node that the user is at gets another name, they have to hear it
/// (§11.2). Orca says so by itself, unless the name is much like the one before
/// or it's that of a combo box. If the description changed as well, which can
/// have the value in it, Orca only says the name. It treats a description that
/// changed by itself like a name.
fn presentName(
    self: *Presenter,
    alloc: Allocator,
    tmp: Allocator,
    surface: *Surface,
    s: *const Snapshot,
    by_id: *const Nodes,
    focus: ?*const osc508.Node,
) Allocator.Error!void {
    const node = focus orelse return self.clearName(alloc);
    const text = try fullLabel(tmp, &s.tree, node, by_id) orelse "";
    const description = try platformDescription(tmp, node, by_id) orelse "";
    if (self.name == null or self.name.?.id != node.id) {
        self.clearName(alloc);
        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        const heard = try alloc.dupe(u8, text);
        errdefer alloc.free(heard);
        const noticed = try alloc.dupe(u8, description);
        errdefer alloc.free(noticed);
        self.name = .{
            .id = node.id,
            .text = owned,
            .heard = heard,
            .noticed = noticed,
            .description = try alloc.dupe(u8, description),
        };
        return;
    }

    const name = &self.name.?;
    const now = glib.getMonotonicTime();
    const described = !eql(name.description, description);
    if (described) try replace(alloc, &name.description, description);
    const renamed = !eql(name.text, text);
    if (renamed) {
        try replace(alloc, &name.text, text);
        name.name_due = eql(node.role, "combobox") or
            try semantic_text.orcaSkips(tmp, name.heard, text);
        if (!name.name_due) {
            try replace(alloc, &name.heard, text);
            try replace(alloc, &name.noticed, description);
            if (described) name.description_due = true;
        } else if (described) {
            name.description_due = eql(node.role, "combobox") or
                try semantic_text.orcaSkips(tmp, name.noticed, description);
        }
    } else if (described) {
        name.description_due = try semantic_text.orcaSkips(tmp, name.noticed, description);
    }
    if (renamed or described) {
        if (!name.description_due) try replace(alloc, &name.noticed, description);
        if (!name.name_due and !name.description_due) {
            name.changed = null;
            name.said = now;
        } else if (name.changed == null) {
            name.changed = now;
        }
    }
    const since = name.changed orelse return;
    // A moment for it to settle. A name that keeps changing while the user does
    // nothing is only said now and then.
    const gap: i64 = if (self.key.time > name.said) 500 else 5000;
    const due = @max(since + 150 * std.time.us_per_ms, name.said + gap * std.time.us_per_ms);
    if (now < due) return self.refreshAt(surface, due);
    var out: std.ArrayList(u8) = .empty;
    if (name.name_due) {
        try out.appendSlice(tmp, text);
    }
    if (name.description_due and description.len > 0) {
        if (out.items.len > 0) try out.appendSlice(tmp, ", ");
        try out.appendSlice(tmp, description);
    }
    name.name_due = false;
    name.description_due = false;
    name.changed = null;
    name.said = now;
    if (out.items.len > 0) self.announce(tmp, surface, out.items, false);
}

fn replace(alloc: Allocator, owned: *[]const u8, text: []const u8) Allocator.Error!void {
    const new = try alloc.dupe(u8, text);
    alloc.free(owned.*);
    owned.* = new;
}

/// The user pressed a key, or an input method gave some text.
pub fn keyPressed(self: *Presenter, keyval: c_uint, mods: gdk.ModifierType) void {
    // Orca reads the line or character that these move to. With Ctrl, it takes
    // some of them for something else. With Escape, the caret can go back a
    // character as this ends a mode.
    const known = switch (keyval) {
        gdk.KEY_Up,
        gdk.KEY_KP_Up,
        gdk.KEY_Down,
        gdk.KEY_KP_Down,
        gdk.KEY_Page_Up,
        gdk.KEY_KP_Page_Up,
        gdk.KEY_Page_Down,
        gdk.KEY_KP_Page_Down,
        => !mods.control_mask,
        gdk.KEY_Left,
        gdk.KEY_KP_Left,
        gdk.KEY_Right,
        gdk.KEY_KP_Right,
        gdk.KEY_Home,
        gdk.KEY_KP_Home,
        gdk.KEY_End,
        gdk.KEY_KP_End,
        gdk.KEY_Escape,
        => true,
        else => false,
    };
    const edits = switch (keyval) {
        gdk.KEY_Return,
        gdk.KEY_KP_Enter,
        gdk.KEY_ISO_Enter,
        gdk.KEY_BackSpace,
        gdk.KEY_Delete,
        gdk.KEY_KP_Delete,
        gdk.KEY_Tab,
        gdk.KEY_KP_Tab,
        gdk.KEY_ISO_Left_Tab,
        => true,
        else => false,
    };
    self.key = .{
        .time = glib.getMonotonicTime(),
        .pending = true,
        .unknown = !known,
        .edits = edits,
    };
    if (known) self.move = .none;
}

/// Orca reads the text at the caret after the arrow keys and their like, and
/// says nothing after a letter, which it takes for typing. But in some programs
/// letters move the caret, such as j and k.
fn findMoved(
    self: *Presenter,
    alloc: Allocator,
    tmp: Allocator,
    focus: ?*const osc508.Node,
) Allocator.Error!void {
    const node = focus orelse return self.leaveText(alloc);
    const sel = node.sel orelse return self.leaveText(alloc);
    if (!hasText(node) or node.protected) return self.leaveText(alloc);
    const text = try semantic_text.decode(alloc, node.value orelse "");
    const before = self.text;
    self.text = .{ .id = node.id, .text = text, .sel = sel };
    defer if (before) |b| alloc.free(b.text);

    const old = before orelse return;
    if (old.id != node.id) {
        self.move = .none;
        return;
    }
    if (std.meta.eql(old.sel, sel) and std.mem.eql(u21, old.text, text)) return;
    const waiting = self.move;
    self.move = .none;

    // The first thing that a key does can take a while to get here over a slow
    // connection. What comes long after that is the program's doing.
    const limit: i64 = if (self.key.pending) 5000 else 1000;
    self.key.pending = false;
    const now = glib.getMonotonicTime();
    if (!self.key.unknown or now - self.key.time > limit * std.time.us_per_ms) return;
    // Orca says what is selected by itself.
    if (self.focused == null or sel.anchor != sel.focus) return;

    // A block cursor stands on the last character of what was selected.
    const caret = old.sel.focus - @intFromBool(old.sel.focus > old.sel.anchor);
    const move = try semantic_text.findMove(tmp, old.text, caret, text, sel.focus);
    // A new line at the bottom looks like scrolling.
    if (move == .none or (move == .scrolled and self.key.edits)) return;

    // The first move is said at once. When more follow quickly, such as while j
    // is held down, only the last one is, once the caret rests. Or a screen
    // reader would go on with all the lines in between, long after the key was
    // let go.
    const quick = waiting != .none or now < self.moved_at + 250 * std.time.us_per_ms;
    self.move_due = if (quick) now + 150 * std.time.us_per_ms else now;
    self.moved_at = now;
    self.move = if (@backingInt(waiting) > @backingInt(move)) waiting else move;
}

fn leaveText(self: *Presenter, alloc: Allocator) void {
    self.clearText(alloc);
    self.move = .none;
}

/// Says the character, word or line that the caret moved to.
fn presentMove(self: *Presenter, tmp: Allocator, surface: *Surface) Allocator.Error!void {
    if (self.move == .none) return;
    const node = self.focused orelse {
        self.move = .none;
        return;
    };
    if (glib.getMonotonicTime() < self.move_due) return self.refreshAt(surface, self.move_due);
    const move = self.move;
    self.move = .none;

    const p = node.private();
    const span = try semantic_text.around(tmp, p.text, p.caret, switch (move) {
        .character => .character,
        .word => .word,
        else => .line,
    }, p.has_caret);
    const text = p.text[unicode.utf8.cpToByte(p.text, span.start)..unicode.utf8.cpToByte(p.text, span.end)];
    self.announce(tmp, surface, if (!semantic_text.isBlank(text))
        text
    else if (move == .character and eql(text, " "))
        std.mem.span(i18n._("space"))
    else
        std.mem.span(i18n._("blank")), false);
}

//---------------------------------------------------------------
// Announcements

/// Says what's new in live regions. `moved` is whether the focus moved in the
/// same update.
fn announceLive(
    self: *Presenter,
    alloc: Allocator,
    tmp: Allocator,
    surface: *Surface,
    first: bool,
    moved: bool,
    s: *const Snapshot,
    by_id: *const Nodes,
    shown: *const Ids,
) Allocator.Error!void {
    var next: std.AutoHashMapUnmanaged(u32, LiveText) = .empty;
    errdefer {
        var it = next.valueIterator();
        while (it.next()) |new| alloc.free(new.text);
        next.deinit(alloc);
    }
    for (s.tree.nodes) |*node| {
        const live = liveness(node);
        if (live == .off or !shown.contains(node.id)) continue;
        var buf: std.ArrayList(u8) = .empty;
        try liveTextOf(tmp, &buf, node, by_id, shown);
        const text = buf.items;
        const old = self.live.get(node.id);
        const news = isNews(if (old) |o| o.text else null, text, first);
        // No more than a few times a second (§12.7), and then the latest.
        const now = glib.getMonotonicTime();
        var time = if (old) |o| o.time else never;
        const due = @max(time + 500 * std.time.us_per_ms, self.quiet_until);
        const held = news and live != .assertive and now < due;
        if (held) self.refreshAt(surface, due);
        if (news and !held) time = now;
        // What's held back is still news the next time.
        if (if (held) (if (old) |o| o.text else null) else text) |said| {
            try next.ensureUnusedCapacity(alloc, 1);
            next.putAssumeCapacity(node.id, .{ .text = try alloc.dupe(u8, said), .time = time });
        }
        // Orca takes an urgent announcement ahead of the focus, which has to
        // come first (§7.4), and one that isn't in the order it's sent.
        if (news and !held) self.announce(alloc, surface, text, live == .assertive and !moved);
    }
    self.clearLive(alloc);
    self.live.deinit(alloc);
    self.live = next;
}

/// Reads the item that a focused text field says is current, since the
/// focus stays on the field. GTK can't tell AT-SPI about an active
/// descendant, so without this Orca says nothing as the user moves
/// through a list they're filtering.
fn announceActive(
    self: *Presenter,
    tmp: Allocator,
    surface: *Surface,
    s: *const Snapshot,
    by_id: *const Nodes,
    shown: *const Ids,
) Allocator.Error!void {
    const item = activeItem(s, by_id, shown) orelse {
        self.active_said = null;
        return;
    };
    var buf: std.ArrayList(u8) = .empty;
    try textOf(tmp, &buf, item, by_id, shown);
    const hash = std.hash.Wyhash.hash(0, buf.items);
    if (self.active_said) |said| {
        if (said.id == item.id and said.hash == hash) return;
    }
    self.active_said = .{ .id = item.id, .hash = hash };
    if (buf.items.len > 0) self.announce(tmp, surface, buf.items, false);
}

/// The item `active` names on a focused text field, if it's shown.
fn activeItem(
    s: *const Snapshot,
    by_id: *const Nodes,
    shown: *const Ids,
) ?*const osc508.Node {
    const field = by_id.get(s.tree.focus) orelse return null;
    if (!shown.contains(field.id) or !isTextField(field)) return null;
    const id = field.active orelse return null;
    if (!shown.contains(id)) return null;
    return by_id.get(id);
}

/// Whether a live region that said `old`, or wasn't there, should be read
/// now that it says `text`. What was already there when the program
/// appeared isn't news.
fn isNews(old: ?[]const u8, text: []const u8, first: bool) bool {
    if (text.len == 0) return false;
    if (old) |o| return !std.mem.eql(u8, o, text);
    return !first;
}

/// What a node and everything shown below it says.
fn textOf(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    node: *const osc508.Node,
    by_id: *const Nodes,
    shown: *const Ids,
) Allocator.Error!void {
    try appendText(alloc, out, node, by_id, shown, false);
}

/// The same without the live regions inside it, which speak for themselves.
fn liveTextOf(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    node: *const osc508.Node,
    by_id: *const Nodes,
    shown: *const Ids,
) Allocator.Error!void {
    try appendText(alloc, out, node, by_id, shown, true);
}

fn appendText(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    node: *const osc508.Node,
    by_id: *const Nodes,
    shown: *const Ids,
    skip_live: bool,
) Allocator.Error!void {
    const parts = [_]?[]const u8{ node.label, if (node.protected) null else node.value };
    for (parts) |part| if (part) |text| if (text.len > 0) {
        if (out.items.len > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, text);
    };
    for (node.children) |id| {
        if (!shown.contains(id)) continue;
        const child = by_id.get(id) orelse continue;
        if (skip_live and liveness(child) != .off) continue;
        try appendText(alloc, out, child, by_id, shown, skip_live);
    }
}

fn announceRequests(self: *Presenter, core: *CoreSurface, tmp: Allocator, surface: *Surface) Allocator.Error!void {
    for (try core.takeSemanticTreeAnnouncements(tmp)) |a| {
        self.announce(tmp, surface, a.text, a.assertive);
    }
}

/// Only the surface in use gets to speak. It speaks through the node
/// with the focus when there is one: Orca handles an announcement with
/// the script of the object it comes from, and drops it unless that's
/// the script of the focus, which for a text field isn't the terminal's.
fn announce(self: *const Presenter, alloc: Allocator, surface: *Surface, text: []const u8, assertive: bool) void {
    if (!surface.isFocused()) return;
    const z = alloc.dupeSentinel(u8, text, 0) catch return;
    defer alloc.free(z);
    const from: *gtk.Accessible = if (self.focused) |node| node.as(gtk.Accessible) else surface.as(gtk.Accessible);
    from.announce(z, if (assertive) .high else .medium);
}

//---------------------------------------------------------------
// Geometry

const Rect = struct { x: c_int = 0, y: c_int = 0, w: c_int = 0, h: c_int = 0 };

/// Where the program's cells are in the surface, in widget pixels.
const Cells = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    /// The surface itself, which nothing sticks out of.
    whole: Rect,

    fn init(s: *const Snapshot, scale: f64, whole: Rect) Cells {
        const height = @as(f64, @floatFromInt(s.grid.cell_height)) / scale;
        // Bounds are relative to the region, if there is one.
        const top: f64 = if (s.tree.region) |region|
            @as(f64, @floatFromInt(s.grid.cursor_row)) - @as(f64, @floatFromInt(region.above()))
        else
            0;
        return .{
            .x = @as(f64, @floatFromInt(s.grid.x)) / scale,
            .y = @as(f64, @floatFromInt(s.grid.y)) / scale + top * height,
            .width = @as(f64, @floatFromInt(s.grid.cell_width)) / scale,
            .height = height,
            .whole = whole,
        };
    }

    /// The pixels that `[col, row, cols, rows]` covers. Programs can send
    /// any number, so it's cut to the surface before it's made an integer.
    fn rect(self: Cells, bounds: [4]i32) Rect {
        const col: f64 = @floatFromInt(bounds[0]);
        const row: f64 = @floatFromInt(bounds[1]);
        const cols: f64 = @floatFromInt(@max(bounds[2], 0));
        const rows: f64 = @floatFromInt(@max(bounds[3], 0));
        const left = edge(@floor(self.x + col * self.width), self.whole.w);
        const top = edge(@floor(self.y + row * self.height), self.whole.h);
        const right = edge(@ceil(self.x + (col + cols) * self.width), self.whole.w);
        const bottom = edge(@ceil(self.y + (row + rows) * self.height), self.whole.h);
        return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
    }

    fn edge(value: f64, max: c_int) c_int {
        return @intFromFloat(std.math.clamp(value, 0, @as(f64, @floatFromInt(@max(max, 0)))));
    }

    /// The part of the surface a node covers: its bounds, or else what its
    /// children cover, or else `around`, the bounds of the nearest node around
    /// it that has them. A table's row often does when its cells don't. Also
    /// puts it in `frames`, with those of everything below it.
    ///
    /// GTK gives the pointer the last node whose frame it's in, wherever its
    /// parent is, so a cell without bounds is found instead of its row. That's
    /// still closer than when it covered everything and hid all other rows.
    fn frameOf(
        self: Cells,
        alloc: Allocator,
        id: u32,
        around: Rect,
        by_id: *const Nodes,
        shown: *const Ids,
        frames: *std.AutoHashMapUnmanaged(u32, Rect),
    ) Allocator.Error!?Rect {
        const node = by_id.get(id) orelse return null;
        if (!shown.contains(id)) return null;

        const own: ?Rect = if (node.bounds) |b| self.rect(b) else null;
        var children: ?Rect = null;
        for (node.children) |child| {
            const r = try self.frameOf(alloc, child, own orelse around, by_id, shown, frames) orelse continue;
            if (!isBounded(by_id.get(child).?, by_id)) continue;
            children = if (children) |c| unionOf(c, r) else r;
        }
        const result = own orelse children orelse around;
        try frames.put(alloc, id, result);
        return result;
    }

    /// Text that's scrolled out of view has no bounds either, and can be
    /// scrolled to (§7.7). Each part gets a row of its own outside the window,
    /// above or below it, in the order of the tree. With the place of what's
    /// around it, Orca reads all of them as one long line on the screen.
    fn placeOutside(
        self: Cells,
        alloc: Allocator,
        root: u32,
        window_height: c_int,
        by_id: *const Nodes,
        shown: *const Ids,
        frames: *std.AutoHashMapUnmanaged(u32, Rect),
    ) Allocator.Error!void {
        var parts: Outside = .{};
        try self.findOutside(alloc, root, true, &parts, window_height, by_id, shown, frames);
    }

    const Outside = struct {
        above: std.ArrayList(u32) = .empty,
        below: std.ArrayList(u32) = .empty,
        /// Something in view came before.
        seen: bool = false,
    };

    fn findOutside(
        self: Cells,
        alloc: Allocator,
        id: u32,
        is_root: bool,
        parts: *Outside,
        window_height: c_int,
        by_id: *const Nodes,
        shown: *const Ids,
        frames: *std.AutoHashMapUnmanaged(u32, Rect),
    ) Allocator.Error!void {
        const node = by_id.get(id) orelse return;
        if (!shown.contains(id)) return;
        if (isScrolledOut(node, by_id))
            try (if (parts.seen) &parts.below else &parts.above).append(alloc, id);

        // The rows are as wide as the nearest thing around them that's on screen.
        const own = is_root or node.bounds != null;
        var inner: Outside = .{};
        const into = if (own) &inner else parts;
        for (node.children) |child|
            try self.findOutside(alloc, child, false, into, window_height, by_id, shown, frames);
        if (!own) return;
        parts.seen = true;

        const around = frames.get(id) orelse return;
        const line: c_int = @intFromFloat(std.math.clamp(@ceil(self.height), 1, 10_000));
        const away = @max(self.whole.h, window_height);
        const before: c_int = @intCast(inner.above.items.len);
        for (inner.above.items, 0..) |part, i| try frames.put(alloc, part, .{
            .x = around.x,
            .y = -away -| line *| (before - @as(c_int, @intCast(i))),
            .w = around.w,
            .h = line,
        });
        for (inner.below.items, 0..) |part, i| try frames.put(alloc, part, .{
            .x = around.x,
            .y = self.whole.h +| away +| line *| @as(c_int, @intCast(i)),
            .w = around.w,
            .h = line,
        });
    }
};

/// Whether the node is text that's out of view and can be scrolled to (§7.7).
fn isScrolledOut(node: *const osc508.Node, by_id: *const Nodes) bool {
    if (isBounded(node, by_id)) return false;
    for (node.actions) |name| if (eql(name, "scroll_into_view")) return true;
    return false;
}

/// Whether the node or anything below it says where it is.
fn isBounded(node: *const osc508.Node, by_id: *const Nodes) bool {
    if (node.bounds != null) return true;
    for (node.children) |id| {
        const child = by_id.get(id) orelse continue;
        if (isBounded(child, by_id)) return true;
    }
    return false;
}

fn unionOf(a: Rect, b: Rect) Rect {
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(a.x + a.w, b.x + b.w) - x, .h = @max(a.y + a.h, b.y + b.h) - y };
}

//---------------------------------------------------------------
// Roles and attributes

const Live = enum { off, polite, assertive };

fn liveness(node: *const osc508.Node) Live {
    if (node.live) |l| return switch (l) {
        .off => .off,
        .polite => .polite,
        .assertive => .assertive,
    };
    if (std.mem.eql(u8, node.role, "alert")) return .assertive;
    if (std.mem.eql(u8, node.role, "status")) return .polite;
    return .off;
}

fn isTextField(node: *const osc508.Node) bool {
    const r = node.role;
    return eql(r, "textbox") or eql(r, "searchbox") or
        (eql(r, "combobox") and (node.value != null or node.sel != null) and !node.readonly);
}

/// Whether the value is text that one can move through.
fn hasText(node: *const osc508.Node) bool {
    return isTextField(node) or eql(node.role, "document") or eql(node.role, "code") or eql(node.role, "log");
}

/// Whether the label is part of the text, see `platformText`.
fn labelIsText(node: *const osc508.Node) bool {
    return switch (platformRole(node)) {
        .paragraph, .row_header, .heading, .note, .img => true,
        else => false,
    };
}

fn isFocusable(node: *const osc508.Node) bool {
    if (node.disabled) return false;
    if (node.actions.len > 0 or isTextField(node)) return true;
    const focusable = [_][]const u8{
        "button",   "link",     "checkbox",   "switch",           "radio",
        "option",   "menuitem", "tab",        "menuitemcheckbox", "menuitemradio",
        "treeitem", "slider",   "spinbutton", "gridcell",
    };
    for (focusable) |r| if (eql(node.role, r)) return true;
    return false;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// GTK's role for one of OSC 508's, which follow ARIA's.
fn platformRole(node: *const osc508.Node) gtk.AccessibleRole {
    const role = node.role;
    if (eql(role, "button")) return if (node.pressed != null) .toggle_button else .button;
    const map = [_]struct { []const u8, gtk.AccessibleRole }{
        .{ "alert", .alert },                         .{ "alertdialog", .alert_dialog },
        .{ "application", .application },             .{ "article", .article },
        .{ "banner", .banner },                       .{ "cell", .cell },
        .{ "checkbox", .checkbox },                   .{ "columnheader", .column_header },
        .{ "combobox", .combo_box },                  .{ "dialog", .dialog },
        .{ "document", .document },                   .{ "form", .form },
        .{ "grid", .grid },                           .{ "gridcell", .grid_cell },
        .{ "group", .group },                         .{ "heading", .heading },
        .{ "image", .img },                           .{ "link", .link },
        .{ "list", .list },                           .{ "listbox", .list_box },
        .{ "listitem", .list_item },                  .{ "log", .log },
        .{ "main", .main },                           .{ "menu", .menu },
        .{ "menubar", .menu_bar },                    .{ "menuitem", .menu_item },
        .{ "menuitemcheckbox", .menu_item_checkbox }, .{ "menuitemradio", .menu_item_radio },
        .{ "meter", .meter },                         .{ "navigation", .navigation },
        .{ "note", .note },                           .{ "option", .list_item },
        .{ "paragraph", .paragraph },                 .{ "progressbar", .progress_bar },
        .{ "radio", .radio },                         .{ "radiogroup", .radio_group },
        .{ "region", .region },                       .{ "row", .row },
        .{ "rowheader", .row_header },                .{ "scrollbar", .scrollbar },
        .{ "search", .search },                       .{ "searchbox", .search_box },
        .{ "separator", .separator },                 .{ "slider", .slider },
        .{ "spinbutton", .spin_button },              .{ "status", .status },
        .{ "switch", .@"switch" },                    .{ "tab", .tab },
        .{ "table", .table },                         .{ "tablist", .tab_list },
        .{ "tabpanel", .tab_panel },                  .{ "terminal", .terminal },
        .{ "text", .label },                          .{ "textbox", .text_box },
        .{ "timer", .timer },                         .{ "toolbar", .toolbar },
        .{ "tooltip", .tooltip },                     .{ "tree", .tree },
        .{ "treegrid", .tree_grid },                  .{ "treeitem", .tree_item },
    };
    for (map) |entry| if (eql(role, entry[0])) return entry[1];
    return .group;
}

/// How many items the set that a node is in has. Orca takes the size of a list
/// that has none from what's around the list, so a list gets its own.
fn setSize(node: *const osc508.Node, by_id: *const Nodes) ?u32 {
    if (node.size) |size| return size;
    const item = if (std.mem.eql(u8, node.role, "list"))
        "listitem"
    else if (std.mem.eql(u8, node.role, "listbox"))
        "option"
    else
        return null;
    var items: Items = .{};
    items.add(node, by_id, item);
    return @max(items.count, items.size);
}

/// The items of a list that are shown, and the largest size they say it has.
/// An item can be in a group, but what's in an item is something else's.
const Items = struct {
    count: u32 = 0,
    size: u32 = 0,

    fn add(self: *Items, node: *const osc508.Node, by_id: *const Nodes, item: []const u8) void {
        for (node.children) |id| {
            const child = by_id.get(id) orelse continue;
            if (std.mem.eql(u8, child.role, item)) {
                self.count += 1;
                self.size = @max(self.size, child.size orelse 0);
            } else if (std.mem.eql(u8, child.role, "group") or std.mem.eql(u8, child.role, "generic")) {
                self.add(child, by_id, item);
            }
        }
    }
};

/// Whether this is a password field, or another whose text is a secret.
fn isSecret(node: *const osc508.Node) bool {
    return node.protected and platformRole(node) == .text_box;
}

/// Whether the platform reads this from its value rather than its label.
fn readsValue(node: *const osc508.Node) bool {
    return eql(node.role, "text") or eql(node.role, "option") or liveness(node) != .off;
}

/// The name assistive technologies read: the label, or else that of the
/// nodes it's labelled by.
fn platformLabel(alloc: Allocator, node: *const osc508.Node, by_id: *const Nodes) Allocator.Error!?[]const u8 {
    return try withCode(alloc, node, try labelOf(alloc, node, by_id));
}

/// The same, with the program's own name (§11.1) around everything, so that it
/// can't pass itself off as something else.
fn fullLabel(
    alloc: Allocator,
    tree: *const osc508.Tree.Snapshot,
    node: *const osc508.Node,
    by_id: *const Nodes,
) Allocator.Error!?[]const u8 {
    const label = try platformLabel(alloc, node, by_id);
    if (node.id != tree.root or tree.name.len == 0) return label;
    const own = label orelse "";
    if (own.len == 0 or eql(own, tree.name)) return tree.name;
    return try std.mem.concat(alloc, u8, &.{ tree.name, ", ", own });
}

/// GTK has no role for code, so it's a group, and Orca reads the name of a
/// group rather than its text. So the text of code goes in its name, after its
/// label. With a caret, Orca reads the line that the caret is on.
fn withCode(alloc: Allocator, node: *const osc508.Node, label: ?[]const u8) Allocator.Error!?[]const u8 {
    if (!eql(node.role, "code") or node.sel != null or node.protected) return label;
    const text = node.value orelse return label;
    if (text.len == 0) return label;
    const name = label orelse return text;
    if (name.len == 0 or eql(name, text)) return text;
    return try std.mem.concat(alloc, u8, &.{ name, ", ", text });
}

fn labelOf(alloc: Allocator, node: *const osc508.Node, by_id: *const Nodes) Allocator.Error!?[]const u8 {
    if (node.label) |label| return label;
    if (try namesOf(alloc, node.labelled_by, by_id)) |names| return names;
    if (readsValue(node) and !node.protected) return node.value;
    return null;
}

/// The description, after the value if there's no other place for that. AT-SPI
/// has none for one that's neither a number nor text that one can move through,
/// such as the choice in a closed select.
fn platformDescription(alloc: Allocator, node: *const osc508.Node, by_id: *const Nodes) Allocator.Error!?[]const u8 {
    const own = node.description orelse try namesOf(alloc, node.described_by, by_id);
    const value = node.value orelse return own;
    if (value.len == 0 or node.num != null or node.protected or hasText(node) or labelIsText(node)) return own;
    if (try labelOf(alloc, node, by_id)) |label| if (eql(label, value)) return own;
    const text = own orelse "";
    if (text.len == 0) return value;
    return try std.mem.concat(alloc, u8, &.{ value, ", ", text });
}

/// The text of a combo box that one can type in. Orca takes the name of a combo
/// box for its value if it has one, and so never says the text.
fn comboBoxText(alloc: Allocator, node: *const osc508.Node, by_id: *const Nodes) Allocator.Error![]const u8 {
    if (!eql(node.role, "combobox") or !isTextField(node) or node.protected or node.num != null) return "";
    const label = try labelOf(alloc, node, by_id) orelse return "";
    const text = node.value orelse return "";
    return if (label.len == 0 or eql(label, text)) "" else text;
}

/// The description with such a text ahead of it.
fn withText(alloc: Allocator, text: []const u8, description: ?[]const u8) Allocator.Error!?[]const u8 {
    if (text.len == 0) return description;
    const rest = description orelse "";
    if (rest.len == 0) return text;
    return try std.mem.concat(alloc, u8, &.{ text, ", ", rest });
}

/// GTK has no way to tell AT-SPI which headers a table cell has, so those that
/// are news come before what the program says about it.
fn withHeaders(alloc: Allocator, headers: []const u8, description: ?[]const u8) Allocator.Error!?[]const u8 {
    if (headers.len == 0) return description;
    const text = description orelse "";
    if (text.len == 0) return headers;
    return try std.mem.concat(alloc, u8, &.{ headers, ", ", text });
}

/// What the nodes that `labelled_by` or `described_by` lists say, or null
/// if that's nothing. Many nodes can refer to the same long texts, so there's a limit to what each of them copies.
fn namesOf(alloc: Allocator, ids: []const u32, by_id: *const Nodes) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ids) |id| {
        const node = by_id.get(id) orelse continue;
        const text = node.label orelse if (node.protected) null else node.value;
        if (text) |t| if (t.len > 0) {
            if (out.items.len > 0) try out.append(alloc, ' ');
            try out.appendSlice(alloc, osc508.clip(t, osc508.max_related_text_bytes -| out.items.len));
            if (out.items.len >= osc508.max_related_text_bytes) break;
        };
    }
    return if (out.items.len > 0) out.items else null;
}

/// The text of the node. GTK gives a paragraph no name. Orca leaves out a row
/// header's name if it has just said what's around it, but it does read its
/// text. It never reads the name of a note. When it goes through a document by
/// line, it says that a heading, a note or an image without text is blank. So
/// the label of these goes in their text.
fn platformText(alloc: Allocator, node: *const osc508.Node) Allocator.Error![]const u8 {
    const value = if (node.protected) "" else node.value orelse "";
    if (hasText(node)) return value;
    // The value of a button isn't text that one can move through.
    if (!labelIsText(node)) return "";
    const label = node.label orelse "";
    if (label.len == 0) return value;
    if (value.len == 0) return label;
    return std.mem.concat(alloc, u8, &.{ label, " ", value });
}

fn setHidden(acc: *gtk.Accessible, hidden: bool) void {
    var value = std.mem.zeroes(gobject.Value);
    gtk.AccessibleState.initValue(.hidden, &value);
    defer value.unset();
    value.setBoolean(@intFromBool(hidden));
    var states = [_]gtk.AccessibleState{.hidden};
    acc.updateStateValue(1, &states, @ptrCast(&value));
}

//---------------------------------------------------------------
// The accessible object of a node

pub const SemanticNode = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = gobject.Object;
    pub const Implements = [_]type{ gtk.Accessible, gtk.AccessibleText };
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttySemanticNode",
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
        .implements = &.{
            gobject.ext.implement(gtk.Accessible, .{ .init = &initAccessible }),
            gobject.ext.implement(gtk.AccessibleText, .{ .init = &initAccessibleText }),
        },
    });

    pub const properties = struct {
        pub const @"accessible-role" = struct {
            pub const name = "accessible-role";
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                gtk.AccessibleRole,
                .{
                    .default = .generic,
                    .accessor = C.privateShallowFieldAccessor("role"),
                },
            );
        };
    };

    const Private = struct {
        id: u32 = 0,
        role: gtk.AccessibleRole = .generic,
        /// The surface this belongs to. Not a reference: the surface
        /// drops its nodes before it goes.
        surface: ?*Surface = null,
        at_context: ?*gtk.ATContext = null,
        /// Stands in for a node that holds a password. The surface owns it.
        secret: ?*SecretField = null,
        /// Stands in for a node with actions. The surface owns it.
        actor: ?*Actor = null,
        /// Whether it has a number, and an actor whose text can be set. GTK
        /// decides by type.
        range: bool = false,
        editable: bool = false,
        /// Whether the program takes a new text at the moment.
        takes_text: bool = false,
        parent_id: ?u32 = null,
        first_child: ?*Self = null,
        next: ?*gtk.Accessible = null,
        bounds: [4]c_int = .{ 0, 0, 0, 0 },
        focusable: bool = false,
        focused: bool = false,
        /// The text of text fields, owned, and the caret in it.
        text: [:0]const u8 = "",
        caret: c_uint = 0,
        sel: ?[2]c_uint = null,
        has_caret: bool = false,
        /// Where the value starts in the text. The label comes before it.
        value_start: c_uint = 0,
        /// What the text becomes once the program does what it's asked.
        /// Owned.
        wanted: ?[:0]const u8 = null,
        wanted_source: ?c_uint = null,
        /// The groups that the program's own actions are in, owned, and a
        /// hash of those actions.
        customs: std.ArrayList([:0]const u8) = .empty,
        customs_hash: u64 = 0,

        pub var offset: c_int = 0;
    };

    fn new(surface: *Surface, node: *const osc508.Node, accepts: osc508.Accepts) *Self {
        const range = node.num != null;
        const self = if (range)
            gobject.ext.newInstance(RangeNode, .{}).as(Self)
        else
            gobject.ext.newInstance(Self, .{});
        const p = self.private();
        p.id = node.id;
        p.range = range;
        p.surface = surface;
        p.role = platformRole(node);
        if (isSecret(node)) {
            p.secret = .new(self, surface);
        } else if (needsActor(node, accepts)) {
            p.editable = needsEditable(node, accepts);
            p.actor = .new(self, surface);
        }
        // Hidden until it's linked into the tree, so that showing it
        // then tells GTK it was added.
        setHidden(self.as(gtk.Accessible), true);
        return self;
    }

    /// The object that GTK knows the node as.
    fn presented(self: *Self) *gtk.Accessible {
        const p = self.private();
        if (p.secret) |secret| return secret.as(gtk.Accessible);
        if (p.actor) |actor| return actor.as(gtk.Accessible);
        return self.as(gtk.Accessible);
    }

    /// Unlink it and drop the presenter's reference.
    fn release(self: *Self) void {
        const p = self.private();
        if (p.wanted_source) |id| {
            if (glib.Source.remove(id) == 0) log.warn("unable to remove the source", .{});
            p.wanted_source = null;
        }
        p.surface = null;
        p.first_child = null;
        p.next = null;
        self.as(gtk.Accessible).setAccessibleParent(null, null);
        if (p.secret) |secret| {
            // The context refers to the widget, so it goes first.
            if (p.at_context) |ctx| ctx.as(gobject.Object).unref();
            p.at_context = null;
            p.secret = null;
            secret.remove();
        }
        if (p.actor) |actor| {
            if (p.at_context) |ctx| ctx.as(gobject.Object).unref();
            p.at_context = null;
            p.actor = null;
            actor.remove();
        }
        self.unref();
    }

    fn update(
        self: *Self,
        tmp: Allocator,
        node: *const osc508.Node,
        label: ?[]const u8,
        description: ?[]const u8,
        text: []const u8,
        size: ?u32,
        accepts: osc508.Accepts,
    ) Allocator.Error!void {
        const alloc = Application.default().allocator();
        const acc = self.as(gtk.Accessible);
        const p = self.private();
        // The surface can have been hidden and shown again.
        if (p.secret) |secret| {
            realizeStandIn(secret.as(gtk.Widget));
            enableActions(secret.as(gtk.Widget), node, accepts);
            self.offerCustomActions(secret.as(gtk.Widget), node, accepts);
            secret.setEditable(setsText(node, accepts));
        }
        if (p.actor) |actor| {
            realizeStandIn(actor.as(gtk.Widget));
            enableActions(actor.as(gtk.Widget), node, accepts);
            self.offerCustomActions(actor.as(gtk.Widget), node, accepts);
        }
        p.takes_text = setsText(node, accepts);
        // This is the answer to what the program was asked.
        if (p.wanted_source == null) self.setWanted(null);

        // Properties.
        setString(acc, .label, label);
        setString(acc, .description, description);
        setString(acc, .placeholder, node.placeholder);
        setBool(acc, .has_popup, node.has_popup != null);
        // Only if the program says it. Orca says "horizontal slider" for one
        // that is, and the usual way isn't worth a word.
        if (node.orientation) |v| setEnum(acc, .orientation, @backingInt(@as(gtk.Orientation, switch (v) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        }))) else acc.resetProperty(.orientation);
        setBool(acc, .multi_line, node.multiline);
        setBool(acc, .multi_selectable, node.multiselectable);
        setBool(acc, .read_only, node.readonly);
        setBool(acc, .required, node.required);
        if (node.level) |v| setInt(acc, .level, toInt(v)) else acc.resetProperty(.level);
        setDouble(acc, .value_now, node.num);
        setDouble(acc, .value_min, node.min);
        setDouble(acc, .value_max, node.max);
        if (node.num != null and !isTextField(node))
            setString(acc, .value_text, node.value)
        else
            acc.resetProperty(.value_text);

        // States.
        if (node.checked) |c| setTristateState(acc, .checked, switch (c) {
            .false => .false,
            .true => .true,
            .mixed => .mixed,
        }) else acc.resetState(.checked);
        if (node.pressed) |v| setTristateState(acc, .pressed, if (v) .true else .false) else acc.resetState(.pressed);
        setBoolStateOpt(acc, .selected, node.selected);
        setBoolStateOpt(acc, .expanded, node.expanded);
        setBoolState(acc, .disabled, node.disabled);
        setBoolState(acc, .busy, node.busy);
        if (node.invalid) setEnumState(acc, .invalid, 1) else acc.resetState(.invalid);

        // Relations.
        setIntRelation(acc, .pos_in_set, node.pos);
        setIntRelation(acc, .set_size, size);
        setIntRelation(acc, .row_count, node.rows);
        setIntRelation(acc, .col_count, node.cols);
        setIntRelation(acc, .row_index, node.row);
        setIntRelation(acc, .col_index, node.col);

        // Text.
        const count: c_uint = @intCast(unicode.utf8.cpCount(text));
        // The value, which `sel` counts in, comes last in the text.
        const value = if (hasText(node) or labelIsText(node)) node.value orelse "" else "";
        const start = count -| @as(c_uint, @intCast(unicode.utf8.cpCount(value)));
        const sel: ?[2]c_uint = if (node.sel) |s| .{ @min(start +| s.anchor, count), @min(start +| s.focus, count) } else null;
        const caret = if (sel) |s| s[1] else count;
        const has_caret = isTextField(node) or sel != null;
        const at = self.as(gtk.AccessibleText);
        // Only what changed, because Orca reads out all that it's told was
        // deleted by Backspace or added by Enter.
        var edit: semantic_text.Edit = .{};
        if (!std.mem.eql(u8, text, p.text)) {
            const owned = try alloc.dupeSentinel(u8, text, 0);
            errdefer alloc.free(owned);
            if (has_caret) edit = semantic_text.findEdit(
                try semantic_text.decode(tmp, p.text),
                try semantic_text.decode(tmp, text),
                caret,
            );
            // GTK reads the text that goes while it's still there.
            if (edit.removed > 0) at.updateContents(.remove, @intCast(edit.start), @intCast(edit.start + edit.removed));
            if (p.text.len > 0) alloc.free(p.text);
            p.text = owned;
        }
        const caret_changed = caret != p.caret;
        p.caret = caret;
        p.value_start = start;
        p.sel = sel;
        p.has_caret = has_caret;
        if (has_caret) {
            if (edit.inserted > 0) at.updateContents(.insert, @intCast(edit.start), @intCast(edit.start + edit.inserted));
            if (caret_changed) at.updateCaretPosition();
        }
    }

    /// Ask the program to do something. Returns whether it was asked. The
    /// update that it sends next is the answer.
    fn ask(self: *Self, action: osc508.Action) bool {
        const p = self.private();
        const surface = p.surface orelse return false;
        const core = surface.core() orelse return false;
        return core.semanticTreeAction(p.id, action) catch |err| {
            log.warn("unable to send an action err={}", .{err});
            return false;
        };
    }

    /// Offers the program's own actions of the node.
    fn offerCustomActions(
        self: *Self,
        widget: *gtk.Widget,
        node: *const osc508.Node,
        accepts: osc508.Accepts,
    ) void {
        const p = self.private();
        const actions = if (accepts.numeric) node.custom_actions else &.{};
        var hasher: std.hash.Wyhash = .init(0);
        for (actions) |a| {
            hasher.update(std.mem.asBytes(&a.id));
            hasher.update(a.label);
            hasher.update("\n");
        }
        const hash = if (actions.len == 0) 0 else hasher.final();
        if (hash == p.customs_hash) return;
        p.customs_hash = hash;

        const alloc = Application.default().allocator();
        for (p.customs.items) |prefix| {
            widget.insertActionGroup(prefix, null);
            alloc.free(prefix);
        }
        p.customs.clearRetainingCapacity();
        insertCustomActions(alloc, widget, actions, &p.customs) catch |err| {
            log.warn("unable to offer actions err={}", .{err});
        };
    }

    //-----------------------------------------------------------
    // Setting the text
    //
    // GTK only lets AT-SPI change the text of an editable widget. It takes
    // away the old text before it gives the new one, and the program
    // shouldn't see a field that's empty in between, so it's asked once GTK
    // is done.

    fn setWanted(self: *Self, text: ?[:0]const u8) void {
        const p = self.private();
        if (p.wanted) |old| Application.default().allocator().free(old);
        p.wanted = text;
    }

    fn wantedText(self: *Self) [:0]const u8 {
        const p = self.private();
        return p.wanted orelse p.text;
    }

    /// Replace the characters from `start` to `end` in the text.
    fn replaceText(self: *Self, start: usize, end: usize, text: []const u8) void {
        const p = self.private();
        if (p.surface == null) return;
        const alloc = Application.default().allocator();
        const old = self.wantedText();
        const a = unicode.utf8.cpToByte(old, start);
        const b = @max(a, unicode.utf8.cpToByte(old, end));
        self.setWanted(std.mem.concatWithSentinel(alloc, u8, &.{ old[0..a], text, old[b..] }, 0) catch return);
        if (p.wanted_source == null) {
            p.wanted_source = glib.idleAddFull(glib.PRIORITY_HIGH_IDLE, wantedCallback, self, null);
        }
    }

    fn wantedCallback(ud: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(ud orelse return 0));
        const p = self.private();
        p.wanted_source = null;
        if (p.wanted) |text| _ = self.ask(.{ .set_value = text });
        return 0;
    }

    fn initEditable(iface: *gtk.EditableInterface) callconv(.c) void {
        iface.f_do_insert_text = &insertText;
        iface.f_do_delete_text = &deleteText;
    }

    fn insertText(editable: *gtk.Editable, text: [*:0]const u8, len: c_int, position: *c_int) callconv(.c) void {
        const self = fromAccessible(editable.as(gtk.Accessible)) orelse return;
        const p = self.private();
        // A password isn't known, so it can only be replaced as a whole.
        if (!p.takes_text or (p.secret != null and p.wanted == null)) return;
        const slice = if (len < 0) std.mem.span(text) else text[0..@intCast(len)];
        const at = @min(@as(usize, @intCast(@max(position.*, 0))), unicode.utf8.cpCount(self.wantedText()));
        self.replaceText(at, at, slice);
        position.* = std.math.lossyCast(c_int, at + unicode.utf8.cpCount(slice));
    }

    fn deleteText(editable: *gtk.Editable, start: c_int, end: c_int) callconv(.c) void {
        const self = fromAccessible(editable.as(gtk.Accessible)) orelse return;
        const p = self.private();
        if (!p.takes_text or (p.secret != null and (start != 0 or end != -1))) return;
        self.replaceText(@intCast(@max(start, 0)), if (end < 0) std.math.maxInt(usize) else @intCast(end), "");
    }

    fn finalize(self: *Self) callconv(.c) void {
        const alloc = Application.default().allocator();
        const p = self.private();
        if (p.at_context) |ctx| ctx.as(gobject.Object).unref();
        p.at_context = null;
        if (p.text.len > 0) alloc.free(p.text);
        self.setWanted(null);
        for (p.customs.items) |prefix| alloc.free(prefix);
        p.customs.deinit(alloc);
        gobject.Object.virtual_methods.finalize.call(Class.parent, self.as(Parent));
    }

    //-----------------------------------------------------------
    // GtkAccessible

    fn initAccessible(iface: *gtk.AccessibleInterface) callconv(.c) void {
        iface.f_get_at_context = &getAtContext;
        iface.f_get_platform_state = &getPlatformState;
        iface.f_get_accessible_parent = &getAccessibleParent;
        iface.f_get_first_accessible_child = &getFirstAccessibleChild;
        iface.f_get_next_accessible_sibling = &getNextAccessibleSibling;
        iface.f_get_bounds = &getBounds;
        // An older GTK has no room for it.
        if (gtk_version.atLeast(4, 22, 0)) iface.f_get_accessible_id = &getAccessibleId;
    }

    /// By which a place that a screen reader says it's at is recognised.
    fn getAccessibleId(acc: *gtk.Accessible) callconv(.c) ?[*:0]u8 {
        const self = fromAccessible(acc) orelse return null;
        const p = self.private();
        const surface = p.surface orelse return null;
        return semantic_reader.accessibleId(surface.semanticTree().reader.serial, p.id);
    }

    /// The node that this is, or that this stands in for.
    fn fromAccessible(acc: *gtk.Accessible) ?*Self {
        if (gobject.ext.cast(Actor, acc)) |actor| return actor.private().node;
        if (gobject.ext.cast(SecretField, acc)) |secret| return secret.private().node;
        return gobject.ext.cast(Self, acc);
    }

    fn getAtContext(acc: *gtk.Accessible) callconv(.c) ?*gtk.ATContext {
        const self = fromAccessible(acc) orelse return null;
        const p = self.private();
        if (p.at_context == null) {
            const display = if (p.surface) |s| s.as(gtk.Widget).getDisplay() else return null;
            p.at_context = gtk.ATContext.create(p.role, self.presented(), display);
        }
        const ctx = p.at_context orelse return null;
        return @ptrCast(ctx.as(gobject.Object).ref());
    }

    fn getPlatformState(acc: *gtk.Accessible, state: gtk.AccessiblePlatformState) callconv(.c) c_int {
        const self = fromAccessible(acc) orelse return 0;
        const p = self.private();
        return switch (state) {
            .focusable => @intFromBool(p.focusable),
            .focused => @intFromBool(p.focused),
            else => 0,
        };
    }

    fn getAccessibleParent(acc: *gtk.Accessible) callconv(.c) ?*gtk.Accessible {
        const self = fromAccessible(acc) orelse return null;
        const p = self.private();
        const surface = p.surface orelse return null;
        const parent: *gtk.Accessible = if (p.parent_id) |pid|
            if (surface.semanticTree().nodes.get(pid)) |n| n.presented() else return null
        else
            surface.as(gtk.Accessible);
        return @ptrCast(parent.as(gobject.Object).ref());
    }

    fn getFirstAccessibleChild(acc: *gtk.Accessible) callconv(.c) ?*gtk.Accessible {
        const self = fromAccessible(acc) orelse return null;
        const child = self.private().first_child orelse return null;
        return @ptrCast(child.presented().as(gobject.Object).ref());
    }

    fn getNextAccessibleSibling(acc: *gtk.Accessible) callconv(.c) ?*gtk.Accessible {
        const self = fromAccessible(acc) orelse return null;
        const next = self.private().next orelse return null;
        return @ptrCast(next.as(gobject.Object).ref());
    }

    fn getBounds(acc: *gtk.Accessible, x: *c_int, y: *c_int, w: *c_int, h: *c_int) callconv(.c) c_int {
        const self = fromAccessible(acc) orelse return 0;
        const b = self.private().bounds;
        x.* = b[0];
        y.* = b[1];
        w.* = b[2];
        h.* = b[3];
        return 1;
    }

    //-----------------------------------------------------------
    // GtkAccessibleText

    fn initAccessibleText(iface: *gtk.AccessibleTextInterface) callconv(.c) void {
        iface.f_get_contents = &getContents;
        iface.f_get_contents_at = &getContentsAt;
        iface.f_get_caret_position = &getCaretPosition;
        iface.f_get_selection = &getSelection;
        // The interface is smaller in older versions.
        if (gtk_version.runtimeAtLeast(4, 22, 0)) {
            iface.f_set_caret_position = &setCaretPosition;
            iface.f_set_selection = &setSelection;
        }
    }

    fn setCaretPosition(at: *gtk.AccessibleText, offset: c_uint) callconv(.c) c_int {
        const self = fromAccessible(at.as(gtk.Accessible)) orelse return 0;
        return @intFromBool(self.select(offset, offset));
    }

    fn setSelection(at: *gtk.AccessibleText, i: usize, range: *gtk.AccessibleTextRange) callconv(.c) c_int {
        const self = fromAccessible(at.as(gtk.Accessible)) orelse return 0;
        // A selection that goes backwards has a negative length.
        return @intFromBool(i == 0 and self.select(range.f_start, range.f_start +% range.f_length));
    }

    /// These count from the start of the text, and the program from that of
    /// the value.
    fn select(self: *Self, anchor: usize, focus: usize) bool {
        const p = self.private();
        if (@min(anchor, focus) < p.value_start or @max(anchor, focus) > unicode.utf8.cpCount(p.text)) return false;
        return self.ask(.{ .set_selection = .{
            .anchor = @intCast(anchor - p.value_start),
            .focus = @intCast(focus - p.value_start),
        } });
    }

    fn initAccessibleRange(iface: *gtk.AccessibleRangeInterface) callconv(.c) void {
        iface.f_set_current_value = &setCurrentValue;
    }

    fn setCurrentValue(range: *gtk.AccessibleRange, value: f64) callconv(.c) c_int {
        const self = fromAccessible(range.as(gtk.Accessible)) orelse return 0;
        return @intFromBool(self.ask(.{ .set_number = value }));
    }

    fn textOfAccessible(at: *gtk.AccessibleText) ?*Private {
        const self = fromAccessible(at.as(gtk.Accessible)) orelse return null;
        return self.private();
    }

    fn bytes(slice: []const u8) *glib.Bytes {
        const alloc = Application.default().allocator();
        const buf = alloc.dupeSentinel(u8, slice, 0) catch return glib.Bytes.new("", 1);
        defer alloc.free(buf);
        return glib.Bytes.new(buf.ptr, slice.len + 1);
    }

    fn getContents(at: *gtk.AccessibleText, start: c_uint, end: c_uint) callconv(.c) *glib.Bytes {
        const p = textOfAccessible(at) orelse return bytes("");
        const a = unicode.utf8.cpToByte(p.text, start);
        const b = unicode.utf8.cpToByte(p.text, end);
        if (a >= b) return bytes("");
        return bytes(p.text[a..b]);
    }

    /// A screen reader asks for the line or word that the caret has moved to.
    fn getContentsAt(
        at: *gtk.AccessibleText,
        offset: c_uint,
        granularity: gtk.AccessibleTextGranularity,
        out_start: *c_uint,
        out_end: *c_uint,
    ) callconv(.c) *glib.Bytes {
        const p = textOfAccessible(at) orelse {
            out_start.* = 0;
            out_end.* = 0;
            return bytes("");
        };
        const span = semantic_text.around(
            Application.default().allocator(),
            p.text,
            offset,
            granularity,
            p.has_caret,
        ) catch semantic_text.Span{ .start = 0, .end = 0 };
        out_start.* = @intCast(span.start);
        out_end.* = @intCast(span.end);
        return bytes(p.text[unicode.utf8.cpToByte(p.text, span.start)..unicode.utf8.cpToByte(p.text, span.end)]);
    }

    fn getCaretPosition(at: *gtk.AccessibleText) callconv(.c) c_uint {
        const p = textOfAccessible(at) orelse return 0;
        return p.caret;
    }

    fn getSelection(at: *gtk.AccessibleText, n_ranges: *usize, out: ?*[*]gtk.AccessibleTextRange) callconv(.c) c_int {
        n_ranges.* = 0;
        const ranges = out orelse return 0;
        const p = textOfAccessible(at) orelse return 0;
        const sel = p.sel orelse return 0;
        if (sel[0] == sel[1]) return 0;
        const range: [*]gtk.AccessibleTextRange = @ptrCast(@alignCast(glib.malloc(@sizeOf(gtk.AccessibleTextRange)) orelse return 0));
        range[0] = .{ .f_start = @min(sel[0], sel[1]), .f_length = @max(sel[0], sel[1]) - @min(sel[0], sel[1]) };
        n_ranges.* = 1;
        ranges.* = range;
        return 1;
    }

    const C = Common(Self, Private);
    pub const as = C.as;
    pub const ref = C.ref;
    pub const unref = C.unref;
    const private = C.private;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gobject.Object.virtual_methods.finalize.implement(class, &finalize);
            gobject.ext.registerProperties(class, &.{
                properties.@"accessible-role".impl,
            });
        }

        pub const as = C.Class.as;
    };
};

/// A node with a number. GTK decides by type whether an object has one.
const RangeNode = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = SemanticNode;
    pub const Implements = [_]type{gtk.AccessibleRange};
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttySemanticRangeNode",
        .implements = &.{
            gobject.ext.implement(gtk.AccessibleRange, .{ .init = &SemanticNode.initAccessibleRange }),
        },
    });

    pub const as = Common(Self, null).as;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        pub const Instance = Self;
        pub const as = Common(Self, null).Class.as;
    };
};

//---------------------------------------------------------------
// Actions

/// GTK only tells AT-SPI about the actions of widgets. For most widgets those
/// are the actions of the widget's class that are enabled. Orca looks for them
/// by name, and with dashes these are the names it knows.
const action_names = names: {
    const actions = std.enums.values(osc508.Standard);
    var names: [actions.len]struct { osc508.Standard, [:0]const u8 } = undefined;
    for (actions, &names) |action, *name| {
        var buf: [@tagName(action).len:0]u8 = @tagName(action).*;
        for (&buf) |*c| if (c.* == '_') {
            c.* = '-';
        };
        const final = buf;
        name.* = .{ action, &final };
    }
    break :names names;
};

fn lists(node: *const osc508.Node, action: osc508.Standard) bool {
    for (node.actions) |name| if (std.mem.eql(u8, name, @tagName(action))) return true;
    return false;
}

/// Whether the program wants to be told about any action of the node.
fn needsActor(node: *const osc508.Node, accepts: osc508.Accepts) bool {
    // A secret already has a widget, which has the actions.
    if (isSecret(node)) return false;
    if (setsText(node, accepts)) return true;
    if (!accepts.numeric) return false;
    if (node.custom_actions.len > 0) return true;
    for (action_names) |a| if (lists(node, a[0])) return true;
    return false;
}

/// Whether the text of the node can be set.
fn setsText(node: *const osc508.Node, accepts: osc508.Accepts) bool {
    return accepts.text and isTextField(node) and node.accepts("set_value");
}

/// Whether that needs a widget of its own. A secret's always takes text.
fn needsEditable(node: *const osc508.Node, accepts: osc508.Accepts) bool {
    return !isSecret(node) and setsText(node, accepts);
}

/// The name of one of the program's own actions. GTK gives AT-SPI nothing but
/// the name of an action, so the label has to be in it, and it has to have a
/// dot after the name of a group. Up to 4.22 a name can be any text, and then
/// a label without a dot gets one at the end, where speech takes it for a full
/// stop. Later ones only take letters, digits and a few signs of ASCII.
fn customActionName(alloc: Allocator, label: []const u8, id: u16, any_text: bool) Allocator.Error![:0]const u8 {
    if (any_text and label.len > 0) {
        const dot = if (std.mem.indexOfScalar(u8, label, '.') == null) "." else "";
        return try std.mem.concatWithSentinel(alloc, u8, &.{ label, dot }, 0);
    }
    const z = try alloc.dupeSentinel(u8, label, 0);
    defer alloc.free(z);
    const ascii = glib.strToAscii(z, "C");
    defer glib.free(ascii);
    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(alloc);
    var unknown = false;
    for (std.mem.span(ascii)) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.') {
            try name.append(alloc, c);
        } else if (name.getLastOrNull()) |last| {
            if (last != '-') try name.append(alloc, '-');
        }
        if (c == '?') unknown = true;
    }
    const text = std.mem.trimEnd(u8, name.items, "-");
    // What's left of a label in another script can mislead.
    if (text.len == 0 or (unknown and std.mem.indexOfScalar(u8, label, '?') == null)) {
        return try std.fmt.allocPrintSentinel(alloc, "custom.{}", .{id}, 0);
    }
    return try std.fmt.allocPrintSentinel(alloc, "custom.{s}", .{text}, 0);
}

/// Adds the actions to the widget, in groups whose names go in `prefixes`.
/// Those with the same label get a number, as a screen reader can only tell
/// them apart by name.
fn insertCustomActions(
    alloc: Allocator,
    widget: *gtk.Widget,
    actions: []const osc508.CustomAction,
    prefixes: *std.ArrayList([:0]const u8),
) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const tmp = arena.allocator();
    const any_text = gtk_version.runtimeUntil(4, 23, 0);
    const names = try customActionNames(tmp, actions, any_text);

    var groups: std.array_hash_map.String(*gio.SimpleActionGroup) = .empty;
    defer for (groups.values()) |group| group.unref();
    for (actions, names) |a, name| {
        const dot = std.mem.indexOfScalar(u8, name, '.').?;
        const entry = try groups.getOrPut(tmp, name[0..dot]);
        if (!entry.found_existing) entry.value_ptr.* = .new();
        const action: *gio.SimpleAction = .new(name[dot + 1 ..], null);
        defer action.unref();
        action.as(gobject.Object).setData("ghostty-osc508-id", @ptrFromInt(a.id));
        _ = gobject.signalConnectObject(
            action.as(gobject.TypeInstance),
            "activate",
            @ptrCast(&activateCustomAction),
            widget.as(gobject.Object),
            .{},
        );
        entry.value_ptr.*.as(gio.ActionMap).addAction(action.as(gio.Action));
    }
    try prefixes.ensureUnusedCapacity(alloc, groups.count());
    for (groups.keys(), groups.values()) |prefix, group| {
        const owned = try alloc.dupeSentinel(u8, prefix, 0);
        prefixes.appendAssumeCapacity(owned);
        widget.insertActionGroup(owned, group.as(gio.ActionGroup));
    }
}

fn customActionNames(
    arena: Allocator,
    actions: []const osc508.CustomAction,
    any_text: bool,
) Allocator.Error![]const [:0]const u8 {
    const names = try arena.alloc([:0]const u8, actions.len);
    for (actions, names, 0..) |a, *name, i| {
        name.* = try customActionName(arena, a.label, a.id, any_text);
        var n: usize = 2;
        while (for (names[0..i]) |other| {
            if (std.mem.eql(u8, other, name.*)) break true;
        } else false) : (n += 1) {
            const label = if (a.label.len == 0)
                try std.fmt.allocPrint(arena, "custom.{} {}", .{ a.id, n })
            else
                try std.fmt.allocPrint(arena, "{s} {}", .{ a.label, n });
            name.* = try customActionName(arena, label, a.id, any_text);
        }
    }
    return names;
}

fn activateCustomAction(action: *gio.SimpleAction, _: ?*glib.Variant, widget: *gtk.Widget) callconv(.c) void {
    const node = SemanticNode.fromAccessible(widget.as(gtk.Accessible)) orelse return;
    const id = @intFromPtr(action.as(gobject.Object).getData("ghostty-osc508-id"));
    _ = node.ask(.{ .custom = @intCast(id) });
}

fn installActions(class: *gtk.Widget.Class) void {
    for (action_names) |a| class.installAction(a[1], null, &activateAction);
}

/// Offer the actions that the node lists.
fn enableActions(widget: *gtk.Widget, node: *const osc508.Node, accepts: osc508.Accepts) void {
    for (action_names) |a| {
        widget.actionSetEnabled(a[1], @intFromBool(accepts.numeric and lists(node, a[0])));
    }
}

fn activateAction(widget: *gtk.Widget, name: [*:0]const u8, _: ?*glib.Variant) callconv(.c) void {
    const node = SemanticNode.fromAccessible(widget.as(gtk.Accessible)) orelse return;
    for (action_names) |a| if (std.mem.eql(u8, std.mem.span(name), a[1])) {
        _ = node.ask(.{ .standard = a[0] });
        return;
    };
}

/// Put a widget that stands in for a node in the surface. It's never mapped,
/// so it's never drawn or focused.
fn addStandIn(widget: *gtk.Widget, surface: *Surface) void {
    widget.setChildVisible(0);
    // Ahead of the surface's own children, so that none leads to it.
    widget.insertAfter(surface.as(gtk.Widget), null);
    realizeStandIn(widget);
}

/// GTK says nothing about a widget that isn't realized.
fn realizeStandIn(widget: *gtk.Widget) void {
    const surface = widget.getParent() orelse return;
    if (surface.getRealized() != 0) widget.realize();
}

/// A node with actions has a widget that GTK is given in its place, which
/// passes everything on to the node, as a password field has.
const Actor = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = gtk.Widget;
    pub const Implements = [_]type{ gtk.Accessible, gtk.AccessibleText };
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttySemanticActor",
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
        .implements = &.{
            gobject.ext.implement(gtk.Accessible, .{ .init = &initAccessible }),
            gobject.ext.implement(gtk.AccessibleText, .{ .init = &SemanticNode.initAccessibleText }),
        },
    });

    const Private = struct {
        /// Not a reference: the node removes this before it goes.
        node: ?*SemanticNode = null,

        pub var offset: c_int = 0;
    };

    fn new(node: *SemanticNode, surface: *Surface) *Self {
        const p = node.private();
        const self = if (p.editable)
            gobject.ext.newInstance(EditableActor, .{}).as(Self)
        else if (p.range)
            gobject.ext.newInstance(RangeActor, .{}).as(Self)
        else
            gobject.ext.newInstance(Self, .{});
        self.private().node = node;
        addStandIn(self.as(gtk.Widget), surface);
        return self;
    }

    fn remove(self: *Self) void {
        self.private().node = null;
        self.as(gtk.Widget).unparent();
    }

    fn initAccessible(iface: *gtk.AccessibleInterface) callconv(.c) void {
        SemanticNode.initAccessible(iface);
        iface.f_get_at_context = &getAtContext;
    }

    /// Not until the node has made one, which it does for itself.
    fn getAtContext(acc: *gtk.Accessible) callconv(.c) ?*gtk.ATContext {
        const node = SemanticNode.fromAccessible(acc) orelse return null;
        const ctx = node.private().at_context orelse return null;
        return @ptrCast(ctx.as(gobject.Object).ref());
    }

    const C = Common(Self, Private);
    pub const as = C.as;
    const private = C.private;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            installActions(class.as(gtk.Widget.Class));
        }

        pub const as = C.Class.as;
    };
};

/// One whose node has a number.
const RangeActor = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = Actor;
    pub const Implements = [_]type{gtk.AccessibleRange};
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttySemanticRangeActor",
        .implements = &.{
            gobject.ext.implement(gtk.AccessibleRange, .{ .init = &SemanticNode.initAccessibleRange }),
        },
    });

    pub const as = Common(Self, null).as;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        pub const Instance = Self;
        pub const as = Common(Self, null).Class.as;
    };
};

/// One whose node has a text that can be set.
const EditableActor = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = Actor;
    pub const Implements = [_]type{gtk.Editable};
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttySemanticEditableActor",
        .classInit = &Class.init,
        .implements = &.{
            gobject.ext.implement(gtk.Editable, .{ .init = &initEditable }),
        },
    });

    fn initEditable(iface: *gtk.EditableInterface) callconv(.c) void {
        SemanticNode.initEditable(iface);
        iface.f_get_text = &getText;
        iface.f_get_selection_bounds = &getSelectionBounds;
        iface.f_set_selection_bounds = &setSelectionBounds;
    }

    fn getText(editable: *gtk.Editable) callconv(.c) [*:0]const u8 {
        const node = SemanticNode.fromAccessible(editable.as(gtk.Accessible)) orelse return "";
        return node.wantedText();
    }

    fn getSelectionBounds(editable: *gtk.Editable, start: ?*c_int, end: ?*c_int) callconv(.c) c_int {
        const node = SemanticNode.fromAccessible(editable.as(gtk.Accessible)) orelse return 0;
        const p = node.private();
        const sel = p.sel orelse .{ p.caret, p.caret };
        if (start) |v| v.* = std.math.lossyCast(c_int, @min(sel[0], sel[1]));
        if (end) |v| v.* = std.math.lossyCast(c_int, @max(sel[0], sel[1]));
        return @intFromBool(sel[0] != sel[1]);
    }

    /// GTK uses the accessible text for this.
    fn setSelectionBounds(_: *gtk.Editable, _: c_int, _: c_int) callconv(.c) void {}

    fn getProperty(self: *Self, id: c_uint, value: *gobject.Value, _: *gobject.ParamSpec) callconv(.c) void {
        const node = SemanticNode.fromAccessible(self.as(gtk.Accessible)) orelse return;
        const p = node.private();
        switch (@as(gtk.EditableProperties, @fromBackingInt(@as(c_int, @intCast(id - 1))))) {
            .prop_text => value.setString(node.wantedText()),
            .prop_cursor_position => value.setInt(std.math.lossyCast(c_int, p.caret)),
            .prop_selection_bound => value.setInt(std.math.lossyCast(c_int, if (p.sel) |sel| sel[0] else p.caret)),
            .prop_editable => value.setBoolean(@intFromBool(p.takes_text)),
            .prop_width_chars, .prop_max_width_chars => value.setInt(-1),
            else => {},
        }
    }

    /// GTK sets the defaults as it makes one.
    fn setProperty(_: *Self, _: c_uint, _: *const gobject.Value, _: *gobject.ParamSpec) callconv(.c) void {}

    pub const as = Common(Self, null).as;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gobject.Object.virtual_methods.get_property.implement(class, &getProperty);
            gobject.Object.virtual_methods.set_property.implement(class, &setProperty);
            _ = gtk.Editable.installProperties(class.as(gobject.Object.Class), 1);
        }

        pub const as = Common(Self, null).Class.as;
    };
};

//---------------------------------------------------------------
// The accessible object of a password field

/// Screen readers read out the keys that are typed, unless the field has the
/// role of a password. GTK has no such role to set. It decides by type, and
/// since 4.20 takes an editable widget whose text has the input purpose of a
/// password. So such a node has a widget that GTK is given in its place, and
/// that passes everything on to the node.
///
/// It's a child of the surface, because GTK says nothing about a widget that
/// isn't realized, but it's never mapped, so it's never drawn or focused.
const SecretField = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = gtk.Widget;
    pub const Implements = [_]type{ gtk.Accessible, gtk.AccessibleText, gtk.Editable };
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "GhosttySemanticSecretField",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
        .implements = &.{
            gobject.ext.implement(gtk.Accessible, .{ .init = &initAccessible }),
            gobject.ext.implement(gtk.AccessibleText, .{ .init = &initAccessibleText }),
            gobject.ext.implement(gtk.Editable, .{ .init = &initEditable }),
        },
    });

    const Private = struct {
        /// Not a reference: the node removes this before it goes.
        node: ?*SemanticNode = null,
        /// Always empty. It only says that this is a password.
        text: ?*gtk.Text = null,

        pub var offset: c_int = 0;
    };

    fn new(node: *SemanticNode, surface: *Surface) *Self {
        const self = gobject.ext.newInstance(Self, .{});
        self.private().node = node;
        addStandIn(self.as(gtk.Widget), surface);
        return self;
    }

    fn init(self: *Self, _: *Class) callconv(.c) void {
        const text: *gtk.Text = .new();
        _ = text.as(gobject.Object).refSink();
        self.private().* = .{ .text = text };
        text.setInputPurpose(.password);
        text.setVisibility(0);
        text.as(gtk.Editable).setEditable(0);
        self.as(gtk.Editable).initDelegate();
    }

    fn remove(self: *Self) void {
        self.private().node = null;
        self.as(gtk.Widget).unparent();
    }

    fn dispose(self: *Self) callconv(.c) void {
        const p = self.private();
        p.node = null;
        if (p.text) |text| {
            self.as(gtk.Editable).finishDelegate();
            p.text = null;
            text.as(gobject.Object).unref();
        }
        gobject.Object.virtual_methods.dispose.call(Class.parent, self.as(Parent));
    }

    fn getProperty(self: *Self, id: c_uint, value: *gobject.Value, pspec: *gobject.ParamSpec) callconv(.c) void {
        _ = gtk.Editable.delegateGetProperty(self.as(gobject.Object), id, value, pspec);
    }

    fn setProperty(self: *Self, id: c_uint, value: *const gobject.Value, pspec: *gobject.ParamSpec) callconv(.c) void {
        _ = gtk.Editable.delegateSetProperty(self.as(gobject.Object), id, value, pspec);
    }

    fn setEditable(self: *Self, editable: bool) void {
        const text = self.private().text orelse return;
        text.as(gtk.Editable).setEditable(@intFromBool(editable));
    }

    /// The node as GTK sees any other.
    fn nodeOf(acc: *gtk.Accessible) ?*gtk.Accessible {
        const self = gobject.ext.cast(Self, acc) orelse return null;
        const node = self.private().node orelse return null;
        return node.as(gtk.Accessible);
    }

    fn getAccessibleId(acc: *gtk.Accessible) callconv(.c) ?[*:0]u8 {
        return SemanticNode.getAccessibleId(acc);
    }

    fn initAccessible(iface: *gtk.AccessibleInterface) callconv(.c) void {
        iface.f_get_at_context = &getAtContext;
        iface.f_get_platform_state = &getPlatformState;
        iface.f_get_accessible_parent = &getAccessibleParent;
        iface.f_get_first_accessible_child = &getFirstAccessibleChild;
        iface.f_get_next_accessible_sibling = &getNextAccessibleSibling;
        iface.f_get_bounds = &getBounds;
        // An older GTK has no room for it.
        if (gtk_version.atLeast(4, 22, 0)) iface.f_get_accessible_id = &getAccessibleId;
    }

    /// Not until the node has made one, which it does for itself.
    fn getAtContext(acc: *gtk.Accessible) callconv(.c) ?*gtk.ATContext {
        const self = gobject.ext.cast(Self, acc) orelse return null;
        const node = self.private().node orelse return null;
        const ctx = node.private().at_context orelse return null;
        return @ptrCast(ctx.as(gobject.Object).ref());
    }

    fn getPlatformState(acc: *gtk.Accessible, state: gtk.AccessiblePlatformState) callconv(.c) c_int {
        return SemanticNode.getPlatformState(nodeOf(acc) orelse return 0, state);
    }

    fn getAccessibleParent(acc: *gtk.Accessible) callconv(.c) ?*gtk.Accessible {
        return SemanticNode.getAccessibleParent(nodeOf(acc) orelse return null);
    }

    fn getFirstAccessibleChild(acc: *gtk.Accessible) callconv(.c) ?*gtk.Accessible {
        return SemanticNode.getFirstAccessibleChild(nodeOf(acc) orelse return null);
    }

    fn getNextAccessibleSibling(acc: *gtk.Accessible) callconv(.c) ?*gtk.Accessible {
        return SemanticNode.getNextAccessibleSibling(nodeOf(acc) orelse return null);
    }

    fn getBounds(acc: *gtk.Accessible, x: *c_int, y: *c_int, w: *c_int, h: *c_int) callconv(.c) c_int {
        return SemanticNode.getBounds(nodeOf(acc) orelse return 0, x, y, w, h);
    }

    // There's never any text: the program doesn't send it (§12.3).

    fn initAccessibleText(iface: *gtk.AccessibleTextInterface) callconv(.c) void {
        iface.f_get_contents = &getContents;
        iface.f_get_contents_at = &getContentsAt;
        iface.f_get_caret_position = &getCaretPosition;
        iface.f_get_selection = &getSelection;
    }

    fn getContents(_: *gtk.AccessibleText, _: c_uint, _: c_uint) callconv(.c) *glib.Bytes {
        return SemanticNode.bytes("");
    }

    fn getContentsAt(
        _: *gtk.AccessibleText,
        _: c_uint,
        _: gtk.AccessibleTextGranularity,
        out_start: *c_uint,
        out_end: *c_uint,
    ) callconv(.c) *glib.Bytes {
        out_start.* = 0;
        out_end.* = 0;
        return SemanticNode.bytes("");
    }

    fn getCaretPosition(_: *gtk.AccessibleText) callconv(.c) c_uint {
        return 0;
    }

    fn getSelection(_: *gtk.AccessibleText, n_ranges: *usize, _: ?*[*]gtk.AccessibleTextRange) callconv(.c) c_int {
        n_ranges.* = 0;
        return 0;
    }

    fn initEditable(iface: *gtk.EditableInterface) callconv(.c) void {
        SemanticNode.initEditable(iface);
        iface.f_get_delegate = &getDelegate;
    }

    fn getDelegate(editable: *gtk.Editable) callconv(.c) ?*gtk.Editable {
        const self = gobject.ext.cast(Self, editable) orelse return null;
        const text = self.private().text orelse return null;
        return text.as(gtk.Editable);
    }

    const C = Common(Self, Private);
    pub const as = C.as;
    const private = C.private;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
            gobject.Object.virtual_methods.get_property.implement(class, &getProperty);
            gobject.Object.virtual_methods.set_property.implement(class, &setProperty);
            _ = gtk.Editable.installProperties(class.as(gobject.Object.Class), 1);
            class.as(gtk.Widget.Class).setAccessibleRole(.text_box);
            installActions(class.as(gtk.Widget.Class));
        }

        pub const as = C.Class.as;
    };
};

//---------------------------------------------------------------
// Attribute helpers

fn setString(acc: *gtk.Accessible, prop: gtk.AccessibleProperty, text: ?[]const u8) void {
    const t = text orelse return acc.resetProperty(prop);
    const alloc = Application.default().allocator();
    const z = alloc.dupeSentinel(u8, t, 0) catch return;
    defer alloc.free(z);
    var value = std.mem.zeroes(gobject.Value);
    gtk.AccessibleProperty.initValue(prop, &value);
    defer value.unset();
    value.setString(z);
    var props = [_]gtk.AccessibleProperty{prop};
    acc.updatePropertyValue(1, &props, @ptrCast(&value));
}

fn setBool(acc: *gtk.Accessible, prop: gtk.AccessibleProperty, v: bool) void {
    if (!v) return acc.resetProperty(prop);
    var value = std.mem.zeroes(gobject.Value);
    gtk.AccessibleProperty.initValue(prop, &value);
    defer value.unset();
    value.setBoolean(1);
    var props = [_]gtk.AccessibleProperty{prop};
    acc.updatePropertyValue(1, &props, @ptrCast(&value));
}

fn setInt(acc: *gtk.Accessible, prop: gtk.AccessibleProperty, v: c_int) void {
    var value = std.mem.zeroes(gobject.Value);
    gtk.AccessibleProperty.initValue(prop, &value);
    defer value.unset();
    value.setInt(v);
    var props = [_]gtk.AccessibleProperty{prop};
    acc.updatePropertyValue(1, &props, @ptrCast(&value));
}

/// See setEnumState for why this isn't passed as a GValue.
fn setEnum(acc: *gtk.Accessible, prop: gtk.AccessibleProperty, v: c_int) void {
    acc.updateProperty(prop, v, @as(c_int, -1));
}

/// GTK's numbers are signed, and programs can send any that isn't.
fn toInt(v: u32) c_int {
    return std.math.lossyCast(c_int, v);
}

fn setDouble(acc: *gtk.Accessible, prop: gtk.AccessibleProperty, v: ?f64) void {
    const d = v orelse return acc.resetProperty(prop);
    var value = std.mem.zeroes(gobject.Value);
    gtk.AccessibleProperty.initValue(prop, &value);
    defer value.unset();
    value.setDouble(d);
    var props = [_]gtk.AccessibleProperty{prop};
    acc.updatePropertyValue(1, &props, @ptrCast(&value));
}

fn setBoolState(acc: *gtk.Accessible, state: gtk.AccessibleState, v: bool) void {
    if (!v) return acc.resetState(state);
    setBoolStateOpt(acc, state, true);
}

fn setBoolStateOpt(acc: *gtk.Accessible, state: gtk.AccessibleState, v: ?bool) void {
    const b = v orelse return acc.resetState(state);
    var value = std.mem.zeroes(gobject.Value);
    gtk.AccessibleState.initValue(state, &value);
    defer value.unset();
    // States that may also be undefined, like selected, hold an int.
    if (value.f_g_type == gobject.ext.types.int) value.setInt(@intFromBool(b)) else value.setBoolean(@intFromBool(b));
    var states = [_]gtk.AccessibleState{state};
    acc.updateStateValue(1, &states, @ptrCast(&value));
}

fn setTristateState(acc: *gtk.Accessible, state: gtk.AccessibleState, v: gtk.AccessibleTristate) void {
    setEnumState(acc, state, @backingInt(v));
}

/// GTK reads an enum passed as a GValue as an int, which fails and gives 0
/// (seen in 4.24), so these are passed as arguments.
fn setEnumState(acc: *gtk.Accessible, state: gtk.AccessibleState, v: c_int) void {
    acc.updateState(state, v, @as(c_int, -1));
}

fn setIntRelation(acc: *gtk.Accessible, rel: gtk.AccessibleRelation, v: ?u32) void {
    const n = v orelse return acc.resetRelation(rel);
    var value = std.mem.zeroes(gobject.Value);
    gtk.AccessibleRelation.initValue(rel, &value);
    defer value.unset();
    value.setInt(toInt(n));
    var rels = [_]gtk.AccessibleRelation{rel};
    acc.updateRelationValue(1, &rels, @ptrCast(&value));
}

fn setNodesRelation(acc: *gtk.Accessible, rel: gtk.AccessibleRelation, nodes: []*gtk.Accessible) void {
    if (nodes.len == 0) return acc.resetRelation(rel);
    var value = std.mem.zeroes(gobject.Value);
    _ = value.init(gtk.AccessibleList.getGObjectType());
    defer value.unset();
    // Not gtk_accessible_list_new_from_array: a mistake in its check makes it
    // return null for any list that has something in it, and GTK crashes on that.
    var list: ?*glib.List = null;
    defer if (list) |l| l.free();
    for (nodes) |node| list = glib.List.append(list, node);
    value.takeBoxed(gtk.AccessibleList.newFromList(list.?));
    var rels = [_]gtk.AccessibleRelation{rel};
    acc.updateRelationValue(1, &rels, @ptrCast(&value));
}

//---------------------------------------------------------------
// Tests

const testing = std.testing;

/// What `refresh` makes of a tree before it touches GTK.
const TestTree = struct {
    by_id: Nodes = .empty,
    parent_of: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    shown: Ids = .empty,

    fn init(alloc: Allocator, nodes: []const osc508.Node) !TestTree {
        var self: TestTree = .{};
        for (nodes) |*node| {
            try self.by_id.put(alloc, node.id, node);
            for (node.children) |child| try self.parent_of.put(alloc, child, node.id);
            try self.shown.put(alloc, node.id, {});
        }
        return self;
    }
};

fn testSnapshot(nodes: []const osc508.Node, focus: u32, region: ?osc508.Region) Snapshot {
    return .{
        .tree = .{
            .name = "t",
            .seq = 1,
            .root = 1,
            .focus = focus,
            .presentation = .replace,
            .region = region,
            .nodes = nodes,
        },
        .accepts = .{},
        .grid = .{ .x = 4, .y = 8, .cell_width = 10, .cell_height = 20, .cursor_row = 5 },
    };
}

test "numbers too big for GTK are clamped" {
    try testing.expectEqual(3, toInt(3));
    try testing.expectEqual(std.math.maxInt(c_int), toInt(std.math.maxInt(u32)));
}

test "bounds become pixels inside the surface" {
    const whole: Rect = .{ .w = 800, .h = 600 };
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);

    var s = testSnapshot(&.{}, 1, null);
    const cells: Cells = .init(&s, 2, whole);
    try testing.expectEqual(Rect{ .x = 7, .y = 14, .w = 15, .h = 20 }, cells.rect(.{ 1, 1, 3, 2 }));
    try testing.expectEqual(whole, cells.rect(.{ -1, -1, max, max }));
    try testing.expectEqual(Rect{}, cells.rect(.{ min, min, max, max }));
    try testing.expectEqual(Rect{ .x = 800, .y = 600 }, cells.rect(.{ max, max, max, max }));
    try testing.expectEqual(Rect{ .x = 2, .y = 4 }, cells.rect(.{ 0, 0, min, -1 }));

    // An inline program's rows count from the top of its region.
    s = testSnapshot(&.{}, 1, .{ .rows = 3 });
    try testing.expectEqual(8 + 3 * 20, Cells.init(&s, 1, whole).rect(.{ 0, 0, 1, 1 }).y);
}

test "a node without bounds covers its children" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "group", .children = &.{ 2, 5 } },
        .{ .id = 2, .role = "list", .children = &.{ 3, 4 } },
        .{ .id = 3, .role = "option", .bounds = .{ 0, 0, 5, 1 } },
        .{ .id = 4, .role = "option", .bounds = .{ 0, 2, 9, 1 } },
        .{ .id = 5, .role = "status" },
    };
    const tree: TestTree = try .init(alloc, &nodes);
    const s = testSnapshot(&nodes, 1, null);
    const whole: Rect = .{ .w = 800, .h = 600 };
    var frames: std.AutoHashMapUnmanaged(u32, Rect) = .empty;
    _ = try Cells.init(&s, 1, whole).frameOf(alloc, 1, whole, &tree.by_id, &tree.shown, &frames);
    const list: Rect = .{ .x = 4, .y = 8, .w = 90, .h = 60 };
    try testing.expectEqual(list, frames.get(2).?);
    try testing.expectEqual(list, frames.get(1).?);
    try testing.expectEqual(whole, frames.get(5).?);
}

test "a node without bounds in it is where the one around it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "grid", .children = &.{ 2, 5 } },
        .{ .id = 2, .role = "row", .bounds = .{ 0, 1, 20, 1 }, .children = &.{ 3, 4 } },
        .{ .id = 3, .role = "gridcell" },
        .{ .id = 4, .role = "gridcell", .children = &.{6} },
        .{ .id = 5, .role = "row", .children = &.{7} },
        .{ .id = 6, .role = "link", .bounds = .{ 5, 1, 2, 1 } },
        .{ .id = 7, .role = "gridcell" },
    };
    const tree: TestTree = try .init(alloc, &nodes);
    const s = testSnapshot(&nodes, 1, null);
    const whole: Rect = .{ .w = 800, .h = 600 };
    var frames: std.AutoHashMapUnmanaged(u32, Rect) = .empty;
    _ = try Cells.init(&s, 1, whole).frameOf(alloc, 1, whole, &tree.by_id, &tree.shown, &frames);
    try testing.expectEqual(frames.get(2).?, frames.get(3).?);
    // What's inside comes first.
    try testing.expectEqual(frames.get(6).?, frames.get(4).?);
    // Nothing around these says where it is.
    try testing.expectEqual(whole, frames.get(5).?);
    try testing.expectEqual(whole, frames.get(7).?);
}

test "text that's out of view is outside the window, in order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const scroll: []const []const u8 = &.{"scroll_into_view"};
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "group", .children = &.{ 2, 8 } },
        .{ .id = 2, .role = "region", .bounds = .{ 0, 1, 20, 2 }, .children = &.{ 3, 4, 5, 6, 7 } },
        .{ .id = 3, .role = "text", .actions = scroll },
        .{ .id = 4, .role = "text", .actions = scroll },
        .{ .id = 5, .role = "text", .bounds = .{ 0, 1, 20, 2 }, .actions = scroll },
        .{ .id = 6, .role = "text", .actions = scroll },
        .{ .id = 7, .role = "text" },
        .{ .id = 8, .role = "textbox", .bounds = .{ 0, 4, 20, 1 } },
    };
    const tree: TestTree = try .init(alloc, &nodes);
    const s = testSnapshot(&nodes, 1, null);
    const whole: Rect = .{ .w = 800, .h = 600 };
    const cells: Cells = .init(&s, 1, whole);
    var frames: std.AutoHashMapUnmanaged(u32, Rect) = .empty;
    _ = try cells.frameOf(alloc, 1, whole, &tree.by_id, &tree.shown, &frames);
    const region = frames.get(2).?;
    const shown = frames.get(5).?;
    try cells.placeOutside(alloc, 1, 650, &tree.by_id, &tree.shown, &frames);

    const first = frames.get(3).?;
    const second = frames.get(4).?;
    try testing.expectEqual(first.y + first.h, second.y);
    try testing.expectEqual(@as(c_int, -650), second.y + second.h);
    try testing.expectEqual(@as(c_int, 1250), frames.get(6).?.y);
    try testing.expectEqual(region.w, first.w);
    // What's in view stays, and so does what can't be scrolled to.
    try testing.expectEqual(shown, frames.get(5).?);
    try testing.expectEqual(region, frames.get(2).?);
    try testing.expectEqual(region, frames.get(7).?);
}

test "the focus is the current item, except from a text field" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "group", .children = &.{ 2, 3, 4, 6, 7 } },
        .{ .id = 2, .role = "listbox", .active = 4 },
        .{ .id = 3, .role = "searchbox", .active = 4 },
        .{ .id = 4, .role = "option" },
        .{ .id = 6, .role = "combobox", .active = 4 },
        // An empty value can be left out, so the caret also makes it a field.
        .{ .id = 7, .role = "combobox", .sel = .{ .anchor = 0, .focus = 0 }, .active = 4 },
    };
    const tree: TestTree = try .init(arena.allocator(), &nodes);
    for ([_][2]?u32{ .{ 2, 4 }, .{ 3, 3 }, .{ 4, 4 }, .{ 6, 4 }, .{ 7, 7 } }) |case| {
        const s = testSnapshot(&nodes, case[0].?, null);
        try testing.expectEqual(case[1], focusTarget(&s, &tree.by_id, &tree.shown));
    }
}

test "live regions are news once they change" {
    try testing.expect(!isNews(null, "3 items", true));
    try testing.expect(isNews(null, "Saved", false));
    try testing.expect(isNews("3 items", "2 items", false));
    try testing.expect(!isNews("3 items", "3 items", false));
    try testing.expect(!isNews("3 items", "", false));
}

test "a live region leaves out those inside it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "log", .live = .polite, .children = &.{ 2, 3, 4 } },
        .{ .id = 2, .role = "text", .label = "Started" },
        .{ .id = 3, .role = "text", .label = "Upload 40%", .live = .polite },
        .{ .id = 4, .role = "group", .children = &.{ 5, 6 } },
        .{ .id = 5, .role = "alert", .label = "Slow" },
        .{ .id = 6, .role = "text", .label = "Waiting" },
    };
    const tree: TestTree = try .init(alloc, &nodes);
    var live: std.ArrayList(u8) = .empty;
    try liveTextOf(alloc, &live, &nodes[0], &tree.by_id, &tree.shown);
    try testing.expectEqualStrings("Started, Waiting", live.items);
    var all: std.ArrayList(u8) = .empty;
    try textOf(alloc, &all, &nodes[0], &tree.by_id, &tree.shown);
    try testing.expectEqualStrings("Started, Upload 40%, Slow, Waiting", all.items);
}

test "roles, and the text of protected nodes" {
    const button: osc508.Node = .{ .id = 1, .role = "button" };
    const toggle: osc508.Node = .{ .id = 1, .role = "button", .pressed = false };
    const unknown: osc508.Node = .{ .id = 1, .role = "hologram" };
    try testing.expectEqual(.button, platformRole(&button));
    try testing.expectEqual(.toggle_button, platformRole(&toggle));
    try testing.expectEqual(.group, platformRole(&unknown));

    const password: osc508.Node = .{ .id = 1, .role = "textbox", .value = "hunter2", .protected = true };
    try testing.expectEqualStrings("", try platformText(testing.allocator, &password));
    const none: Nodes = .empty;
    try testing.expectEqual(null, try platformLabel(testing.allocator, &password, &none));
}

test "only a text field is a password field" {
    try testing.expect(isSecret(&.{ .id = 1, .role = "textbox", .protected = true }));
    try testing.expect(!isSecret(&.{ .id = 1, .role = "textbox" }));
    try testing.expect(!isSecret(&.{ .id = 1, .role = "paragraph", .protected = true }));
}

test "the text of a paragraph has its label" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const label: osc508.Node = .{ .id = 1, .role = "paragraph", .label = "Hello" };
    const value: osc508.Node = .{ .id = 1, .role = "paragraph", .value = "world" };
    const both: osc508.Node = .{ .id = 1, .role = "paragraph", .label = "Hello", .value = "world" };
    const neither: osc508.Node = .{ .id = 1, .role = "paragraph" };
    const secret: osc508.Node = .{ .id = 1, .role = "paragraph", .label = "Hello", .value = "world", .protected = true };
    try testing.expectEqualStrings("Hello", try platformText(alloc, &label));
    try testing.expectEqualStrings("world", try platformText(alloc, &value));
    try testing.expectEqualStrings("Hello world", try platformText(alloc, &both));
    try testing.expectEqualStrings("", try platformText(alloc, &neither));
    try testing.expectEqualStrings("Hello", try platformText(alloc, &secret));

    // Other nodes have a name for it.
    const field: osc508.Node = .{ .id = 1, .role = "textbox", .label = "Name", .value = "Ada" };
    try testing.expectEqualStrings("Ada", try platformText(alloc, &field));
}

test "the text of a row header has its label" {
    const alloc = testing.allocator;
    const header: osc508.Node = .{ .id = 1, .role = "rowheader", .label = "Ada Berg" };
    try testing.expectEqualStrings("Ada Berg", try platformText(alloc, &header));
    // Orca reads the names of these.
    const cell: osc508.Node = .{ .id = 2, .role = "cell", .label = "Oslo" };
    try testing.expectEqualStrings("", try platformText(alloc, &cell));
    const column: osc508.Node = .{ .id = 3, .role = "columnheader", .label = "City" };
    try testing.expectEqualStrings("", try platformText(alloc, &column));
}

test "the text of a heading, a note and an image has its label" {
    const alloc = testing.allocator;
    for ([_][]const u8{ "heading", "note", "image" }) |role| {
        const node: osc508.Node = .{ .id = 1, .role = role, .label = "Install" };
        try testing.expectEqualStrings("Install", try platformText(alloc, &node));
        // It's still the name too.
        const none: Nodes = .empty;
        try testing.expectEqualStrings("Install", (try platformLabel(alloc, &node, &none)).?);
    }
    // The names of these aren't part of their text.
    for ([_][]const u8{ "button", "code", "document" }) |role| {
        const node: osc508.Node = .{ .id = 1, .role = role, .label = "Install" };
        try testing.expectEqualStrings("", try platformText(alloc, &node));
    }
}

test "the text of a combo box is in its description as it gets the focus" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    const none: Nodes = .empty;
    var node: osc508.Node = .{ .id = 1, .role = "combobox", .label = "Color", .value = "Red" };
    try testing.expectEqualStrings("Red", try comboBoxText(tmp, &node, &none));
    for ([_]osc508.Node{
        .{ .id = 1, .role = "combobox", .label = "Color", .value = "Red", .readonly = true },
        .{ .id = 1, .role = "combobox", .label = "Red", .value = "Red" },
        .{ .id = 1, .role = "combobox", .value = "Red" },
        .{ .id = 1, .role = "textbox", .label = "Color", .value = "Red" },
    }) |other| try testing.expectEqualStrings("", try comboBoxText(tmp, &other, &none));

    var presenter: Presenter = .{};
    defer if (presenter.entered) |e| e.deinit(testing.allocator);
    const Step = struct { []const u8, ?[]const u8, bool, []const u8 };
    for ([_]Step{
        .{ "Red", null, true, "Red" },
        .{ "Red", null, false, "Red" },
        // Gone as the user types, and it doesn't come back.
        .{ "Redd", null, false, "" },
        .{ "Red", null, false, "" },
        .{ "Redd", null, true, "Redd" },
        // Without it, Orca would say the rest again.
        .{ "Red", "For the walls", true, "Red" },
        .{ "Redd", "For the walls", false, "Red" },
        .{ "Redd", "Unknown", false, "" },
    }) |step| {
        node.value = step[0];
        node.description = step[1];
        try testing.expectEqualStrings(step[3], try presenter.describedText(testing.allocator, tmp, &node, &none, step[2]));
    }
}

test "a value that has no other place is in the description" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const none: Nodes = .empty;
    const cases = [_]struct { osc508.Node, ?[]const u8 }{
        .{ .{ .id = 1, .role = "button", .label = "Size", .value = "M" }, "M" },
        .{ .{ .id = 1, .role = "combobox", .label = "Size", .value = "M", .readonly = true, .description = "Fits" }, "M, Fits" },
        .{ .{ .id = 1, .role = "option", .value = "M" }, null },
        .{ .{ .id = 1, .role = "textbox", .label = "Name", .value = "Ada" }, null },
        .{ .{ .id = 1, .role = "document", .label = "Notes", .value = "Hello", .description = "Short" }, "Short" },
        .{ .{ .id = 1, .role = "heading", .label = "1", .value = "Intro" }, null },
        .{ .{ .id = 1, .role = "slider", .label = "Volume", .num = 3, .value = "Low" }, null },
        .{ .{ .id = 1, .role = "button", .label = "Key", .value = "hunter2", .protected = true }, null },
    };
    for (&cases) |*case| {
        const description = try platformDescription(alloc, &case[0], &none);
        try testing.expectEqual(case[1] == null, description == null);
        if (case[1]) |d| try testing.expectEqualStrings(d, description.?);
    }
    try testing.expectEqualStrings("", try platformText(alloc, &cases[0][0]));
}

test "the root has the name of the program" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const none: Nodes = .empty;
    const s = testSnapshot(&.{}, 1, null);
    try testing.expectEqualStrings("t", (try fullLabel(alloc, &s.tree, &.{ .id = 1, .role = "group" }, &none)).?);
    try testing.expectEqualStrings("t", (try fullLabel(alloc, &s.tree, &.{ .id = 1, .role = "group", .label = "t" }, &none)).?);
    try testing.expectEqualStrings("t, Sign up", (try fullLabel(alloc, &s.tree, &.{ .id = 1, .role = "group", .label = "Sign up" }, &none)).?);
    try testing.expectEqualStrings("Sign up", (try fullLabel(alloc, &s.tree, &.{ .id = 2, .role = "group", .label = "Sign up" }, &none)).?);
}

test "there's a limit to the text from other nodes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const long: [3000]u8 = @splat('a');
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "group", .labelled_by = &.{ 2, 3, 4 }, .children = &.{ 2, 3, 4 } },
        .{ .id = 2, .role = "text", .value = &long },
        .{ .id = 3, .role = "text", .value = &long },
        .{ .id = 4, .role = "text", .value = "end" },
    };
    const tree: TestTree = try .init(alloc, &nodes);
    const name = (try platformLabel(alloc, &nodes[0], &tree.by_id)).?;
    try testing.expect(name.len > 3000 and name.len <= osc508.max_related_text_bytes + 1);
    try testing.expect(!std.mem.endsWith(u8, name, "end"));
}

test "code is named after its text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const code = "make\nmake install";
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "code", .value = code },
        .{ .id = 2, .role = "code", .label = "Install", .value = code },
        .{ .id = 3, .role = "code", .label = code, .value = code },
        .{ .id = 4, .role = "code", .labelled_by = &.{2}, .value = "make" },
        .{ .id = 5, .role = "code", .label = "Editor", .value = code, .sel = .{ .anchor = 0, .focus = 0 } },
        .{ .id = 6, .role = "code", .label = "Key", .value = "hunter2", .protected = true },
        .{ .id = 7, .role = "code", .label = "Empty", .value = "" },
        .{ .id = 8, .role = "note", .value = code },
    };
    const names = [_]?[]const u8{ code, "Install, " ++ code, code, "Install, make", "Editor", "Key", "Empty", null };
    const tree: TestTree = try .init(alloc, &nodes);
    for (&nodes, names) |*node, name| {
        const label = try platformLabel(alloc, node, &tree.by_id);
        try testing.expectEqual(name == null, label == null);
        if (name) |n| try testing.expectEqualStrings(n, label.?);
    }
}

test "names and descriptions come from other nodes when there's no text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "dialog", .labelled_by = &.{ 2, 9, 3 }, .described_by = &.{4}, .children = &.{ 2, 3, 4, 5, 6 } },
        .{ .id = 2, .role = "text", .value = "Basket" },
        .{ .id = 3, .role = "text", .label = "Pick some", .value = "?" },
        .{ .id = 4, .role = "text", .value = "At least one" },
        .{ .id = 5, .role = "list", .label = "Fruit", .description = "Fresh", .labelled_by = &.{2}, .described_by = &.{4} },
        .{ .id = 6, .role = "group", .labelled_by = &.{7} },
        .{ .id = 7, .role = "textbox", .value = "hunter2", .protected = true },
    };
    const tree: TestTree = try .init(alloc, &nodes);
    try testing.expectEqualStrings("Basket Pick some", (try platformLabel(alloc, &nodes[0], &tree.by_id)).?);
    try testing.expectEqualStrings("At least one", (try platformDescription(alloc, &nodes[0], &tree.by_id)).?);
    try testing.expectEqualStrings("Fruit", (try platformLabel(alloc, &nodes[4], &tree.by_id)).?);
    try testing.expectEqualStrings("Fresh", (try platformDescription(alloc, &nodes[4], &tree.by_id)).?);
    try testing.expectEqual(null, try platformLabel(alloc, &nodes[5], &tree.by_id));
}

test "the size of a list" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const nodes = [_]osc508.Node{
        .{ .id = 1, .role = "group", .children = &.{ 2, 10, 14, 20, 30, 40 } },
        .{ .id = 2, .role = "list", .children = &.{ 3, 4, 5 } },
        .{ .id = 3, .role = "listitem", .pos = 1, .size = 3 },
        .{ .id = 4, .role = "listitem", .pos = 2, .size = 3, .children = &.{7} },
        .{ .id = 5, .role = "listitem", .pos = 3, .size = 3 },
        .{ .id = 7, .role = "list", .children = &.{ 8, 9 } },
        .{ .id = 8, .role = "listitem" },
        .{ .id = 9, .role = "listitem" },
        .{ .id = 10, .role = "list", .size = 9, .children = &.{11} },
        .{ .id = 11, .role = "listitem" },
        .{ .id = 14, .role = "list" },
        .{ .id = 20, .role = "listbox", .children = &.{ 21, 22 } },
        .{ .id = 21, .role = "option", .pos = 5, .size = 400 },
        .{ .id = 22, .role = "option", .pos = 6, .size = 400 },
        .{ .id = 30, .role = "listbox", .children = &.{ 31, 32 } },
        .{ .id = 31, .role = "group", .children = &.{ 33, 34 } },
        .{ .id = 32, .role = "group", .children = &.{35} },
        .{ .id = 33, .role = "option", .size = 2 },
        .{ .id = 34, .role = "option", .size = 2 },
        .{ .id = 35, .role = "option" },
        .{ .id = 40, .role = "menu", .children = &.{41} },
        .{ .id = 41, .role = "menuitem" },
    };
    const tree: TestTree = try .init(arena.allocator(), &nodes);
    const want = [_]struct { u32, ?u32 }{
        .{ 2, 3 }, .{ 4, 3 }, .{ 7, 2 }, .{ 8, null }, .{ 10, 9 }, .{ 14, 0 }, .{ 20, 400 }, .{ 30, 3 }, .{ 40, null },
    };
    for (want) |w| try testing.expectEqual(w[1], setSize(tree.by_id.get(w[0]).?, &tree.by_id));
}

test "nodes that need a widget for their actions" {
    const none: osc508.Node = .{ .id = 1, .role = "button" };
    const click: osc508.Node = .{ .id = 2, .role = "button", .actions = &.{ "focus", "show_context_menu" } };
    const text: osc508.Node = .{ .id = 3, .role = "textbox", .actions = &.{"set_value"} };
    try testing.expect(needsActor(&click, .{ .numeric = true }));
    try testing.expect(!needsActor(&click, .{ .text = true }));
    try testing.expect(!needsActor(&none, .{ .numeric = true }));
    try testing.expect(needsActor(&text, .{ .text = true }) and !needsActor(&text, .{ .numeric = true }));
    const custom: osc508.Node = .{ .id = 5, .role = "listitem", .custom_actions = &.{.{ .id = 7, .label = "Stage" }} };
    try testing.expect(needsActor(&custom, .{ .numeric = true }) and !needsActor(&custom, .{ .text = true }));
    const password: osc508.Node = .{ .id = 4, .role = "textbox", .protected = true, .actions = &.{"click"} };
    try testing.expect(!needsActor(&password, .{ .numeric = true }));
    const secret: osc508.Node = .{ .id = 6, .role = "textbox", .protected = true, .actions = &.{"set_value"} };
    try testing.expect(setsText(&secret, .{ .text = true }) and !needsEditable(&secret, .{ .text = true }));
    try testing.expect(needsEditable(&text, .{ .text = true }));
    try testing.expect(lists(&click, .focus) and !lists(&click, .click));
    // The names that Orca looks for.
    try testing.expectEqualStrings("click", action_names[0][1]);
    for (action_names) |a| if (a[0] == .show_context_menu) try testing.expectEqualStrings("show-context-menu", a[1]);
}

test "the names of a program's own actions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const actions = [_]osc508.CustomAction{
        .{ .id = 7, .label = "Stage" },
        .{ .id = 8, .label = "Discard changes" },
        .{ .id = 9, .label = "Stage" },
        .{ .id = 10, .label = "\u{d6}ppna main.py" },
        .{ .id = 11, .label = "" },
        .{ .id = 12, .label = "\u{6253}\u{5f00}" },
        .{ .id = 13, .label = "Why?" },
    };
    const any = [_][]const u8{
        "Stage.", "Discard changes.", "Stage 2.", "\u{d6}ppna main.py", "custom.11", "\u{6253}\u{5f00}.", "Why?.",
    };
    const plain = [_][]const u8{
        "custom.Stage", "custom.Discard-changes", "custom.Stage-2", "custom.Oppna-main.py", "custom.11", "custom.12", "custom.Why",
    };
    for (any, try customActionNames(alloc, &actions, true)) |want, got| try testing.expectEqualStrings(want, got);
    for (plain, try customActionNames(alloc, &actions, false)) |want, got| try testing.expectEqualStrings(want, got);
}
