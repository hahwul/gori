require "../support/settings"
require "../../src/gori/tui/brand"
require "../../src/gori/tui/project_picker"
require "../support/memory_backend"
require "../support/scripted_terminal"

include Gori::Tui

# The project list's rows (name, size, last activity) and the two lines under the card for the
# project the cursor is on (counts and creation date, then tags).

private def cells_text(cells : Array({String, Gori::Tui::Color})) : String
  cells.map(&.[0]).join
end

private def width(text : String) : Int32
  Screen.display_width(text)
end

# A picker over a real registry, drawn into a MemoryBackend. `count` is stubbed to record the
# database opens unless `real_census` is set.
private class DetailsProjectPicker < ProjectPicker
  getter census_calls = [] of String
  property? real_census = false

  def initialize(registry : Gori::ProjectRegistry, width : Int32, height : Int32)
    super(ScriptedTerminal.allocate, registry)
    resize(width, height)
  end

  def resize(width : Int32, height : Int32) : Nil
    @backend = MemoryBackend.new(width, height)
  end

  def grid : MemoryBackend
    @backend.as(MemoryBackend)
  end

  def draw : Nil
    render
  end

  def refresh : Nil
    reload_projects
  end

  def tick : Nil
    tick_census
  end

  def census : Hash(String, Census)
    @census
  end

  def mode=(mode : Symbol) : Nil
    @mode = mode
  end

  def selected : Int32
    @selected
  end

  def select_row(index : Int32) : Nil
    @selected = index
  end

  def type(text : String) : Nil
    text.each_char { |c| handle_list(Termisu::Event::Key.new(Termisu::Input::Key.from_char(c), char: c)) }
  end

  def click(x : Int32, y : Int32) : Nil
    handle_list_mouse(x, y)
  end

  def companion_at(w : Int32, h : Int32) : Rect?
    companion_rect(w, h)
  end

  # One companion tick with the entrance animation already over.
  def tick_ring : Nil
    @art_frame = ProjectPicker::ART_ANIM_DONE
    tick_companion
  end

  def ring_bubble : String?
    @companion.frame.try(&.bubble)
  end

  private def count(proj : Gori::Project) : {Int64?, Int64?}
    return super if real_census?
    @census_calls << proj.name
    {7_i64, 2_i64}
  end

  private def start_update_check : Nil
  end
end

private def with_registry(names : Array(String), tags = {} of String => Array(String), &)
  root = File.tempname("gori-picker-table")
  begin
    registry = Gori::ProjectRegistry.new(root)
    names.each { |name| registry.create(name, tags: tags[name]?) }
    yield registry
  ensure
    FileUtils.rm_rf(root)
  end
end

