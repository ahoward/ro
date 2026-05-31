# ro-crystal — the directory-as-database core, idiomatic Crystal.
#
# Companion spike to ../spinel. SAME scope (ls/get/json/render/tree, dual
# structure, attribute merge, metadata-driven render context) — but where the
# spinel build needed three hand-written C FFI shims (dir/yaml/markdown),
# Crystal needs NONE: Dir, YAML, and JSON are stdlib; markdown is one shard.
#
# Compare against ../spinel/src/ro.rb + ../spinel/ext/*.c for token cost.

require "yaml"
require "json"
require "markd"

module Ro
  VERSION = "0.1.0"

  EXTS  = %w[yml yaml json toml]
  ATTRS = %w[attributes.yml attributes.yaml attributes.json]

  # A node: a metadata file (new structure) or a dir with attributes.* (old).
  class Node
    getter id : String
    getter meta_file : String
    getter structure : String

    def initialize(@collection_path : String, @id, @meta_file, @structure)
    end

    def type : String
      File.basename(@collection_path)
    end

    def identifier : String
      "#{type}/#{@id}"
    end

    # node directory (sibling to the new-structure metadata file)
    def path : String
      File.join(@collection_path, @id)
    end

    def asset_dir : String
      File.join(path, "assets")
    end

    def assets : Array(String)
      return [] of String unless Dir.exists?(asset_dir)
      Dir.children(asset_dir).map { |e| File.join(asset_dir, e) }
        .select { |p| File.file?(p) }.sort
    end

    # Parsed metadata with merge: collection-level file is the base, a nested
    # attributes.{yml} in the node dir merges on top ("deeper wins").
    def attributes : Hash(String, YAML::Any)
      base = load_yaml(@meta_file)
      ATTRS.each do |fn|
        nf = File.join(path, fn)
        next if nf == @meta_file
        load_yaml(nf).each { |k, v| base[k] = v } if File.file?(nf)
      end
      base
    end

    private def load_yaml(file : String) : Hash(String, YAML::Any)
      return {} of String => YAML::Any if file.empty? || !File.file?(file)
      parsed = YAML.parse(File.read(file))
      parsed.as_h.transform_keys(&.as_s)
    rescue
      {} of String => YAML::Any
    end

    # --- render context (metadata feeds these) ---

    # `body:` metadata key names the body file; else body.md / first *.md.
    def body_file : String?
      attrs = attributes
      if (named = attrs["body"]?)
        s = named.as_s
        [File.join(path, s), File.join(asset_dir, s)].each do |c|
          return c if File.file?(c)
        end
      end
      pref = File.join(asset_dir, "body.md")
      return pref if File.file?(pref)
      assets.find(&.ends_with?(".md"))
    end

    # asset URL base; `url:` metadata key overrides the "/ro" prefix.
    def url_base : String
      root = attributes["url"]?.try(&.as_s) || "/ro"
      "#{root}/#{type}/#{@id}"
    end

    # JSON object: identity + merged attributes + assets.
    def to_json_str : String
      JSON.build do |j|
        j.object do
          j.field "identifier", identifier
          j.field "type", type
          j.field "id", @id
          j.field "structure", @structure
          j.field "attributes" do
            j.object do
              attributes.each { |k, v| j.field k, v.to_s }
            end
          end
          j.field "assets", assets.map { |a| File.basename(a) }
        end
      end
    end
  end

  # A collection: a subdir of root. Discovers nodes in both structures.
  class Collection
    getter path : String

    def initialize(@path)
    end

    def name : String
      File.basename(@path)
    end

    # Array(Node), new structure preferred over old (gradual migration).
    def nodes : Array(Node)
      seen = Set(String).new
      out = [] of Node

      # new: posts/<id>.{ext} at collection level
      Dir.children(@path).sort.each do |e|
        f = File.join(@path, e)
        next unless File.file?(f)
        ext = File.extname(e).lchop('.')
        next unless EXTS.includes?(ext)
        nid = File.basename(e, File.extname(e))
        next if seen.includes?(nid)
        seen << nid
        out << Node.new(@path, nid, f, "new")
      end

      # old: posts/<id>/attributes.{ext}
      Dir.children(@path).sort.each do |e|
        sub = File.join(@path, e)
        next unless Dir.exists?(sub)
        next if seen.includes?(e)
        if (meta = ATTRS.map { |fn| File.join(sub, fn) }.find { |c| File.file?(c) })
          seen << e
          out << Node.new(@path, e, meta, "old")
        end
      end

      out.sort_by(&.id)
    end

    def size : Int32
      nodes.size
    end

    # node by id — returns nil if absent (Crystal nilable types, no sentinel).
    def get(nid : String) : Node?
      EXTS.each do |ext|
        c = File.join(@path, "#{nid}.#{ext}")
        return Node.new(@path, nid, c, "new") if File.file?(c)
      end
      ATTRS.each do |fn|
        c = File.join(@path, nid, fn)
        return Node.new(@path, nid, c, "old") if File.file?(c)
      end
      nil
    end
  end

  # A root: a ro directory. Collections are its immediate subdirectories.
  class Root
    getter path : String

    def initialize(@path)
    end

    def collections : Array(Collection)
      Dir.children(@path).sort
        .map { |e| File.join(@path, e) }
        .select { |p| Dir.exists?(p) }
        .map { |p| Collection.new(p) }
    end

    def collection(name : String) : Collection?
      c = File.join(@path, name)
      Dir.exists?(c) ? Collection.new(c) : nil
    end

    # "collection/node" -> Node?
    def get_node(spec : String) : Node?
      return nil unless spec.includes?('/')
      cname, nname = spec.split('/', 2)
      collection(cname).try(&.get(nname))
    end
  end
