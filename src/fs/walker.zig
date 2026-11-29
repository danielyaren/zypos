//! Fast d_type-aware directory walker and lock-free batched multi-threaded file checker.
//! Uses reusable thread-local read/output buffers for zero per-file heap allocations.
const std = @import("std");
const Io = std.Io;
const ignore = @import("ignore.zig");
const dict = @import("../dict/lookup.zig");
const checker = @import("../engine/checker.zig");
const fixer = @import("../engine/fixer.zig");
const output = @import("../output/format.zig");

pub const WalkOptions = struct {
    hidden: bool = false,
    respect_ignore: bool = true,
    check_binary: bool = false,
    check_filename: bool = true,
    check_file: bool = true,
    threads: usize = 0,
    extra_exclude: []const ignore.Rule = &.{},
};

pub const RunOptions = struct {
    check_opts: checker.CheckOptions = .{},
    check_filename: bool = true,
    check_file: bool = true,
    write_changes: bool = false,
    show_diff: bool = false,
    fmt: output.Format = .long,
    threads: usize = 0,
};

/// Collect all non-ignored file paths under `root_paths` using d_type-aware traversal.
pub fn collectFiles(
    alloc: std.mem.Allocator,
    io: Io,
    root_paths: []const []const u8,
    opts: WalkOptions,
    out_files: *std.ArrayList([]const u8),
) !void {
    const cwd = Io.Dir.cwd();
    const base_scope = ignore.IgnoreScope{
        .parent = null,
        .base_rel = "",
        .rules = opts.extra_exclude,
    };

    for (root_paths) |raw_path| {
        const path = if (raw_path.len > 1 and raw_path[raw_path.len - 1] == '/')
            raw_path[0 .. raw_path.len - 1]
        else
            raw_path;

        var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                try out_files.append(alloc, path);
                continue;
            },
            else => return err,
        };
        defer dir.close(io);

        const display_prefix: []const u8 = if (std.mem.eql(u8, path, ".")) "" else path;
        try walkDir(alloc, io, dir, display_prefix, "", &base_scope, opts, out_files);
    }
}

fn loadDirIgnoreRules(
    alloc: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
) ![]ignore.Rule {
    const names = [_][]const u8{ ".gitignore", ".ignore", ".zyposignore" };
    var combined: std.ArrayList(ignore.Rule) = .empty;

    for (names) |name| {
        const content = dir.readFileAlloc(io, name, alloc, .limited(1024 * 1024)) catch continue;
        const parsed = try ignore.IgnoreScope.parseRules(alloc, content);
        try combined.appendSlice(alloc, parsed);
    }
    return combined.items;
}

fn walkDir(
    alloc: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    display_prefix: []const u8,
    rel_prefix: []const u8,
    parent_scope: *const ignore.IgnoreScope,
    opts: WalkOptions,
    out_files: *std.ArrayList([]const u8),
) !void {
    var local_scope = parent_scope.*;
    var scope_ptr: *const ignore.IgnoreScope = parent_scope;

    if (opts.respect_ignore) {
        const local_rules = try loadDirIgnoreRules(alloc, io, dir);
        if (local_rules.len > 0) {
            local_scope = .{
                .parent = parent_scope,
                .base_rel = rel_prefix,
                .rules = local_rules,
            };
            scope_ptr = &local_scope;
        }
    }

    var it = dir.iterateAssumeFirstIteration();
    while (try it.next(io)) |entry| {
        const name = entry.name;
        if (name.len == 0) continue;

        // Always skip .git directory
        if (std.mem.eql(u8, name, ".git")) continue;
        // Skip hidden files/directories unless --hidden
        if (!opts.hidden and name[0] == '.') continue;

        const is_dir = entry.kind == .directory;
        if (!is_dir and entry.kind != .file) continue;

        const rel_path = if (rel_prefix.len == 0)
            name
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ rel_prefix, name });

        if (scope_ptr.isIgnored(rel_path, name, is_dir)) {
            continue;
        }

        const display_path = if (display_prefix.len == 0)
            try alloc.dupe(u8, name)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ display_prefix, name });

        if (is_dir) {
            var sub = dir.openDir(io, name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            try walkDir(alloc, io, sub, display_path, rel_path, scope_ptr, opts, out_files);
        } else {
            if (!opts.check_binary and ignore.isDefaultSkippedFile(name)) {
                continue;
            }
            try out_files.append(alloc, display_path);
        }
    }
}

