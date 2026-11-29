const std = @import("std");

pub const RuleKind = enum {
    exact_name,
    /// Pattern like `*.foo`, stored without the leading `*` (e.g. `.foo`).
    extension,
    glob,
};

pub const Rule = struct {
    pattern: []const u8,
    kind: RuleKind,
    negated: bool,
    dir_only: bool,
    anchored: bool,
};

pub const IgnoreScope = struct {
    parent: ?*const IgnoreScope = null,
    base_rel: []const u8 = "",
    rules: []const Rule = &.{},
    has_anchored: bool = false,

    pub fn rulesHaveAnchored(rules: []const Rule) bool {
        for (rules) |r| {
            if (r.anchored) return true;
        }
        return false;
    }

    pub fn parseRules(alloc: std.mem.Allocator, content: []const u8) ![]Rule {
        var list: std.ArrayList(Rule) = .empty;
        var line_it = std.mem.splitScalar(u8, content, '\n');

        while (line_it.next()) |raw_line| {
            var line = std.mem.trimEnd(u8, raw_line, "\r");
            while (line.len > 0 and line[line.len - 1] == ' ') {
                if (line.len >= 2 and line[line.len - 2] == '\\') break;
                line = line[0 .. line.len - 1];
            }
            if (line.len == 0 or line[0] == '#') continue;

            var negated = false;
            if (line[0] == '!') {
                negated = true;
                line = line[1..];
                if (line.len == 0) continue;
            } else if (line.len >= 2 and line[0] == '\\' and (line[1] == '#' or line[1] == '!')) {
                line = line[1..];
            }

            var dir_only = false;
            if (line.len > 0 and line[line.len - 1] == '/') {
                dir_only = true;
                line = line[0 .. line.len - 1];
                if (line.len == 0) continue;
            }

            var anchored = false;
            if (line[0] == '/') {
                anchored = true;
                line = line[1..];
                if (line.len == 0) continue;
            } else if (std.mem.indexOfScalar(u8, line, '/') != null) {
                anchored = true;
            }

            const has_wild = hasWildcard(line);
            const kind: RuleKind = if (!anchored and !has_wild)
                .exact_name
            else if (!anchored and line.len >= 2 and line[0] == '*' and !hasWildcard(line[1..]))
                .extension
            else
                .glob;

            const stored_pat = if (kind == .extension)
                try alloc.dupe(u8, line[1..])
            else
                try alloc.dupe(u8, line);

            try list.append(alloc, .{
                .pattern = stored_pat,
                .kind = kind,
                .negated = negated,
                .dir_only = dir_only,
                .anchored = anchored,
            });
        }

        return list.items;
    }

    /// Evaluates inner-to-outer and back-to-front so the deepest/latest matching rule wins immediately.
    pub fn isIgnored(self: *const IgnoreScope, rel_path: []const u8, basename: []const u8, is_dir: bool) bool {
        var cur: ?*const IgnoreScope = self;
        while (cur) |scope| : (cur = scope.parent) {
            if (scope.rules.len == 0) continue;

            var scope_rel: []const u8 = rel_path;
            if (scope.base_rel.len > 0) {
                if (std.mem.startsWith(u8, rel_path, scope.base_rel) and
                    rel_path.len > scope.base_rel.len and
                    rel_path[scope.base_rel.len] == '/')
                {
                    scope_rel = rel_path[scope.base_rel.len + 1 ..];
                }
            }

            var idx = scope.rules.len;
            while (idx > 0) {
                idx -= 1;
                const rule = scope.rules[idx];
                if (rule.dir_only and !is_dir) continue;
                const matched = switch (rule.kind) {
                    .exact_name => std.mem.eql(u8, basename, rule.pattern),
                    .extension => std.mem.endsWith(u8, basename, rule.pattern),
                    .glob => if (rule.anchored)
                        globMatch(rule.pattern, scope_rel)
                    else
                        globMatch(rule.pattern, basename),
                };
                if (matched) {
                    return !rule.negated;
                }
            }
        }
        return false;
    }
};

