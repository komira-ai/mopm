//! The library root of tools/image_push.zig, the push of the release's container image: the OCI layout of the two image
//! archives and their image index (layout.zig), the push with its retries (push.zig), and the command over both (cmd.zig).
//! `../image_push.zig` is the program (it runs the processes, waits, and reads GH_TOKEN); this root exists so one test
//! target runs the tests of all of them.

pub const layout = @import("layout.zig");
pub const push = @import("push.zig");
pub const cmd = @import("cmd.zig");

test {
    _ = @import("cmd_test.zig");
    _ = @import("layout_test.zig");
    _ = @import("push_test.zig");
}
