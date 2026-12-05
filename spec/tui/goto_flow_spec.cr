require "../spec_helper"
require "../support/fake_context"

include Gori::Tui

describe "Go to flow" do
  it "is a global navigation action with no chord" do
    verb = Gori::Verbs.registry["nav.goto-flow"]
    verb.title.should eq("Go to flow…")
    verb.scope.should eq(Gori::Verb::Scope::Global)
    verb.category.should eq(Gori::Verb::Category::Navigation)
    verb.chords.should be_empty

    ctx = FakeExecContext.new
    verb.call(ctx)
    ctx.call_names.should contain(:open_flow_goto)
  end

  it "is found by flow id and history in the command palette" do
    %w[flow id history].each do |query|
      ctx = FakeExecContext.new
      palette = PaletteState.new(Gori::Verbs.registry)
      palette.reset(ctx)
      query.each_char { |c| palette.append(c, ctx) }
      palette.results.map(&.id).should contain("nav.goto-flow"), query
    end
  end
end
