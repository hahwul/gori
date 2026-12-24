require "../spec_helper"
require "../../src/gori/authorize/engine"

private alias Identity = Gori::Authorize::Identity
private alias Verdict = Gori::Authorize::Verdict
private alias Result = Gori::Repeater::Result

# Answers each request through a block handed who asked and how many requests came before.
private class Origin < Gori::Fuzz::Backend
  getter sent = [] of String

  def initialize(&@answer : String, Int32 -> Result)
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("https", "acme.test", 443)
  end

  def send(bytes : Bytes) : Result
    text = String.new(bytes)
    who = text[/session=(\w+)/, 1]? || "nobody"
    @sent << who
    @answer.call(who, @sent.size - 1)
  end
end

private def reply(body : String, status = 200, header = "X-A: 1") : Result
  Result.new("HTTP/1.1 #{status} X\r\n#{header}\r\n\r\n".to_slice, body.to_slice, nil, 1_000_i64)
end

private def capture(method = "GET", target = "/orders", status = 200, body = "the page", headers = "") : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", method, "acme.test", 443, target, status, 100_i64,
    Gori::Store::FlowState::Complete)
  head = "#{method} #{target} HTTP/1.1\r\nHost: acme.test\r\nCookie: session=ADMIN\r\n#{headers}\r\n"
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", head.to_slice, nil,
    "HTTP/1.1 #{status} X\r\n\r\n".to_slice, body.to_slice)
end

IDENTITIES = [
  Identity.as_captured,
  Identity.new("user", set_headers: [{"Cookie", "session=USER"}]),
  Identity.new("anonymous", remove_headers: ["Cookie"]),
]

private def replay(origin : Origin, detail = capture, identities = IDENTITIES, similar = Verdict::Review,
                   stop : Proc(Bool)? = nil) : Gori::Authorize::Target
  engine = Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { origin.as(Gori::Fuzz::Backend) })
  engine.run(detail, identities, stop, similar: similar).not_nil!
end

