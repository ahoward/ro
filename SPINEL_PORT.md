# ro-spinel: porting `ro` to Matz's Spinel AOT compiler

> Status: **exploration / early port.** Goal: a single, fast, standalone native
> CLI binary that is both the **rendering engine** and the **interface** to a
> `ro` content tree — built by compiling Spinel-compatible Ruby to native code.

## 1. What we are actually porting

`ro`'s core concept is **not** its markdown pipeline or its Ruby config DSL.
It is this:

> **A directory tree on disk _is_ the database.** Collections are
> directories; nodes are metadata files (+ sibling asset dirs); everything is
> read-only, git-native, addressable (`collection/node`) and queryable.

That model is filesystem-walking + a metadata format + a query/render surface.
All three are well within Spinel's wheelhouse (`File`/`Dir`/`Regexp`/`Time` +
FFI + native speed). The port keeps the model and sheds the dynamic-Ruby sugar.

The reference model (from the parent gem) is three classes:

| Class        | Role                                             | ro source        |
|--------------|--------------------------------------------------|------------------|
| `Root`       | a `ro` directory; lists collections; `get(path)` | `lib/ro/root.rb`       |
| `Collection` | a subdir; lists/paginates nodes; `get(name)`     | `lib/ro/collection.rb` |
| `Node`       | a metadata file + asset dir; attributes; render  | `lib/ro/node.rb`       |

## 2. Decisions (locked)

| Question         | Decision                                                    |
|------------------|-------------------------------------------------------------|
| Metadata parsing | **YAML via FFI → libyaml** (`yaml-0.1`, installed: 0.2.5)   |
| Markdown render  | **FFI → md4c** (`libmd4c.so.0`, installed) — `md_html()`    |
| Goal             | **Start a real port** — scaffold + incrementally port core  |
| Toolchain        | **Install spinel first**, verify native from line one       |

Rationale: "fat FFI, thin pure-Ruby." Lean on battle-tested C for the two
parsers Spinel can't do (no YAML in stdlib; markdown gems unportable), keep the
compiled Ruby as a fast, simple orchestration + query layer. md4c chosen over
cmark-gfm because it's already on the box AND exposes a single-call HTML API
(`md_html()`) — no node tree to marshal across the FFI boundary.

## 3. Spinel constraints → what must change

Spinel is a strict Ruby subset (no `eval`/`instance_eval`, no `method_missing`/
`send`/`define_method`, no `Thread`, UTF-8/ASCII only, minimal stdlib). Mapping
that against the ro source:

| ro feature                                  | Spinel | Port strategy                                  |
|---------------------------------------------|:------:|------------------------------------------------|
| `method_missing` accessors (Root/Coll/Node) |   ❌   | Drop sugar; keep explicit `get(name)` / `[]`   |
| `Map` (ak47 — dynamic hash) attr access     |   ❌   | Plain `Hash` + explicit getters                |
| `.ro.rb` Ruby DSL (`instance_eval`)         |   ❌   | YAML-only config in v1 (see §6)                |
| `Thread`/`Queue` parallel load (`Collection#load`) | ❌ | Single-threaded walk (Fibers if needed). Native is faster anyway. |
| YAML (`Psych`)                              |   ❌   | libyaml via FFI                                |
| kramdown/nokogiri/rouge markdown            |   ❌   | md4c via FFI                                   |
| `File.read/write`, `Dir.glob`, `File.stat`  |   ✅   | keep                                           |
| blocks, `map`/`select`/`sort_by`, `Enumerable` over arrays | ✅ | keep (concrete arrays, not lazy) |
| `Regexp` (`=~`, `gsub`, `split`, `match?`)  |   ✅   | keep (Spinel has its own NFA engine)           |
| `Time`, `ENV`, `ARGV`, exceptions           |   ✅   | keep                                           |

## 4. FFI bindings (Spinel syntax)