/// Read an entire file into a reusable buffer without stat() or per-file heap allocations.
fn readFileIntoReuseBuf(
    io: Io,
    path: []const u8,
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
) ![]const u8 {
    const cwd = Io.Dir.cwd();
    var file = try cwd.openFile(io, path, .{});
    defer file.close(io);

    buf.clearRetainingCapacity();
    if (buf.capacity < 65536) {
        try buf.ensureTotalCapacity(gpa, 65536);
    }

    var total: usize = 0;
    while (true) {
        if (total == buf.capacity) {
            try buf.ensureTotalCapacity(gpa, buf.capacity * 2);
        }
        buf.items.len = buf.capacity;
        var vecs = [_][]u8{buf.items[total..]};
        const n = file.readStreaming(io, &vecs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        total += n;
    }
    buf.items.len = total;
    return buf.items;
}

const WorkerResult = struct {
    output_buf: std.ArrayList(u8) = .empty,
    typo_count: usize = 0,
};

const SharedWork = struct {
    io: Io,
    files: []const []const u8,
    dictionary: *const dict.Dictionary,
    run_opts: RunOptions,
    next_idx: std.atomic.Value(usize),
    results: []WorkerResult,
    gpa: std.mem.Allocator,
};

const batch_size: usize = 4;

fn workerMain(shared: *SharedWork, worker_id: usize) void {
    // Each worker gets its own scratch buffers (zero cross-thread contention)
    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(shared.gpa);
    read_buf.ensureTotalCapacity(shared.gpa, 256 * 1024) catch {};

    var matches: std.ArrayList(checker.TypoMatch) = .empty;
    defer matches.deinit(shared.gpa);

    var out_buf: std.ArrayList(u8) = .empty;
    var local_typos: usize = 0;

    var fmt_scratch: [8192]u8 = undefined;
    const opts = shared.run_opts;
    const cwd = Io.Dir.cwd();

    while (true) {
        const start = shared.next_idx.fetchAdd(batch_size, .monotonic);
        if (start >= shared.files.len) break;
        const end = @min(start + batch_size, shared.files.len);

        for (shared.files[start..end]) |path| {
            matches.clearRetainingCapacity();

            if (opts.check_filename) {
                checker.checkFilename(
                    shared.gpa,
                    path,
                    shared.dictionary,
                    opts.check_opts,
                    &matches,
                ) catch {};
            }

            var file_data: ?[]const u8 = null;
            if (opts.check_file) {
                if (readFileIntoReuseBuf(shared.io, path, shared.gpa, &read_buf)) |data| {
                    file_data = data;
                    checker.checkBuffer(
                        shared.gpa,
                        data,
                        shared.dictionary,
                        opts.check_opts,
                        &matches,
                    ) catch {};
                } else |_| {}
            }

            if (matches.items.len == 0) continue;

            if (opts.write_changes) {
                if (file_data) |data| {
                    if (fixer.applyFixes(shared.gpa, data, matches.items)) |res| {
                        defer shared.gpa.free(res.fixed);
                        if (res.num_fixed > 0) {
                            cwd.writeFile(shared.io, .{ .sub_path = path, .data = res.fixed }) catch {};
                        }
                        // Still report ambiguous or filename typos that could not be auto-fixed
                        for (matches.items) |m| {
                            if (m.line_num == 0 or m.corrections.single() == null) {
                                local_typos += 1;
                                if (opts.fmt != .silent) {
                                    var w: Io.Writer = .fixed(&fmt_scratch);
                                    output.writeMatch(&w, opts.fmt, path, m) catch continue;
                                    out_buf.appendSlice(shared.gpa, w.buffered()) catch {};
                                }
                            }
                        }
                    } else |_| {}
                }
            } else if (opts.show_diff) {
                local_typos += matches.items.len;
                var w: Io.Writer = .fixed(&fmt_scratch);
                if (fixer.writeUnifiedDiff(&w, path, matches.items)) |_| {
                    out_buf.appendSlice(shared.gpa, w.buffered()) catch {};
                } else |_| {}
            } else {
                local_typos += matches.items.len;
                if (opts.fmt != .silent) {
                    for (matches.items) |m| {
                        var w: Io.Writer = .fixed(&fmt_scratch);
                        output.writeMatch(&w, opts.fmt, path, m) catch continue;
                        out_buf.appendSlice(shared.gpa, w.buffered()) catch {};
                    }
                }
            }
        }
    }

    shared.results[worker_id] = .{
        .output_buf = out_buf,
        .typo_count = local_typos,
    };
}

/// Check all files in parallel across `run_opts.threads` (0 = auto CPU count).
/// Writes formatted output to `stdout` and returns total typos found.
pub fn runParallelCheck(
    gpa: std.mem.Allocator,
    io: Io,
    files: []const []const u8,
    dictionary: *const dict.Dictionary,
    run_opts: RunOptions,
    stdout: *Io.Writer,
) !usize {
    if (files.len == 0) return 0;

    const cpu_count = std.Thread.getCpuCount() catch 4;
    var num_threads = if (run_opts.threads == 0) cpu_count else run_opts.threads;
    if (num_threads < 1) num_threads = 1;
    const max_useful = (files.len + batch_size - 1) / batch_size;
    if (num_threads > max_useful) num_threads = max_useful;

    const results = try gpa.alloc(WorkerResult, num_threads);
    defer {
        for (results) |*r| r.output_buf.deinit(gpa);
        gpa.free(results);
    }
    for (results) |*r| r.* = .{};

    var shared = SharedWork{
        .io = io,
        .files = files,
        .dictionary = dictionary,
        .run_opts = run_opts,
        .next_idx = .init(0),
        .results = results,
        .gpa = gpa,
    };

    if (num_threads == 1) {
        workerMain(&shared, 0);
    } else {
        const handles = try gpa.alloc(std.Thread, num_threads - 1);
        defer gpa.free(handles);

        var spawned: usize = 0;
        for (0..num_threads - 1) |i| {
            handles[i] = std.Thread.spawn(.{}, workerMain, .{ &shared, i + 1 }) catch break;
            spawned += 1;
        }

        // Main thread participates as worker 0
        workerMain(&shared, 0);

        for (handles[0..spawned]) |t| {
            t.join();
        }
    }

    var total_typos: usize = 0;
    for (results) |r| {
        total_typos += r.typo_count;
        if (r.output_buf.items.len > 0) {
            try stdout.writeAll(r.output_buf.items);
        }
    }
    return total_typos;
}
