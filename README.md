# zypos

A fast, pure-Zig source-code spell checker inspired by and dictionary-compatible with [`crate-ci/typos`](https://github.com/crate-ci/typos).

## Quick Start

```bash
zig build -Doptimize=ReleaseFast
./zig-out/bin/zypos .
```

Common commands:

```bash
zypos .                    # Check current directory
zypos -w .                 # Apply unambiguous fixes in-place
zypos --diff .             # Preview fixes as unified diff
zypos --format json .      # JSONLines output
zypos --dump-config        # Print effective resolved zypos.json
```

## Configuration (`zypos.json`)

```json
{
  "files": {
    "ignore-hidden": true,
    "extend-exclude": ["vendor/", "*.gen.zig"]
  },
  "default": {
    "locale": "en",
    "extend-words": { "teh": "teh" },
    "extend-identifiers": { "MyLegacyIdent": "MyLegacyIdent" },
    "extend-ignore-re": ["// zypos:ignore.*"]
  }
}
```

## Benchmarks

Measured with `hyperfine` on macOS (Apple M1, 8 cores), comparing `typos-cli 1.52.2` and `zypos` (`zig build -Doptimize=ReleaseFast`, Zig 0.17.1), both run with `--isolated` against warm filesystem cache (`--warmup 3` for `ripgrep`/`ruby`; `--warmup 2 --runs 5` for `dotnet`):

| Repository | Files (typos / zypos) | `typos` mean (RSS) | `zypos` mean (RSS) | Speedup |
|---|---:|---:|---:|---:|
| [`BurntSushi/ripgrep`](https://github.com/BurntSushi/ripgrep) (`3e85c6c`) | 207 / 212 | 43.1 ms (21.2 MiB) | 6.9 ms (4.4 MiB) | 6.2x |
| [`ruby/ruby`](https://github.com/ruby/ruby) (`962e77fa11`) | 11,784 / 11,794 | 673.7 ms (31.4 MiB) | 150.5 ms (25.1 MiB) | 4.5x |
| [`dotnet/dotnet`](https://github.com/dotnet/dotnet) (`7cce16d4322`) | 57,874 / 57,902 | 50.93 s (114.2 MiB) | 2.13 s (107.0 MiB) | 23.9x |

Dictionary lookup microbenchmark (`zig build bench-dict -Doptimize=ReleaseFast`, 50M lookups across 95,924 entries): `2.90 ns/lookup` (`344.4M lookups/sec`).

To reproduce against any directory:

```bash
./bench/run_bench.sh /path/to/repo
zig build bench-dict -Doptimize=ReleaseFast
```

## Upstream Spellings & Attribution

All built-in spelling and dialect data (`assets/upstream/words.csv`, `allowed.csv`, `english.csv`, and `varcon.txt`) is sourced directly from **[`crate-ci/typos`](https://github.com/crate-ci/typos)** (and its upstream VarCon/dictionary datasets).

To pull the latest upstream spelling updates and rebuild:

```bash
./tools/sync_upstream.sh
zig build test && zig build -Doptimize=ReleaseFast
```
