//! Ultra-fast runtime dictionary lookup over 16-byte-aligned embedded SwissTables.
//! Zero startup deserialization, zero per-lookup heap allocations, SIMD group probing.
const std = @import("std");
const format = @import("dict_format");

pub const Locale = format.Locale;

const embedded_dict_bytes align(16) = @embedFile("dict_bin").*;
const embedded_vars_bytes align(16) = @embedFile("vars_bin").*;

pub const Corrections = struct {
    /// NUL-separated UTF-8 correction strings (single correction has no NUL).
    packed_values: []const u8,
    count: u8,

    /// Fast path for the ~95% unambiguous single-correction case.
    pub inline fn single(self: Corrections) ?[]const u8 {
        if (self.count == 1) return self.packed_values;
        return null;
    }

    pub fn iterator(self: Corrections) std.mem.SplitIterator(u8, .scalar) {
        return std.mem.splitScalar(u8, self.packed_values, 0);
    }
};

pub const Table = struct {
    min_key_len: u8,
    max_key_len: u8,
    num_entries: u32,
    num_groups: usize,
    bloom_mask: usize,
    bloom: ?[*]const u64,
    ctrl: [*]const u8,
    slots: [*]const format.Slot,
    pool: []const u8,

    pub fn fromBytes(bytes: []align(16) const u8) Table {
        std.debug.assert(bytes.len >= @sizeOf(format.TableHeader));
        const hdr: *const format.TableHeader = @ptrCast(bytes.ptr);
        std.debug.assert(std.mem.eql(u8, &hdr.magic, &format.table_magic));
        std.debug.assert(hdr.version == format.format_version);
        std.debug.assert(hdr.capacity >= format.group_width and (hdr.capacity & (hdr.capacity - 1)) == 0);

        const bloom_ptr: ?[*]const u64 = if (hdr.bloom_words > 0)
            @ptrCast(@alignCast(bytes.ptr + hdr.bloom_offset))
        else
            null;
        const ctrl_ptr: [*]const u8 = bytes.ptr + hdr.ctrl_offset;
        const slots_ptr: [*]const format.Slot = @ptrCast(@alignCast(bytes.ptr + hdr.slots_offset));
        const pool_slice = bytes[hdr.pool_offset..][0..hdr.pool_len];

        return .{
            .min_key_len = hdr.min_key_len,
            .max_key_len = hdr.max_key_len,
            .num_entries = hdr.num_entries,
            .num_groups = @as(usize, hdr.capacity) / format.group_width,
            .bloom_mask = if (hdr.bloom_words > 0) @as(usize, hdr.bloom_words) - 1 else 0,
            .bloom = bloom_ptr,
            .ctrl = ctrl_ptr,
            .slots = slots_ptr,
            .pool = pool_slice,
        };
    }

    /// Look up an already-lowercased UTF-8 word.
    /// Hot path: 1 length check + 1 fast hash + 1 L1 blocked Bloom load rejects ~90.5% of misses
    /// before ever touching the L2 SwissTable control array.
    pub inline fn getLower(self: Table, lower_word: []const u8) ?Corrections {
        if (lower_word.len < self.min_key_len or lower_word.len > self.max_key_len) {
            return null;
        }

        const h = format.hashWord(lower_word);

        // L1 blocked Bloom filter (1 single 64-bit load)
        if (self.bloom) |b| {
            const bmask = format.bloomMask(h);
            if ((b[format.bloomBucket(h, self.bloom_mask)] & bmask) != bmask) {
                return null;
            }
        }

        const tag = format.h2Tag(h);
        const tag_vec: @Vector(16, u8) = @splat(tag);
        const empty_vec: @Vector(16, u8) = @splat(format.empty_ctrl);

        const group_mask = self.num_groups - 1;
        var group = format.h1Group(h, self.num_groups);

        while (true) {
            const base = group * format.group_width;
            const ctrl_vec: @Vector(16, u8) = self.ctrl[base..][0..16].*;

            var match_mask: u16 = @bitCast(ctrl_vec == tag_vec);
            while (match_mask != 0) {
                const bit = @ctz(match_mask);
                match_mask &= match_mask - 1;

                const slot = self.slots[base + bit];
                if (slot.key_len == lower_word.len) {
                    const key_slice = self.pool[slot.key_off..][0..slot.key_len];
                    if (std.mem.eql(u8, key_slice, lower_word)) {
                        return .{
                            .packed_values = self.pool[slot.val_off..][0..slot.val_total_len],
                            .count = slot.corr_count,
                        };
                    }
                }
            }

            const empty_mask: u16 = @bitCast(ctrl_vec == empty_vec);
            if (empty_mask != 0) {
                return null;
            }

            group = (group + 1) & group_mask;
        }
    }
};

