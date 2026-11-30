//! The program of tests/drivers/shared_native_test.zig: opens the library whose leaf name is its one argument with dlopen
//! (the name has no slash, so the loader decides where to look: the run path of this program, nothing else when the environment
//! is empty), calls its `mopm_answer` and prints `answer <n>`. When the library cannot be opened it prints the loader's reason
//! on standard error and exits 1.

const std = @import("std");

// RTLD_NOW is 2 on glibc and on macOS; the externs are declared here so the program does not depend on a spelling of std.c.
extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern "c" fn dlerror() ?[*:0]const u8;
const rtld_now: c_int = 2;

pub fn main() u8 {
    const args = std.process.argsAlloc(std.heap.page_allocator) catch return 2;
    const err = std.io.getStdErr().writer();
    if (args.len != 2 or std.mem.indexOfScalar(u8, args[1], '/') != null) {
        err.print("usage: probe <library leaf name, no slash>\n", .{}) catch {};
        return 2;
    }
    const handle = dlopen(args[1].ptr, rtld_now) orelse {
        const why: [*:0]const u8 = dlerror() orelse "no reason given";
        err.print("dlopen {s}: {s}\n", .{ args[1], why }) catch {};
        return 1;
    };
    const sym = dlsym(handle, "mopm_answer") orelse {
        err.print("dlsym mopm_answer: not found in {s}\n", .{args[1]}) catch {};
        return 1;
    };
    const answer: *const fn () callconv(.C) c_int = @ptrCast(@alignCast(sym));
    std.io.getStdOut().writer().print("answer {d}\n", .{answer()}) catch return 2;
    return 0;
}
