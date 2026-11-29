//! Microbenchmark for zypos SwissTable dictionary lookup throughput.
const std = @import("std");
const Io = std.Io;
const zypos = @import("zypos");

const realistic_words = [_][]const u8{
    "const",     "return",    "struct",    "function",   "allocator",
    "buffer",    "index",     "length",    "capacity",   "pointer",
    "string",    "slice",     "module",    "import",     "public",
    "private",   "static",    "inline",    "comptime",   "vector",
    "hashmap",   "table",     "bucket",    "header",     "offset",
    "config",    "parser",    "token",     "scanner",    "engine",
    "default",   "locale",    "format",    "output",     "writer",
    "reader",    "stream",    "system",    "thread",     "worker",
    "memory",    "arena",     "scratch",   "target",     "source",
    "binary",    "search",    "prefix",    "suffix",     "filter",
    "version",   "package",   "builder",   "context",    "result",
    "message",   "channel",   "process",   "network",    "socket",
    "request",   "handler",   "service",   "client",     "server",
    "session",   "storage",   "account",   "profile",    "setting",
    "enabled",   "disable",   "feature",   "support",    "testing",
    "compile",   "runtime",   "execute",   "control",    "command",
    "options",   "verbose",   "logging",   "metrics",    "counter",
    "summary",   "archive",   "extract",   "include",    "exclude",
    "pattern",   "matcher",   "segment",   "element",    "packing",
    "aligned",   "caching",   "latency",   "payload",    "teh", // 1% typo
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const dict = zypos.dict.Dictionary.initBuiltin(.en);

    const iterations: usize = 50_000_000;
    const n = realistic_words.len;

    const start = Io.Clock.awake.now(io);
    var hits: usize = 0;
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const w = realistic_words[i % n];
        if (dict.lookup(w)) |c| {
            hits += c.count;
        }
    }
    const elapsed_ns: u64 = @intCast(start.durationTo(Io.Clock.awake.now(io)).nanoseconds);
    std.mem.doNotOptimizeAway(hits);

    const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(iterations));
    const mops = (@as(f64, @floatFromInt(iterations)) / elapsed_s) / 1_000_000.0;

    var stdout_buf: [1024]u8 = undefined;
    var stdout_w: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_w.interface;
    try stdout.print(
        "dict_bench: {d} lookups in {d:.3}s -> {d:.2} ns/lookup ({d:.1}M lookups/sec, hits={d}, entries={d})\n",
        .{ iterations, elapsed_s, ns_per_op, mops, hits, dict.main_table.num_entries },
    );
    try stdout.flush();
}
