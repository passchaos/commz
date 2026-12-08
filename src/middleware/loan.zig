const ipc = @import("ipc");
const ddsz = @import("ddsz");

/// A caller-owned, move-only send buffer. Finish it with publish or discard
/// before destroying its topic. Copies are not independent loans.
pub const Loan = struct {
    owner: *anyopaque,
    payload: []u8,
    native: union(enum) {
        local: struct { publisher: *ipc.shm.topic.Publisher, sample: ipc.shm.topic.Loan },
        dds: ddsz.Participant.WriterLoan,
        done,
    },

    /// A failed size check or would-block result leaves the loan available
    /// for retry/discard. A terminal backend failure may consume it.
    pub fn publish(self: *Loan, length: usize) !void {
        if (self.native == .done) return error.InvalidState;
        if (length > self.payload.len) return error.PayloadTooLarge;
        switch (self.native) {
            .local => |*local| {
                try local.sample.setLength(length);
                const result = try local.publisher.publish(&local.sample);
                if (result == .would_block) return error.WouldBlock;
                self.native = .done;
                self.payload = &.{};
                if (result == .dropped_newest) return error.Dropped;
            },
            .dds => |*native| {
                native.publish(length) catch |err| {
                    if (native.done) {
                        self.native = .done;
                        self.payload = &.{};
                    }
                    return err;
                };
                self.native = .done;
                self.payload = &.{};
            },
            .done => unreachable,
        }
    }

    pub fn discard(self: *Loan) void {
        switch (self.native) {
            .local => |*local| local.publisher.cancel(&local.sample),
            .dds => |*native| native.discard(),
            .done => return,
        }
        self.native = .done;
        self.payload = &.{};
    }
};
