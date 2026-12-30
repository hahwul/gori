require "../../spec_helper"
require "../../support/probe_harness"
require "compress/gzip"

# --- file-local harness (mirrors spec/probe_spec.cr) -----------------------------------
# Insert a flow + response and return its full FlowDetail (what the analyzer feeds Passive).
# Run passive analysis on one flow and return the detections (ungrouped).
private def analyze(store, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(probe_capture_flow(store, **kw))
end

private def codes_of(dets : Array(Gori::Probe::Detection)) : Array(String)
  dets.map(&.code)
end

# Build a FlowDetail directly (no store) so a request head / body can carry RAW,
# possibly non-UTF-8 bytes — the byte-safety path the store round-trip would obscure.
# Only `request_head` (and optionally `request_body`) carry the adversarial bytes; the
# row target stays clean ASCII (req.target is parsed from the head, not the row).
private def raw_detail(req_head : Bytes, *, req_body : Bytes? = nil,
                       content_type : String? = nil) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", "GET", "acme.test", 443, "/", 200,
    0_i64, Gori::Store::FlowState::Complete, nil, nil, content_type)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", req_head, req_body, nil, nil)
end

# A JS response body wrapped so the whole body is treated as one client script.
private def js_dets(store, code : String) : Array(Gori::Probe::Detection)
  analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
    content_type: "application/javascript", body: code)
end

private def proto_sink_count(dets : Array(Gori::Probe::Detection)) : Int32
  dets.count(&.code.==("prototype_pollution"))
end

