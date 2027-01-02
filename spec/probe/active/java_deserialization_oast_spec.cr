require "uri"
require "base64"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"
require "../../support/relative_time"
require "../../support/serialized_vectors"

private alias A = Gori::Probe::Active
private alias J = A::JavaDeserializationOast
private ID   = "java_deserialization_oast"
private HOST = "c58bduhe008dovpvhvugpfn5unrtyyyyn.oast.test"

private class HostMinter < Gori::Probe::OutOfBand::Minter
  getter minted = 0

  def initialize(@payload : String = HOST, @token : String = HOST.split(".").first)
  end

  def mint : {String, String, Int64}?
    @minted += 1
    {@payload, @token, 4_i64}
  end
end

private STREAM = SerializedVectors::JAVA_HASHMAP
private B64    = Base64.strict_encode(STREAM)

private def opts(minter = HostMinter.new, unsafe = false)
  A::Options.new(oob: minter, allow_unsafe: unsafe)
end

private def capture(store, *, target = "/app?x=1", method = "GET", req_headers = "", body : String? = nil)
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, method: method,
    req_headers: req_headers, req_body: body)
end

# The value the probe put where `name` was, in the query, a form body or the Cookie header.
private def sent_value(req : String, name : String) : String
  head, _, body = req.partition("\r\n\r\n")
  query = head.lines.first.split(' ')[1].partition('?')[2]
  cookie = head.lines.find(&.starts_with?("Cookie:")).try(&.partition(':')[2]) || ""
  pairs = query.split('&') + body.split('&') + cookie.split(';').map(&.strip)
  pairs.find(&.starts_with?("#{name}=")).not_nil!.partition('=')[2]
end

private def plan_for(store, o = opts, **kw) : A::Plan?
  J.new.plan(capture(store, **kw), o)
end

