//! Ownership of one IPC reference during a DDS fan-out delivery.
const ipc = @import("ipc");
const std = @import("std");

pub const Holder = struct {
    sample: ipc.shm.topic.Received = undefined,
    /// One processing guard plus each queued/loaned view. Atomic because
    /// application threads can return loans from different readers.
    references: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
};

pub const SharedPayload = struct {
    holder: *Holder,
    offset: usize,
    len: usize,
};
