//! Explicit XCDR2 container dialect; the wire representation id stays standard.
pub const CollectionProfile = enum {
    /// OMG XTypes/CycloneDDS framing for non-primitive elements and map keys.
    standard,
    /// Fast-CDR 2.x treats enum/bitmask holders as primitive containers and
    /// chooses map delimiters using the mapped value type alone.
    fast_cdr_2,
};
