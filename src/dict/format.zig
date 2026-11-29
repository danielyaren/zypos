//! Shared binary format for compiled zypos dictionary tables (v2: with L1 blocked Bloom filter).
//! Used at build time by `tools/dictgen` and at runtime by `src/dict/lookup.zig`.
//!
//! Layout of a single `Table` blob (16-byte aligned):
//!   [0..48)                        TableHeader (48 bytes, little-endian)
//!   [bloom_offset..ctrl_offset)    bloom: [bloom_words]u64 (64KB L1 blocked Bloom filter, optional)
//!   [ctrl_offset..slots_offset)    ctrl: [capacity]u8 (16-byte aligned SwissTable control bytes)
//!   [slots_offset..pool_offset)    slots: [capacity]Slot (12 bytes each, 4-byte aligned)
//!   [pool_offset..pool_offset+len) string_pool: UTF-8 keys and NUL-separated corrections
const std = @import("std");

pub const table_magic: [4]u8 = .{ 'Z', 'Y', 'P', 'D' };
pub const vars_magic: [4]u8 = .{ 'Z', 'Y', 'P', 'V' };
pub const format_version: u16 = 3;

pub const group_width: usize = 16;
pub const empty_ctrl: u8 = 0x00;

pub const Locale = enum(u8) {
    en = 0,
    en_us = 1,
    en_gb = 2,
    en_ca = 3,
    en_au = 4,

    pub fn fromString(s: []const u8) ?Locale {
        if (std.ascii.eqlIgnoreCase(s, "en")) return .en;
        if (std.ascii.eqlIgnoreCase(s, "en-us") or std.ascii.eqlIgnoreCase(s, "en_us")) return .en_us;
        if (std.ascii.eqlIgnoreCase(s, "en-gb") or std.ascii.eqlIgnoreCase(s, "en_gb")) return .en_gb;
        if (std.ascii.eqlIgnoreCase(s, "en-ca") or std.ascii.eqlIgnoreCase(s, "en_ca")) return .en_ca;
        if (std.ascii.eqlIgnoreCase(s, "en-au") or std.ascii.eqlIgnoreCase(s, "en_au")) return .en_au;
        return null;
    }

    pub fn varsIndex(self: Locale) ?usize {
        return switch (self) {
            .en => null,
            .en_us => 0,
            .en_gb => 1,
            .en_ca => 2,
            .en_au => 3,
        };
    }
};

pub const TableHeader = extern struct {
    magic: [4]u8,
    version: u16,
    min_key_len: u8,
    max_key_len: u8,
    num_entries: u32,
    capacity: u32,
    bloom_words: u32, // power of 2 (0 if disabled), e.g. 8192 = 64 KB
    bloom_offset: u32, // 16-byte aligned
    ctrl_offset: u32, // 16-byte aligned
    slots_offset: u32, // 16-byte aligned
    pool_offset: u32,
    pool_len: u32,
    reserved0: u32 = 0,
    reserved1: u32 = 0,
};

pub const Slot = extern struct {
    key_off: u32,
    val_off: u32,
    key_len: u8,
    corr_count: u8,
    val_total_len: u16,
};

pub const VarsHeader = extern struct {
    magic: [4]u8,
    version: u16,
    reserved: u16 = 0,
    offsets: [4]u32,
    lengths: [4]u32,
};

comptime {
    std.debug.assert(@sizeOf(TableHeader) == 48);
    std.debug.assert(@sizeOf(Slot) == 12);
    std.debug.assert(@sizeOf(VarsHeader) == 40);
}

const secret0: u64 = 0xa0761d6478bd642f;
const secret1: u64 = 0xe7037ed1a0b428db;
const secret2: u64 = 0x8ebc6af09c88c6e3;

inline fn readU32(p: [*]const u8) u64 {
    return std.mem.readInt(u32, p[0..4], .little);
}

inline fn readU64(p: [*]const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}

