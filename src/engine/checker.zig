const std = @import("std");
const dict = @import("../dict/lookup.zig");
const scanner = @import("../tokenize/scanner.zig");
const nfa = @import("../regex/nfa.zig");

pub const TypoMatch = struct {
    /// 1-based line number; 0 indicates a filename match.
    line_num: usize,
    /// 0-based byte offset within the line (or within the basename when `line_num == 0`).
    byte_offset: usize,
    abs_offset: usize,
    typo: []const u8,
    corrections: dict.Corrections,
    word_case: dict.Case,
    line_text: []const u8,
};

pub const CheckOptions = struct {
    check_binary: bool = false,
    need_line_text: bool = true,
    extend_identifiers: ?*const std.StringHashMap([]const u8) = null,
    ignore_re: []const nfa.Regex = &.{},
    ignore_ident_re: []const nfa.Regex = &.{},
};

const LineTracker = struct {
    data: []const u8,
    last_offset: usize = 0,
    last_line: usize = 1,
    last_line_start: usize = 0,

    fn init(data: []const u8) LineTracker {
        return .{ .data = data };
    }

    const Location = struct {
        line_num: usize,
        byte_offset: usize,
        line_text: []const u8,
    };

    fn locate(self: *LineTracker, offset: usize, need_line_text: bool) Location {
        if (offset > self.last_offset) {
            const nl = countNewlinesSimd(self.data[self.last_offset..offset]);
            if (nl > 0) {
                self.last_line += nl;
                var ls = offset;
                while (ls > 0 and self.data[ls - 1] != '\n') : (ls -= 1) {}
                self.last_line_start = ls;
            }
            self.last_offset = offset;
        } else if (offset < self.last_offset) {
            var ls = offset;
            while (ls > 0 and self.data[ls - 1] != '\n') : (ls -= 1) {}
            self.last_line_start = ls;
        }

        const line_start = self.last_line_start;
        var line_text: []const u8 = "";
        if (need_line_text) {
            var line_end = offset;
            while (line_end < self.data.len and self.data[line_end] != '\n') : (line_end += 1) {}
            if (line_end > line_start and self.data[line_end - 1] == '\r') {
                line_end -= 1;
            }
            line_text = self.data[line_start..line_end];
        }

        return .{
            .line_num = self.last_line,
            .byte_offset = offset - line_start,
            .line_text = line_text,
        };
    }
};

