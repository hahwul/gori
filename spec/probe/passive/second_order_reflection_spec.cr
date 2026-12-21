require "compress/gzip"
require "../../spec_helper"
require "../../support/probe_harness"

private alias Rule = Gori::Probe::Passive::SecondOrderReflection
private alias Planted = Gori::Probe::Planted
private alias Param = Gori::Probe::Active::Param

private TOKEN = "gq5ec0de01"
private HTML  = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def gzip(text : String) : String
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.write(text.to_slice))
  String.new(io.to_slice)
end

# The flow a probe was built from, and the ledger rows its request planted.
private def plant(store : Gori::Store, tokens = [TOKEN], rule = "reflected_param") : Int64
  source = probe_capture_flow(store, HTML, target: "/profile?name=alice", body: "saved")
  Planted.record(store, rule, tokens.map { |t| Param.new("query", "name", t) }, "acme.test", source.row.id)
  source.row.id
end

# The rule over one captured flow, with the store's ledger.
private def check(store : Gori::Store, resp_head = HTML, **flow) : Array(Gori::Probe::Detection)
  detail = probe_capture_flow(store, resp_head, **flow)
  acc = [] of Gori::Probe::Detection
  Rule.new.check(Gori::Probe::Passive::Context.new(detail, planted: Planted.lookup(store)), acc)
  acc
end

