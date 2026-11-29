const std = @import("std");
const Io = std.Io;
const zypos = @import("zypos");

const usage =
    \\zypos - fast source-code spell checker
    \\
    \\Usage: zypos [OPTIONS] [PATH]...
    \\
    \\Options:
    \\  -c, --config <PATH>     Load configuration from JSON file (default: zypos.json / .zypos.json)
    \\  --isolated              Ignore implicit configuration files
    \\  --dump-config           Print effective resolved configuration as JSON and exit
    \\  -w, --write-changes     Write unambiguous fixes directly to files (or stdout for stdin)
    \\  --diff                  Print unified diff of unambiguous fixes without modifying files
    \\  --format <FMT>          Output format: long, brief, json, silent [default: long]
    \\  --locale <LOCALE>       English locale: en, en-us, en-gb, en-ca, en-au [default: en]
    \\  -j, --threads <N>       Number of worker threads [default: auto]
    \\  --hidden                Search hidden files and directories
    \\  --no-ignore             Do not respect .gitignore / .ignore files
    \\  --binary                Check binary files
    \\  --no-check-filenames    Skip spell-checking file names
    \\  --files                 Print files that would be checked and exit
    \\  --identifiers           Print extracted identifiers and exit
    \\  --words                 Print split words and exit
    \\  -h, --help              Print help
    \\  -V, --version           Print version
    \\
;