pub fn countNewlinesSimd(slice: []const u8) usize {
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

pub fn checkBuffer(
    alloc: std.mem.Allocator,
    data: []const u8,
    dictionary: *const dict.Dictionary,
    options: CheckOptions,
    out_matches: *std.ArrayList(TypoMatch),
) !void {
    if (data.len == 0) return;
    if (!options.check_binary and scanner.isBinary(data)) return;

    const is_fast = options.ignore_re.len == 0 and
        options.ignore_ident_re.len == 0 and
        options.extend_identifiers == null and
        dictionary.extend_words == null and
        dictionary.locale == .en;

    if (is_fast) {
        try checkBufferImpl(true, alloc, data, dictionary, options, out_matches);
    } else {
        try checkBufferImpl(false, alloc, data, dictionary, options, out_matches);
    }
}

fn checkBufferImpl(
    comptime fast_mode: bool,
    alloc: std.mem.Allocator,
    data: []const u8,
    dictionary: *const dict.Dictionary,
    options: CheckOptions,
    out_matches: *std.ArrayList(TypoMatch),
) !void {
    var ignored_spans: std.ArrayList(nfa.Span) = .empty;
    defer if (!fast_mode) ignored_spans.deinit(alloc);

    if (!fast_mode and options.ignore_re.len > 0) {
        for (options.ignore_re) |*re| {
            try re.findAll(alloc, data, &ignored_spans);
        }
        if (options.ignore_re.len > 1 and ignored_spans.items.len > 1) {
            std.mem.sort(nfa.Span, ignored_spans.items, {}, struct {
                fn lessThan(_: void, a: nfa.Span, b: nfa.Span) bool {
                    return a.start < b.start;
                }
            }.lessThan);
        }
    }

    const main_table = if (fast_mode) dictionary.main_table else undefined;
    var span_idx: usize = 0;
    var lines = LineTracker.init(data);
    var id_it = scanner.IdentifierIterator.init(data);

    while (id_it.next()) |ident| {
        if (!fast_mode) {
            if (ignored_spans.items.len > 0) {
                const spans = ignored_spans.items;
                while (span_idx < spans.len and spans[span_idx].end <= ident.offset) : (span_idx += 1) {}
                if (span_idx < spans.len and ident.offset >= spans[span_idx].start) {
                    continue;
                }
            }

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

            if (options.extend_identifiers) |ext_ids| {
                if (ext_ids.get(ident.slice)) |replacement| {
                    if (!std.mem.eql(u8, replacement, ident.slice)) {
                        const loc = lines.locate(ident.offset, options.need_line_text);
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
        }

        if (ident.is_lower_ascii) {
            if (ident.slice.len < 2) continue;
            const corr_opt = if (fast_mode)
                main_table.getLower(ident.slice)
            else
                dictionary.lookupLower(ident.slice);
            if (corr_opt) |corr| {
                const loc = lines.locate(ident.offset, options.need_line_text);
                try out_matches.append(alloc, .{
                    .line_num = loc.line_num,
                    .byte_offset = loc.byte_offset,
                    .abs_offset = ident.offset,
                    .typo = ident.slice,
                    .corrections = corr,
                    .word_case = .lower,
                    .line_text = loc.line_text,
                });
            }
            continue;
        }

        var word_it = scanner.WordSplitter.init(ident);
        while (word_it.next()) |word| {
            if (word.slice.len < 2) continue;
            const first = word.slice[0];
            if (first >= '0' and first <= '9') continue;

            const corr_opt = if (fast_mode)
                (if (word.is_lower_ascii) main_table.getLower(word.slice) else main_table.getFoldCase(word.slice))
            else
                (if (word.is_lower_ascii) dictionary.lookupLower(word.slice) else dictionary.lookup(word.slice));

            if (corr_opt) |corr| {
                const loc = lines.locate(word.offset, options.need_line_text);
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

    try std.testing.expectEqual(@as(usize, 2), matches.items[0].line_num);
    try std.testing.expectEqual(@as(usize, 15), matches.items[0].byte_offset);
    try std.testing.expectEqualStrings("Teh", matches.items[0].typo);
    try std.testing.expectEqual(dict.Case.title, matches.items[0].word_case);

    try std.testing.expectEqual(@as(usize, 3), matches.items[1].line_num);
    try std.testing.expectEqual(@as(usize, 16), matches.items[1].byte_offset);
    try std.testing.expectEqualStrings("Teh", matches.items[1].typo);

    try std.testing.expectEqual(@as(usize, 5), matches.items[2].line_num);
    try std.testing.expectEqual(@as(usize, 16), matches.items[2].byte_offset);
    try std.testing.expectEqualStrings("TEH", matches.items[2].typo);
    try std.testing.expectEqual(dict.Case.upper, matches.items[2].word_case);
}

test "checkBuffer fast_mode matches general_mode across 64-byte boundaries and edge cases" {
    const gpa = std.testing.allocator;
    const dictionary = dict.Dictionary.initBuiltin(.en);

    // Pad prefixes so tokens cross offset 64, UUID starts at offset 56, etc.
    const pad56 = "                                                        ";
    const sample = pad56 ++
        "550e8400-e29b-41d4-a716-446655440000 " ++
        "supercalifragilistic_teh_mispelling " ++
        "https://teh.example.com/teh teh@example.com " ++
        "\\nteh \\\\nteh 0xdeadbeef01234567 aaaaaaaaaaaaaaaa " ++
        "camelCaseTeh HTTPServerTeh clockw\xc3\xadse_TEH";

    var fast_matches: std.ArrayList(TypoMatch) = .empty;
    defer fast_matches.deinit(gpa);
    var gen_matches: std.ArrayList(TypoMatch) = .empty;
    defer gen_matches.deinit(gpa);

    try checkBufferImpl(true, gpa, sample, &dictionary, .{}, &fast_matches);
    try checkBufferImpl(false, gpa, sample, &dictionary, .{}, &gen_matches);

    try std.testing.expectEqual(gen_matches.items.len, fast_matches.items.len);
    for (gen_matches.items, fast_matches.items) |g, f| {
        try std.testing.expectEqual(g.line_num, f.line_num);
        try std.testing.expectEqual(g.byte_offset, f.byte_offset);
        try std.testing.expectEqual(g.abs_offset, f.abs_offset);
        try std.testing.expectEqualStrings(g.typo, f.typo);
        try std.testing.expectEqual(g.word_case, f.word_case);
        try std.testing.expectEqualStrings(g.corrections.packed_values, f.corrections.packed_values);
        try std.testing.expectEqualStrings(g.line_text, f.line_text);
    }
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
