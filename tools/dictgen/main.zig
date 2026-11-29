//! Build-time dictionary compiler for zypos.
//! Compiles upstream crate-ci/typos assets (`words.csv`, `allowed.csv`, `varcon.txt`)
//! into compact, 16-byte-aligned SwissTable binary blobs (`dict.bin`, `vars.bin`).
const std = @import("std");
const Io = std.Io;
const format = @import("dict_format");

const Entry = struct {
    key: []const u8,
    corrections: []const []const u8,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len != 6) {
        std.debug.print(
            "Usage: dictgen <words.csv> <allowed.csv> <varcon.txt> <out_dict.bin> <out_vars.bin>\n",
            .{},
        );
        std.process.exit(1);
    }

    const words_path = args[1];
    const allowed_path = args[2];
    const varcon_path = args[3];
    const out_dict_path = args[4];
    const out_vars_path = args[5];

    const cwd = Io.Dir.cwd();
    const words_csv = try cwd.readFileAlloc(io, words_path, arena, .unlimited);
    const allowed_csv = try cwd.readFileAlloc(io, allowed_path, arena, .unlimited);
    const varcon_txt = try cwd.readFileAlloc(io, varcon_path, arena, .unlimited);

    // 1. Parse words.csv and build dict.bin (with 64 KB L1 blocked Bloom filter)
    var word_entries: std.ArrayList(Entry) = .empty;
    var word_key_set: std.StringHashMap(void) = .init(arena);
    try parseWordsCsv(arena, words_csv, &word_entries, &word_key_set);

    const dict_blob = try buildTableBlob(arena, word_entries.items, 8192);
    try cwd.writeFile(io, .{ .sub_path = out_dict_path, .data = dict_blob });

    // 2. Parse allowed.csv + varcon.txt and build vars.bin
    var allowed_set: std.StringHashMap(void) = .init(arena);
    try parseAllowedCsv(allowed_csv, &allowed_set);

    const vars_blob = try buildVarsBlob(arena, varcon_txt, &allowed_set, &word_key_set);
    try cwd.writeFile(io, .{ .sub_path = out_vars_path, .data = vars_blob });
}

fn parseWordsCsv(
    alloc: std.mem.Allocator,
    data: []const u8,
    out_entries: *std.ArrayList(Entry),
    key_set: *std.StringHashMap(void),
) !void {
    var line_it = std.mem.splitScalar(u8, data, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r \t");
        if (line.len == 0) continue;

        var col_it = std.mem.splitScalar(u8, line, ',');
        const key = col_it.next() orelse continue;
        if (key.len == 0 or key.len > 255) continue;

        var corrs: std.ArrayList([]const u8) = .empty;
        while (col_it.next()) |c| {
            const trimmed = std.mem.trim(u8, c, " \t");
            if (trimmed.len > 0) {
                try corrs.append(alloc, trimmed);
            }
        }
        if (corrs.items.len == 0) continue;

        const gop = try key_set.getOrPut(key);
        if (!gop.found_existing) {
            try out_entries.append(alloc, .{
                .key = key,
                .corrections = corrs.items,
            });
        }
    }
}

fn parseAllowedCsv(data: []const u8, allowed_set: *std.StringHashMap(void)) !void {
    var line_it = std.mem.splitScalar(u8, data, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r \t");
        if (line.len == 0) continue;
        const comma = std.mem.indexOfScalar(u8, line, ',') orelse line.len;
        const word = std.mem.trim(u8, line[0..comma], " \t");
        if (word.len > 0) {
            try allowed_set.put(word, {});
        }
    }
}

/// Maps varcon region letter to dialect index: 0=us(A), 1=gb(B), 2=ca(C), 3=au(D).
fn regionIndex(ch: u8) ?usize {
    return switch (ch) {
        'A' => 0,
        'B' => 1,
        'C' => 2,
        'D' => 3,
        else => null,
    };
}

fn isSimpleWord(w: []const u8) bool {
    if (w.len < 2 or w.len > 64) return false;
    for (w) |c| {
        if (!std.ascii.isAlphabetic(c)) return false;
    }
    return true;
}

fn toLowerAlloc(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, s.len);
    for (s, 0..) |c, i| {
        out[i] = std.ascii.toLower(c);
    }
    return out;
}