pub const Case = enum {
    lower,
    title,
    upper,
    mixed,

    pub inline fn detectAscii(word: []const u8) Case {
        if (word.len == 0) return .lower;
        var has_upper = false;
        var has_lower = false;
        const first_upper = word[0] >= 'A' and word[0] <= 'Z';
        for (word[1..]) |c| {
            if (c >= 'A' and c <= 'Z') {
                has_upper = true;
            } else if (c >= 'a' and c <= 'z') {
                has_lower = true;
            }
        }
        if (first_upper) {
            if (!has_upper and has_lower) return .title;
            if (!has_lower) return .upper;
            return .mixed;
        } else {
            if (!has_upper) return .lower;
            return .mixed;
        }
    }
};

/// Format a lowercase correction string into `out_buf` matching `word_case`.
pub fn applyCase(correction: []const u8, word_case: Case, out_buf: []u8) []const u8 {
    if (word_case == .lower or word_case == .mixed or correction.len > out_buf.len) {
        return correction;
    }
    const dst = out_buf[0..correction.len];
    switch (word_case) {
        .title => {
            @memcpy(dst, correction);
            if (dst.len > 0 and dst[0] >= 'a' and dst[0] <= 'z') {
                dst[0] -= 32;
            }
            return dst;
        },
        .upper => {
            for (correction, 0..) |c, i| {
                dst[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
            }
            return dst;
        },
        .lower, .mixed => unreachable,
    }
}

/// Fast ASCII lowercasing into a stack buffer using SIMD for >= 16 byte words.
pub inline fn toLowerAsciiBuf(word: []const u8, buf: *[64]u8) ?[]const u8 {
    if (word.len > buf.len) return null;
    const len = word.len;
    var i: usize = 0;

    if (len >= 16) {
        const vec_a: @Vector(16, u8) = @splat('A');
        const vec_z: @Vector(16, u8) = @splat('Z');
        const vec_bit: @Vector(16, u8) = @splat(0x20);
        const vec_zero: @Vector(16, u8) = @splat(0);

        while (i + 16 <= len) : (i += 16) {
            const chunk: @Vector(16, u8) = word[i..][0..16].*;
            const is_upper = (chunk >= vec_a) & (chunk <= vec_z);
            const lowered = chunk | @select(u8, is_upper, vec_bit, vec_zero);
            buf[i..][0..16].* = lowered;
        }
    }

    while (i < len) : (i += 1) {
        const c = word[i];
        buf[i] = if (c >= 'A' and c <= 'Z') c | 0x20 else c;
    }
    return buf[0..len];
}

pub const Dictionary = struct {
    main_table: Table,
    vars_tables: [4]Table,
    locale: Locale = .en,
    /// Optional user overrides (`extend-words`): mapping `word -> word` suppresses a typo.
    extend_words: ?*const std.StringHashMap([]const u8) = null,

    pub fn initBuiltin(locale: Locale) Dictionary {
        const main_table = Table.fromBytes(&embedded_dict_bytes);

        const vars_hdr: *const format.VarsHeader = @ptrCast(&embedded_vars_bytes);
        std.debug.assert(std.mem.eql(u8, &vars_hdr.magic, &format.vars_magic));
        std.debug.assert(vars_hdr.version == format.format_version);

        var vars_tables: [4]Table = undefined;
        for (0..4) |d| {
            const off = vars_hdr.offsets[d];
            const len = vars_hdr.lengths[d];
            const slice: []align(16) const u8 = @alignCast(embedded_vars_bytes[off..][0..len]);
            vars_tables[d] = Table.fromBytes(slice);
        }

        return .{
            .main_table = main_table,
            .vars_tables = vars_tables,
            .locale = locale,
        };
    }

    /// Zero-copy fast path for already-lowercased ASCII words (~75% of all source words).
    pub inline fn lookupLower(self: *const Dictionary, lower: []const u8) ?Corrections {
        if (self.extend_words) |ext| {
            if (ext.get(lower)) |replacement| {
                if (std.mem.eql(u8, replacement, lower)) return null;
                return .{ .packed_values = replacement, .count = 1 };
            }
        }

        if (self.main_table.getLower(lower)) |corr| {
            return corr;
        }

        if (self.locale.varsIndex()) |idx| {
            return self.vars_tables[idx].getLower(lower);
        }

        return null;
    }

    /// Look up an ASCII/UTF-8 word (any case).
    /// Returns null if the word is valid (or explicitly allowed).
    pub inline fn lookup(self: *const Dictionary, word: []const u8) ?Corrections {
        // Check exact user override first if configured
        if (self.extend_words) |ext| {
            if (ext.get(word)) |replacement| {
                if (std.mem.eql(u8, replacement, word)) return null;
                return .{ .packed_values = replacement, .count = 1 };
            }
        }

        var lower_buf: [64]u8 = undefined;
        const lower = toLowerAsciiBuf(word, &lower_buf) orelse return null;

        return self.lookupLower(lower);
    }
};

test "builtin dictionary loads and finds known typos" {
    const dict = Dictionary.initBuiltin(.en);
    try std.testing.expect(dict.main_table.num_entries > 90_000);

    // Common typo
    const teh = dict.lookup("teh") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("the", teh.single().?);

    // Case-insensitive lookup
    const teh_upper = dict.lookup("TEH") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("the", teh_upper.single().?);

    // Multi-correction typo
    const aache = dict.lookup("aache") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 2), aache.count);
    var it = aache.iterator();
    try std.testing.expectEqualStrings("ache", it.next().?);
    try std.testing.expectEqualStrings("cache", it.next().?);
    try std.testing.expect(it.next() == null);

    // Valid words should return null
    try std.testing.expect(dict.lookup("the") == null);
    try std.testing.expect(dict.lookup("function") == null);
    try std.testing.expect(dict.lookup("color") == null);
    try std.testing.expect(dict.lookup("colour") == null);
}

