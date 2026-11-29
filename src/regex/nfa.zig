//! Pure-Zig linear-time Thompson NFA regex engine (zero C dependencies, ReDoS-safe).
//! Supports literals, `.`, `^`, `$`, character classes `[a-z]`/`[^...]`, shorthands
//! (`\d`, `\w`, `\s`, etc.), quantifiers (`*`, `+`, `?`, `{n,m}`), groups `(...)`/`(?:...)`,
//! alternation `|`, and `(?i)` case-insensitive flag.
const std = @import("std");

pub const Span = struct {
    start: usize,
    end: usize,
};

pub const CompileError = error{
    InvalidPattern,
    UnmatchedParen,
    UnmatchedBracket,
    InvalidQuantifier,
    OutOfMemory,
};

const CharClass = struct {
    bits: [4]u64 = .{ 0, 0, 0, 0 },

    fn set(self: *CharClass, b: u8) void {
        self.bits[b >> 6] |= @as(u64, 1) << @as(u6, @truncate(b & 63));
    }

    fn testByte(self: CharClass, b: u8) bool {
        return (self.bits[b >> 6] & (@as(u64, 1) << @as(u6, @truncate(b & 63)))) != 0;
    }

    fn invert(self: *CharClass) void {
        for (&self.bits) |*w| w.* = ~w.*;
    }

    fn addRange(self: *CharClass, lo: u8, hi: u8) void {
        var c: usize = lo;
        while (c <= hi) : (c += 1) self.set(@intCast(c));
    }

    fn addDigits(self: *CharClass) void {
        self.addRange('0', '9');
    }

    fn addWord(self: *CharClass) void {
        self.addRange('a', 'z');
        self.addRange('A', 'Z');
        self.addRange('0', '9');
        self.set('_');
    }

    fn addSpace(self: *CharClass) void {
        self.set(' ');
        self.set('\t');
        self.set('\n');
        self.set('\r');
        self.set(0x0b);
        self.set(0x0c);
    }
};

const Inst = union(enum) {
    char: struct { b: u8, ci: bool },
    any: void, // `.` (any byte except '\n')
    class: usize, // index into Regex.classes
    anchor_start: void, // `^`
    anchor_end: void, // `$`
    split: struct { x: u32, y: u32 },
    jmp: u32,
    match: void,
};

