//! OSC 508: a protocol that lets a program describe its interface to the
//! terminal as a tree of controls, for assistive technology, agents and
//! tests.
//!
//! Specification: https://osc508.github.io/spec/. Section numbers in
//! comments refer to draft 0.3.25.

const inband = @import("inband.zig");
const session = @import("session.zig");
const tree = @import("tree.zig");

pub const Accepts = session.Accepts;
pub const Action = session.Action;
pub const Endpoint = @import("Endpoint.zig");
pub const Announcement = session.Announcement;
pub const CustomAction = tree.CustomAction;
pub const Flags = session.Flags;
pub const Inband = inband.Inband;
pub const Message = session.Message;
pub const Node = tree.Node;
pub const Region = tree.Region;
pub const Reply = session.Reply;
pub const Sequence = inband.Sequence;
pub const Session = session.Session;
pub const Standard = session.Standard;
pub const Tree = tree.Tree;
pub const Update = tree.Update;

pub const clip = tree.clip;
pub const max_related_text_bytes = tree.max_related_text_bytes;
pub const max_sequence_bytes = session.max_sequence_bytes;
pub const max_message_bytes = session.max_message_bytes;

test {
    @import("std").testing.refAllDecls(@This());
    _ = Endpoint;
    _ = inband;
    _ = session;
    _ = tree;
    _ = @import("shared_test.zig");
}