FFI in Spinel: declarations live in a `module` body; `ffi_func :name, [args], ret`,
`ffi_lib`, `ffi_buffer`, `ffi_read_ptr`. `:ptr` is **not GC-tracked** — we own
foreign memory and must free it. Strings into C are call-duration only.

### 4a. Markdown — md4c (the easy one)

md4c's HTML renderer is `md_html(const char* input, size_t size, void (*cb)(...),
void* userdata, unsigned parser_flags, unsigned renderer_flags)`. **Problem:** it
delivers output via a **callback** — and Spinel FFI has "no callbacks" (per
docs/FFI.md). So we cannot call `md_html` directly.

Two viable paths (decide before coding the renderer):
  1. **Tiny C shim** `ro_md.c`: wraps `md_html` with a buffer-accumulating
     callback, exposes `ro_md_to_html(const char* in, size_t n) -> char*`
     (caller frees). One ~30-line C file, linked via `ffi_cflags`/`ffi_lib`.
     Clean, keeps the no-callback rule. **← recommended.**
  2. Bind a different lib whose API returns a buffer directly (e.g. cmark's
     `cmark_markdown_to_html` — but cmark isn't installed here).

Recommended binding (against the shim):
```ruby
module MD
  ffi_lib "md4c-html"          # + our shim object
  ffi_cflags "-I."
  ffi_func :ro_md_to_html, [:str, :size_t], :str   # returns malloc'd char*
  ffi_func :free,          [:ptr],          :void   # libc, to release it
