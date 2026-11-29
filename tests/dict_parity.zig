//! Full-corpus parity test: verifies every single entry in assets/upstream/words.csv
//! resolves to the exact expected corrections via zypos's compiled binary dictionary.
const std = @import("std");
const zypos = @import("zypos");

const words_csv = @embedFile("words_csv");

test "100% parity across all words.csv entries" {
    const dict = zypos.dict.Dictionary.initBuiltin(.en);
    var checked: usize = 0;

    var line_it = std.mem.splitScalar(u8, words_csv, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r \t");
        if (line.len == 0) continue;

        var col_it = std.mem.splitScalar(u8, line, ',');
        const key = col_it.next() orelse continue;
        if (key.len == 0) continue;

        const corr = dict.lookup(key) orelse {
            std.debug.print("MISSING key in compiled dict: '{s}'\n", .{key});
            return error.MissingDictionaryKey;
        };

        var got_it = corr.iterator();
        var count: usize = 0;
        while (col_it.next()) |expected_raw| {
            const expected = std.mem.trim(u8, expected_raw, " \t");
            if (expected.len == 0) continue;
            const actual = got_it.next() orelse return error.CorrectionCountMismatch;
            try std.testing.expectEqualStrings(expected, actual);
            count += 1;
        }
        try std.testing.expect(got_it.next() == null);
        try std.testing.expectEqual(@as(u8, @intCast(count)), corr.count);
        checked += 1;
    }

    try std.testing.expectEqual(@as(usize, dict.main_table.num_entries), checked);
    try std.testing.expect(checked >= 95_000);
}