fn buildVarsBlob(
    alloc: std.mem.Allocator,
    varcon_txt: []const u8,
    allowed_set: *const std.StringHashMap(void),
    word_key_set: *const std.StringHashMap(void),
) ![]u8 {
    var valid: [4]std.StringHashMap(void) = undefined;
    var candidates: [4]std.StringHashMap(std.ArrayList([]const u8)) = undefined;
    for (0..4) |d| {
        valid[d] = .init(alloc);
        candidates[d] = .init(alloc);
    }

    const GroupWord = struct {
        word: []const u8,
        // For each dialect: 0=none, 1=primary/equal, 2=variant(v)
        level: [4]u8,
    };

    var line_it = std.mem.splitScalar(u8, varcon_txt, '\n');
    while (line_it.next()) |raw_line| {
        const trimmed_line = std.mem.trim(u8, raw_line, " \t\r");
        if (trimmed_line.len == 0 or trimmed_line[0] == '#') continue;

        // Strip optional `| ...` sense/comment suffix
        const pipe_idx = std.mem.indexOfScalar(u8, trimmed_line, '|') orelse trimmed_line.len;
        const body = std.mem.trim(u8, trimmed_line[0..pipe_idx], " \t");
        if (body.len == 0) continue;

        var group_words: std.ArrayList(GroupWord) = .empty;

        var slash_it = std.mem.splitScalar(u8, body, '/');
        while (slash_it.next()) |seg| {
            const colon = std.mem.indexOfScalar(u8, seg, ':') orelse continue;
            const tags_part = std.mem.trim(u8, seg[0..colon], " \t");
            const word_part = std.mem.trim(u8, seg[colon + 1 ..], " \t");
            if (!isSimpleWord(word_part)) continue;

            const lower_word = try toLowerAlloc(alloc, word_part);
            var level: [4]u8 = .{ 0, 0, 0, 0 };

            var tag_it = std.mem.tokenizeAny(u8, tags_part, " \t");
            while (tag_it.next()) |tag| {
                if (tag.len == 0) continue;
                const d = regionIndex(tag[0]) orelse continue;
                const suffix = tag[1..];
                // Primary / equal: "" or "."
                // Common variant: "v"
                // Rare/seldom/improper ("V", "-") are NOT treated as valid
                if (suffix.len == 0 or std.mem.eql(u8, suffix, ".")) {
                    level[d] = 1;
                } else if (std.mem.eql(u8, suffix, "v")) {
                    if (level[d] == 0) level[d] = 2;
                }
            }

            for (0..4) |d| {
                if (level[d] > 0) {
                    try valid[d].put(lower_word, {});
                }
            }

            try group_words.append(alloc, .{
                .word = lower_word,
                .level = level,
            });
        }

        if (group_words.items.len < 2) continue;

        // For each dialect, find primary words on this line and map non-dialect words to them
        for (0..4) |d| {
            var primaries: std.ArrayList([]const u8) = .empty;
            for (group_words.items) |gw| {
                if (gw.level[d] == 1) {
                    try primaries.append(alloc, gw.word);
                }
            }
            if (primaries.items.len == 0) continue;

            for (group_words.items) |gw| {
                if (gw.level[d] == 0) {
                    const gop = try candidates[d].getOrPut(gw.word);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = .empty;
                    }
                    for (primaries.items) |p| {
                        var exists = false;
                        for (gop.value_ptr.items) |existing| {
                            if (std.mem.eql(u8, existing, p)) {
                                exists = true;
                                break;
                            }
                        }
                        if (!exists) {
                            try gop.value_ptr.append(alloc, p);
                        }
                    }
                }
            }
        }
    }

    var dialect_blobs: [4][]u8 = undefined;
    for (0..4) |d| {
        var entries: std.ArrayList(Entry) = .empty;
        var it = candidates[d].iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            if (valid[d].contains(key)) continue;
            if (allowed_set.contains(key)) continue;
            if (word_key_set.contains(key)) continue;
            if (kv.value_ptr.items.len == 0) continue;
            try entries.append(alloc, .{
                .key = key,
                .corrections = kv.value_ptr.items,
            });
        }
        dialect_blobs[d] = try buildTableBlob(alloc, entries.items, 1024);
    }

    // Pack 4 16-byte-aligned dialect tables after VarsHeader
    var header = format.VarsHeader{
        .magic = format.vars_magic,
        .version = format.format_version,
        .offsets = .{ 0, 0, 0, 0 },
        .lengths = .{ 0, 0, 0, 0 },
    };

    var total_len: usize = std.mem.alignForward(usize, @sizeOf(format.VarsHeader), 16);
    for (0..4) |d| {
        header.offsets[d] = @intCast(total_len);
        header.lengths[d] = @intCast(dialect_blobs[d].len);
        total_len = std.mem.alignForward(usize, total_len + dialect_blobs[d].len, 16);
    }

    const out = try alloc.alloc(u8, total_len);
    @memset(out, 0);
    @memcpy(out[0..@sizeOf(format.VarsHeader)], std.mem.asBytes(&header));
    for (0..4) |d| {
        @memcpy(out[header.offsets[d]..][0..header.lengths[d]], dialect_blobs[d]);
    }
    return out;
}