describe "ProjectPicker.fit_tags" do
  it "preserves the width of clusters touching a tag marker or its trailing space" do
    tags = ["\uFE0F\u20E3", "한\u0600", "e\u0301", "끝"]
    (1..34).each do |room|
      shown = ""
      tags.each_with_index do |tag, i|
        candidate = i == 0 ? "##{tag}" : "#{shown} ##{tag}"
        rest = tags.size - i - 1
        break if width(candidate) + (rest > 0 ? " +#{rest}".size : 0) > room
        shown = candidate
      end
      next if shown.empty?
      ProjectPicker.fit_tags(tags, room).first[0].should eq(shown)
    end
  end

  it "shows whole tags, then the rest as +N" do
    tags = ["web", "staging", "q4"]
    cells_text(ProjectPicker.fit_tags(tags, 17)).should eq("#web #staging #q4")
    cells_text(ProjectPicker.fit_tags(tags, 16)).should eq("#web #staging +1")
    cells_text(ProjectPicker.fit_tags(tags, 10)).should eq("#web +2")
    ProjectPicker.fit_tags(tags, 10).map(&.[1]).should eq([Theme.syn_header, Theme.muted])
    ProjectPicker.fit_tags([] of String, 40).should be_empty
  end

  it "cuts a lone first tag from TAG_CUT_MIN columns, and shows only +N below that" do
    tags = ["authorization-bypass-research1", "a", "b"]
    cells = ProjectPicker.fit_tags(tags, 12)
    cells_text(cells).should eq("#authori… +2")
    cells[0][1].should eq(Theme.syn_header)
    cells_text(ProjectPicker.fit_tags(["authorization-bypass-research1"], 8)).should eq("#author…")
    cells_text(ProjectPicker.fit_tags(tags, 7)).should eq("+3")
    ProjectPicker.fit_tags(tags, 1).should be_empty
  end

  it "measures wide glyphs in display columns" do
    tags = ["결제", "web"]
    # "#결제 #web" is 9 characters but 10 columns.
    cells_text(ProjectPicker.fit_tags(tags, 10)).should eq("#결제 #web")
    cells_text(ProjectPicker.fit_tags(tags, 9)).should eq("#결제 +1")
    cells_text(ProjectPicker.fit_tags(tags, 7)).should eq("+2")
  end

  it "never overflows its room and accounts for every tag, at ten tags of 32 characters" do
    tags = ("a".."j").map { |c| c * 32 }
    (0..400).each do |room|
      cells = ProjectPicker.fit_tags(tags, room)
      text = cells_text(cells)
      width(text).should be <= room
      next if cells.empty?
      whole = text.scan(/#a+|#b+|#c+|#d+|#e+|#f+|#g+|#h+|#i+|#j+/).count { |m| m[0].size == 33 }
      cut = text.includes?('…') ? 1 : 0
      more = text[/\+(\d+)\z/, 1]?.try(&.to_i) || 0
      (whole + cut + more).should eq(10)
    end
  end
end

describe "ProjectPicker.row_meta" do
  it "uses the final padded or compact row for the aligned width" do
    status = Gori::CaptureStatus::Status.new("localhost", 8000, false)
    [true, false].each do |held|
      [0, 1, 12].each do |agents|
        (22..64).each do |w|
          cells, width = ProjectPicker.row_layout(held, status, agents, "new", "1KB", w)
          width.should eq(ProjectPicker.cells_width(cells))
          if cells.size == (agents == 0 ? 1 : 2)
            cells.should eq(ProjectPicker.meta_segments(held, status, agents, "new"))
          else
            cells[-2][0].should eq("   1KB")
            ProjectPicker.row_name_w(w, width).should be >= ProjectPicker::NAME_MIN
          end
        end
      end
    end
  end

  it "adds the size, right-aligned, before the idle time" do
    ProjectPicker.row_meta(false, nil, 0, "3m ago", "1.2GB", 50).should eq(
      [{" 1.2GB", Theme.text}, {"  3m ago", Theme.muted}])
    ProjectPicker.row_meta(false, nil, 1, "3m ago", "1.2GB", 50).should eq(
      [{"mcp", Theme.accent}, {" 1.2GB", Theme.text}, {"  3m ago", Theme.muted}])
  end

  it "lines the size up on every row that is not capturing" do
    ends = {"444KB", "1.2GB", "12MB", "0B"}.flat_map do |size|
      {"3m ago", "just now", "14d ago", "new"}.map do |idle|
        cells = ProjectPicker.row_meta(false, nil, 0, idle, size, 50)
        {ProjectPicker.cells_width(cells), width(cells[0][0])}
      end
    end
    ends.uniq.size.should eq(1)
  end

  it "leaves a column between the name and a full-width size" do
    cells = ProjectPicker.row_meta(false, nil, 0, "3m ago", "1023MB", 50)
    meta_x = 50 - ProjectPicker.cells_width(cells) - 2 # flush right, one column of padding
    (meta_x - (3 + ProjectPicker.row_name_w(50, cells))).should eq(1)
  end

  it "drops the size first when the name would get under NAME_MIN columns" do
    long = Gori::CaptureStatus::Status.new("203.0.113.254", 65_535, false)
    cells = ProjectPicker.row_meta(true, long, 12, "3m ago", "1.2GB", 50)
    cells.should eq(ProjectPicker.meta_segments(true, long, 12, "3m ago"))
    # mcp (3) + size (6) + idle (8) + two gaps: 21 columns, so the name needs a 39-column card.
    ProjectPicker.row_meta(false, nil, 1, "3m ago", "1.2GB", 39).size.should eq(3)
    ProjectPicker.row_meta(false, nil, 1, "3m ago", "1.2GB", 38).should eq(
      ProjectPicker.meta_segments(false, nil, 1, "3m ago"))
  end
end

describe "ProjectPicker details under the card" do
  it "leaves two rows under the card, clear of the notice row, wherever the list has room" do
    (20..60).each do |h|
      {60, 80, 120, 200}.each do |w|
        box, rows = ProjectPicker.card_metrics(w, h)
        box.w.should eq({w - 4, 50}.min)
        rows.should be >= (ProjectPicker.art_shown?(w, h) ? 4 : 1)
        (box.bottom + 2).should be <= h - 3
      end
    end
  end

  it "draws the cursor project's counts, date and tags centred under the card" do
    with_registry(["one", "two"], {"two" => ["web", "staging"]}) do |registry|
      picker = DetailsProjectPicker.new(registry, 120, 34)
      box, _ = ProjectPicker.card_metrics(120, 34)
      two = registry.entries.index! { |e| e.project.name == "two" }
      picker.select_row(3 + two)
      picker.draw
      picker.grid.row(box.bottom).should contain("… flows")
      picker.tick
      picker.draw
      created = registry.entries[two].project.created.not_nil!.to_local.to_s("%Y-%m-%d")
      facts = "7 flows · 2 issues · created #{created}"
      line = picker.grid.row(box.bottom)
      line.strip.should eq(facts)
      line.index!(facts).should eq(box.x + (box.w - facts.size) // 2)
      tags = picker.grid.row(box.bottom + 1)
      tags.strip.should eq("#web #staging")
      tags.index!("#web").should eq(box.x + (box.w - 13) // 2)

      picker.select_row(3 + 1 - two) # the untagged one: no tags line
      picker.draw
      picker.grid.row(box.bottom + 1).strip.should eq("")
      picker.select_row(0) # an action row: no project, no details
      picker.draw
      picker.grid.row(box.bottom).strip.should eq("")
    end
  end

  it "refits the same project's details on resize and drops old tags on reload" do
    with_registry(["one"], {"one" => ["staging"]}) do |registry|
      picker = DetailsProjectPicker.new(registry, 120, 34)
      picker.tick
      picker.draw
      box, _ = ProjectPicker.card_metrics(120, 34)
      picker.grid.row(box.bottom).should contain("created")
      picker.grid.row(box.bottom + 1).should contain("#staging")

      picker.resize(40, 34)
      picker.draw
      narrow, _ = ProjectPicker.card_metrics(40, 34)
      picker.grid.row(narrow.bottom).strip.should eq("7 flows · 2 issues")
      registry.set_tags(registry.list.first, ["production"])
      picker.refresh
      picker.draw
      picker.grid.row(narrow.bottom + 1).strip.should eq("#production")
    end
  end

  it "spells the facts line, singular and unknown counts included" do
    now = Time.instant
    day = Time.local(2026, 9, 14, 12, 0, 0)
    text = ->(census : ProjectPicker::Census?, created : Time?, room : Int32) do
      cells_text(ProjectPicker.detail_facts(census, created, room))
    end
    text.call(nil, day, 46).should eq("… flows · … issues · created 2026-09-14")
    text.call(ProjectPicker::Census.new(now, nil, 360_000_i64, 12_i64), day, 46).should eq(
      "360k flows · 12 issues · created 2026-09-14")
    text.call(ProjectPicker::Census.new(now, nil, 1_i64, 1_i64), nil, 46).should eq("1 flow · 1 issue")
    # A database from before the issues table has no issue count; one it cannot read has neither.
    text.call(ProjectPicker::Census.new(now, nil, 5_i64, nil), day, 46).should eq("5 flows · created 2026-09-14")
    text.call(ProjectPicker::Census.new(now, nil, nil, nil), nil, 46).should eq("? flows")
    # Parts that do not fit are left out, last first.
    text.call(ProjectPicker::Census.new(now, nil, 360_000_i64, 12_i64), day, 30).should eq("360k flows · 12 issues")
    text.call(ProjectPicker::Census.new(now, nil, 360_000_i64, 12_i64), day, 12).should eq("360k flows")
    ProjectPicker.detail_facts(ProjectPicker::Census.new(now, nil, 5_i64, 0_i64), nil, 46).map(&.[1]).should eq(
      [Theme.text, Theme.muted, Theme.muted, Theme.text, Theme.muted])
  end

  it "cuts the tags line to the card, the rest as +N" do
    tags = ["authorization-bypass-research1"] + (1..9).map { |i| "t#{i}" }
    with_registry(["many"], {"many" => tags}) do |registry|
      picker = DetailsProjectPicker.new(registry, 120, 34)
      box, _ = ProjectPicker.card_metrics(120, 34)
      picker.draw
      line = picker.grid.row(box.bottom + 1)
      line.strip.should eq("#authorization-bypass-research1 #t1 #t2 #t3 +6")
      line.index!("#auth").should be >= box.x + 2
      (line.rstrip.size).should be <= box.right - 2
    end
  end
end

describe "ProjectPicker census scheduling" do
  it "refreshes row size, activity and counts together after a WAL write" do
    with_registry(["one"]) do |registry|
      project = registry.list.first
      File.write(project.db_path, "base")
      File.touch(project.db_path, Time.utc(2020, 1, 1))
      picker = DetailsProjectPicker.new(registry, 120, 34)
      picker.draw
      picker.tick
      row = ProjectPicker.card_metrics(120, 34)[0].y + 5
      picker.grid.row(row).should contain("4B")
      old = picker.@running_cache[project.dir]
      picker.census[project.dir].seen.should eq(old.last_modified)

      File.write(project.db_path + "-wal", "pending")
      now = Time.instant
      picker.@running_cache[project.dir] = old.copy_with(at: now - ProjectPicker::RUNNING_PROBE_TTL)
      picker.census[project.dir] = picker.census[project.dir].copy_with(measured_at: now - ProjectPicker::CENSUS_REFRESH)
      picker.draw
      picker.tick
      picker.grid.row(row).should contain("11B")
      picker.grid.row(row).should contain("just now")
      picker.census[project.dir].seen.should eq(project.last_modified)
      picker.census_calls.should eq(["one", "one"])
    end
  end

  it "counts a project that is missing, or written to since and not too recently" do
    now = Time.instant
    t1, t2 = Time.utc(2026, 1, 1), Time.utc(2026, 1, 2)
    ProjectPicker.census_due?(nil, now, t1).should be_true
    census = ProjectPicker::Census.new(now, t1, 1_i64, 0_i64)
    ProjectPicker.census_due?(census, now, t1).should be_false
    # Written to since, but counted under CENSUS_REFRESH ago: not yet.
    ProjectPicker.census_due?(census, now + 1.second, t2).should be_false
    ProjectPicker.census_due?(census, now + ProjectPicker::CENSUS_REFRESH, t2).should be_true
    # Old but unchanged: never.
    ProjectPicker.census_due?(census, now + 1.hour, t1).should be_false
  end

  it "opens only the cursor project's database, once, and none under an overlay or off a project" do
    with_registry((1..12).map { |i| "proj-#{i}" }) do |registry|
      picker = DetailsProjectPicker.new(registry, 120, 34)
      picker.draw
      first = registry.entries.first.project.name
      20.times { picker.tick }
      picker.census_calls.should eq([first])
      picker.select_row(3 + 4)
      20.times { picker.tick }
      picker.census_calls.should eq([first, registry.entries[4].project.name])

      overlay = DetailsProjectPicker.new(registry, 120, 34)
      overlay.mode = :space
      5.times { overlay.tick }
      overlay.census_calls.should be_empty

      actions = DetailsProjectPicker.new(registry, 120, 34)
      actions.select_row(0)
      5.times { actions.tick }
      actions.census_calls.should be_empty
    end
  end

  it "leaves a project a compress or a delete holds until it lets go" do
    with_registry(["one"]) do |registry|
      picker = DetailsProjectPicker.new(registry, 120, 34)
      lock = Gori::OpenLock.try_exclusive(registry.entries.first.project.db_path).not_nil!
      begin
        picker.tick
        picker.census_calls.should be_empty
      ensure
        lock.close
      end
      picker.tick
      picker.census_calls.should eq(["one"])
    end
  end

  it "shows ? for a database it cannot read, without raising" do
    with_registry(["broken"]) do |registry|
      project = registry.entries.first.project
      File.delete(project.db_path)
      File.write(project.db_path, "not a database at all " * 100)
      picker = DetailsProjectPicker.new(registry, 120, 34)
      picker.real_census = true
      picker.tick
      picker.draw
      picker.grid.row(ProjectPicker.card_metrics(120, 34)[0].bottom).should contain("? flows")
      picker.grid.contains?("broken").should be_true
    end
  end
end

describe "ProjectPicker and Miss Ring's hello" do
  it "keeps the hello for a screen she stands on" do
    with_registry(["one"]) do |registry|
      prev = Gori::Settings.companion?
      begin
        Gori::Settings.companion = true
        Companion.forget_greeting!
        cramped = DetailsProjectPicker.new(registry, 70, 34)
        cramped.companion_at(70, 34).should be_nil # too narrow to seat her beside the card
        cramped.tick_ring
        roomy = DetailsProjectPicker.new(registry, 120, 34)
        roomy.companion_at(120, 34).should_not be_nil
        roomy.tick_ring
        roomy.ring_bubble.should eq(Companion::GREETING)
      ensure
        Gori::Settings.companion = prev
        Companion.forget_greeting!
      end
    end
  end
end