fn hasWildcard(s: []const u8) bool {
    for (s) |c| {
        if (c == '*' or c == '?' or c == '[' or c == '\\') return true;
    }
    return false;
}

pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    return globMatchInner(pattern, text);
}

fn globMatchInner(pat: []const u8, txt: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;

    while (pi < pat.len) {
        const pc = pat[pi];
        if (pc == '*') {
            if (pi + 1 < pat.len and pat[pi + 1] == '*') {
                pi += 2;
                if (pi < pat.len and pat[pi] == '/') {
                    pi += 1;
                    if (globMatchInner(pat[pi..], txt[ti..])) return true;
                    while (ti < txt.len) : (ti += 1) {
                        if (txt[ti] == '/') {
                            if (globMatchInner(pat[pi..], txt[ti + 1 ..])) return true;
                        }
                    }
                    return false;
                } else {
                    if (pi == pat.len) return true;
                    while (ti <= txt.len) : (ti += 1) {
                        if (globMatchInner(pat[pi..], txt[ti..])) return true;
                    }
                    return false;
                }
            }

            pi += 1;
            var k = ti;
            while (true) {
                if (globMatchInner(pat[pi..], txt[k..])) return true;
                if (k >= txt.len or txt[k] == '/') break;
                k += 1;
            }
            return false;
        }

        if (ti >= txt.len) return false;

        if (pc == '?') {
            if (txt[ti] == '/') return false;
            pi += 1;
            ti += 1;
        } else if (pc == '[') {
            const close = std.mem.indexOfScalarPos(u8, pat, pi + 1, ']') orelse {
                if (txt[ti] != '[') return false;
                pi += 1;
                ti += 1;
                continue;
            };
            const tc = txt[ti];
            if (tc == '/') return false;
            var ci = pi + 1;
            var invert = false;
            if (ci < close and (pat[ci] == '!' or pat[ci] == '^')) {
                invert = true;
                ci += 1;
            }
            var matched = false;
            while (ci < close) {
                if (ci + 2 < close and pat[ci + 1] == '-') {
                    if (tc >= pat[ci] and tc <= pat[ci + 2]) matched = true;
                    ci += 3;
                } else {
                    if (tc == pat[ci]) matched = true;
                    ci += 1;
                }
            }
            if (invert) matched = !matched;
            if (!matched) return false;
            pi = close + 1;
            ti += 1;
        } else {
            if (pc != txt[ti]) return false;
            pi += 1;
            ti += 1;
        }
    }

    return ti == txt.len;
}

fn packExt(comptime s: []const u8) u64 {
    comptime {
        std.debug.assert(s.len >= 1 and s.len <= 6);
    }
    var key: u64 = 0;
    for (s) |c| {
        key = (key << 8) | c;
    }
    return key;
}

