# ro-spinel — P1 walk core (pure Spinel, no FFI yet)
#
# The directory-as-database model, compiled native:
#   Root       -> a ro directory; lists collections; get("coll/node")
#   Collection -> a subdir; lists nodes (new + old structure)
#   Node       -> a metadata file (+ sibling asset dir)
#
# Strict Spinel subset: no method_missing, no Map, no threads, explicit get/[].

# Directory enumeration shim (spinel has no Dir.entries/glob — see ext/ro_dir.c)
module DIR
  ffi_lib "ro_dir"
  ffi_func :ro_dir_open,  [:str], :ptr
  ffi_func :ro_dir_next,  [:ptr], :str
  ffi_func :ro_dir_close, [:ptr], :void
end

# Markdown→HTML shim over md4c (spinel has no markdown; md_html is callback-
# based and spinel FFI has no callbacks — see ext/ro_md.c).
module MD
  ffi_lib "ro_md"
  ffi_func :ro_md_to_html, [:str, :size_t], :str
end

module Render
  # markdown string -> HTML string (GitHub dialect)
  def self.markdown(src)
    MD.ro_md_to_html(src, src.length)
  end

  # Expand relative asset references in rendered HTML to absolute URLs rooted
  # at the node — mirrors ro's sloppy_expand_asset_urls (regex, no nokogiri).
  # Rewrites src/href="assets/X" or "./assets/X" -> "<base>/assets/X".
  # `base` is the node's url root (e.g. "/ro/posts/my-post"), from the render
  # context (which is built from the node's metadata — see Node#render_context).
  def self.expand_asset_urls(html, base)
    # Rewrite quoted  assets/...  and  ./assets/...  refs to <base>/assets/...
    # Literal gsub (no regex captures/blocks) on purpose: spinel's regex engine
    # mishandles $N after a backref+optional-group, and literal replace is both
    # simpler and faster. Do the "./assets/" prefix before "assets/".
    pre = base + "/assets/"
    out = html.gsub("\"./assets/", "\"" + pre)
    out = out.gsub("'./assets/",   "'" + pre)
    out = out.gsub("\"assets/",    "\"" + pre)
    out = out.gsub("'assets/",     "'" + pre)
    out
  end
end

# YAML parsing shim over libyaml's event parser (spinel has no YAML — see
# ext/ro_yaml.c). Event codes must match the RO_YAML_* contract in the shim.
module YA
  ffi_lib "ro_yaml"
  ffi_func :ro_yaml_open,         [:str], :ptr
  ffi_func :ro_yaml_next,         [:ptr], :int
  ffi_func :ro_yaml_scalar,       [:ptr], :str
  ffi_func :ro_yaml_scalar_plain, [:ptr], :int
  ffi_func :ro_yaml_close,        [:ptr], :void
end

