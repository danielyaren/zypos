//! Core buffer spell-checking engine with lazy SIMD line/column computation.
const std = @import("std");
const dict = @import("../dict/lookup.zig");
const scanner = @import("../tokenize/scanner.zig");
const nfa = @import("../regex/nfa.zig");

pub const TypoMatch = struct {
    line_num: usize,
    /// 0-based byte offset within the line (matches crate-ci/typos JSON output).
    byte_offset: usize,
    /// 0-based byte offset within the full buffer.
    abs_offset: usize,
    typo: []const u8,
    corrections: dict.Corrections,
    word_case: dict.Case,
    line_text: []const u8,
};

pub const CheckOptions = struct {
    check_binary: bool = false,
    extend_identifiers: ?*const std.StringHashMap([]const u8) = null,
    ignore_re: []const nfa.Regex = &.{},
    ignore_ident_re: []const nfa.Regex = &.{},
};

/// Lazy line/column tracker: performs zero work on files without typos.
const LineTracker = struct {
    data: []const u8,
    last_offset: usize = 0,
    last_line: usize = 1,

    fn init(data: []const u8) LineTracker {
        return .{ .data = data };
    }

    const Location = struct {
        line_num: usize,
        byte_offset: usize,
        line_text: []const u8,
    };

    fn locate(self: *LineTracker, offset: usize) Location {
        if (offset > self.last_offset) {
            self.last_line += countNewlinesSimd(self.data[self.last_offset..offset]);
            self.last_offset = offset;
        }

        // Find start of current line
        var line_start = offset;
        while (line_start > 0 and self.data[line_start - 1] != '\n') : (line_start -= 1) {}

        // Find end of current line
        var line_end = offset;
        while (line_end < self.data.len and self.data[line_end] != '\n') : (line_end += 1) {}
        if (line_end > line_start and self.data[line_end - 1] == '\r') {
            line_end -= 1;
        }

        return .{
            .line_num = self.last_line,
            .byte_offset = offset - line_start,
            .line_text = self.data[line_start..line_end],
        };
    }
};

fn countNewlinesSimd(slice: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;

    if (slice.len >= 32) {
        const nl32: @Vector(32, u8) = @splat('\n');
        while (i + 32 <= slice.len) : (i += 32) {
            const v: @Vector(32, u8) = slice[i..][0..32].*;
            const mask: u32 = @bitCast(v == nl32);
            count += @popCount(mask);
        }
    }

    while (i < slice.len) : (i += 1) {
        if (slice[i] == '\n') count += 1;
    }
    return count;
}

/// Check a file's basename for spelling mistakes (emits matches with line_num = 0).
pub fn checkFilename(
    alloc: std.mem.Allocator,
    path: []const u8,
    dictionary: *const dict.Dictionary,
    options: CheckOptions,
    out_matches: *std.ArrayList(TypoMatch),
) !void {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const basename = if (slash) |idx| path[idx + 1 ..] else path;
    if (basename.len < 2) return;

    var id_it = scanner.IdentifierIterator.init(basename);
    while (id_it.next()) |ident| {
        if (options.extend_identifiers) |ext_ids| {
            if (ext_ids.get(ident.slice)) |replacement| {
                if (!std.mem.eql(u8, replacement, ident.slice)) {
                    try out_matches.append(alloc, .{
                        .line_num = 0,
                        .byte_offset = ident.offset,
                        .abs_offset = ident.offset,
                        .typo = ident.slice,
                        .corrections = .{ .packed_values = replacement, .count = 1 },
                        .word_case = .lower,
                        .line_text = basename,
                    });
                }
                continue;
            }
        }

        var word_it = scanner.WordSplitter.init(ident);
        while (word_it.next()) |word| {
            if (word.slice.len < 2) continue;
            const first = word.slice[0];
            if (first >= '0' and first <= '9') continue;

            if (dictionary.lookup(word.slice)) |corr| {
                try out_matches.append(alloc, .{
                    .line_num = 0,
                    .byte_offset = word.offset,
                    .abs_offset = word.offset,
                    .typo = word.slice,
                    .corrections = corr,
                    .word_case = dict.Case.detectAscii(word.slice),
                    .line_text = basename,
                });
            }
        }
    }
}

fn isInSpans(spans: []const nfa.Span, offset: usize) bool {
    for (spans) |s| {
        if (offset >= s.start and offset < s.end) return true;
    }
    return false;
}

