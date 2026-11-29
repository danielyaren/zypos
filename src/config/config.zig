//! JSON configuration loader & discovery (`zypos.json` / `.zypos.json`) using `std.json`.
const std = @import("std");
const Io = std.Io;
const dict = @import("../dict/lookup.zig");
const ignore = @import("../fs/ignore.zig");
const nfa = @import("../regex/nfa.zig");

pub const Config = struct {
    // [files]
    ignore_hidden: bool = true,
    exclude_patterns: std.ArrayList([]const u8) = .empty,
    exclude_rules: []const ignore.Rule = &.{},

    // [default]
    binary: bool = false,
    check_filename: bool = true,
    check_file: bool = true,
    locale: dict.Locale = .en,

    extend_words: std.StringHashMap([]const u8),
    extend_identifiers: std.StringHashMap([]const u8),
    ignore_re_patterns: std.ArrayList([]const u8) = .empty,
    ignore_re: std.ArrayList(nfa.Regex) = .empty,
    ignore_ident_re_patterns: std.ArrayList([]const u8) = .empty,
    ignore_ident_re: std.ArrayList(nfa.Regex) = .empty,

    source_path: ?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator) Config {
        return .{
            .extend_words = .init(alloc),
            .extend_identifiers = .init(alloc),
        };
    }

    /// Discover and load `zypos.json` or `.zypos.json` starting from `start_dir`
    /// and walking up parent directories (or load `explicit_path` if provided).
    pub fn load(
        alloc: std.mem.Allocator,
        io: Io,
        explicit_path: ?[]const u8,
    ) !Config {
        var cfg = Config.init(alloc);
        const cwd = Io.Dir.cwd();

        if (explicit_path) |p| {
            const data = try cwd.readFileAlloc(io, p, alloc, .limited(4 * 1024 * 1024));
            try cfg.parseJson(alloc, data);
            cfg.source_path = p;
            return cfg;
        }

        // Walk up from current directory (up to 16 parent levels)
        const candidates = [_][]const u8{ "zypos.json", ".zypos.json" };
        var prefix: std.ArrayList(u8) = .empty;
        for (0..16) |depth| {
            for (candidates) |name| {
                const path = if (depth == 0)
                    name
                else
                    try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix.items, name });

                const data = cwd.readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024)) catch continue;
                try cfg.parseJson(alloc, data);
                cfg.source_path = try alloc.dupe(u8, path);
                return cfg;
            }
            try prefix.appendSlice(alloc, "../");
        }

        return cfg;
    }

    pub fn parseJson(self: *Config, alloc: std.mem.Allocator, data: []const u8) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, data, .{});
        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => return error.InvalidConfig,
        };

        if (root.get("files")) |files_val| {
            if (files_val == .object) {
                const files = files_val.object;
                if (files.get("ignore-hidden")) |v| {
                    if (v == .bool) self.ignore_hidden = v.bool;
                }
                if (files.get("extend-exclude")) |v| {
                    if (v == .array) {
                        var joined: std.ArrayList(u8) = .empty;
                        for (v.array.items) |item| {
                            if (item == .string) {
                                const pat = try alloc.dupe(u8, item.string);
                                try self.exclude_patterns.append(alloc, pat);
                                try joined.appendSlice(alloc, pat);
                                try joined.append(alloc, '\n');
                            }
                        }
                        if (joined.items.len > 0) {
                            self.exclude_rules = try ignore.IgnoreScope.parseRules(alloc, joined.items);
                        }
                    }
                }
            }
        }

        if (root.get("default")) |def_val| {
            if (def_val == .object) {
                const def = def_val.object;
                if (def.get("binary")) |v| {
                    if (v == .bool) self.binary = v.bool;
                }
                if (def.get("check-filename")) |v| {
                    if (v == .bool) self.check_filename = v.bool;
                }
                if (def.get("check-file")) |v| {
                    if (v == .bool) self.check_file = v.bool;
                }
                if (def.get("locale")) |v| {
                    if (v == .string) {
                        self.locale = dict.Locale.fromString(v.string) orelse return error.InvalidLocale;
                    }
                }
                if (def.get("extend-words")) |v| {
                    if (v == .object) {
                        var it = v.object.iterator();
                        while (it.next()) |kv| {
                            if (kv.value_ptr.* == .string) {
                                try self.extend_words.put(
                                    try alloc.dupe(u8, kv.key_ptr.*),
                                    try alloc.dupe(u8, kv.value_ptr.string),
                                );
                            }
                        }
                    }
                }
                if (def.get("extend-identifiers")) |v| {
                    if (v == .object) {
                        var it = v.object.iterator();
                        while (it.next()) |kv| {
                            if (kv.value_ptr.* == .string) {
                                try self.extend_identifiers.put(
                                    try alloc.dupe(u8, kv.key_ptr.*),
                                    try alloc.dupe(u8, kv.value_ptr.string),
                                );
                            }
                        }
                    }
                }
                if (def.get("extend-ignore-re")) |v| {
                    if (v == .array) {
                        for (v.array.items) |item| {
                            if (item == .string) {
                                const pat = try alloc.dupe(u8, item.string);
                                try self.ignore_re_patterns.append(alloc, pat);
                                const compiled = try nfa.Regex.compile(alloc, pat);
                                try self.ignore_re.append(alloc, compiled);
                            }
                        }
                    }
                }
                if (def.get("extend-ignore-identifiers-re")) |v| {
                    if (v == .array) {
                        for (v.array.items) |item| {
                            if (item == .string) {
                                const pat = try alloc.dupe(u8, item.string);
                                try self.ignore_ident_re_patterns.append(alloc, pat);
                                const compiled = try nfa.Regex.compile(alloc, pat);
                                try self.ignore_ident_re.append(alloc, compiled);
                            }
                        }
                    }
                }
            }
        }
    }

    /// Dump effective configuration as formatted JSON (`--dump-config`).
    pub fn dumpJson(self: *const Config, writer: *Io.Writer) Io.Writer.Error!void {
        const locale_str = switch (self.locale) {
            .en => "en",
            .en_us => "en-us",
            .en_gb => "en-gb",
            .en_ca => "en-ca",
            .en_au => "en-au",
        };
        try writer.writeAll("{\n");
        try writer.writeAll("  \"files\": {\n");
        try writer.print("    \"ignore-hidden\": {},\n", .{self.ignore_hidden});
        try writer.writeAll("    \"extend-exclude\": [");
        for (self.exclude_patterns.items, 0..) |pat, i| {
            if (i > 0) try writer.writeAll(", ");
            try writeJsonStr(writer, pat);
        }
        try writer.writeAll("]\n");
        try writer.writeAll("  },\n");
        try writer.writeAll("  \"default\": {\n");
        try writer.print("    \"binary\": {},\n", .{self.binary});
        try writer.print("    \"check-filename\": {},\n", .{self.check_filename});
        try writer.print("    \"check-file\": {},\n", .{self.check_file});
        try writer.print("    \"locale\": \"{s}\",\n", .{locale_str});

        try writer.writeAll("    \"extend-words\": {");
        var wit = self.extend_words.iterator();
        var wi: usize = 0;
        while (wit.next()) |kv| : (wi += 1) {
            if (wi > 0) try writer.writeAll(", ");
            try writeJsonStr(writer, kv.key_ptr.*);
            try writer.writeAll(": ");
            try writeJsonStr(writer, kv.value_ptr.*);
        }
        try writer.writeAll("},\n");

        try writer.writeAll("    \"extend-identifiers\": {");
        var iit = self.extend_identifiers.iterator();
        var ii: usize = 0;
        while (iit.next()) |kv| : (ii += 1) {
            if (ii > 0) try writer.writeAll(", ");
            try writeJsonStr(writer, kv.key_ptr.*);
            try writer.writeAll(": ");
            try writeJsonStr(writer, kv.value_ptr.*);
        }
        try writer.writeAll("},\n");

        try writer.writeAll("    \"extend-ignore-re\": [");
        for (self.ignore_re_patterns.items, 0..) |pat, i| {
            if (i > 0) try writer.writeAll(", ");
            try writeJsonStr(writer, pat);
        }
        try writer.writeAll("],\n");

        try writer.writeAll("    \"extend-ignore-identifiers-re\": [");
        for (self.ignore_ident_re_patterns.items, 0..) |pat, i| {
            if (i > 0) try writer.writeAll(", ");
            try writeJsonStr(writer, pat);
        }
        try writer.writeAll("]\n");
        try writer.writeAll("  }\n");
        try writer.writeAll("}\n");
    }
};

