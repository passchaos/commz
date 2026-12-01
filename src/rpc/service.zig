//! Re-export of the canonical service descriptors in `core/service.zig`.
//!
//! Kept as a compatibility import for `commz.rpc` and existing callers; new
//! code should prefer `commz.core.service`.

pub const Method = @import("ipc").core.service.Method;
pub const Service = @import("ipc").core.service.Service;
pub const Config = @import("ipc").core.service.Config;
