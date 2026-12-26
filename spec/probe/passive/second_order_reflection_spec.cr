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

# The flow a probe was built from, and the ledger rows its request planted in `names`.
private def plant(store : Gori::Store, tokens = [TOKEN], names = ["name"]) : Int64
  source = probe_capture_flow(store, HTML, target: "/profile?name=alice", body: "saved")
  params = tokens.map_with_index { |t, i| Param.new("query", names[i % names.size], t, minted: true) }
  Planted.record(store, "reflected_param", params, "acme.test", source.row.id)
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
        d.evidence.should eq("query name planted by reflected_param (acme.test flow ##{source})")
      end
    end

    # `reflected_param` sends the token with these four behind it.
    it "is Medium where the page prints it as markup" do
      with_store do |store|
        source = plant(store)
        raw = check(store, target: "/admin/users", body: %(<td>#{TOKEN}"'<></td>)).first
        raw.severity.should eq(Gori::Store::Severity::Medium)
        raw.evidence.should eq(%(query name planted by reflected_param (acme.test flow ##{source}): "'<> came back unescaped))
        json = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
        check(store, json, target: "/api/users", content_type: "application/json", body: %(["#{TOKEN}"'<>"])).first.severity.should eq(Gori::Store::Severity::Low)
      end
    end

    it "is found in capitals, unless the request had it that way" do
      with_store do |store|
        plant(store)
        check(store, target: "/admin", body: "<td>#{TOKEN.upcase}</td>").size.should eq(1)
        check(store, target: "/admin", body: "<td>#{TOKEN.capitalize}</td>").size.should eq(1)
        check(store, target: "/admin?q=#{TOKEN.upcase}", body: "<td>#{TOKEN.upcase}</td>").should be_empty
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
        check(store, "HTTP/1.1 302 Found\r\nLocation: /u/#{TOKEN}\r\n\r\n", target: "/me", status: 302).size.should eq(1)
      end
    end

    it "is reported once per plant: a parameter planted twice from one flow is one finding" do
      with_store do |store|
        source = plant(store, [TOKEN, "gq5ec0de02", "gq5ec0de03"], names: ["name", "name", "bio"])
        dets = check(store, target: "/admin", body: "#{TOKEN} #{TOKEN} gq5ec0de02 gq5ec0de03")
        dets.map(&.evidence).should eq(["query name planted by reflected_param (acme.test flow ##{source})",
                                        "query bio planted by reflected_param (acme.test flow ##{source})"])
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
        # The HTML window is 256 KiB. A gzip request inflated only to 64 KiB would
        # hide this marker and the same body would be reported as second-order.
        past = ("x" * Gori::Probe::Passive::Context::BODY_CAP) + TOKEN
        check(store, target: "/d", body: body, method: "POST", req_headers: "Content-Encoding: gzip\r\n",
          req_body: gzip(past)).should be_empty
      end
    end

    it "is a token-shaped string that is not in the ledger" do
      with_store do |store|
        plant(store)
        check(store, target: "/admin", body: "gq5ec0deff gq5ec0de0").should be_empty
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
    it "is one ledger read, for the distinct tokens the request does not carry" do
      with_store do |store|
        carried = (0...40).map { |i| "gq000000%02x" % i }
        unknown = (0...60).map { |i| "gq111111%02x" % i }
        detail = probe_capture_flow(store, HTML, target: "/mine?" + carried.map_with_index { |c, i| "p#{i}=#{c}" }.join('&'),
          body: (carried + unknown + unknown + [TOKEN]).join(' '))
        asked = [] of Array(String)
        ledger = ->(t : Array(String)) { asked << t; [] of Gori::Store::PlantedToken }
        Rule.new.check(Gori::Probe::Passive::Context.new(detail, planted: ledger), [] of Gori::Probe::Detection)
        asked.should eq([unknown + [TOKEN]])
      end
    end

    it "reads at most MAX_SEEN tokens, and none when the request carries them all" do
      with_store do |store|
        asked = [] of Int32
        ledger = ->(t : Array(String)) { asked << t.size; [] of Gori::Store::PlantedToken }
        flood = (0...(Rule::MAX_SEEN + 50)).map { |i| "gq%08x" % i }.join(' ')
        echo = probe_capture_flow(store, HTML, target: "/a?q=gq5ec0de0f", body: "gq5ec0de0f")
        [probe_capture_flow(store, HTML, target: "/flood", body: flood), echo].each do |detail|
          Rule.new.check(Gori::Probe::Passive::Context.new(detail, planted: ledger), [] of Gori::Probe::Detection)
        end
        asked.should eq([Rule::MAX_SEEN])
      end
    end

    # A stored Miner bucket is token-shaped and never a ledger row. One full bucket
    # (1024) used to fill the read and drop a marker that came after it.
    it "still finds a planted marker behind a full Miner bucket of foreign tokens" do
      with_store do |store|
        plant(store)
        foreign = (0...1024).map { |i| "gq7777%04x" % i }
        check(store, target: "/admin", body: (foreign + [TOKEN]).join(' ')).size.should eq(1)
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

    it "raises at most MAX_FINDINGS for one response" do
      with_store do |store|
        many = (0...(Rule::MAX_FINDINGS + 4)).map { |i| "gq5ec0%04x" % i }
        plant(store, many, names: many.map { |t| "p#{t}" })
        check(store, target: "/admin", body: many.join(' ')).size.should eq(Rule::MAX_FINDINGS)
      end
    end
  end

  it "accumulates each plant's label on the grouped finding" do
    with_store do |store|
      source = plant(store, [TOKEN, "gq5ec0de02"], names: ["name", "bio"])
      store.upsert_probe_issues(check(store, target: "/admin", body: TOKEN))
      store.upsert_probe_issues(check(store, target: "/log", body: "gq5ec0de02"))
      issue = store.probe_issues.find!(&.code.==("second_order_reflection"))
      issue.affected.should eq(["https://acme.test/admin", "https://acme.test/log"])
      issue.evidence.should eq("query name planted by reflected_param (acme.test flow ##{source}), " \
                               "query bio planted by reflected_param (acme.test flow ##{source})")
    end
  end

  # Every scan mints a new token. Were the label keyed on it, the grouped finding's evidence
  # cap (12) would fill with re-sends of one parameter and the next real plant would go unnamed.
  it "does not spend the evidence cap on repeated sends of one plant" do
    with_store do |store|
      resent = (0...(Gori::Store::PROBE_EVIDENCE_CAP + 3)).map { |i| "gq5ec1%04x" % i }
      source = plant(store, resent + [TOKEN], names: Array.new(resent.size, "name") + ["bio"])
      resent.each_with_index { |t, i| store.upsert_probe_issues(check(store, target: "/admin?page=#{i}", body: t)) }
      store.upsert_probe_issues(check(store, target: "/log", body: TOKEN))
      store.probe_issues.find!(&.code.==("second_order_reflection")).evidence
        .should eq("query name planted by reflected_param (acme.test flow ##{source}), " \
                   "query bio planted by reflected_param (acme.test flow ##{source})")
    end
  end
end
