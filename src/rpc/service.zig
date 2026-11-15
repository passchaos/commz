//! Re-export of the canonical service descriptors in `core/service.zig`.
//!
//! Kept as a compatibility import for `commz.rpc` and existing callers; new
//! code should prefer `commz.core.service`.

pub const Method = @import("../core/service.zig").Method;
pub const Service = @import("../core/service.zig").Service;
pub const Config = @import("../core/service.zig").Config;
