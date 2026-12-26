require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active

private def reply(status = 200, body = "page", error : String? = nil) : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\n\r\n".to_slice, body.to_slice, nil, 1_i64, error)
end

private def scan(detail, origin, rules : Enumerable(String)) : Array(String)
  off = A::RULES.map(&.info.id).reject { |id| rules.includes?(id) || Gori::Probe::DEFAULT_DISABLED_RULES.includes?(id) }.to_set
  A.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: origin, disabled: off).map(&.code)
end

describe A::Answers do
  it "asks the server once for a request it answered" do
    asked = 0
    answers = A::Answers.new
    2.times { answers.fetch("GET /a".to_slice) { asked += 1; reply }.body.should eq("page".to_slice) }
    asked.should eq(1)
    answers.fetch("GET /b".to_slice) { asked += 1; reply }
    asked.should eq(2)
  end

  # What a limiter or a dead worker said to one check is no answer to the next one.
  it "keeps neither a refusal, a failure nor a large body" do
    [reply(429), reply(503), reply(error: "connection reset"), reply(body: "x" * (A::Answers::MAX_BODY + 1))].each do |result|
      asked = 0
      answers = A::Answers.new
      2.times { answers.fetch("GET /a".to_slice) { asked += 1; result } }
      asked.should eq(2)
    end
  end

  it "keeps a bounded number of answers" do
    answers = A::Answers.new
    asked = 0
    2.times { (0..A::Answers::MAX_KEPT).each { |i| answers.fetch("GET /#{i}".to_slice) { asked += 1; reply } } }
    asked.should eq(A::Answers::MAX_KEPT + 2)
  end

  it "answers the captured page and the quotes for the rules that compare pages, each with a baseline of its own" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=lamp", body: "x")
      rules = {"sqli_error_based", "sqli_boolean_based", "backslash_powered", "nosql_operator_injection"}
      plain = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "the list of lamps"} })
      scan(detail, plain, rules).should be_empty
      count = ->(value : String) { plain.wire.count(&.starts_with?("GET /s?q=#{value} ")) }
      count.call("lamp").should eq(1)
      count.call("lamp%27%22").should eq(1)

      # `WHERE name = '…'` over two rows, so that the boolean rule goes through all of its legs.
      table = ProbeSimOrigin.new(->(req : String) {
        v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["q"]
        m = v.match(/\Alamp' AND '(\d)'='(\d)\z/)
        if m.nil? && v.count('\'').odd?
          {"500 Internal Server Error", "", "oops"}
        else
          {"200 OK", "", v == "lamp" || (m && m[1] == m[2]) ? "<li>a desk lamp<li>a floor lamp" : "nothing found"}
        end
      })
      scan(detail, table, rules).should contain("sqli_boolean_based")
      captured = table.wire.count(&.starts_with?("GET /s?q=lamp "))
      captured.should be > 1
      captured.should be <= 1 + rules.size
    end
  end

  # A login that succeeds clears the count of those that did not.
  it "asks a captured POST anew for each rule, and the quotes once" do
    origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "welcome"} })
    with_store do |store|
      turn = A::Breaker.new(1.second).turn("http://h", probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/login"), origin)
      {"GET" => [1, 1], "POST" => [2, 1]}.each do |method, asked|
        answers = A::Answers.new
        request = "#{method} /login HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
        plan = A::Plan.new(request, [] of A::Param, "k", ["#{method} /login?q=' HTTP/1.1\r\nHost: h\r\n\r\n".to_slice], shared: 2)
        origin.wire.clear
        2.times { {plan.request, plan.followups[0]}.each_with_index { |req, i| A.ask(plan, i, req, turn, answers) } }
        {"/login ", "/login?q"}.map { |target| origin.wire.count(&.includes?(target)) }.to_a.should eq(asked), method
      end
    end
  end

  # It says nothing about the origin, so it must not end a silent streak.
  it "says when an answer was not asked for" do
    answers = A::Answers.new
    answers.fetch("GET /a".to_slice) { reply }
    answers.replayed?.should be_false
    answers.fetch("GET /a".to_slice) { reply }
    answers.replayed?.should be_true
    answers.fetch("GET /a".to_slice, shared: false) { reply(status: 201) }.head.should eq(reply(status: 201).head)
    answers.replayed?.should be_false
  end
end
