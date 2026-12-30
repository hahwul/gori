require "../../spec_helper"
require "json"

# `gori run views` — the printed shapes. The commands themselves end in `abort`/`exit` and
# cannot be exercised from a spec, so what is pinned here is what an operator (or a script
# parsing `--format=json`) actually reads. Same split as spec/cli/run/colormarker_spec.cr.
private def view(name = "acme errors", query = "status:>=500", scope = "project", id = "1")
  Gori::SavedViews::View.new(id, name, query, scope)
end

private def json_for(v : Gori::SavedViews::View, active : Gori::SavedViews::View? = nil) : JSON::Any
  JSON.parse(JSON.build { |j| Gori::CLI::Run.view_json(j, v, active) })
end

describe "gori run views — text rows" do
  it "aligns a batch using the escaped names and the same active mark as a single row" do
    rows = [view(name: "\t한글 👩‍💻 ", id: "1"), view(name: "\e[2J", scope: "global"), view(name: "e\u0301", id: "2")]
    width = Gori::CLI::Run.view_name_width(rows)
    expected = rows.map { |v| Gori::CLI::Run.view_row(v, rows.first, width) }
    actual = [] of String
    Gori::CLI::Run.each_view_row(rows, rows.first) { |row| actual << row }
    actual.should eq(expected)
    actual.count(&.starts_with?("●")).should eq(1)
  end

  it "carries the scope letter, because that is half the view's address" do
    # The two stores are addressed independently and a name may exist in both, so the name
    # alone does not say which view the next command would touch. Same G/P spelling
    # `gori run colormarker` prints.
    Gori::CLI::Run.view_row(view, nil, 11).should eq("  P acme errors  status:>=500")
    Gori::CLI::Run.view_row(view(scope: "global"), nil, 11).should eq("  G acme errors  status:>=500")
    Gori::CLI::Run.view_row(Gori::SavedViews.all_view, nil, 11)
      .should start_with("● · All")
  end

  # A shared settings file or an imported project can name a view anything.
  it "prints no control or bidi byte of a view's name and query" do
    v = view(name: "a\e]0;x\a\u009b2J", query: "path:/\u202e")
    row = Gori::CLI::Run.view_row(v, nil, Gori::CLI::Run.view_name_width([v]))
    row.each_char.any? { |c| c.control? || c == '\u202e' }.should be_false
    row.should contain("path:/")
  end

  it "marks the view this project is looking through" do
    v = view
    Gori::CLI::Run.view_row(v, v, 11).should start_with("● P")
    Gori::CLI::Run.view_row(view(name: "other", id: "2"), v, 11).should start_with("  P")
  end

  it "marks All when nothing is narrowing, rather than marking no row at all" do
    # "no view" and "the All view" are the same state; a listing where nothing is marked would
    # read as a bug.
    Gori::CLI::Run.view_row(Gori::SavedViews.all_view, nil, 5).should start_with("●")
  end

  it "names an empty query rather than printing a blank tail" do
    Gori::CLI::Run.view_row(Gori::SavedViews.all_view, nil, 5)
      .should end_with("(everything — no source term)")
  end

  it "aligns the query column so the queries line up down the list" do
    a = Gori::CLI::Run.view_row(view(name: "a", query: "host:a"), nil, 12)
    b = Gori::CLI::Run.view_row(view(name: "a longer one", query: "host:b"), nil, 12)
    a.index("host:a").should eq(b.index("host:b"))
  end
end

describe "gori run views --format=json" do
  it "emits the name, query, scope and key a script needs to address a view again" do
    o = json_for(view).as_h
    o["name"].as_s.should eq("acme errors")
    o["query"].as_s.should eq("status:>=500")
    o["scope"].as_s.should eq("project")
    # The key disambiguates the two stores for a script that keeps a pointer, the same way
    # the project's own `history_view` setting does.
    o["key"].as_s.should eq("p_1")
    o["active"].as_bool.should be_false
  end

  it "reports the active view, and reports All as active when none is set" do
    v = view
    json_for(v, v).as_h["active"].as_bool.should be_true
    json_for(Gori::SavedViews.all_view, nil).as_h["active"].as_bool.should be_true
    json_for(v, nil).as_h["active"].as_bool.should be_false
  end
end

module Gori::CLI::Run
  def self.view_added_output_for_spec(store : Store, created : SavedViews::View, format : Symbol) : String
    view_added_output(store, created, format)
  end
end

# `views add --format json` (#1117): the listing's object for the view just written. It has no
# `id` because the listing has none — `key` is the view's unique spelling.
describe "gori run views add --format json" do
  it "prints the new view's listing object" do
    with_store do |store|
      created = Gori::SavedViews.add(store, "acme errors", "status:>=500", "project").should_not be_nil
      o = JSON.parse(Gori::CLI::Run.view_added_output_for_spec(store, created, :json))
      o["key"].as_s.should eq(created.key)
      o["name"].as_s.should eq("acme errors")
      o["active"].as_bool.should be_false

      active = Gori::SavedViews.active(store)
      listed = Gori::SavedViews.merged(store).find! { |v| v.key == created.key }
      listed_o = JSON.parse(JSON.build { |j| Gori::CLI::Run.view_json(j, listed, active) })
      o.as_h.keys.should eq(listed_o.as_h.keys)
      o.should eq(listed_o)
    end
  end

  it "keeps both text sentences unchanged" do
    with_store do |store|
      Gori::CLI::Run.view_added_output_for_spec(store, view, :text).should eq("View 'acme errors' added.")
      Gori::CLI::Run.view_added_output_for_spec(store, view(scope: "global"), :text)
        .should eq("Global view 'acme errors' added — it appears in every project.")
    end
  end
end