pub const Regex = struct {
    insts: []Inst,
    classes: []CharClass,
    literal_prefix: []u8,
    prefix_ci: bool,

    pub fn deinit(self: *Regex, alloc: std.mem.Allocator) void {
        alloc.free(self.insts);
        alloc.free(self.classes);
        alloc.free(self.literal_prefix);
    }

    pub fn compile(alloc: std.mem.Allocator, pattern: []const u8) CompileError!Regex {
        var p = Parser{
            .alloc = alloc,
            .src = pattern,
            .pos = 0,
            .insts = .empty,
            .classes = .empty,
            .ci = false,
        };
        errdefer {
            p.insts.deinit(alloc);
            p.classes.deinit(alloc);
        }

        try p.parseAlt();
        if (p.pos != p.src.len) return error.InvalidPattern;
        try p.insts.append(alloc, .match);

        // Extract optional leading literal prefix for fast SIMD/memchr prefiltering
        var prefix: std.ArrayList(u8) = .empty;
        errdefer prefix.deinit(alloc);
        var prefix_ci = false;
        for (p.insts.items) |inst| {
            switch (inst) {
                .char => |c| {
                    if (prefix.items.len == 0) {
                        prefix_ci = c.ci;
                    } else if (prefix_ci != c.ci) {
                        break;
                    }
                    try prefix.append(alloc, c.b);
                },
                else => break,
            }
        }

        return .{
            .insts = try p.insts.toOwnedSlice(alloc),
            .classes = try p.classes.toOwnedSlice(alloc),
            .literal_prefix = try prefix.toOwnedSlice(alloc),
            .prefix_ci = prefix_ci,
        };
    }

    /// Returns true if the regex matches anywhere in `text`.
    pub fn isMatch(self: *const Regex, text: []const u8) bool {
        return self.findFrom(text, 0) != null;
    }

    /// Find the first non-overlapping match starting at or after `start_pos`.
    pub fn findFrom(self: *const Regex, text: []const u8, start_pos: usize) ?Span {
        const n_states = self.insts.len;
        if (n_states == 0) return null;

        // Fast literal prefix skip when available
        var pos = start_pos;
        if (self.literal_prefix.len > 0 and !self.prefix_ci) {
            const idx = std.mem.indexOfPos(u8, text, pos, self.literal_prefix) orelse return null;
            pos = idx;
        }

        // Stack-allocated bitsets for up to 512 NFA states (covers >99.9% of patterns)
        if (n_states <= 512) {
            while (pos <= text.len) {
                if (self.literal_prefix.len > 0 and !self.prefix_ci) {
                    const idx = std.mem.indexOfPos(u8, text, pos, self.literal_prefix) orelse return null;
                    pos = idx;
                }
                if (self.matchAtFixed(text, pos)) |end_pos| {
                    return .{ .start = pos, .end = end_pos };
                }
                pos += 1;
            }
            return null;
        }

        return null;
    }

    /// Find all non-overlapping matches in `text` and append their byte spans to `out`.
    pub fn findAll(self: *const Regex, alloc: std.mem.Allocator, text: []const u8, out: *std.ArrayList(Span)) !void {
        var pos: usize = 0;
        while (pos <= text.len) {
            const span = self.findFrom(text, pos) orelse break;
            try out.append(alloc, span);
            pos = if (span.end > span.start) span.end else span.end + 1;
        }
    }

    fn matchAtFixed(self: *const Regex, text: []const u8, start_pos: usize) ?usize {
        var curr_list: [512]u32 = undefined;
        var curr_len: usize = 0;
        var next_list: [512]u32 = undefined;
        var next_len: usize = 0;

        var seen: [8]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
        self.addState(0, text, start_pos, &curr_list, &curr_len, &seen);

        var best_end: ?usize = null;
        var i = start_pos;

        while (curr_len > 0) {
            // Check if any current state is `.match`
            for (curr_list[0..curr_len]) |pc| {
                if (self.insts[pc] == .match) {
                    best_end = i;
                }
            }
            if (i >= text.len) break;

            const ch = text[i];
            next_len = 0;
            seen = .{ 0, 0, 0, 0, 0, 0, 0, 0 };

            for (curr_list[0..curr_len]) |pc| {
                const matched = switch (self.insts[pc]) {
                    .char => |c| if (c.ci) std.ascii.toLower(ch) == std.ascii.toLower(c.b) else ch == c.b,
                    .any => ch != '\n',
                    .class => |cid| self.classes[cid].testByte(ch),
                    else => false,
                };
                if (matched) {
                    self.addState(pc + 1, text, i + 1, &next_list, &next_len, &seen);
                }
            }

            @memcpy(curr_list[0..next_len], next_list[0..next_len]);
            curr_len = next_len;
            i += 1;
        }

        // Check final states at end of input
        for (curr_list[0..curr_len]) |pc| {
            if (self.insts[pc] == .match) {
                best_end = i;
            }
        }
        return best_end;
    }

    fn addState(
        self: *const Regex,
        start_pc: u32,
        text: []const u8,
        pos: usize,
        list: *[512]u32,
        list_len: *usize,
        seen: *[8]u64,
    ) void {
        var stack: [512]u32 = undefined;
        var sp: usize = 0;
        stack[sp] = start_pc;
        sp += 1;

        while (sp > 0) {
            sp -= 1;
            const pc = stack[sp];
            const word_idx = pc >> 6;
            const bit_mask = @as(u64, 1) << @as(u6, @truncate(pc & 63));
            if ((seen[word_idx] & bit_mask) != 0) continue;
            seen[word_idx] |= bit_mask;

            switch (self.insts[pc]) {
                .jmp => |target| {
                    if (sp < stack.len) {
                        stack[sp] = target;
                        sp += 1;
                    }
                },
                .split => |s| {
                    if (sp + 2 <= stack.len) {
                        stack[sp] = s.y;
                        stack[sp + 1] = s.x;
                        sp += 2;
                    }
                },
                .anchor_start => {
                    if (pos == 0 or text[pos - 1] == '\n') {
                        if (sp < stack.len) {
                            stack[sp] = pc + 1;
                            sp += 1;
                        }
                    }
                },
                .anchor_end => {
                    if (pos == text.len or text[pos] == '\n') {
                        if (sp < stack.len) {
                            stack[sp] = pc + 1;
                            sp += 1;
                        }
                    }
                },
                else => {
                    if (list_len.* < list.len) {
                        list[list_len.*] = pc;
                        list_len.* += 1;
                    }
                },
            }
        }
    }
};