describe Gori::Probe::Passive::PrototypePollution do
  # ---------------------------------------------------------------------------------------
  # CLIENT SINK path (scans Context#client_scripts_nocomment): one Low per SINK_PATTERNS label
  # ---------------------------------------------------------------------------------------
  describe "client-script sinks" do
    it "flags obj.__proto__ = ... as a Low '__proto__ assignment'" do
      with_store do |store|
        dets = js_dets(store, "obj.__proto__ = payload;")
        proto_sink_count(dets).should eq(1)
        hit = dets.find(&.code.==("prototype_pollution")).not_nil!
        hit.severity.should eq(Gori::Store::Severity::Low)
        hit.evidence.should eq("__proto__ assignment")
        hit.category.should eq("client")
      end
    end

    it %(flags x["__proto__"] = ... as a Low '__proto__ key assignment') do
      with_store do |store|
        dets = js_dets(store, %(x["__proto__"] = payload;))
        proto_sink_count(dets).should eq(1)
        dets.find(&.code.==("prototype_pollution")).not_nil!.evidence
          .should eq("__proto__ key assignment")
      end
    end

    it "matches single- and back-quoted __proto__ key forms too" do
      with_store do |store|
        js_dets(store, %(x['__proto__'] = v;)).find(&.code.==("prototype_pollution"))
          .not_nil!.evidence.should eq("__proto__ key assignment")
        js_dets(store, %(x[`__proto__`] = v;)).find(&.code.==("prototype_pollution"))
          .not_nil!.evidence.should eq("__proto__ key assignment")
      end
    end

    it "flags constructor.prototype[k] as a Low 'constructor.prototype[] write'" do
      with_store do |store|
        dets = js_dets(store, "foo.constructor.prototype[k] = 1;")
        proto_sink_count(dets).should eq(1)
        dets.find(&.code.==("prototype_pollution")).not_nil!.evidence
          .should eq("constructor.prototype[] write")
      end
    end

    it "flags Object.prototype[k] as a Low 'Object.prototype[] write'" do
      with_store do |store|
        dets = js_dets(store, "Object.prototype[key] = value;")
        proto_sink_count(dets).should eq(1)
        dets.find(&.code.==("prototype_pollution")).not_nil!.evidence
          .should eq("Object.prototype[] write")
      end
    end

    it "flags $.extend(true, a, b) as a Low '$.extend(true) deep merge'" do
      with_store do |store|
        dets = js_dets(store, "$.extend(true, target, source);")
        proto_sink_count(dets).should eq(1)
        dets.find(&.code.==("prototype_pollution")).not_nil!.evidence
          .should eq("$.extend(true) deep merge")
      end
    end

    it "does NOT flag a shallow $.extend(a, b) (no leading true)" do
      with_store do |store|
        proto_sink_count(js_dets(store, "$.extend(target, source);")).should eq(0)
      end
    end

    it "flags lodash _.merge(a, b) as a Low 'lodash deep merge/set'" do
      with_store do |store|
        dets = js_dets(store, "_.merge(dst, src);")
        proto_sink_count(dets).should eq(1)
        dets.find(&.code.==("prototype_pollution")).not_nil!.evidence
          .should eq("lodash deep merge/set")
      end
    end

    it "matches the other lodash pollution-prone APIs (mergeWith/defaultsDeep/set/setWith)" do
      with_store do |store|
        %w[mergeWith defaultsDeep set setWith].each do |fn|
          js_dets(store, "_.#{fn}(a, b, c);").find(&.code.==("prototype_pollution"))
            .not_nil!.evidence.should eq("lodash deep merge/set")
        end
      end
    end

    it "takes a call with one argument for another object's" do
      with_store do |store|
        ["_.set(!0)", "_.set(e=>e+1)", "_.merge(r)", "_.set(new Map(a, b))", "_.merge(f(a, b))"]
          .each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 0}) }
        ["_.merge(...args)", "_.merge({}, defaults, user)", "_.defaultsDeep(a, f(b))", "_.set(o, k, v)", "_.merge(cfg)(user)", "_.set(k, v)(o)"]
          .each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 1}) }
        slow = "_.merge(" + "a(b)" * 16_000
        Time.measure { js_dets(store, slow) }.should be < 250.milliseconds
      end
    end

    it "emits ONE detection per label when every shape appears in one script" do
      with_store do |store|
        body = <<-JS
          obj.__proto__ = a;
          x["__proto__"] = b;
          foo.constructor.prototype[k] = 1;
          Object.prototype[k] = 2;
          $.extend(true, t, s);
          _.merge(d, e);
          JS
        dets = js_dets(store, body)
        proto_sink_count(dets).should eq(6)
        labels = dets.select(&.code.==("prototype_pollution")).map(&.evidence)
        labels.should contain("__proto__ assignment")
        labels.should contain("__proto__ key assignment")
        labels.should contain("constructor.prototype[] write")
        labels.should contain("Object.prototype[] write")
        labels.should contain("$.extend(true) deep merge")
        labels.should contain("lodash deep merge/set")
        labels.uniq.size.should eq(6) # no duplicate label (dedup on the seen-set)
      end
    end

    it "de-dups a label seen across multiple inline scripts (HTML with two <script>s)" do
      with_store do |store|
        html = "<html><script>obj.__proto__ = a;</script>" \
               "<script>other.__proto__ = b;</script></html>"
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          content_type: "text/html", body: html)
        proto_sink_count(dets).should eq(1) # same label collapses to one
      end
    end

    it "keeps the string-key form visible (it is NOT stripped like a comment)" do
      with_store do |store|
        # strip_comments blanks comments but KEEPS string-literal contents, so a "__proto__"
        # written as a bracket-string key still matches.
        proto_sink_count(js_dets(store, %(payload["__proto__"] = 1;))).should eq(1)
      end
    end

    it "matches a sink on a non-ASCII (CJK) receiver identifier" do
      with_store do |store|
        proto_sink_count(js_dets(store, "안녕.__proto__ = 世界;")).should eq(1)
      end
    end

    # -- comment / negative-lookahead false-positive guards --------------------------------
    it "does NOT flag a __proto__ assignment that lives inside a // line comment" do
      with_store do |store|
        proto_sink_count(js_dets(store, "// obj.__proto__ = evil;\nvar ok = 1;")).should eq(0)
      end
    end

    it "does NOT flag a __proto__ assignment inside a /* block */ comment" do
      with_store do |store|
        proto_sink_count(js_dets(store, "/* Object.prototype[x] = 1; $.extend(true,a,b) */")).should eq(0)
      end
    end

    it "does NOT match a comparison (negative lookahead on '='): obj.__proto__ == poison" do
      with_store do |store|
        # The `==` is exactly what `=(?!=)` rejects — a comparison is not an assignment.
        proto_sink_count(js_dets(store, "if (obj.__proto__ == poison) alert(1);")).should eq(0)
      end
    end

    it "does NOT match the literal 'x == obj.__proto__' read (no '=' follows __proto__)" do
      with_store do |store|
        proto_sink_count(js_dets(store, "var y = x == obj.__proto__;")).should eq(0)
      end
    end

    it "does NOT match a strict-equality bracket read x[\"__proto__\"] === y" do
      with_store do |store|
        code = %(if (x["__proto__"] === y) { z(); })
        proto_sink_count(js_dets(store, code)).should eq(0)
      end
    end

    # Every bundle that compiles classes carries one of these.
    it "does NOT flag the class-inheritance helper of Babel and TypeScript" do
      with_store do |store|
        babel6 = <<-JS
          function _inherits(subClass, superClass) {
            if (typeof superClass !== "function" && superClass !== null) {
              throw new TypeError("Super expression must either be null or a function, not " + typeof superClass);
            }
            subClass.prototype = Object.create(superClass && superClass.prototype, {
              constructor: { value: subClass, enumerable: false, writable: true, configurable: true }
            });
            if (superClass) Object.setPrototypeOf ? Object.setPrototypeOf(subClass, superClass) : subClass.__proto__ = superClass;
          }
          JS
        {
          "var e = Object.setPrototypeOf || ({ __proto__: [] } instanceof Array && function (d, b) { d.__proto__ = b; }) || f;",
          "function _s(o, p) { _s = Object.setPrototypeOf || function _s(o, p) { o.__proto__ = p; return o; }; return _s(o, p); }",
          "function r(t,e){return(r=Object.setPrototypeOf||function(t,e){return t.__proto__=e,t})(t,e)}",
          "const s=(t,e)=>(t.__proto__=e,t);",
          "function _l(sub, sup) { sub.prototype = Object.create(sup.prototype); sub.prototype.constructor = sub; sub.__proto__ = sup; }",
          babel6,
        }.each do |code|
          proto_sink_count(js_dets(store, code)).should eq(0), code
        end
      end
    end

    it "still flags a __proto__ write the helper's shape does not explain" do
      with_store do |store|
        helper = "function (d, b) { d.__proto__ = b; }"
        {
          "x = #{helper}; obj.__proto__ = payload;",
          "function (d, b) { d.__proto__ = b.proto; }",
          "function (d, b) { d.__proto__ = JSON.parse(b); }",
          "function (d, b) { d[b.key].__proto__ = b; }",
          "function (k, v) { target.__proto__ = v; }",
          "function (d, b) { this.d.__proto__ = b; }",
          "function (d) { d.__proto__ = b; }",
          "x = #{helper};" * 65,
        }.each do |code|
          proto_sink_count(js_dets(store, code)).should eq(1), code[0, 80]
        end
      end
    end

    it "does NOT flag lodash set with a literal path, and flags one built from a value" do
      with_store do |store|
        [%(_.set(state, "user.name", v);), %(_.set(this.cfg, 'a', JSON.parse(x));), "_.setWith(o, `a.b`, v, Object);",
         %(_.set({}, "a[0].b", v);)].each do |code|
          proto_sink_count(js_dets(store, code)).should eq(0), code
        end
        [%(_.set(o, "a." + key, v);), "_.set(o, `a.${key}`, v);", %(_.set(o, ["a", key], v);), "_.set(o, path, v);",
         %(_.set(o, "a.b", v); _.set(o, path, v);), %(_.merge(o, "a", v);)].each do |code|
          proto_sink_count(js_dets(store, code)).should eq(1), code
        end
      end
    end

    it "produces no sink detection for an empty or sink-free script" do
      with_store do |store|
        proto_sink_count(js_dets(store, "")).should eq(0)
        proto_sink_count(js_dets(store, "const a = 1; function f(){ return a + 2; }")).should eq(0)
      end
    end

    it "does not run the client path for a non-document (no HTML/JS content-type)" do
      with_store do |store|
        # content_type nil → client_scripts empty → sink path never engages.
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          content_type: nil, body: "obj.__proto__ = evil;")
        proto_sink_count(dets).should eq(0)
      end
    end
  end

  # ---------------------------------------------------------------------------------------
  # REQUEST path (pure string work): prototype_pollution_param, Low
  # ---------------------------------------------------------------------------------------
  describe "request parameter surface" do
    it "flags a __proto__ key in the request TARGET (Low)" do
      with_store do |store|
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          target: "/api?__proto__[x]=1", content_type: nil)
        hit = dets.find(&.code.==("prototype_pollution_param")).not_nil!
        hit.severity.should eq(Gori::Store::Severity::Low)
        hit.evidence.should eq("__proto__/constructor.prototype in request")
        hit.category.should eq("client")
      end
    end

    it "flags a constructor[prototype] target, and not the two words apart" do
      with_store do |store|
        both = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          target: "/api?constructor[prototype][x]=1", content_type: nil)
        codes_of(both).should contain("prototype_pollution_param")

        # Two words of an ordinary query are not a path through the object.
        split = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          target: "/api?constructor=1&role=prototype", content_type: nil)
        codes_of(split).should_not contain("prototype_pollution_param")

        # Inside another parameter, encoded, dotted, or as JSON.
        {
          "/api?user[constructor][prototype][isAdmin]=1",
          "/api?user%5Bconstructor%5D%5Bprototype%5D%5BisAdmin%5D=1",
          "/api?constructor%2Eprototype%2Ex=1",
          "/api?filter=%7B%22constructor%22%3A%7B%22prototype%22%3A%7B%22x%22%3A1%7D%7D%7D",
        }.each do |target|
          found = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", target: target, content_type: nil)
          codes_of(found).should contain("prototype_pollution_param"), target
        end
      end
    end

    it "does NOT flag a target carrying only ONE of constructor / prototype" do
      with_store do |store|
        only_c = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          target: "/api?constructor[x]=1", content_type: nil)
        codes_of(only_c).should_not contain("prototype_pollution_param")
        only_p = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          target: "/api?prototype[x]=1", content_type: nil)
        codes_of(only_p).should_not contain("prototype_pollution_param")
      end
    end

    it "does NOT flag a benign target with no prototype key" do
      with_store do |store|
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n",
          target: "/api?user=alice&page=2", content_type: nil)
        codes_of(dets).should_not contain("prototype_pollution_param")
      end
    end

    it "flags a __proto__ key in a urlencoded request BODY (REQ_BODY_PROTO)" do
      with_store do |store|
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n",
          req_body: "a[__proto__][b]=1&x=2")
        codes_of(dets).should contain("prototype_pollution_param")
      end
    end

    it "flags a __proto__ key in a JSON request BODY" do
      with_store do |store|
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_headers: "Content-Type: application/json\r\n",
          req_body: %({"__proto__":{"polluted":true}}))
        codes_of(dets).should contain("prototype_pollution_param")
      end
    end

    it "still sees a GZIPPED request body (the raw-bytes prefilter must not gate it out)" do
      with_store do |store|
        # `check_request` prefilters the RAW body for `__proto__`/`constructor` before letting
        # Context materialise the decoded text. Those literals are NOT in the compressed bytes,
        # so a body declaring a Content-Encoding has to skip the prefilter and decode — otherwise
        # this rule would go silently blind on every compressed upload.
        plain = %({"__proto__":{"polluted":true}})
        gz = IO::Memory.new
        Compress::Gzip::Writer.open(gz, &.print(plain))
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_headers: "Content-Type: application/json\r\nContent-Encoding: gzip\r\n",
          req_body: String.new(gz.to_slice))
        codes_of(dets).should contain("prototype_pollution_param")
      end
    end

    it "does not flag an ordinary JSON body (the prefilter's common case)" do
      with_store do |store|
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_headers: "Content-Type: application/json\r\n",
          req_body: %({"filters":{"status":"active"},"items":[1,2,3]}))
        codes_of(dets).should_not contain("prototype_pollution_param")
      end
    end

    it "flags URL-encoded constructor%5Bprototype%5D in the body (case-insensitive, %5B/[ alt)" do
      with_store do |store|
        upper = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_body: "constructor%5Bprototype%5D%5Bx%5D=1")
        codes_of(upper).should contain("prototype_pollution_param")

        # lowercase %5b + mixed case constructor/prototype — the /i flag covers it.
        lower = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_body: "CONSTRUCTOR%5bPROTOTYPE%5d=1")
        codes_of(lower).should contain("prototype_pollution_param")

        # the open-bracket alternation also matches a raw '[' form in the body.
        bracket = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_body: "constructor[prototype][x]=1")
        codes_of(bracket).should contain("prototype_pollution_param")
      end
    end

    it "honours the bounded proximity cap between constructor%5B and prototype (12 chars)" do
      with_store do |store|
        # `constructor(?:\[|%5B).{0,12}prototype` — exactly 12 filler chars still matches...
        gap12 = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_body: "constructor%5B" + ("a" * 12) + "prototype=1")
        codes_of(gap12).should contain("prototype_pollution_param")
        # ...but a 13-char gap exceeds the cap and does not match this alternation.
        gap13 = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_body: "constructor%5B" + ("a" * 13) + "prototype=1")
        codes_of(gap13).should_not contain("prototype_pollution_param")
      end
    end

    it "does NOT flag a benign request body without a prototype key" do
      with_store do |store|
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/submit", content_type: nil,
          req_body: %({"name":"alice","role":"admin"}))
        codes_of(dets).should_not contain("prototype_pollution_param")
      end
    end

    it "emits at most one request-parameter detection even when target AND body both carry it" do
      with_store do |store|
        dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          target: "/api?__proto__[x]=1", content_type: nil,
          req_body: %({"__proto__":{}}))
        dets.count(&.code.==("prototype_pollution_param")).should eq(1)
      end
    end
  end

  # ---------------------------------------------------------------------------------------
  # BYTE-SAFETY (item 8): non-UTF-8 target uses includes? (no PCRE); body is scrubbed then regex
  # ---------------------------------------------------------------------------------------
  describe "byte-safety on adversarial input" do
    it "scans a non-UTF-8 request TARGET with includes? without raising (and still detects)" do
      with_store do |_|
        head = IO::Memory.new
        head << "GET /api?"
        head.write(Bytes[0xff, 0xfe, 0x80]) # invalid UTF-8, kept away from the token
        head << "&__proto__[x]=1 HTTP/1.1\r\nHost: h\r\n\r\n"
        dets = Gori::Probe::Passive.analyze(raw_detail(head.to_slice))
        codes_of(dets).should contain("prototype_pollution_param")
      end
    end

    it "does not raise or flag on a non-UTF-8 target that carries no prototype key" do
      with_store do |_|
        head = IO::Memory.new
        head << "GET /api?q="
        head.write(Bytes[0xc0, 0xc1, 0xff]) # invalid UTF-8, no proto substring
        head << " HTTP/1.1\r\nHost: h\r\n\r\n"
        dets = Gori::Probe::Passive.analyze(raw_detail(head.to_slice))
        codes_of(dets).should_not contain("prototype_pollution_param")
      end
    end

    it "regex-scans a request BODY holding invalid UTF-8 safely (scrubbed first, then matched)" do
      with_store do |_|
        req_head = "POST /submit HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
        # invalid bytes precede the token but stay separated so the scrub cannot break adjacency.
        body = IO::Memory.new
        body << "junk="
        body.write(Bytes[0xff, 0xfe])
        body << "&a[__proto__][b]=1"
        dets = Gori::Probe::Passive.analyze(raw_detail(req_head, req_body: body.to_slice))
        codes_of(dets).should contain("prototype_pollution_param")
      end
    end

    it "completes quickly on a large adversarial 'constructor' body with no bracket (no ReDoS)" do
      with_store do |store|
        # `constructor(?:\[|%5B)…` never engages without a following bracket; the other
        # alternations are anchor-free but linear. A big repeat must finish fast and not match.
        blob = "constructor" * 20_000
        elapsed = Time.measure do
          dets = analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
            target: "/submit", content_type: nil, req_body: blob)
          codes_of(dets).should_not contain("prototype_pollution_param")
        end
        elapsed.total_seconds.should be < 2.0
      end
    end
  end

  it "flags a nested constructor.prototype object in a JSON body" do
    with_store do |store|
      sent = ->(body : String) do
        codes_of(analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST",
          req_headers: "Content-Type: application/json\r\n", req_body: body))
      end
      sent.call(%({"constructor": {"prototype": {"isAdmin": true}}})).should contain("prototype_pollution_param")
      sent.call(%({"constructor": {"name": "prototype"}})).should_not contain("prototype_pollution_param")
    end
  end

  it "stays silent when an object is only linked to a prototype the code names" do
    with_store do |store|
      {
        "t.mark=function(t){return Object.setPrototypeOf?Object.setPrototypeOf(t,w):(t.__proto__=w,s(t,f)),t};",
        "const p = new.target.prototype;if (Object.setPrototypeOf) {Object.setPrototypeOf(this, p);} else {this.__proto__ = p;}",
        "(e=new Uint8Array(t)).__proto__=c.prototype;",
        "(s=c).prototype=Object.create(u.prototype),s.prototype.constructor=s,s.__proto__=u;",
        "var a={a:!0},b={};try{return b.__proto__=a,b.a}catch(c){}",
        "var t=Object.create(null);t.__proto__=!1;",
        "x.__proto__ = null;",
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(0), code }
      {"x.__proto__ = a.prototype.b;", "x.__proto__ = nullable;", "x.__proto__ = {k: v};"}.each do |code|
        proto_sink_count(js_dets(store, code)).should eq(1), code
      end
    end
  end

  it "flags a write through __proto__, but not a method added to it" do
    with_store do |store|
      {"o.__proto__[k]=v;", %(o["__proto__"][a[0]]=v;)}.each do |code|
        js_dets(store, code).select(&.code.==("prototype_pollution")).map(&.evidence).should eq(["write through __proto__"]), code
      end
      {"[].__proto__.at=function(i){return this[i]};", "a.__proto__.f=(x)=>x;", "if(o.__proto__.x==1){}", "n(o.__proto__.constructor=c);"}.each do |code|
        proto_sink_count(js_dets(store, code)).should eq(0), code
      end
    end
  end

  it "does not take a minifier's own `_` for lodash" do
    with_store do |store|
      {
        "function H(e,r){_.set(e,r,!1)}var _=new M;",
        "const _=new Map;_.set(l,p);",
        "this.#_.set(t,i);",
        "_=new URLSearchParams;_.set(k,t);",
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(0), code }
      {
        "_.merge(cfg,JSON.parse(location.hash.slice(1)));",
        "const _=require('lodash');_.set(o,p,v);",
        "var _=n(96486);_.defaultsDeep(a,b);",
        "window._.merge(a,b);",
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(1), code }
    end
  end

  it "reads Object.prototype[…] to its own bracket, and nothing inside a string" do
    with_store do |store|
      proto_sink_count(js_dets(store, "r=r[e]&&r[e]!==Object.prototype[e]?r[e]:r[e]={};")).should eq(0)
      proto_sink_count(js_dets(store, "Object.prototype[a[0]]=v;")).should eq(1)
      proto_sink_count(js_dets(store, %(var post={"body":"obj.__proto__ = x; $.extend(true, a, b)"};))).should eq(0)
      proto_sink_count(js_dets(store, %(var post="obj.__proto__ = x";obj.__proto__ = y;))).should eq(1)
    end
  end

  it "tells lodash from a minifier's own _ by the assignment in scope" do
    with_store do |store|
      {
        %q(var _=(typeof window!=="undefined"?window["_"]:null);_.merge(cfg,q);),
        %q(var _=typeof window!=="undefined"?window._:require("lodash");_.merge(cfg,q);),
        %q(const _=(await import("lodash")).default;_.merge(cfg,q);),
        %q(var _=root._;_.defaultsDeep(cfg,q);),
        %q(function z(e){for(var _=0;_<e;_++)g(_)}_.merge(cfg,q);),
        %q(function z(){_=new Map}_.set(cfg,path,q);),
        "_\n  .merge(cfg,q);",
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(1), code }
      {
        %q(_=new Map;_.set(a,b,c);),
        %q(var _={};if(a){_.merge(a,b)}),
        %q(var _=e.headers;_.set(k,v);),
        %q(var _=e.headers;_.set(f(a,b),g(c,d));),
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(0), code }
    end
  end

  it "reads a write through __proto__ only when its key can be chosen" do
    with_store do |store|
      proto_sink_count(js_dets(store, "o.__proto__[k]=v;")).should eq(1)
      proto_sink_count(js_dets(store, "o.__proto__.ready=v;")).should eq(0)
      proto_sink_count(js_dets(store, %(o.__proto__["ready"]=v;))).should eq(0)
    end
  end

  it "follows a minifier's own _ to calls far behind it" do
    with_store do |store|
      # jQuery 3.7.1 declares its data store once and writes to it 40 KB on, fourteen times.
      body = "var _=new B,z=new B;" + "function p(e){return e+1}" * 1800
      proto_sink_count(js_dets(store, body + "function He(e,r){_.set(e,r,!1)}" * 14)).should eq(0)
      proto_sink_count(js_dets(store, "function He(e,r){_.set(e,r,!1)}" * 14 + body)).should eq(0)
      # A scope of its own says nothing about the `_` around it, however near.
      proto_sink_count(js_dets(store, "function z(){var _=new B;_.set(a,b,c)}" * 20 + "_.merge(cfg,q);")).should eq(1)
      proto_sink_count(js_dets(store, "var _=n(96486);function z(){var _=new B;_.set(a,b,c)}_.set(cfg,path,q);")).should eq(1)
    end
  end

  it "takes a parameter called _ for what the caller gives" do
    with_store do |store|
      own = "var _=function(e){return e};"
      proto_sink_count(js_dets(store, own + %(define(["lodash"],function(_){_.merge({},JSON.parse(q))});))).should eq(1)
      proto_sink_count(js_dets(store, "const f=(e,_=!1)=>e;_.merge(cfg,q);")).should eq(1)
      proto_sink_count(js_dets(store, own + "_.merge(cfg,q);")).should eq(0)
      proto_sink_count(js_dets(store, "var _=new Box;if(_){_.merge(cfg,q)}")).should eq(0)
      code = ",_=1)=>" * 36_000 + ";_.merge(a,b);"
      Time.measure { js_dets(store, code) }.should be < 1.second
    end
  end

  it "stays linear on a script of open blocks and lodash calls" do
    with_store do |store|
      code = "_=new M;" + "{" * 60_000 + "_.set(a,b,c);" * 8_000
      Time.measure { proto_sink_count(js_dets(store, code)).should eq(0) }.should be < 2.seconds
    end
  end

  it "takes a guarded link, a built-in and an object with its own __proto__ for a link" do
    with_store do |store|
      {
        "return e&&(t.__proto__=e),t.prototype=Object.create(e&&e.prototype),t;",
        "if(e)t.__proto__=e;",
        "if(hasProto){value.__proto__=arrayMethods}else{copy(value)}",
        "a.__proto__=Uint8Array;",
        "a.__proto__={__proto__:u,f:1};",
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(0), code }
      {
        "if(e)t.__proto__=e.data;",
        "e&&(t.__proto__=f);",
        "if(k.ok)t.__proto__=v;",
        "a.__proto__=Uint8Arrays;",
        "a.__proto__={k:1,__proto__:u};",
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(1), code }
    end
  end

  it "takes the shims that step around an inherited setter for links" do
    with_store do |store|
      {
        # es5-shim's `defineProperty`, JSON 3's `hasOwnProperty`, `set-prototype-of`, and Swiper's array.
        "(a=t.__proto__,t.__proto__=e,delete t[s],t[s]=c.value,t.__proto__=a)",
        "h=function(t){var e=this.__proto__,n=t in(this.__proto__=null,this);return this.__proto__=e,n}",
        "return n.__proto__={toString:1},n",
        "return(t=[]).__proto__=n,Object.getPrototypeOf(t)===n",
        "r=function(e,t){return s(e,t).__proto__=t,e}",
        "return(t.__proto__=n,Object.getPrototypeOf(t)===n)?{level:2}:((t={}).__proto__=n,Object.getPrototypeOf(t)===n&&{level:1})",
        %q(Object.defineProperty(e,"__proto__",{get:()=>t,set(e){t.__proto__=e}})),
        %q(Object.defineProperty(e,"__proto__",{get:function(){return t},set:function(e){t.__proto__=e}})),
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(0), code }
      {
        "a=t.__proto__,u.__proto__=q.data",
        "a=t.__proto__,u.__proto__=a",
        "var b=a;a=t.__proto__;t.__proto__=c;x.__proto__=a",
        "r=function(e,t){return s(e,t).__proto__=q,e}",
        "n.__proto__={toString:v}",
        "t.__proto__=n,Object.keys(t)",
        "t.__proto__=n,Object.getPrototypeOf(z)",
        "a.set(function(e){t.__proto__=e.data})",
      }.each { |code| proto_sink_count(js_dets(store, code)).should eq(1), code }
    end
  end

  describe "inheritance, however it is spelled" do
    it "knows Terser's, regenerator's and core-js's links, and the one beside a prototype" do
      with_store do |store|
        {
          "function i(t,e){t.prototype=Object.create(e.prototype),(t.prototype.constructor=t).__proto__=e}",
          "F.__proto__=C;F.prototype=C.prototype;",
          %q(e.mark=function(e){return Object.setPrototypeOf?Object.setPrototypeOf(e,h):(e.__proto__=h,s(e,t,"GeneratorFunction")),e}),
          "var a=x.y;o?e.__proto__=r:n(e,r);",
          "var x=function(a,b){x=function(a,b){a['__proto__']=b};return x(a,b)};",
          "Array.isArray(e)?(z?(t=me,e.__proto__=t):function(e,t,n){for(var r=0;r<n.length;r++){}}(e,me,ye),this.o(e)):this.walk(e)",
          "t=t||[],t.__proto__=$.fn,t.selector=n||'';", "t.__proto__=window.jQuery.fn;", "t.__proto__=angular.element.fn;",
          "Re.__proto__=new M(Re);", "c['__proto__']=f['bind'](f),c['toString']=g['toString']['bind'](g);",
          "(RegExp=function(t,p){return new e(t,p)}).prototype=e.prototype,RegExp.__proto__=e;",
        }.each { |code| proto_sink_count(js_dets(store, code)).should eq(0), code }
        {
          "F.__proto__=C;G.prototype=C.prototype;",
          "var a=x.y;o?e.__proto__=r:n(q,r);",
          "cfg['__proto__']=input;",
          "a?(t=b,o.__proto__=t):0;",
          "a?(t=b,o.__proto__=c):function(){}();",
          "o.__proto__=newest;", "o.__proto__=f.bindings;", "o.__proto__=options.fn;", "a.prototype=b,o.__proto__=c;",
        }.each { |code| proto_sink_count(js_dets(store, code)).should eq(1), code }
      end
    end

    it "knows an object that is linked and given back, and a link that asks first whether there are any" do
      with_store do |store|
        {
          "x=function(){return n.__proto__=e,n};", "function f(){return n.__proto__=e,n}", %q("__proto__"in c?c.__proto__=b:(c.from=b.from);),
          "if ('__proto__' in T) {\n T.__proto__ = S;\n} else {}", "_.set(C.permissions,{optIn:c,secure:f});",
          %q(this.regional.en = $.extend( true, {}, this.regional[ "" ] );),
        }.each { |code| proto_sink_count(js_dets(store, code)).should eq(0), code }
        {
          "n.__proto__=e,m;", "n.__proto__=e,n.x=1;", "if ('__proto__' in T) {\n U.__proto__ = S;\n}", "_.set(o,k,{a:1});", "_.set(o,p.k,v);",
          "x=$.extend(true,{},JSON.parse(y));", "x=$.extend(true,{},this.settings,y);", "x=$.extend(true,{},this.regional[''],y);",
        }.each { |code| proto_sink_count(js_dets(store, code)).should eq(1), code }
      end
    end

    it "takes lodash's set for one only where the path is not the script's own" do
      with_store do |store|
        proto_sink_count(js_dets(store, %q(_.set("User-Agent",v,!1);))).should eq(0)
        proto_sink_count(js_dets(store, %q(_.set(o,path,v);))).should eq(1)
        proto_sink_count(js_dets(store, %q(_.set("undefined"!=typeof window?window:{},path,v);))).should eq(1)
      end
    end
  end

  it "tells a hook, a cookie jar and a store named _ from lodash" do
    with_store do |store|
      {
        %q(_=jQuery.attrHooks[k];_&&"set"in _&&_.set(n,g,r);), "_.remove(e,s);_.set(e,s,f);", "_.set({open:a,at:b},c);",
      }.each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 0}) }
      {
        # lodash's own `remove` takes a function, and what else the script calls says what `_` is.
        "_.remove(list,x=>x.id===7);_.set(e,s,f);", "_.map(a,b);_.remove(e,s);_.set(e,s,f);", "_.set({},path,v);",
      }.each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 1}) }
    end
  end

  it "passes over a class linked with Object.create and the class of a DOM node" do
    with_store do |store|
      {
        "b.__proto__=a,b.prototype=Object.create(a&&a.prototype),b.prototype.constructor=b",
        "a.createDocumentFragment().constructor.prototype[G]=H", %q(d.createElement("a").constructor.prototype[k]=v),
      }.each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 0}) }
      {"o.constructor.prototype[k]=v", "b.__proto__=a,b.prototype=Object.create(c.prototype)"}
        .each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 1}) }
    end
  end

  it "tells a jar's or a store's `set` from lodash's by what it is given" do
    with_store do |store|
      found = ->(code : String) { probe_analyze_html(store, "<script>#{code}</script>").any? { |d| d.code == "prototype_pollution" } }
      ["_.set(e,s,f);function O(e,s){_.remove(e,s)}", "_.remove(e,s);_.set(e,s,f)", "_.remove(e);_.set(e,s,f)", "_.set({open:!0,ids:{a:[1]}})"]
        .each { |code| {code, found.call(code)}.should eq({code, false}) }
      ["_.set({...e},t.path,t.value)", "_.remove(items,isOld);_.set(state,path,value)", %q(get("x").constructor.prototype[k]=v)]
        .each { |code| {code, found.call(code)}.should eq({code, true}) }
      found.call(%q(document.createElement("a").constructor.prototype[k]=v)).should be_false
    end
  end

  it "reads a deep merge as a minifier writes it, and passes over a plugin's own settings" do
    with_store do |store|
      {
        "$.extend(!0,opts,JSON.parse(decodeURIComponent(location.hash.slice(1))));", "jQuery.extend(true,opts,JSON.parse(location.hash.slice(1)));",
        "!function(e){var t=e.extend(!0,{},s,JSON.parse(location.hash.slice(1)))}(jQuery);", "e.extend(!0,{},a(b),f(JSON.parse(x)));",
      }.each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 1}) }
      {
        "(function($){$.fn.carousel=function(options){var settings=$.extend(true,{},defaults,options);}})(jQuery);",
        "!function(e){var t=e.extend({},s,JSON.parse(location.hash.slice(1)))}(jQuery);", "t.extend(!0,e);", "var q=e.extend(!0,{},JSON.parse(JSON.stringify(b)),c);",
        # Behind the call.
        "var o=e.extend(!0,{},n,t),r=JSON.parse(localStorage.getItem(\"prefs\"));", "this.opts=t.extend(!0,{},a,n),this.hash=location.hash.slice(1);",
      }.each { |code| {code, proto_sink_count(js_dets(store, code))}.should eq({code, 0}) }
    end
  end
end
