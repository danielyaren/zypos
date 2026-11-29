const std = @import("std");
const Io = std.Io;
const dict = @import("../dict/lookup.zig");
const checker = @import("../engine/checker.zig");

pub const Format = enum {
    long,
    brief,
    json,
    silent,

    pub fn fromString(s: []const u8) ?Format {
        if (std.mem.eql(u8, s, "long")) return .long;
        if (std.mem.eql(u8, s, "brief")) return .brief;
        if (std.mem.eql(u8, s, "json")) return .json;
        if (std.mem.eql(u8, s, "silent")) return .silent;
        return null;
    }
};

pub fn writeMatch(
    writer: *Io.Writer,
    fmt: Format,
    path: []const u8,
    m: checker.TypoMatch,
) Io.Writer.Error!void {
    switch (fmt) {
        .silent => return,
        .json => try writeJson(writer, path, m),
        .brief => try writeBrief(writer, path, m),
        .long => try writeLong(writer, path, m),
    }
}

fn writeJsonString(writer: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try writer.writeByte('"');
    var run_start: usize = 0;
    for (s, 0..) |c, i| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => null,
            else => continue,
        };
        if (i > run_start) try writer.writeAll(s[run_start..i]);
        if (esc) |e| {
            try writer.writeAll(e);
        } else {
            try writer.print("\\u{x:0>4}", .{c});
        }
        run_start = i + 1;
    }
    if (run_start < s.len) try writer.writeAll(s[run_start..]);
    try writer.writeByte('"');
}

fn writeJson(writer: *Io.Writer, path: []const u8, m: checker.TypoMatch) Io.Writer.Error!void {
    var case_buf: [128]u8 = undefined;

    try writer.writeAll("{\"type\":\"typo\",\"path\":");
    try writeJsonString(writer, path);
    if (m.line_num > 0) {
        try writer.print(",\"line_num\":{d},\"byte_offset\":{d},\"typo\":", .{ m.line_num, m.byte_offset });
    } else {
        try writer.print(",\"byte_offset\":{d},\"typo\":", .{m.byte_offset});
    }
    try writeJsonString(writer, m.typo);
    try writer.writeAll(",\"corrections\":[");

    var it = m.corrections.iterator();
    var idx: usize = 0;
    while (it.next()) |raw_corr| : (idx += 1) {
        if (idx > 0) try writer.writeByte(',');
        const formatted = dict.applyCase(raw_corr, m.word_case, &case_buf);
        try writeJsonString(writer, formatted);
    }

    try writer.writeAll("]}\n");
}

fn writeCorrectionsHuman(writer: *Io.Writer, m: checker.TypoMatch) Io.Writer.Error!void {
    var case_buf: [128]u8 = undefined;
    var it = m.corrections.iterator();
    var idx: usize = 0;
    while (it.next()) |raw_corr| : (idx += 1) {
        if (idx > 0) {
            if (idx + 1 == m.corrections.count) {
                try writer.writeAll(", or ");
            } else {
                try writer.writeAll(", ");
            }
        }
        const formatted = dict.applyCase(raw_corr, m.word_case, &case_buf);
        try writer.print("`{s}`", .{formatted});
    }
}

fn writeBrief(writer: *Io.Writer, path: []const u8, m: checker.TypoMatch) Io.Writer.Error!void {
    if (m.line_num > 0) {
        try writer.print("{s}:{d}:{d}: `{s}` should be ", .{
            path,
            m.line_num,
            m.byte_offset + 1,
            m.typo,
        });
    } else {
        try writer.print("{s}: `{s}` should be ", .{ path, m.typo });
    }
    try writeCorrectionsHuman(writer, m);
    try writer.writeByte('\n');
}

fn writeLong(writer: *Io.Writer, path: []const u8, m: checker.TypoMatch) Io.Writer.Error!void {
    try writer.print("error: `{s}` should be ", .{m.typo});
    try writeCorrectionsHuman(writer, m);
    if (m.line_num == 0) {
        try writer.print("\n  --> {s}\n", .{path});
        return;
    }
    try writer.print("\n  --> {s}:{d}:{d}\n", .{ path, m.line_num, m.byte_offset + 1 });

    var num_buf: [24]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{m.line_num}) catch "0";
    const pad = num_str.len;

    try writer.splatByteAll(' ', pad);
    try writer.writeAll(" |\n");
    try writer.print("{s} | {s}\n", .{ num_str, m.line_text });
    try writer.splatByteAll(' ', pad);
    try writer.writeAll(" | ");
    try writer.splatByteAll(' ', m.byte_offset);
    try writer.splatByteAll('^', m.typo.len);
    try writer.writeByte('\n');
    try writer.splatByteAll(' ', pad);
    try writer.writeAll(" |\n");
}

test "json formatter matches typos schema" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);

    const m = checker.TypoMatch{
        .line_num = 1,
        .byte_offset = 9,
        .abs_offset = 9,
        .typo = "Teh",
        .corrections = .{ .packed_values = "the", .count = 1 },
        .word_case = .title,
        .line_text = "camelCaseTeh",
    };

    try writeMatch(&w, .json, "-", m);
    try std.testing.expectEqualStrings(
        "{\"type\":\"typo\",\"path\":\"-\",\"line_num\":1,\"byte_offset\":9,\"typo\":\"Teh\",\"corrections\":[\"The\"]}\n",
        w.buffered(),
    );
}