test "locale dialect lookups (en-us and en-gb)" {
    const us = Dictionary.initBuiltin(.en_us);
    const gb = Dictionary.initBuiltin(.en_gb);

    // en-us corrects colour -> color, allows color
    try std.testing.expect(us.lookup("color") == null);
    const colour_us = us.lookup("colour") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("color", colour_us.single().?);

    // en-gb corrects color -> colour, allows colour
    try std.testing.expect(gb.lookup("colour") == null);
    const color_gb = gb.lookup("color") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("colour", color_gb.single().?);
}

test "case detection and preservation" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(Case.lower, Case.detectAscii("teh"));
    try std.testing.expectEqual(Case.title, Case.detectAscii("Teh"));
    try std.testing.expectEqual(Case.upper, Case.detectAscii("TEH"));
    try std.testing.expectEqual(Case.mixed, Case.detectAscii("tEh"));

    try std.testing.expectEqualStrings("the", applyCase("the", .lower, &buf));
    try std.testing.expectEqualStrings("The", applyCase("the", .title, &buf));
    try std.testing.expectEqualStrings("THE", applyCase("the", .upper, &buf));
}

test "extend-words overlay suppresses and overrides" {
    const gpa = std.testing.allocator;
    var ext: std.StringHashMap([]const u8) = .init(gpa);
    defer ext.deinit();
    try ext.put("teh", "teh");
    try ext.put("foo", "bar");

    var dict = Dictionary.initBuiltin(.en);
    dict.extend_words = &ext;

    try std.testing.expect(dict.lookup("teh") == null);
    const foo = dict.lookup("foo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bar", foo.single().?);
}