describe J do
  describe ".stream" do
    it "writes the JDK's own bytes for the URLDNS graph" do
      J.stream("127.0.0.1").should eq(SerializedVectors::URLDNS_LOOPBACK)
      J.stream("abcdefghij.gori.test").should eq(SerializedVectors::URLDNS_TEST_HOST)
    end

    it "reads back through gori's Java reader as a HashMap keyed by a URL" do
      json, whole = Gori::Decoder::Serialized::Java.to_json(J.stream(HOST).not_nil!)
      whole.should be_true
      json.should contain("java.util.HashMap")
      json.should contain("java.net.URL")
      json.should contain(HOST)
    end

    it "refuses a host no DNS name could be" do
      J.stream("a" * 254).should be_nil
      J.stream(("a" * 63 + ".") * 3 + "b" * 61).should_not be_nil
      {"", "host/path", "under_score.test", "sp ace.test", "-lead.test", "trail-.", "h\u00e9.test", "a\r\nb"}.each do |h|
        J.stream(h).should be_nil, h.inspect
      end
    end
  end

  describe "plants one URLDNS graph, spelled as the value was" do
    it "in a base64 query value" do
      with_store do |store|
        minter = HostMinter.new
        plan = plan_for(store, opts(minter), target: "/app?a=1&state=#{B64}&b=2").not_nil!
        req = String.new(plan.request)
        req.lines.first.should start_with("GET /app?a=1&state=")
        req.should contain("&b=2 HTTP/1.1")
        Base64.decode(sent_value(req, "state")).should eq(J.stream(HOST))
        minter.minted.should eq(1)
        plan.oob.size.should eq(1)
        plan.oob.first.code.should eq(ID)
        plan.oob.first.severity.should eq(Gori::Store::Severity::High)
        plan.oob.first.token.should eq(HOST.split('.').first)
        plan.params.map(&.name).should eq(["state"])
      end
    end

    it "unpadded, url-safe, hex in either case, and percent-encoded" do
      with_store do |store|
        # A 44-character host makes a stream whose base64 needs padding.
        host44 = "a#{HOST}"
        (J.stream(host44).not_nil!.size % 3).should_not eq(0)
        with_pad = Base64.strict_encode(STREAM + Bytes[1])
        with_pad.should end_with("=")
        padded = sent_value(String.new(plan_for(store, opts(HostMinter.new(host44, "a" + HOST.split('.').first)), target: "/a?s=#{with_pad}").not_nil!.request), "s")
        padded.should end_with("=")
        unpadded = Base64.strict_encode(STREAM + Bytes[1]).rstrip('=')
        v = sent_value(String.new(plan_for(store, opts(HostMinter.new(host44, "a" + HOST.split('.').first)), target: "/a?s=#{unpadded}").not_nil!.request), "s")
        v.should_not contain('=')
        Base64.decode(v).should eq(J.stream(host44))

        url = Base64.urlsafe_encode(STREAM + Bytes[0xfb, 0xff])
        url.should contain('_')
        v = sent_value(String.new(plan_for(store, target: "/a?s=#{url}").not_nil!.request), "s")
        v.should_not match(/[+\/]/)
        Base64.decode(v).should eq(J.stream(HOST))

        v = sent_value(String.new(plan_for(store, target: "/a?s=#{STREAM.hexstring}").not_nil!.request), "s")
        v.should eq(J.stream(HOST).not_nil!.hexstring)
        v = sent_value(String.new(plan_for(store, target: "/a?s=#{STREAM.hexstring.upcase}").not_nil!.request), "s")
        v.should eq(J.stream(HOST).not_nil!.hexstring.upcase)

        pct = URI.encode_www_form(Base64.strict_encode(STREAM + Bytes[0xfb]))
        pct.should contain('%')
        v = sent_value(String.new(plan_for(store, target: "/a?s=#{pct}").not_nil!.request), "s")
        v.should contain("%2F")
        v.should_not contain('/')
        Base64.decode(URI.decode(v)).should eq(J.stream(HOST))
      end
    end

    it "in a cookie, keeping the other crumbs" do
      with_store do |store|
        plan = plan_for(store, target: "/", req_headers: "Cookie: theme=dark; rememberMe=#{B64}; lang=en\r\n").not_nil!
        req = String.new(plan.request)
        req.should contain("theme=dark")
        req.should contain("lang=en")
        Base64.decode(sent_value(req, "rememberMe")).should eq(J.stream(HOST))
        plan.params.first.location.should eq("cookies")
      end
    end

    it "in a form or JSON body under allow_unsafe" do
      with_store do |store|
        form = plan_for(store, opts(unsafe: true), target: "/save", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", body: "id=7&blob=#{URI.encode_www_form(B64)}").not_nil!
        req = String.new(form.request)
        Base64.decode(URI.decode(sent_value(req, "blob"))).should eq(J.stream(HOST))
        req.should match(/Content-Length: #{req.partition("\r\n\r\n")[2].bytesize}\r\n/)

        json = plan_for(store, opts(unsafe: true), target: "/save", method: "POST",
          req_headers: "Content-Type: application/json\r\n", body: %({"id":7,"blob":"#{B64}"})).not_nil!
        body = JSON.parse(String.new(json.request).partition("\r\n\r\n")[2])
        Base64.decode(body["blob"].as_s).should eq(J.stream(HOST))
        body["id"].as_i.should eq(7)
      end
    end

    it "the first qualifying slot only" do
      with_store do |store|
        plan = plan_for(store, target: "/a?one=#{B64}&two=#{B64}", req_headers: "Cookie: c=#{B64}\r\n").not_nil!
        req = String.new(plan.request)
        sent_value(req, "two").should eq(B64)
        sent_value(req, "c").should eq(B64)
        plan.params.map(&.name).should eq(["one"])
      end
    end

    it "records the plant through the scan and reports nothing in band" do
      with_store do |store|
        planted = [] of Gori::Probe::OutOfBand::Candidate
        origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "ok"} })
        dets = A.analyze(capture(store, target: "/a?s=#{B64}"), outbound: ungated_outbound, overrides: nil,
          backend: origin, opts: opts,
          disabled: A::RULES.map(&.info.id).to_set - Gori::Probe::DEFAULT_DISABLED_RULES - Set{ID},
          on_oob: ->(_id : String, c : Gori::Probe::OutOfBand::Candidate) { planted << c; nil })
        dets.should be_empty
        origin.wire.size.should eq(1)
        planted.map(&.evidence).should eq(["query `s` replaced with a URLDNS object graph"])
      end
    end
  end

  describe "plans nothing, and mints nothing, for" do
    it "a project without an OAST minter" do
      with_store do |store|
        d = capture(store, target: "/a?s=#{B64}")
        J.new.dedup_key(d).should be_nil
        J.new.plan(d).should be_nil
      end
    end

    it "a value that only starts with the magic" do
      # `rO0ABA` decodes to AC ED 00 04, and `rO0ABQ==` to the four magic bytes alone.
      # A base64 length no encoder writes: one character past a group, padding off the boundary.
      {"rO0AB", "rO0ABhello%20world", "rO0AB$$$$", "rO0ABXNy+_-/", "rO0ABAAAAAAA", "rO0ABQ==",
       "rO0ABXNyA", "rO0ABXNyAB=",
       "aced0005", "aced0005zz00", "aced00051"}.each do |v|
        with_store do |store|
          minter = HostMinter.new
          plan_for(store, opts(minter), target: "/a?s=#{v}").should be_nil
          minter.minted.should eq(0)
        end
      end
    end

    it "other serialization formats and an ordinary value" do
      php = URI.encode_www_form(%(O:4:"User":1:{s:2:"id";i:1;}))
      {php, "AAEAAAD/////AQAAAAAAAAAMAgAAAA", "/wEPDwUKLTE2MjY5MTY1NQ9kFgICAw9kFgI", "hello"}.each do |v|
        with_store { |store| plan_for(store, target: "/a?s=#{v}").should be_nil }
      end
    end

    it "a body slot without allow_unsafe, and a multipart body" do
      with_store do |store|
        plan_for(store, target: "/save", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", body: "blob=#{B64}").should be_nil
        multipart = "--b\r\nContent-Disposition: form-data; name=\"blob\"\r\n\r\n#{B64}\r\n--b--\r\n"
        plan_for(store, opts(unsafe: true), target: "/save", method: "POST",
          req_headers: "Content-Type: multipart/form-data; boundary=b\r\n", body: multipart).should be_nil
      end
    end

    it "a body over the cap or with two Content-Types, a percent-encoded JSON string, an obfuscated head" do
      with_store do |store|
        unsafe = opts(unsafe: true)
        plan_for(store, unsafe, target: "/save", method: "POST", req_headers: "Content-Type: application/x-www-form-urlencoded\r\n",
          body: "blob=#{URI.encode_www_form(B64)}&pad=#{"x" * 70_000}").should be_nil
        plan_for(store, unsafe, target: "/save", method: "POST",
          req_headers: "Content-Type: application/json\r\nContent-Type: text/plain\r\n", body: %({"blob":"#{B64}"})).should be_nil
        plan_for(store, unsafe, target: "/save", method: "POST", req_headers: "Content-Type: application/json\r\n",
          body: %({"blob":"#{URI.encode_www_form(Base64.strict_encode(STREAM + Bytes[1]))}"})).should be_nil
        plan_for(store, target: "/a?s=#{B64}", req_headers: "X-A: 1\rX-B: 2\r\n").should be_nil
      end
    end

    it "a cookie name sent twice" do
      with_store do |store|
        plan_for(store, target: "/", req_headers: "Cookie: s=#{B64}; s=other\r\n").should be_nil
      end
    end

    it "a GET whose Cookie header holds a full head of crumbs, in linear time" do
      rule = J.new
      with_store do |store|
        check = ->(crumbs : Int32) {
          jar = (0...crumbs).map { |i| "c#{i}=1" }.join("; ")
          jar.bytesize.should be < Gori::Proxy::Codec::Http1::MAX_HEAD_BYTES
          detail = capture(store, target: "/app", req_headers: "Cookie: #{jar}\r\n")
          -> { rule.dedup_key(detail, opts).should be_nil }
        }
        few = check.call(3_000)
        should_take_no_longer(check.call(24_000), than: -> { 8.times { few.call } })
      end
    end

    it "a provider whose token is not in the host, and a minted host no DNS name could be" do
      with_store do |store|
        plan_for(store, opts(HostMinter.new("https://webhook.example/abcd1234efgh", "abcd1234efgh")), target: "/a?s=#{B64}").should be_nil
        long = "#{"t" * 60}.#{"a" * 63}.#{"b" * 63}.#{"c" * 63}.test"
        plan_for(store, opts(HostMinter.new(long, "t" * 60)), target: "/a?s=#{B64}").should be_nil
        plan_for(store, opts(HostMinter.new("tok_en.oast.test", "tok_en")), target: "/a?s=#{B64}").should be_nil
      end
    end
  end

  it "keys a plan as dedup_key does, once per slot" do
    rule = J.new
    with_store do |store|
      a = capture(store, target: "/a?s=#{B64}&v=1")
      b = capture(store, target: "/a?s=#{B64}&v=2")
      rule.dedup_key(a, opts).should eq(rule.plan(a, opts).try(&.dedup_key))
      rule.dedup_key(a, opts).should eq(rule.dedup_key(b, opts))
    end
    rule.requests_per_flow.should eq(1..1)
    Gori::Probe::OOB_RULE_IDS.should contain(ID)
  end
end