/// Check a single file/stdin buffer and append all typo matches into `out_matches`.
pub fn checkBuffer(
    alloc: std.mem.Allocator,
    data: []const u8,
    dictionary: *const dict.Dictionary,
    options: CheckOptions,
    out_matches: *std.ArrayList(TypoMatch),
) !void {
    if (data.len == 0) return;
    if (!options.check_binary and scanner.isBinary(data)) return;

    // Zero cost when no extend-ignore-re patterns are configured
    var ignored_spans: std.ArrayList(nfa.Span) = .empty;
    defer ignored_spans.deinit(alloc);
    if (options.ignore_re.len > 0) {
        for (options.ignore_re) |*re| {
            try re.findAll(alloc, data, &ignored_spans);
        }
    }

    var lines = LineTracker.init(data);
    var id_it = scanner.IdentifierIterator.init(data);

    while (id_it.next()) |ident| {
        if (ignored_spans.items.len > 0 and isInSpans(ignored_spans.items, ident.offset)) {
            continue;
        }

        // Check identifier-level regex ignores if configured
        if (options.ignore_ident_re.len > 0) {
            var skip_ident = false;
            for (options.ignore_ident_re) |*re| {
                if (re.isMatch(ident.slice)) {
                    skip_ident = true;
                    break;
                }
            }
            if (skip_ident) continue;
        }

        // Check identifier-level override before splitting
        if (options.extend_identifiers) |ext_ids| {
            if (ext_ids.get(ident.slice)) |replacement| {
                if (!std.mem.eql(u8, replacement, ident.slice)) {
                    const loc = lines.locate(ident.offset);
                    try out_matches.append(alloc, .{
                        .line_num = loc.line_num,
                        .byte_offset = loc.byte_offset,
                        .abs_offset = ident.offset,
                        .typo = ident.slice,
                        .corrections = .{ .packed_values = replacement, .count = 1 },
                        .word_case = .lower,
                        .line_text = loc.line_text,
                    });
                }
                continue;
            }
        }

        var word_it = scanner.WordSplitter.init(ident);
        while (word_it.next()) |word| {
            // Skip single-byte tokens and pure numeric runs
            if (word.slice.len < 2) continue;
            const first = word.slice[0];
            if (first >= '0' and first <= '9') continue;

            const corr_opt = if (word.is_lower_ascii)
                dictionary.lookupLower(word.slice)
            else
                dictionary.lookup(word.slice);

            if (corr_opt) |corr| {
                const loc = lines.locate(word.offset);
                try out_matches.append(alloc, .{
                    .line_num = loc.line_num,
                    .byte_offset = loc.byte_offset,
                    .abs_offset = word.offset,
                    .typo = word.slice,
                    .corrections = corr,
                    .word_case = if (word.is_lower_ascii) .lower else dict.Case.detectAscii(word.slice),
                    .line_text = loc.line_text,
                });
            }
        }
    }
}

test "checkBuffer finds typos with accurate line and byte_offset" {
    const gpa = std.testing.allocator;
    const dictionary = dict.Dictionary.initBuiltin(.en);

    const sample =
        \\const ok = "hello world";
        \\const camelCaseTeh = 1;
        \\const HTTPServerTeh = 0xdeadbeef;
        \\// https://teh.example.com/teh teh@example.com
        \\const SCREAMING_TEH = "\nteh";
        \\
    ;

    var matches: std.ArrayList(TypoMatch) = .empty;
    defer matches.deinit(gpa);

    try checkBuffer(gpa, sample, &dictionary, .{}, &matches);

    try std.testing.expectEqual(@as(usize, 3), matches.items.len);

    // Line 2: camelCaseTeh -> Teh at byte_offset 15
    try std.testing.expectEqual(@as(usize, 2), matches.items[0].line_num);
    try std.testing.expectEqual(@as(usize, 15), matches.items[0].byte_offset);
    try std.testing.expectEqualStrings("Teh", matches.items[0].typo);
    try std.testing.expectEqual(dict.Case.title, matches.items[0].word_case);

    // Line 3: HTTPServerTeh -> Teh at byte_offset 16
    try std.testing.expectEqual(@as(usize, 3), matches.items[1].line_num);
    try std.testing.expectEqual(@as(usize, 16), matches.items[1].byte_offset);
    try std.testing.expectEqualStrings("Teh", matches.items[1].typo);

    // Line 5: SCREAMING_TEH -> TEH at byte_offset 16
    try std.testing.expectEqual(@as(usize, 5), matches.items[2].line_num);
    try std.testing.expectEqual(@as(usize, 16), matches.items[2].byte_offset);
    try std.testing.expectEqualStrings("TEH", matches.items[2].typo);
    try std.testing.expectEqual(dict.Case.upper, matches.items[2].word_case);
}

test "fuzz checkBuffer never crashes on arbitrary bytes" {
    try std.testing.fuzz({}, fuzzCheckBuffer, .{});
}

fn fuzzCheckBuffer(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    const dictionary = dict.Dictionary.initBuiltin(.en);
    var buf: [256]u8 = undefined;
    const len: usize = smith.valueRangeAtMost(u32, 0, @intCast(buf.len));
    smith.bytes(buf[0..len]);

    var matches: std.ArrayList(TypoMatch) = .empty;
    defer matches.deinit(gpa);
    try checkBuffer(gpa, buf[0..len], &dictionary, .{ .check_binary = true }, &matches);
}
