//! The previous release (v0.0.172, the last one before generated sources) as one module: the readers of its core (src/core at
//! the tag) that the cross-version test of generated sources calls (docs/design/generated-sources.md, "Older and newer readers"),
//! vendored byte for byte under tests/compat/v0.0.172 (README.md there; SHA256SUMS pins every file). Only this file is written
//! here. The core files import nothing but each other and `std`, so they build as part of this module.

pub const manifest = @import("v0.0.172/core/manifest.zig");
pub const lock = @import("v0.0.172/core/lock.zig");
pub const install_plan = @import("v0.0.172/core/install_plan.zig");
pub const unit_graph = @import("v0.0.172/core/unit_graph.zig");

/// The version string this release's `mopm --version` printed.
pub const cli_version = "0.0.172";