end
```

### 4b. YAML — libyaml (the hard one)

libyaml is an **event-based pull parser** (`yaml_parser_parse` emits
SCALAR/MAPPING-START/SEQUENCE-START/… events). No "parse to hash" call exists in
the C API — that logic lives in the language binding (Psych does it in C).

So YAML needs a **C shim too**, OR we implement the event loop in Spinel Ruby
reading struct fields via `ffi_read_*`. Given Spinel has **no struct decls** and
event structs are union-heavy, a shim is far saner:

  - **Recommended:** `ro_yaml.c` exposing a flattened cursor API, e.g.
    `ro_yaml_load(const char* src) -> handle`, then `ro_yaml_next(handle)`
    returning an int event-type, plus `ro_yaml_scalar(handle) -> char*` for the
    current scalar. Ruby side rebuilds nested Hash/Array from the event stream.
  - Scope to the **safe subset ro uses**: scalars, block maps, block seqs,
    strings/ints/bools/null. No anchors/aliases/tags/flow-style edge cases in v1.

> **Open architectural note:** both parsers want a small C shim. That's fine —
> it's still "one standalone binary" (shims compile into it), and it keeps the
> Ruby clean. But it means the port ships ~2 small C files alongside the Ruby.
> Alternative: a pure-Spinel hand-rolled YAML-subset reader (no libyaml) — more
> Ruby, zero C, but more parser bugs to own. **Recommend shim for v1.**

## 5. Proposed project layout

```
ro-spinel/
├── README.md
├── Makefile                 # spinel compile + cc link (scrapes SPINEL_LINK markers)
├── src/
│   ├── ro.rb                # entrypoint: ARGV dispatch (the CLI)
│   ├── root.rb              # Root: list collections, get("coll/node")
│   ├── collection.rb        # Collection: list/paginate/get nodes
│   ├── node.rb              # Node: metadata + assets + render
│   ├── meta.rb              # YAML/JSON load → Hash (via libyaml shim)
│   ├── render.rb            # markdown → HTML (via md4c shim)
│   ├── ffi_yaml.rb          # libyaml bindings (module YAML)
│   └── ffi_md.rb            # md4c bindings (module MD)
├── ext/
│   ├── ro_yaml.c            # libyaml event→cursor shim
│   └── ro_md.c              # md4c md_html buffer shim
└── sig/                     # optional RBS seeds for type inference (--rbs)
```

## 6. CLI surface (the "interface to ro" half)

A read-only query/render tool over a `ro` root (`$RO_ROOT` or `--root`):

```
ro ls [collection]                 # list collections, or nodes in a collection
ro get <collection>/<node>         # dump a node's attributes (JSON)
ro render <collection>/<node>[/file]  # render markdown → HTML to stdout
ro cat <collection>/<node>/<file>  # raw file contents
ro tree                            # the directory-as-database, visualized
```

JSON out is hand-written (no `JSON` gem assumed portable) — small serializer
for Hash/Array/String/Int/Bool/nil. Config in v1 is YAML-only
(`structure: new|old|dual`, `enable_merge`); the `.ro.rb` DSL is **dropped**
(needs `instance_eval`). Hierarchical merge (root→collection→node) is just
Hash deep-merge — trivially portable.

## 7. Phased plan

- **P0 — Toolchain:** ✅ spinel built from source (`/tmp/spinel`, self-hosted
  bootstrap, exit 0). ✅ `./spinel hello.rb` runs native (`fib(30)` instant).
  ✅ libc FFI smoke test passes (`strlen`/`getpid`). ✅ libyaml runtime present
  (0.2.5). ⚠️ **md4c gap:** only core `libmd4c.so.0` (exposes `md_parse` only)
  is installed — the HTML renderer (`libmd4c-html0` → `md_html`) and dev headers
  (`libmd4c-dev`, `libmd4c-html0-dev`) are NOT installed (available via apt,
  needs sudo). For ANY shim we also need headers + a linkable `.so` (only the
  versioned `.so.0` exists; no dev symlink). Resolve before P2.
- **P1 — Walk core (no parsing):** `Root`/`Collection`/`Node` that walk the tree,
  list collections/nodes, resolve `get("coll/node")`. Output = file paths + ids.
  *This is the feasibility-proving milestone — pure Spinel, no FFI yet.*
- **P2 — md4c render:** ✅ DONE. `ext/ro_md.c` shim wraps md_html's callback
  into `ro_md_to_html(str,size)->char*`; `module MD` FFI binding; `ro render
  <coll/node>` finds the node's body.md and emits GitHub-flavored HTML.
  Verified on new+old fixtures. Benchmark: native render 1.9ms vs CRuby+kramdown
  212ms (~110x). Needs: libmd4c-html0 + dev (now installed). Note: shim malloc'd
  buffer is leaked per call (fine for short-lived CLI; add free() for daemons).
- **P3 — libyaml meta:** ✅ DONE. `ext/ro_yaml.c` wraps libyaml's event PULL
  parser as a flat cursor (open/next→event-code/scalar/close); `module YA` FFI
  binding; `class Yaml` rebuilds a flat top-level map (parallel keys[]/vals[]
  string arrays — NOT a spinel Hash, to dodge the miss-sentinel footgun). Node
  #attributes parses its metadata file; `ro get` prints attributes. Verified on
  new+old fixtures (quoted scalars unquoted, `tags` seq flattened to "a, b",
  nested maps→"{...}"). Scope = safe subset (block maps/seqs/plain scalars; no
  anchors/aliases/flow). **Leak-free: LSan clean over 300 parses incl. nested
  skip paths; RSS flat at ~1.9MB over 500 CLI runs.**

  MEMORY DISCIPLINE (hard rule — never leak): both shims own and release all
  heap. ro_yaml: ctx owns the input copy (libyaml keeps the ptr; spinel strings
  are call-duration only) + every event deleted + parser deleted, all in
  close(). ro_md: a single process-owned buffer REUSED across calls (no per-call
  malloc), plus ro_md_free() to reclaim. Both ASan/LSan-verified.
- **P4 — CLI polish:** ✅ DONE (json + attribute merge). `ro json <coll/node>`
  emits a valid JSON object (identity + merged attributes + assets) via a
  hand-rolled serializer (module JSON.str escaping — spinel has no JSON);
  verified parseable by CRuby JSON.parse incl. quote/backslash escaping.
  Attribute MERGE: Node#attributes now loads the collection-level metadata as
  base, then merges nested attributes.{yml,yaml,json} on top ("deeper wins",
  Yaml#merge!/#set upsert), matching ro's base.apply(override). Verified on a
  dual-file fixture (override wins, base-only preserved, new key added). RSS flat
  ~1.7MB / 600 runs (merge = 2 parses/node, no leak). Remaining for later:
  `cat`, `$RO_ROOT` env default.
- **P5 — Benchmark:** compare native binary vs CRuby `ro` on a real tree
  (the "super fast" payoff — measure it).

## 7a. SHOWSTOPPER FOUND (P1): no directory enumeration in spinel

Verified empirically against the built compiler:

- ✅ `File.*` is rich: `read/write/exist?/directory?/file?/dirname/basename/`
  `extname/expand_path/mtime/readlink/open/...` all in the runtime.
- ❌ **`Dir` has ONLY `Dir.pwd` and `Dir.home`.** No `Dir.entries`, no
  `Dir.glob`, no `Dir.foreach`. The runtime (`lib/sp_runtime.h`) has
  `sp_dir_pwd` and nothing else — no `opendir`/`readdir` primitive.
- Symptom when you try: `Dir.entries(x)` → compiler warning *"cannot resolve
  call to 'entries' on int (emitting 0)"*, compiles to a `0`, then the program
  **segfaults** iterating the bogus result. (This is exactly what bit the first
  native run: clean compile, runtime segfault on every command that walks a
  populated tree; only the not-found path survived.)

**Why this is fundamental:** ro's entire model IS walking directories
(collections = subdirs, nodes = files). Without directory listing, the walk
core cannot be written in pure spinel Ruby.

**The fix — and it fits the chosen architecture:** add directory enumeration
via the **same FFI/shim path we already committed to for YAML and markdown.**
A ~20-line `ro_dir.c` shim over libc `opendir`/`readdir`/`closedir`, exposed as
a flat cursor:

```ruby
module DIR
  ffi_func :ro_dir_open,  [:str], :ptr      # opendir handle (or NULL)
  ffi_func :ro_dir_next,  [:ptr], :str      # next entry name, or "" at end
  ffi_func :ro_dir_close, [:ptr], :void