private def page(token : Int32, name = "shared") : String
  %(<html><meta name="csrf" content="#{Digest::SHA256.hexdigest(token.to_s)}"><h1>Orders</h1><p>Signed in as #{name}</p>) +
    (1..12).join { |i| "<li>order #{i} shipped to the warehouse in the harbour</li>" } + "</html>"
end

SHELL = %(<!doctype html><html><head><title>Acme</title></head><body><div id="root"></div><script src="/main.js"></script></body></html>)

describe Gori::Authorize::Round do
  describe "a page with a value that is new on every request" do
    it "is Same once the baseline has answered twice" do
      origin = Origin.new { |_, n| reply(page(n)) }
      target = replay(origin)
      origin.sent.should eq(%w[ADMIN USER nobody ADMIN])
      target.trials.size.should eq(3)
      target.trials[1..].each do |trial|
        trial.verdict.should eq(Verdict::Same)
        trial.note.should eq("the baseline's own page: only 1 value differs, and it changes on every request")
      end
      target.sent_count.should eq(4)
      target.without_bytes.sent_count.should eq(4)
    end

    it "is Review when something else differs too, and says how much" do
      target = replay(Origin.new { |who, n| reply(page(n, who)) })
      target.trials[1..].map(&.verdict).uniq!.should eq([Verdict::Review])
      target.trials[1].note.should eq("similar, not identical: 1 value differs from the baseline's, beyond what changes on every request")
    end

    it "is Review when the baseline's second answer is not the page again" do
      target = replay(Origin.new { |_, n| n == 3 ? reply("bye", 401) : reply(page(n)) })
      target.trials[1].verdict.should eq(Verdict::Review)
      target.trials[1].note.not_nil!.should start_with("similar, not identical")
      target.sent_count.should eq(4)
    end

    it "is not asked about after a stop, for a POST, or for a caller that checks matches itself" do
      origin = Origin.new { |_, n| reply(page(n)) }
      replay(origin, stop: -> { origin.sent.size == 3 }).trials.size.should eq(3)
      origin.sent.size.should eq(3)

      origin = Origin.new { |_, n| reply(page(n)) }
      replay(origin, capture("POST")).trials[1].verdict.should eq(Verdict::Review)
      origin.sent.size.should eq(3)

      origin = Origin.new { |_, n| reply(page(n)) }
      replay(origin, similar: Verdict::Same).trials[1].verdict.should eq(Verdict::Same)
      origin.sent.size.should eq(3)
    end
  end

  it "asks nobody twice when the answers match or have nothing in common" do
    origin = Origin.new { |who, _| reply(who == "USER" ? page(0) : "please ask an administrator for access") }
    replay(origin).trials[1].verdict.should eq(Verdict::Review)
    origin.sent.size.should eq(3)
  end

  it "does not take a fresh token everybody can mint for the baseline's page" do
    target = replay(Origin.new { |_, n| reply(%({"token":"#{Digest::SHA256.hexdigest(n.to_s)}"})) })
    target.trials[1].verdict.should eq(Verdict::Review)
  end

  it "is Same for one JSON value in two spellings, and Review for two values" do
    same = replay(Origin.new { |who, _| reply(who == "ADMIN" ? %({"a":1,"b":[1,2]}) : %({ "b": [1, 2], "a": 1 })) })
    same.trials[1].verdict.should eq(Verdict::Same)
    moved = replay(Origin.new { |who, _| reply(who == "ADMIN" ? %({"a":1,"b":[1,2]}) : %({"a":1,"b":[2,1]})) })
    moved.trials[1].verdict.should eq(Verdict::Review)
  end

  describe "a baseline the capture shows was not served" do
    it "is denied when the capture got a page and the replay a redirect" do
      target = replay(Origin.new { |_, _| reply("", 302, "Location: /start") })
      target.baseline_denied?.should be_true
      target.baseline_denied_reason.should eq("was redirected, where the capture was answered 200")
      target.trials[0].note.should eq("was redirected, where the capture was answered 200: its session may have expired")
      target.same_count.should eq(0)
      # The same redirect as captured is an answer like any other.
      replay(Origin.new { |_, _| reply("", 302, "Location: /start") }, capture(status: 302)).same_count.should eq(2)
    end

    it "is denied when only the replay asks to sign in" do
      form = "<html><form><input name=u><input type=password name=p></form></html>"
      replay(Origin.new { |_, _| reply(form) }).baseline_denied?.should be_true
      captured_too = replay(Origin.new { |_, _| reply(form) }, capture(body: form))
      captured_too.baseline_denied?.should be_false
      captured_too.same_count.should eq(2)
      # A capture without its body can't say it held no form.
      cut = capture(body: "")
      replay(Origin.new { |_, _| reply(form) }, cut).same_count.should eq(2)
      # The sign-in page itself is everybody's.
      replay(Origin.new { |_, _| reply(form) }, capture(target: "/login", body: form)).same_count.should eq(0)
    end
  end

  it "is Review when the baseline's page rides under a refusal, a fresh token and all" do
    target = replay(Origin.new { |who, n| who == "ADMIN" ? reply(page(n)) : reply(page(n), 302, "Location: /login") })
    target.trials[1].verdict.should eq(Verdict::Review)
    target.trials[1].note.should eq("answered 302, with the baseline's own page in the body")
    # A refusal in the site's own frame is still one.
    refusal = "<html><h1>Orders</h1><p>You may not see this</p></html>"
    replay(Origin.new { |who, n| who == "ADMIN" ? reply(page(n)) : reply(refusal, 403) }).trials[1].verdict.should eq(Verdict::Different)
  end

  it "is Review for a match that shows nothing: an app shell, an OPTIONS answer" do
    shell = replay(Origin.new { |_, _| reply(SHELL) })
    shell.trials[1].verdict.should eq(Verdict::Review)
    shell.trials[1].note.should eq(Gori::Authorize::Round::SHELL_NOTE)
    replay(Origin.new { |_, _| reply("", 204) }, capture("OPTIONS")).same_count.should eq(0)
  end

  it "names a credential of the baseline's that a matching identity still sent" do
    detail = capture(headers: "X-Api-Key: k1\r\nAuthorization: Bearer a\r\n")
    ids = [Identity.as_captured, Identity.new("user", set_headers: [{"Cookie", "session=USER"}, {"Authorization", "Bearer u"}])]
    trial = replay(Origin.new { |_, _| reply("the page") }, detail, ids).trials[1]
    trial.verdict.should eq(Verdict::Same)
    trial.note.should eq("this identity still sent the baseline's X-Api-Key")
    replay(Origin.new { |_, _| reply("the page") }).trials[1].note.should be_nil
  end

  it "holds an identical body once, and works its hashes out once" do
    trials = replay(Origin.new { |_, _| reply("the page".dup) }).trials
    trials[1].response_body.not_nil!.to_unsafe.should eq(trials[0].response_body.not_nil!.to_unsafe)
    trials[1].summary.digest.should eq(trials[0].summary.digest)
    trials[1].summary.simhash.should eq(trials[0].summary.simhash)
  end

  # A run keeps no captured body over CAPTURE_KEPT, and what it needs of one is read first.
  it "reads a large capture for a sign-in form before letting it go" do
    login = %(<html><body><form><input name="u"><input type="password" name="p"></form></body></html>)
    rows = "<p>order row</p>" * (Gori::Authorize::Round::CAPTURE_KEPT // 16 + 1)
    {"<html><body>#{rows}</body></html>" => Verdict::Review, "#{login}#{rows}" => Verdict::Same}.each do |body, verdict|
      full = capture(target: "/dash", body: body)
      lean = Gori::Authorize::Round.lean(full)
      lean.response_body.should be_nil
      lean.body_truncated?(:response).should be_true
      [full, lean].each do |detail|
        replay(Origin.new { |_, _| reply(login) }, detail).trials[2].verdict.should eq(verdict)
      end
    end
    small = capture
    Gori::Authorize::Round.lean(small).response_body.should eq(small.response_body)
  end

  describe "with a lane" do
    it "keeps each identity on a connection of its own from flow to flow" do
      made = [] of Origin
      engine = Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) {
        Origin.new { |_, _| reply("the page") }.tap { |o| made << o }.as(Gori::Fuzz::Backend)
      })
      lane = engine.lane
      2.times { engine.run(capture, IDENTITIES, lane: lane).not_nil!.sent_count.should eq(3) }
      made.map(&.sent).reject(&.empty?).should eq([%w[ADMIN ADMIN], %w[USER USER], %w[nobody nobody]])

      # A request that signs its connection in, and an unsafe method, ride none of them.
      made.clear
      engine.run(capture(headers: "Authorization: NTLM TlRM\r\n"), IDENTITIES, lane: lane)
      engine.run(capture("POST"), IDENTITIES, lane: lane)
      made.map(&.sent.size).should eq([3, 3])
      lane.close
    end
  end
end
