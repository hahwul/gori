require "../spec_helper"
require "yaml"
require "../../src/gori/issues_export"

private alias Nuclei = Gori::Export::Nuclei

private def seed_flow(store : Gori::Store, head : String, resp_body : String = "oops", status : Int32 = 500) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
    method: "GET", target: "/a", http_version: "HTTP/1.1",
    head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: "HTTP/1.1 #{status} X\r\n\r\n".to_slice, body: resp_body.to_slice,
    reason: "X", content_type: "text/plain", duration_us: 1_i64))
  id
end

private def seed_repeater(store : Gori::Store, request : String, resp_body : String, *, drift : Bool = false) : Int64
  rid = store.insert_repeater("https://h.test", request.to_slice, false, true, nil, 0)
  sent = drift ? "GET /old HTTP/1.1\r\n\r\n".to_slice : request.to_slice
  store.update_repeater_response(rid, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice,
    resp_body.to_slice, nil, 1_i64, request_sha256: Gori::Evidence.request_digest(sent))
  rid
end

# The default profile, under a placeholder salt this file sets and restores.
private def with_default_profile(&)
  before = Gori::Redact.salt
  Gori::Redact.salt = "spec-salt"
  begin
    yield Gori::Redact::Matcher.new(Gori::Redact::DEFAULT_PROFILE)
  ensure
    Gori::Redact.salt = before
  end
end

private def issue(store : Gori::Store, flow_id : Int64? = nil) : Gori::Store::Issue
  id = store.insert_issue("IDOR on /a", Gori::Store::Severity::Medium, "h.test", flow_id, notes: "found it")
  store.get_issue(id).not_nil!
end

# A global env var `$APIK` under the bare grammar the suite pins, restored after.
private def with_env_var(&)
  prev_prefix, prev_global, prev_project = Gori::Settings.env_prefix, Gori::Settings.env_vars, Gori::Settings.project_env_vars
  Gori::Settings.env_prefix = "$"
  Gori::Settings.env_vars = [{"APIK", "key-from-env"}]
  Gori::Settings.project_env_vars = [] of {String, String}
  begin
    yield
  ensure
    Gori::Settings.env_prefix = prev_prefix
    Gori::Settings.env_vars = prev_global
    Gori::Settings.project_env_vars = prev_project
    Gori::Env.bump_highlight_rev
  end
end

private def variant(store, f, request : String, resp_body = "ok", assertion = "") : Int64
  rid = seed_repeater(store, request, resp_body)
  store.add_retest_step(f.id, Gori::Store::RetestRole::Variant, Gori::Store::LinkRefKind::Repeater, rid, assertion)
  rid
end

private def template(store, f, include_sensitive = false) : Nuclei::Template
  t = Gori::Issues::Export.nuclei(f, store, include_sensitive)
  t.should be_a(Nuclei::Template)
  t.as(Nuclei::Template)
end

private def raw(t : Nuclei::Template) : String
  YAML.parse(t.document)["http"][0]["raw"][0].as_s
end

