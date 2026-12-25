require "../spec_helper"
require "../../src/gori/authorize/object_ids"

private alias OI = Gori::Authorize::ObjectIds
private alias Identity = Gori::Authorize::Identity
private alias Verdict = Gori::Authorize::Verdict

private RECORDS = {
  "1042" => {owner: "alice", json: %({"id":1042,"name":"alice","email":"alice@a.test","total":4210})},
  "2077" => {owner: "bob", json: %({"id":2077,"name":"bob","email":"bob@b.test","total":977})},
}

# An origin whose answer is a function of who asks (the session cookie, nil when none) and the
# request-target. `answer` returns {status, body}; a status of 0 is a failed send, and a 302's
# body is its Location.
private class ObjectOrigin < Gori::Fuzz::Backend
  getter sent = [] of String

  def initialize(&@answer : String?, String -> {Int32, String})
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("https", "h.test", 443)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    text = String.new(bytes)
    @sent << text
    who = text.match(/^Cookie: s=(\w+)/m).try(&.[1])
    status, body = @answer.call(who, text.lines.first.split[1])
    return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, "connection refused") if status == 0
    if status == 302
      return Gori::Repeater::Result.new("HTTP/1.1 302 X\r\nLocation: #{body}\r\nContent-Length: 0\r\n\r\n".to_slice, nil, nil, 1_000_i64)
    end
    head = "HTTP/1.1 #{status} X\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_000_i64)
  end
end

private IDENTITIES = [
  Identity.as_captured,
  Identity.new("bob", set_headers: [{"Cookie", "s=bob"}]),
  Identity.new("anonymous", remove_headers: ["Cookie"]),
]

private def flow(target : String = "/orders/1042", method : String = "GET",
                 headers : String = "Cookie: s=alice\r\n") : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(7_i64, 0_i64, "https", method, "h.test", 443, target, 200, 1_i64,
    Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1",
    "#{method} #{target} HTTP/1.1\r\nHost: h.test\r\n#{headers}\r\n".to_slice, nil, nil, nil)
end

private def object_test(detail = flow, spec = "path:2", ids = [{"bob", "2077"}], identities = IDENTITIES)
  positions = OI.positions(OI.request_target(detail))
  OI::Test.build(OI.find(positions, spec), ids, identities)
end

private def check(origin : ObjectOrigin, detail = flow, test = object_test, identities = IDENTITIES)
  engine = Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { origin.as(Gori::Fuzz::Backend) })
  OI.run(engine, detail, test, identities).not_nil!
end

private def trial(t : Gori::Authorize::Target, who : String, id : String)
  t.trials.find! { |x| x.identity == who && x.object == id }
end

private def id_of(target : String) : String
  target.split('/').last
end