describe Gori::Probe::Passive::SecondOrderReflection do
  describe "a stored marker rendered by another request" do
    it "is reported on the rendering flow and names the flow and parameter that planted it" do
      with_store do |store|
        source = plant(store)
        dets = check(store, target: "/admin/users", body: %(<td>#{TOKEN}"'&lt;&gt;</td>))
        dets.size.should eq(1)
        d = dets[0]
        {d.code, d.category, d.severity, d.host, d.url}
          .should eq({"second_order_reflection", "active", Gori::Store::Severity::Low, "acme.test",
                      "https://acme.test/admin/users"})
        d.flow_id.should_not eq(source)
        d.evidence.should eq("#{TOKEN} in body: planted in query name by reflected_param (acme.test flow ##{source})")
      end
    end

    it "is found in a gzip body" do
      with_store do |store|
        plant(store)
        check(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\n\r\n",
          target: "/admin", body: gzip("<p>#{TOKEN}</p>")).size.should eq(1)
      end
    end

    it "is found in a response header" do
      with_store do |store|
        plant(store)
        dets = check(store, "HTTP/1.1 302 Found\r\nLocation: /u/#{TOKEN}\r\n\r\n", target: "/me", status: 302)
        dets.map(&.evidence.not_nil!.starts_with?("#{TOKEN} in header: ")).should eq([true])
      end
    end

    it "is found for the wide marker the cache poisoning check plants" do
      with_store do |store|
        wide = Planted.fresh
        plant(store, [wide], rule: "cache_poisoning")
        check(store, target: "/log", body: "host=#{wide}").map(&.evidence.not_nil!.includes?("by cache_poisoning"))
          .should eq([true])
      end
    end

    it "is reported once per marker, and each marker of a page on its own" do
      with_store do |store|
        plant(store, [TOKEN, "gq5ec0de02"])
        dets = check(store, target: "/admin", body: "#{TOKEN} #{TOKEN} gq5ec0de02")
        dets.map(&.evidence.not_nil![0, 10]).should eq([TOKEN, "gq5ec0de02"])
        dets.each { |d| d.evidence.not_nil!.should_not contain(", ") }
      end
    end
  end

  describe "what is not second-order" do
    it "is the response to the request that carried the marker (ordinary reflection)" do
      with_store do |store|
        plant(store)
        check(store, target: "/profile?name=#{TOKEN}%22%27%3C%3E", body: "<p>#{TOKEN}\"'<></p>").should be_empty
      end
    end

    it "is a later request that carries the marker again, in a header, a body or a gzip body" do
      with_store do |store|
        plant(store)
        body = "<p>#{TOKEN}</p>"
        check(store, target: "/a", body: body, req_headers: "Cookie: last=#{TOKEN}\r\n").should be_empty
        check(store, target: "/b", body: body, method: "POST", req_body: %({"name":"#{TOKEN}"})).should be_empty
        check(store, target: "/c", body: body, method: "POST", req_headers: "Content-Encoding: gzip\r\n",
          req_body: gzip("name=#{TOKEN}")).should be_empty
      end
    end

    it "is a token-shaped string that is not in the ledger" do
      with_store do |store|
        plant(store)
        check(store, target: "/admin", body: "gq5ec0deff gori0123456789abcdef").should be_empty
      end
    end

    it "is a marker past the ledger's age" do
      with_store do |store|
        plant(store)
        past = (Time.utc - Gori::Store::PROBE_PLANTED_MAX_AGE - 1.minute - Time::UNIX_EPOCH).total_microseconds.to_i64
        store.@db.exec("UPDATE probe_planted_tokens SET created_at = ?", past)
        check(store, target: "/admin", body: TOKEN).should be_empty
      end
    end

    it "is a marker the ledger evicted" do
      with_store do |store|
        plant(store)
        store.insert_probe_planted([{"gq5ec0de02", "query", "q"}], "ssti", "acme.test", nil, cap: 1)
        check(store, target: "/admin", body: TOKEN).should be_empty
        check(store, target: "/admin2", body: "gq5ec0de02").size.should eq(1)
      end
    end

    it "is anything at all when the caller has no ledger" do
      with_store do |store|
        plant(store)
        detail = probe_capture_flow(store, HTML, target: "/admin", body: TOKEN)
        Gori::Probe::Passive.analyze(detail).map(&.code).should_not contain("second_order_reflection")
        Gori::Probe::Passive.analyze(detail, planted: Planted.lookup(store)).map(&.code)
          .should contain("second_order_reflection")
      end
    end
  end

  # The body text this path already decodes: 64 KiB, or 256 KiB for an HTML or JS document.
  describe "a marker past the body cap" do
    it "is not seen past 64 KiB of a non-document body" do
      with_store do |store|
        plant(store)
        json = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
        pad = "x" * Gori::Probe::Passive::Context::BODY_CAP
        check(store, json, target: "/a", content_type: "application/json", body: pad + TOKEN).should be_empty
        check(store, json, target: "/b", content_type: "application/json", body: pad[10..] + TOKEN).size.should eq(1)
      end
    end

    it "is seen up to 256 KiB of an HTML document and not past it" do
      with_store do |store|
        plant(store)
        pad = "x" * Gori::Probe::Passive::Context::CLIENT_BODY_CAP
        check(store, target: "/a", body: pad[0, 100_000] + TOKEN).size.should eq(1)
        check(store, target: "/b", body: pad + TOKEN).should be_empty
      end
    end
  end

  describe "the work one response can cost" do
    it "reads the ledger at most MAX_LOOKUPS times, not counting tokens the request carries" do
      with_store do |store|
        carried = (0...40).map { |i| "gq000000%02x" % i }
        unknown = (0...60).map { |i| "gq111111%02x" % i }
        detail = probe_capture_flow(store, HTML, target: "/mine?" + carried.map_with_index { |c, i| "p#{i}=#{c}" }.join('&'),
          body: (carried + unknown + [TOKEN]).join(' '))
        asked = [] of String
        ledger = ->(t : String) { asked << t; nil.as(Gori::Store::PlantedToken?) }
        Rule.new.check(Gori::Probe::Passive::Context.new(detail, planted: ledger), [] of Gori::Probe::Detection)
        asked.should eq(unknown.first(Rule::MAX_LOOKUPS))
      end
    end

    it "still finds a stored marker behind any number of tokens the request carries" do
      with_store do |store|
        plant(store)
        carried = (0...200).map { |i| "gq000000%02x" % i }
        check(store, target: "/mine?" + carried.map_with_index { |c, i| "p#{i}=#{c}" }.join('&'),
          body: (carried + [TOKEN]).join(' ')).size.should eq(1)
      end
    end
  end

  it "accumulates each marker's label on the grouped finding" do
    with_store do |store|
      source = plant(store, [TOKEN, "gq5ec0de02"])
      store.upsert_probe_issues(check(store, target: "/admin", body: TOKEN))
      store.upsert_probe_issues(check(store, target: "/log", body: "gq5ec0de02"))
      issue = store.probe_issues.find!(&.code.==("second_order_reflection"))
      issue.affected.should eq(["https://acme.test/admin", "https://acme.test/log"])
      issue.evidence.not_nil!.split(", ").map(&.[0, 10]).should eq([TOKEN, "gq5ec0de02"])
      issue.evidence.not_nil!.scan("(acme.test flow ##{source})").size.should eq(2)
    end
  end
end