fn buildTableBlob(alloc: std.mem.Allocator, entries: []const Entry, bloom_words: usize) ![]u8 {
    // Choose power-of-2 capacity >= 16 with load factor <= 50% for single-group probe speed
    var capacity: usize = 16;
    while (capacity < entries.len * 2) {
        capacity *= 2;
    }
    const num_groups = capacity / format.group_width;

    const bloom = try alloc.alloc(u64, bloom_words);
    @memset(bloom, 0);
    const bloom_mask = if (bloom_words > 0) bloom_words - 1 else 0;

    const ctrl = try alloc.alloc(u8, capacity);
    @memset(ctrl, format.empty_ctrl);

    const slots = try alloc.alloc(format.Slot, capacity);
    @memset(slots, .{
        .key_off = 0,
        .val_off = 0,
        .key_len = 0,
        .corr_count = 0,
        .val_total_len = 0,
    });

    var pool: std.ArrayList(u8) = .empty;
    var pool_dedup: std.StringHashMap(u32) = .init(alloc);

    var min_len: u8 = if (entries.len == 0) 0 else 255;
    var max_len: u8 = 0;

    for (entries) |e| {
        if (e.key.len < min_len) min_len = @intCast(e.key.len);
        if (e.key.len > max_len) max_len = @intCast(e.key.len);

        const h = format.hashWord(e.key);
        if (bloom_words > 0) {
            bloom[format.bloomBucket(h, bloom_mask)] |= format.bloomMask(h);
        }

        const tag = format.h2Tag(h);
        var group = format.h1Group(h, num_groups);

        // Find first empty slot in group, linearly probing groups
        const slot_idx: usize = blk: {
            while (true) {
                const base = group * format.group_width;
                for (0..format.group_width) |offset| {
                    const idx = base + offset;
                    if (ctrl[idx] == format.empty_ctrl) {
                        break :blk idx;
                    }
                }
                group = (group + 1) & (num_groups - 1);
            }
        };

        // Intern key in pool
        const key_off = try internBytes(alloc, &pool, &pool_dedup, e.key);

        // Pack NUL-separated corrections into a temporary buffer and intern
        var val_buf: std.ArrayList(u8) = .empty;
        for (e.corrections, 0..) |c, i| {
            if (i > 0) try val_buf.append(alloc, 0);
            try val_buf.appendSlice(alloc, c);
        }
        const val_off = try internBytes(alloc, &pool, &pool_dedup, val_buf.items);

        ctrl[slot_idx] = tag;
        slots[slot_idx] = .{
            .key_off = key_off,
            .val_off = val_off,
            .key_len = @intCast(e.key.len),
            .corr_count = @intCast(e.corrections.len),
            .val_total_len = @intCast(val_buf.items.len),
        };
    }

    const header_size = @sizeOf(format.TableHeader); // 48 (16-byte aligned)
    const bloom_offset = header_size;
    const bloom_bytes_len = bloom_words * @sizeOf(u64);
    const ctrl_offset = std.mem.alignForward(usize, bloom_offset + bloom_bytes_len, 16);
    const slots_offset = ctrl_offset + capacity; // multiple of 16
    const slots_bytes_len = capacity * @sizeOf(format.Slot);
    const pool_offset = slots_offset + slots_bytes_len;
    const total_len = pool_offset + pool.items.len;

    const header = format.TableHeader{
        .magic = format.table_magic,
        .version = format.format_version,
        .min_key_len = min_len,
        .max_key_len = max_len,
        .num_entries = @intCast(entries.len),
        .capacity = @intCast(capacity),
        .bloom_words = @intCast(bloom_words),
        .bloom_offset = @intCast(bloom_offset),
        .ctrl_offset = @intCast(ctrl_offset),
        .slots_offset = @intCast(slots_offset),
        .pool_offset = @intCast(pool_offset),
        .pool_len = @intCast(pool.items.len),
    };

    const blob = try alloc.alloc(u8, total_len);
    @memset(blob, 0);
    @memcpy(blob[0..header_size], std.mem.asBytes(&header));
    if (bloom_bytes_len > 0) {
        @memcpy(blob[bloom_offset..][0..bloom_bytes_len], std.mem.sliceAsBytes(bloom));
    }
    @memcpy(blob[ctrl_offset..][0..capacity], ctrl);
    @memcpy(blob[slots_offset..][0..slots_bytes_len], std.mem.sliceAsBytes(slots));
    @memcpy(blob[pool_offset..][0..pool.items.len], pool.items);
    return blob;
}

fn internBytes(
    alloc: std.mem.Allocator,
    pool: *std.ArrayList(u8),
    dedup: *std.StringHashMap(u32),
    bytes: []const u8,
) !u32 {
    if (dedup.get(bytes)) |off| return off;
    const off: u32 = @intCast(pool.items.len);
    try pool.appendSlice(alloc, bytes);
    const key_copy = try alloc.dupe(u8, bytes);
    try dedup.put(key_copy, off);
    return off;
}

test "dictgen builds valid table blob" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const corrs1 = [_][]const u8{"the"};
    const corrs2 = [_][]const u8{ "ache", "cache" };
    const entries = [_]Entry{
        .{ .key = "teh", .corrections = &corrs1 },
        .{ .key = "aache", .corrections = &corrs2 },
    };

    const blob = try buildTableBlob(alloc, &entries, 64);
    try std.testing.expect(blob.len > @sizeOf(format.TableHeader));
    const hdr: *const format.TableHeader = @ptrCast(@alignCast(blob.ptr));
    try std.testing.expectEqualSlices(u8, &format.table_magic, &hdr.magic);
    try std.testing.expectEqual(@as(u32, 2), hdr.num_entries);
    try std.testing.expectEqual(@as(u8, 3), hdr.min_key_len);
    try std.testing.expectEqual(@as(u8, 5), hdr.max_key_len);
}