describe "Gori::Issues::Export.nuclei" do
  it "exports the issue's flow with its response status, and the issue's metadata" do
    with_store do |store|
      f = issue(store, seed_flow(store, "GET /a HTTP/1.1\r\nHost: h.test\r\n\r\n"))
      t = template(store, f)
      doc = YAML.parse(t.document)
      doc["info"]["severity"].as_s.should eq("medium")
      doc["info"]["description"].as_s.should eq("found it")
      doc["http"][0]["matchers"][0]["status"][0].as_i.should eq(500)
      raw(t).should eq("GET /a HTTP/1.1\nHost: {{Hostname}}\n\n")
      t.notes.should contain("request: flow ##{f.flow_id}")
      t.notes.should contain(Nuclei::STATUS_ONLY_NOTE)
    end
  end

  it "redacts session headers by default, and keeps them when asked" do
    with_store do |store|
      f = issue(store, seed_flow(store, "GET /a HTTP/1.1\r\nHost: h.test\r\nCookie: sid=s3cret\r\n\r\n"))
      t = template(store, f)
      t.document.should_not contain("s3cret")
      raw(t).should contain("Cookie: [REDACTED]")
      t.notes.should contain(Gori::Issues::Export::SESSION_NOTE)
      kept = template(store, f, include_sensitive: true)
      raw(kept).should contain("Cookie: sid=s3cret")
      kept.notes.should_not contain(Gori::Issues::Export::SESSION_NOTE)
    end
  end

  it "prefers the retest's variant step, its status expectation and its recorded value" do
    with_store do |store|
      f = issue(store, seed_flow(store, "GET /a HTTP/1.1\r\nHost: h.test\r\n\r\n"))
      rid = seed_repeater(store, "GET /b HTTP/1.1\r\nHost: h.test\r\n\r\n", %({"role":"admin"}))
      setup = seed_repeater(store, "POST /login HTTP/1.1\r\nHost: h.test\r\n\r\n", "")
      store.add_retest_step(f.id, Gori::Store::RetestRole::Setup, Gori::Store::LinkRefKind::Repeater, setup)
      store.add_retest_step(f.id, Gori::Store::RetestRole::Variant, Gori::Store::LinkRefKind::Repeater, rid, "status:2xx")
      t = template(store, f)
      raw(t).should start_with("GET /b ")
      m = YAML.parse(t.document)["http"][0]["matchers"]
      m[0]["dsl"][0].as_s.should eq("status_code >= 200 && status_code <= 299")
      t.notes.should contain("the issue's retest runs 1 setup step first; this template sends one request")

      store.clear_retest_steps(f.id)
      store.add_retest_step(f.id, Gori::Store::RetestRole::Variant, Gori::Store::LinkRefKind::Repeater, rid, "json:role=admin")
      t = template(store, f)
      m = YAML.parse(t.document)["http"][0]["matchers"]
      m[0]["status"][0].as_i.should eq(200)
      m[1]["words"][0].as_s.should eq("admin")
      t.notes.should_not contain(Nuclei::STATUS_ONLY_NOTE)
    end
  end

  it "writes an h2 capture's request line as HTTP/1.1" do
    with_store do |store|
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/a", http_version: "HTTP/2",
        head: "GET /a HTTP/2\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 200, head: "HTTP/2 200\r\n\r\n".to_slice, body: nil))
      t = template(store, issue(store, fid))
      raw(t).should eq("GET /a HTTP/1.1\nHost: {{Hostname}}\n\n")
      t.notes.should contain(Nuclei::VERSION_NOTE)
    end
  end

  it "redacts request body values through the profile and reframes Content-Length" do
    with_store do |store|
      body = %({"user":"a","password":"hunter2"})
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "POST", target: "/login", http_version: "HTTP/1.1",
        head: "POST /login HTTP/1.1\r\nHost: h.test\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice,
        body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: nil))
      f = issue(store, fid)
      t = with_default_profile { |m| Gori::Issues::Export.nuclei(f, store, false, m).as(Nuclei::Template) }
      head, sent = raw(t).split("\n\n", 2)
      sent.should_not contain("hunter2")
      head.should contain("Content-Length: #{sent.bytesize}")
      t.notes.should contain("1 body value redacted by profile default")
      raw(template(store, f, include_sensitive: true)).should end_with(body)
    end
  end

  it "sends the profile's placeholder for a multipart body it withholds whole" do
    with_store do |store|
      body = "--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\nhunter2\r\n--b--\r\n"
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "POST", target: "/up", http_version: "HTTP/1.1",
        head: "POST /up HTTP/1.1\r\nHost: h.test\r\nContent-Type: multipart/form-data; boundary=b\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice,
        body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: nil))
      f = issue(store, fid)
      t = with_default_profile { |m| Gori::Issues::Export.nuclei(f, store, false, m).as(Nuclei::Template) }
      t.document.should_not contain("hunter2")
      t.notes.should contain("the request body is withheld whole by profile default; the template sends its placeholder")
      raw(template(store, f, include_sensitive: true)).should end_with(body)
    end
  end

  it "does not put a value the profile withholds into a word matcher" do
    with_store do |store|
      f = issue(store)
      rid = seed_repeater(store, "GET /b HTTP/1.1\r\nHost: h.test\r\n\r\n", %({"access_token":"tok-123"}))
      store.add_retest_step(f.id, Gori::Store::RetestRole::Variant, Gori::Store::LinkRefKind::Repeater, rid, "json:access_token=tok-123")
      t = with_default_profile { |m| Gori::Issues::Export.nuclei(f, store, false, m).as(Nuclei::Template) }
      t.document.should_not contain("tok-123")
      t.notes.should contain(Nuclei::STATUS_ONLY_NOTE)
      Gori::Issues::Export.nuclei(f, store, true).as(Nuclei::Template).document.should contain("tok-123")
    end
  end

  it "uses a status expectation only when the stored response meets it" do
    with_store do |store|
      f = issue(store)
      variant(store, f, "GET /b HTTP/1.1\r\nHost: h.test\r\n\r\n", "x", "status:403")
      t = template(store, f)
      YAML.parse(t.document)["http"][0]["matchers"][0]["status"][0].as_i.should eq(200)
      t.notes.should contain("the retest expects status:403 but the stored response answered 200; the template matches 200")
    end
  end

  it "keeps a hand-typed draft's $ENV token by default, promoting its LF head to CRLF" do
    with_store do |store|
      with_env_var do
        f = issue(store)
        rid = variant(store, f, "GET /b?k=$APIK HTTP/1.1\nHost: h.test\n\n")
        t = template(store, f)
        t.document.should_not contain("key-from-env")
        raw(t).should eq("GET /b?k=$APIK HTTP/1.1\nHost: {{Hostname}}\n\n")
        t.notes.should contain("repeater ##{rid}'s $APIK is left as written; fill it in, or export with include-sensitive")
      end
    end
  end

  it "builds a draft as the retest sends it under include_sensitive" do
    with_store do |store|
      with_env_var do
        f = issue(store)
        rid = variant(store, f, "GET /b?k=$APIK HTTP/1.1\nHost: h.test\n\n")
        t = template(store, f, include_sensitive: true)
        raw(t).should eq("GET /b?k=key-from-env HTTP/1.1\nHost: {{Hostname}}\n\n")
        t.notes.should contain("repeater ##{rid}'s draft is built as the retest sends it ($ENV values, head line endings, Content-Length)")
      end
    end
  end

  it "keeps a flow-seeded evidence tab's tokens as captured" do
    with_store do |store|
      with_env_var do
        fid = seed_flow(store, "GET /b?k=$APIK HTTP/1.1\r\nHost: h.test\r\n\r\n")
        detail = store.get_flow(fid).not_nil!
        rid = store.insert_repeater("https://h.test", Gori::Repeater::FlowRequest.build(detail).bytes, false, true, fid, 0)
        req = store.get_repeater_full(rid).not_nil!.request
        store.update_repeater_response(rid, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "x".to_slice, nil, 1_i64,
          request_sha256: Gori::Evidence.request_digest(req))
        f = issue(store)
        store.add_retest_step(f.id, Gori::Store::RetestRole::Variant, Gori::Store::LinkRefKind::Repeater, rid)
        raw(template(store, f)).should start_with("GET /b?k=$APIK HTTP/1.1\n")
        raw(template(store, f, include_sensitive: true)).should start_with("GET /b?k=$APIK HTTP/1.1\n")
      end
    end
  end

  it "refuses a draft that names a binding with no value, when it would expand it" do
    with_store do |store|
      prev = Gori::Env.layer
      bindings = Gori::Bindings.load(store)
      bindings.add("SESSION", "", Gori::ExtractKind::Cookie, "sid").should be_nil
      Gori::Env.layer = bindings
      begin
        f = issue(store)
        variant(store, f, "GET /b HTTP/1.1\r\nHost: h.test\r\nAuthorization: Bearer $SESSION\r\n\r\n")
        Gori::Issues::Export.nuclei(f, store, true).as(String).should contain("uses $SESSION")
        raw(template(store, f)).should contain("Authorization: [REDACTED]")
      ensure
        Gori::Env.layer = prev
      end
    end
  end

  it "keeps refusing a captured flow whose head has a bare LF" do
    with_store do |store|
      f = issue(store, seed_flow(store, "GET /a HTTP/1.1\nHost: h.test\r\n\r\n"))
      Gori::Issues::Export.nuclei(f, store).as(String).should contain("bare CR or LF")
    end
  end

  it "uses a json value only where the stored response meets the expectation" do
    with_store do |store|
      f = issue(store)
      variant(store, f, "GET /b HTTP/1.1\r\nHost: h.test\r\n\r\n", %({"role":"user","note":"admin"}), "json:role=admin")
      t = template(store, f)
      YAML.parse(t.document)["http"][0]["matchers"].as_a.size.should eq(1)
      t.notes.should contain("the retest expects json:role=admin but the stored response does not meet it; no word matcher")
    end
  end

  it "says when the profile withheld the expected value" do
    with_store do |store|
      f = issue(store)
      variant(store, f, "GET /b HTTP/1.1\r\nHost: h.test\r\n\r\n", %({"access_token":"tok-123456"}), "json:access_token=tok-123456")
      t = with_default_profile { |m| Gori::Issues::Export.nuclei(f, store, false, m).as(Nuclei::Template) }
      t.notes.should contain("the retest's expected value is withheld by profile default in the stored response; " \
                             "export with include-sensitive to keep the word matcher")
      t.notes.should_not contain("the retest expects json:access_token=tok-123456 but the stored response does not meet it; no word matcher")
    end
  end

  it "refuses a variant step whose request was edited after its stored response" do
    with_store do |store|
      f = issue(store)
      rid = seed_repeater(store, "GET /b HTTP/1.1\r\nHost: h.test\r\n\r\n", "x", drift: true)
      store.add_retest_step(f.id, Gori::Store::RetestRole::Variant, Gori::Store::LinkRefKind::Repeater, rid)
      Gori::Issues::Export.nuclei(f, store).as(String).should contain("edited after this response")
    end
  end

  it "refuses an issue with no evidence request" do
    with_store do |store|
      Gori::Issues::Export.nuclei(issue(store), store).as(String).should contain("has no evidence request")
    end
  end
end
