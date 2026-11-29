const std = @import("std");

pub const Token = struct {
    slice: []const u8,
    offset: usize,
    /// True when every byte is guaranteed lowercase ASCII `[a-z]`.
    is_lower_ascii: bool = false,
};

pub fn isBinary(data: []const u8) bool {
    const check_len = @min(data.len, 8192);
    const slice = data[0..check_len];
    var i: usize = 0;

    if (check_len >= 32) {
        const zero32: @Vector(32, u8) = @splat(0);
        while (i + 32 <= check_len) : (i += 32) {
            const v: @Vector(32, u8) = slice[i..][0..32].*;
            const mask: u32 = @bitCast(v == zero32);
            if (mask != 0) return true;
        }
    }

    while (i < check_len) : (i += 1) {
        if (slice[i] == 0) return true;
    }
    return false;
}

const Class = struct {
    const none: u8 = 0;
    const lower: u8 = 1;
    const upper: u8 = 2;
    const digit: u8 = 4;
    const under: u8 = 8;
    const hex_extra: u8 = 16;
    const non_ascii: u8 = 32;

    const ident_mask: u8 = lower | upper | digit | under;
    const alpha_mask: u8 = lower | upper;
    const hex_mask: u8 = digit | hex_extra;
};

const byte_class: [256]u8 = blk: {
    var table: [256]u8 = @splat(Class.none);
    for ('a'..'z' + 1) |c| {
        table[c] = Class.lower | (if (c <= 'f') Class.hex_extra else 0);
    }
    for ('A'..'Z' + 1) |c| {
        table[c] = Class.upper | (if (c <= 'F') Class.hex_extra else 0);
    }
    for ('0'..'9' + 1) |c| {
        table[c] = Class.digit;
    }
    table['_'] = Class.under;
    for (128..256) |c| {
        table[c] = Class.non_ascii;
    }
    break :blk table;
};

pub inline fn isAsciiIdent(b: u8) bool {
    return (byte_class[b] & Class.ident_mask) != 0;
}

pub inline fn isAsciiAlpha(b: u8) bool {
    return (byte_class[b] & Class.alpha_mask) != 0;
}

pub inline fn isAsciiHex(b: u8) bool {
    return (byte_class[b] & Class.hex_mask) != 0;
}

inline fn isIdentByte(b: u8) bool {
    return (byte_class[b] & (Class.ident_mask | Class.non_ascii)) != 0;
}

const ChunkMasks = struct {
    ident: u64,
    lower: u64,
};

inline fn computeChunkMasks(ptr: [*]const u8) ChunkMasks {
    const v: @Vector(64, u8) = ptr[0..64].*;
    const is_lower = (v -% @as(@Vector(64, u8), @splat('a'))) <= @as(@Vector(64, u8), @splat('z' - 'a'));
    const is_upper = (v -% @as(@Vector(64, u8), @splat('A'))) <= @as(@Vector(64, u8), @splat('Z' - 'A'));
    const is_digit = (v -% @as(@Vector(64, u8), @splat('0'))) <= @as(@Vector(64, u8), @splat('9' - '0'));
    const is_under = v == @as(@Vector(64, u8), @splat('_'));
    const is_non_ascii = @as(@Vector(64, i8), @bitCast(v)) < @as(@Vector(64, i8), @splat(0));
    return .{
        .ident = @bitCast(is_lower | is_upper | is_digit | is_under | is_non_ascii),
        .lower = @bitCast(is_lower),
    };
}

noinline fn isUuidAt(data: []const u8, pos: usize) bool {
    if (pos + 36 > data.len) return false;
    const s = data[pos..][0..36];
    if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return false;
    for (s, 0..) |c, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) continue;
        if (!isAsciiHex(c)) return false;
    }
    if (pos + 36 < data.len and isIdentByte(data[pos + 36])) return false;
    return true;
}

noinline fn isHexToken(tok: []const u8) bool {
    if (tok.len >= 3 and tok[0] == '0' and (tok[1] == 'x' or tok[1] == 'X')) {
        for (tok[2..]) |c| {
            if (!isAsciiHex(c) and c != '_') return false;
        }
        return true;
    }
    if (tok.len >= 8) {
        var has_digit = false;
        var all_hex = true;
        for (tok) |c| {
            if (c >= '0' and c <= '9') {
                has_digit = true;
            } else if (!isAsciiHex(c)) {
                all_hex = false;
                break;
            }
        }
        if (all_hex and (has_digit or tok.len >= 16)) return true;
    }
    return false;
}

