//! The library root of tools/image_push.zig, the push of the release's container image: the OCI layout of the two image
//! archives and their image index (layout.zig), and the push with its retries (push.zig). `../image_push.zig` is the command
//! line over these (it opens the files and runs the processes); this root exists so one test target runs the tests of both.

pub const layout = @import("layout.zig");
pub const push = @import("push.zig");

test {
    _ = @import("layout_test.zig");
    _ = @import("push_test.zig");
}
