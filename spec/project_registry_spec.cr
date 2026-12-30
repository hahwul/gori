require "./spec_helper"
require "file_utils"
require "socket"

# Origin that accepts a connection and reads the request head but never responds,
# so the proxy blocks on read_response_head with a Pending flow in the store.
private def start_hanging_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      Gori::Proxy::Codec::Http1.read_head(conn)
      sleep # hang — no response
    end
  end
  port
end

private def with_root(&)
  root = File.tempname("gori-projects")
  begin
    yield root
  ensure
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# Pause after the import has claimed its directory, before the database is published.
private class PausedImportRegistry < Gori::ProjectRegistry
  getter claimed = Channel(Nil).new(1)
  getter resume_import = Channel(Nil).new(1)
  property? fail_write = false

  private def write_tags(dir : String, tags : Array(String)) : Nil
    @claimed.send(nil)
    @resume_import.receive
    raise IO::Error.new("tag write failed") if fail_write?
    super
  end
end

# Model a file replaced between the directory lookup and the open, without
# creating a multi-gigabyte file or depending on the timing of another process.
private class ResizedSidecarRegistry < Gori::ProjectRegistry
  property old_size = 0_i64

  private def read_sidecar(path : String, size_hint : Int64) : String
    super(path, old_size)
  end
end

private class ObservedRegistry < Gori::ProjectRegistry
  getter names = [] of String
  getter ids = [] of String
  getter workspaces = [] of String
  getter tags = [] of String

  private def display_name(dir : String, slug : String) : String
    names << slug
    super
  end

  def id_of(project : Gori::Project) : String?
    ids << slug_of(project)
    super
  end

  def workspace_of(project : Gori::Project) : String?
    workspaces << slug_of(project)
    super
  end

  def tags_of(project : Gori::Project) : Array(String)
    tags << slug_of(project)
    super
  end
end