fn writeJsonStr(writer: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

test "parse zypos.json config" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const json_text =
        \\{
        \\  "files": {
        \\    "ignore-hidden": false,
        \\    "extend-exclude": ["vendor/", "*.gen.zig"]
        \\  },
        \\  "default": {
        \\    "locale": "en-gb",
        \\    "check-filename": false,
        \\    "extend-words": { "teh": "teh" },
        \\    "extend-identifiers": { "MyBadIdent": "MyBadIdent" },
        \\    "extend-ignore-re": ["// zypos:ignore.*"],
        \\    "extend-ignore-identifiers-re": ["^__[A-Z]+__$"]
        \\  }
        \\}
    ;

    var cfg = Config.init(alloc);
    try cfg.parseJson(alloc, json_text);

    try std.testing.expect(!cfg.ignore_hidden);
    try std.testing.expectEqual(@as(usize, 2), cfg.exclude_rules.len);
    try std.testing.expectEqual(dict.Locale.en_gb, cfg.locale);
    try std.testing.expect(!cfg.check_filename);
    try std.testing.expectEqualStrings("teh", cfg.extend_words.get("teh").?);
    try std.testing.expectEqualStrings("MyBadIdent", cfg.extend_identifiers.get("MyBadIdent").?);
    try std.testing.expectEqual(@as(usize, 1), cfg.ignore_re.items.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.ignore_ident_re.items.len);
}
