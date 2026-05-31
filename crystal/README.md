# ro-crystal — a spike / proof-of-concept (Crystal)

> ⚠️ **Experimental spike, not production code.** Companion to [`../spinel`](../spinel) —
> the *same* ro core (directory-as-database), built in [Crystal](https://crystal-lang.org)
> instead of Matz's Spinel, so the two can be compared head-to-head. Not wired
> into the gem.

## Why this exists

Crystal sits in the same "Spinel space" — clean Ruby-ish syntax, compiles to a
fast native binary, trivial C FFI — but it's **production-mature and batteries
included**. This spike tests what that buys you on the exact same task.

The punchline: where the Spinel build needed **three hand-written C FFI shims**
(directory listing, YAML, markdown — because Spinel's stdlib lacks all three),
Crystal needs **zero**. `Dir`, `YAML`, and `JSON` are standard library; markdown
is one shard (`markd`). Same features, ~⅓ the source, one language.

## Commands (identical to the spinel spike)

```
ro <root> ls [collection]            # list collections, or nodes in one
ro <root> get <collection>/<node>    # identity + merged attributes + assets
ro <root> json <collection>/<node>   # the same, as JSON
ro <root> render <collection>/<node> # node's markdown body -> HTML
ro <root> tree                       # the directory-as-database, visualized
```

Same scope as spinel P1–P4: dual-structure discovery (new + old, "new wins"),
YAML metadata, attribute merge (collection base + nested `attributes.{yml}`,
deeper wins), metadata-driven render context (`body:` file selection, `url:`
base override, relative asset-URL expansion), JSON output.

## Build

Requirements: `crystal` + `shards` (apt: `crystal shards`), a C toolchain.

```sh
shards install              # fetch markd
crystal build src/ro.cr -o ro --release
./ro <root> tree
```

## How it compares to the spinel spike

Measured on this machine, same fixtures (see `../SPINEL_PORT.md` §9 for the
full table):

|                        | spinel            | crystal           |
|------------------------|-------------------|-------------------|
| source you write       | 889 lines / 25.7 KB | **290 lines / 8.2 KB** |
| languages / files      | Ruby + 3 C shims (4 files) | **Crystal only (1 file)** |
| C shims needed         | 3 (dir/yaml/md)   | **0**             |
| binary size            | **0.07 MB** + 0.05 MB shims | 1.79 MB |
| render (each)          | **1.9 ms**        | 4.3 ms            |
| tree (each)            | **2.0 ms**        | 4.2 ms            |
| RSS                    | **1.9 MB**        | 4.1 MB            |
| memory safety          | manual (ASan-verified shims) | **GC, automatic** |
| maturity               | experimental      | **production**    |

**Read:** Spinel wins on raw footprint (tiny binary, less RAM, ~2× faster cold
start). Crystal wins on everything about *building and maintaining* it — a third
of the code, one language, no manual C/memory work, stdlib does the hard parts.
For a real tool today, Crystal is the pragmatic pick; Spinel is the bet on
"how small/fast can a Ruby-ish native binary get."
