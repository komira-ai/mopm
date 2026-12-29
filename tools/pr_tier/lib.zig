//! The library root of tools/pr_tier.zig, the pull request tier of farm.yml's build (tier.zig). `../pr_tier.zig` is the program
//! (it runs the processes and writes the file); this root exists so one test target runs the tests.

pub const tier = @import("tier.zig");

test {
    _ = @import("tier_test.zig");
}
