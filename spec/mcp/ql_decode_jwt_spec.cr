require "../spec_helper"
require "../support/mcp_harness"
require "../support/jose_keys"

describe Gori::MCP::Server do
  describe "ql_reference" do
    it "returns the QL syntax reference" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ql_reference","arguments":{}}})
        ref = mcp_tool_payload(mcp_drive(store, call)[0])["reference"].as_s
        ref.should contain("host:example.com")
        ref.should contain("status:>=500")
      end
    end
  end

  describe "QL strict mode + ql_explain" do
    it "strict:true rejects a query with a silently-dropped term" do
      with_store do |store|
        mcp_seed_flow(store, "ex.test", "GET", "/", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_history","arguments":{"query":"host:ex.test status:>=foo","strict":true}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["error_code"].as_s.should eq("QUERY_SYNTAX")
      end
    end

    it "lenient (default) drops the bad term and still runs the good one" do
      with_store do |store|
        mcp_seed_flow(store, "ex.test", "GET", "/", 200)
        mcp_seed_flow(store, "other.test", "GET", "/", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_history","arguments":{"query":"host:ex.test status:>=foo"}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["flows"].as_a.size.should eq(1) # host:ex.test applied, bad status term dropped
        # …and SAYS it dropped it: the result is broader than asked, and the caller of this
        # transport has no stderr for the warning `gori run history` prints.
        payload["ignored_terms"].as_a.map(&.as_s).should eq(["status:>=foo"])
        payload["ignored_terms_note"].as_s.should contain("BROADER")
      end
    end

    # Every read tool that runs its query through `ql_filter_or_error` names what it dropped —
    # the tester's `status:abc method:POST` returned every POST from list_history, list_sitemap
    # and probe_scan with nothing on the reply to say `status:abc` had gone.
    it "names the dropped terms on every lenient query tool, and says nothing on a clean query" do
      with_store do |store|
        mcp_seed_flow(store, "ex.test", "POST", "/a", 200)
        tools = tools_for(store)
        {
          "list_history"      => {} of String => JSON::Any,
          "list_sitemap"      => {} of String => JSON::Any,
          "list_params"       => {} of String => JSON::Any,
          "export_openapi"    => {} of String => JSON::Any,
          "scan_js_endpoints" => {} of String => JSON::Any,
          "probe_scan"        => {} of String => JSON::Any,
        }.merge({
          "list_sitemap collapse" => {"collapse_transport" => JSON::Any.new(true)},
          "list_history ids"      => {"ids" => JSON.parse(%([#{store.recent_flows(1).first.id}]))},
        }).each do |label, extra|
          name = label.split(' ').first
          run = ->(query : String) do
            r = tools.call(name, JSON::Any.new(extra.merge({"query" => JSON::Any.new(query)})))
            r.is_error.should be_false, "#{label}: #{r.text}"
            JSON.parse(r.text)
          end
          dirty = run.call("status:abc method:POST")
          dirty["ignored_terms"]?.try(&.as_a.map(&.as_s)).should eq(["status:abc"]), "#{label} did not name the dropped term"
          dirty["ignored_terms_note"].as_s.should contain("BROADER"), "#{label} did not say the drop broadens"
          split = run.call("path~\n^/login")
          split_note = split["ignored_terms_note"].as_s
          split_note.should contain("DIFFERENT"), "#{label} did not name the split"
          split_note.should_not contain("BROADER"), "#{label} called a split broader"
          clean = run.call("method:POST")
          clean["ignored_terms"]?.should be_nil, "#{label} warned about a clean query"
          clean["ignored_terms_note"]?.should be_nil
        end
      end
    end

    # An ACTIVE scan sends probes for every selected flow, so the widening is refused up front
    # instead of named on a reply that comes after the traffic.
    it "refuses an active probe_scan whose query drops a term" do
      with_store do |store|
        mcp_seed_flow(store, "ex.test", "POST", "/a", 200)
        r = tools_for(store).call("probe_scan", JSON.parse(%({"active":true,"allow_unscoped":true,"query":"status:abc method:POST"})))
        r.is_error.should be_true
        r.text.should contain("status:abc")
      end
    end

    it "ql_explain reports applied vs ignored terms without running" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ql_explain","arguments":{"query":"host:ex.test status:>=foo"}}})
        p = mcp_tool_payload(mcp_drive(store, call)[0])
        p["applied_terms"].as_a.map(&.as_s).should contain("host:ex.test")
        p["ignored_terms"].as_a.map(&.as_s).should contain("status:>=foo")
        p["warnings"].as_a.size.should be > 0
      end
    end

    # A condition the hold gate REFUSES (`InterceptFilter::UNSUPPORTED_FIELDS`) compiles to a
    # never-match: `scope:in` holds nothing and `-scope:in` holds EVERY in-flight message until
    # each is forwarded by hand. An agent has no note row to read, so the tool refuses it.
    it "intercept_set_filter refuses a field the hold gate cannot answer" do
      with_store do |store|
        %w[scope:in -scope:in scope~in status:>=foo].each do |q|
          resp = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"intercept_set_filter","arguments":{"query":#{q.to_json}}}}))[0]["result"]
          resp["isError"].as_bool.should be_true, "#{q} should be refused"
          resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
          resp["structuredContent"]["field"].as_s.should eq("query")
        end
      end
    end

    # A `scope:` term on a project with no scope rules compiles to a never-match and the query
    # runs CLEAN — so an agent sees zero rows and cannot tell that from "no flow matched". This
    # is the surface that has to say which it is (#754).
    it "ql_explain names an unconfigured scope, and stops warning once rules exist" do
      with_store do |store|
        mcp_seed_flow(store, "ex.test", "GET", "/", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ql_explain","arguments":{"query":"scope:in"}}})
        p = mcp_tool_payload(mcp_drive(store, call)[0])
        p["scope_rules_configured"].as_bool.should be_false
        p["applied_terms"].as_a.map(&.as_s).should eq(["scope:in"]) # applied, not dropped
        p["ignored_terms"].as_a.should be_empty
        p["warnings"].as_a.map(&.as_s).join(" ").should contain("no scope rules are configured")

        Gori::Scope.load(store).add("include", "host", "ex.test")
        p2 = mcp_tool_payload(mcp_drive(store, call)[0])
        p2["scope_rules_configured"].as_bool.should be_true
        p2["warnings"].as_a.should be_empty
        p2["sql"].as_s.should_not eq("(0)")
      end
    end

    # An extract rule PERSISTS, so a `when:` condition naming a refused field is refused at the
    # write — and the error names the argument it is about, or an agent that edits the field it is
    # told about rewrites `name` and resubmits the same condition.
    it "create/update_extract_rule refuse a when: condition and name the `when` argument" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_extract_rule","arguments":{"name":"SESSION","when":"scope:in","kind":"cookie","selector":"sid"}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["field"].as_s.should eq("when")
        resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        store.extract_rules.should be_empty

        ok = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_extract_rule","arguments":{"name":"SESSION","when":"path:/login","kind":"cookie","selector":"sid"}}})
        mcp_drive(store, ok)[0]["result"]["isError"].as_bool.should be_false
        id = store.extract_rules.first.id
        upd = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"update_extract_rule","arguments":{"id":#{id},"when":"-scope:out"}}})
        bad = mcp_drive(store, upd)[0]["result"]
        bad["isError"].as_bool.should be_true
        bad["structuredContent"]["field"].as_s.should eq("when")
        store.extract_rules.first.match_filter.should eq("path:/login")
        # The value of a known field too: `-status:>=foo` captured from every response.
        dropped = tools_for(store).call("update_extract_rule", JSON.parse(%({"id":#{id},"when":"-status:>=foo"})))
        dropped.field.should eq("when")
        dropped.text.should contain("status expects a number or class")
        store.extract_rules.first.match_filter.should eq("path:/login")
      end
    end

    # The term has to reach the query itself, or `scope:in` would be dropped and the listing
    # would be BROADER than asked while reporting nothing.
    it "list_history applies scope:in/scope:out from the query" do
      with_store do |store|
        mcp_seed_flow(store, "ex.test", "GET", "/", 200)
        mcp_seed_flow(store, "other.test", "GET", "/", 200)
        Gori::Scope.load(store).add("include", "host", "ex.test")
        %w[in out].each do |side|
          call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_history","arguments":{"query":"scope:#{side}","strict":true}}})
          rows = mcp_tool_payload(mcp_drive(store, call)[0])["flows"].as_a
          rows.map(&.["host"].as_s).should eq([side == "in" ? "ex.test" : "other.test"])
        end
      end
    end
  end

  describe "decoder" do
    it "runs a converter chain and returns the decoded output" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"decode","arguments":{"input":"aGVsbG8=","spec":"base64-decode"}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["output"].as_s.should eq("hello")
        payload["output_encoding"].as_s.should eq("text")
        payload["steps"].as_a.size.should eq(1)
      end
    end

    it "reports an unknown converter as an error and enumerates the registry" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"decode","arguments":{"input":"x","spec":"nope-bogus"}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]["isError"].as_bool.should be_true
        text = resp["result"]["content"][0]["text"].as_s
        text.should contain("unknown converter")
        text.should contain("base64-decode")
      end
    end

    it "is available in read-only mode (pure transform, no gating)" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"decode","arguments":{"input":"hi","spec":"sha256"}}})
        resp = mcp_drive(store, call, allow_actions: false)[0]
        resp["result"]["isError"]?.should_not be_true
        mcp_tool_payload(resp)["output"].as_s.size.should eq(64)
      end
    end

    it "rejects a separator-only spec instead of echoing the input as a phantom success" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"decode","arguments":{"input":"hello","spec":">"}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain("no converter tokens")
      end
    end
  end

  describe "jwt tools" do
    # header {"alg":"HS256","typ":"JWT"}, payload {"sub":"1","admin":false}, key "secret".
    jwt = begin
      h = Base64.urlsafe_encode(%({"alg":"HS256","typ":"JWT"}), padding: false)
      p = Base64.urlsafe_encode(%({"sub":"1","admin":false}), padding: false)
      sig = Base64.urlsafe_encode(OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA256, "secret", "#{h}.#{p}"), padding: false)
      "#{h}.#{p}.#{sig}"
    end

    it "jwt_decode returns header/payload/signature (read-only, no gating)" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_decode","arguments":{"token":"#{jwt}"}}})
        resp = mcp_drive(store, call, allow_actions: false)[0]
        resp["result"]["isError"]?.should_not be_true
        payload = mcp_tool_payload(resp)
        payload["alg"].as_s.should eq("HS256")
        payload["header"]["typ"].as_s.should eq("JWT")
        payload["payload"]["sub"].as_s.should eq("1")
        payload["signed"].as_bool.should be_true
      end
    end

    it "jwt_decode decodes the token in a value pasted from an Authorization header" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_decode","arguments":{"token":"Bearer #{jwt}"}}})
        resp = mcp_drive(store, call, allow_actions: false)[0]
        resp["result"]["isError"]?.should_not be_true
        # The HEADER is the half that broke: the claims decoded either way, `Bearer eyJ…` did not.
        mcp_tool_payload(resp)["alg"].as_s.should eq("HS256")
        mcp_tool_payload(resp)["payload"]["sub"].as_s.should eq("1")
      end
    end

    it "jwt_encode re-signs and the signature verifies with the given secret" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"#{jwt}","alg":"HS256","secret":"hunter2"}}})
        token = mcp_tool_payload(mcp_drive(store, call)[0])["token"].as_s
        header, body, sig = token.split('.')
        Gori::Jwt.sign("#{header}.#{body}", "HS256", "hunter2").should eq(sig)
      end
    end

    it "jwt_encode asks for a missing secret, and says when the empty one signed" do
      with_store do |store|
        tools = tools_for(store)
        r = tools.call("jwt_encode", JSON.parse(%({"token":"#{jwt}"})))
        r.error_code.should eq("INVALID_ARGUMENT")
        r.text.should contain("HS256 signs with 'secret'")

        empty = JSON.parse(tools.call("jwt_encode", JSON.parse(%({"token":"#{jwt}","secret":""}))).text)
        header, body, sig = empty["token"].as_s.split('.')
        Gori::Jwt.sign("#{header}.#{body}", "HS256", "").should eq(sig)
        empty["note"].as_s.should contain("empty secret")

        JSON.parse(tools.call("jwt_encode", JSON.parse(%({"token":"#{jwt}","secret":"k"}))).text)["note"]?.should be_nil
        tools.call("jwt_encode", JSON.parse(%({"token":"#{jwt}","alg":"none"}))).is_error.should be_false
      end
    end

    it "jwt_encode signs a payload-only request (no token/header) instead of erroring" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"payload":"{\\"user\\":\\"admin\\"}","secret":"test"}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]["isError"]?.try(&.as_bool).should_not be_true # was a misleading "invalid header JSON"
        token = mcp_tool_payload(resp)["token"].as_s
        header, body, sig = token.split('.')
        # a well-formed, verifiable token was produced from the defaulted ({}) header
        Gori::Jwt.sign("#{header}.#{body}", "HS256", "test").should eq(sig)
      end
    end

    it "jwt_encode refuses a key with no alg, which defaulted to HMAC over the PEM text" do
      with_store do |store|
        pem = JoseKeys::RSA.gsub("\n", "\\n")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"payload":"{}","key":"#{pem}"}}})
        mcp_drive(store, call)[0]["result"]["isError"].as_bool.should be_true
      end
    end

    it "jwt_encode reads an empty token as no token" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"","payload":"{}","secret":"k"}}})
        mcp_tool_payload(mcp_drive(store, call)[0])["alg"].as_s.should eq("HS256")
      end
    end

    it "jwt_encode still rejects a call with no token, header, or payload" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"secret":"test"}}})
        mcp_drive(store, call)[0]["result"]["isError"].as_bool.should be_true
      end
    end

    it "jwt_encode patches a claim with set= before signing" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"#{jwt}","set":["role=admin","admin=true"],"secret":"k"}}})
        token = mcp_tool_payload(mcp_drive(store, call)[0])["token"].as_s
        header, body, sig = token.split('.')
        payload = JSON.parse(String.new(Base64.decode(body)))
        payload["role"].as_s.should eq("admin")
        payload["admin"].as_bool.should be_true # a bare true keeps its JSON type
        Gori::Jwt.sign("#{header}.#{body}", "HS256", "k").should eq(sig)
      end
    end

    it "jwt_decode and jwt_encode set keep a token whose claim is past Int64 (#1169)" do
      h = Base64.urlsafe_encode(%({"alg":"HS256","typ":"JWT"}), padding: false)
      p = Base64.urlsafe_encode(%({"sub":"admin","uid":18446744073709551615}), padding: false)
      big = "#{h}.#{p}.sig"
      with_store do |store|
        # Read raw: the reply carries the digits as a JSON number, which Crystal's own
        # `JSON.parse` (the harness) cannot hold either — that inability was the bug.
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_decode","arguments":{"token":"#{big}"}}})
        output = IO::Memory.new
        Gori::MCP::Server.new(store, allow_actions: false, verify_upstream: true, input: IO::Memory.new(call + "\n"), output: output).run
        output.to_s.should contain(%(\\"payload\\":{\\"sub\\":\\"admin\\",\\"uid\\":18446744073709551615}))

        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"#{big}","set":["role=x"],"secret":"k"}}})
        token = mcp_tool_payload(mcp_drive(store, call)[0])["token"].as_s
        String.new(Base64.decode(token.split('.')[1]))
          .should eq(%({"sub":"admin","uid":18446744073709551615,"role":"x"}))
      end
    end

    it "jwt_encode refuses to patch a token whose payload is not JSON instead of starting from {}" do
      h = Base64.urlsafe_encode(%({"alg":"HS256"}), padding: false)
      bad = "#{h}.#{Base64.urlsafe_encode("notjson", padding: false)}.sig"
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"#{bad}","set":["role=x"],"secret":"k"}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain("refusing to re-sign")
      end
    end

    it "jwt_encode refuses payload and set together" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"payload":"{}","set":["role=admin"],"secret":"k"}}})
        mcp_drive(store, call)[0]["result"]["isError"].as_bool.should be_true
      end
    end

    it "jwt_attacks lists none/weak-secret/header-inject payloads" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_attacks","arguments":{"token":"#{jwt}"}}})
        cats = mcp_tool_payload(mcp_drive(store, call, allow_actions: false)[0])["items"].as_a.map(&.["category"].as_s).uniq!
        cats.should contain("none")
        cats.should contain("weak-secret")
        cats.should contain("header-inject")
      end
    end

    it "every jwt tool is listed even in read-only mode" do
      with_store do |store|
        names = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/list"}), allow_actions: false)[0]["result"]["tools"].as_a.map(&.["name"].as_s)
        names.should contain("jwt_decode")
        names.should contain("jwt_encode")
        names.should contain("jwt_attacks")
        names.should contain("jwt_verify")
      end
    end

    it "jwt_encode signs with a PEM key for an asymmetric alg" do
      with_store do |store|
        pem = JoseKeys::EC256.gsub('\n', "\\n")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"#{jwt}","alg":"ES256","key":"#{pem}"}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]["isError"]?.try(&.as_bool).should_not be_true
        token = mcp_tool_payload(resp)["token"].as_s
        Gori::Jwt.verify(token, JoseKeys::EC256_PUB).verified.should be_true
      end
    end

    it "jwt_encode refuses a host private-key path under read-only" do
      dir = File.tempname("gori-spec-mcp-jwt")
      Dir.mkdir_p(dir)
      begin
        path = JoseKeys.write(dir, "ec256.pem", JoseKeys::EC256)
        with_store do |store|
          call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"#{jwt}","alg":"ES256","key":#{path.to_json}}}})
          resp = mcp_drive(store, call, allow_actions: false)[0]
          resp["result"]["isError"].as_bool.should be_true
          resp["result"]["content"][0]["text"].as_s.should contain("inline PEM only")
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "jwt_encode refuses secret and key together rather than picking one" do
      with_store do |store|
        pem = JoseKeys::EC256.gsub('\n', "\\n")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_encode","arguments":{"token":"#{jwt}","alg":"ES256","key":"#{pem}","secret":"k"}}})
        mcp_drive(store, call)[0]["result"]["isError"].as_bool.should be_true
      end
    end

    it "jwt_verify answers yes/no rather than erroring on a bad signature" do
      with_store do |store|
        ok = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{jwt}","secret":"secret"}}})
        no = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{jwt}","secret":"nope"}}})
        resps = mcp_drive(store, ok, no, allow_actions: false)
        mcp_tool_payload(resps[0])["verified"].as_bool.should be_true
        # A "no" is an ANSWER: the tool must not report it as an error, or an agent reads a
        # failed verification as a broken call and retries instead of concluding.
        resps[1]["result"]["isError"]?.try(&.as_bool).should_not be_true
        mcp_tool_payload(resps[1])["verified"].as_bool.should be_false
      end
    end

    it "jwt_verify marks an HS* token verified with a PEM key as alg_confusion" do
      with_store do |store|
        forged = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", JoseKeys::RSA_PUB)
        pem = JoseKeys::RSA_PUB.gsub('\n', "\\n")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{forged}","key":"#{pem}"}}})
        payload = mcp_tool_payload(mcp_drive(store, call, allow_actions: false)[0])
        payload["verified"].as_bool.should be_true
        payload["caveat"].as_s.should eq("alg_confusion")
      end
    end

    it "jwt_verify says why a no is a no, with a code to branch on (#1370)" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{jwt}","secret":"nope"}}})
        payload = mcp_tool_payload(mcp_drive(store, call, allow_actions: false)[0])
        payload["verified"].as_bool.should be_false
        payload["code"].as_s.should eq("signature_mismatch")
        payload["reason"].as_s.should_not be_empty
      end
    end

    it "jwt_verify refuses a call naming no key, but checks an explicit empty secret" do
      with_store do |store|
        empty_signed = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "")
        none = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{empty_signed}"}}})
        nulls = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{empty_signed}","secret":null,"key":""}}})
        empty = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{empty_signed}","secret":""}}})
        resps = mcp_drive(store, none, nulls, empty, allow_actions: false)
        # Naming no key used to check the empty secret — and so VERIFY this token — silently.
        resps[0]["result"]["isError"].as_bool.should be_true
        resps[0]["result"]["content"][0]["text"].as_s.should contain("needs 'secret' (HMAC) or 'key' (PEM)")
        resps[1]["result"]["isError"].as_bool.should be_true
        resps[2]["result"]["isError"]?.try(&.as_bool).should_not be_true
        mcp_tool_payload(resps[2])["verified"].as_bool.should be_true
      end
    end

    it "jwt_verify refuses an explicit empty secret beside a key, and answers a key mismatch" do
      with_store do |store|
        es = Gori::Jwt.encode("{}", %({"sub":"1"}), "ES256", JoseKeys::EC256)
        rsa = JoseKeys::RSA_PUB.gsub('\n', "\\n")
        both = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{es}","secret":"","key":"#{rsa}"}}})
        wrong_kind = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{es}","key":"#{rsa}"}}})
        resps = mcp_drive(store, both, wrong_kind, allow_actions: false)
        resps[0]["result"]["isError"].as_bool.should be_true
        # The token's alg is captured text: an RSA key under its ES256 is an answer, not a bad call.
        resps[1]["result"]["isError"]?.try(&.as_bool).should_not be_true
        mcp_tool_payload(resps[1])["code"].as_s.should eq("key_mismatch")
      end
    end

    it "jwt_verify's description names every code the engine can answer" do
      with_store do |store|
        tools = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/list"}), allow_actions: false)[0]["result"]["tools"].as_a
        desc = tools.find! { |t| t["name"].as_s == "jwt_verify" }["description"].as_s
        # Whole words: `malformed` is also a substring of `signature_malformed`.
        Gori::Jwt::VerifyCode.values.each { |c| desc.should match(/(?<![a-z_])#{c.label}(?![a-z_])/) }
      end
    end

    it "jwt_verify checks an ES256 token against a PEM public key" do
      with_store do |store|
        token = Gori::Jwt.encode("{}", %({"sub":"1"}), "ES256", JoseKeys::EC256)
        pem = JoseKeys::EC256_PUB.gsub('\n', "\\n")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_verify","arguments":{"token":"#{token}","key":"#{pem}"}}})
        payload = mcp_tool_payload(mcp_drive(store, call, allow_actions: false)[0])
        payload["alg"].as_s.should eq("ES256")
        payload["verified"].as_bool.should be_true
      end
    end

    it "jwt_attacks adds the algorithm-confusion family only with a public_key" do
      with_store do |store|
        token = Gori::Jwt.encode("{}", %({"sub":"1"}), "RS256", JoseKeys::RSA)
        pem = JoseKeys::RSA_PUB.gsub('\n', "\\n")
        plain = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_attacks","arguments":{"token":"#{token}"}}})
        keyed = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"jwt_attacks","arguments":{"token":"#{token}","public_key":"#{pem}"}}})
        resps = mcp_drive(store, plain, keyed, allow_actions: false)
        mcp_tool_payload(resps[0])["items"].as_a.map(&.["category"].as_s).should_not contain("alg-confusion")
        mcp_tool_payload(resps[1])["items"].as_a.map(&.["category"].as_s).should contain("alg-confusion")
      end
    end

    it "jwt_decode reports an encrypted token as a JWE with no payload" do
      with_store do |store|
        header = Base64.urlsafe_encode(%({"alg":"RSA-OAEP","enc":"A256GCM"}), padding: false)
        jwe = "#{header}.d3JhcA.aXYtMTIz.Y2lwaGVy.dGFn"
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_decode","arguments":{"token":"#{jwe}"}}})
        resp = mcp_drive(store, call, allow_actions: false)[0]
        resp["result"]["isError"]?.try(&.as_bool).should_not be_true
        payload = mcp_tool_payload(resp)
        payload["type"].as_s.should eq("JWE")
        payload["enc"].as_s.should eq("A256GCM")
        payload["payload"].raw.should be_nil
        payload["encrypted"].as_bool.should be_true
      end
    end

    it "jwt_decode errors cleanly on a non-JWT" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"jwt_decode","arguments":{"token":"plainstring"}}})
        mcp_drive(store, call)[0]["result"]["isError"].as_bool.should be_true
      end
    end
  end
end