# A parsed YAML mapping, as parallel keys[]/values[] string arrays. We avoid a
# Hash here on purpose: spinel's typed-hash miss-sentinels are a footgun (see
# SPINEL_PORT.md §7b). Top-level scalars only in v1; nested seqs are joined
# with ", " and nested maps are flagged "{...}" (ro node attrs are flat).
class Yaml
  # event codes (mirror ext/ro_yaml.c)
  E_SCALAR = 6
  E_SEQ_S  = 7
  E_SEQ_E  = 8
  E_MAP_S  = 9
  E_MAP_E  = 10

  def initialize
    @keys = []
    @vals = []
  end

  def keys; @keys; end
  def size; @keys.length; end

  # linear lookup ("" if absent — caller can also use has?)
  def get(k)
    i = 0
    while i < @keys.length
      return @vals[i] if @keys[i] == k
      i += 1
    end
    ""
  end

  def has?(k)
    i = 0
    while i < @keys.length
      return true if @keys[i] == k
      i += 1
    end
    false
  end

  # parse a YAML string into a flat top-level Yaml map.
  def self.parse(src)
    y = Yaml.new
    h = YA.ro_yaml_open(src)
    return y if h == nil

    # drain until the top-level MAP_START
    depth = 0
    started = false
    loop do
      ev = YA.ro_yaml_next(h)
      break if ev <= 0
      if ev == E_MAP_S
        started = true
        break
      end
    end

    if started
      # read key/value pairs at the top mapping level (depth 0).
      # nested containers are collapsed to a scalar summary.
      loop do
        ev = YA.ro_yaml_next(h)
        break if ev <= 0
        break if ev == E_MAP_E         # end of top mapping
        next unless ev == E_SCALAR     # expect a key scalar
        key = YA.ro_yaml_scalar(h)

        vev = YA.ro_yaml_next(h)
        break if vev <= 0
        if vev == E_SCALAR
          y.add(key, YA.ro_yaml_scalar(h))
        elsif vev == E_SEQ_S
          y.add(key, Yaml.drain_seq(h))
        elsif vev == E_MAP_S
          Yaml.skip_container(h, E_MAP_S, E_MAP_E)
          y.add(key, "{...}")
        end
      end
    end

    YA.ro_yaml_close(h)
    y
  end

  # collect a flat sequence of scalars -> "a, b, c"
  def self.drain_seq(h)
    parts = []
    loop do
      ev = YA.ro_yaml_next(h)
      break if ev <= 0
      break if ev == E_SEQ_E
      parts.push(YA.ro_yaml_scalar(h)) if ev == E_SCALAR
      # nested containers inside a seq: skip them
      Yaml.skip_container(h, E_SEQ_S, E_SEQ_E) if ev == E_SEQ_S
      Yaml.skip_container(h, E_MAP_S, E_MAP_E) if ev == E_MAP_S
    end
    parts.join(", ")
  end

  # consume events until the matching container-end (handles nesting)
  def self.skip_container(h, open_ev, close_ev)
    level = 1
    loop do
      ev = YA.ro_yaml_next(h)
      break if ev <= 0
      level += 1 if ev == open_ev
      if ev == close_ev
        level -= 1
        break if level == 0
      end
    end
  end

  def add(k, v)
    @keys.push(k)
    @vals.push(v)
  end

  # upsert: set key, overwriting if present (preserves insertion order)
  def set(k, v)
    i = 0
    while i < @keys.length
      if @keys[i] == k
        @vals[i] = v
        return self
      end
      i += 1
    end
    add(k, v)
    self
  end

  # merge another Yaml on top of this one — other wins ("deeper/more specific
  # wins", matching ro's base.apply(override) semantics). Mutates self.
  def merge!(other)
    other.keys.each { |k| set(k, other.get(k)) }
    self
  end

  # JSON object serialization. All values are strings (our YAML model is flat
  # scalars), so we emit string→string. Hand-rolled: spinel has no JSON.
  def to_json
    out = "{"
    i = 0
    while i < @keys.length
      out += "," if i > 0
      out += JSON.str(@keys[i]) + ":" + JSON.str(@vals[i])
      i += 1
    end
    out += "}"
    out
  end
end

# Minimal JSON string escaping (spinel has no JSON lib). Flat string values only.
module JSON
  def self.str(s)
    out = "\""
    i = 0
    while i < s.length
      c = s[i, 1]
      if c == "\""
        out += "\\\""
      elsif c == "\\"
        out += "\\\\"
      elsif c == "\n"
        out += "\\n"
      elsif c == "\t"
        out += "\\t"
      elsif c == "\r"
        out += "\\r"
      else
        out += c
      end
      i += 1
    end
    out += "\""
    out
  end
end

