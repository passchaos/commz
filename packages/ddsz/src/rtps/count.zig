//! RTPS Count_t transmission serials, represented by the wire codec as i32.
//! Advance independently of sample sequence numbers and preserve all 32 bits.
pub fn advance(value: *i32) i32 {
    value.* +%= 1;
    return value.*;
}

pub fn newer(value: i32, previous: i32) bool {
    const distance: u32 = @bitCast(value -% previous);
    return distance != 0 and distance < 0x8000_0000;
}

/// Prepared requests may acquire the send lock in a different order.
/// Commit a fresh serial if the proposed value was already overtaken.
pub fn emission(allocated: *i32, last: *?i32, proposed: i32) i32 {
    var count = proposed;
    if (last.*) |previous| {
        if (!newer(allocated.*, previous)) allocated.* = previous;
        if (!newer(count, previous)) count = advance(allocated);
    }
    if (newer(count, allocated.*)) allocated.* = count;
    last.* = count;
    return count;
}
