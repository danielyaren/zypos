//! Unambiguous auto-fix writer (`-w`/`--write-changes`) and unified diff generator (`--diff`).
const std = @import("std");
const Io = std.Io;
const dict = @import("../dict/lookup.zig");
const checker = @import("checker.zig");

pub const FixResult = struct {
    fixed: []u8,
    num_fixed: usize,
    num_skipped_ambiguous: usize,
};

/// Apply all unambiguous content fixes (corrections.count == 1) in a single O(N) pass.
/// Caller owns `result.fixed`.
pub fn applyFixes(
    alloc: std.mem.Allocator,
    original: []const u8,
    matches: []const checker.TypoMatch,
) !FixResult {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(alloc, original.len + 64);

    var cursor: usize = 0;
    var num_fixed: usize = 0;
    var num_ambiguous: usize = 0;
    var case_buf: [128]u8 = undefined;

    for (matches) |m| {
        // Skip filename matches (line_num == 0)
        if (m.line_num == 0) continue;

        const single_corr = m.corrections.single() orelse {
            num_ambiguous += 1;
            continue;
        };

        if (m.abs_offset < cursor or m.abs_offset + m.typo.len > original.len) continue;

        try out.appendSlice(alloc, original[cursor..m.abs_offset]);
        const formatted = dict.applyCase(single_corr, m.word_case, &case_buf);
        try out.appendSlice(alloc, formatted);
        cursor = m.abs_offset + m.typo.len;
        num_fixed += 1;
    }

    try out.appendSlice(alloc, original[cursor..]);
    return .{
        .fixed = try out.toOwnedSlice(alloc),
        .num_fixed = num_fixed,
        .num_skipped_ambiguous = num_ambiguous,
    };
}

/// Write a unified diff for all unambiguous content fixes in `matches`.
pub fn writeUnifiedDiff(
    writer: *Io.Writer,
    path: []const u8,
    matches: []const checker.TypoMatch,
) Io.Writer.Error!void {
    // Check if there is at least one unambiguous content fix
    var has_fix = false;
    for (matches) |m| {
        if (m.line_num > 0 and m.corrections.single() != null) {
            has_fix = true;
            break;
        }
    }
    if (!has_fix) return;

    try writer.print("--- {s}\n+++ {s}\n", .{ path, path });

    var case_buf: [128]u8 = undefined;
    var i: usize = 0;
    while (i < matches.len) {
        const first = matches[i];
        if (first.line_num == 0 or first.corrections.single() == null) {
            i += 1;
            continue;
        }

        // Group all unambiguous fixes on the same line
        const line_num = first.line_num;
        const line_text = first.line_text;
        var j = i + 1;
        while (j < matches.len and matches[j].line_num == line_num) : (j += 1) {}

        try writer.print("@@ -{d},1 +{d},1 @@\n", .{ line_num, line_num });
        try writer.print("-{s}\n+", .{line_text});

        var col: usize = 0;
        for (matches[i..j]) |m| {
            const single_corr = m.corrections.single() orelse continue;
            if (m.byte_offset < col or m.byte_offset + m.typo.len > line_text.len) continue;
            try writer.writeAll(line_text[col..m.byte_offset]);
            const formatted = dict.applyCase(single_corr, m.word_case, &case_buf);
            try writer.writeAll(formatted);
            col = m.byte_offset + m.typo.len;
        }
        try writer.writeAll(line_text[col..]);
        try writer.writeByte('\n');

        i = j;
    }
}

test "applyFixes rewrites unambiguous typos and preserves case" {
    const gpa = std.testing.allocator;
    const dictionary = dict.Dictionary.initBuiltin(.en);

    const src = "const camelCaseTeh = \"aache\"; // TEH\n";
    var matches: std.ArrayList(checker.TypoMatch) = .empty;
    defer matches.deinit(gpa);

    try checker.checkBuffer(gpa, src, &dictionary, .{}, &matches);
    const res = try applyFixes(gpa, src, matches.items);
    defer gpa.free(res.fixed);

    try std.testing.expectEqual(@as(usize, 2), res.num_fixed);
    try std.testing.expectEqual(@as(usize, 1), res.num_skipped_ambiguous);
    try std.testing.expectEqualStrings("const camelCaseThe = \"aache\"; // THE\n", res.fixed);
}