# ---------------------------------------------------------------------------
# Small path helpers (no Pathname in spinel; use String + File + DIR shim).
# ---------------------------------------------------------------------------
module FS
  def self.join(a, b)
    if a.end_with?("/")
      a + b
    else
      a + "/" + b
    end
  end

  def self.basename(path)
    parts = path.split("/")
    parts[parts.length - 1]
  end

  # entry names (no . / ..). Keep the :ptr handle a strict local (FFI rule:
  # pointers must not enter Hashes/arrays) — open, drain, close here.
  def self.entries(dir)
    out = []
    h = DIR.ro_dir_open(dir)
    return out if h == nil
    loop do
      name = DIR.ro_dir_next(h)
      break if name == ""
      next if name == "." || name == ".."
      out.push(name)
    end
    DIR.ro_dir_close(h)
    out.sort
  end

  # full child paths, sorted
  def self.children(dir)
    out = []
    entries(dir).each { |e| out.push(join(dir, e)) }
    out.sort
  end

  def self.subdirs(dir)
    out = []
    children(dir).each { |p| out.push(p) if File.directory?(p) }
    out
  end

  def self.files(dir)
    out = []
    children(dir).each { |p| out.push(p) if File.file?(p) }
    out
  end

  # strip a known metadata extension from a basename -> node id
  def self.strip_ext(name)
    [".yml", ".yaml", ".json", ".toml"].each do |ext|
      if name.end_with?(ext)
        return name[0, name.length - ext.length]
      end
    end
    name
  end

  def self.has_meta_ext?(name)
    name.end_with?(".yml") || name.end_with?(".yaml") ||
      name.end_with?(".json") || name.end_with?(".toml")
  end
end

# ---------------------------------------------------------------------------
# Node: identified by a collection-level metadata file (new structure) OR a
# node directory containing attributes.* (old structure).
# ---------------------------------------------------------------------------
# Spinel note: user objects are value-structs, NOT pointer-nullable — `obj ==
# nil` won't compile. So lookups never return nil; they return an object with a
# `found` flag (sentinel idiom). A "missing" Node has found=false.
class Node
  def initialize(collection_path, id, meta_file, structure, found)
    @collection_path = collection_path  # e.g. ".../posts"
    @id = id                            # e.g. "almost-died"
    @meta_file = meta_file              # full path to metadata file (or "")
    @structure = structure              # "new" | "old"
    @found = found                      # bool
  end

  def self.missing
    Node.new("", "", "", "", false)
  end

  def id;        @id;        end
  def meta_file; @meta_file; end
  def structure; @structure; end
  def found?;    @found;     end

  # parsed metadata attributes (Yaml map), with merge: the collection-level
  # metadata file is the base, then a nested attributes.{yml} in the node dir
  # merges on top ("deeper/more specific wins"), matching ro's semantics.
  def attributes
    base = Yaml.new
    if @meta_file != "" && File.file?(@meta_file)
      base = Yaml.parse(File.read(@meta_file))
    end
    # nested override: posts/<id>/attributes.{yml,yaml,json}
    ["attributes.yml", "attributes.yaml", "attributes.json"].each do |fn|
      nf = FS.join(path, fn)
      # skip if the nested file IS the base meta file (old structure case)
      next if nf == @meta_file
      if File.file?(nf)
        base.merge!(Yaml.parse(File.read(nf)))
      end
    end
    base
  end

  def type
    FS.basename(@collection_path)
  end

  def identifier
    FS.join(type, @id)
  end

  # node directory (sibling to the new-structure metadata file)
  def path
    FS.join(@collection_path, @id)
  end

  def asset_dir
    FS.join(path, "assets")
  end

  def assets
    dir = asset_dir
    if File.directory?(dir)
      FS.files(dir)        # String array
    else
      empty = []
      empty.push("") # seed element type = String, then drop the seed
      empty.pop
      empty
    end
  end

  # Find the node's primary markdown body file ("" if none).
  # Metadata drives this: a `body:` key in the .yml names the file (relative to
  # the node dir). Otherwise prefer body.md, then first *.md under assets/, then
  # the node dir. This is the first place node metadata feeds the render path.
  def body_file
    attrs = attributes
    if attrs.has?("body")
      named = attrs.get("body")
      # try as given, then under assets/
      cand = FS.join(path, named)
      return cand if File.file?(cand)
      cand2 = FS.join(asset_dir, named)
      return cand2 if File.file?(cand2)
    end
    pref = FS.join(asset_dir, "body.md")
    return pref if File.file?(pref)
    assets.each { |f| return f if f.end_with?(".md") }
    FS.files(path).each { |f| return f if f.end_with?(".md") }
    ""
  end

  # The URL base for this node's assets. Default roots at "/ro/<type>/<id>";
  # a metadata `url:` key overrides the "/ro" prefix (metadata → render context).
  def url_base
    attrs = attributes
    root_url = "/ro"
    root_url = attrs.get("url") if attrs.has?("url")
    root_url + "/" + type + "/" + @id
  end