end
```

Ruby side wraps it as `FS.children(dir)`. This is *more* idiomatic for spinel
than fighting it — the whole port is already "fat FFI, thin Ruby." So P1 is not
dead, it just **moves below the FFI line**: directory listing becomes the FIRST
FFI shim (before md4c/libyaml), not pure Ruby. Everything else in the walk core
(path string-munging, the dual-structure discovery logic, sentinel objects,
object arrays via accumulator) **compiles clean today** — verified.

## 7b. Spinel idioms for ro (learned the hard way, P1)

Constraints discovered while getting the walk core to compile native:

1. **No nullable user objects.** `obj == nil` won't compile (objects are
   value-structs vs the NULL pointer). Use the **sentinel idiom**: lookups
   always return an object with a `found`/`ok?` boolean; never return nil.
   (`Node.missing`, `Collection.missing`.) ✅ verified working.
2. **No union return types.** A method can't return `Node | Collection`;
   inference won't unify unrelated classes. Keep every method monomorphic
   (`get_node` returns Node only). ✅ verified.
3. **Build object arrays with an explicit accumulator, not `.map`.**
   `strs.map { Obj.new(...) }` mis-stamps the array as `StrArray` (warns, may
   corrupt); `out = []; strs.each { out.push(Obj.new(...)) }; out` types the
   element correctly as the object pointer. ✅ verified.
4. **No metaprogramming** (`method_missing`/`send`/`instance_eval`) — already
   in the plan; ro's dynamic accessors become explicit `[]`/`get`.
5. **Param/ivar type inference can guess `int` for strings** when a call on
   them is unresolved (e.g. the unsupported `Dir.entries`). Seed ambiguous
   signatures via RBS (`--rbs sig/`) when needed.

## 7c. Render context: metadata wired in (done)

Node metadata now feeds the render path (`cmd_render`):
- **`body:` key** in the .yml names the body file to render (Node#body_file
  checks it before the body.md heuristic). Metadata picks the content.
- **`url:` key** overrides the asset URL base (Node#url_base → `<url>/<type>/<id>`,
  default `/ro/<type>/<id>`).
- **Asset URL expansion**: after md4c render, quoted `assets/...` / `./assets/...`
  refs are rewritten to `<base>/assets/...` (mirrors ro's sloppy_expand_asset_urls).
Verified: `url:https://cdn.example.com` + `body:content.md` + two asset refs →
all rewritten to absolute cdn URLs. RSS flat ~1.8MB / 500 runs (no leak).