describe "gori run history — the empty-listing sentence" do
  it "names the view that narrowed, not only the query" do
    # A `--view` that matched nothing printed a bare "no flows": the one surface with a channel
    # for WHY, silent about the newest reason a listing can be short. `--in-scope` beside it has
    # always said so, and the TUI's empty state names the view outright.
    Gori::CLI::Run.empty_listing_note(nil, nil, false).should eq("no flows")
    Gori::CLI::Run.empty_listing_note(nil, "Errors", false)
      .should eq(%(no flows in the "Errors" view))
    Gori::CLI::Run.empty_listing_note("status:200", "Errors", false)
      .should eq(%(no flows match "status:200" in the "Errors" view))
    Gori::CLI::Run.empty_listing_note("status:200", "Errors", true)
      .should eq(%(no flows match "status:200" in scope in the "Errors" view))
  end

  it "names --hide-static, which can empty a listing on its own" do
    Gori::CLI::Run.empty_listing_note(nil, nil, false, true)
      .should eq("no flows (static assets hidden)")
    Gori::CLI::Run.empty_listing_note("host:cdn", nil, true, true)
      .should eq(%(no flows match "host:cdn" in scope (static assets hidden)))
  end

  it "names the colon form of a comparison typed without one" do
    Gori::CLI::Run.empty_listing_note("status>=400", nil, false)
      .should eq(%(no flows match "status>=400" (`status>=400` is searched as text — did you mean `status:>=400`?)))
  end

  # A split value is a dropped term, and `query_terms_warning` named it on the way in.
  it "does not repeat the split-value hint the warning already gave" do
    Gori::CLI::Run.empty_listing_note("path~ ^/login", nil, false).should eq(%(no flows match "path~ ^/login"))
    w = Gori::CLI::Run.query_terms_warning("path~ ^/login").not_nil!
    w.should contain("did you mean `path~^/login`?")
    w.should_not contain("BROADER")
    Gori::CLI::Run.query_terms_warning("path~ ^/a method:GET path~").not_nil!.should contain("BROADER")
    Gori::CLI::Run.query_terms_warning("status:>=x host:a").not_nil!.should contain("BROADER")
    Gori::CLI::Run.query_terms_warning("host:a").should be_nil
    Gori::CLI::Run.query_terms_error("path~ ^/login", strict: true).not_nil!.should contain("`path~^/login`")
  end

  it "stays quiet about All, which excluded nothing" do
    # The caller passes nil for a non-narrowing view. Naming it would send an operator looking
    # at a lens that had no part in the answer.
    Gori::CLI::Run.empty_listing_note("status:200", nil, false)
      .should eq(%(no flows match "status:200"))
  end

  it "names both lenses on an empty HAR too" do
    Gori::CLI::Run.empty_har_note(nil, nil).should eq("no flows written to the HAR")
    Gori::CLI::Run.empty_har_note(nil, nil, true).should eq("no flows written to the HAR (static assets hidden)")
    Gori::CLI::Run.empty_har_note("status:200", "Errors")
      .should eq(%(no flows written to the HAR (query "status:200", view "Errors")))
    Gori::CLI::Run.empty_har_note(nil, "Errors")
      .should eq(%(no flows written to the HAR (view "Errors")))
  end
end

# The command ends in `abort`, so what it calls is pinned from the source: the one delete every
# surface shares (`SavedViews.delete`, whose outcomes spec/saved_views_spec.cr drives), never a
# bare remove that leaves the active-view pointer to a second write.
describe "gori run views rm — the active-view pointer" do
  it "deletes through SavedViews.delete" do
    body = File.read("#{__DIR__}/../../../src/gori/cli/run/views.cr")
      .split("def self.cmd_views_rm", 2)[1].split("\n      end\n", 2)[0]
    body.should contain("case SavedViews.delete(store, view)")
    body.should_not contain("SavedViews.remove(")
  end

  it "reports a move whose pointer could not follow it" do
    File.read("#{__DIR__}/../../../src/gori/cli/run/views.cr")
      .should contain("unless SavedViews.repoint_active_if(store, view, moved)")
  end
end

describe "Saved view listing buffers" do
  it "aligns name gaps across the cached range including wide labels" do
    rows = [view("한" * 20), view("a" * 8), view("b" * 7), view("x"), view("가")]
    printed = [] of String
    Gori::CLI::Run.each_view_row(rows, nil) { |row| printed << row }
    printed.should eq(rows.map { |row| Gori::CLI::Run.view_row(row, nil, 40) })
  end

  it "emits the builder bytes for plain and escaped view keys, names and queries" do
    plain = Gori::SavedViews::BUILTINS + [view("한글 👩‍💻", "title:test"), view(id: "a_b")]
    [plain, plain + [view("a\nb")], plain + [view(query: "x\\y")],
     plain + [view(id: "1\"2")], plain + [view(scope: "bad\t")]].each do |rows|
      [nil, rows.last].each do |active|
        expected = JSON.build { |j| j.array { rows.each { |v| Gori::CLI::Run.view_json(j, v, active) } } }
        Gori::CLI::Run.views_json(rows, active).should eq(expected)
      end
    end
    Gori::CLI::Run.views_json([] of Gori::SavedViews::View, nil).should eq("[]")
  end

  it "keeps the full JSON when escaping needs extra space" do
    rows = [view("한글", "\"\\\n" * 200)]
    json = Gori::SavedViews.list_json(rows) do |j|
      j.array { rows.each { |v| Gori::CLI::Run.view_json(j, v, nil) } }
    end
    JSON.parse(json)[0].should eq(json_for(rows.first))
    Gori::SavedViews.list_json([] of Gori::SavedViews::View) { |j| j.array { } }.should eq("[]")
  end
end