inline fn isUrlDelim(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', '"', '\'', '(', ')', '<', '>', '[', ']', '{', '}', '`', ',', ';' => true,
        else => false,
    };
}

inline fn isEmailDomainChar(c: u8) bool {
    return isAsciiIdent(c) or c == '.' or c == '-';
}

pub const IdentifierIterator = struct {
    data: []const u8,
    pos: usize = 0,
    chunk_base: usize = 0,
    rem_ident: u64 = 0,
    chunk_lower: u64 = 0,

    pub fn init(data: []const u8) IdentifierIterator {
        return .{ .data = data };
    }

    inline fn finishToken(
        self: *IdentifierIterator,
        data: []const u8,
        start: usize,
        end: usize,
        is_all_lower: bool,
    ) ?Token {
        const len = end - start;
        if (end < data.len) {
            const delim = data[end];
            if (delim == '-' and len == 8 and isUuidAt(data, start)) {
                self.pos = start + 36;
                self.rem_ident = 0;
                return null;
            }
            if (delim == ':' and end + 3 <= data.len and data[end + 1] == '/' and data[end + 2] == '/') {
                var u = end + 3;
                while (u < data.len and !isUrlDelim(data[u])) : (u += 1) {}
                self.pos = u;
                self.rem_ident = 0;
                return null;
            }
            if (delim == '@' and end + 1 < data.len and isAsciiAlpha(data[end + 1])) {
                var e = end + 1;
                var has_dot = false;
                while (e < data.len and isEmailDomainChar(data[e])) : (e += 1) {
                    if (data[e] == '.') has_dot = true;
                }
                if (has_dot) {
                    self.pos = e;
                    self.rem_ident = 0;
                    return null;
                }
            }
        }

        const slice = data[start..end];

        // Odd number of preceding backslashes indicates a C-escape prefix (e.g. `\nteh`, not `\\nteh`).
        if (start > 0 and data[start - 1] == '\\') {
            var bs_count: usize = 0;
            var p = start;
            while (p > 0 and data[p - 1] == '\\') {
                bs_count += 1;
                p -= 1;
            }
            if ((bs_count & 1) == 1) {
                if (switch (slice[0]) {
                    'n', 'r', 't', 'a', 'b', 'f', 'v', 'x', 'u', 'U', '0' => true,
                    else => false,
                }) {
                    return null;
                }
            }
        }

        if (is_all_lower) {
            if (len >= 16 and isHexToken(slice)) {
                return null;
            }
        } else {
            if ((slice[0] == '0' and len >= 3) or (len >= 8 and isAsciiHex(slice[0]))) {
                if (isHexToken(slice)) {
                    return null;
                }
            }
        }

        return .{
            .slice = slice,
            .offset = start,
            .is_lower_ascii = is_all_lower,
        };
    }

    pub inline fn next(self: *IdentifierIterator) ?Token {
        const data = self.data;
        while (true) {
            if (self.rem_ident != 0) {
                const rel_start: u6 = @intCast(@ctz(self.rem_ident));
                const shifted = self.rem_ident >> rel_start;
                const len: usize = @ctz(~shifted);
                const start = self.chunk_base + rel_start;
                const rel_end = @as(usize, rel_start) + len;

                if (rel_end < 64) {
                    const end = self.chunk_base + rel_end;
                    self.rem_ident &= ~((@as(u64, 1) << @intCast(rel_end)) - 1);
                    const tok_mask = (@as(u64, 1) << @intCast(len)) - 1;
                    const is_all_lower = ((self.chunk_lower >> rel_start) & tok_mask) == tok_mask;
                    if (self.finishToken(data, start, end, is_all_lower)) |tok| {
                        return tok;
                    }
                    continue;
                }

                // Token reaches byte 64 of the chunk: extend past chunk_base + 64.
                self.rem_ident = 0;
                var is_all_lower = ((self.chunk_lower >> rel_start) & shifted) == shifted;
                var end = self.chunk_base + 64;
                while (end < data.len) : (end += 1) {
                    const b = data[end];
                    if (!isIdentByte(b)) break;
                    if (b < 'a' or b > 'z') is_all_lower = false;
                }
                self.pos = end;
                if (self.finishToken(data, start, end, is_all_lower)) |tok| {
                    return tok;
                }
                continue;
            }

            while (self.pos + 64 <= data.len) {
                const m = computeChunkMasks(data.ptr + self.pos);
                if (m.ident != 0) {
                    self.chunk_base = self.pos;
                    self.rem_ident = m.ident;
                    self.chunk_lower = m.lower;
                    self.pos += 64;
                    break;
                }
                self.pos += 64;
            }
            if (self.rem_ident != 0) continue;

            // Tail (< 64 bytes remaining)
            while (self.pos < data.len and !isIdentByte(data[self.pos])) : (self.pos += 1) {}
            if (self.pos >= data.len) return null;

            const start = self.pos;
            var end = start;
            var is_all_lower = true;
            while (end < data.len) : (end += 1) {
                const b = data[end];
                if (!isIdentByte(b)) break;
                if (b < 'a' or b > 'z') is_all_lower = false;
            }
            self.pos = end;
            if (self.finishToken(data, start, end, is_all_lower)) |tok| {
                return tok;
            }
        }
    }
};