end

# ---------------------------------------------------------------------------
# Collection: a subdirectory of root. Discovers nodes in BOTH structures,
# new preferred (gradual-migration semantics), sorted by id.
# ---------------------------------------------------------------------------
class Collection
  def initialize(path, found)
    @path = path
    @found = found
  end

  def self.missing
    Collection.new("", false)
  end

  def path; @path; end
  def found?; @found; end

  def name
    FS.basename(@path)
  end

  def id; name; end

  # Returns Array<Node>, sorted by id, new structure wins over old.
  def nodes
    seen = {}
    out = []

    # new structure: posts/<id>.{yml,...} at collection level
    FS.files(@path).each do |f|
      base = FS.basename(f)
      next unless FS.has_meta_ext?(base)
      nid = FS.strip_ext(base)
      next if seen.has_key?(nid)   # NB: spinel hash miss may return a truthy
      seen[nid] = true             #     sentinel, so test has_key?, not value
      out.push(Node.new(@path, nid, f, "new", true))
    end

    # old structure: posts/<id>/attributes.{yml,...}
    FS.subdirs(@path).each do |sub|
      nid = FS.basename(sub)
      next if seen.has_key?(nid)
      meta = ""
      ["attributes.yml", "attributes.yaml", "attributes.json"].each do |fn|
        cand = FS.join(sub, fn)
        if File.file?(cand)
          meta = cand
          break
        end
      end
      next if meta == ""
      seen[nid] = true
      out.push(Node.new(@path, nid, meta, "old", true))
    end

    # already id-sorted: new-structure files come from children() (sorted) and
    # old-structure subdirs likewise; spinel can't sort_by on an object array.
    out
  end

  def size
    nodes.length
  end

  # node by id (new structure lookup first, then old).
  # Always returns a Node; check .found? (no nullable user objects in spinel).
  def get(nid)
    [".yml", ".yaml", ".json", ".toml"].each do |ext|
      cand = FS.join(@path, nid + ext)
      if File.file?(cand)
        return Node.new(@path, nid, cand, "new", true)
      end
    end
    ["attributes.yml", "attributes.yaml", "attributes.json"].each do |fn|
      cand = FS.join(FS.join(@path, nid), fn)
      if File.file?(cand)
        return Node.new(@path, nid, cand, "old", true)
      end
    end
    Node.missing
  end
end

# ---------------------------------------------------------------------------
# Root: a ro directory. Collections are its immediate subdirectories.
# ---------------------------------------------------------------------------
class Root
  def initialize(path)
    @path = path
  end

  def path; @path; end

  def collections
    # explicit accumulator (not .map) — spinel types the element as the
    # pushed object's class; .map from a StrArray mis-stamps the array type.
    out = []
    FS.subdirs(@path).each { |d| out.push(Collection.new(d, true)) }
    out
  end

  # Always returns a Collection; check .found?
  def collection(nm)
    cand = FS.join(@path, nm)
    return Collection.new(cand, true) if File.directory?(cand)
    Collection.missing
  end

  # get_node("collection/node") -> Node (check .found?)
  # Monomorphic return (Node only) — spinel won't unify Node|Collection.
  def get_node(spec)
    i = spec.index("/")
    return Node.missing if i == nil
    cname = spec[0, i]
    nname = spec[(i + 1), spec.length - (i + 1)]
    c = collection(cname)
    return Node.missing unless c.found?
    c.get(nname)
  end