inline fn wymix(a: u64, b: u64) u64 {
    const r: u128 = @as(u128, a) *% @as(u128, b);
    return @truncate(r ^ (r >> 64));
}

pub inline fn toLowerByte(b: u8) u8 {
    return if (b >= 'A' and b <= 'Z') b | 0x20 else b;
}

pub inline fn toLowerU32(v: u32) u32 {
    const lo = v & 0x7f7f7f7f;
    const ge_a = lo +% 0x3f3f3f3f;
    const gt_z = lo +% 0x25252525;
    const upper_bit7 = (ge_a & ~gt_z) & ~v & 0x80808080;
    return v | (upper_bit7 >> 2);
}

pub inline fn toLowerU64(v: u64) u64 {
    const lo = v & 0x7f7f7f7f7f7f7f7f;
    const ge_a = lo +% 0x3f3f3f3f3f3f3f3f;
    const gt_z = lo +% 0x2525252525252525;
    const upper_bit7 = (ge_a & ~gt_z) & ~v & 0x8080808080808080;
    return v | (upper_bit7 >> 2);
}

pub inline fn eqlLowerAscii(lower_key: []const u8, word: []const u8) bool {
    std.debug.assert(lower_key.len == word.len);
    const len = lower_key.len;
    var i: usize = 0;
    while (i + 8 <= len) : (i += 8) {
        if (readU64(lower_key.ptr + i) != toLowerU64(readU64(word.ptr + i))) return false;
    }
    if (i + 4 <= len) {
        if (readU32(lower_key.ptr + i) != @as(u64, toLowerU32(@truncate(readU32(word.ptr + i))))) return false;
        i += 4;
    }
    while (i < len) : (i += 1) {
        if (lower_key[i] != toLowerByte(word[i])) return false;
    }
    return true;
}

inline fn hashWordImpl(word: []const u8, comptime fold_case: bool) u64 {
    const len = word.len;
    const ptr = word.ptr;

    if (len >= 8) {
        if (len <= 16) {
            var a = readU64(ptr);
            var b = readU64(ptr + len - 8);
            if (fold_case) {
                a = toLowerU64(a);
                b = toLowerU64(b);
            }
            return wymix(a ^ secret0 ^ (@as(u64, len) *% secret2), b ^ secret1);
        }
        if (fold_case and len <= 64) {
            var buf: [64]u8 = undefined;
            var i: usize = 0;
            while (i + 8 <= len) : (i += 8) {
                const v = toLowerU64(readU64(ptr + i));
                std.mem.writeInt(u64, buf[i..][0..8], v, .little);
            }
            while (i < len) : (i += 1) {
                buf[i] = toLowerByte(ptr[i]);
            }
            return std.hash.Wyhash.hash(secret0, buf[0..len]);
        }
        return std.hash.Wyhash.hash(secret0, word);
    }

    if (len >= 4) {
        var ab: u64 = readU32(ptr) | (readU32(ptr + len - 4) << 32);
        if (fold_case) ab = toLowerU64(ab);
        return wymix(ab ^ secret0, (@as(u64, len) *% secret2) ^ secret1);
    }

    if (len >= 1) {
        var abc: u32 = @as(u32, ptr[0]) | (@as(u32, ptr[len >> 1]) << 8) | (@as(u32, ptr[len - 1]) << 16);
        if (fold_case) abc = toLowerU32(abc);
        return wymix(@as(u64, abc) ^ secret0, (@as(u64, len) *% secret2) ^ secret1);
    }

    return 0;
}

pub inline fn hashWord(word: []const u8) u64 {
    return hashWordImpl(word, false);
}

pub inline fn hashWordFoldCase(word: []const u8) u64 {
    return hashWordImpl(word, true);
}

pub inline fn bloomMask(h: u64) u64 {
    const b1: u6 = @truncate(h >> 24);
    const b2: u6 = @truncate(h >> 30);
    const b3: u6 = @truncate(h >> 36);
    const b4: u6 = @truncate(h >> 42);
    return (@as(u64, 1) << b1) | (@as(u64, 1) << b2) | (@as(u64, 1) << b3) | (@as(u64, 1) << b4);
}

