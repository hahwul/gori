require "../support/settings"
require "../../src/gori/tui/tag_input"
require "../support/memory_backend"

private def key(k : Termisu::Input::Key, char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, char: char)
end

private def type(input : Gori::Tui::TagInput, text : String) : Nil
  text.each_char { |c| input.handle(key(Termisu::Input::Key::Unknown, c)) }
end

private alias Outcome = Gori::Tui::TagInput::Outcome

describe Gori::Tui::TagInput do
  known = [{"bugbounty", 4}, {"web", 3}, {"burp-ext", 1}, {"api", 1}]

  it "commits on comma and on enter, and submits on enter with an empty buffer" do
    input = Gori::Tui::TagInput.new([] of String, known)
    type(input, "red team,")
    input.tags.should eq(["red-team"])
    type(input, "#웹")
    input.handle(key(Termisu::Input::Key::Enter)).should eq(Outcome::Handled)
    input.tags.should eq(["red-team", "웹"])
    input.handle(key(Termisu::Input::Key::Enter)).should eq(Outcome::Submit)
  end

  it "suggests prefix matches first, skips taken tags, and completes the picked one on tab" do
    input = Gori::Tui::TagInput.new(["web"], known)
    input.suggestions.map(&.[0]).should eq(["bugbounty", "burp-ext", "api"])
    type(input, "bu")
    input.render_suggestions(Gori::Tui::Screen.new(MemoryBackend.new(60, 1)), 0, 0, 60, Gori::Tui::Theme.panel)
    input.suggestions.map(&.[0]).should eq(["bugbounty", "burp-ext"])
    input.handle(key(Termisu::Input::Key::Right))
    input.handle(key(Termisu::Input::Key::Tab)).should eq(Outcome::Handled)
    input.tags.should eq(["web", "burp-ext"])
    input.buffer.should eq("")
  end

  it "leaves tab to the caller when nothing is suggested" do
    input = Gori::Tui::TagInput.new([] of String, [] of {String, Int32})
    input.handle(key(Termisu::Input::Key::Tab)).should eq(Outcome::Unhandled)
  end

  it "leaves completion and navigation to the caller when only the overflow count fits" do
    input = Gori::Tui::TagInput.new([] of String, known)
    screen = MemoryBackend.new(8, 1)
    input.render_suggestions(Gori::Tui::Screen.new(screen), 0, 0, 8, Gori::Tui::Theme.panel)
    screen.row(0).strip.should eq("+4")
    input.handle(key(Termisu::Input::Key::Right)).should eq(Outcome::Unhandled)
    input.handle(key(Termisu::Input::Key::Tab)).should eq(Outcome::Unhandled)
    input.tags.should be_empty
  end

  it "highlights the tag Tab completes after a resize hides the old pick" do
    input = Gori::Tui::TagInput.new([] of String, known)
    wide = MemoryBackend.new(80, 1)
    input.render_suggestions(Gori::Tui::Screen.new(wide), 0, 0, 80, Gori::Tui::Theme.panel)
    input.handle(key(Termisu::Input::Key::Right))
    narrow = MemoryBackend.new(18, 1)
    input.render_suggestions(Gori::Tui::Screen.new(narrow), 0, 0, 18, Gori::Tui::Theme.panel)
    narrow.bg_at(0, 0).should eq(Gori::Tui::Theme.accent_bg)
    input.handle(key(Termisu::Input::Key::Tab)).should eq(Outcome::Handled)
    input.tags.should eq(["bugbounty"])
  end

  it "backspace edits the buffer, then removes the last tag" do
    input = Gori::Tui::TagInput.new(["web", "api"], known)
    type(input, "x")
    input.handle(key(Termisu::Input::Key::Backspace))
    input.tags.should eq(["web", "api"])
    input.handle(key(Termisu::Input::Key::Backspace))
    input.tags.should eq(["web"])
  end

  it "removes a whole grapheme from an unfinished tag" do
    input = Gori::Tui::TagInput.new([] of String, known)
    type(input, "xe\u0301")
    input.handle(key(Termisu::Input::Key::Backspace))
    input.buffer.should eq("x")
  end

  it "keeps the caret inside the field when a tag nearly fills it" do
    input = Gori::Tui::TagInput.new(["web"], known)
    b = MemoryBackend.new(12, 1)
    screen = Gori::Tui::Screen.new(b)
    input.render_field(screen, 2, 0, 5, Gori::Tui::Theme.text, Gori::Tui::Theme.bg, true, "")
    screen.desired_cursor.not_nil![0].should be < 7
    b.bg_at(7, 0).should eq(Gori::Tui::Color.default)
  end

  it "fits a suggestion when showing it reduces the overflow count to one digit" do
    tags = ('a'..'j').map { |letter| {letter.to_s, 1} }.to_a
    input = Gori::Tui::TagInput.new([] of String, tags)
    b = MemoryBackend.new(8, 1)
    input.render_suggestions(Gori::Tui::Screen.new(b), 0, 0, 8, Gori::Tui::Theme.panel)
    b.row(0).should eq("a 1   +9")
    input.handle(key(Termisu::Input::Key::Tab)).should eq(Outcome::Handled)
    input.tags.should eq(["a"])
  end

  it "reports a refused tag and keeps the buffer" do
    input = Gori::Tui::TagInput.new([] of String, known)
    type(input, "x" * 40)
    input.handle(key(Termisu::Input::Key::Enter)).should eq(Outcome::Refused)
    input.refusal.not_nil!.should contain("at most")
    input.buffer.size.should eq(40)
  end

  it "final_tags keeps a word still being typed" do
    input = Gori::Tui::TagInput.new(["web"], known)
    type(input, "api")
    input.final_tags.should eq(["web", "api"])
  end

  # The row draws what fits, then `+N`. ←/→ cycled the pick over every suggestion, so it sat
  # on a cell behind the `+N` and ⇥ committed a tag the operator never saw.
  it "keeps the pick on a drawn suggestion" do
    many = (1..30).map { |i| {"tag#{i}", 1} }
    input = Gori::Tui::TagInput.new([] of String, many)
    b = MemoryBackend.new(40, 1)
    input.render_suggestions(Gori::Tui::Screen.new(b), 0, 0, 40, Gori::Tui::Theme.panel)
    row = b.row(0)
    20.times { input.handle(key(Termisu::Input::Key::Right)) }
    input.handle(key(Termisu::Input::Key::Tab))
    row.should contain(input.tags.first)
  end
end

describe Gori::Tui::TagInput do
  it "keeps popularity order within each match group and never lends out the known list" do
    known = [{"pre-web", 5}, {"Web", 4}, {"WEB-X", 3}, {"web-y", 2}, {"a-web", 1}]
    input = Gori::Tui::TagInput.new([] of String, known)
    input.suggestions.clear
    input.tags << "web"
    type(input, "#We")
    input.suggestions.map(&.[0]).should eq(%w[WEB-X web-y pre-web a-web])
  end
end