describe Gori::ProjectRegistry do
  it "preserves case and whitespace rules for stored Unicode tags" do
    raw = ["서울", "東京", "한  글", " A\u3000B ", "워크\t플로", "# 한글", "서울"]
    Gori::ProjectRegistry.normalize_tags(raw).should eq(["서울", "東京", "한-글", "A-B", "워크-플로", "한글"])
    Gori::ProjectRegistry.salvage_tags(["가" * 33, "가" * 32, "가,나", "한\0글"]).should eq(["가" * 32])
  end

  it "keeps the first tag spelling when the list switches from ASCII to Unicode" do
    raw = ["TEST", "test", "K", "K", "İ", "i\u0307", "SS", "ß", "Test", "Σ", "ς"]
    expected = ["TEST", "K", "İ", "SS", "ß", "Σ", "ς"]
    Gori::ProjectRegistry.normalize_tags(raw).should eq(expected)
    Gori::ProjectRegistry.salvage_tags(raw).should eq(expected)
  end

  it "streams large tag files without dropping lines across buffer boundaries" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("Large")
      path = File.join(project.dir, ".tags")
      tags = Array.new(12) { |i| "한글-#{i}" }
      [4095, 4096, 4097, 8200].each do |bytes|
        text = "a\n" * (bytes // 2) + " " * (bytes % 2) + tags.join("\r\n") + "\r\n" + "bad,tag\n" * 1024
        File.write(path, text)
        reg.read_tags(project).should eq(["a"] + tags.first(9))
      end
      File.write(path, "a\r\n" * 4096 + "\xff\n마지막")
      reg.read_tags(project).should eq(["a", "마지막"])
    end
  end

  it "compares Unicode tag prefixes and single address bytes across expansions" do
    ["İdea", "Kelvin", "한글#A", "A\xffZ", "\x90", "Kİ", "집\0끝"].each do |value|
      ["", "k", "i", "i\u0307", "i\u0307d", "한", "z", "�", "\0", "\xff", "\xed"].each do |q|
        Gori::ProjectRegistry::Entry.matches_tag?([value], q).should eq(value.downcase.starts_with?(q))
        Gori::ProjectRegistry::Entry.contains?(value, q).should eq(value.downcase.includes?(q))
      end
    end
  end

  it "matches a single folded letter in each address field and preserves the Unicode fallback" do
    ["", "A", "a", "AAaaBb", "12345678Z", "한Z", "İ", "K", "Ångström", "서울K", "A\0İ", "한\xffK", "\xC4\xAF"].each do |value|
      ["a", "b", "z", "i", "k", "å", "ng", "1"].each do |q|
        Gori::ProjectRegistry::Entry.contains?(value, q).should eq(value.downcase.includes?(q))
      end
    end
  end

  it "stops counting at a matching ID or workspace but returns complete rows" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      %w[north south west].each_with_index do |name, i|
        project = reg.create(name, tags: ["sample"])
        File.write(File.join(project.dir, ".id"), "af00#{i}")
        File.write(File.join(project.dir, ".workspace"), "/tmp/shared/#{i}")
        File.touch(project.db_path, Time.utc(2025, 1, 3 - i))
      end
      ["AF00", "Shared"].each do |query|
        observed = ObservedRegistry.new(root)
        observed.entries_page(1, 1, query).should eq({[reg.entries[1]], 3, 3})
        observed.ids.should eq(%w[north south west])
        observed.workspaces.should eq(query == "AF00" ? ["south"] : %w[north south west])
        observed.tags.should eq(["south"])
      end
    end
  end

  it "keeps the first ten usable tags across duplicate, malformed and excess lines" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("Alpha")
      tags = (1..10).map { |n| "Tag-#{n}" }
      lines = "tag,invalid\r\nTag-1\r\nTAG-1\n" + tags.join("\r\n") + "\n" + "excess\n" * 2048
      File.write(File.join(project.dir, ".tags"), lines)
      reg.read_tags(project).should eq(tags)
    end
  end

  it "matches mixed-case ASCII tag prefixes without changing Unicode folding" do
    tags = ["Alpha-Beta", "MiXeD", "Ångström", "서울"]
    ["", "alpha", "mixed", "not", "ång", "서울", "alpha-b", "alpha-beta-x"].each do |prefix|
      Gori::ProjectRegistry::Entry.matches_tag?(tags, prefix).should eq(tags.any?(&.downcase.starts_with?(prefix)))
    end
  end

  it "matches address substrings across case, punctuation and Unicode expansions" do
    project = Gori::Project.new("A Name", "/example/Git-Lab/gori.db")
    entry = Gori::ProjectRegistry::Entry.new(project, "AF31", "Git-Lab", "/home/İpek/Test", ["Red-Team", "Ångström"])
    ["name", "af3", "t-l", "i\u0307pek", "test", "red team", "ång", "#ång"].each do |query|
      entry.matches?(query).should be_true
    end
    entry.matches?("#af3").should be_false
    entry.matches?("T-L").should be_false
  end

  it "counts off-page name and slug hits without opening unrelated sidecars" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      %w[one two three].each_with_index do |name, i|
        project = reg.create("Team-#{name}", tags: ["staff"])
        File.touch(project.db_path, Time.utc(2025, 1, 3 - i))
      end
      File.write(File.join(root, "team-three", ".name"), "Other")
      observed = ObservedRegistry.new(root)
      page, matched, total = observed.entries_page(1, 1, "TEam")
      {matched, total}.should eq({3, 3})
      page.map(&.slug).should eq(["team-two"])
      observed.names.should eq(["team-two"])
      observed.ids.should eq(["team-two"])
      observed.tags.should eq(["team-two"])
      reg.entries_page(0, 1, "staff")[1].should eq(3)
    end
  end

  it "checks the roster without treating an activity change as a rename" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.roster.should be_empty
      a = reg.create("first")
      b = reg.create("second")
      reg.roster.should eq(Set{ {a.dir, a.name}, {b.dir, b.name} })
      File.write(File.join(b.dir, ".name"), "first")
      File.utime(Time.utc, Time.utc, a.db_path)
      reg.roster.should eq(Set{ {a.dir, "first"}, {b.dir, "first"} })
      File.delete(File.join(b.dir, ".name"))
      reg.roster.should eq(reg.list.map { |p| {p.dir, p.name} }.to_set)
    end
  end

  it "orders subsecond activity across the database and WAL, breaking ties by directory" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      first = reg.create("Zeta")
      second = reg.create("Alpha")
      timestamp = Time.utc(2025, 1, 1)
      # Check both orders so the result cannot depend on directory enumeration order.
      [{first, second}, {second, first}].each do |(older, newer)|
        File.touch(older.db_path, timestamp + 100.milliseconds)
        File.touch("#{older.db_path}-wal", timestamp)
        File.touch(newer.db_path, timestamp)
        File.touch("#{newer.db_path}-wal", timestamp + 900.milliseconds)
        projects = reg.list
        projects.map(&.db_path).should eq([newer.db_path, older.db_path])
        Gori::ProjectRegistry.default_of(projects).try(&.db_path).should eq(newer.db_path)
        reg.most_recent.should eq(newer)
      end
      # Alpha's DB and Zeta's WAL now report the same activity time.
      File.touch(second.db_path, timestamp + 900.milliseconds)
      reg.list.should eq([second, first])
      reg.most_recent.should eq(second)
    end
  end

  it "loads only the chosen names and the sidecars required to count and return a page" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      bound = reg.create_for_workspace("Beta Display", File.join(root, "folder-only"))
      reg.most_recent.should be_nil
      reg.find_by_workspace(File.join(root, "folder-only")).should eq(bound)
      reg.set_tags(bound, ["red team"])
      alpha = reg.create("Alpha", tags: ["red team"])
      gamma = reg.create("Gamma")
      [alpha, bound, gamma].each_with_index do |project, i|
        File.touch(project.db_path, Time.utc(2025, 1, 3 - i))
      end

      selected = ObservedRegistry.new(root)
      selected.most_recent.should eq(alpha)
      selected.names.should eq(["alpha"])
      lookup = ObservedRegistry.new(root)
      lookup.find_by_workspace(File.join(root, "missing")).should be_nil
      lookup.names.should be_empty
      [nil, "  ", "#ReD T"].each do |query|
        observed = ObservedRegistry.new(root)
        page, count, total = observed.entries_page(1, 1, query)
        page.should eq([reg.entries[1]])
        page.first.project.should eq(bound)
        count.should eq(query == "#ReD T" ? 2 : 3)
        total.should eq(3)
        observed.names.should eq(["beta-display"])
        observed.ids.should eq(["beta-display"])
        observed.tags.should eq(query == "#ReD T" ? %w[alpha beta-display gamma] : ["beta-display"])
      end
    end
  end

  it "pages the same projects as a full listing for legacy names, tags and workspace paths" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      bound = reg.create_for_workspace("Calendar 일정", File.join(root, "folder-only"))
      File.touch(bound.db_path)
      legacy = reg.create("Legacy Calendar", tags: ["review"])
      File.delete(File.join(legacy.dir, Gori::ProjectRegistry::NAME_FILE))
      all = reg.entries
      [nil, "#", "##ReV", "LEGACY-calendar", "일정", "folder-only", "absent"].each do |query|
        needle = Gori::ProjectRegistry.needle(query)
        matches = needle ? all.select(&.matches?(needle)) : all
        [0, 1, all.size, Int32::MAX].each do |offset|
          expected = matches.skip(offset).first(1)
          reg.entries_page(offset, 1, query).should eq({expected, matches.size, all.size})
        end
      end
      File.write(File.join(legacy.dir, Gori::ProjectRegistry::NAME_FILE), "Updated")
      reg.entries_page(0, 1, "#rev")[0].first.project.name.should eq("Updated")
    end
  end

  it "creates a named project with a slugified directory" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("ACME Red Team!")
      p.name.should eq("ACME Red Team!") # display name preserved
      p.db_path.should eq(File.join(root, "acme-red-team", "gori.db"))
      Dir.exists?(p.dir).should be_true
      p.ephemeral?.should be_false
    end
  end

  it "reads the current workspace on each listing and preserves trailing spaces" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("Planner")
      path = File.join(project.dir, Gori::ProjectRegistry::WORKSPACE_FILE)
      reg.entries.first.workspace.should be_nil
      File.exists?(path).should be_false

      workspace = File.join(root, "notes  ")
      File.write(path, workspace)
      reg.entries.first.workspace.should eq(workspace)
      File.write(path, "")
      reg.entries.first.workspace.should be_nil
      File.delete(path)
      Dir.mkdir(path) # An existing but unreadable sidecar.
      reg.entries.first.workspace.should be_nil
    end
  end

  it "reads a replaced short ID without backfilling blank or absent IDs" do
    with_root do |root|
      reg = ResizedSidecarRegistry.new(root)
      project = reg.create("Plan")
      path = File.join(project.dir, Gori::ProjectRegistry::ID_FILE)
      File.write(path, "  a1b2c3d4\n")
      [0_i64, 2_i64, Int32::MAX.to_i64 + 1].each do |hint|
        reg.old_size = hint
        reg.id_of(project).should eq("a1b2c3d4")
      end
      File.write(path, "  ")
      reg.id_of(project).should be_nil
      File.delete(path)
      reg.id_of(project).should be_nil
      File.exists?(path).should be_false
      Dir.mkdir(path)
      reg.id_of(project).should be_nil
    end
  end

  it "keeps the directory slug across full and tagged pages with stray files" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("Blue Team", tags: ["Desk"])
      Dir.mkdir(File.join(root, "empty"))
      File.write(File.join(root, "notes"), "")
      File.symlink("gone", File.join(root, "dangling"))
      File.symlink(File.basename(project.dir), File.join(root, "alias"))
      all = reg.entries
      all.map(&.slug).sort!.should eq(["alias", File.basename(project.dir)].sort)
      all.map(&.project.name).should eq(["Blue Team", "Blue Team"])
      [nil, "#de"].each do |query|
        reg.entries_page(0, 2, query).should eq({all, 2, 2})
        reg.entries_page(0, 20, query).should eq({all, 2, 2})
        reg.entries_page(1, 1, query).should eq({all.last(1), 2, 2})
        reg.entries_page(4, 0, query).should eq({[] of Gori::ProjectRegistry::Entry, 2, 2})
      end
    end
  end

  it "reads past a replaced workspace at the small sidecar boundary" do
    with_root do |root|
      reg = ResizedSidecarRegistry.new(root)
      project = reg.create("Plan")
      path = File.join(project.dir, Gori::ProjectRegistry::WORKSPACE_FILE)
      [0_i64, 2_i64, 4096_i64].each do |hint|
        reg.old_size = hint
        [0, 4093, 4094, 4095, 4096, 4097, 20_000].each do |size|
          workspace = "a" * size + "한 "
          File.write(path, workspace)
          reg.workspace_of(project).should eq(workspace)
        end
      end
    end
  end

  it "matches one letter in multilingual metadata with the default case mapping" do
    ["서울A", "K씨", "İstanbul", "no\\0hit", "abc\\xffX", "한글"].each do |value|
      ('a'..'z').each do |char|
        letter = char.to_s
        Gori::ProjectRegistry::Entry.contains?(value, letter).should eq(value.downcase.includes?(letter))
      end
    end
  end

  it "reads the current sidecar contents when the earlier size is stale" do
    with_root do |root|
      project = Gori::ProjectRegistry.new(root).create("Planner", tags: ["notes"])
      File.write(File.join(project.dir, Gori::ProjectRegistry::WORKSPACE_FILE), root)
      reg = ResizedSidecarRegistry.new(root)
      [0_i64, Int32::MAX.to_i64 + 1].each do |size|
        reg.old_size = size
        entry = reg.entries.first
        entry.project.name.should eq("Planner")
        entry.tags.should eq(["notes"])
        entry.workspace.should eq(root)
      end
    end
  end

  # `entries` + `Entry#matches?` are the ONE narrowing `gori run project list --query` and
  # MCP `list_projects{query}` share (#1085). Looser than `#find` on purpose: the operator
  # reaching for a listing filter is the one who does not have the exact handle yet.
  it "matches a query as a substring of the name, slug, short id or bound workspace" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.create("ACME Red Team!")
      bound = reg.create_for_workspace("Checkout", "/src/shop/checkout-api")
      Gori::Store.open(bound.db_path).close # the sidecars exist; `list` wants the db too

      entries = reg.entries
      entries.size.should eq(2)
      acme = entries.find { |e| e.slug == "acme-red-team" }.not_nil!
      checkout = entries.find { |e| e.slug == "checkout" }.not_nil!

      acme.matches?("acme").should be_true     # display name, case-folded
      acme.matches?("red-team").should be_true # directory slug
      acme.matches?(acme.id.not_nil!).should be_true
      acme.matches?(acme.id.not_nil![0, 4]).should be_true
      acme.matches?("nope").should be_false

      # Expanded, so on Windows it gains the current drive and its own separators.
      checkout.workspace.should eq(File.expand_path("/src/shop/checkout-api"))
      checkout.matches?(File.join("shop", "checkout")).should be_true # the workspace a headless bind wrote
      acme.matches?(File.join("shop", "checkout")).should be_false

      # An empty needle narrows nothing rather than matching nothing — `needle` folds a
      # blank argument away first, so no caller has to decide that twice.
      acme.matches?("").should be_true
      Gori::ProjectRegistry.needle(nil).should be_nil
      Gori::ProjectRegistry.needle("   ").should be_nil
      Gori::ProjectRegistry.needle("  AcMe ").should eq("acme")
    end
  end

  {% if flag?(:win32) %}
    it "keeps a project named after a Windows device out of that device" do
      with_root do |root|
        reg = Gori::ProjectRegistry.new(root)
        p = reg.create("aux")
        File.basename(p.dir).should eq("_aux")
        Gori::Store.open(p.db_path).close
        reg.find("aux").try(&.db_path).should eq(p.db_path)
      end
    end
  {% end %}

  it "finds a project by display name or directory slug" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("ACME Red Team!")
      Gori::Store.open(p.db_path).close # list/find only sees dirs with a DB file
      reg.find("ACME Red Team!").try(&.db_path).should eq(p.db_path)
      reg.find("acme-red-team").try(&.db_path).should eq(p.db_path)
      reg.find("ACME-RED-TEAM").try(&.db_path).should eq(p.db_path)
      reg.find("missing").should be_nil
    end
  end

  it "assigns a stable short id at create time and resolves it exactly (case-insensitively)" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("api")
      Gori::Store.open(p.db_path).close
      id = reg.id_of(p).not_nil!
      id.should match(/\A[0-9a-f]{8}\z/) # Random::Secure.hex(4)
      reg.find(id).try(&.dir).should eq(p.dir)
      reg.find(id.upcase).try(&.dir).should eq(p.dir)
    end
  end

  {
    "reopens a completed import"                => {"Collision", false, "collision", false},
    "uses the next slug after a colliding name" => {"Collision!", false, "collision-2", true},
    "creates the project after a failed import" => {"Collision", true, "collision", true},
  }.each do |behavior, (requested, fail_import, slug, fresh)|
    it "#{behavior} when creation starts inside the import" do
      with_root do |root|
        reg = Gori::ProjectRegistry.new(root)
        source = reg.create("Source", "archive description")
        importer = PausedImportRegistry.new(root)
        importer.fail_write = fail_import
        imported = Channel(Exception?).new(1)
        spawn do
          importer.import_database("Collision", source.db_path, tags: ["backup"])
          imported.send(nil)
        rescue ex
          imported.send(ex)
        end
        select
        when importer.claimed.receive
        when error = imported.receive
          fail "import ended before its tag write: #{error}"
        end

        created = Channel({Gori::Project, Bool} | Exception).new(1)
        begin
          spawn do
            created.send(reg.create_or_reopen(requested, "creator description"))
          rescue ex
            created.send(ex)
          end
          Fiber.yield
          reg.create("Unrelated") # A different slug stays available during the copy.
          select
          when result = created.receive
            fail "creator entered the import's directory: #{result}"
          else
          end
        ensure
          importer.resume_import.send(nil)
        end
        error = imported.receive
        fail_import ? error.should(be_a(IO::Error)) : error.should(be_nil)
        result = created.receive
        raise result if result.is_a?(Exception)
        project, newly_created = result
        newly_created.should eq(fresh)
        project.dir.should eq(File.join(root, slug))
        reg.tags_of(project).should eq(fresh ? [] of String : ["backup"])
        store = Gori::Store.open(project.db_path)
        begin
          store.setting(Gori::Project::DESCRIPTION_KEY).should eq("creator description")
        ensure
          store.close
        end
        if slug == "collision-2"
          original = reg.find("Collision").not_nil!
          reg.tags_of(original).should eq(["backup"])
          File.read(original.db_path).should eq(File.read(source.db_path))
        end
      end
    end
  end

  it "reopens a published database without needing to write a registry claim" do
    with_root do |root|
      dir = File.join(root, "existing")
      Dir.mkdir_p(dir)
      Gori::Store.open(File.join(dir, Gori::Project::DB_FILE)).close
      # Make root-level claim creation fail even when the spec runs as root.
      File.write(File.join(root, ".claims"), "keep")
      reg = Gori::ProjectRegistry.new(root)
      project, created = reg.create_or_reopen("existing", "new description")
      created.should be_false
      project.dir.should eq(dir)
      File.read(File.join(root, ".claims")).should eq("keep")
    end
  end

  it "leaves the tag sidecar absent for imports with no usable tags" do
    with_root do |root|
      Dir.mkdir(root)
      reg = Gori::ProjectRegistry.new(root)
      source = File.join(root, "snapshot.db")
      File.write(source, "validated archive database")
      untagged = reg.import_database("Untagged", source)
      invalid = reg.import_database("Invalid tags", source, tags: ["a,b"])
      {untagged, invalid}.each do |project|
        File.read(project.db_path).should eq(File.read(source))
        File.exists?(File.join(project.dir, Gori::ProjectRegistry::TAGS_FILE)).should be_false
      end
    end
  end

  it "refuses imports that collide with a display name, slug, or short id" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      same_name = reg.create("Existing")
      id_owner = reg.create("Identifier owner")
      File.write(File.join(id_owner.dir, Gori::ProjectRegistry::ID_FILE), "new-project")
      source = File.tempname("gori-import-source", ".db")
      File.write(source, "validated archive database")

      begin
        same_name_error = expect_raises(Gori::Error) { reg.import_database("Existing", source) }
        same_name_error.message.not_nil!.should contain("already exists")
        slug_error = expect_raises(Gori::Error) { reg.import_database("Existing!", source) }
        slug_error.message.not_nil!.should contain("slug")
        id_error = expect_raises(Gori::Error) { reg.import_database("New Project", source) }
        id_error.message.not_nil!.should contain("short id")

        reg.list.map(&.dir).sort!.should eq([same_name.dir, id_owner.dir].sort)
        File.exists?(same_name.db_path).should be_true
        File.exists?(id_owner.db_path).should be_true
      ensure
        File.delete?(source)
      end
    end
  end

  it "previews an import's name with the same refusals, creating nothing" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.create("Existing")
      before = Dir.children(root).sort
      expect_raises(Gori::Error, /already exists/) { reg.import_target("existing") }
      expect_raises(Gori::Error, /slug/) { reg.import_target("Existing!") }
      expect_raises(Gori::Error, /control characters/) { reg.import_target("bad\e]0;x\a") }
      reg.import_target("  Fresh Copy ").should eq({"Fresh Copy", "fresh-copy"})
      Dir.children(root).sort.should eq(before)
      # A leftover directory with no database is not a listed project, but it is not free.
      Dir.mkdir(File.join(root, "leftover"))
      expect_raises(Gori::Error, /already in use/) { reg.import_target("Leftover") }
    end
  end

  it "resolves a project by a unique id prefix (git-style abbreviation)" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("api")
      Gori::Store.open(p.db_path).close
      id = reg.id_of(p).not_nil!
      reg.find(id[0, 4]).try(&.dir).should eq(p.dir)
      reg.find(id[0, 1]).try(&.dir).should eq(p.dir) # any prefix, while it stays unique
    end
  end

  it "reads just the winning name for an exact ID, including ties and a competing slug" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      alpha = reg.create("Alpha Display")
      beta = reg.create("Beta Display")
      other = reg.create("abcd1234")
      time = Time.utc(2025, 1, 1)
      [alpha, beta, other].each { |project| File.touch(project.db_path, time) }
      [alpha, beta].each { |project| File.write(File.join(project.dir, Gori::ProjectRegistry::ID_FILE), "abcd1234") }
      File.write(File.join(other.dir, Gori::ProjectRegistry::ID_FILE), "00000000")
      reg.find("abcd1234").should eq(alpha)
      File.touch("#{beta.db_path}-wal", time + 1.second)
      observed = ObservedRegistry.new(root)
      observed.find("  ABCD1234 ").should eq(beta)
      observed.names.should eq([reg.slug_of(beta)])
      observed.ids.sort.should eq(%w[abcd1234 alpha-display beta-display])
    end
  end

  it "keeps the listing order in a refusal for ambiguous display names" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      %w[Alpha Gamma Beta].each_with_index do |name, i|
        project = reg.create(name)
        File.touch(project.db_path, Time.utc(2025, 1, i + 1))
        File.write(File.join(project.dir, Gori::ProjectRegistry::NAME_FILE), "Team")
      end
      ex = expect_raises(Gori::ProjectRegistry::Ambiguous) { reg.find("team") }
      ex.candidates.should eq(reg.list)
    end
  end

  it "returns nil for an ambiguous id prefix rather than guessing" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      a = reg.create("alpha")
      Gori::Store.open(a.db_path).close
      b = reg.create("beta")
      Gori::Store.open(b.db_path).close
      # Pin colliding ids so the prefix is deterministically shared.
      File.write(File.join(a.dir, Gori::ProjectRegistry::ID_FILE), "abcd1111")
      File.write(File.join(b.dir, Gori::ProjectRegistry::ID_FILE), "abcd2222")
      reg.find("abcd").should be_nil                   # shared prefix → ambiguous → nil
      reg.find("abcd1").try(&.dir).should eq(a.dir)    # now unique
      reg.find("abcd2222").try(&.dir).should eq(b.dir) # exact id
    end
  end

  it "prefers an exact slug/name over another project's id prefix (no hex-name shadowing)" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      a = reg.create("alpha")
      Gori::Store.open(a.db_path).close
      File.write(File.join(a.dir, Gori::ProjectRegistry::ID_FILE), "cafe1234")
      # A hex-like display name that also equals a prefix of a's id.
      b = reg.create("cafe")
      Gori::Store.open(b.db_path).close
      reg.find("cafe").try(&.dir).should eq(b.dir) # exact slug/name wins over the id prefix
    end
  end

  it "keeps the short id stable and resolvable across a rename that drifts the slug" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("api")
      Gori::Store.open(p.db_path).close
      id = reg.id_of(p).not_nil!
      renamed = reg.rename(p, "Payment API")
      reg.id_of(renamed).should eq(id)                    # rename never touches .id
      reg.find(id).try(&.dir).should eq(p.dir)            # same opaque handle still resolves
      reg.find("api").try(&.dir).should eq(p.dir)         # frozen slug still resolves
      reg.find("Payment API").try(&.dir).should eq(p.dir) # and the new display name
    end
  end

  it "keeps the id when create reopens an existing same-name project (write-if-absent)" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      first = reg.create("api")
      Gori::Store.open(first.db_path).close
      id = reg.id_of(first).not_nil!
      again = reg.create("api") # same slug → reopen, must not re-roll the id
      reg.id_of(again).should eq(id)
    end
  end

  it "resolves a legacy project (no .id) by slug/name and never backfills one" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("legacy")
      Gori::Store.open(p.db_path).close
      File.delete(File.join(p.dir, Gori::ProjectRegistry::ID_FILE)) # created before ids existed
      reg.id_of(p).should be_nil
      reg.find("legacy").try(&.dir).should eq(p.dir) # display name / slug still resolve
      reg.find(reg.slug_of(p)).try(&.dir).should eq(p.dir)
      reg.id_of(p).should be_nil # find/list are read-only — no write-on-read backfill
    end
  end

  it "lists created projects (and ignores temp/hidden dirs)" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      a = reg.create("alpha")
      Gori::Store.open(a.db_path).close # give it a real DB file so it lists
      reg.temp("xyz")                   # hidden temp dir, must not be listed

      names = reg.list.map(&.name)
      names.should contain("alpha")
      names.should_not contain("temp")
    end
  end

  it "makes temp projects ephemeral and cleans them up" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      t = reg.temp("tok123")
      t.ephemeral?.should be_true
      Dir.exists?(t.dir).should be_true
      t.cleanup
      Dir.exists?(t.dir).should be_false
    end
  end

  it "deletes a project from disk" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("doomed")
      Gori::Store.open(p.db_path).close
      reg.delete(p)
      Dir.exists?(p.dir).should be_false
      reg.list.map(&.name).should_not contain("doomed")
    end
  end

  it "keeps the project when `only_if` says no under the open lock" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("kept")
      Gori::Store.open(p.db_path).close
      expect_raises(Gori::Error, /changed since it was checked/) { reg.delete(p, -> { false }) }
      Dir.exists?(p.dir).should be_true
    end
  end

  it "clears the `gori run` default pin only when it deletes the pinned project" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      kept = reg.create("kept")
      pinned = reg.create("pinned")
      File.write(reg.default_pin_path, "#{reg.id_of(pinned)}\n")
      reg.delete(kept).should be_false
      reg.default_pin.should eq(reg.id_of(pinned))
      reg.delete(pinned).should be_true
      File.exists?(reg.default_pin_path).should be_false
    end
  end

  it "keeps a new default pinned during the old project's deletion preflight" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      old = reg.create("old")
      new_pin = reg.id_of(reg.create("new")).not_nil!
      reg.pin_default("old").should be_true
      peer = Gori::ProjectRegistry.new(root)
      reg.delete(old, -> {
        peer.pin_default(new_pin)
      }).should be_false
      reg.default_pin.should eq(new_pin)
      Dir.exists?(old.dir).should be_false
    end
  end

  it "looks up a project after acquiring the pin lock" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      previous = reg.create("default")
      target = reg.create("target")
      reg.pin_default("default").should be_true
      result = Channel(Bool).new(1)
      File.open(File.join(root, Gori::ProjectRegistry::DEFAULT_PIN_LOCK), "a") do |lock|
        lock.flock_exclusive
        spawn { result.send(Gori::ProjectRegistry.new(root).pin_default("target")) }
        Fiber.yield
        # A delete holding this lock can remove the target before the switch runs.
        FileUtils.rm_r(target.dir)
      end
      result.receive.should be_false
      reg.default_pin.should eq(reg.id_of(previous))
      reg.clear_default_pin.should be_true
      reg.default_pin.should be_nil
    end
  end

  it "clears an absent default without creating the projects directory" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.clear_default_pin.should be_false
      Dir.exists?(root).should be_false
      Dir.mkdir(root)
      reg.clear_default_pin.should be_false
      Dir.children(root).should be_empty
    end
  end

  it "reports a failed directory removal and leaves the default pin alone" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("pinned")
      id = reg.id_of(project).not_nil!
      File.write(reg.default_pin_path, id)
      # Move the directory after the preflight without relying on chmod (ineffective
      # under root). No other process has this database open.
      File.delete?(Gori::OpenLock.path(project.db_path))
      moved = File.join(root, "moved")
      expect_raises(Gori::Error, /could not remove/) do
        reg.delete(project, -> {
          File.rename(project.dir, moved)
          true
        })
      end
      reg.default_pin.should eq(id)
      File.rename(moved, project.dir)
      reg.delete(project).should be_true
    end
  end

  it "only reports clearing the default pin when its removal succeeded" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("pinned")
      File.write(reg.default_pin_path, reg.id_of(project).not_nil!)
      # A nonempty directory at the pin path cannot be unlinked on any platform.
      reg.delete(project, -> {
        File.delete(reg.default_pin_path)
        Dir.mkdir(reg.default_pin_path)
        File.touch(File.join(reg.default_pin_path, "keep"))
        true
      }).should be_false
      Dir.exists?(project.dir).should be_false
      Dir.exists?(reg.default_pin_path).should be_true
    end
  end

  it "reports a refused description write before replacing tags on reopen" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      original = reg.create("docs", "original description", tags: ["old"])
      id = reg.id_of(original)
      store = Gori::Store.open(original.db_path)
      begin
        store.set_setting("other.setting", "keep").should be_true
        store.@db.exec("CREATE TRIGGER refuse_description BEFORE UPDATE OF value ON settings " \
                       "WHEN NEW.key = 'description' BEGIN SELECT RAISE(ABORT, 'description write refused'); END")
        expect_raises(Gori::Error, /could not save project settings/) do
          reg.create_or_reopen("docs", "new description", tags: ["new"])
        end
        store.setting(Gori::Project::DESCRIPTION_KEY).should eq("original description")
        reg.tags_of(original).should eq(["old"])
        store.@db.exec("DROP TRIGGER refuse_description")

        restored, created = reg.create_or_reopen("docs", "new description", tags: ["new"])
        created.should be_false
        reg.id_of(restored).should eq(id)
        reg.tags_of(restored).should eq(["new"])
        store.setting(Gori::Project::DESCRIPTION_KEY).should eq("new description")
        store.setting("other.setting").should eq("keep")
      ensure
        store.close
      end
    end
  end

  it "reports a project metadata failure after committing the description if tags cannot be replaced" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("docs", "before")
      path = File.join(project.dir, Gori::ProjectRegistry::TAGS_FILE)
      Dir.mkdir(path)
      File.touch(File.join(path, "keep"))
      expect_raises(Gori::Error, /description was saved.*tags were not saved/) do
        reg.create_or_reopen("docs", "after", tags: ["new"])
      end
      Gori::OpenLock.in_use?(project.db_path).should be_false
      store = Gori::Store.open(project.db_path)
      begin
        store.setting(Gori::Project::DESCRIPTION_KEY).should eq("after")
      ensure
        store.close
      end
      File.exists?(File.join(path, "keep")).should be_true
    end
  end

  it "refuses a create whose display name cannot be saved, then retries the original slug" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      dir = File.join(root, "client-report")
      name_path = File.join(dir, Gori::ProjectRegistry::NAME_FILE)
      Dir.mkdir_p(name_path)
      keep = File.join(name_path, "keep")
      File.touch(keep)

      expect_raises(Gori::ProjectRegistry::CreateWriteError, /could not save project display name/) do
        reg.create_or_reopen("Client Report!", "notes", tags: ["client"])
      end
      File.exists?(keep).should be_true
      File.exists?(File.join(dir, Gori::ProjectRegistry::ID_FILE)).should be_false
      reg.list.should be_empty

      File.delete(keep)
      Dir.delete(name_path)
      project, created = reg.create_or_reopen("Client Report!", "notes", tags: ["client"])
      created.should be_true
      project.dir.should eq(dir)
      reg.find("Client Report!").should eq(project)
      reg.list.should eq([project])
    end
  end

  it "refuses to reopen or duplicate an existing project whose display name is unreadable" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      original = reg.create("Client Report!", "original notes", tags: ["old"])
      name_path = File.join(original.dir, Gori::ProjectRegistry::NAME_FILE)
      File.delete(name_path)
      Dir.mkdir(name_path)
      File.touch(File.join(name_path, "keep"))
      reg.list.first.name.should eq("client-report")
      ["Client Report!", "client-report"].each do |name|
        expect_raises(Gori::ProjectRegistry::CreateWriteError, /could not read project display name/) do
          reg.create_or_reopen(name, "replacement", tags: ["new"])
        end
      end
      reg.list.size.should eq(1)
      reg.tags_of(original).should eq(["old"])
      File.exists?(File.join(name_path, "keep")).should be_true
      store = Gori::Store.open(original.db_path)
      begin
        store.setting(Gori::Project::DESCRIPTION_KEY).should eq("original notes")
      ensure
        store.close
      end
    end
  end

  it "persists the verbatim display name so list doesn't revert it to the slug" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("ACME Red Team!")
      Gori::Store.open(p.db_path).close
      # A fresh registry (as on TUI restart / `gori run project`) must still show the
      # verbatim name, not the lossy directory slug "acme-red-team".
      Gori::ProjectRegistry.new(root).list.map(&.name).should contain("ACME Red Team!")
    end
  end

  it "refuses to delete a project a live instance is capturing into (no silent orphan)" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("busy")
      Gori::Store.open(p.db_path).close
      lock = Gori::CaptureLock.try_at(Gori::CaptureLock.path(p.dir)).not_nil! # simulate a live capturer holding the lock
      begin
        expect_raises(Gori::Error, /in use/) { reg.delete(p) }
        Dir.exists?(p.dir).should be_true # not wiped out from under the capturer
      ensure
        lock.close
      end
      reg.delete(p) # lock released → deletion proceeds
      Dir.exists?(p.dir).should be_false
    end
  end

  it "renames the display name without moving the project directory" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("old name")
      Gori::Store.open(p.db_path).close
      dir_before = p.dir
      renamed = reg.rename(p, "New Label!")
      renamed.name.should eq("New Label!")
      renamed.dir.should eq(dir_before) # slug stays put
      # Fresh registry (picker restart) must surface the new label, not the slug.
      Gori::ProjectRegistry.new(root).list.map(&.name).should contain("New Label!")
      Gori::ProjectRegistry.new(root).find("New Label!").try(&.dir).should eq(dir_before)
      Gori::ProjectRegistry.new(root).find("old-name").try(&.dir).should eq(dir_before) # slug still resolves
    end
  end

  # #1163. Built by hand, the way an older gori (or a rename) could leave it: "Client 2024"
  # owns slug `client-2024`, and a second project is NAMED `client-2024` under `-2`.
  it "refuses a name that is one project's slug and another project's display name" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      older = reg.create("Client 2024")
      twin_dir = File.join(root, "client-2024-2")
      Dir.mkdir_p(twin_dir)
      File.write(File.join(twin_dir, Gori::ProjectRegistry::NAME_FILE), "client-2024")
      File.write(File.join(twin_dir, Gori::ProjectRegistry::ID_FILE), "feedf00d")
      Gori::Store.open(File.join(twin_dir, Gori::Project::DB_FILE)).close

      ex = expect_raises(Gori::ProjectRegistry::Ambiguous) { reg.find("client-2024") }
      ex.candidates.map(&.dir).sort!.should eq([older.dir, twin_dir].sort)
      msg = ex.message.not_nil!
      msg.should contain("\"Client 2024\" by slug")
      msg.should contain("slug client-2024-2, id feedf00d")
      # Each stays reachable by a handle only it answers to.
      reg.find("Client 2024").try(&.dir).should eq(older.dir)
      reg.find("client-2024-2").try(&.dir).should eq(twin_dir)
      reg.find("feedf00d").try(&.dir).should eq(twin_dir)
    end
  end

  it "lets the slug decide among same-named projects, and refuses when no slug is among them" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      api = reg.create("api")
      ["api-2", "my-api", "my-api-2"].each_with_index do |slug, i|
        dir = File.join(root, slug)
        Dir.mkdir_p(dir)
        File.write(File.join(dir, Gori::ProjectRegistry::NAME_FILE), i == 0 ? "api" : "My API")
        Gori::Store.open(File.join(dir, Gori::Project::DB_FILE)).close
      end
      reg.find("api").try(&.dir).should eq(api.dir) # never `api-2` by MRU order
      expect_raises(Gori::ProjectRegistry::Ambiguous, /is ambiguous/) { reg.find("my api") }
      reg.find("my-api-2").try(&.dir).should eq(File.join(root, "my-api-2"))
    end
  end

  it "refuses to create or rename a project onto another project's slug or short id" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      client = reg.create("Client 2024")
      expect_raises(Gori::Error, /already the directory slug of project "Client 2024"/) do
        reg.create_or_reopen("client-2024")
      end
      Dir.exists?(File.join(root, "client-2024-2")).should be_false # refused before any mkdir
      reg.find("client-2024").try(&.dir).should eq(client.dir)

      other = reg.create("other")
      id = reg.id_of(client).not_nil!
      expect_raises(Gori::Error, /short id/) { reg.create_or_reopen(id) }
      expect_raises(Gori::Error, /directory slug/) { reg.rename(other, "CLIENT-2024") }
      reg.find("other").try(&.dir).should eq(other.dir) # the refused rename wrote nothing

      # Not collisions: reopening by the same name, and renaming onto the project's own slug.
      reg.create_or_reopen("Client 2024")[1].should be_false
      reg.rename(other, "other").name.should eq("other")
    end
  end

  # The slug match is case-insensitive, so `create foo` reopens `Foo` — and used to rewrite its
  # `.name` to `foo` while reporting "already exists — reopened".
  it "reopens a project under another letter case without renaming it" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      first = reg.create("Foo")
      again, created = reg.create_or_reopen("foo")
      created.should be_false
      again.dir.should eq(first.dir)
      again.name.should eq("Foo")
      reg.list.map(&.name).should eq(["Foo"])
    end
  end

  it "reopens a renamed project by its current display name" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      original = reg.create("Old label", tags: ["original"])
      id = reg.id_of(original).not_nil!
      renamed = reg.rename(original, "New label")

      reopened, created = reg.create_or_reopen("new LABEL")
      created.should be_false
      reopened.should eq(renamed)
      reg.id_of(reopened).should eq(id)
      reg.tags_of(reopened).should eq(["original"])
      reg.list.map(&.dir).should eq([original.dir])
    end
  end

  it "reopens an existing name that does not need a new directory slug" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      renamed = reg.rename(reg.create("Symbolic"), "!!!")
      reg.create_or_reopen("!!!").should eq({renamed, false})
    end
  end

  it "refuses to reopen an ambiguous display name away from its slug" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      first = reg.rename(reg.create("One"), "Shared label")
      second = reg.rename(reg.create("Two"), "Shared label")
      expected_dirs = [first.dir, second.dir].sort!

      ex = expect_raises(Gori::ProjectRegistry::Ambiguous) { reg.create_or_reopen("Shared label") }
      ex.candidates.map(&.dir).sort!.should eq(expected_dirs)
      reg.list.map(&.dir).sort!.should eq(expected_dirs)
    end
  end

  it "refuses an ambiguous reopen even when the slugified name is an existing directory" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      original = reg.create("Shared label", tags: ["original"])
      other = reg.rename(reg.create("Other", tags: ["other"]), "Shared label")

      expect_raises(Gori::ProjectRegistry::Ambiguous) do
        reg.create_or_reopen("Shared label", tags: ["replacement"])
      end
      reg.tags_of(original).should eq(["original"])
      reg.tags_of(other).should eq(["other"])
    end
  end

  # A 300-character name made a 300-byte directory name, which every filesystem refuses:
  # create failed on every surface with the OS's raw "File name too long".
  it "caps a long name's slug and keeps two long names that share a head apart" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      long = "a" * 290 + "-one"
      project, created = reg.create_or_reopen(long)
      created.should be_true
      slug = reg.slug_of(project)
      slug.bytesize.should be <= Gori::ProjectRegistry::MAX_SLUG
      slug.should start_with("aaaa")
      project.name.should eq(long) # the display name is kept whole
      reg.find(long).try(&.dir).should eq(project.dir)
      reg.find(slug).try(&.dir).should eq(project.dir)

      reg.create_or_reopen(long.upcase).should eq({reg.find(long).not_nil!, false}) # same name reopens
      other = reg.create("a" * 290 + "-two")
      other.dir.should_not eq(project.dir)
      reg.slug_of(other).bytesize.should be <= Gori::ProjectRegistry::MAX_SLUG
      # A name short enough keeps its slug exactly, so no existing project's directory moves.
      reg.slug_of(reg.create("b" * Gori::ProjectRegistry::MAX_SLUG)).should eq("b" * Gori::ProjectRegistry::MAX_SLUG)
    end
  end

  it "reopens a project whose uncapped slug directory predates the cap" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      name = "c" * (Gori::ProjectRegistry::MAX_SLUG + 1) # no longer: Windows caps a path at 260
      Dir.mkdir_p(File.join(root, name))                 # a project created before slugs were capped
      legacy = reg.create_or_reopen(name).first
      legacy.dir.should eq(File.join(root, name))
      reg.create_or_reopen(name).should eq({legacy, false})
    end
  end

  it "rejects a blank rename" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("keep")
      Gori::Store.open(p.db_path).close
      expect_raises(Gori::Error, /invalid project name/) { reg.rename(p, "   ") }
      reg.find("keep").should_not be_nil
    end
  end

  it "rejects terminal control characters in names on create, rename and import" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("keep")
      imported_db = File.tempname("gori-name-import")
      begin
        File.copy(project.db_path, imported_db)
        ["escape\e]0;owned\a", "line\nfeed", "c1\u{009b}name"].each do |name|
          expect_raises(Gori::Error, /control characters/) { reg.create(name) }
          expect_raises(Gori::Error, /control characters/) { reg.rename(project, name) }
          expect_raises(Gori::Error, /control characters/) { reg.import_database(name, imported_db) }
        end
        reg.list.map(&.name).should eq(["keep"])
      ensure
        File.delete?(imported_db)
      end
    end
  end

  it "strips boundary whitespace before rejecting internal name controls" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.create("demo\n").name.should eq("demo")
      expect_raises(Gori::Error, /control characters/) { reg.create("de\nmo") }
    end
  end
end

describe Gori::Session do
  # Session.open installs the effective Settings bind over its Config, so these examples must
  # not inherit the developer's real default port. A running gori on 8070 otherwise turns every
  # "first" session below into capture-off before the behavior under test is reached.
  around_each do |example|
    saved_bind_port = Gori::Settings.bind_port
    saved_cli_bind_port = Gori::Settings.cli_bind_port
    available = TCPServer.new("127.0.0.1", 0)
    Gori::Settings.bind_port = available.local_address.port
    Gori::Settings.cli_bind_port = nil
    available.close
    begin
      example.run
    ensure
      Gori::Settings.bind_port = saved_bind_port
      Gori::Settings.cli_bind_port = saved_cli_bind_port
    end
  end

  it "opens a project store + proxy and captures, then cleans up a temp project" do
    with_root do |root|
      ca_dir = File.join(root, "ca")
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(ca_dir)
      registry = Gori::Verbs.registry
      config = Gori::Config.new(listen: "127.0.0.1", port: 0)
      project = Gori::ProjectRegistry.new(root).temp("sess")

      session = Gori::Session.open(config, ca, registry, project)
      session.capturing?.should be_true
      session.proxy.port.should be > 0
      session.store.count.should eq(0)
      dir = project.dir
      session.close # stops proxy, closes store, removes temp dir
      Dir.exists?(dir).should be_false
    end
  end

  it "flips upstream TLS verification live across config, tunnel, and probe" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      config = Gori::Config.new(listen: "127.0.0.1", port: 0) # insecure_upstream defaults false → verify on
      project = Gori::ProjectRegistry.new(root).temp("verify")

      session = Gori::Session.open(config, ca, registry, project)
      begin
        # Baseline: verify on everywhere the toggle reaches.
        session.config.insecure_upstream?.should be_false
        session.tunnel.verify_upstream?.should be_true
        session.probe.verify_upstream?.should be_true

        session.set_verify_upstream(false)
        session.config.insecure_upstream?.should be_true # repeater/fuzzer/miner read this per send
        session.tunnel.verify_upstream?.should be_false  # next CONNECT skips verification
        session.probe.verify_upstream?.should be_false   # next active probe skips verification

        session.set_verify_upstream(true) # and back on
        session.config.insecure_upstream?.should be_false
        session.tunnel.verify_upstream?.should be_true
        session.probe.verify_upstream?.should be_true
      ensure
        session.close
      end
    end
  end

  it "opens in capture-off mode (non-fatal) when the bind port is already taken" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      reg = Gori::ProjectRegistry.new(root)

      first = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, reg.temp("a"))
      first.capturing?.should be_true
      taken = first.proxy.port

      # second session on the SAME port: the bind fails, but the project still
      # opens (capture off) — History/Repeater read the store / dial directly.
      second = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: taken), ca, registry, reg.temp("b"))
      second.bind_error.should_not be_nil
      second.capturing?.should be_false
      second.store.count.should eq(0) # the store is fully usable

      first.close
      second.close
    end
  end

  it "opens VIEW-ONLY when another instance already holds the project capture lock" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).temp("shared")

      # Simulate another LIVE instance holding the lock (a separate open fd → a
      # distinct OFD, which flock treats independently and so denies us).
      held = File.open(Gori::CaptureLock.path(project.dir), "w")
      held.flock_exclusive(blocking: false)

      s = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project, bind_fallback: true)
      s.capturing?.should be_false # did NOT bind a 2nd listener
      s.bind_error.should_not be_nil
      s.capturing_lock_held?.should be_false # view-only: we do not own the lock
      s.store.count.should eq(0)             # the store is fully usable
      s.close

      held.flock_unlock
      held.close
    end
  end

  it "captures when the lock is free, releasing it on close so a later open can take over" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).create("free") # persistent: dir survives close

      a = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project)
      a.capturing?.should be_true
      a.capturing_lock_held?.should be_true
      a.close # releases the lock (dir kept — not ephemeral)

      b = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project)
      b.capturing?.should be_true # the lock was freed on a.close
      b.capturing_lock_held?.should be_true
      b.close
    end
  end

  it "auto-falls-back to a free port for a DIFFERENT project when the configured port is taken" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      reg = Gori::ProjectRegistry.new(root)

      first = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, reg.temp("a"))
      first.capturing?.should be_true
      taken = first.proxy.port

      # Different project (own dir → own lock), same port, WITH fallback → its own port.
      second = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: taken), ca, registry, reg.temp("b"), bind_fallback: true)
      second.capturing?.should be_true       # acquired its own lock + bound
      second.proxy.port.should_not eq(taken) # fell back to a free port

      first.close
      second.close
    end
  end

  it "toggle_capture takes over the project lock once the prior holder releases" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).temp("toggle")

      held = File.open(Gori::CaptureLock.path(project.dir), "w")
      held.flock_exclusive(blocking: false)

      s = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project, bind_fallback: true)
      s.capturing?.should be_false
      s.toggle_capture.should be_false # lock still held by `held` → refused, no bind

      held.flock_unlock
      held.close

      s.toggle_capture.should be_true # now acquires the freed lock and starts
      s.capturing?.should be_true
      s.close
    end
  end

  it "abandons orphan Pending flows when the session closes" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).create("abandon") # persistent: dir survives close

      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project)
      pending_id = session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h", port: 80, method: "GET", target: "/hang",
        http_version: "HTTP/1.1", head: "GET /hang HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
      session.close

      store = Gori::Store.open(project.db_path)
      begin
        detail = store.get_flow(pending_id).not_nil!
        detail.row.state.should eq(Gori::Store::FlowState::Error)
        detail.error.should eq("proxy stopped before response")
      ensure
        store.close
      end
    end
  end

  it "abandons a live Pending capture when the session closes during an upstream hang" do
    with_root do |root|
      origin_port = start_hanging_origin
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).create("hang-close")

      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project)
      proxy_port = session.proxy.port

      spawn do
        client = TCPSocket.new("127.0.0.1", proxy_port)
        client << "GET /hang HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
        client.flush
        client.close
      rescue
      end

      pending_id = nil.as(Int64?)
      40.times do
        session.store.recent_flows(5).each do |row|
          if row.state == Gori::Store::FlowState::Pending
            pending_id = row.id
            break
          end
        end
        break if pending_id
        sleep 0.05.seconds
      end
      pending_id.should_not be_nil

      session.close

      store = Gori::Store.open(project.db_path)
      begin
        detail = store.get_flow(pending_id.not_nil!).not_nil!
        detail.row.state.should eq(Gori::Store::FlowState::Error)
        detail.error.should eq("proxy stopped before response")
      ensure
        store.close
      end
    end
  end