end

# ---------------------------------------------------------------------------
# CLI: ro <root> ls [collection] | get <coll/node> | tree
# ---------------------------------------------------------------------------
def usage
  puts "usage: ro <root> ls [collection]"
  puts "       ro <root> get <collection>/<node>"
  puts "       ro <root> json <collection>/<node>"
  puts "       ro <root> render <collection>/<node>"
  puts "       ro <root> tree"
end

def cmd_ls_all(root)
  root.collections.each do |c|
    puts c.name + "/  (" + c.size.to_s + " nodes)"
  end
end

def cmd_ls_one(root, arg)
  c = root.collection(arg)
  unless c.found?
    puts "no such collection: " + arg
    return
  end
  c.nodes.each do |n|
    puts n.id + "  [" + n.structure + "]"
  end
end

def cmd_get(root, spec)
  n = root.get_node(spec)
  unless n.found?
    puts "not found: " + spec
    return
  end
  puts "identifier: " + n.identifier
  puts "structure:  " + n.structure
  puts "meta_file:  " + n.meta_file
  puts "path:       " + n.path
  attrs = n.attributes
  puts "attributes: " + attrs.size.to_s
  attrs.keys.each { |k| puts "  " + k + ": " + attrs.get(k) }
  assets = n.assets
  puts "assets:     " + assets.length.to_s
  assets.each { |a| puts "  - " + FS.basename(a) }
end

def cmd_tree(root)
  puts FS.basename(root.path) + "/"
  root.collections.each do |c|
    puts "  " + c.name + "/"
    c.nodes.each do |n|
      puts "    " + n.id + "  [" + n.structure + "]"
    end
  end
end

# render a node's markdown body -> HTML on stdout
def cmd_render(root, spec)
  n = root.get_node(spec)
  unless n.found?
    puts "not found: " + spec
    return
  end
  bf = n.body_file
  if bf == ""
    puts "no markdown body for: " + spec
    return
  end
  src  = File.read(bf)
  html = Render.markdown(src)
  # wire metadata into the render context: rewrite relative asset URLs to the
  # node's absolute url base (which metadata can influence via `url:`).
  html = Render.expand_asset_urls(html, n.url_base)
  print html
end

# emit a node as a JSON object: identity + merged attributes + assets.
def cmd_json(root, spec)
  n = root.get_node(spec)
  unless n.found?
    puts "{\"error\":" + JSON.str("not found: " + spec) + "}"
    return
  end
  attrs = n.attributes

  out = "{"
  out += "\"identifier\":" + JSON.str(n.identifier)
  out += ",\"type\":"      + JSON.str(n.type)
  out += ",\"id\":"        + JSON.str(n.id)
  out += ",\"structure\":" + JSON.str(n.structure)
  out += ",\"attributes\":" + attrs.to_json

  out += ",\"assets\":["
  i = 0
  n.assets.each do |a|
    out += "," if i > 0
    out += JSON.str(FS.basename(a))
    i += 1
  end
  out += "]"
  out += "}"
  puts out
end

if ARGV.length < 2
  usage
else
  root = Root.new(ARGV[0])
  cmd = ARGV[1]
  if cmd == "ls"
    if ARGV.length > 2
      cmd_ls_one(root, ARGV[2])
    else
      cmd_ls_all(root)
    end
  elsif cmd == "get"
    if ARGV.length > 2
      cmd_get(root, ARGV[2])
    else
      usage
    end
  elsif cmd == "tree"
    cmd_tree(root)
  elsif cmd == "render"
    if ARGV.length > 2
      cmd_render(root, ARGV[2])
    else
      usage
    end
  elsif cmd == "json"
    if ARGV.length > 2
      cmd_json(root, ARGV[2])
    else
      usage
    end
  else
    usage
  end
end
