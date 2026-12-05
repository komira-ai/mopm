"""reach: three reads of the define REACH_X in a library that is precompiled to a `.mojoc` with no define.

A program that imports the `.mojoc` is built with `-D REACH_X=<value>`. Which of the three reads see that value is what
tests/drivers/define_reach_test.zig checks (docs/design/build-settings.md, section 2).
"""

from std.sys.defines import get_defined_string, is_defined

# A module-level read.
comptime MODULE_READ = get_defined_string["REACH_X", "unset"]()


def body_read() -> String:
    """The define, read in a function body; `unset` without it."""
    return String(get_defined_string["REACH_X", "unset"]())


def module_read() -> String:
    """The module-level read."""
    return String(MODULE_READ)


def generic_read[T: AnyType]() -> String:
    """The define, read in a generic function that refuses a build without it and any value but `a` or `b`."""
    comptime assert is_defined["REACH_X"](), "generic_read() needs the define REACH_X: build the program with -D REACH_X=a or -D REACH_X=b"
    # The default is never used when the assert holds. Without it, a build with no define fails in
    # get_defined_string with Mojo's own message, and the assert's message above is not shown.
    comptime value = get_defined_string["REACH_X", ""]()
    comptime if value == "a":
        return "generic: a"
    elif value == "b":
        return "generic: b"
    else:
        comptime assert False, "unknown REACH_X: the program may set a or b"
        return "unreachable"
