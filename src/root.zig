//! zypos core library: high-performance source-code spell checker.
const std = @import("std");

pub const dict = @import("dict/lookup.zig");
pub const scanner = @import("tokenize/scanner.zig");
pub const checker = @import("engine/checker.zig");
pub const fixer = @import("engine/fixer.zig");
pub const output = @import("output/format.zig");
pub const ignore = @import("fs/ignore.zig");
pub const walker = @import("fs/walker.zig");
pub const regex = @import("regex/nfa.zig");
pub const config = @import("config/config.zig");

pub const Locale = dict.Locale;
pub const Format = output.Format;

pub const version = "0.1.0";

/// Process exit codes matching crate-ci/typos conventions.
pub const ExitCode = enum(u8) {
    clean = 0,
    err = 1,
    typos_found = 2,
};

test {
    std.testing.refAllDecls(@This());
}

test "exit code values match typos" {
    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(ExitCode.clean));
    try std.testing.expectEqual(@as(u8, 1), @intFromEnum(ExitCode.err));
    try std.testing.expectEqual(@as(u8, 2), @intFromEnum(ExitCode.typos_found));
}
