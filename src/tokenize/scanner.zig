//! SIMD-accelerated tokenizer, identifier extractor, false-positive filters,
//! and code-aware word splitter. Zero heap allocations on the hot path.
const std = @import("std");

pub const Token = struct {
    slice: []const u8,
    offset: usize,
    /// True when the splitter already proved every byte is lowercase ASCII `[a-z]`.
    is_lower_ascii: bool = false,
};

/// Fast SIMD binary file detection: scans up to the first 8192 bytes for a NUL byte.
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

/// 256-byte LUT for fast ASCII byte classification.
const Class = struct {
    const none: u8 = 0;
    const lower: u8 = 1;
    const upper: u8 = 2;
    const digit: u8 = 4;
    const under: u8 = 8;
    const hex_extra: u8 = 16; // a-f, A-F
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

/// Check if a byte starts an identifier (ASCII ident or UTF-8 letter/non-ASCII lead byte).
inline fn isIdentByte(b: u8) bool {
    return (byte_class[b] & (Class.ident_mask | Class.non_ascii)) != 0;
}

/// SIMD helper: classify 32 bytes for ASCII identifier membership + non-ASCII presence.
inline fn simdIdentMask32(chunk: @Vector(32, u8)) u32 {
    const is_lower = (chunk >= @as(@Vector(32, u8), @splat('a'))) & (chunk <= @as(@Vector(32, u8), @splat('z')));
    const is_upper = (chunk >= @as(@Vector(32, u8), @splat('A'))) & (chunk <= @as(@Vector(32, u8), @splat('Z')));
    const is_digit = (chunk >= @as(@Vector(32, u8), @splat('0'))) & (chunk <= @as(@Vector(32, u8), @splat('9')));
    const is_under = chunk == @as(@Vector(32, u8), @splat('_'));
    const is_non_ascii = chunk >= @as(@Vector(32, u8), @splat(0x80));
    return @bitCast(is_lower | is_upper | is_digit | is_under | is_non_ascii);
}

/// Skip forward past non-identifier bytes using 32-byte SIMD chunks.
inline fn skipNonIdent(data: []const u8, start: usize) usize {
    var i = start;
    while (i + 32 <= data.len) : (i += 32) {
        const chunk: @Vector(32, u8) = data[i..][0..32].*;
        const mask = simdIdentMask32(chunk);
        if (mask != 0) {
            return i + @ctz(mask);
        }
    }
    while (i < data.len and !isIdentByte(data[i])) : (i += 1) {}
    return i;
}

/// Advance through identifier bytes using 32-byte SIMD chunks.
inline fn scanIdentEnd(data: []const u8, start: usize) usize {
    var i = start;
    while (i + 32 <= data.len) : (i += 32) {
        const chunk: @Vector(32, u8) = data[i..][0..32].*;
        const non_ident_mask = ~simdIdentMask32(chunk);
        if (non_ident_mask != 0) {
            return i + @ctz(non_ident_mask);
        }
    }
    while (i < data.len and isIdentByte(data[i])) : (i += 1) {}
    return i;
}

/// Check if `data[pos..]` starts a UUID: 8-4-4-4-12 hex digits.
fn isUuidAt(data: []const u8, pos: usize) bool {
    if (pos + 36 > data.len) return false;
    const s = data[pos..][0..36];
    if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return false;
    for (s, 0..) |c, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) continue;
        if (!isAsciiHex(c)) return false;
    }
    // Ensure not followed immediately by another ident char
    if (pos + 36 < data.len and isIdentByte(data[pos + 36])) return false;
    return true;
}

