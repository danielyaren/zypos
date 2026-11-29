const std = @import("std");
const Io = std.Io;
const ignore = @import("ignore.zig");
const dict = @import("../dict/lookup.zig");
const checker = @import("../engine/checker.zig");
const fixer = @import("../engine/fixer.zig");
const output = @import("../output/format.zig");
const scanner = @import("../tokenize/scanner.zig");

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

fn joinPathAlloc(alloc: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return alloc.dupe(u8, name);
    const out = try alloc.alloc(u8, prefix.len + 1 + name.len);
    @memcpy(out[0..prefix.len], prefix);
    out[prefix.len] = '/';
    @memcpy(out[prefix.len + 1 ..], name);
    return out;
}

fn joinPathBuf(buf: []u8, prefix: []const u8, name: []const u8) ?[]const u8 {
    if (prefix.len == 0) return name;
    if (prefix.len + 1 + name.len > buf.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    buf[prefix.len] = '/';
    @memcpy(buf[prefix.len + 1 ..][0..name.len], name);
    return buf[0 .. prefix.len + 1 + name.len];
}

const DirEntryMeta = struct {
    off: u32,
    len: u32,
    is_dir: bool,
};

fn loadDirIgnoreRulesPresent(
    alloc: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    has_gitignore: bool,
    has_ignore: bool,
    has_zyposignore: bool,
) ![]ignore.Rule {
    if (!has_gitignore and !has_ignore and !has_zyposignore) return &.{};
    const names = [_][]const u8{ ".gitignore", ".ignore", ".zyposignore" };
    const flags = [_]bool{ has_gitignore, has_ignore, has_zyposignore };
    var combined: std.ArrayList(ignore.Rule) = .empty;

    for (names, flags) |name, present| {
        if (!present) continue;
        const content = dir.readFileAlloc(io, name, alloc, .limited(1024 * 1024)) catch continue;
        const parsed = try ignore.IgnoreScope.parseRules(alloc, content);
        try combined.appendSlice(alloc, parsed);
    }
    return combined.items;
}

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
        .has_anchored = ignore.IgnoreScope.rulesHaveAnchored(opts.extra_exclude),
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
    var entries: std.ArrayList(DirEntryMeta) = .empty;
    defer entries.deinit(alloc);
    var names_buf: std.ArrayList(u8) = .empty;
    defer names_buf.deinit(alloc);

    var has_gitignore = false;
    var has_ignore = false;
    var has_zyposignore = false;

    var it = dir.iterateAssumeFirstIteration();
    while (try it.next(io)) |entry| {
        const name = entry.name;
        if (name.len == 0) continue;

        if (opts.respect_ignore) {
            if (std.mem.eql(u8, name, ".gitignore")) has_gitignore = true else if (std.mem.eql(u8, name, ".ignore")) has_ignore = true else if (std.mem.eql(u8, name, ".zyposignore")) has_zyposignore = true;
        }

        if (std.mem.eql(u8, name, ".git")) continue;
        if (!opts.hidden and name[0] == '.') continue;

        const is_dir = entry.kind == .directory;
        if (!is_dir and entry.kind != .file) continue;
        if (!is_dir and !opts.check_binary and ignore.isDefaultSkippedFile(name)) continue;

        const off: u32 = @intCast(names_buf.items.len);
        try names_buf.appendSlice(alloc, name);
        try entries.append(alloc, .{
            .off = off,
            .len = @intCast(name.len),
            .is_dir = is_dir,
        });
    }

    var local_scope = parent_scope.*;
    var scope_ptr: *const ignore.IgnoreScope = parent_scope;

    if (opts.respect_ignore and (has_gitignore or has_ignore or has_zyposignore)) {
        const local_rules = try loadDirIgnoreRulesPresent(alloc, io, dir, has_gitignore, has_ignore, has_zyposignore);
        if (local_rules.len > 0) {
            local_scope = .{
                .parent = parent_scope,
                .base_rel = rel_prefix,
                .rules = local_rules,
                .has_anchored = parent_scope.has_anchored or ignore.IgnoreScope.rulesHaveAnchored(local_rules),
            };
            scope_ptr = &local_scope;
        }
    }

    const Subdir = struct {
        name: []const u8,
        display_path: []const u8,
        rel_path: []const u8,
    };
    var subdirs: std.ArrayList(Subdir) = .empty;
    defer subdirs.deinit(alloc);

    var rel_stack: [4096]u8 = undefined;
    for (entries.items) |meta| {
        const name = names_buf.items[meta.off..][0..meta.len];
        const rel_path: []const u8 = if (meta.is_dir or scope_ptr.has_anchored)
            (joinPathBuf(&rel_stack, rel_prefix, name) orelse try joinPathAlloc(alloc, rel_prefix, name))
        else
            "";

        if (scope_ptr.isIgnored(rel_path, name, meta.is_dir)) {
            continue;
        }

        const display_path = try joinPathAlloc(alloc, display_prefix, name);
        if (meta.is_dir) {
            const rel_owned = if (rel_path.len > 0 and rel_path.ptr == &rel_stack)
                try alloc.dupe(u8, rel_path)
            else if (rel_path.len == 0)
                try alloc.dupe(u8, name)
            else
                rel_path;
            try subdirs.append(alloc, .{
                .name = try alloc.dupe(u8, name),
                .display_path = display_path,
                .rel_path = rel_owned,
            });
        } else {
            try out_files.append(alloc, display_path);
        }
    }

    for (subdirs.items) |sd| {
        var sub = dir.openDir(io, sd.name, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        try walkDir(alloc, io, sub, sd.display_path, sd.rel_path, scope_ptr, opts, out_files);
    }
}

fn readFileFromDirIntoReuseBuf(
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
) ![]const u8 {
    var file = try dir.openFile(io, sub_path, .{});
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

fn readFileIntoReuseBuf(
    io: Io,
    path: []const u8,
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
) ![]const u8 {
    return readFileFromDirIntoReuseBuf(io, Io.Dir.cwd(), path, gpa, buf);
}

const stream_flush_threshold: usize = 64 * 1024;
const max_retained_read_buf: usize = 4 * 1024 * 1024;
const max_retained_matches: usize = 4096;

const OutputSink = struct {
    stdout: *Io.Writer,
    mutex: *Io.Mutex,
    io: Io,

    fn flush(self: OutputSink, buf: *std.ArrayList(u8)) void {
        if (buf.items.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stdout.writeAll(buf.items) catch {};
        buf.clearRetainingCapacity();
    }

    fn maybeFlush(self: OutputSink, buf: *std.ArrayList(u8)) void {
        if (buf.items.len >= stream_flush_threshold) {
            self.flush(buf);
        }
    }
};

fn emitOrApplyMatches(
    gpa: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    display_path: []const u8,
    file_data: ?[]const u8,
    matches: []const checker.TypoMatch,
    opts: RunOptions,
    fmt_scratch: *[8192]u8,
    out_buf: *std.ArrayList(u8),
    sink: ?OutputSink,
    local_typos: *usize,
) void {
    if (matches.len == 0) return;

    if (opts.write_changes) {
        if (file_data) |data| {
            if (fixer.applyFixes(gpa, data, matches)) |res| {
                defer gpa.free(res.fixed);
                if (res.num_fixed > 0) {
                    dir.writeFile(io, .{ .sub_path = sub_path, .data = res.fixed }) catch {};
                }
                for (matches) |m| {
                    if (m.line_num == 0 or m.corrections.single() == null) {
                        local_typos.* += 1;
                        if (opts.fmt != .silent) {
                            var w: Io.Writer = .fixed(fmt_scratch);
                            output.writeMatch(&w, opts.fmt, display_path, m) catch continue;
                            out_buf.appendSlice(gpa, w.buffered()) catch {};
                            if (sink) |s| s.maybeFlush(out_buf);
                        }
                    }
                }
            } else |_| {}
        }
    } else if (opts.show_diff) {
        local_typos.* += matches.len;
        var w: Io.Writer = .fixed(fmt_scratch);
        if (fixer.writeUnifiedDiff(&w, display_path, matches)) |_| {
            out_buf.appendSlice(gpa, w.buffered()) catch {};
            if (sink) |s| s.maybeFlush(out_buf);
        } else |_| {}
    } else {
        local_typos.* += matches.len;
        if (opts.fmt != .silent) {
            for (matches) |m| {
                var w: Io.Writer = .fixed(fmt_scratch);
                output.writeMatch(&w, opts.fmt, display_path, m) catch continue;
                out_buf.appendSlice(gpa, w.buffered()) catch {};
                if (sink) |s| s.maybeFlush(out_buf);
            }
        }
    }
}

fn checkLargeFileParallel(
    gpa: std.mem.Allocator,
    data: []const u8,
    dictionary: *const dict.Dictionary,
    check_opts: checker.CheckOptions,
    num_threads: usize,
    out_matches: *std.ArrayList(checker.TypoMatch),
) !void {
    if (data.len == 0) return;
    if (!check_opts.check_binary and scanner.isBinary(data)) return;

    const min_chunk_bytes: usize = 256 * 1024;
    const num_chunks = @min(num_threads, @max(@as(usize, 1), data.len / min_chunk_bytes));
    if (num_chunks <= 1) {
        var chunk_opts = check_opts;
        chunk_opts.check_binary = true;
        try checker.checkBuffer(gpa, data, dictionary, chunk_opts, out_matches);
        return;
    }

    const ChunkState = struct {
        slice: []const u8,
        start_offset: usize,
        matches: std.ArrayList(checker.TypoMatch) = .empty,
        line_count: usize = 0,
    };

    const chunks = try gpa.alloc(ChunkState, num_chunks);
    defer {
        for (chunks) |*c| c.matches.deinit(gpa);
        gpa.free(chunks);
    }

    var prev_end: usize = 0;
    for (0..num_chunks) |k| {
        var end_off: usize = if (k + 1 == num_chunks) data.len else (data.len * (k + 1)) / num_chunks;
        if (end_off < prev_end) end_off = prev_end;
        while (end_off < data.len and end_off > 0 and data[end_off - 1] != '\n') : (end_off += 1) {}
        chunks[k] = .{
            .slice = data[prev_end..end_off],
            .start_offset = prev_end,
        };
        prev_end = end_off;
    }

    var chunk_opts = check_opts;
    chunk_opts.check_binary = true;

    const Runner = struct {
        fn run(chunk: *ChunkState, alloc: std.mem.Allocator, d: *const dict.Dictionary, opts: checker.CheckOptions) void {
            if (chunk.slice.len == 0) return;
            checker.checkBuffer(alloc, chunk.slice, d, opts, &chunk.matches) catch {};
            chunk.line_count = checker.countNewlinesSimd(chunk.slice);
        }
    };

    const handles = try gpa.alloc(std.Thread, num_chunks - 1);
    defer gpa.free(handles);

    var spawned: usize = 0;
    for (1..num_chunks) |k| {
        handles[spawned] = std.Thread.spawn(.{}, Runner.run, .{ &chunks[k], gpa, dictionary, chunk_opts }) catch break;
        spawned += 1;
    }

    Runner.run(&chunks[0], gpa, dictionary, chunk_opts);

    // If any threads failed to spawn, run their chunks on main thread.
    for (1 + spawned..num_chunks) |k| {
        Runner.run(&chunks[k], gpa, dictionary, chunk_opts);
    }

    for (handles[0..spawned]) |t| {
        t.join();
    }

    var base_line: usize = 0;
    for (chunks) |c| {
        for (c.matches.items) |m| {
            var adj = m;
            adj.line_num += base_line;
            adj.abs_offset += c.start_offset;
            try out_matches.append(gpa, adj);
        }
        base_line += c.line_count;
    }
}

const WorkerResult = struct {
    typo_count: usize = 0,
};

const DirJob = struct {
    dir_path: []const u8,
    display_prefix: []const u8,
    rel_prefix: []const u8,
    parent_scope: *const ignore.IgnoreScope,
    preopened_dir: ?Io.Dir = null,
    is_root: bool = false,
};

const FileBatchJob = struct {
    dir_path: []const u8,
    display_prefix: []const u8,
    filenames: []const []const u8,
};

const WalkTask = union(enum) {
    dir: DirJob,
    file_batch: FileBatchJob,
};

const WalkShared = struct {
    io: Io,
    gpa: std.mem.Allocator,
    dictionary: *const dict.Dictionary,
    walk_opts: WalkOptions,
    run_opts: RunOptions,
    num_threads: usize,
    stdout: *Io.Writer,
    stdout_mutex: Io.Mutex = .init,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    tasks: std.ArrayList(WalkTask) = .empty,
    head: usize = 0,
    pending_tasks: usize = 0,
    results: []WorkerResult,
    worker_arenas: []std.heap.ArenaAllocator,

    fn popTask(self: *WalkShared) ?WalkTask {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        while (true) {
            if (self.head < self.tasks.items.len) {
                const t = self.tasks.items[self.head];
                self.head += 1;
                if (self.head == self.tasks.items.len) {
                    self.tasks.clearRetainingCapacity();
                    self.head = 0;
                }
                return t;
            }
            if (self.pending_tasks == 0) return null;
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
    }

    fn finishTaskAndPush(self: *WalkShared, new_tasks: []const WalkTask) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.pending_tasks -= 1;
        if (new_tasks.len > 0) {
            self.tasks.appendSlice(self.gpa, new_tasks) catch {};
            self.pending_tasks += new_tasks.len;
            if (new_tasks.len == 1) {
                self.cond.signal(self.io);
            } else {
                self.cond.broadcast(self.io);
            }
        } else if (self.pending_tasks == 0) {
            self.cond.broadcast(self.io);
        }
    }

    fn pushOnly(self: *WalkShared, new_tasks: []const WalkTask) void {
        if (new_tasks.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.tasks.appendSlice(self.gpa, new_tasks) catch {};
        self.pending_tasks += new_tasks.len;
        if (new_tasks.len == 1) {
            self.cond.signal(self.io);
        } else {
            self.cond.broadcast(self.io);
        }
    }

    fn finishTaskOnly(self: *WalkShared) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.pending_tasks -= 1;
        if (self.pending_tasks == 0) {
            self.cond.broadcast(self.io);
        }
    }
};

const dir_file_batch_size: usize = 32;

fn checkFileInDir(
    shared: *WalkShared,
    dir: Io.Dir,
    name: []const u8,
    display_prefix: []const u8,
    read_buf: *std.ArrayList(u8),
    matches: *std.ArrayList(checker.TypoMatch),
    fmt_scratch: *[8192]u8,
    out_buf: *std.ArrayList(u8),
    sink: OutputSink,
    local_typos: *usize,
    path_fallback_alloc: std.mem.Allocator,
) void {
    var path_stack: [4096]u8 = undefined;
    const display_path = joinPathBuf(&path_stack, display_prefix, name) orelse
        (joinPathAlloc(path_fallback_alloc, display_prefix, name) catch name);

    matches.clearRetainingCapacity();

    if (shared.run_opts.check_filename) {
        checker.checkFilename(
            shared.gpa,
            display_path,
            shared.dictionary,
            shared.run_opts.check_opts,
            matches,
        ) catch {};
    }

    var file_data: ?[]const u8 = null;
    if (shared.run_opts.check_file) {
        if (readFileFromDirIntoReuseBuf(shared.io, dir, name, shared.gpa, read_buf)) |data| {
            file_data = data;
            checker.checkBuffer(
                shared.gpa,
                data,
                shared.dictionary,
                shared.run_opts.check_opts,
                matches,
            ) catch {};
        } else |_| {}
    }

    emitOrApplyMatches(
        shared.gpa,
        shared.io,
        dir,
        name,
        display_path,
        file_data,
        matches.items,
        shared.run_opts,
        fmt_scratch,
        out_buf,
        sink,
        local_typos,
    );

    if (read_buf.capacity > max_retained_read_buf) read_buf.clearAndFree(shared.gpa);
    if (matches.capacity > max_retained_matches) matches.clearAndFree(shared.gpa);
}

fn walkWorkerMain(shared: *WalkShared, worker_id: usize) void {
    const worker_alloc = shared.worker_arenas[worker_id].allocator();

    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(shared.gpa);
    read_buf.ensureTotalCapacity(shared.gpa, 65536) catch {};

    var matches: std.ArrayList(checker.TypoMatch) = .empty;
    defer matches.deinit(shared.gpa);

    var dir_entries: std.ArrayList(DirEntryMeta) = .empty;
    defer dir_entries.deinit(shared.gpa);
    var dir_names: std.ArrayList(u8) = .empty;
    defer dir_names.deinit(shared.gpa);

    var queued_tasks: std.ArrayList(WalkTask) = .empty;
    defer queued_tasks.deinit(shared.gpa);

    var local_files: std.ArrayList([]const u8) = .empty;
    defer local_files.deinit(shared.gpa);

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(shared.gpa);
    const sink = OutputSink{
        .stdout = shared.stdout,
        .mutex = &shared.stdout_mutex,
        .io = shared.io,
    };
    var local_typos: usize = 0;
    var fmt_scratch: [8192]u8 = undefined;

    const cwd = Io.Dir.cwd();
    const wopts = shared.walk_opts;

    while (shared.popTask()) |task| {
        switch (task) {
            .file_batch => |fb| {
                defer shared.finishTaskOnly();
                var dir = cwd.openDir(shared.io, fb.dir_path, .{}) catch continue;
                defer dir.close(shared.io);
                for (fb.filenames) |name| {
                    checkFileInDir(
                        shared,
                        dir,
                        name,
                        fb.display_prefix,
                        &read_buf,
                        &matches,
                        &fmt_scratch,
                        &out_buf,
                        sink,
                        &local_typos,
                        worker_alloc,
                    );
                }
            },
            .dir => |dj| {
                var dir = dj.preopened_dir orelse (cwd.openDir(shared.io, dj.dir_path, .{ .iterate = true }) catch {
                    shared.finishTaskOnly();
                    continue;
                });
                defer dir.close(shared.io);

                dir_entries.clearRetainingCapacity();
                dir_names.clearRetainingCapacity();
                queued_tasks.clearRetainingCapacity();
                local_files.clearRetainingCapacity();

                var has_gitignore = false;
                var has_ignore = false;
                var has_zyposignore = false;

                var it = dir.iterateAssumeFirstIteration();
                while (it.next(shared.io) catch null) |entry| {
                    const name = entry.name;
                    if (name.len == 0) continue;

                    if (wopts.respect_ignore) {
                        if (std.mem.eql(u8, name, ".gitignore")) has_gitignore = true else if (std.mem.eql(u8, name, ".ignore")) has_ignore = true else if (std.mem.eql(u8, name, ".zyposignore")) has_zyposignore = true;
                    }

                    if (std.mem.eql(u8, name, ".git")) continue;
                    if (!wopts.hidden and name[0] == '.') continue;

                    const is_dir = entry.kind == .directory;
                    if (!is_dir and entry.kind != .file) continue;
                    if (!is_dir and !wopts.check_binary and ignore.isDefaultSkippedFile(name)) continue;

                    const off: u32 = @intCast(dir_names.items.len);
                    dir_names.appendSlice(shared.gpa, name) catch continue;
                    dir_entries.append(shared.gpa, .{
                        .off = off,
                        .len = @intCast(name.len),
                        .is_dir = is_dir,
                    }) catch continue;
                }

                var scope_ptr: *const ignore.IgnoreScope = dj.parent_scope;
                if (wopts.respect_ignore and (has_gitignore or has_ignore or has_zyposignore)) {
                    const local_rules = loadDirIgnoreRulesPresent(
                        worker_alloc,
                        shared.io,
                        dir,
                        has_gitignore,
                        has_ignore,
                        has_zyposignore,
                    ) catch &.{};
                    if (local_rules.len > 0) {
                        const new_scope = worker_alloc.create(ignore.IgnoreScope) catch null;
                        if (new_scope) |ns| {
                            ns.* = .{
                                .parent = dj.parent_scope,
                                .base_rel = dj.rel_prefix,
                                .rules = local_rules,
                                .has_anchored = dj.parent_scope.has_anchored or ignore.IgnoreScope.rulesHaveAnchored(local_rules),
                            };
                            scope_ptr = ns;
                        }
                    }
                }

                var rel_stack: [4096]u8 = undefined;
                var subdir_count: usize = 0;
                for (dir_entries.items) |meta| {
                    const name = dir_names.items[meta.off..][0..meta.len];
                    const rel_path: []const u8 = if (meta.is_dir or scope_ptr.has_anchored)
                        (joinPathBuf(&rel_stack, dj.rel_prefix, name) orelse (joinPathAlloc(worker_alloc, dj.rel_prefix, name) catch continue))
                    else
                        "";

                    if (scope_ptr.isIgnored(rel_path, name, meta.is_dir)) {
                        continue;
                    }

                    if (meta.is_dir) {
                        subdir_count += 1;
                        const child_dir_path = if (std.mem.eql(u8, dj.dir_path, "."))
                            (worker_alloc.dupe(u8, name) catch continue)
                        else
                            (joinPathAlloc(worker_alloc, dj.dir_path, name) catch continue);
                        const child_display = joinPathAlloc(worker_alloc, dj.display_prefix, name) catch continue;
                        const child_rel = if (rel_path.ptr == &rel_stack)
                            (worker_alloc.dupe(u8, rel_path) catch continue)
                        else if (rel_path.len == 0)
                            (worker_alloc.dupe(u8, name) catch continue)
                        else
                            rel_path;

                        queued_tasks.append(shared.gpa, .{ .dir = .{
                            .dir_path = child_dir_path,
                            .display_prefix = child_display,
                            .rel_prefix = child_rel,
                            .parent_scope = scope_ptr,
                        } }) catch {};
                    } else {
                        local_files.append(shared.gpa, name) catch {};
                    }
                }

                const flat_root_split = dj.is_root and subdir_count == 0 and
                    local_files.items.len > 1 and local_files.items.len <= 16 and shared.num_threads > 1;
                const local_limit: usize = if (shared.num_threads == 1)
                    local_files.items.len
                else if (flat_root_split)
                    1
                else
                    dir_file_batch_size;
                const chunk_sz: usize = if (flat_root_split) 1 else dir_file_batch_size;

                const local_take = @min(local_limit, local_files.items.len);
                if (local_files.items.len > local_take) {
                    var idx = local_take;
                    while (idx < local_files.items.len) {
                        const end = @min(idx + chunk_sz, local_files.items.len);
                        const slice = worker_alloc.alloc([]const u8, end - idx) catch break;
                        for (local_files.items[idx..end], 0..) |fname, j| {
                            slice[j] = worker_alloc.dupe(u8, fname) catch "";
                        }
                        queued_tasks.append(shared.gpa, .{ .file_batch = .{
                            .dir_path = dj.dir_path,
                            .display_prefix = dj.display_prefix,
                            .filenames = slice,
                        } }) catch {};
                        idx = end;
                    }
                }

                // Push child dirs and file batches BEFORE processing our own local files so other threads wake up immediately.
                shared.pushOnly(queued_tasks.items);

                for (local_files.items[0..local_take]) |name| {
                    checkFileInDir(
                        shared,
                        dir,
                        name,
                        dj.display_prefix,
                        &read_buf,
                        &matches,
                        &fmt_scratch,
                        &out_buf,
                        sink,
                        &local_typos,
                        worker_alloc,
                    );
                }

                shared.finishTaskOnly();
            },
        }
    }

    sink.flush(&out_buf);
    shared.results[worker_id] = .{
        .typo_count = local_typos,
    };
}

pub fn runParallelWalkCheck(
    gpa: std.mem.Allocator,
    io: Io,
    root_paths: []const []const u8,
    walk_opts: WalkOptions,
    dictionary: *const dict.Dictionary,
    run_opts: RunOptions,
    stdout: *Io.Writer,
) !usize {
    if (root_paths.len == 0) return 0;

    const cpu_count = std.Thread.getCpuCount() catch 4;
    var num_threads = if (run_opts.threads == 0) cpu_count else run_opts.threads;
    if (num_threads < 1) num_threads = 1;

    const cwd = Io.Dir.cwd();
    const base_scope = ignore.IgnoreScope{
        .parent = null,
        .base_rel = "",
        .rules = walk_opts.extra_exclude,
        .has_anchored = ignore.IgnoreScope.rulesHaveAnchored(walk_opts.extra_exclude),
    };

    const RootDir = struct {
        dir: Io.Dir,
        dir_path: []const u8,
        display_prefix: []const u8,
    };

    var root_dirs: std.ArrayList(RootDir) = .empty;
    defer root_dirs.deinit(gpa);
    errdefer {
        for (root_dirs.items) |*rd| rd.dir.close(io);
    }

    var explicit_files: std.ArrayList([]const u8) = .empty;
    defer explicit_files.deinit(gpa);

    for (root_paths) |raw_path| {
        const path = if (raw_path.len > 1 and raw_path[raw_path.len - 1] == '/')
            raw_path[0 .. raw_path.len - 1]
        else
            raw_path;

        const dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                try explicit_files.append(gpa, path);
                continue;
            },
            else => return err,
        };
        try root_dirs.append(gpa, .{
            .dir = dir,
            .dir_path = path,
            .display_prefix = if (std.mem.eql(u8, path, ".")) "" else path,
        });
    }

    var total_typos: usize = 0;

    var stdout_mutex: Io.Mutex = .init;
    const sink = OutputSink{
        .stdout = stdout,
        .mutex = &stdout_mutex,
        .io = io,
    };

    // Handle explicit file paths (supports large-file chunk parallelism)
    if (explicit_files.items.len > 0) {
        var read_buf: std.ArrayList(u8) = .empty;
        defer read_buf.deinit(gpa);
        var matches: std.ArrayList(checker.TypoMatch) = .empty;
        defer matches.deinit(gpa);
        var out_buf: std.ArrayList(u8) = .empty;
        defer out_buf.deinit(gpa);
        var fmt_scratch: [8192]u8 = undefined;

        for (explicit_files.items) |path| {
            matches.clearRetainingCapacity();
            if (run_opts.check_filename) {
                try checker.checkFilename(gpa, path, dictionary, run_opts.check_opts, &matches);
            }
            var file_data: ?[]const u8 = null;
            if (run_opts.check_file) {
                if (readFileIntoReuseBuf(io, path, gpa, &read_buf)) |data| {
                    file_data = data;
                    if (data.len >= 512 * 1024 and num_threads > 1 and run_opts.check_opts.ignore_re.len == 0) {
                        try checkLargeFileParallel(gpa, data, dictionary, run_opts.check_opts, num_threads, &matches);
                    } else {
                        try checker.checkBuffer(gpa, data, dictionary, run_opts.check_opts, &matches);
                    }
                } else |_| {}
            }
            emitOrApplyMatches(
                gpa,
                io,
                cwd,
                path,
                path,
                file_data,
                matches.items,
                run_opts,
                &fmt_scratch,
                &out_buf,
                sink,
                &total_typos,
            );
            if (read_buf.capacity > max_retained_read_buf) read_buf.clearAndFree(gpa);
            if (matches.capacity > max_retained_matches) matches.clearAndFree(gpa);
        }
        sink.flush(&out_buf);
    }

    if (root_dirs.items.len == 0) return total_typos;

    const results = try gpa.alloc(WorkerResult, num_threads);
    defer gpa.free(results);
    for (results) |*r| r.* = .{};

    const worker_arenas = try gpa.alloc(std.heap.ArenaAllocator, num_threads);
    defer {
        for (worker_arenas) |*a| a.deinit();
        gpa.free(worker_arenas);
    }
    for (worker_arenas) |*a| a.* = std.heap.ArenaAllocator.init(gpa);

    var shared = WalkShared{
        .io = io,
        .gpa = gpa,
        .dictionary = dictionary,
        .walk_opts = walk_opts,
        .run_opts = run_opts,
        .num_threads = num_threads,
        .stdout = stdout,
        .results = results,
        .worker_arenas = worker_arenas,
    };
    defer shared.tasks.deinit(gpa);

    try shared.tasks.ensureTotalCapacity(gpa, root_dirs.items.len);
    for (root_dirs.items) |rd| {
        shared.tasks.appendAssumeCapacity(.{ .dir = .{
            .dir_path = rd.dir_path,
            .display_prefix = rd.display_prefix,
            .rel_prefix = "",
            .parent_scope = &base_scope,
            .preopened_dir = rd.dir,
            .is_root = true,
        } });
    }
    shared.pending_tasks = root_dirs.items.len;
    // Ownership of preopened dir handles moved into shared.tasks; clear root_dirs so errdefer doesn't double-close.
    root_dirs.clearRetainingCapacity();

    if (num_threads == 1) {
        walkWorkerMain(&shared, 0);
    } else {
        const handles = try gpa.alloc(std.Thread, num_threads - 1);
        defer gpa.free(handles);

        var spawned: usize = 0;
        for (0..num_threads - 1) |i| {
            handles[i] = std.Thread.spawn(.{}, walkWorkerMain, .{ &shared, i + 1 }) catch break;
            spawned += 1;
        }

        walkWorkerMain(&shared, 0);

        for (handles[0..spawned]) |t| {
            t.join();
        }
    }

    for (results) |r| {
        total_typos += r.typo_count;
    }
    return total_typos;
}

const batch_size: usize = 4;

const SharedWork = struct {
    io: Io,
    files: []const []const u8,
    dictionary: *const dict.Dictionary,
    run_opts: RunOptions,
    next_idx: std.atomic.Value(usize),
    stdout: *Io.Writer,
    stdout_mutex: Io.Mutex = .init,
    results: []WorkerResult,
    gpa: std.mem.Allocator,
};

fn workerMain(shared: *SharedWork, worker_id: usize) void {
    var read_buf: std.ArrayList(u8) = .empty;
    defer read_buf.deinit(shared.gpa);
    read_buf.ensureTotalCapacity(shared.gpa, 256 * 1024) catch {};

    var matches: std.ArrayList(checker.TypoMatch) = .empty;
    defer matches.deinit(shared.gpa);

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(shared.gpa);
    const sink = OutputSink{
        .stdout = shared.stdout,
        .mutex = &shared.stdout_mutex,
        .io = shared.io,
    };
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

            emitOrApplyMatches(
                shared.gpa,
                shared.io,
                cwd,
                path,
                path,
                file_data,
                matches.items,
                opts,
                &fmt_scratch,
                &out_buf,
                sink,
                &local_typos,
            );
            if (read_buf.capacity > max_retained_read_buf) read_buf.clearAndFree(shared.gpa);
            if (matches.capacity > max_retained_matches) matches.clearAndFree(shared.gpa);
        }
    }

    sink.flush(&out_buf);
    shared.results[worker_id] = .{
        .typo_count = local_typos,
    };
}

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
    defer gpa.free(results);
    for (results) |*r| r.* = .{};

    var shared = SharedWork{
        .io = io,
        .files = files,
        .dictionary = dictionary,
        .run_opts = run_opts,
        .next_idx = .init(0),
        .stdout = stdout,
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

        workerMain(&shared, 0);

        for (handles[0..spawned]) |t| {
            t.join();
        }
    }

    var total_typos: usize = 0;
    for (results) |r| {
        total_typos += r.typo_count;
    }
    return total_typos;
}
