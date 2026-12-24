require "../support/settings"
require "../../src/gori/tui/brand"
require "../../src/gori/tui/project_picker"
require "../support/memory_backend"

include Gori::Tui

private class ProjectSearchTerminal < Termisu
  def size : {Int32, Int32}
    {80, 24}
  end
end

private class ProjectSearchPicker < ProjectPicker
  def footer(width : Int32) : MemoryBackend
    backend = MemoryBackend.new(width, 1)
    row, fitted, x = list_hint_layout(width)
    row.draw(Screen.new(backend), x, 0, fitted, bg: Theme.bg)
    backend
  end

  def footer_action(x : Int32, width : Int32) : Symbol?
    hint_action_at(x, 22, width, 24)
  end

  def key(key : Termisu::Input::Key, char : Char? = nil) : Gori::Project | Symbol?
    handle_list(Termisu::Event::Key.new(key, char: char))
  end

  def input : String
    query
  end

  def click_query_start : Gori::Project | Symbol?
    box, _ = ProjectPicker.card_metrics(80, 24)
    render_search_row(Screen.new(MemoryBackend.new(80, 24)), box)
    handle_list_mouse(box.x + 5, box.y + 3)
  end
end

describe "ProjectPicker search field" do
  it "positions the caret by key or click and opens the project only on Enter" do
    root = File.tempname("gori-picker-input")
    begin
      registry = Gori::ProjectRegistry.new(root)
      registry.create("alpha")
      picker = ProjectSearchPicker.new(ProjectSearchTerminal.allocate, registry)
      "lpha".each_char { |c| picker.key(Termisu::Input::Key.from_char(c), c) }
      picker.key(Termisu::Input::Key::Home)
      picker.key(Termisu::Input::Key::LowerA, 'a')
      picker.input.should eq("alpha")

      picker.click_query_start.should be_nil
      picker.key(Termisu::Input::Key::Delete)
      picker.input.should eq("lpha")
      picker.key(Termisu::Input::Key::Enter).as(Gori::Project).name.should eq("alpha")
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

# The ranking and label rules also live in class methods so they can be tested on
# synthetic registry entries.
#
# What is being pinned: the picker used to look at the display NAME and nothing else, while
# `gori run project list --query` and MCP `list_projects{query}` narrow on the name, the
# directory slug, the short id AND the bound workspace path. Display names are deliberately
# not unique (two checkouts with the same basename share one), so the slug was both the only
# way to tell such a pair apart and the one spelling the picker would not accept.

private def entry(name : String, slug : String, id : String? = nil, workspace : String? = nil)
  Gori::ProjectRegistry::Entry.new(
    Gori::Project.new(name, "/p/#{slug}/gori.db"), id, slug, workspace)
end

# What `create_for_workspace` produces for two checkouts that share a basename: distinct
# slugs, ONE display name, and the workspace path that actually tells them apart.
private def twin_registry
  [
    entry("api", "api", "7d99e350", "/w/billing/api"),
    entry("Acme API", "acme-api", "84bd1a35"),
    entry("api", "api-2", "9fd76572", "/w/payments/api"),
  ]
end