pub const WordSplitter = struct {
    ident: []const u8,
    base_offset: usize,
    pos: usize = 0,

    pub fn init(tok: Token) WordSplitter {
        return .{
            .ident = tok.slice,
            .base_offset = tok.offset,
            .pos = 0,
        };
    }

    pub inline fn next(self: *WordSplitter) ?Token {
        const s = self.ident;
        while (self.pos < s.len and s[self.pos] == '_') : (self.pos += 1) {}
        if (self.pos >= s.len) return null;

        const start = self.pos;
        const first = s[start];

        if (first >= '0' and first <= '9') {
            self.pos += 1;
            while (self.pos < s.len and s[self.pos] >= '0' and s[self.pos] <= '9') : (self.pos += 1) {}
            return .{ .slice = s[start..self.pos], .offset = self.base_offset + start };
        }

        if (first >= 'A' and first <= 'Z') {
            self.pos += 1;
            if (self.pos < s.len and s[self.pos] >= 'A' and s[self.pos] <= 'Z') {
                while (self.pos < s.len and s[self.pos] >= 'A' and s[self.pos] <= 'Z') : (self.pos += 1) {}
                // Backtrack 1 byte before lowercase so `HTTPServer` splits as `HTTP` + `Server`.
                if (self.pos < s.len and s[self.pos] >= 'a' and s[self.pos] <= 'z') {
                    self.pos -= 1;
                }
            } else {
                while (self.pos < s.len) : (self.pos += 1) {
                    const c = s[self.pos];
                    if ((c >= 'a' and c <= 'z') or c >= 0x80) continue;
                    break;
                }
            }
            return .{ .slice = s[start..self.pos], .offset = self.base_offset + start };
        }

        var pure_lower_ascii = (first >= 'a' and first <= 'z');
        self.pos += 1;
        while (self.pos < s.len) : (self.pos += 1) {
            const c = s[self.pos];
            if (c >= 'a' and c <= 'z') continue;
            if (c >= 0x80) {
                pure_lower_ascii = false;
                continue;
            }
            break;
        }
        return .{
            .slice = s[start..self.pos],
            .offset = self.base_offset + start,
            .is_lower_ascii = pure_lower_ascii,
        };
    }
};

test "binary detection" {
    try std.testing.expect(!isBinary("hello world\nconst x = 42;\n"));
    try std.testing.expect(isBinary("ELF\x00\x01\x02"));
    const long_clean: [100]u8 = @splat('a');
    try std.testing.expect(!isBinary(&long_clean));
    var long_bin: [100]u8 = @splat('a');
    long_bin[60] = 0;
    try std.testing.expect(isBinary(&long_bin));
}

test "identifier splitting and heuristics" {
    const input =
        "camelCaseTeh HTTPServerTeh snake_case_teh SCREAMING_TEH " ++
        "0xdeadbeef 550e8400-e29b-41d4-a716-446655440000 " ++
        "\"\\nteh\" https://teh.example.com/teh teh@example.com don't v2teh";

    const expected = [_][]const u8{
        "camel",     "Case", "Teh",
        "HTTP",      "Server", "Teh",
        "snake",     "case", "teh",
        "SCREAMING", "TEH",
        "don",       "t",
        "v",         "2",    "teh",
    };

    var got: [32][]const u8 = undefined;
    var count: usize = 0;

    var id_it = IdentifierIterator.init(input);
    while (id_it.next()) |id| {
        var w_it = WordSplitter.init(id);
        while (w_it.next()) |w| {
            got[count] = w.slice;
            count += 1;
        }
    }

    try std.testing.expectEqual(expected.len, count);
    for (expected, 0..) |exp, i| {
        try std.testing.expectEqualStrings(exp, got[i]);
    }
}