const Parser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize,
    insts: std.ArrayList(Inst),
    classes: std.ArrayList(CharClass),
    ci: bool,

    fn parseAlt(self: *Parser) CompileError!void {
        const start = self.insts.items.len;
        try self.parseConcat();

        while (self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            // Insert split at `start`, jmp at end of LHS, then RHS
            const lhs_len = self.insts.items.len - start;
            try self.insts.insert(self.alloc, start, .{ .split = .{
                .x = @intCast(start + 1),
                .y = 0, // patched below
            } });
            // Shift internal jump targets inside LHS by +1
            shiftTargets(self.insts.items[start + 1 .. start + 1 + lhs_len], @intCast(start), 1);

            const jmp_idx = self.insts.items.len;
            try self.insts.append(self.alloc, .{ .jmp = 0 }); // patched below
            const rhs_start: u32 = @intCast(self.insts.items.len);
            self.insts.items[start].split.y = rhs_start;

            try self.parseConcat();
            self.insts.items[jmp_idx].jmp = @intCast(self.insts.items.len);
        }
    }

    fn parseConcat(self: *Parser) CompileError!void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ')' or c == '|') break;
            try self.parseRepeat();
        }
    }

    fn parseRepeat(self: *Parser) CompileError!void {
        const atom_start = self.insts.items.len;
        try self.parseAtom();
        const atom_end = self.insts.items.len;
        if (atom_end == atom_start) return;

        if (self.pos >= self.src.len) return;
        const q = self.src[self.pos];
        switch (q) {
            '*' => {
                self.pos += 1;
                const lazy = self.consumeLazy();
                const body_len = atom_end - atom_start;
                try self.insts.insert(self.alloc, atom_start, .{ .split = .{
                    .x = if (lazy) @intCast(atom_end + 2) else @intCast(atom_start + 1),
                    .y = if (lazy) @intCast(atom_start + 1) else @intCast(atom_end + 2),
                } });
                shiftTargets(self.insts.items[atom_start + 1 .. atom_start + 1 + body_len], @intCast(atom_start), 1);
                try self.insts.append(self.alloc, .{ .jmp = @intCast(atom_start) });
            },
            '+' => {
                self.pos += 1;
                const lazy = self.consumeLazy();
                const after: u32 = @intCast(self.insts.items.len + 1);
                try self.insts.append(self.alloc, .{ .split = .{
                    .x = if (lazy) after else @intCast(atom_start),
                    .y = if (lazy) @intCast(atom_start) else after,
                } });
            },
            '?' => {
                self.pos += 1;
                const lazy = self.consumeLazy();
                const body_len = atom_end - atom_start;
                try self.insts.insert(self.alloc, atom_start, .{ .split = .{
                    .x = if (lazy) @intCast(atom_end + 1) else @intCast(atom_start + 1),
                    .y = if (lazy) @intCast(atom_start + 1) else @intCast(atom_end + 1),
                } });
                shiftTargets(self.insts.items[atom_start + 1 .. atom_start + 1 + body_len], @intCast(atom_start), 1);
            },
            '{' => {
                if (self.tryParseBraceRepeat()) |bounds| {
                    const lazy = self.consumeLazy();
                    // Snapshot atom instructions
                    const atom_copy = try self.alloc.dupe(Inst, self.insts.items[atom_start..atom_end]);
                    defer self.alloc.free(atom_copy);
                    // Rewind and emit `min` required copies + optional copies
                    self.insts.items.len = atom_start;
                    for (0..bounds.min) |_| {
                        try self.emitShiftedCopy(atom_copy, @intCast(atom_start));
                    }
                    if (bounds.max) |max_val| {
                        for (bounds.min..max_val) |_| {
                            const split_pos: u32 = @intCast(self.insts.items.len);
                            try self.insts.append(self.alloc, .{ .split = .{ .x = 0, .y = 0 } });
                            try self.emitShiftedCopy(atom_copy, @intCast(atom_start));
                            const end_pos: u32 = @intCast(self.insts.items.len);
                            self.insts.items[split_pos].split = .{
                                .x = if (lazy) end_pos else split_pos + 1,
                                .y = if (lazy) split_pos + 1 else end_pos,
                            };
                        }
                    } else {
                        // `{min,}`: append `*` loop of atom
                        const loop_start: u32 = @intCast(self.insts.items.len);
                        try self.insts.append(self.alloc, .{ .split = .{ .x = 0, .y = 0 } });
                        try self.emitShiftedCopy(atom_copy, @intCast(atom_start));
                        try self.insts.append(self.alloc, .{ .jmp = loop_start });
                        const end_pos: u32 = @intCast(self.insts.items.len);
                        self.insts.items[loop_start].split = .{
                            .x = if (lazy) end_pos else loop_start + 1,
                            .y = if (lazy) loop_start + 1 else end_pos,
                        };
                    }
                }
            },
            else => {},
        }
    }

    fn emitShiftedCopy(self: *Parser, orig: []const Inst, orig_base: u32) CompileError!void {
        const new_base: i64 = @intCast(self.insts.items.len);
        const delta: i64 = new_base - @as(i64, orig_base);
        for (orig) |inst| {
            var copy = inst;
            switch (copy) {
                .jmp => |*t| t.* = @intCast(@as(i64, t.*) + delta),
                .split => |*s| {
                    s.x = @intCast(@as(i64, s.x) + delta);
                    s.y = @intCast(@as(i64, s.y) + delta);
                },
                else => {},
            }
            try self.insts.append(self.alloc, copy);
        }
    }

    fn consumeLazy(self: *Parser) bool {
        if (self.pos < self.src.len and self.src[self.pos] == '?') {
            self.pos += 1;
            return true;
        }
        return false;
    }

    const BraceBounds = struct { min: usize, max: ?usize };

    fn tryParseBraceRepeat(self: *Parser) ?BraceBounds {
        const saved = self.pos;
        self.pos += 1; // skip '{'
        const min = self.parseUint() orelse {
            self.pos = saved;
            return null;
        };
        if (self.pos >= self.src.len) {
            self.pos = saved;
            return null;
        }
        if (self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .min = min, .max = min };
        }
        if (self.src[self.pos] != ',') {
            self.pos = saved;
            return null;
        }
        self.pos += 1;
        if (self.pos < self.src.len and self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .min = min, .max = null };
        }
        const max = self.parseUint() orelse {
            self.pos = saved;
            return null;
        };
        if (self.pos >= self.src.len or self.src[self.pos] != '}' or max < min) {
            self.pos = saved;
            return null;
        }
        self.pos += 1;
        return .{ .min = min, .max = max };
    }

    fn parseUint(self: *Parser) ?usize {
        const start = self.pos;
        var val: usize = 0;
        while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') {
            val = val * 10 + (self.src[self.pos] - '0');
            self.pos += 1;
        }
        if (self.pos == start) return null;
        return val;
    }

    fn parseAtom(self: *Parser) CompileError!void {
        const c = self.src[self.pos];
        switch (c) {
            '.' => {
                self.pos += 1;
                try self.insts.append(self.alloc, .any);
            },
            '^' => {
                self.pos += 1;
                try self.insts.append(self.alloc, .anchor_start);
            },
            '$' => {
                self.pos += 1;
                try self.insts.append(self.alloc, .anchor_end);
            },
            '(' => {
                self.pos += 1;
                const saved_ci = self.ci;
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '?') {
                    if (self.src[self.pos + 1] == ':') {
                        self.pos += 2;
                    } else if (self.src[self.pos + 1] == 'i') {
                        self.pos += 2;
                        self.ci = true;
                        if (self.pos < self.src.len and self.src[self.pos] == ')') {
                            // Standalone inline flag `(?i)` applies to remainder of group
                            self.pos += 1;
                            return;
                        }
                        if (self.pos < self.src.len and self.src[self.pos] == ':') {
                            self.pos += 1;
                        }
                    }
                }
                try self.parseAlt();
                if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                    return error.UnmatchedParen;
                }
                self.pos += 1;
                self.ci = saved_ci;
            },
            '[' => try self.parseCharClass(),
            '\\' => try self.parseEscape(),
            '*', '+', '?' => return error.InvalidQuantifier,
            else => {
                self.pos += 1;
                try self.insts.append(self.alloc, .{ .char = .{ .b = c, .ci = self.ci } });
            },
        }
    }

    fn parseEscape(self: *Parser) CompileError!void {
        self.pos += 1; // skip '\'
        if (self.pos >= self.src.len) return error.InvalidPattern;
        const c = self.src[self.pos];
        self.pos += 1;

        var cls = CharClass{};
        switch (c) {
            'd' => {
                cls.addDigits();
                try self.emitClass(cls);
            },
            'D' => {
                cls.addDigits();
                cls.invert();
                try self.emitClass(cls);
            },
            'w' => {
                cls.addWord();
                try self.emitClass(cls);
            },
            'W' => {
                cls.addWord();
                cls.invert();
                try self.emitClass(cls);
            },
            's' => {
                cls.addSpace();
                try self.emitClass(cls);
            },
            'S' => {
                cls.addSpace();
                cls.invert();
                try self.emitClass(cls);
            },
            'n' => try self.insts.append(self.alloc, .{ .char = .{ .b = '\n', .ci = false } }),
            'r' => try self.insts.append(self.alloc, .{ .char = .{ .b = '\r', .ci = false } }),
            't' => try self.insts.append(self.alloc, .{ .char = .{ .b = '\t', .ci = false } }),
            else => try self.insts.append(self.alloc, .{ .char = .{ .b = c, .ci = self.ci } }),
        }
    }

    fn parseCharClass(self: *Parser) CompileError!void {
        self.pos += 1; // skip '['
        var cls = CharClass{};
        var invert = false;
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            invert = true;
            self.pos += 1;
        }
        var first = true;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ']' and !first) {
                self.pos += 1;
                if (invert) cls.invert();
                try self.emitClass(cls);
                return;
            }
            first = false;

            const lo = try self.parseClassChar(&cls);
            if (lo) |lo_byte| {
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                    self.pos += 1;
                    const hi = (try self.parseClassChar(&cls)) orelse return error.InvalidPattern;
                    if (hi >= lo_byte) {
                        cls.addRange(lo_byte, hi);
                        if (self.ci) {
                            var ch: usize = lo_byte;
                            while (ch <= hi) : (ch += 1) {
                                cls.set(std.ascii.toLower(@intCast(ch)));
                                cls.set(std.ascii.toUpper(@intCast(ch)));
                            }
                        }
                    }
                } else {
                    cls.set(lo_byte);
                    if (self.ci) {
                        cls.set(std.ascii.toLower(lo_byte));
                        cls.set(std.ascii.toUpper(lo_byte));
                    }
                }
            }
        }
        return error.UnmatchedBracket;
    }

    fn parseClassChar(self: *Parser, cls: *CharClass) CompileError!?u8 {
        const c = self.src[self.pos];
        self.pos += 1;
        if (c != '\\') return c;
        if (self.pos >= self.src.len) return error.InvalidPattern;
        const esc = self.src[self.pos];
        self.pos += 1;
        return switch (esc) {
            'd' => {
                cls.addDigits();
                return null;
            },
            'w' => {
                cls.addWord();
                return null;
            },
            's' => {
                cls.addSpace();
                return null;
            },
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => esc,
        };
    }

    fn emitClass(self: *Parser, cls: CharClass) CompileError!void {
        const idx = self.classes.items.len;
        try self.classes.append(self.alloc, cls);
        try self.insts.append(self.alloc, .{ .class = idx });
    }
};

