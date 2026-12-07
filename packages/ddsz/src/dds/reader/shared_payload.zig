//! Ownership of one IPC reference during a DDS fan-out delivery.
const ipc = @import("ipc");

pub const SharedPayload = struct {
    sample: *ipc.shm.topic.Received,
    offset: usize,
    len: usize,
    /// The first queued reader consumes the incoming reference. Further
    /// readers retain it; the caller releases it only if none consumed it.
    moved: bool = false,
};
