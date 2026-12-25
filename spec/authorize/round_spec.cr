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

private def capture(method = "GET", target = "/orders", status = 200, body = "the page", headers = "",
                    at = 0_i64) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, at, "https", method, "acme.test", 443, target, status, 100_i64,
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

  describe "an answer that turns the identity away at 200" do
    # {what the others get, the reason}
    refusals = {
      %(<script>alert("Sign in first");location.href="/member/login.do";</script>)            => "was sent to sign in by a script",
      %(<script>alert("no");history.back();</script>)                                         => "was sent elsewhere by a script",
      "<html><title>Error</title><p>You do not have permission to view this page.</p></html>" => "answered with a body that says it was refused",
      "<html><form><input name=u><input type=password name=p></form></html>"                  => "answered with a sign-in page",
      SHELL                                                                                   => "answered with an app shell, which holds no data",
      %({"items":[],"total":0})                                                               => "answered with no data, where the baseline got some",
      ""                                                                                      => "answered with no data, where the baseline got some",
      %({"success":false,"message":"no such order"})                                          => "answered with an error in its body",
      %({"success":false,"message":"권한이 없습니다"})                                               => "answered 200 with a denial in its body",
    }

    it "is Different, and says how" do
      refusals.each do |body, why|
        trial = replay(Origin.new { |who, _| reply(who == "ADMIN" ? page(0) : body) }).trials[1]
        {trial.verdict, trial.note}.should eq({Verdict::Different, why})
      end
    end

    it "is Review when the baseline's own data comes with it" do
      form = "<form><input name=u><input type=password name=p></form>"
      rows = (1..9).join { |i| "<li>#{5000 + i} lamp</li>" }
      {form, "<p>Access denied: ask for the rest</p>"}.each do |extra|
        trial = replay(Origin.new { |who, _| reply("<html><ul>#{rows}</ul>#{extra if who != "ADMIN"}</html>") }).trials[1]
        trial.verdict.should eq(Verdict::Review)
        trial.note.not_nil!.should end_with("and holds 100% of the values in the baseline's")
      end
      gone = %(<script>var last="5001 5002 5003 5004 5005 5006";location.href="/login"</script>)
      trial = replay(Origin.new { |who, _| reply(who == "ADMIN" ? "<html><ul>#{rows}</ul></html>" : gone) }).trials[1]
      trial.verdict.should eq(Verdict::Review)
    end

    # {the baseline's answer, the other's}: each says no and gives something away. Never `Different`.
    it "is Review for a part of the baseline's data, wherever the answer has it" do
      people = (1..12).map { |i| {"Kim#{('a'.ord + i).chr}", "#{%w[Harbour Garden Station Market][i % 4]} Road", "010-#{4000 + i * 7}-#{7000 + i * 13}"} }
      table = ->(phones : Bool) { "<table>#{people.join { |(name, road, phone)| "<tr><td>#{name} #{road}</td><td>#{phones ? phone : "***"}</td></tr>" }}</table>" }
      state = people.join(",") { |(name, _, phone)| "{name:'#{name}',phone:'#{phone}'}" }
      record = %({"name":"Alice Stone","city":"Oslo","phone":"010-2345-6789","iban":"NO93-8601-1117","tax":"AB-7781-22"})
      {
        "masked"       => {"<html>#{table.call(true)}</html>", "<html><p>Please log in to see phone numbers.</p>#{table.call(false)}</html>"},
        "a few rows"   => {"<html>#{table.call(true)}</html>", "<html><p>Please log in to see all.</p>#{people.first(3).join { |(name, _, phone)| "<p>#{name} #{phone}</p>" }}</html>"},
        "in a script"  => {"<html>#{table.call(true)}</html>", "<html><p>You do not have access to this page.</p><script>state=[#{state}]</script></html>"},
        "drawn by one" => {"<html><div id=t></div><script>draw([#{state}])</script></html>", "<html><script>draw([#{state}]);location.href='/login'</script></html>"},
        "in fields"    => {"<html><form>Owner <input name=ssn value='880101-1234567'></form></html>",
                        "<html><form>Owner <input name=ssn value='880101-1234567'></form><p>You are not allowed to save</p></html>"},
        "in JSON"            => {record, %({"name":"Alice Stone","city":"Oslo","phone":null,"iban":null,"tax":null,"notice":"You do not have permission"})},
        "beside a long list" => { %({"data":{"customer":{"name":"Kim Minsu","orders":[#{(1..40).join(',') { |i| %({"no":#{8000 + i},"item":"lamp"}) }}]}}}),
                                 %({"data":{"customer":{"name":"Kim Minsu","orders":null}},"errors":[{"message":"Not authorized to access orders"}]}) },
        "one line of a page" => {"<html><h1>Kim</h1><p>880101-1234567</p>#{table.call(true)}</html>", "<html><h1>Kim</h1><p>880101-1234567</p><p>You do not have permission to view orders</p></html>"},
        "in the message"     => { %({"success":true,"data":{"id":77123,"iban":"NO9386011117947"}}), %({"success":false,"message":"order 77123 iban NO9386011117947 is locked"}) },
      }.each do |shape, (whole, part)|
        trial = replay(Origin.new { |who, _| reply(who == "ADMIN" ? whole : part) }, capture(body: whole)).trials[1]
        trial.verdict.should eq(Verdict::Review), "#{shape}: #{trial.verdict} #{trial.note}"
      end
    end

    it "is Different when only the site or the envelope is the same" do
      footer = "<footer><p>Acme Inc. 123-45-67890, call 02-555-7890 or 1588-1234, help@acme.test</p></footer>"
      stamp = %("timestamp":"2026-12-25T10:31:02Z")
      {
        {"<html><p>PIN 8841</p>#{footer}</html>", "<html><p>You do not have access to this page.</p>#{footer}</html>"},
        { %({#{stamp},"code":200,"message":"success","data":{"id":5,"name":"Kim"}}), %({#{stamp},"code":403,"message":"success","data":null}) },
        { %({"content":[{"id":7}],"totalPages":1,"size":20}), %({"content":[],"totalPages":0,"size":20}) },
        # Neither says more than where it sends the browser.
        { %(<title>Acme</title><script>alert("Saved");location.href="/list"</script>), %(<title>Acme</title><script>alert("You do not have permission");history.back()</script>) },
      }.each do |whole, body|
        trial = replay(Origin.new { |who, _| reply(who == "ADMIN" ? whole : body) }).trials[1]
        trial.verdict.should eq(Verdict::Different), "#{body}: #{trial.note}"
      end
    end

    it "is Review for an answer that was cut short" do
      head = "HTTP/1.1 200 OK\r\nContent-Length: 900\r\n\r\n".to_slice
      cut = Result.new(head, Bytes.empty, nil, 5_i64, nil, true)
      trial = replay(Origin.new { |who, _| who == "ADMIN" ? reply(page(0)) : cut }).trials[1]
      {trial.verdict, trial.note}.should eq({Verdict::Review, "the answer was cut short"})
    end

    it "is Review for a page that only loads itself again" do
      trial = replay(Origin.new { |who, _| reply(who == "ADMIN" ? page(0) : %(<script>document.cookie="c=1";location.reload()</script>)) }).trials[1]
      trial.verdict.should eq(Verdict::Review)
      same = replay(Origin.new { |who, _| reply(who == "ADMIN" ? page(0) : %(<script>location.href="/orders"</script>)) }).trials[1]
      same.verdict.should eq(Verdict::Review)
    end

    it "is Review for an action, which may have been carried out or have failed for another reason" do
      done = %({"success":true,"id":77})
      { %({"success":false,"message":"already deleted"}) => Verdict::Review, "" => Verdict::Review,
       %({"success":false,"message":"You do not have permission"}) => Verdict::Different,
       # "Saved." and back to the list, or to a new sign-in.
       %(<script>alert("저장되었습니다.");location.href="/list.do"</script>) => Verdict::Review,
       %(<script>alert("Password changed.");location.href="/login"</script>) => Verdict::Review,
       %(<script>alert("Sign in first");location.href="/login"</script>) => Verdict::Different }.each do |body, verdict|
        replay(Origin.new { |who, _| reply(who == "ADMIN" ? done : body) }, capture("POST")).trials[1].verdict.should eq(verdict), body
      end
      # The baseline's own request may have used it up.
      gone = ->(method : String) { replay(Origin.new { |who, _| who == "ADMIN" ? reply(done) : reply("", 404) }, capture(method)).trials[1].verdict }
      gone.call("DELETE").should eq(Verdict::Review)
      gone.call("PUT").should eq(Verdict::Different)
      says = ->(message : String) { replay(Origin.new { |who, _| who == "ADMIN" ? reply(done) : reply(%({"message":"#{message}"}), 400) }, capture("POST")).trials[1].verdict }
      says.call("You do not have permission").should eq(Verdict::Different)
      says.call("Invalid token").should eq(Verdict::Review)
      gone.call("GET").should eq(Verdict::Different)
    end
  end

  it "is Different for another page altogether, once the capture shows that the baseline's stands still" do
    apology = "<html><title>Oops</title><p>Members of the finance team only</p></html>"
    origin = -> { Origin.new { |who, _| reply(who == "ADMIN" ? page(0) : apology) } }
    trial = replay(origin.call, capture(body: page(7))).trials[1]
    trial.verdict.should eq(Verdict::Different)
    trial.note.should eq("answered with another page, which holds next to nothing of the baseline's")
    replay(origin.call).trials[1].verdict.should eq(Verdict::Review)
    # Another record of the same kind is for the operator to read.
    record = ->(id : Int32, name : String) { %({"id":#{id},"name":"#{name}","city":"#{name}ville","keys":{"a":1,"b":2,"c":3,"d":4,"e":5,"f":6}}) }
    own = replay(Origin.new { |who, _| reply(record.call(who.size, who)) }, capture(body: record.call(5, "ADMIN"))).trials[1]
    own.verdict.should eq(Verdict::Review)
  end

  describe "a baseline with nothing to refuse" do
    it "is Review for a GET without data, and Same for an action" do
      {"", "[]", %({"items":[],"total":0}), "GIF89a\u0001\u0000\u0001\u0000"}.each do |body|
        target = replay(Origin.new { |_, _| reply(body, header: "Content-Type: image/gif") }, capture(body: body))
        target.same_count.should eq(0), body
        target.baseline_denied?.should be_false
        target.trials[1].note.should eq(Gori::Authorize::Round::HOLLOW_NOTE)
      end
      {"", %({"code":0,"data":null})}.each do |body|
        replay(Origin.new { |_, _| reply(body) }, capture("POST", body: body)).same_count.should eq(2)
      end
      replay(Origin.new { |_, _| reply(%({"success":true})) }, capture(body: %({"success":true}))).same_count.should eq(2)
    end

    it "is Review for a page that is a denial or sends the browser on, captured like that" do
      {"<html><p>You do not have access to this page</p></html>", %(<script>location.href="/home"</script>)}.each do |body|
        replay(Origin.new { |_, _| reply(body) }, capture(body: body)).same_count.should eq(0)
      end
      # An action answers like that when it is done, and a page can move on when somebody clicks.
      saved = %(<script>alert("Saved.");location.href="/list"</script>)
      replay(Origin.new { |_, _| reply(saved) }, capture("POST", body: saved)).same_count.should eq(2)
      member = %(<html><script>function back(){location.href="/list"}</script><p>Kim Minsu 880101</p></html>)
      replay(Origin.new { |_, _| reply(member) }, capture(body: member)).same_count.should eq(2)
      popup = %(<script>if(!window.opener)location.href="/"</script><p>PIN 8841</p>)
      replay(Origin.new { |_, _| reply(popup) }, capture(body: popup)).same_count.should eq(2)
      # A record that mentions the words.
      { %({"id":123,"actor":"bob","action":"permission denied"}), "id,actor,result\n1,bob,access denied\n",
       "<html><h1>Ticket 9123</h1><p>Users who do not have access to billing see invoice 77812</p></html>" }.each do |body|
        replay(Origin.new { |_, _| reply(body) }, capture(body: body)).same_count.should eq(2), body
      end
      # A longer page mentions the words.
      long = "<html><p>You do not have access to the archive.</p>#{"<p>#{"minutes " * 30}</p>" * 6}</html>"
      replay(Origin.new { |_, _| reply(long) }, capture(body: long)).same_count.should eq(2)
    end

    it "is denied when a page turns it away now, and Review when little of the capture is left" do
      { %(<script>location.href="/login"</script>)        => "was sent elsewhere by a script, where the capture was not",
       "<html><p>Your session has expired.</p></html>"   => "answered with a page that says it was refused, where the capture was not",
       "<html><p>Members of finance only</p></html>"     => "answered with another page, where the capture was not",
       %({"success":false,"message":"no such customer"}) => "answered with an error in its body" }.each do |body, why|
        target = replay(Origin.new { |_, _| reply(body) }, capture(body: page(0)))
        target.baseline_denied_reason.should eq(why)
        target.trials[0].note.should eq("#{why}: its session may have expired")
        target.same_count.should eq(0)
      end
      rows = ->(n : Int32) { "<html><nav>home orders help</nav>#{(1..n).join { |i| "<li>#{5000 + i} lamp</li>" }}</html>" }
      faded = replay(Origin.new { |_, _| reply(rows.call(1)) }, capture(body: rows.call(20)))
      faded.baseline_denied?.should be_false
      faded.trials[1].note.should eq(Gori::Authorize::Round::FADED_NOTE)
      replay(Origin.new { |_, _| reply(rows.call(12)) }, capture(body: rows.call(20))).same_count.should eq(2)
      # An API says it in as many ways: what is left holds none of the captured document's keys.
      orders = %({"orders":[#{(1..12).join(',') { |i| %({"id":#{7000 + i},"item":"lamp"}) }}]})
      { %({"message":"No active session"}), %({"loggedIn":false}), "FAIL" }.each do |body|
        gone = replay(Origin.new { |_, _| reply(body) }, capture(body: orders))
        gone.trials[1].note.should eq(Gori::Authorize::Round::FADED_NOTE), body
      end
      # A capture that decodes to nothing says nothing.
      hollow = capture(body: "0\r\n\r\n")
      hollow = Gori::Store::FlowDetail.new(hollow.row, "HTTP/1.1", hollow.request_head, nil, "HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice, hollow.response_body)
      replay(Origin.new { |_, _| reply(page(0)) }, hollow).same_count.should eq(2)
      # As long as the capture was.
      short = replay(Origin.new { |_, _| reply(%({"code":"E0041","message":"Please connect again to go on"})) }, capture(body: %({"id":5,"name":"Kim"})))
      short.trials[1].note.should eq(Gori::Authorize::Round::FADED_NOTE)
      sso = replay(Origin.new { |_, _| reply("<html><h1>Acme</h1><p>Continue with single sign-on</p></html>") }, capture(body: %({"id":5})))
      sso.baseline_denied_reason.should eq("answered with a page, where the capture was not")
      xml = "<list>#{(1..9).join { |i| "<person><name>Kim #{i}</name></person>" }}</list>"
      gone = replay(Origin.new { |_, _| reply("<list><error>Your session has expired</error></list>") }, capture(body: xml))
      gone.baseline_denied_reason.should eq("answered with a page that says it was refused, where the capture was not")
      # What was empty or an error then has data now.
      {"[]", %({"code":500,"message":"try later"})}.each do |was|
        replay(Origin.new { |_, _| reply(orders) }, capture(body: was)).same_count.should eq(2), was
      end
      fewer = %({"orders":[{"id":8001,"item":"chair"}]})
      replay(Origin.new { |_, _| reply(fewer) }, capture(body: orders)).same_count.should eq(2)
      search = replay(Origin.new { |_, _| reply("[]") }, capture("POST", body: "[7001]"))
      search.trials[1].note.should eq(Gori::Authorize::Round::FADED_NOTE)
    end
  end

  it "is Review for an answer that is not about the identity" do
    {reply("", 524), reply("", 403, "cf-mitigated: challenge"), reply("CSRF token mismatch", 419), reply("", header: "grpc-status: 14"),
     reply(%({"code":429,"message":"slow down"}))}.each do |other|
      trial = replay(Origin.new { |who, _| who == "ADMIN" ? reply(page(0)) : other }).trials[1]
      trial.verdict.should eq(Verdict::Review)
      trial.note.should_not be_nil
      denied = replay(Origin.new { |_, _| other })
      denied.baseline_denied?.should be_true
      denied.trials[0].note.not_nil!.should_not contain("expired")
    end
    replay(Origin.new { |who, _| reply("", header: "grpc-status: #{who == "ADMIN" ? 0 : 7}") }, capture("POST")).trials[1].verdict.should eq(Verdict::Different)
  end

  it "asks nobody else once the baseline got no answer" do
    origin = Origin.new { |_, _| Result.new(Bytes.empty, nil, nil, 15_000_000_i64, "timed out") }
    target = replay(origin)
    origin.sent.should eq(%w[ADMIN])
    target.trials.map(&.verdict).should eq([Verdict::Baseline, Verdict::Error, Verdict::Error])
    target.trials[1].summary.error.should eq(Gori::Authorize::Trial::NOT_ASKED)
    target.trials.map(&.sent?).should eq([true, false, false])
    {target.sent_count, target.unanswered?}.should eq({1, true})
  end

  it "asks the others when the baseline's answer only broke off" do
    head = "HTTP/1.1 200 OK\r\nContent-Length: 900\r\n\r\n".to_slice
    broken = Result.new(head, "half".to_slice, nil, 5_i64, "read timed out mid-body", true)
    origin = Origin.new { |who, _| who == "ADMIN" ? broken : reply(page(0)) }
    replay(origin).trials[1].verdict.should eq(Verdict::Review)
    origin.sent.should eq(%w[ADMIN USER nobody])
  end

  it "does not ask the baseline again when its capture settles it" do
    origin = Origin.new { |who, n| reply(page(n, who)) }
    target = replay(origin, capture(body: page(99, "ADMIN")))
    origin.sent.size.should eq(3)
    target.trials[1].verdict.should eq(Verdict::Review)
    target.trials[1].note.should eq("similar, not identical: 1 value differs from the baseline's, beyond what changes on every request")
    # A counter can have stood still since a capture from a moment ago.
    just = capture(body: page(99, "ADMIN"), at: Time.utc.to_unix_ms * 1000)
    origin = Origin.new { |who, n| reply(page(n, who)) }
    replay(origin, just).trials[1].verdict.should eq(Verdict::Review)
    origin.sent.size.should eq(4)
    # Nothing fixed differs, so only a second answer can say the rest changes every time.
    origin = Origin.new { |_, n| reply(page(n)) }
    replay(origin, capture(body: page(99))).same_count.should eq(2)
    origin.sent.size.should eq(4)
  end

  it "is Review for a value of the baseline's data under a refusal's status" do
    whole = %({"id":5,"owner":"Kim Minsu","docs":"https://docs.acme.test/orders"})
    judged = ->(body : String) { replay(Origin.new { |who, _| who == "ADMIN" ? reply(whole) : reply(body, 403) }).trials[1] }
    judged.call(%({"error":"forbidden","owner":"Kim Minsu"})).note.should eq("answered 403, with 1 value of the baseline's data")
    judged.call(%({"message":"Forbidden","documentation_url":"https://docs.acme.test/rest"})).verdict.should eq(Verdict::Different)
  end

  it "is Same for one JSON document with its keys in another order and a fresh time" do
    rows = (1..9).join(',') { |i| %({"id":#{5000 + i},"item":"lamp"}) }
    doc = ->(who : String, n : Int32) { who == "ADMIN" ? %({"owner":"kim","rows":[#{rows}],"ts":#{170000 + n}}) : %({"ts":#{170000 + n},"owner":"kim","rows":[#{rows}]}) }
    replay(Origin.new { |who, n| reply(doc.call(who, n)) }).same_count.should eq(2)
  end

  it "is Review when the baseline's page rides under a refusal, a fresh token and all" do
    target = replay(Origin.new { |who, n| who == "ADMIN" ? reply(page(n)) : reply(page(n), 302, "Location: /login") })
    target.trials[1].verdict.should eq(Verdict::Review)
    target.trials[1].note.should eq("answered 302, with the baseline's own page in the body")
    record = %("name":"Kim Minsu","city":"Seoul","tier":"gold")
    partial = replay(Origin.new { |who, _| who == "ADMIN" ? reply("{#{record}}") : reply(%({"code":403,"doc":{#{record}}}), 403) }).trials[1]
    partial.verdict.should eq(Verdict::Review)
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
    both = "#{login}#{rows}"
    { {"<html><body>#{rows}</body></html>", login, Verdict::Review}, {both, both, Verdict::Same} }.each do |(body, now, verdict)|
      full = capture(target: "/dash", body: body)
      lean = Gori::Authorize::Round.lean(full)
      lean.response_body.should be_nil
      lean.body_truncated?(:response).should be_true
      [full, lean].each do |detail|
        replay(Origin.new { |_, _| reply(now) }, detail).trials[2].verdict.should eq(verdict)
      end
    end
    # Its start and size are kept, and show what the baseline lost.
    page = "<html><table>#{(1..12_000).join { |i| "<tr><td>#{i * 37}</td><td>Customer #{i}</td></tr>" }}</table></html>"
    lean = Gori::Authorize::Round.lean(capture(body: page))
    lean.response_start.not_nil![0].size.should eq(Gori::Authorize::Round::CAPTURE_START)
    lean.response_start.not_nil![1].should eq(page.bytesize)
    gone = "<html><h1>Service</h1><p>We could not verify who you are.</p></html>"
    replay(Origin.new { |_, _| reply(gone) }, lean).same_count.should eq(0)
    replay(Origin.new { |_, _| reply(page) }, lean).same_count.should eq(2)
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