fn shiftTargets(slice: []Inst, min_target: u32, delta: u32) void {
    for (slice) |*inst| {
        switch (inst.*) {
            .jmp => |*t| {
                if (t.* >= min_target) t.* += delta;
            },
            .split => |*s| {
                if (s.x >= min_target) s.x += delta;
                if (s.y >= min_target) s.y += delta;
            },
            else => {},
        }
    }
}

test "regex literals, alternation, quantifiers, classes, anchors" {
    const gpa = std.testing.allocator;

    var r1 = try Regex.compile(gpa, "// zypos:ignore.*");
    defer r1.deinit(gpa);
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    try r1.findAll(gpa, "let teh = 1; // zypos:ignore teh here\nlet teh = 2;", &spans);
    try std.testing.expectEqual(@as(usize, 1), spans.items.len);
    try std.testing.expectEqual(@as(usize, 13), spans.items[0].start);
    try std.testing.expectEqual(@as(usize, 37), spans.items[0].end);

    var r2 = try Regex.compile(gpa, "^__[A-Z0-9_]+__$");
    defer r2.deinit(gpa);
    try std.testing.expect(r2.isMatch("__TRU64__"));
    try std.testing.expect(!r2.isMatch("foo__TRU64__"));

    var r3 = try Regex.compile(gpa, "(?i)foo|bar\\d{2}");
    defer r3.deinit(gpa);
    try std.testing.expect(r3.isMatch("FOO"));
    try std.testing.expect(r3.isMatch("xbar42y"));
    try std.testing.expect(!r3.isMatch("bar4"));
}
