//! The account commands of the previous release (v0.0.104) as a program: `prev_mopm_account <login|logout|whoami> <flags>`
//! calls `main` of the release's src/cli/registry_cmd.zig (vendored byte for byte under tests/compat/v0.0.104/cli, see the README
//! there) as its `mopm` did, version 0.0.104. Only this file is written here.
//!
//! The release's `login` is private to its file and runs on the real network and the real standard streams, so the compat test
//! (tests/drivers/compat_v0_0_104_test.zig) runs it as this program against a registry on a loopback port and reads what it
//! printed.

const std = @import("std");
const registry_cmd = @import("registry_cmd.zig");

/// The version the release's command line reported (VERSION at the tag).
pub const version = "0.0.104";

pub fn main() u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const argv = std.process.argsAlloc(a) catch return 2;
    if (argv.len < 2) {
        std.io.getStdErr().writeAll("usage: prev_mopm_account <login|logout|whoami> [flags]\n") catch {};
        return 2;
    }
    const rest = a.alloc([]const u8, argv.len - 2) catch return 2;
    for (argv[2..], rest) |arg, *r| r.* = arg;
    return registry_cmd.main(a, argv[1], rest, version);
}
