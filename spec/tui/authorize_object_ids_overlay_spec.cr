require "../spec_helper"
require "../support/memory_backend"
require "../../src/gori/tui/authorize_object_ids_overlay"

include Gori::Tui

private alias OI = Gori::Authorize::ObjectIds
private alias K = Termisu::Input::Key

private def detail(target = "/v1/orders/1042?user_id=7") : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "h.test", 443, target,
    200, 100_i64, Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET #{target} HTTP/1.1\r\nHost: h.test\r\nCookie: s=1\r\n\r\n".to_slice, nil, nil, nil)
end

private def identities
  [Gori::Authorize::Identity.as_captured,
   Gori::Authorize::Identity.new("low-priv", set_headers: [{"Cookie", "s=2"}]),
   Gori::Authorize::Identity.new("anonymous", remove_headers: ["Cookie"])]
end

private def form(target = "/v1/orders/1042", ids = identities, test : OI::Test? = nil)
  d = detail(target)
  AuthorizeObjectIdsOverlay.new(d, ids, OI.positions(OI.request_target(d)), test)
end

private def press(ov, key : K, char : Char? = nil) : Symbol
  ov.handle_key(Termisu::Event::Key.new(key, char: char))
end

private def type(ov, text : String) : Nil
  text.each_char { |c| press(ov, K::LowerA, c) }
end

private def draw(ov, w = 80, h = 24) : MemoryBackend
  be = MemoryBackend.new(w, h)
  ov.render(Screen.new(be), Rect.new(0, 0, w, h))
  be
end

private def text(be : MemoryBackend, h = 24) : String
  (0...h).join('\n') { |y| be.row(y) }
end

describe Gori::Tui::AuthorizeObjectIdsOverlay do
  it "asks for the one thing it cannot know: another identity's id" do
    ov = form
    ov.position.spec.should eq("path:3")
    ov.save_label.should eq("[ enter another identity's id ]")
    type(ov, "2077")
    ov.save_label.should eq("[ Send 6 GET requests ]")
    ov.build_test.owners.should eq([{"as-captured", "1042"}, {"low-priv", "2077"}])
    press(ov, K::Enter).should eq(:stay) # moves on, never sends from a field
    press(ov, K::Down)
    press(ov, K::Enter).should eq(:commit)
    ov.commit_blocker.should be_nil
  end

  it "counts the requests of three owners" do
    ov = form
    type(ov, "2077")
    press(ov, K::Down)
    type(ov, "3")
    # Three ids by three identities and a control each, less the control that would repeat
    # anonymous's own request.
    ov.save_label.should eq("[ Send 11 GET requests ]")
  end

  it "takes the captured id along with the position, until it is edited" do
    ov = form("/v1/orders/1042?user_id=7")
    ov.position.spec.should eq("user_id")
    ov.text_fields[0].value.should eq("7")
    2.times { press(ov, K::Up) }
    press(ov, K::Left)
    ov.position.spec.should eq("path:3")
    ov.text_fields[0].value.should eq("1042")
    ov.text_fields[0].set("9")
    press(ov, K::Right)
    ov.text_fields[0].value.should eq("9")
  end

  it "says why nothing can be sent, and goes there" do
    ov = form
    type(ov, "10 42")
    ov.commit_blocker.should eq("not sent — no spaces in an id")
    ov.text_fields[1].set("1042")
    ov.commit_blocker.should eq("not sent — that id is given twice")
    twins = form(ids: [Gori::Authorize::Identity.as_captured, Gori::Authorize::Identity.new("same", set_headers: [{"Cookie", "s=1"}])])
    type(twins, "2077")
    twins.commit_blocker.should eq("not sent — these identities send the same request")
  end

  it "reopens on the test a row holds" do
    first = form
    type(first, "2077")
    first.text_fields[0].set("")
    first.text_fields[2].set("5")
    ov = form(test: first.build_test)
    ov.text_fields.map(&.value).should eq(["", "2077", "5"])
    press(ov, K::Escape).should eq(:cancel)
  end

  it "asks once before dropping what was typed" do
    ov = form
    type(ov, "2")
    press(ov, K::Escape).should eq(:stay)
    press(ov, K::Escape).should eq(:cancel)
  end

  it "shows the request, every identity and the button at 80x24" do
    shown = text(draw(form))
    shown.should contain("TEST OBJECT IDS")
    shown.should contain("GET https://h.test/v1/orders/1042")
    shown.should contain("path 3 · 1042")
    shown.should contain("low-priv:")
    shown.should contain("blank = not in this test")
    shown.should contain("[ enter another identity's id ]")
  end

  it "keeps a long list of identities inside a short window" do
    many = [Gori::Authorize::Identity.as_captured] + (1..20).map { |i| Gori::Authorize::Identity.new("user-#{i}", set_headers: [{"Cookie", "s=u#{i}"}]) }
    ov = form(ids: many)
    text(draw(ov, 60, 14), 14).should contain("user-1:")
    ov.set_selected(ov.row_count - 1)
    text(draw(ov, 60, 14), 14).should contain("[ enter another identity's id ]")
    text(draw(ov, 20, 5), 5).should contain("object id form")
  end
end
