//! Fast hierarchical .gitignore / .ignore / .zyposignore matcher.
//! Pre-classifies rules into O(1) exact-name, suffix/extension, or iterative glob matchers.
const std = @import("std");

pub const RuleKind = enum {
    exact_name,
    extension, // pattern like "*.foo" matching basename suffix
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
    /// Relative directory prefix where this scope's ignore file lives ("" for root).
    base_rel: []const u8 = "",
    rules: []const Rule = &.{},

    /// Parse a .gitignore / .ignore file into a slice of Rules (allocated in `alloc`).
    pub fn parseRules(alloc: std.mem.Allocator, content: []const u8) ![]Rule {
        var list: std.ArrayList(Rule) = .empty;
        var line_it = std.mem.splitScalar(u8, content, '\n');

        while (line_it.next()) |raw_line| {
            var line = std.mem.trimEnd(u8, raw_line, "\r");
            // Trim unescaped trailing spaces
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
                try alloc.dupe(u8, line[1..]) // store ".ext" suffix directly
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

    /// Evaluate whether `rel_path` (relative to walk root, `/` separated) with `basename`
    /// is ignored. Walks from outermost (root) to innermost (local) so deeper rules and
    /// later rules override earlier ones (exact gitignore semantics).
    pub fn isIgnored(self: *const IgnoreScope, rel_path: []const u8, basename: []const u8, is_dir: bool) bool {
        // Collect chain up to 64 levels deep on stack
        var chain: [64]*const IgnoreScope = undefined;
        var depth: usize = 0;
        var cur: ?*const IgnoreScope = self;
        while (cur) |s| : (cur = s.parent) {
            if (depth < chain.len) {
                chain[depth] = s;
                depth += 1;
            }
        }

        var ignored = false;
        var idx = depth;
        while (idx > 0) {
            idx -= 1;
            const scope = chain[idx];
            // Compute path relative to this scope's base_rel
            const scope_rel: []const u8 = if (scope.base_rel.len == 0)
                rel_path
            else if (std.mem.startsWith(u8, rel_path, scope.base_rel) and
                rel_path.len > scope.base_rel.len and
                rel_path[scope.base_rel.len] == '/')
                rel_path[scope.base_rel.len + 1 ..]
            else
                rel_path;

            for (scope.rules) |rule| {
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
                    ignored = !rule.negated;
                }
            }
        }
        return ignored;
    }
};

fn hasWildcard(s: []const u8) bool {
    for (s) |c| {
        if (c == '*' or c == '?' or c == '[' or c == '\\') return true;
    }
    return false;
}

/// Fast glob matcher supporting `*` (non-`/`), `**` (any path), `?` (non-`/`), and `[...]`.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    return globMatchInner(pattern, text);
}

fn globMatchInner(pat: []const u8, txt: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;

    while (pi < pat.len) {
        const pc = pat[pi];
        if (pc == '*') {
            // Check for `**`
            if (pi + 1 < pat.len and pat[pi + 1] == '*') {
                pi += 2;
                // Optional `/` after `**`
                if (pi < pat.len and pat[pi] == '/') {
                    pi += 1;
                    // `**/` can match zero or more directories
                    if (globMatchInner(pat[pi..], txt[ti..])) return true;
                    while (ti < txt.len) : (ti += 1) {
                        if (txt[ti] == '/') {
                            if (globMatchInner(pat[pi..], txt[ti + 1 ..])) return true;
                        }
                    }
                    return false;
                } else {
                    // `**` at end matches everything
                    if (pi == pat.len) return true;
                    while (ti <= txt.len) : (ti += 1) {
                        if (globMatchInner(pat[pi..], txt[ti..])) return true;
                    }
                    return false;
                }
            }

            // Single `*`: matches any run of non-`/` chars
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

/// Fast built-in skip check for known non-text binary / lockfile names & extensions,
/// avoiding unnecessary open() syscalls.
pub fn isDefaultSkippedFile(basename: []const u8) bool {
    // Lockfiles (matching typos default behavior)
    if (std.mem.eql(u8, basename, "Cargo.lock") or
        std.mem.eql(u8, basename, "package-lock.json") or
        std.mem.eql(u8, basename, "yarn.lock") or
        std.mem.eql(u8, basename, "pnpm-lock.yaml") or
        std.mem.eql(u8, basename, "go.sum") or
        std.mem.eql(u8, basename, "Gemfile.lock") or
        std.mem.eql(u8, basename, "poetry.lock") or
        std.mem.eql(u8, basename, "composer.lock"))
    {
        return true;
    }

    const dot = std.mem.lastIndexOfScalar(u8, basename, '.') orelse return false;
    const ext = basename[dot + 1 ..];
    if (ext.len == 0 or ext.len > 6) return false;

    const skip_exts = [_][]const u8{
        "png",   "jpg",   "jpeg",  "gif",   "webp", "ico",   "bmp",   "tiff",
        "pdf",   "wasm",  "o",     "obj",   "a",    "lib",   "so",    "dylib",
        "dll",   "exe",   "bin",   "zip",   "gz",   "tgz",   "bz2",   "xz",
        "zst",   "tar",   "7z",    "rar",   "jar",  "war",   "woff",  "woff2",
        "ttf",   "otf",   "eot",   "mp3",   "mp4",  "mov",   "avi",   "mkv",
        "wav",   "flac",  "ogg",   "pyc",   "pyo",  "class", "sqlite", "db",
    };
    for (skip_exts) |se| {
        if (std.ascii.eqlIgnoreCase(ext, se)) return true;
    }
    return false;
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
