require "../support/settings"
require "../support/store"
require "../../src/gori/rules"
require "../../src/gori/bindings"

# `Settings.rewriter_rules` — the GLOBAL half of the Match & Replace rule set, the library
# every project reads. The parse is the boundary a HAND-EDITED settings.json crosses on its way
# into the live rewrite engine, and hand-editing is a supported way to write these: the enum
# fields are stored as the same labels `gori run rewriter` prints, precisely so the file reads
# the way the CLI does.
#
# Which is what makes the SHAPE the parse's business too. The enum fields are parsed
# INDEPENDENTLY, so `{op: "set_header", part: "ws"}` — a pair the CLI and MCP tools both REFUSE
# outright rather than normalize — used to arrive in the rule list intact. A header op acts by
# header NAME and only a head has header lines, so it can never fire; `Rules`' own `rewrites?`
# keeps it out of the counts and the select. This file pins the parse half: the entry is
# DROPPED, never coerced onto the head. Coercion is what `Rules.normalize_shape` calls "a
# different protocol, not a narrower shape" — and it would take a rule that does nothing and
# put it on every request head in every project, live, on the strength of a parse.
private def with_rewriter_home(&)
  dir = File.tempname("gori-rewriter-rules")
  Dir.mkdir_p(dir)
  prev_home = ENV["GORI_HOME"]?
  before = Gori::Settings.rewriter_rules
  counter = Gori::Settings.rewriter_next_rule_id
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
    yield dir
  ensure
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    Gori::Settings.rewriter_rules = before
    Gori::Settings.rewriter_next_rule_id = counter
    FileUtils.rm_rf(dir)
  end
end

private def write_settings(json : String) : Nil
  File.write(Gori::Settings.path, json)
end

private def shapes : Array({String, String, String})
  Gori::Settings.rewriter_rules.map { |r| {r.op, r.target, r.part} }
end

