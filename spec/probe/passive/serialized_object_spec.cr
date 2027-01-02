require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/serialized_vectors"

private HTML_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def e7(n : Int32) : Bytes
  SerializedVectors.e7(n)
end

private def str(s : String) : Bytes
  Bytes[5] + e7(s.bytesize) + s.to_slice
end

private def b64(data : Bytes) : String
  Base64.strict_encode(data)
end

private def page(value : String, name = "__VIEWSTATE", extra = "") : String
  %(<form>#{extra}<input type="hidden" name="#{name}" id="#{name}" value="#{value}" /></form>)
end

private def mac_codes(body : String) : Array(String)
  out = [] of String
  with_store do |store|
    detail = probe_capture_flow(store, HTML_HEAD, body: body)
    out = probe_check(Gori::Probe::Passive::SerializedObject.new, detail).map(&.code).select(&.==("viewstate_mac_disabled"))
  end
  out
end

# A realistic page tree: Pair(Pair(hash, Pair(null, ArrayList[Pair(Triplet(…), Hashtable)])), null),
# with indexed strings and a typed int, the shape a WebForms page with a few controls writes.
private def nested_state : Bytes
  control = Bytes[16] + Bytes[30] + e7(4) + "Text".to_slice + str("Order #4411") + Bytes[103]
  table = Bytes[23] + e7(2) + str("Visible") + Bytes[104] + Bytes[31, 0] + Bytes[2] + e7(300)
  list = Bytes[22] + e7(2) + Bytes[15] + control + table + Bytes[100]
  Bytes[0xff, 0x01, 15, 15] + str("-1795125307") + Bytes[15, 100] + list + Bytes[100]
end

describe "Gori::Probe::Passive::SerializedObject (viewstate_mac_disabled)" do
  it "fires High on a MAC-less ViewState the parser reads whole" do
    with_store do |store|
      detail = probe_capture_flow(store, HTML_HEAD, body: page(b64(SerializedVectors::VIEWSTATE_CLASSIC)))
      dets = probe_check(Gori::Probe::Passive::SerializedObject.new, detail)
      hit = dets.find(&.code.==("viewstate_mac_disabled")).not_nil!
      hit.severity.should eq(Gori::Store::Severity::High)
      hit.evidence.should eq("__VIEWSTATE field")
      # The surface finding is still reported beside it, unchanged.
      dets.map(&.code).should contain("serialized_object")
    end
  end

  it "fires on realistic nested content" do
    Gori::Decoder::Serialized::DotnetViewState.mac(nested_state).should eq(Gori::Decoder::Serialized::DotnetViewState::Mac::Absent)
    mac_codes(page(b64(nested_state))).should eq(["viewstate_mac_disabled"])
  end

  it "reports once per page when the field repeats" do
    v = b64(SerializedVectors::VIEWSTATE_CLASSIC)
    mac_codes(page(v) + page(v) + page(v)).should eq(["viewstate_mac_disabled"])
  end

  it "parses only the first __VIEWSTATE of a page, whatever its verdict" do
    signed = b64(SerializedVectors::VIEWSTATE_CLASSIC + Bytes.new(32, 0x5a_u8))
    mac_codes(page(signed) + page(b64(SerializedVectors::VIEWSTATE_CLASSIC))).should be_empty
  end

  it "fires through Passive.analyze too" do
    with_store do |store|
      probe_codes_of(probe_analyze(store, resp_head: HTML_HEAD, body: page(b64(SerializedVectors::VIEWSTATE_CLASSIC))))
        .should contain("viewstate_mac_disabled")
    end
  end

  it "refuses a signed ViewState (a trailing MAC of any machineKey length)" do
    {16, 20, 32, 48, 64}.each do |n|
      mac_codes(page(b64(SerializedVectors::VIEWSTATE_CLASSIC + Bytes.new(n, 0x5a_u8)))).should be_empty
    end
  end

  it "refuses a trailing run of a length no MAC has" do
    {3, 21, 40, 65, 300}.each do |n|
      mac_codes(page(b64(SerializedVectors::VIEWSTATE_CLASSIC + Bytes.new(n, 0x5a_u8)))).should be_empty
    end
  end

  it "refuses a stream that does not parse whole (cut by a cap)" do
    doc = SerializedVectors::VIEWSTATE_CLASSIC
    {10, doc.size // 2, doc.size - 1}.each do |cut|
      mac_codes(page(b64(doc[0, cut]))).should be_empty
    end
    # The fixture every older spec uses: a pair whose second value never arrives.
    mac_codes(page("/wEPDwUKLTEyMzQ1Njc4ZGQ=")).should be_empty
  end

  it "refuses a page that splits its state over __VIEWSTATEFIELDCOUNT" do
    count = %(<input type="hidden" name="__VIEWSTATEFIELDCOUNT" value="2" />)
    mac_codes(page(b64(SerializedVectors::VIEWSTATE_CLASSIC), extra: count)).should be_empty
  end

  it "refuses a JSF javax.faces.ViewState, a different format" do
    mac_codes(page(b64(SerializedVectors::VIEWSTATE_CLASSIC), name: "javax.faces.ViewState")).should be_empty
  end

  it "refuses an encrypted ViewState and empty or trivial values" do
    mac_codes(page("AbCdEf0123456789+/xyz=")).should be_empty
    mac_codes(page("")).should be_empty
    mac_codes(page("/wE=")).should be_empty
    mac_codes(page("/wEPDwUK")).should be_empty
    mac_codes(page("/wEPDw!!notbase64!!")).should be_empty
  end

  it "does not parse a state past MAX_VIEWSTATE_B64 (a known miss, bounded cost)" do
    wide = Bytes[0xff, 0x01, 22] + e7(20_000) + Bytes.new(20_000, 100_u8)
    Gori::Decoder::Serialized::DotnetViewState.mac(wide).should eq(Gori::Decoder::Serialized::DotnetViewState::Mac::Absent)
    mac_codes(page(b64(wide))).should be_empty
  end

  # Review R1: three copies of a 16 KiB state that back-references one long indexed string. Only
  # the first is parsed, and that parse stops at its output budget.
  it "reads a page of back-referencing ViewStates quickly" do
    io = IO::Memory.new
    io.write(Bytes[0xff, 0x01, 22] + e7(6001))
    io.write(Bytes[30] + e7(4000) + Bytes.new(4000, 1_u8))
    6000.times { io.write(Bytes[31, 0]) }
    state = io.to_slice
    b64(state).bytesize.should be <= Gori::Probe::Passive::SerializedObject::MAX_VIEWSTATE_B64
    body = page(b64(state)) * 3
    body.bytesize.should be < Gori::Probe::Passive::Context::BODY_CAP
    with_store do |store|
      detail = probe_capture_flow(store, HTML_HEAD, body: body)
      rule = Gori::Probe::Passive::SerializedObject.new
      probe_check(rule, detail)
      elapsed = Time.measure { probe_check(rule, detail) }
      # A quiet machine is well under 20ms. A Windows runner measured ~40ms, and the
      # quadratic case this guards is seconds.
      elapsed.total_milliseconds.should be < 100.0
    end
  end

  it "reads a hostile ViewState at the size cap quickly" do
    # Deep nesting stops at MAX_DEPTH; a long run of nulls in an ArrayList charges MAX_ITEMS. Each
    # page fits the 64 KiB body prefix whole, so the value's closing quote is seen and it parses.
    deep = Bytes[0xff, 0x01] + Bytes.new(16_000, 15_u8)
    wide = Bytes[0xff, 0x01, 22] + e7(16_000) + Bytes.new(16_000, 100_u8)
    io = IO::Memory.new
    io.write(Bytes[0xff, 0x01, 22] + e7(1500))
    1500.times { io.write(Bytes[30, 8] + "abcdefgh".to_slice) }
    strings = io.to_slice
    # One indexed string of 4000 control bytes (each a 6-byte JSON escape), then two-byte
    # back-references to it up to the decoded cap: megabytes of rendering from 16 KiB.
    refs = IO::Memory.new
    refs.write(Bytes[0xff, 0x01, 22] + e7(6001))
    refs.write(Bytes[30] + e7(4000) + Bytes.new(4000, 1_u8))
    6000.times { refs.write(Bytes[31, 0]) }
    b64(refs.to_slice).bytesize.should be <= Gori::Probe::Passive::SerializedObject::MAX_VIEWSTATE_B64
    [deep, wide, strings, refs.to_slice].each do |state|
      body = page(b64(state))
      body.bytesize.should be < Gori::Probe::Passive::Context::BODY_CAP
      with_store do |store|
        detail = probe_capture_flow(store, HTML_HEAD, body: body)
        rule = Gori::Probe::Passive::SerializedObject.new
        probe_check(rule, detail)
        elapsed = Time.measure { probe_check(rule, detail) }
        # Same bound as the page above: the Windows runner measured one of these at 37ms.
        elapsed.total_milliseconds.should be < 100.0
      end
    end
  end

  it "reads a page of unclosed input tags in one pass" do
    with_store do |store|
      detail = probe_capture_flow(store, HTML_HEAD, body: "__VIEWSTATE" + %(<input"value=") * 5_000)
      Time.measure { probe_check(Gori::Probe::Passive::SerializedObject.new, detail) }.should be < 300.milliseconds
    end
  end

  # Every postback of a WebForms page carries its state, and MAC on with encryption off is the
  # framework's default.
  it "rates a posted ViewState by whether it is signed" do
    with_store do |store|
      sev = ->(state : Bytes, name : String) do
        probe_analyze(store, resp_head: HTML_HEAD, method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n",
          req_body: "#{name}=#{URI.encode_www_form(b64(state))}").find(&.code.==("serialized_object")).try(&.severity)
      end
      classic = SerializedVectors::VIEWSTATE_CLASSIC
      sev.call(classic + Bytes.new(32, 0x5a_u8), "__VIEWSTATE").should eq(Gori::Store::Severity::Low)
      sev.call(classic, "__VIEWSTATE").should eq(Gori::Store::Severity::Medium)
      sev.call(classic + Bytes.new(32, 0x5a_u8), "state").should eq(Gori::Store::Severity::Medium)
    end
  end

  it "reads a PHP value behind base64, and jakarta's ViewState field" do
    with_store do |store|
      found = ->(cookie : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", body: "ok", req_headers: "Cookie: prefs=#{cookie}\r\n")
          .select(&.code.==("serialized_object")).map(&.evidence)
      end
      object = Base64.strict_encode(%(O:4:"User":2:{s:8:"username";s:6:"wiener";s:5:"admin";b:0;}))
      found.call(object).should eq(["PHP serialized object in cookie 'prefs'"])
      found.call(URI.encode_www_form(object)).should eq(["PHP serialized object in cookie 'prefs'"])
      found.call(Base64.urlsafe_encode(%(a:1:{s:4:"lang";s:2:"en";}), padding: false)).should eq(["PHP serialized array in cookie 'prefs'"])
      found.call(Base64.strict_encode("O:4 is not one of them")).should be_empty
      found.call("TzoxMjM0NTY3ODkw").should be_empty
      probe_analyze_html(store, page("rO0ABXVyABNbTGphdmEubGFuZy5PYmplY3Q7", "jakarta.faces.ViewState"))
        .select(&.code.==("serialized_object")).map(&.evidence).should eq(["Java serialized object in jakarta.faces.ViewState field"])
    end
  end

  it "reads a quoted cookie, a pickle and a Marshal session" do
    with_store do |store|
      found = ->(cookie : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", body: "ok", req_headers: "Cookie: prefs=#{cookie}\r\n")
          .select(&.code.==("serialized_object")).map { |d| {d.evidence, d.severity} }
      end
      medium, low = Gori::Store::Severity::Medium, Gori::Store::Severity::Low
      found.call(%("rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcA==")).should eq([{"Java serialized object in cookie 'prefs'", medium}])
      pickle = Base64.strict_encode(Bytes[0x80, 4, 0x95, 21, 0, 0, 0, 0, 0, 0, 0] + "}\x94(\x8c\x05theme\x94\x8c\x04dark\x94u.".to_slice)
      found.call(%("#{pickle}")).should eq([{"Python pickle in cookie 'prefs'", medium}])
      found.call(URI.encode_www_form(pickle)).should eq([{"Python pickle in cookie 'prefs'", medium}])
      session = "BAh7CEkiD3Nlc3Npb25faWQGOgZFVG86HVJhY2s6OlNlc3Npb246OlNlc3Npb25J"
      found.call(session).should eq([{"Ruby Marshal object in cookie 'prefs'", medium}])
      found.call("#{session}--#{"9f" * 20}").should eq([{"Ruby Marshal object in cookie 'prefs'", low}])
      # The heads alone, a Marshal of a plain string, and a token that opens like a pickle.
      ["gASV", "BAh7", "BAhpAdI=", "gASVGwAAdjBkc2FmMjM0NTY3ODkw", "good-morning-everyone", "Basic abcdefgh12345678"]
        .each { |cookie| {cookie, found.call(cookie)}.should eq({cookie, [] of {String?, Gori::Store::Severity}}) }
    end
  end

  it "reads a Java stream in a JSON member and as a body of its own" do
    with_store do |store|
      found = ->(type : String, body : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", body: "ok", method: "POST", req_headers: "Content-Type: #{type}\r\n", req_body: body)
          .select(&.code.==("serialized_object")).map(&.evidence)
      end
      found.call("application/json", %({"id":1,"state" : "rO0ABXNyABFqYXZh"})).should eq(["Java serialized object in JSON member 'state'"])
      found.call("application/json", %({"note":"starts with rO0AB"})).should be_empty
      found.call("application/x-java-serialized-object", String.new(Bytes[0xac, 0xed, 0, 5, 0x73, 0x72])).should eq(["Java serialized object in the request body"])
      found.call("application/octet-stream", String.new(Bytes[0xac, 0xed, 0])).should be_empty
    end
  end

  it "reads every format in the JSON and the multipart form of a request" do
    with_store do |store|
      php = %(O:4:"User":1:{s:2:"id";i:7;})
      found = ->(type : String, body : String) do
        detail = probe_capture_flow(store, HTML_HEAD, body: "<html></html>", method: "POST", req_headers: "Content-Type: #{type}\r\n", req_body: body)
        probe_check(Gori::Probe::Passive::SerializedObject.new, detail).map { |d| {d.severity.label, d.evidence} }
      end
      { {php, "PHP serialized object"}, {Base64.strict_encode(php), "PHP serialized object"}, {"AAEAAAD/////AQAAAAAAAAAMAgAAAA==", ".NET BinaryFormatter object"},
       {"gASVJgAAAAAAAAB9lCiMAmlklEsHjARyb2xllIwFYWRtaW6UdS4=", "Python pickle"}, {"rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcA==", "Java serialized object"} }.each do |(value, format)|
        found.call("application/json", {"data" => value}.to_json).should eq([{"medium", "#{format} in JSON member 'data'"}])
      end
      found.call("multipart/form-data; boundary=x", "--x\r\nContent-Disposition: form-data; name=\"data\"\r\n\r\n#{php}\r\n--x--\r\n")
        .should eq([{"medium", "PHP serialized object in parameter 'data'"}])
      [%({"data":"Tzo"}), %({"note":"a:1 is not one"}), %({"data":"gASM"})].each { |body| {body, found.call("application/json", body)}.should eq({body, [] of {String, String}}) }
    end
  end

  it "finds an object in JSON that is cut off, and one behind many other members" do
    with_store do |store|
      found = ->(json : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", body: "{}",
          method: "POST", req_headers: "Content-Type: application/json\r\n", req_body: json).select(&.code.==("serialized_object")).map(&.evidence)
      }
      name = ["Java serialized object in JSON member 'state'"]
      found.call(%({"state":"rO0ABXNy#{"A" * 90_000}"})).should eq(name)
      found.call("{" + (1..80).map { |i| %("m#{i}":"BAh") }.join(',') + %(,"state":"rO0ABXNyAAAA"})).should eq(name)
    end
  end

  it "rates what is posted back behind its signature Low" do
    with_store do |store|
      low, medium = Gori::Store::Severity::Low, Gori::Store::Severity::Medium
      found = ->(type : String, body : String) {
        probe_analyze(store, resp_head: HTML_HEAD, method: "POST", req_headers: "Content-Type: #{type}\r\n", req_body: body)
          .select(&.code.==("serialized_object")).map { |d| {d.evidence, d.severity} }
      }
      form = "application/x-www-form-urlencoded"
      # A version, a count and the hashes of what the page accepts, then the MAC.
      validation = Bytes[0xff, 0x01, 0x1d, 0x00, 2] + Bytes.new(32, 0x41_u8)
      name = "ASP.NET ViewState (unencrypted) in parameter '__EVENTVALIDATION'"
      found.call(form, "__EVENTVALIDATION=#{URI.encode_www_form(b64(validation + Bytes.new(32, 0x5a_u8)))}").should eq([{name, low}])
      found.call(form, "__EVENTVALIDATION=#{URI.encode_www_form(b64(validation))}").should eq([{name, medium}])
      session = "BAh7CEkiD3Nlc3Npb25faWQGOgZFVG86HVJhY2s6OlNlc3Npb246OlNlc3Npb25J"
      name = "Ruby Marshal object in JSON member 'data'"
      found.call("application/json", %({"data":"#{session}--#{"9f" * 20}"})).should eq([{name, low}])
      found.call("application/json", %({"data":"#{session}"})).should eq([{name, medium}])
    end
  end

  it "opens the compressed state of a JSF page" do
    with_store do |store|
      zip = ->(data : Bytes) {
        io = IO::Memory.new
        Compress::Gzip::Writer.open(io) { |gz| gz.header.modification_time = Time.unix(0); gz.write(data) }
        bytes = io.to_slice.dup
        bytes[4, 4].fill(0_u8) # no time, as Java writes it
        bytes[8], bytes[9] = 0_u8, 0_u8
        b64(bytes)
      }
      state = zip.call(Bytes[0xac, 0xed, 0x00, 0x05] + ("ur..[Ljava.lang.Object;" * 20).to_slice)
      found = ->(body : String) {
        probe_analyze(store, resp_head: HTML_HEAD, method: "POST", body: "", req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: body)
          .select(&.code.==("serialized_object")).map(&.evidence)
      }
      found.call("f=1&javax.faces.ViewState=#{URI.encode_www_form(state)}").should eq(["Java serialized object in parameter 'javax.faces.ViewState'"])
      found.call("javax.faces.ViewState=#{URI.encode_www_form(zip.call((%({"a":1}) * 20).to_slice))}").should be_empty
      found.call("javax.faces.ViewState=H4sIAAAAAAAAAAAAAAAA").should be_empty
      found.call("data=#{URI.encode_www_form(state)}").should be_empty
      detail = probe_capture_flow(store, HTML_HEAD, body: page(state, name: "javax.faces.ViewState"))
      probe_check(Gori::Probe::Passive::SerializedObject.new, detail).map(&.evidence).should eq(["Java serialized object in javax.faces.ViewState field"])
      many = "javax.faces.ViewState=H4sIAAAAAAAAAAAAAAAA&" * 5_000
      Time.measure { found.call(many) }.should be < 400.milliseconds
    end
  end
end
