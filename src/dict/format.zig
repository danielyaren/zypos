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
pub const format_version: u16 = 2;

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

const mul1: u64 = 0x9e3779b97f4a7c15;
const mul2: u64 = 0xbf58476d1ce4e5b9;
const mul3: u64 = 0x94d049bb133111eb;

inline fn readU32(p: [*]const u8) u64 {
    return std.mem.readInt(u32, p[0..4], .little);
}

inline fn readU64(p: [*]const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}

/// Ultra-fast 64-bit hash specialized for short source-code words (2..16 bytes in 2-4 cycles).
pub inline fn hashWord(word: []const u8) u64 {
    const len = word.len;
    const ptr = word.ptr;
    var h: u64 = @as(u64, len) *% mul1;

    if (len >= 8) {
        if (len <= 16) {
            const a = readU64(ptr);
            const b = readU64(ptr + len - 8);
            h ^= a *% mul2;
            h = (h ^ (h >> 30)) *% mul3;
            h ^= b *% mul1;
            return h ^ (h >> 31);
        }
        return std.hash.Wyhash.hash(mul1, word);
    }

    if (len >= 4) {
        const a = readU32(ptr);
        const b = readU32(ptr + len - 4);
        h ^= (a | (b << 32)) *% mul2;
        h = (h ^ (h >> 30)) *% mul3;
        return h ^ (h >> 31);
    }

    if (len >= 1) {
        const a: u64 = ptr[0];
        const b: u64 = ptr[len >> 1];
        const c: u64 = ptr[len - 1];
        h ^= (a | (b << 8) | (c << 16)) *% mul2;
        h = (h ^ (h >> 30)) *% mul3;
        return h ^ (h >> 31);
    }

    return h;
}

/// Single-word blocked Bloom filter bitmask (2 bits inside one u64 cache word).
pub inline fn bloomMask(h: u64) u64 {
    const b1: u6 = @truncate(h >> 24);
    const b2: u6 = @truncate(h >> 30);
    return (@as(u64, 1) << b1) | (@as(u64, 1) << b2);
}

/// Bucket index in the blocked Bloom filter (`bloom_words` is power of 2).
pub inline fn bloomBucket(h: u64, bloom_mask: usize) usize {
    return @as(usize, @intCast((h >> 36) & bloom_mask));
}

/// 7-bit SwissTable tag with high bit set (0x80..0xFF), never colliding with empty_ctrl (0x00).
pub inline fn h2Tag(h: u64) u8 {
    return @as(u8, @truncate(h & 0x7f)) | 0x80;
}

/// Group-aligned starting slot index for a hash.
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