describe "Gori::Settings rewriter rule shape" do
  it "drops a header op that names a part with no header lines" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "pattern": "X-Bad", "op": "set_header", "part": "ws", "target": "response"},
          {"id": 2, "enabled": true, "pattern": "X-Also-Bad", "op": "remove_header", "part": "body", "target": "request"}
        ]}}
        JSON
      Gori::Settings.load
      Gori::Settings.rewriter_rules.should be_empty
    end
  end

  # The neighbours in the same array survive — one impossible entry is not a reason to lose the
  # file, which is the whole disposition this parse is built on (see `clamp_field`).
  it "keeps every other rule in the array" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "pattern": "X-Bad", "op": "add_header", "part": "ws", "target": "request"},
          {"id": 2, "enabled": true, "pattern": "csp", "op": "remove_header", "part": "head", "target": "response"}
        ]}}
        JSON
      Gori::Settings.load
      shapes.should eq([{"remove_header", "response", "head"}])
      Gori::Settings.rewriter_rules.first.id.should eq(2)
    end
  end

  # Only the pair that cannot fire is touched. A `replace` rule means something on all three
  # parts (`ws` is a WebSocket message), and a `short_circuit` rule ignores its part and target
  # at match time — normalizing either here would be the coercion this drop exists to avoid.
  it "leaves every shape that can actually fire alone, ws included" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "pattern": "a", "op": "replace", "part": "ws", "target": "response"},
          {"id": 2, "enabled": true, "pattern": "b", "op": "replace", "part": "body", "target": "request"},
          {"id": 3, "enabled": true, "pattern": "/admin", "op": "short_circuit", "part": "head", "target": "request"}
        ]}}
        JSON
      Gori::Settings.load
      shapes.should eq([
        {"replace", "response", "ws"},
        {"replace", "request", "body"},
        {"short_circuit", "request", "head"},
      ])
    end
  end

  # A JSON op (#1599) is the header ops' mirror image: it edits a body or a WS message, so the
  # head is the part it can never fire on.
  it "keeps a json rule on body or ws (body when unsaid), round-tripping, and drops one on the head" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "pattern": "$.user.role", "replacement": "\\"admin\\"", "op": "json_set", "part": "body", "target": "response"},
          {"id": 2, "enabled": true, "pattern": "$.items[-1]", "op": "json_remove", "part": "ws", "target": "request"},
          {"id": 4, "enabled": true, "pattern": "$.b", "op": "json_remove", "target": "request"},
          {"id": 3, "enabled": true, "pattern": "$.a", "replacement": "1", "op": "json_set", "part": "head", "target": "request"}
        ]}}
        JSON
      Gori::Settings.load
      shapes.should eq([{"json_set", "response", "body"}, {"json_remove", "request", "ws"}, {"json_remove", "request", "body"}])
      Gori::Settings.rewriter_rules.none?(&.inert?).should be_true
      Gori::Settings.rewriter_rules.first.replacement.should eq(%("admin"))
      Gori::Settings.save.should be_true
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.load
      shapes.should eq([{"json_set", "response", "body"}, {"json_remove", "request", "ws"}, {"json_remove", "request", "body"}])
    end
  end

  it "keeps a well-shaped rule's id, pattern, host and enabled state" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 7, "enabled": true, "name": "strip", "pattern": "X-Bad", "replacement": "v",
           "op": "remove_header", "part": "head", "target": "response", "host": "*.corp.internal"}
        ]}}
        JSON
      Gori::Settings.load
      rule = Gori::Settings.rewriter_rules.first
      rule.id.should eq(7)
      rule.enabled.should be_true
      rule.name.should eq("strip")
      rule.pattern.should eq("X-Bad")
      rule.host.should eq("*.corp.internal")
    end
  end

  it "preserves unknown enum labels through save and keeps those rows inert" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "pattern": "POST /pay", "replacement": "HTTP/1.1 200 OK", "op": "future_short_circuit"},
          {"id": 2, "enabled": true, "pattern": "X-Trace", "replacement": "on", "op": "set_header", "part": "future_head"},
          {"id": 3, "enabled": true, "pattern": "/pay", "replacement": "cat", "target": "future_side", "op": "pipe"},
          {"id": 4, "enabled": true, "pattern": "secret", "replacement": "masked", "target": "response", "part": "body", "op": "replace", "match_kind": "future_match"}
        ]}}
        JSON
      Gori::Settings.load

      rules = Gori::Settings.rewriter_rules
      rules.size.should eq(4)
      rules.map(&.op).should eq(["future_short_circuit", "set_header", "pipe", "replace"])
      rules[1].part.should eq("future_head") # unknown part is kept even with a header op
      rules[2].target.should eq("future_side")
      rules[3].match_kind.should eq("future_match")
      rules.all?(&.inert?).should be_true
      rules[0].to_rule.inert_reason.should eq("unknown op \"future_short_circuit\" (newer gori?)")
      rules[0].executes?.should be_true
      rules[0].command.should eq("HTTP/1.1 200 OK")
      rules[1].executes?.should be_false
      rules[1].command.should be_nil
      rules[2].executes?.should be_true
      rules[2].command.should eq("cat")
      Gori::Settings.command_entries(JSON.parse(File.read(Gori::Settings.path))).any? do |entry|
        entry.kind == "pipe" && entry.command == "cat"
      end.should be_true

      Gori::Settings.add_rewriter_rule("request", "head", "X-New", "value",
        "replace", "literal", "new", "", "").should eq(5_i64)
      Gori::Settings.save.should be_true
      rows = JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"].as_a
      rows.map(&.["op"].as_s).should eq(["future_short_circuit", "set_header", "pipe", "replace", "replace"])
      rows[1]["part"].as_s.should eq("future_head")
      rows[2]["target"].as_s.should eq("future_side")
      rows[3]["target"].as_s.should eq("response")
      rows[3]["part"].as_s.should eq("body")
      rows[3]["match_kind"].as_s.should eq("future_match")
    end
  end

  it "marks non-string label values inert and preserves their raw JSON on round-trip" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "name": "future obj op", "pattern": "secret", "replacement": "X", "op": {"kind": "lua"}},
          {"id": 2, "enabled": true, "name": "future array target", "pattern": "secret", "replacement": "Y", "target": ["request", "response"]}
        ]}}
        JSON
      Gori::Settings.load
      rules = Gori::Settings.rewriter_rules
      rules.size.should eq(2)
      rules[0].inert?.should be_true
      rules[1].inert?.should be_true
      rules[0].to_rule.inert?.should be_true
      rules[1].to_rule.inert?.should be_true

      # Live traffic must not rewrite
      with_store do |store|
        engine = Gori::Rules.load(store)
        head = "GET /secret HTTP/1.1\r\nHost: a\r\n\r\n".to_slice
        engine.rewrite_request(head, "a").should eq(head)
      end

      # Round-trip save preserves raw JSON
      Gori::Settings.save.should be_true
      doc = JSON.parse(File.read(Gori::Settings.path))
      saved_rules = doc["rewriter"]["rules"].as_a
      saved_rules[0]["op"]["kind"].as_s.should eq("lua")
      saved_rules[1]["target"].as_a.map(&.as_s).should eq(["request", "response"])
    end
  end

  # Read as "", a non-string `host` would scope the rule to EVERY host and a non-string
  # `replacement` would delete what it matches.
  it "marks non-string text fields inert and preserves their raw JSON on round-trip" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "name": "list host", "pattern": "secret", "replacement": "X", "op": "replace", "host": ["a.test"]},
          {"id": 2, "enabled": true, "name": "num repl", "pattern": "secret", "replacement": 7, "op": "replace"}
        ]}}
        JSON
      Gori::Settings.load
      Gori::Settings.rewriter_rules.map(&.inert?).should eq([true, true])
      with_store do |store|
        engine = Gori::Rules.load(store)
        head = "GET /secret HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice
        engine.rewrite_request(head, "a.test").should eq(head)
      end
      Gori::Settings.save.should be_true
      saved = JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"].as_a
      saved[0]["host"].as_a.map(&.as_s).should eq(["a.test"])
      saved[1]["replacement"].as_i.should eq(7)
    end
  end

  it "marks a rule with unknown extra keys inert and preserves them on round-trip" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "name": "scoped", "pattern": "secret", "replacement": "X", "op": "replace", "path": "/only-here"}
        ]}}
        JSON
      Gori::Settings.load
      rules = Gori::Settings.rewriter_rules
      rules.size.should eq(1)
      rules[0].inert?.should be_true
      rules[0].to_rule.inert?.should be_true
      rules[0].to_rule.inert_reason.should eq("unknown key \"path\" (newer gori?)")

      # Does not rewrite live traffic
      with_store do |store|
        engine = Gori::Rules.load(store)
        head = "GET /elsewhere/secret HTTP/1.1\r\nHost: a\r\n\r\n".to_slice
        engine.rewrite_request(head, "a").should eq(head)
      end

      # Round-trip preserves the extra key
      Gori::Settings.save.should be_true
      doc = JSON.parse(File.read(Gori::Settings.path))
      saved_rules = doc["rewriter"]["rules"].as_a
      saved_rules[0]["path"].as_s.should eq("/only-here")
    end
  end

  # The writers re-read the file before they touch a row; the inert check has to be made
  # against that re-read, not the caller's snapshot, or a key a newer gori wrote in between is
  # dropped by the rebuild (`update`) or the row is switched on (`set_enabled`).
  it "refuses to edit or enable a rule that turned inert on disk since it was loaded" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"next_rule_id": 2, "rules": [
          {"id": 1, "enabled": false, "name": "plain", "pattern": "a", "replacement": "b", "op": "replace"}
        ]}}
        JSON
      Gori::Settings.load
      Gori::Settings.rewriter_rules[0].inert?.should be_false
      write_settings(<<-JSON)
        {"rewriter": {"next_rule_id": 2, "rules": [
          {"id": 1, "enabled": false, "name": "plain", "pattern": "a", "replacement": "b", "op": "replace", "throttle": 5}
        ]}}
        JSON

      Gori::Settings.set_rewriter_rule_enabled(1_i64, true).should be_false
      Gori::Settings.update_rewriter_rule(1_i64, "request", "head", "a", "edited", "replace",
        "literal", "plain", "", "").should be_false
      rule = JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"][0]
      rule["throttle"].as_i.should eq(5)
      rule["replacement"].as_s.should eq("b")
      rule["enabled"].as_bool.should be_false

      # Turning it OFF stays allowed, and keeps the key.
      Gori::Settings.set_rewriter_rule_enabled(1_i64, false).should be_true
      JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"][0]["throttle"].as_i.should eq(5)
    end
  end

  # #1237: the short-circuit sub-kind. A row an older binary wrote carries neither key and reads
  # as the stub it always was; a label or args this binary cannot read are kept verbatim and the
  # row stays inert.
  it "derives respond for a row that predates it, and round-trips it once named" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "pattern": "/logo", "replacement": "200 OK", "op": "short_circuit", "body_file": "/tmp/logo.png"},
          {"id": 2, "enabled": true, "pattern": "/me", "replacement": "200 OK", "op": "short_circuit"},
          {"id": 3, "enabled": true, "pattern": "GET /s/", "replacement": "", "op": "short_circuit",
           "body_file": "/srv/js", "respond": "dir", "respond_args": "{\\"strip_prefix\\":\\"/s/\\"}"}
        ]}}
        JSON
      Gori::Settings.load
      rules = Gori::Settings.rewriter_rules
      rules.map(&.respond).should eq(["file", "inline", "dir"])
      rules[2].to_rule.args.strip_prefix.should eq("/s/")
      rules.none?(&.inert?).should be_true

      # A new rule writes both keys. The untouched rows follow the file (the 3-way merge), so the
      # older binary's rows stay exactly as that binary wrote them.
      Gori::Settings.add_rewriter_rule("request", "head", "/pay", "", "short_circuit", "literal",
        "", "", "", respond: "fault", respond_args: %({"fault":"reset"})).should eq(4_i64)
      rows = JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"].as_a
      rows.map(&.["respond"]?.try(&.as_s)).should eq([nil, nil, "dir", "fault"])
      # A rewrite rule, or a stub whose respond is the one its body file implies, is written
      # with exactly the keys it had — a gori built after #1252 holds an unknown key inert.
      Gori::Settings.add_rewriter_rule("request", "head", "X-A", "b", "set_header", "literal",
        "", "", "").should eq(5_i64)
      rows = JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"].as_a
      rows[4].as_h.has_key?("respond").should be_false
      rows[4].as_h.has_key?("respond_args").should be_false
      rows[2]["respond_args"].as_s.should eq(%({"strip_prefix":"/s/"}))
      rows[3]["respond_args"].as_s.should eq(%({"fault":"reset"}))
    end
  end

  it "keeps a respond label or args it cannot read, verbatim and inert" do
    with_rewriter_home do
      write_settings(<<-JSON)
        {"rewriter": {"rules": [
          {"id": 1, "enabled": true, "pattern": "/a", "replacement": "", "op": "short_circuit", "respond": "script"},
          {"id": 2, "enabled": true, "pattern": "/b", "replacement": "", "op": "short_circuit",
           "respond": "fault", "respond_args": {"fault": "reset", "throttle": 3}}
        ]}}
        JSON
      Gori::Settings.load
      rules = Gori::Settings.rewriter_rules
      rules[0].respond.should eq("script")
      rules[1].respond_args.should eq(%({"fault":"reset","throttle":3}))
      rules.all?(&.inert?).should be_true
      Gori::Settings.save.should be_true
      rows = JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"].as_a
      rows[0]["respond"].as_s.should eq("script")
      # An object is written back as the object a newer gori wrote, not as a string of it.
      rows[1]["respond_args"].as_h["throttle"].as_i.should eq(3)
    end
  end
end