describe Gori::Authorize::ObjectIds do
  describe ".positions" do
    it "lists path segments and query values, each replaceable in place" do
      target = "/api//orders/1042?user_id=7&q=&user_id=8&flag#frag/9"
      found = OI.positions(target)
      found.map { |p| {p.spec, p.value} }.should eq([
        {"path:1", "api"}, {"path:2", "orders"}, {"path:3", "1042"},
        {"user_id", "7"}, {"q", ""}, {"user_id", "8"},
      ])
      found[2].replace(target, "X").should eq("/api//orders/X?user_id=7&q=&user_id=8&flag#frag/9")
      found[5].replace(target, "XY").should eq("/api//orders/1042?user_id=7&q=&user_id=XY&flag#frag/9")
      found[4].replace(target, "z").should eq("/api//orders/1042?user_id=7&q=z&user_id=8&flag#frag/9")
    end

    it "keeps byte offsets right behind non-ASCII text" do
      target = "/주문/1042?이름=9"
      OI.positions(target).map(&.replace(target, "N")).should eq(["/N/1042?이름=9", "/주문/N?이름=9", "/주문/1042?이름=N"])
    end

    it "has nothing to offer for the root" do
      OI.positions("/").should be_empty
      OI.likely([] of OI::Position).should be_nil
    end
  end

  it "starts on the part that looks like an id" do
    likely = ->(t : String) { OI.likely(OI.positions(t)).not_nil!.spec }
    likely.call("/api/v1/orders/1042?page=2").should eq("path:4")
    likely.call("/orders/1042/items").should eq("path:2")
    likely.call("/v2/report?user_id=7").should eq("user_id")
    likely.call("/u/9b2f1c04-11aa-4d2e-8f00-0123456789ab").should eq("path:2")
    likely.call("/account/me").should eq("path:2")
  end

  describe ".find" do
    it "refuses a name the request does not have, and one it has twice" do
      positions = OI.positions("/orders/1042?id=1&id=2&path:9=x")
      expect_raises(OI::Invalid, /no "path:5"; it has path:1 \(orders\), path:2 \(1042\)/) { OI.find(positions, "path:5") }
      expect_raises(OI::Invalid, /appears 2 times/) { OI.find(positions, "id") }
      OI.find(positions, "query:path:9").value.should eq("x")
      positions.last.spec.should eq("query:path:9")
    end
  end

  describe "Test.build" do
    it "gives the baseline the captured value, and leaves out a blank" do
      object_test(ids: [{"BOB", "2077"}, {"anonymous", ""}]).owners.should eq([{"as-captured", "1042"}, {"bob", "2077"}])
    end

    it "refuses ids that cannot be compared" do
      expect_raises(OI::Invalid, /only 1 has one/) { object_test(ids: [] of {String, String}) }
      expect_raises(OI::Invalid, /only 1 has one/) { object_test(ids: [{"as-captured", ""}, {"bob", "2077"}]) }
      expect_raises(OI::Invalid, /have the same id/) { object_test(ids: [{"bob", "1042"}]) }
      expect_raises(OI::Invalid, /no identity is called "eve"/) { object_test(ids: [{"eve", "1"}]) }
      expect_raises(OI::Invalid, /two ids/) { object_test(ids: [{"bob", "1"}, {"Bob", "2"}]) }
      expect_raises(OI::Invalid, /whitespace or a control byte/) { object_test(ids: [{"bob", "1 HTTP/1.1\r\nX: y"}]) }
    end
  end

  it "asks for every id as its owner, as the others, and with no credentials" do
    origin = ObjectOrigin.new { |who, target| who == RECORDS[id_of(target)][:owner] ? {200, RECORDS[id_of(target)][:json]} : {403, "no"} }
    result = check(origin)
    origin.sent.map { |t| "#{t.lines.first.split[1]} #{t[/s=\w+/]? || "-"}" }.should eq([
      "/orders/1042 s=alice", "/orders/1042 s=bob", "/orders/1042 -",
      "/orders/2077 s=bob", "/orders/2077 s=alice", "/orders/2077 -",
    ])
    object_test.send_count(flow, IDENTITIES).should eq(6)
    result.object_position.should eq("path 2")
    result.trials.map(&.verdict.label).should eq(%w[baseline different different baseline different different])
    result.compared.map(&.identity).should eq(["bob", "as-captured"])
    result.baseline_for(trial(result, "as-captured", "2077")).not_nil!.identity.should eq("bob")
    result.same_count.should eq(0)
  end

  it "counts a request that was sent again" do
    asked = 0
    origin = ObjectOrigin.new { |_, _| (asked += 1).odd? ? {429, "slow down"} : {403, "no"} }
    engine = Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { origin.as(Gori::Fuzz::Backend) }, pause: 1.millisecond)
    result = OI.run(engine, flow, object_test, IDENTITIES).not_nil!
    {origin.sent.size, result.sent_count}.should eq({12, 12})
  end

  it "strips every header an identity uses as a session from the credential-less request, never Host" do
    keyed = [Identity.as_captured, Identity.new("bob", set_headers: [{"X-Api-Key", "bob"}, {"host", "x"}], remove_headers: ["X-Sid"])]
    OI.control(keyed, keyed).remove_headers.should eq(["Cookie", "Authorization", "X-Api-Key", "X-Sid"])
    OI.control(IDENTITIES, IDENTITIES).name.should eq("no-credentials")
  end

  it "reports the object an identity got with another's id" do
    result = check(ObjectOrigin.new { |who, target| who ? {200, RECORDS[id_of(target)][:json]} : {401, "log in"} })
    trial(result, "as-captured", "2077").verdict.should eq(Verdict::Same)
    trial(result, "bob", "1042").verdict.should eq(Verdict::Same)
    result.same_count.should eq(2)
    result.trials.compact_map(&.note).should be_empty
  end

  it "reports a page that carries the other's object under the caller's own name" do
    page = ->(who : String, id : String) do
      "<nav>signed in as #{who}</nav>" + "<p>order lines and shipping</p>" * 20 + "<b>#{RECORDS[id][:json]}</b>"
    end
    result = check(ObjectOrigin.new { |who, target| who ? {200, page.call(who, id_of(target))} : {302, ""} })
    trial(result, "as-captured", "2077").verdict.should eq(Verdict::Same)
  end

  # `Judge` skips numbers, so these are the shapes it calls `same` by itself.
  describe "an answer that is not evidence" do
    it "is the caller's own object from a server that ignores the id" do
      own = {"alice" => %({"balance":4210,"limit":900,"points":31}), "bob" => %({"balance":977,"limit":120,"points":64})}
      result = check(ObjectOrigin.new { |who, _| who ? {200, own[who]} : {401, "log in"} })
      t = trial(result, "as-captured", "2077")
      t.verdict.should eq(Verdict::Review)
      t.note.should eq("this looks like as-captured's own object, not bob's")
      result.same_count.should eq(0)
    end

    it "is the caller's own object even when both answers carry the same clock" do
      own = {"alice" => %({"balance":4210,"limit":900,"at":%s}), "bob" => %({"balance":977,"limit":120,"at":%s})}
      n = 0
      result = check(ObjectOrigin.new { |who, _| n += 1; who ? {200, own[who] % (n > 3 ? "58" : "57")} : {401, "log in"} })
      trial(result, "as-captured", "2077").note.not_nil!.should contain("own object")
    end

    it "is an object anybody can read" do
      result = check(ObjectOrigin.new { |_, target| {200, RECORDS[id_of(target)][:json]} })
      trial(result, "as-captured", "2077").note.not_nil!.should contain("looks public")
      result.trials.select(&.control?).map(&.verdict).should eq([Verdict::Review, Verdict::Review])
      result.same_count.should eq(0)
    end

    it "is two objects that look alike" do
      result = check(ObjectOrigin.new { |who, target| who ? {200, %({"id":#{id_of(target)},"items":[]})} : {401, "log in"} })
      trial(result, "as-captured", "2077").note.not_nil!.should contain("look alike")
    end

    it "is one nothing could be compared with" do
      no_control = check(ObjectOrigin.new { |who, target| who ? {200, RECORDS[id_of(target)][:json]} : {0, ""} })
      trial(no_control, "as-captured", "2077").note.not_nil!.should contain("could be public")
      no_own = check(ObjectOrigin.new { |who, target| who == "alice" && target.ends_with?("1042") ? {0, ""} : {200, RECORDS[id_of(target)][:json]} })
      trial(no_own, "as-captured", "2077").note.not_nil!.should contain("own request failed")
    end
  end

  it "still reports a private object whose public view is only a part of it" do
    result = check(ObjectOrigin.new do |who, target|
      r = RECORDS[id_of(target)]
      {200, who ? r[:json] : %({"id":#{id_of(target)},"name":"#{r[:owner]}"})}
    end)
    trial(result, "as-captured", "2077").verdict.should eq(Verdict::Same)
  end

  it "reads a redirect by where it points" do
    result = check(ObjectOrigin.new { |who, target| {302, who ? "/files/#{RECORDS[id_of(target)][:owner]}.pdf" : "/login"} })
    trial(result, "bob", "1042").verdict.should eq(Verdict::Same)
    login = check(ObjectOrigin.new { |_, _| {302, "/login"} })
    trial(login, "bob", "1042").verdict.should eq(Verdict::Review)
  end

  it "judges nothing against an owner that was refused its own object" do
    result = check(ObjectOrigin.new { |_, _| {403, "no"} })
    result.baseline_denied?.should be_true
    result.same_count.should eq(0)
  end

  it "calls a run whose identities all failed unanswered, whatever the control got" do
    result = check(ObjectOrigin.new do |who, target|
      next {401, "log in"} unless who
      who == RECORDS[id_of(target)][:owner] ? {200, "x"} : {0, ""}
    end)
    result.unanswered?.should be_true
    result.baseline_only_answered?.should be_true
  end

  it "yields nothing when stopped before the last id is done" do
    origin = ObjectOrigin.new { |_, _| {200, "x"} }
    engine = Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { origin.as(Gori::Fuzz::Backend) })
    OI.run(engine, flow, object_test, IDENTITIES, -> { origin.sent.size >= 4 }).should be_nil
    origin.sent.size.should eq(4)
  end

  it "keeps the verdict, the id and the note once the bytes are dropped" do
    result = check(ObjectOrigin.new { |_, target| {200, RECORDS[id_of(target)][:json]} })
    slim = result.without_bytes
    slim.object_position.should eq("path 2")
    slim.trials.map { |t| {t.object, t.control?, t.note, t.verdict} }.should eq(result.trials.map { |t| {t.object, t.control?, t.note, t.verdict} })
    slim.trials.all?(&.response_body.nil?).should be_true
  end

  it "names why a flow cannot be tested" do
    OI.skip_reason(flow, object_test, IDENTITIES).should be_nil
    OI.skip_reason(flow, object_test, IDENTITIES[0, 1]).should eq(:identity_gone)
    OI.skip_reason(flow(method: "HEAD"), object_test, IDENTITIES).should eq(:not_get)
    twins = [Identity.as_captured, Identity.new("bob", set_headers: [{"Cookie", "s=alice"}])]
    OI.skip_reason(flow, object_test(identities: twins), twins).should eq(:no_effect)
  end
end