pub fn isDefaultSkippedFile(basename: []const u8) bool {
    switch (basename.len) {
        6 => if (std.mem.eql(u8, basename, "go.sum")) return true,
        9 => if (std.mem.eql(u8, basename, "yarn.lock")) return true,
        10 => if (std.mem.eql(u8, basename, "Cargo.lock")) return true,
        11 => if (std.mem.eql(u8, basename, "poetry.lock")) return true,
        12 => if (std.mem.eql(u8, basename, "Gemfile.lock")) return true,
        13 => if (std.mem.eql(u8, basename, "composer.lock")) return true,
        14 => if (std.mem.eql(u8, basename, "pnpm-lock.yaml")) return true,
        17 => if (std.mem.eql(u8, basename, "package-lock.json")) return true,
        else => {},
    }

    const dot = std.mem.lastIndexOfScalar(u8, basename, '.') orelse return false;
    const ext = basename[dot + 1 ..];
    if (ext.len == 0 or ext.len > 6) return false;

    var key: u64 = 0;
    for (ext) |c| {
        const lc: u8 = if (c >= 'A' and c <= 'Z') c | 0x20 else c;
        key = (key << 8) | lc;
    }

    return switch (key) {
        packExt("png"),
        packExt("jpg"),
        packExt("jpeg"),
        packExt("gif"),
        packExt("webp"),
        packExt("ico"),
        packExt("bmp"),
        packExt("tiff"),
        packExt("pdf"),
        packExt("wasm"),
        packExt("o"),
        packExt("obj"),
        packExt("a"),
        packExt("lib"),
        packExt("so"),
        packExt("dylib"),
        packExt("dll"),
        packExt("exe"),
        packExt("bin"),
        packExt("zip"),
        packExt("gz"),
        packExt("tgz"),
        packExt("bz2"),
        packExt("xz"),
        packExt("zst"),
        packExt("tar"),
        packExt("7z"),
        packExt("rar"),
        packExt("jar"),
        packExt("war"),
        packExt("woff"),
        packExt("woff2"),
        packExt("ttf"),
        packExt("otf"),
        packExt("eot"),
        packExt("mp3"),
        packExt("mp4"),
        packExt("mov"),
        packExt("avi"),
        packExt("mkv"),
        packExt("wav"),
        packExt("flac"),
        packExt("ogg"),
        packExt("pyc"),
        packExt("pyo"),
        packExt("class"),
        packExt("sqlite"),
        packExt("db"),
        => true,
        else => false,
    };
}

test "gitignore exact, extension, glob, negation, and directory rules" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const rules = try IgnoreScope.parseRules(alloc,
        \\# comment
        \\*.o
        \\build/
        \\zig-out/
        \\!important.o
        \\docs/**/*.tmp
    );
    const scope = IgnoreScope{ .rules = rules };

    try std.testing.expect(scope.isIgnored("src/foo.o", "foo.o", false));
    try std.testing.expect(!scope.isIgnored("src/important.o", "important.o", false));
    try std.testing.expect(scope.isIgnored("build", "build", true));
    try std.testing.expect(!scope.isIgnored("build", "build", false));
    try std.testing.expect(scope.isIgnored("docs/a/b/c.tmp", "c.tmp", false));
    try std.testing.expect(!scope.isIgnored("src/main.zig", "main.zig", false));
}

test "nested ignore scopes and default skipped files" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const outer_rules = try IgnoreScope.parseRules(alloc, "*.log\nbuild/\n");
    const outer = IgnoreScope{
        .rules = outer_rules,
        .has_anchored = IgnoreScope.rulesHaveAnchored(outer_rules),
    };
    const inner_rules = try IgnoreScope.parseRules(alloc, "!keep.log\nsub/secret.txt\n");
    const inner = IgnoreScope{
        .parent = &outer,
        .base_rel = "pkg",
        .rules = inner_rules,
        .has_anchored = outer.has_anchored or IgnoreScope.rulesHaveAnchored(inner_rules),
    };

    try std.testing.expect(!outer.has_anchored);
    try std.testing.expect(inner.has_anchored);
    try std.testing.expect(inner.isIgnored("pkg/app.log", "app.log", false));
    try std.testing.expect(!inner.isIgnored("pkg/keep.log", "keep.log", false));
    try std.testing.expect(inner.isIgnored("pkg/sub/secret.txt", "secret.txt", false));
    try std.testing.expect(!inner.isIgnored("pkg/other/secret.txt", "secret.txt", false));

    try std.testing.expect(isDefaultSkippedFile("Cargo.lock"));
    try std.testing.expect(isDefaultSkippedFile("package-lock.json"));
    try std.testing.expect(isDefaultSkippedFile("logo.PNG"));
    try std.testing.expect(isDefaultSkippedFile("font.WOFF2"));
    try std.testing.expect(isDefaultSkippedFile("archive.7z"));
    try std.testing.expect(isDefaultSkippedFile("audio.mp3"));
    try std.testing.expect(!isDefaultSkippedFile("main.zig"));
    try std.testing.expect(!isDefaultSkippedFile("lib.rs"));
    try std.testing.expect(!isDefaultSkippedFile("README.txt"));
}