/// Check if an identifier is a hex literal (`0x...`) or long hex hash.
fn isHexToken(tok: []const u8) bool {
    // 0x... / 0X...
    if (tok.len >= 3 and tok[0] == '0' and (tok[1] == 'x' or tok[1] == 'X')) {
        for (tok[2..]) |c| {
            if (!isAsciiHex(c) and c != '_') return false;
        }
        return true;
    }
    // Long hex hash (>= 8 hex chars with at least one digit, or >= 16 all-hex)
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

/// Iterator that yields code identifiers from a raw byte buffer,
/// skipping URLs, emails, UUIDs, hex literals/hashes, and C-escape prefixes.
pub const IdentifierIterator = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) IdentifierIterator {
        return .{ .data = data, .pos = 0 };
    }

    pub fn next(self: *IdentifierIterator) ?Token {
        const data = self.data;
        while (self.pos < data.len) {
            const start = skipNonIdent(data, self.pos);
            if (start >= data.len) {
                self.pos = data.len;
                return null;
            }

            // Heuristic 1: UUID (8-4-4-4-12 hex)
            if (isUuidAt(data, start)) {
                self.pos = start + 36;
                continue;
            }

            const end = scanIdentEnd(data, start);
            const slice = data[start..end];

            // Heuristic 2: URL (`scheme://...`)
            if (end + 3 <= data.len and data[end] == ':' and data[end + 1] == '/' and data[end + 2] == '/') {
                var u = end + 3;
                while (u < data.len and !isUrlDelim(data[u])) : (u += 1) {}
                self.pos = u;
                continue;
            }

            // Heuristic 3: Email (`user@domain.tld`)
            if (end + 1 < data.len and data[end] == '@' and isAsciiAlpha(data[end + 1])) {
                var e = end + 1;
                var has_dot = false;
                while (e < data.len and isEmailDomainChar(data[e])) : (e += 1) {
                    if (data[e] == '.') has_dot = true;
                }
                if (has_dot) {
                    self.pos = e;
                    continue;
                }
            }

            self.pos = end;

            // Heuristic 4: C-escape prefix (`\nteh`, `\x74eh`, `\u1234`)
            if (start > 0 and data[start - 1] == '\\') {
                // Only treat as escape if not preceded by an even number of backslashes (i.e. `\\`)
                var bs_count: usize = 0;
                var p = start;
                while (p > 0 and data[p - 1] == '\\') {
                    bs_count += 1;
                    p -= 1;
                }
                if ((bs_count & 1) == 1) {
                    const first = slice[0];
                    if (switch (first) {
                        'n', 'r', 't', 'a', 'b', 'f', 'v', 'x', 'u', 'U', '0' => true,
                        else => false,
                    }) {
                        continue;
                    }
                }
            }

            // Heuristic 5: Hex literal or hex hash (fast-guarded on first char)
            if ((slice[0] == '0' and slice.len >= 3) or (slice.len >= 8 and isAsciiHex(slice[0]))) {
                if (isHexToken(slice)) {
                    continue;
                }
            }

            return .{ .slice = slice, .offset = start };
        }
        return null;
    }
};

/// Zero-allocation iterator splitting a single identifier into sub-words:
/// - `snake_case` -> `snake`, `case`
/// - `camelCase` -> `camel`, `Case`
/// - `HTTPServer` -> `HTTP`, `Server`
/// - `v2teh` -> `v`, `2`, `teh`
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

    pub fn next(self: *WordSplitter) ?Token {
        const s = self.ident;
        // Skip underscores
        while (self.pos < s.len and s[self.pos] == '_') : (self.pos += 1) {}
        if (self.pos >= s.len) return null;

        const start = self.pos;
        const first = s[start];

        // Digit run (e.g. `2` in `v2teh`)
        if (first >= '0' and first <= '9') {
            self.pos += 1;
            while (self.pos < s.len and s[self.pos] >= '0' and s[self.pos] <= '9') : (self.pos += 1) {}
            return .{ .slice = s[start..self.pos], .offset = self.base_offset + start };
        }

        // Uppercase start: either `Title` (`Server`), `UPPER` (`TEH`), or `ACRONYM` (`HTTP` before `Server`)
        if (first >= 'A' and first <= 'Z') {
            self.pos += 1;
            if (self.pos < s.len and s[self.pos] >= 'A' and s[self.pos] <= 'Z') {
                // Run of uppercase letters
                while (self.pos < s.len and s[self.pos] >= 'A' and s[self.pos] <= 'Z') : (self.pos += 1) {}
                // If followed by lowercase, backtrack 1 byte so `HTTPServer` -> `HTTP` + `Server`
                if (self.pos < s.len and s[self.pos] >= 'a' and s[self.pos] <= 'z') {
                    self.pos -= 1;
                }
            } else {
                // Title case: consume following lowercase / non-ASCII bytes
                while (self.pos < s.len) : (self.pos += 1) {
                    const c = s[self.pos];
                    if ((c >= 'a' and c <= 'z') or c >= 0x80) continue;
                    break;
                }
            }
            return .{ .slice = s[start..self.pos], .offset = self.base_offset + start };
        }

        // Lowercase or non-ASCII start: consume until uppercase, digit, or underscore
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
