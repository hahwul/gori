require "../spec_helper"
require "../support/fake_context"

include Gori::Tui

describe TabHistory do
  it "coalesces focus, preserves forward moves and branches only on a new tab" do
    trail = TabHistory.new
    trail.visit(:project, :menu)
    trail.visit(:project, :body)
    trail.visit(:notes, :subtabs)
    trail.visit(:help, :menu)
    trail.move(-1) { true }.should eq(TabHistory::Place.new(:notes, :subtabs))
    trail.visit(:notes, :body)
    trail.move(1) { true }.try(&.tab).should eq(:help)
    trail.move(-1) { true }.try(&.focus).should eq(:body)
    trail.move(-1) { true }.try(&.tab).should eq(:project)
    trail.visit(:help, :body)
    trail.move(1) { true }.should be_nil
    trail.recent.should eq([:help, :project, :notes])
  end

  it "skips stale destinations and bounds the stack" do
    trail = TabHistory.new
    100.times { |i| trail.visit(i.even? ? :help : :notes, :menu) }
    trail.move(-1) { false }.should be_nil
    (TabHistory::LIMIT - 1).times { trail.move(-1) { true }.should_not be_nil }
    trail.move(-1) { true }.should be_nil
  end

  it "registers navigation without taking a default key" do
    registry = Gori::Verbs.registry
    {"nav.back" => "-1", "nav.forward" => "1"}.each do |id, direction|
      ctx = FakeExecContext.new
      verb_intents(registry, id, ctx).should eq([:navigate_tabs])
      ctx.args_for(:navigate_tabs).should eq([direction])
      registry[id].chords.should be_empty
    end
    verb_intents(registry, "nav.recent").should eq([:open_recent_tabs])
  end
end

describe LastTab do
  it "falls back when the marker contains extra lines or unknown data" do
    project = Gori::Project.new("invalid", File.tempname("invalid"))
    LastTab.save(project, :help)
    file = LastTab.path(project.db_path)
    ["notes\nextra", "unknown", "help" * 1_000].each do |content|
      File.write(file, content)
      LastTab.read(project, [:help, :notes]).should be_nil
    end
  end

  it "remembers only a visible tab name in its own project, never in temporary projects" do
    first = Gori::Project.new("first", File.tempname("first"))
    other = Gori::Project.new("second", File.tempname("second"))
    temp = Gori::Project.new("temporary", File.tempname("temp"), true)
    LastTab.save(first, :notes)
    LastTab.save(temp, :help)
    visible = [:help, :notes]
    LastTab.read(first, visible).should eq(:notes)
    LastTab.read(first, [:help]).should be_nil
    LastTab.read(other, visible).should be_nil
    File.read(LastTab.path(first.db_path)).should eq("notes")
    File.exists?(LastTab.path(temp.db_path)).should be_false
  end
end