**NEW spinel gotcha (regex):** spinel's NFA engine returns garbage for `$N`
capture globals inside a `gsub` block when the pattern combines a **`\1`
backreference with a capturing optional group** `(\.\/)?`. Symptom: gsub yields
an empty string. Also: `gsub`-block param is not reliably typed as String
(manual `m[0,1]` slicing in the block hit -Wint-conversion / non-scalar errors).
Fix used: **literal `gsub` replacements, no regex/captures/blocks** — simpler,
faster, and avoids both bugs. (Add to §7b idioms list.)

## 8. Known risks / things to verify against real spinel

- FFI **no-callbacks** → both md4c and libyaml need C shims (confirmed from
  docs/FFI.md). Verify shim linking via `ffi_lib`/`ffi_cflags` + SPINEL_LINK markers.
- `:ptr` can't enter a `Hash` or polymorphic array (FFI limitation) → keep
  parser handles as locals / single-ivar wrappers, never stash in collections.
- No `method_missing` → every `node.title` style access in ro becomes
  `node["title"]`. API ergonomics change; acceptable for a CLI.
- UTF-8/ASCII only → fine for typical markdown/yaml; note as a limitation.
- Spinel is experimental; type inference may need RBS seeds (`sig/`) for
  hot/ambiguous methods.

## 9. Comparison: spinel vs crystal (same spike, both built)

The same ro core was built a second time in Crystal (`../crystal/`) — another
"spinel space" language (clean Ruby-ish syntax, native binary, easy C FFI) but
production-mature and batteries-included. Measured on this machine, same fixtures:

|                    | spinel                      | crystal                  |
|--------------------|-----------------------------|--------------------------|
| source written     | 889 lines / 25.7 KB         | **290 lines / 8.2 KB**   |
| languages / files  | Ruby + 3 C shims (4 files)  | **Crystal only (1 file)**|
| C shims needed      | 3 (dir / yaml / markdown)   | **0** (stdlib + 1 shard) |
| binary size         | **0.07 MB** (+0.05 MB shims)| 1.79 MB                  |
| render each         | **1.9 ms**                  | 4.3 ms                   |
| tree each           | **2.0 ms**                  | 4.2 ms                   |
| RSS                 | **1.9 MB**                  | 4.1 MB                   |
| memory safety       | manual (ASan-verified)      | **GC, automatic**        |
| maturity            | experimental                | **production**           |

**Why crystal needs no shims:** spinel's stdlib has no directory listing, no
YAML, no markdown — all three had to be hand-written C FFI shims. Crystal ships
`Dir`, `YAML`, `JSON` in stdlib and markdown is one shard (`markd`). Crystal also
gives nilable types (`Node?`) for free — no sentinel-object idiom, no
hash-miss-sentinel footgun, no regex-engine workarounds; the gsub captures, JSON
escaping, etc. that fought us in spinel just work.

**Verdict:** spinel wins raw footprint (3× smaller-than-shims binary, ~½ the RAM,
~2× faster cold start). Crystal wins build/maintain cost decisively (⅓ the code,
one language, zero C, automatic memory). For shipping a tool today → crystal.
Spinel is the bet on minimal native footprint for Ruby-ish code as it matures.