end

describe "Gori::ProjectRegistry tags" do
  it "compares shared tag suffixes without folding ASCII punctuation or prefixes together" do
    raw = %w[Team-1 team-2 tEAM-1 worker WORKER Team-11 @team-1 `team-1]
    Gori::ProjectRegistry.normalize_tags(raw).should eq(%w[Team-1 team-2 worker Team-11 @team-1 `team-1])
  end

  it "keeps distinct tags after repeated lines and repeated invalid spellings" do
    raw = Array.new(512, "# a b") + Array.new(64, "bad,tag") + ["A-B", "new"]
    Gori::ProjectRegistry.salvage_tags(raw).should eq(["a-b", "new"])
    expect_raises(Gori::Error, /commas/) { Gori::ProjectRegistry.normalize_tags(raw) }
  end

  it "keeps strict tag failures while listings skip damaged lines" do
    invalid = String.new(Bytes[0xff])
    too_long = "한" * 33
    raw = [invalid, "ok", "a,b", "broken\0tag", too_long, "next"]
    Gori::ProjectRegistry.salvage_tags(raw).should eq(["ok", "next"])
    expect_raises(Gori::Error, /valid UTF-8/) { Gori::ProjectRegistry.normalize_tags(raw) }
    expect_raises(Gori::Error, /at most 32/) { Gori::ProjectRegistry.normalize_tags([too_long]) }
  end

  it "ignores empty tag lines and checks controls after joining words" do
    raw = ["", "\t", " # a b ", "", "c\td", "a b", ""]
    Gori::ProjectRegistry.normalize_tags(raw).should eq(["a-b", "c-d"])
    expect_raises(Gori::Error, /control/) { Gori::ProjectRegistry.normalize_tags(raw + ["x\0"]) }
  end

  it "keeps both the ordinary and normalized tag spellings of a query" do
    Gori::ProjectRegistry::Entry::Filter.new("work").tag.should eq("work")
    Gori::ProjectRegistry::Entry::Filter.new("##work").tag.should eq("work")
    Gori::ProjectRegistry::Entry::Filter.new("team\tname").tag.should eq("team-name")
    Gori::ProjectRegistry::Entry::Filter.new("#서울 서부").tag.should eq("서울-서부")
  end

  it "returns the same already folded ASCII needle while preserving Unicode expansion" do
    plain = "team-1"
    Gori::ProjectRegistry.needle(plain).not_nil!.same?(plain).should be_true
    Gori::ProjectRegistry.needle("  TEAM-1 ").should eq(plain)
    Gori::ProjectRegistry.needle(" İ ").should eq("i\u0307")
    Gori::ProjectRegistry.needle("  ").should be_nil
  end

  it "keeps ASCII punctuation, length boundaries and whitespace rules for a single tag" do
    tag = "a" * 32
    Gori::ProjectRegistry.normalize_tags([tag, "A" * 32, "a#b", " #  a\tb "]).should eq([tag, "a#b", "a-b"])
    Gori::ProjectRegistry.normalize_tags(["한" * 32]).should eq(["한" * 32])
    ["a,b", "a" * 33, "\u007f", "x\0y", "\xff"].each do |bad|
      expect_raises(Gori::Error) { Gori::ProjectRegistry.normalize_tags([bad]) }
    end
  end

  it "breaks equal tag totals and equal spelling counts by first appearance" do
    rows = [["Beta", "abc"], ["ABC", "BETA"], ["Last"]].map_with_index do |tags, i|
      p = Gori::Project.new(i.to_s, "/p/#{i}/gori.db")
      Gori::ProjectRegistry::Entry.new(p, nil, i.to_s, nil, tags)
    end
    Gori::ProjectRegistry.tag_counts(rows).should eq([{"Beta", 2}, {"abc", 2}, {"Last", 1}])
    Gori::ProjectRegistry.tag_counts(rows.reverse).should eq([{"ABC", 2}, {"BETA", 2}, {"Last", 1}])
  end

  it "normalizes tags: trims, drops a leading #, joins words with -, keeps case and dedups by case" do
    Gori::ProjectRegistry.normalize_tags(["  #Web ", "red team", "web", "모바일", "", "##api"]).should eq(["Web", "red-team", "모바일", "api"])
  end

  it "refuses a comma, a control character, an overlong tag and too many tags" do
    expect_raises(Gori::Error, /commas/) { Gori::ProjectRegistry.normalize_tags(["a,b"]) }
    expect_raises(Gori::Error, /commas/) { Gori::ProjectRegistry.normalize_tags(["a\u0007"]) }
    expect_raises(Gori::Error, /at most 32/) { Gori::ProjectRegistry.normalize_tags(["x" * 33]) }
    expect_raises(Gori::Error, /too many/) { Gori::ProjectRegistry.normalize_tags((1..11).map(&.to_s)) }
    expect_raises(Gori::Error, /UTF-8/) { Gori::ProjectRegistry.normalize_tags([String.new(Bytes[0xff])]) }
  end

  it "retains the first spelling and applies the salvage limit before the final cleanup" do
    registry = Gori::ProjectRegistry
    tags = ["# #", "  Web ", "weB", "bad,tag", "모바일", String.new(Bytes[255])] + (1..20).map(&.to_s)
    registry.salvage_tags(tags).should eq(["Web", "모바일"] + (1..7).map(&.to_s))
    registry.salvage_tags(["# #Web", "WEB", "web", "서울"]).should eq(["Web", "서울"])
    registry.normalize_tags(["Web"]).should eq(["Web"])
    registry.normalize_tags([" A ", "B", "#a", "b", "two  words"]).should eq(["A", "B", "two-words"])
    expect_raises(Gori::Error, /commas/) do
      registry.normalize_tags((1..20).map(&.to_s) + ["bad,tag"])
    end
  end

  it "adopts peer tags on an unchanged edit and accepts a convergent edit" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("reports", tags: ["old"])
      before = reg.read_tags(project)
      peer = Gori::ProjectRegistry.new(root)
      peer.create_or_reopen("reports", tags: ["new"])
      reg.set_tags(project, before, expected: before).should eq(["new"])
      reg.set_tags(project, ["new"], expected: before).should eq(["new"])
      reg.read_tags(project).should eq(["new"])
    end
  end

  it "refuses to edit an unreadable tag sidecar while listings can still show the project" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("reports")
      path = File.join(project.dir, Gori::ProjectRegistry::TAGS_FILE)
      Dir.mkdir(path)
      File.touch(File.join(path, "keep"))
      reg.entries.first.tags.should be_empty
      expect_raises(Gori::Error, /could not read project tags/) { reg.read_tags(project) }
      expect_raises(Gori::Error, /could not read project tags/) do
        reg.set_tags(project, ["mine"], expected: [] of String)
      end
      File.exists?(File.join(path, "keep")).should be_true
    end
  end

  it "compares the tag editor snapshot after acquiring the writers' lock" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      project = reg.create("reports", tags: ["old"])
      done = Channel(String?).new(1)
      File.open(File.join(project.dir, Gori::ProjectRegistry::TAGS_LOCK), "a") do |lock|
        lock.flock_exclusive
        spawn do
          reg.set_tags(project, ["draft"], expected: ["old"])
          done.send(nil)
        rescue ex : Gori::Error
          done.send(ex.message)
        end
        Fiber.yield
        select
        when done.receive
          fail "tag edit bypassed the active writer"
        else
        end
        File.write(File.join(project.dir, Gori::ProjectRegistry::TAGS_FILE), "peer\n")
      end
      done.receive.should match(/changed elsewhere/)
      reg.tags_of(project).should eq(["peer"])
    end
  end

  it "stores tags at create, keeps them on a plain reopen, replaces them on a tagged one" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("Acme", tags: ["web", "external"])
      reg.tags_of(p).should eq(["web", "external"])
      reg.create("Acme")
      reg.tags_of(p).should eq(["web", "external"])
      reg.create("Acme", tags: [] of String)
      reg.tags_of(p).should be_empty
      File.exists?(File.join(p.dir, Gori::ProjectRegistry::TAGS_FILE)).should be_false
      reg.set_tags(p, ["api"]).should eq(["api"])
      reg.entries.first.tags.should eq(["api"])
    end
  end

  it "salvages a hand-edited sidecar instead of refusing every later edit" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      p = reg.create("Acme")
      File.write(File.join(p.dir, Gori::ProjectRegistry::TAGS_FILE), "web\na,b\nWEB\n" + (1..12).map { |i| "t#{i}\n" }.join)
      tags = reg.tags_of(p)
      tags.first.should eq("web")
      tags.size.should eq(Gori::ProjectRegistry::MAX_TAGS)
      tags.should_not contain("a,b")
      reg.set_tags(p, tags.first(9) + ["new"]).last.should eq("new")
    end
  end

  it "creates nothing when a tag is refused" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      expect_raises(Gori::Error) { reg.create("Acme", tags: ["a,b"]) }
      reg.list.should be_empty
    end
  end

  it "counts tags across projects, case-folded, most-used first under the majority spelling" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.create("a", tags: ["web", "mobile"])
      reg.create("b", tags: ["Web"])
      reg.create("c", tags: ["web", "api"])
      counts = Gori::ProjectRegistry.tag_counts(reg.entries)
      counts.first.should eq({"web", 3})
      counts.map(&.[1]).should eq([3, 1, 1])
    end
  end

  it "narrows #tag to a tag prefix and a plain needle to a tag substring" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.create("alpha", tags: ["webapp"])
      reg.create("beta", tags: ["Web"])
      reg.create("gamma")
      names = ->(q : String) { reg.entries.select(&.matches?(Gori::ProjectRegistry.needle(q).not_nil!)).map(&.project.name).sort! }
      names.call("#web").should eq(["alpha", "beta"])
      names.call("#weba").should eq(["alpha"])
      names.call("#app").should be_empty # a prefix, not a substring
      names.call("#").should eq(["alpha", "beta"])
      names.call("bap").should eq(["alpha"])
    end
  end

  it "finds a tag typed with a space by the space, as it was saved" do
    with_root do |root|
      reg = Gori::ProjectRegistry.new(root)
      reg.create("alpha", tags: ["red team"])
      names = ->(q : String) { reg.entries.select(&.matches?(Gori::ProjectRegistry.needle(q).not_nil!)).map(&.project.name) }
      names.call("#red team").should eq(["alpha"])
      names.call("# red").should eq(["alpha"])
      names.call("red team").should eq(["alpha"])
    end
  end
end
