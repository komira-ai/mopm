//! The shared library of tests/drivers/shared_native_test.zig: one exported function, which only this library computes, so a
//! program that prints its result has loaded this file's build and no other.

export fn mopm_answer() c_int {
    return 4242;
}
