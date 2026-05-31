# ro-spinel — a spike / proof-of-concept

> ⚠️ **This is an experimental spike, not production code.** It explores porting
> `ro`'s core concept to [Matz's Spinel](https://github.com/matz/spinel), an
> experimental AOT Ruby→native compiler. It is intentionally **not** feature-1:1
> with the `ro` gem, it is **not** wired into the gem, and its API/CLI may change
> or be thrown away. The point is to learn whether the *directory-as-database*
> idea can become a single, very fast, standalone native binary.

## What it is

A native CLI compiled from a strict-subset Ruby program (`src/ro.rb`) plus three
small C FFI shims. It implements the heart of `ro`:

> a directory tree on disk **is** the database — collections are directories,
> nodes are metadata files (+ a sibling `assets/` dir), read-only and
> addressable as `collection/node`.

### Commands

```
ro <root> ls [collection]            # list collections, or nodes in one
ro <root> get <collection>/<node>    # node identity + merged attributes + assets
ro <root> json <collection>/<node>   # the same, as JSON (machine-readable)
ro <root> render <collection>/<node> # render the node's markdown body -> HTML
ro <root> tree                       # the directory-as-database, visualized
```

### What works

- **Dual-structure discovery** — new (`posts/foo.yml`) and old
  (`posts/foo/attributes.yml`) layouts, "new wins" for gradual migration.
- **YAML metadata** (via libyaml) — flat top-level maps, sequences flattened.
- **Attribute merge** — collection-level metadata is the base, a node's nested
  `attributes.{yml}` merges on top ("deeper/more specific wins").
- **Markdown → HTML** (via md4c, GitHub dialect).
- **Render context from metadata** — a `body:` key picks the file to render; a
  `url:` key overrides the asset URL base; relative `assets/...` refs in the
  HTML are rewritten to absolute, node-rooted URLs.
- **JSON output** — hand-rolled serializer (spinel has no JSON), validated
  against CRuby's `JSON.parse`.

### Why it's interesting (measured)

| operation                | native spike | CRuby baseline           | ratio  |
|--------------------------|-------------:|--------------------------|-------:|
| startup + walk a tree    |       1.4 ms | `require "ro"` 710 ms    | ~500×  |
| render a markdown body   |       1.9 ms | kramdown 212 ms          | ~110×  |
| resident memory          |      ~1.7 MB | ~52 MB                   | ~30×   |

(Native figures are the *whole* operation; baselines are minimal floors.)

## Architecture: fat FFI, thin Ruby

Spinel is a strict subset — no YAML, no markdown libs, **no directory listing**
(`Dir.entries`/`glob` don't exist), no metaprogramming, no nullable user
objects, no threads. So the gnarly parts live in C shims and the compiled Ruby
stays a simple, fast orchestration layer.

| shim            | C library      | why                                            |
|-----------------|----------------|------------------------------------------------|
| `ext/ro_dir.c`  | libc opendir   | spinel has no directory enumeration            |
| `ext/ro_md.c`   | md4c-html      | markdown→HTML (wraps md_html's callback API)   |
| `ext/ro_yaml.c` | libyaml        | YAML (flattens the event parser to a cursor)   |

Design notes, the phased plan, and the hard-won "spinel idioms for ro" (the
gotchas that cost the most time) are in [`../SPINEL_PORT.md`](../SPINEL_PORT.md).

## Memory discipline

The shims own and free **all** heap on every path; verified leak-free with
AddressSanitizer/LeakSanitizer (`make leakcheck`) and by watching RSS stay flat
over hundreds of runs. `ro_yaml` frees its input copy + every event + the parser
in `close()`; `ro_md` reuses a single process buffer (no per-call malloc) and
offers `ro_md_free()` to reclaim it.

## Build

Requirements:
- **spinel** built and on `PATH` (or pass `SPINEL=/path/to/spinel`). Build from
  <https://github.com/matz/spinel> with `make deps && make`.
- **libyaml** + headers (`libyaml-dev` / `yaml-0.1`)
- **md4c** + **md4c-html** + headers (`libmd4c-dev libmd4c-html0 libmd4c-html0-dev`)
- a C compiler

```sh
make                                   # -> ./ro
make run ARGS='/path/to/ro/root tree'
make leakcheck                         # ASan/LSan over the shims
make clean
```

If your spinel build doesn't bake an rpath into the binary, run it with the shim
dir on the loader path: `LD_LIBRARY_PATH=$PWD ./ro <root> tree`.

## Status

Spike milestones P1–P4 are done (walk, render, YAML meta + render context, JSON
+ merge). Not done / out of scope for now: the `.ro.rb` Ruby-DSL config (needs
`instance_eval`, which spinel lacks), hierarchical root/collection config,
`cat`, `$RO_ROOT` env default, and 1:1 parity with the gem's attribute model.