end

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
module Ro::CLI
  def self.usage
    STDOUT.puts <<-USAGE
    usage: ro <root> ls [collection]
           ro <root> get <collection>/<node>
           ro <root> json <collection>/<node>
           ro <root> render <collection>/<node>
           ro <root> tree
    USAGE
  end

  def self.run(argv)
    return usage if argv.size < 2
    root = Ro::Root.new(argv[0])
    cmd  = argv[1]
    arg  = argv[2]?

    case cmd
    when "ls"     then arg ? ls_one(root, arg) : ls_all(root)
    when "get"    then arg ? get(root, arg)    : usage
    when "json"   then arg ? json(root, arg)   : usage
    when "render" then arg ? render(root, arg) : usage
    when "tree"   then tree(root)
    else usage
    end
  end

  def self.ls_all(root)
    root.collections.each { |c| puts "#{c.name}/  (#{c.size} nodes)" }
  end

  def self.ls_one(root, name)
    unless c = root.collection(name)
      puts "no such collection: #{name}"; return
    end
    c.nodes.each { |n| puts "#{n.id}  [#{n.structure}]" }
  end

  def self.get(root, spec)
    unless n = root.get_node(spec)
      puts "not found: #{spec}"; return
    end
    puts "identifier: #{n.identifier}"
    puts "structure:  #{n.structure}"
    puts "meta_file:  #{n.meta_file}"
    puts "path:       #{n.path}"
    attrs = n.attributes
    puts "attributes: #{attrs.size}"
    attrs.each { |k, v| puts "  #{k}: #{v}" }
    puts "assets:     #{n.assets.size}"
    n.assets.each { |a| puts "  - #{File.basename(a)}" }
  end

  def self.json(root, spec)
    unless n = root.get_node(spec)
      puts %({"error":"not found: #{spec}"}); return
    end
    puts n.to_json_str
  end

  def self.render(root, spec)
    unless n = root.get_node(spec)
      puts "not found: #{spec}"; return
    end
    unless bf = n.body_file
      puts "no markdown body for: #{spec}"; return
    end
    html = Markd.to_html(File.read(bf))
    # metadata into render context: rewrite relative asset URLs to node base.
    base = n.url_base
    %w[" '].each do |q|
      html = html.gsub("#{q}./assets/", "#{q}#{base}/assets/")
      html = html.gsub("#{q}assets/",   "#{q}#{base}/assets/")
    end
    print html
  end

  def self.tree(root)
    puts "#{File.basename(root.path)}/"
    root.collections.each do |c|
      puts "  #{c.name}/"
      c.nodes.each { |n| puts "    #{n.id}  [#{n.structure}]" }
    end
  end
end

Ro::CLI.run(ARGV)
