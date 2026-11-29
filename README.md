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

## Upstream Spellings & Attribution

All built-in spelling and dialect data (`assets/upstream/words.csv`, `allowed.csv`, `english.csv`, and `varcon.txt`) is sourced directly from **[`crate-ci/typos`](https://github.com/crate-ci/typos)** (and its upstream VarCon/dictionary datasets).

To pull the latest upstream spelling updates and rebuild:

```bash
./tools/sync_upstream.sh
zig build test && zig build -Doptimize=ReleaseFast
```