describe "ProjectPicker.narrow" do
  it "keeps every project for a query that narrows nothing" do
    entries = twin_registry
    ProjectPicker.narrow(entries, "").should eq(entries)
    # Folded through `ProjectRegistry.needle`, so blank means blank on this surface too.
    ProjectPicker.narrow(entries, "   ").should eq(entries)
  end

  it "still fuzzy-ranks the display name, best first" do
    # The common gesture, unchanged: "aa" is a subsequence of "Acme API" and of neither
    # "api", and an exact name outranks a scattered match.
    ProjectPicker.narrow(twin_registry, "aa").map(&.slug).should eq(["acme-api"])
    ProjectPicker.narrow(twin_registry, "api").map(&.slug).first(2).should eq(["api", "api-2"])
  end

  it "finds a project by the workspace it is bound to" do
    # Zero matches before: the picker never looked at the workspace path, which for two
    # projects sharing a display name is the only thing that names the right one.
    ProjectPicker.narrow(twin_registry, "payments").map(&.slug).should eq(["api-2"])
    ProjectPicker.narrow(twin_registry, "billing").map(&.slug).should eq(["api"])
  end

  it "finds a project by its short id or its directory slug" do
    ProjectPicker.narrow(twin_registry, "84bd").map(&.slug).should eq(["acme-api"])
    ProjectPicker.narrow(twin_registry, "api-2").map(&.slug).should eq(["api-2"])
  end

  it "ranks every fuzzy name hit above the other three spellings" do
    # A query that hits one project's NAME and another's workspace: the name match leads,
    # because that is what the operator almost always typed.
    entries = [
      entry("billing", "billing", "aaaa1111"),
      entry("payments", "payments", "bbbb2222", "/w/billing/api"),
    ]
    ProjectPicker.narrow(entries, "billing").map(&.slug).should eq(["billing", "payments"])
  end

  it "lists a project once when several spellings match it" do
    # A name-substring is also a name-subsequence, so the fuzzy pass claims it and the
    # substring pass must not add it again.
    entries = [entry("api", "api", "aaaa1111", "/w/api")]
    ProjectPicker.narrow(entries, "api").size.should eq(1)
  end
end

describe "ProjectPicker.row_discriminators" do
  it "marks only the names another project shares, and prefers the workspace" do
    d = ProjectPicker.row_discriminators(twin_registry)
    # `create_for_workspace` takes the NAME from the workspace basename, so for the pair this
    # exists for the basename is the name and the parent is the whole of the difference —
    # "billing" vs "payments" reads at a glance where "api" vs "api-2" does not.
    d["/p/api"].should eq("billing")
    d["/p/api-2"].should eq("payments")
    # A unique name gets nothing beside it: a discriminator on every row is noise, and for a
    # hand-created project the slug is just the name again.
    d.has_key?("/p/acme-api").should be_false
  end

  it "falls back to the directory slug when no workspace is bound" do
    d = ProjectPicker.row_discriminators([entry("api", "api"), entry("api", "api-2")])
    d["/p/api"].should eq("api")
    d["/p/api-2"].should eq("api-2")
  end

  it "judges the collision case-insensitively, as #find resolves it" do
    d = ProjectPicker.row_discriminators([entry("API", "api"), entry("api", "api-2")])
    d.size.should eq(2)
  end

  it "uses the workspace basename when it is not simply the name again" do
    # A renamed project keeps its binding, so the basename can be the useful half.
    d = ProjectPicker.row_discriminators([
      entry("staging", "staging", "aaaa1111", "/w/acme-web"),
      entry("staging", "staging-2", "bbbb2222", "/w/acme-mobile"),
    ])
    d["/p/staging"].should eq("acme-web")
    d["/p/staging-2"].should eq("acme-mobile")
  end
end

describe "ProjectPicker.fit_label" do
  it "leaves a unique name untouched at any width" do
    ProjectPicker.fit_label("acme", nil, 4).should eq("acme")
  end

  it "shortens the NAME, never the part that disambiguates" do
    # `Screen#text` ellipsizes from the right, so a joined label handed to it whole loses
    # exactly the discriminator — two same-named rows rendering identically again, which is
    # the failure this whole pair exists to prevent.
    tight = ProjectPicker.fit_label("payments-api", "billing", 16)
    tight.should end_with(" · billing")
    Screen.display_width(tight).should be <= 16
  end

  it "keeps the discriminator alone when the name cannot be elided into" do
    ProjectPicker.fit_label("payments-api", "billing", 10).should eq("billing")
  end

  it "joins without shortening when it already fits" do
    ProjectPicker.fit_label("api", "billing", 40).should eq("api · billing")
    ProjectPicker.labelled("api", "billing").should eq("api · billing")
    ProjectPicker.labelled("api", nil).should eq("api")
  end
end

