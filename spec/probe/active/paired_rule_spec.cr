require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private HTML_OK = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def query(req : String, name : String) : String
  URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])[name]
end

private def odd_backslash?(value : String) : Bool
  (value.size - value.rstrip('\\').size).odd?
end

private def words(rng : Random, count : Int32) : String
  Array.new(count) { String.build(8) { |io| rng.rand(3..8).times { io << ('a'.ord + rng.rand(26)).chr } } }.join(' ')
end

private def evidence(rule : String, store, target : String, &answer : String -> {String, String, String}) : Array(String?)
  probe_run_only(rule, probe_capture_flow(store, HTML_OK, target: target, body: "x"), ProbeSimOrigin.new(answer)).map(&.evidence)
end

# What the rules of `PairedRule` share, through the rule that shows it best.
describe Gori::Probe::Active::PairedRule do
  # The only thing that changes is one quoted word, longer than a token has to be.
  it "tells two answers apart by a constant or a path in quotes" do
    with_store do |store|
      { {"SUBSCRIPTION_ACTIVE", "SUBSCRIPTION_NOT_FOUND"}, {"/account/overview-v2", "/register/start-v2"} }.each do |found, missing|
        hits = evidence("sqli_boolean_based", store, "/s?name=alice") do |req|
          value = query(req, "name")
          {"200 OK", "", %({"result":"#{value.matches?(/'(\d)'='(?!\1)/) ? missing : found}"})}
        end
        hits.should eq(["param `name`"]), found
      end
    end
  end

  # A short reference is folded when it has a digit in it, which one in four has not. Half of these
  # were found while such a page needed one measure alone to tell two answers apart.
  it "finds most of what it would on a page that carries a short mixed-case word of its own" do
    with_store do |store|
      rng = Random.new(5)
      letters = ('a'..'z').to_a + ('A'..'Z').to_a + ('0'..'9').to_a
      rows = "<ul>#{(1..6).map { |i| "<li>desk lamp in brushed steel, model #{i}</li>" }.join}</ul>"
      found = (1..40).count do
        evidence("sqli_boolean_based", store, "/s?name=alice") do |req|
          value = query(req, "name")
          page = value == "alice" || value.matches?(/'(\d)'='\1\z/) ? rows : "<p>Nothing was found for that name.</p>"
          {"200 OK", "Content-Type: text/html\r\n", "<h1>Items</h1>#{page}<p>Ref: #{Array.new(8) { letters.sample(rng) }.join}</p>"}
        end.present?
      end
      found.should be >= 26
    end
  end

  # Neither exact nor another page each time: the few words that vary put a render outside the
  # SimHash radius now and then, which says nothing about a 500.
  it "reads a status that changes on a page that varies a little" do
    with_store do |store|
      40.times do |seed|
        rng = Random.new(seed)
        fixed = words(rng, 150)
        hits = evidence("backslash_powered", store, "/s?q=lamp") do |req|
          odd_backslash?(query(req, "q")) ? {"500 Internal Server Error", "", "error"} : {"200 OK", "", "<p>#{fixed} #{words(rng, 4)}</p>"}
        end
        hits.should eq(["q (200→500)"]), "seed #{seed}"
      end
    end
  end

  it "reports nothing where one answer in five is an error of its own" do
    with_store do |store|
      hits = (0...60).count do |seed|
        rng = Random.new(seed)
        fixed = words(rng, 150)
        !evidence("backslash_powered", store, "/s?q=lamp") do |_|
          rng.rand < 0.2 ? {"500 Internal Server Error", "", "error"} : {"200 OK", "", "<p>#{fixed} #{words(rng, 4)}</p>"}
        end.empty?
      end
      hits.should eq(0)
    end
  end

  it "takes the 503 of a proxy for the crash behind it, and a 429 for no answer" do
    with_store do |store|
      { {"503 Service Unavailable", ["q (200→503)"]}, {"429 Too Many Requests", [] of String} }.each do |status, found|
        hits = evidence("backslash_powered", store, "/s?q=lamp") do |req|
          odd_backslash?(query(req, "q")) ? {status, "", "upstream connect error"} : {"200 OK", "", "<p>lamps</p>"}
        end
        hits.should eq(found), status
      end
    end
  end

  # `new RegExp(q)`, and a query that escapes the quotes and not the backslash, in a page long enough for
  # "nothing found" to be near the captured one. To both of them `\\` is as much of the value as the quotes are.
  it "asks with a lone backslash where a pair of them gets the page of the quotes" do
    frame = (1..80).map { |i| "<li class=nav>Section #{%w[alpine birch cedar dogwood elm fir][i % 6]} guide and price list</li>" }.join
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      hits = evidence("backslash_powered", store, "/s?q=lamp") do |req|
        q = query(req, "q")
        next {"500 Internal Server Error", "", "error"} if odd_backslash?(q)
        {"200 OK", "", "<ul>#{frame}</ul>#{q == "lamp" ? "<p>Brass lamp with cotton shade</p>" : "<p>Nothing found</p>"}"}
      end
      hits.should eq(["q (200→500)"])
      # An operator that gets that page is part of the value as well.
      origin = ProbeSimOrigin.new(->(req : String) {
        found = req.includes?("?q=lamp ") || req.includes?("?q=lamp&")
        {"200 OK", "", "<ul>#{frame}</ul>#{found ? "<p>Brass lamp with cotton shade</p>" : "<p>Nothing found</p>"}"}
      })
      probe_run_only("nosql_operator_injection", flow, origin).should be_empty
      origin.wire.size.should eq(4)
    end
  end

  # The pattern that removes the echo is built from the values, and PCRE refuses one too large.
  it "asks about a value of any size, on a page with a backslash in it" do
    with_store do |store|
      hits = evidence("backslash_powered", store, "/s?q=#{"Lamp+" * 4000}") do |req|
        odd_backslash?(query(req, "q")) ? {"500 Internal Server Error", "", "error"} : {"200 OK", "", %q(<script>/\d+/.test(x)</script>)}
      end
      hits.should eq(["q (200→500)"])
    end
  end

  it "reads a page with any number of backslashes behind the value" do
    with_store do |store|
      run = "\\" * 300_000
      hits = evidence("backslash_powered", store, "/s?q=lamp") do |req|
        odd_backslash?(query(req, "q")) ? {"500 Internal Server Error", "", "error"} : {"200 OK", "", "<p>lamp#{run}</p>"}
      end
      hits.should eq(["q (200→500)"])
    end
  end
end