pub inline fn bloomBucket(h: u64, bloom_mask: usize) usize {
    return @as(usize, @intCast((h >> 48) & bloom_mask));
}

/// High bit set (0x80..0xFF) so occupied slots never collide with `empty_ctrl` (0x00).
pub inline fn h2Tag(h: u64) u8 {
    return @as(u8, @truncate(h & 0x7f)) | 0x80;
}

pub inline fn h1Group(h: u64, num_groups: usize) usize {
    return @as(usize, @intCast((h >> 7) & (num_groups - 1)));
}

test "format struct sizes and fast hashing" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(TableHeader));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(Slot));
    const h1 = hashWord("teh");
    const h2 = hashWord("the");
    try std.testing.expect(h1 != h2);
    try std.testing.expect(h2Tag(h1) >= 0x80);
    try std.testing.expect(bloomMask(h1) != 0);
}

test "SWAR toLowerU32 and toLowerU64 match bytewise toLower across 0x00..0xFF" {
    for (0..256) |b_usize| {
        const b: u8 = @intCast(b_usize);
        const expected = toLowerByte(b);
        const expected_is_az = if (b >= 'A' and b <= 'Z') b + 32 else b;
        try std.testing.expectEqual(expected_is_az, expected);

        const packed32: u32 = @as(u32, b) | (@as(u32, b) << 8) | (@as(u32, b) << 16) | (@as(u32, b) << 24);
        const got32 = toLowerU32(packed32);
        const exp32: u32 = @as(u32, expected) | (@as(u32, expected) << 8) | (@as(u32, expected) << 16) | (@as(u32, expected) << 24);
        try std.testing.expectEqual(exp32, got32);

        const packed64: u64 = @as(u64, packed32) | (@as(u64, packed32) << 32);
        const got64 = toLowerU64(packed64);
        const exp64: u64 = @as(u64, exp32) | (@as(u64, exp32) << 32);
        try std.testing.expectEqual(exp64, got64);
    }

    // Test adjacent boundary bytes in same u64 word (0x40 '@', 0x41 'A', 0x5A 'Z', 0x5B '[', 0x61 'a', 0x7F, 0x80, 0xFF)
    const mixed = "@AZ[a\x7f\x80\xff";
    const expected = "@az[a\x7f\x80\xff";
    const v = std.mem.readInt(u64, mixed, .little);
    const exp_v = std.mem.readInt(u64, expected, .little);
    try std.testing.expectEqual(exp_v, toLowerU64(v));
}

test "hashWordFoldCase matches hashWord on lowercase for lengths 1..34 and UTF-8" {
    const lower_max = "abcdefghijklmnopqrstuvwxyz_0123456";
    const upper_max = "ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456";
    const mixed_max = "aBcDeFgHiJkLmNoPqRsTuVwXyZ_0123456";

    for (1..lower_max.len + 1) |len| {
        const hl = hashWord(lower_max[0..len]);
        try std.testing.expectEqual(hl, hashWordFoldCase(lower_max[0..len]));
        try std.testing.expectEqual(hl, hashWordFoldCase(upper_max[0..len]));
        try std.testing.expectEqual(hl, hashWordFoldCase(mixed_max[0..len]));
        try std.testing.expect(eqlLowerAscii(lower_max[0..len], mixed_max[0..len]));
        try std.testing.expect(eqlLowerAscii(lower_max[0..len], upper_max[0..len]));
    }

    const utf8_lo = "clockw\xc3\xadse_test";
    const utf8_hi = "CLOCKW\xc3\xadSE_Test";
    try std.testing.expectEqual(hashWord(utf8_lo), hashWordFoldCase(utf8_hi));
    try std.testing.expect(eqlLowerAscii(utf8_lo, utf8_hi));
}