const Mode = enum {
    check,
    files,
    identifiers,
    words,
    dump_config,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    var stdout_buffer: [32768]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;

    var fmt: zypos.Format = .long;
    var cli_locale: ?zypos.Locale = null;
    var cli_hidden: ?bool = null;
    var cli_binary: ?bool = null;
    var cli_check_filename: ?bool = null;
    var respect_ignore = true;
    var threads: usize = 0;
    var write_changes = false;
    var show_diff = false;
    var isolated = false;
    var config_path: ?[]const u8 = null;
    var mode: Mode = .check;
    var paths: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(usage);
            try stdout.flush();
            return @intFromEnum(zypos.ExitCode.clean);
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            try stdout.print("zypos {s}\n", .{zypos.version});
            try stdout.flush();
            return @intFromEnum(zypos.ExitCode.clean);
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--write-changes")) {
            write_changes = true;
        } else if (std.mem.eql(u8, arg, "--diff")) {
            show_diff = true;
        } else if (std.mem.eql(u8, arg, "--dump-config")) {
            mode = .dump_config;
        } else if (std.mem.eql(u8, arg, "--isolated")) {
            isolated = true;
        } else if (std.mem.eql(u8, arg, "--binary")) {
            cli_binary = true;
        } else if (std.mem.eql(u8, arg, "--hidden")) {
            cli_hidden = true;
        } else if (std.mem.eql(u8, arg, "--no-ignore")) {
            respect_ignore = false;
        } else if (std.mem.eql(u8, arg, "--no-check-filenames")) {
            cli_check_filename = false;
        } else if (std.mem.eql(u8, arg, "--files")) {
            mode = .files;
        } else if (std.mem.eql(u8, arg, "--identifiers")) {
            mode = .identifiers;
        } else if (std.mem.eql(u8, arg, "--words")) {
            mode = .words;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("error: --config requires a path\n");
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            }
            config_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            config_path = arg["--config=".len..];
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--threads")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("error: --threads requires a value\n");
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            }
            threads = std.fmt.parseInt(usize, args[i], 10) catch {
                try stderr.print("error: invalid thread count '{s}'\n", .{args[i]});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };
        } else if (std.mem.startsWith(u8, arg, "--threads=")) {
            const val = arg["--threads=".len..];
            threads = std.fmt.parseInt(usize, val, 10) catch {
                try stderr.print("error: invalid thread count '{s}'\n", .{val});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };
        } else if (std.mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("error: --format requires a value\n");
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            }
            fmt = zypos.Format.fromString(args[i]) orelse {
                try stderr.print("error: invalid format '{s}'\n", .{args[i]});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            const val = arg["--format=".len..];
            fmt = zypos.Format.fromString(val) orelse {
                try stderr.print("error: invalid format '{s}'\n", .{val});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };
        } else if (std.mem.eql(u8, arg, "--locale")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("error: --locale requires a value\n");
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            }
            cli_locale = zypos.Locale.fromString(args[i]) orelse {
                try stderr.print("error: invalid locale '{s}'\n", .{args[i]});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };
        } else if (std.mem.startsWith(u8, arg, "--locale=")) {
            const val = arg["--locale=".len..];
            cli_locale = zypos.Locale.fromString(val) orelse {
                try stderr.print("error: invalid locale '{s}'\n", .{val});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };
        } else if (std.mem.eql(u8, arg, "-")) {
            try paths.append(arena, arg);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try stderr.print("error: unknown option '{s}'\n", .{arg});
            try stderr.flush();
            return @intFromEnum(zypos.ExitCode.err);
        } else {
            try paths.append(arena, arg);
        }
    }

    var cfg = if (isolated and config_path == null)
        zypos.config.Config.init(arena)
    else
        zypos.config.Config.load(arena, io, config_path) catch |err| {
            try stderr.print("error: failed to load config: {s}\n", .{@errorName(err)});
            try stderr.flush();
            return @intFromEnum(zypos.ExitCode.err);
        };

    if (cli_locale) |l| cfg.locale = l;
    if (cli_hidden) |h| cfg.ignore_hidden = !h;
    if (cli_binary) |b| cfg.binary = b;
    if (cli_check_filename) |cf| cfg.check_filename = cf;

    if (mode == .dump_config) {
        try cfg.dumpJson(stdout);
        try stdout.flush();
        return @intFromEnum(zypos.ExitCode.clean);
    }

    if (paths.items.len == 0) {
        try paths.append(arena, ".");
    }

    var dictionary = zypos.dict.Dictionary.initBuiltin(cfg.locale);
    if (cfg.extend_words.count() > 0) {
        dictionary.extend_words = &cfg.extend_words;
    }

    const check_opts = zypos.checker.CheckOptions{
        .check_binary = cfg.binary,
        .need_line_text = (fmt == .long or show_diff),
        .extend_identifiers = if (cfg.extend_identifiers.count() > 0) &cfg.extend_identifiers else null,
        .ignore_re = cfg.ignore_re.items,
        .ignore_ident_re = cfg.ignore_ident_re.items,
    };

    const walk_opts = zypos.walker.WalkOptions{
        .hidden = !cfg.ignore_hidden,
        .respect_ignore = respect_ignore,
        .check_binary = cfg.binary,
        .check_filename = cfg.check_filename,
        .check_file = cfg.check_file,
        .threads = threads,
        .extra_exclude = cfg.exclude_rules,
    };

    var has_stdin = false;
    var fs_paths: std.ArrayList([]const u8) = .empty;
    for (paths.items) |p| {
        if (std.mem.eql(u8, p, "-")) {
            has_stdin = true;
        } else {
            try fs_paths.append(arena, p);
        }
    }

    var total_typos: usize = 0;

    if (has_stdin) {
        var stdin_buf: [16384]u8 = undefined;
        var stdin_reader = Io.File.stdin().readerStreaming(io, &stdin_buf);
        const data = try stdin_reader.interface.allocRemaining(arena, .unlimited);

        switch (mode) {
            .dump_config => unreachable,
            .files => try stdout.writeAll("-\n"),
            .identifiers => {
                var id_it = zypos.scanner.IdentifierIterator.init(data);
                while (id_it.next()) |ident| try stdout.print("{s}\n", .{ident.slice});
            },
            .words => {
                var id_it = zypos.scanner.IdentifierIterator.init(data);
                while (id_it.next()) |ident| {
                    var w_it = zypos.scanner.WordSplitter.init(ident);
                    while (w_it.next()) |w| try stdout.print("{s}\n", .{w.slice});
                }
            },
            .check => {
                var matches: std.ArrayList(zypos.checker.TypoMatch) = .empty;
                if (cfg.check_file) {
                    try zypos.checker.checkBuffer(arena, data, &dictionary, check_opts, &matches);
                }
                if (write_changes) {
                    const res = try zypos.fixer.applyFixes(arena, data, matches.items);
                    try stdout.writeAll(res.fixed);
                    total_typos += res.num_skipped_ambiguous;
                } else if (show_diff) {
                    try zypos.fixer.writeUnifiedDiff(stdout, "-", matches.items);
                    total_typos += matches.items.len;
                } else {
                    for (matches.items) |m| {
                        try zypos.output.writeMatch(stdout, fmt, "-", m);
                    }
                    total_typos += matches.items.len;
                }
            },
        }
    }

    if (fs_paths.items.len > 0) {
        if (mode == .check) {
            total_typos += zypos.walker.runParallelWalkCheck(
                gpa,
                io,
                fs_paths.items,
                walk_opts,
                &dictionary,
                .{
                    .check_opts = check_opts,
                    .check_filename = cfg.check_filename,
                    .check_file = cfg.check_file,
                    .write_changes = write_changes,
                    .show_diff = show_diff,
                    .fmt = fmt,
                    .threads = threads,
                },
                stdout,
            ) catch |err| {
                try stderr.print("error: failed to walk path: {s}\n", .{@errorName(err)});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };
        } else {
            var collected_files: std.ArrayList([]const u8) = .empty;
            zypos.walker.collectFiles(arena, io, fs_paths.items, walk_opts, &collected_files) catch |err| {
                try stderr.print("error: failed to walk path: {s}\n", .{@errorName(err)});
                try stderr.flush();
                return @intFromEnum(zypos.ExitCode.err);
            };

            switch (mode) {
                .dump_config, .check => unreachable,
                .files => {
                    for (collected_files.items) |f| {
                        try stdout.print("{s}\n", .{f});
                    }
                },
                .identifiers, .words => {
                    const cwd = Io.Dir.cwd();
                    for (collected_files.items) |f| {
                        const data = cwd.readFileAlloc(io, f, arena, .unlimited) catch continue;
                        var id_it = zypos.scanner.IdentifierIterator.init(data);
                        while (id_it.next()) |ident| {
                            if (mode == .identifiers) {
                                try stdout.print("{s}\n", .{ident.slice});
                            } else {
                                var w_it = zypos.scanner.WordSplitter.init(ident);
                                while (w_it.next()) |w| try stdout.print("{s}\n", .{w.slice});
                            }
                        }
                    }
                },
            }
        }
    }

    try stdout.flush();
    if (total_typos > 0) {
        return @intFromEnum(zypos.ExitCode.typos_found);
    }
    return @intFromEnum(zypos.ExitCode.clean);
}

test "main imports zypos" {
    try std.testing.expect(zypos.version.len > 0);
}
