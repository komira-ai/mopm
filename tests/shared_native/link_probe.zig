//! The linked program of tests/drivers/shared_native_test.zig: calls `mopm_answer` of the shared library it was linked
//! against (tests/shared_native/defs.bzl gives the library file to the link) and prints `answer <n>`. The loader finds the
//! library when the program starts, through this program's run path alone when the environment is empty; when it cannot,
//! the program never runs and the loader says why.

const std = @import("std");

extern "c" fn mopm_answer() c_int;

pub fn main() u8 {
    std.io.getStdOut().writer().print("answer {d}\n", .{mopm_answer()}) catch return 2;
    return 0;
}