describe "ProjectPicker.delete_confirm_body with disambiguated names" do
  it "still names both halves of a same-named pair rather than falling back to a count" do
    # The confirm drops to "Delete 2 projects?" once the names run past NAMED_DELETE_WIDTH,
    # so a discriminator that is too long costs the irreversible confirm the very names it
    # was added to disambiguate. `billing`/`payments` beat `payments-api`/`payments-api-2`
    # precisely because they are short.
    names = twin_registry.select { |e| e.project.name == "api" }.map do |e|
      ProjectPicker.labelled(e.project.name, ProjectPicker.discriminator(e))
    end
    body = ProjectPicker.delete_confirm_body(names, 0, 0)
    body.should contain("api · billing")
    body.should contain("api · payments")
    body.should_not contain("Delete 2 projects?")
  end
end

describe "ProjectPicker.new_form_prefill" do
  it "prefills a #tag search as a tag and a plain one as the name" do
    ProjectPicker.new_form_prefill("  acme ").should eq({"acme", [] of String})
    ProjectPicker.new_form_prefill("#red team").should eq({"", ["red-team"]})
    ProjectPicker.new_form_prefill("#").should eq({"", [] of String})
  end
end

describe "ProjectPicker.quick_create_name" do
  it "direct-creates a plain query, and opens the New form for an empty or #tag one" do
    # ctrl-n and the footer's `ctrl-n new` token both read this; the token used to create a
    # project literally named `#web`.
    ProjectPicker.quick_create_name("  acme ").should eq("acme")
    ProjectPicker.quick_create_name("   ").should be_nil
    ProjectPicker.quick_create_name("#web").should be_nil
  end
end

describe "Project picker shortcuts" do
  it "keeps all buttons whole on action, search, and marked rows at 80 columns" do
    root = File.tempname("gori-picker-shortcuts")
    begin
      registry = Gori::ProjectRegistry.new(root)
      registry.create("alpha")
      picker = ProjectSearchPicker.new(ProjectSearchTerminal.allocate, registry)
      picker.key(Termisu::Input::Key::Tab)
      marked = picker.footer(80).row(0)
      {":Open", "Space:Menu", "Esc:Unmark", ":Delete", ":Settings", ":Quit", ":Search all"}.each do |label|
        marked.should contain(label)
      end
      picker.key(Termisu::Input::Key::Escape)
      picker.key(Termisu::Input::Key::Up)
      picker.footer(80).row(0).should contain("Space:Import")
      picker.key(Termisu::Input::Key::Up)
      picker.key(Termisu::Input::Key::Up)
      actions = picker.footer(80).row(0)
      {":New", ":Temp", ":Settings", ":Quit", ":Search all"}.each do |label|
        actions.should contain(label)
      end
      actions.should_not contain(":Delete")
      picker.key(Termisu::Input::Key::LowerZ, 'z')
      empty = picker.footer(120).row(0)
      empty.should_not contain(":Open")
      empty.should_not contain("Space:")
      empty.should contain("Esc:Clear")
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "matches the button hit area to the full and compact key names" do
    root = File.tempname("gori-picker-clicks")
    begin
      picker = ProjectSearchPicker.new(ProjectSearchTerminal.allocate, Gori::ProjectRegistry.new(root))
      (40..140).each do |width|
        backend = picker.footer(width)
        line = backend.row(0)
        line.should_not contain("…")
        right = line.index(":Quit").not_nil! + 5
        left = line.rindex(' ', right - 1).try(&.+(1)) || 0
        backend.fg_at(left, 0).should eq(Theme.focus_gold)
        backend.fg_at(right - 1, 0).should eq(Theme.text)
        (left...right).each { |x| picker.footer_action(x, width).should eq(:quit) }
        picker.footer_action(left - 1, width).should be_nil
        picker.footer_action(right, width).should be_nil
      end
      picker.footer(140).row(0).should contain("Ctrl+C:Quit")
    ensure
      FileUtils.rm_rf(root) if Dir.exists?(root)
    end
  end
end
