require "../spec_helper"
require "../support/mcp_harness"
require "file_utils"

# The global rule library is process-wide state AND a file: every global CRUD re-reads its own
# section from settings.json before it mutates, so an example that leaves a rule behind in the
# suite-wide `$GORI_HOME` hands it to the next one's `Rules.merged`. This one deliberately makes
# a delete FAIL, so it cannot clean up by deleting — it gets its own home instead, and forgets
# the reload cache on both edges (`forget_reloaded_sections` exists for exactly this: a fixture
# assigning the class properties behind the file's back).
private def with_global_library(&)
  before = Gori::Settings.rewriter_rules
  counter = Gori::Settings.rewriter_next_rule_id
  prev_home = ENV["GORI_HOME"]?
  dir = File.tempname("gori-mcp-rules-globals")
  Dir.mkdir_p(dir)
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.forget_reloaded_sections
    Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
    Gori::Settings.rewriter_next_rule_id = 1_i64
    yield
  ensure
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    Gori::Settings.rewriter_rules = before
    Gori::Settings.rewriter_next_rule_id = counter
    Gori::Settings.forget_reloaded_sections
    FileUtils.rm_rf(dir)
  end
end

describe Gori::MCP::Server do
  describe "colormarker rules" do
    it "creates, lists, toggles, reorders, and deletes a colour rule" do
      with_store do |store|
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_color_rule","arguments":{"when":"status:>=500","color":"red","style":"full","name":"prod 5xx"}}})
        payload = mcp_tool_payload(mcp_drive(store, create)[0])
        id = payload["id"].as_i64
        id.should_not eq(0)
        payload["color"].as_s.should eq("red")
        payload["style"].as_s.should eq("full")
        # `status:` carries an advisory (a pending flow has no status yet) — non-fatal, and
        # the only channel there is, since an InterceptFilter cannot fail to compile.
        payload["notes"][0].as_s.should contain("no response yet")

        listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_color_rules"}}))[0])
        listed["count"].as_i64.should eq(1)
        rule = listed["rules"][0]
        rule["when"].as_s.should eq("status:>=500")
        rule["scope"].as_s.should eq("project")
        rule["enabled"].as_bool.should be_true
        rule["name"].as_s.should eq("prod 5xx")

        toggle = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_color_rule_enabled","arguments":{"id":#{id},"enabled":false}}})
        mcp_tool_payload(mcp_drive(store, toggle)[0])["enabled"].as_bool.should be_false
        store.color_rules[0].enabled?.should be_false

        # Reorder is a SEMANTIC edit here — the first enabled match paints the row — so it is a
        # tool rather than a TUI-only affordance.
        second = %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"create_color_rule","arguments":{"when":"method:DELETE","color":"orange"}}})
        id2 = mcp_tool_payload(mcp_drive(store, second)[0])["id"].as_i64
        mv = %({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"move_color_rule","arguments":{"id":#{id2},"direction":"up"}}})
        mcp_tool_payload(mcp_drive(store, mv)[0])["moved"].as_s.should eq("up")
        store.color_rules.map(&.id).should eq([id2, id])
        # …and the edge is refused rather than silently doing nothing.
        mcp_drive(store, %({"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"move_color_rule","arguments":{"id":#{id2},"direction":"up"}}}))[0]["result"]["isError"].as_bool.should be_true

        del = %({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"delete_color_rule","arguments":{"id":#{id}}}})
        mcp_tool_payload(mcp_drive(store, del)[0])["deleted"].as_bool.should be_true
        store.color_rules.map(&.id).should eq([id2])
      end
    end

    # Every refusal here names a rule that would otherwise fail SILENTLY: an InterceptFilter
    # never fails to compile, so there is no parse error to lean on.
    it "refuses conditions and enum values that would never do what the caller meant" do
      with_store do |store|
        {
          %({"when":"host:"}),      # a term with an empty value is dropped ⇒ matches everything
          %({"when":"szie:>1000"}), # a field neither compiler implements ⇒ free-texted, never fires
          %({"when":"body~[bad"}),  # a regex that will not compile ⇒ a colour that never appears
          %({"when":"a","color":"chartreuse"}),
          %({"when":"a","style":"sideways"}),
        }.each_with_index do |args, i|
          call = %({"jsonrpc":"2.0","id":#{i + 1},"method":"tools/call","params":{"name":"create_color_rule","arguments":#{args}}})
          mcp_drive(store, call)[0]["result"]["isError"].as_bool.should be_true
        end
        store.color_rules.should be_empty # nothing was persisted by any of them
      end
    end

    # `would_paint` is the number that answers "will I see this", and it depends on WHERE the
    # rule would live: every global rule resolves before every project one, so a project rule
    # can never claim a row from a global candidate. Previewing everything as a project rule
    # reported 0 painted for a rule that paints every row.
    it "counts what resolves ahead of a preview candidate by the scope it would live in" do
      with_store do |store|
        3.times do |i|
          store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
            method: "GET", target: "/#{i}", http_version: "HTTP/1.1",
            head: "GET /#{i} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil,
            source: Gori::FlowSource::Kind::Proxy))
        end
        store.insert_color_rule("host:acme", "red", Gori::Store::MarkerStyle::Full, "claims", true)

        as_project = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"preview_color_rule","arguments":{"when":"host:acme"}}})
        p1 = mcp_tool_payload(mcp_drive(store, as_project)[0])
        p1["scope"].as_s.should eq("project")
        p1["would_match"].as_i64.should eq(3)
        p1["would_paint"].as_i64.should eq(0) # the project rule above it claims all three

        as_global = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"preview_color_rule","arguments":{"when":"host:acme","scope":"global"}}})
        p2 = mcp_tool_payload(mcp_drive(store, as_global)[0])
        p2["scope"].as_s.should eq("global")
        p2["would_match"].as_i64.should eq(3)
        p2["would_paint"].as_i64.should eq(3) # …and cannot claim anything from a global one

        # An unrecognised scope is refused, not clamped — the same answer every other tool gives.
        bad = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"preview_color_rule","arguments":{"when":"host:acme","scope":"globl"}}})
        mcp_drive(store, bad)[0]["result"]["isError"].as_bool.should be_true
      end
    end

    it "manages custom colours, which a rule can then reference on any surface" do
      before = Gori::Settings.colormarker_colors
      begin
        Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor
        with_store do |store|
          create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_custom_color","arguments":{"name":"Coral","hex":"ff6b6b"}}})
          payload = mcp_tool_payload(mcp_drive(store, create)[0])
          payload["name"].as_s.should eq("coral") # name + hex normalised
          payload["hex"].as_s.should eq("#ff6b6b")

          listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_custom_colors"}}))[0])
          listed["count"].as_i64.should eq(1)
          listed["colors"][0]["name"].as_s.should eq("coral")

          # A rule may now paint with the custom name — validation accepts it where it once
          # refused any non-built-in word.
          rule = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_color_rule","arguments":{"when":"host:h.test","color":"coral"}}})
          mcp_tool_payload(mcp_drive(store, rule)[0])["color"].as_s.should eq("coral")

          # A built-in word and a duplicate are both refused, said out loud.
          mcp_drive(store, %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"create_custom_color","arguments":{"name":"red","hex":"#000000"}}}))[0]["result"]["isError"].as_bool.should be_true
          mcp_drive(store, %({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"create_custom_color","arguments":{"name":"coral","hex":"#000000"}}}))[0]["result"]["isError"].as_bool.should be_true

          # Editing in place. `Settings.update_colormarker_color` had exactly one caller (the
          # TUI's colour editor), so an agent could only delete + re-add — which is a different
          # action: between the two, every rule naming the colour paints a fallback hue.
          recolour = %({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"update_custom_color","arguments":{"name":"coral","hex":"#123456"}}})
          recoloured = mcp_tool_payload(mcp_drive(store, recolour)[0])
          recoloured["name"].as_s.should eq("coral") # a hex-only edit does not rename
          recoloured["hex"].as_s.should eq("#123456")
          recoloured["renamed_from"]?.should be_nil

          rename = %({"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"update_custom_color","arguments":{"name":"coral","new_name":"Salmon"}}})
          renamed = mcp_tool_payload(mcp_drive(store, rename)[0])
          renamed["name"].as_s.should eq("salmon")
          renamed["hex"].as_s.should eq("#123456") # the unnamed half is carried over, not reset
          renamed["renamed_from"].as_s.should eq("coral")
          # The rule created above still names "coral" and now paints a fallback hue; the CLI
          # twin warns about that, and so does this reply.
          renamed["warning"].as_s.should contain("still name 'coral' (project #")

          # An unknown colour, a no-op call and a built-in name are all refused rather than
          # silently doing nothing.
          mcp_drive(store, %({"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"update_custom_color","arguments":{"name":"nope","hex":"#000000"}}}))[0]["result"]["isError"].as_bool.should be_true
          mcp_drive(store, %({"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"update_custom_color","arguments":{"name":"salmon"}}}))[0]["result"]["isError"].as_bool.should be_true
          mcp_drive(store, %({"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"update_custom_color","arguments":{"name":"salmon","new_name":"green"}}}))[0]["result"]["isError"].as_bool.should be_true

          del = %({"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"delete_custom_color","arguments":{"name":"salmon"}}})
          deleted = mcp_tool_payload(mcp_drive(store, del)[0])
          deleted["deleted"].as_bool.should be_true
          deleted["warning"].raw.should be_nil # no rule names "salmon"
          Gori::Settings.colormarker_colors.should be_empty
        end
      ensure
        Gori::Settings.colormarker_colors = before
      end
    end

    it "previews without creating, and separates what MATCHES from what would be PAINTED" do
      with_store do |store|
        mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_color_rule","arguments":{"when":"host:h.test","color":"blue"}}}))
        pv = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"preview_color_rule","arguments":{"when":"body:secret"}}}))[0])
        pv["would_match"].as_i64.should eq(0) # nothing captured in this store to match
        pv["would_paint"].as_i64.should eq(0)
        # The note is now the OPPOSITE claim: `body:` works here, and reaches further than the
        # same term in the filter bar does.
        pv["notes"][0].as_s.should contain("scans here rather than reading the text index")
        pv["notes"][0].as_s.should contain("as CAPTURED") # ...and says what that costs
        store.color_rules.size.should eq(1)               # the preview created nothing
      end
    end

    # The scope half, and the agree-again rule: an override exists ONLY while it differs.
    it "creates a GLOBAL colour rule, overrides it per project, and refuses an unknown scope" do
      before = Gori::Settings.colormarker_rules
      counter = Gori::Settings.colormarker_next_rule_id
      begin
        Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
        Gori::Settings.colormarker_next_rule_id = 1_i64
        with_store do |store|
          create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_color_rule","arguments":{"when":"host:cdn","color":"blue","style":"strip","scope":"global"}}})
          payload = mcp_tool_payload(mcp_drive(store, create)[0])
          payload["scope"].as_s.should eq("global")
          id = payload["id"].as_i64
          store.color_rules.should be_empty # not a project row
          Gori::Settings.colormarker_rules.size.should eq(1)

          listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_color_rules"}}))[0])
          rule = listed["rules"][0]
          rule["scope"].as_s.should eq("global")
          rule["overridden"].as_bool.should be_false
          rule["default_enabled"].as_bool.should be_true

          # Disabling WITHOUT `everywhere` is this project's override — the library still says on.
          off = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_color_rule_enabled","arguments":{"id":#{id},"scope":"global","enabled":false}}})
          mcp_tool_payload(mcp_drive(store, off)[0])["enabled"].as_bool.should be_false
          Gori::Settings.colormarker_rules.first.enabled.should be_true
          store.colormarker_overrides[id].should be_false

          # Setting it back to the library's OWN default drops the override rather than pinning
          # it, so this project keeps following a later change to that default.
          on = %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"set_color_rule_enabled","arguments":{"id":#{id},"scope":"global","enabled":true}}})
          mcp_tool_payload(mcp_drive(store, on)[0])["enabled"].as_bool.should be_true
          store.colormarker_overrides.should be_empty

          # …and `everywhere` writes the default itself.
          everywhere = %({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"set_color_rule_enabled","arguments":{"id":#{id},"scope":"global","enabled":false,"everywhere":true}}})
          mcp_tool_payload(mcp_drive(store, everywhere)[0])["everywhere"].as_bool.should be_true
          Gori::Settings.colormarker_rules.first.enabled.should be_false

          # An id that exists in the OTHER scope is not this rule.
          mcp_drive(store, %({"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"delete_color_rule","arguments":{"id":#{id}}}}))[0]["result"]["isError"].as_bool.should be_true
          Gori::Settings.colormarker_rules.size.should eq(1)

          # A typo'd scope is REFUSED, never clamped to project.
          mcp_drive(store, %({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"delete_color_rule","arguments":{"id":#{id},"scope":"globl"}}}))[0]["result"]["isError"].as_bool.should be_true

          # Re-override, then delete: the disagreement dies with the rule.
          mcp_drive(store, %({"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"set_color_rule_enabled","arguments":{"id":#{id},"scope":"global","enabled":true}}}))
          store.colormarker_overrides.should_not be_empty
          del = %({"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"delete_color_rule","arguments":{"id":#{id},"scope":"global"}}})
          mcp_tool_payload(mcp_drive(store, del)[0])["deleted"].as_bool.should be_true
          Gori::Settings.colormarker_rules.should be_empty
          store.colormarker_overrides.should be_empty
        end
      ensure
        Gori::Settings.colormarker_rules = before
        Gori::Settings.colormarker_next_rule_id = counter
      end
    end
  end

  # #1237: the short-circuit sub-kinds through MCP — the same engine and the same validator the
  # CLI and the TUI use, so an agent cannot build a rule the others would refuse.
  describe "json ops (#1599)" do
    it "creates a json rule on the body by default, edits it, and previews it" do
      with_store do |store|
        mcp_seed_flow(store, "acme.test", "GET", "/api/me", 200,
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", %({"isAdmin":false}).to_slice)
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"json_set","target":"response","pattern":"$.isAdmin","replacement":"true"}}})
        created = mcp_tool_payload(mcp_drive(store, create)[0])
        created["part"].as_s.should eq("body")
        created["op"].as_s.should eq("json_set")
        store.match_rules.first.part.body?.should be_true

        update = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{created["id"]},"op":"json_remove","part":"ws"}}})
        mcp_tool_payload(mcp_drive(store, update)[0])["part"].as_s.should eq("ws")

        preview = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"preview_rule","arguments":{"op":"json_set","target":"response","pattern":"$.isAdmin","replacement":"true"}}})
        mcp_tool_payload(mcp_drive(store, preview)[0])["would_match"].as_i.should eq(1)
      end
    end

    it "refuses a head part, a bad path or a value that is not JSON, naming the argument" do
      with_store do |store|
        {
          { %({"op":"json_set","pattern":"$.a","replacement":"1","part":"head"}), "part" },
          { %({"op":"json_set","pattern":"$..a","replacement":"1"}), "pattern" },
          { %({"op":"json_remove","pattern":"$"}), "pattern" },
          { %({"op":"json_set","pattern":"$.a","replacement":"admin"}), "replacement" },
        }.each do |(args, field)|
          call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":#{args}}})
          res = mcp_drive(store, call)[0]["result"]
          res["isError"].as_bool.should be_true
          res["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
          res["structuredContent"]["field"].as_s.should eq(field)
        end
        store.match_rules.should be_empty
      end
    end
  end

  describe "mock rules (#1237)" do
    it "creates a map-local rule and a fault rule, and lists their sub-kind" do
      with_store do |store|
        dir = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"GET /static/","dir":"/srv/js","strip_prefix":"/static/","fallthrough":true}}})
        created = mcp_tool_payload(mcp_drive(store, dir)[0])
        created["respond"].as_s.should eq("dir")
        fault = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/pay","fault":"reset","delay_ms":250}}})
        mcp_tool_payload(mcp_drive(store, fault)[0])["respond"].as_s.should eq("fault")

        rules = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_rules"}}))[0])["rules"]
        rules[0]["respond"].as_s.should eq("dir")
        rules[0]["body_file"].as_s.should eq(File.expand_path("/srv/js"))
        rules[0]["respond_args"]["strip_prefix"].as_s.should eq("/static/")
        rules[0]["fallthrough"].as_bool.should be_true
        rules[1]["respond"].as_s.should eq("fault")
        rules[1]["respond_args"]["fault"].as_s.should eq("reset")
        rules[1]["respond_args"]["delay_ms"].as_i.should eq(250)
      end
    end

    it "refuses a shape the proxy could only fail on, with the shared validator's reason" do
      with_store do |store|
        {
          %({"op":"short_circuit","pattern":"/p","fault":"reset","replacement":"200 OK"}),
          %({"op":"short_circuit","pattern":"/p","dir":"/srv","strip_prefix":"static"}),
          %({"op":"short_circuit","pattern":"/p","dir":"/srv","body_file":"/x"}),
          %({"op":"short_circuit","pattern":"/p","fault":"slowloris"}),
          %({"op":"short_circuit","pattern":"/p","replacement":"200 OK","fallthrough":true}),
          %({"op":"short_circuit","pattern":"/p","fault":"close","delay_ms":999999}),
          %({"op":"short_circuit","pattern":"/p","fault":"close","delay_ms":3000000000}),
          %({"op":"short_circuit","pattern":"/p","fault":"slowloris","hang_ms":1e30}),
          %({"op":"replace","pattern":"/p","fault":"close"}),
        }.each do |args|
          call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":#{args}}})
          res = mcp_drive(store, call)[0]["result"]
          res["isError"].as_bool.should be_true
          res["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        end
        store.match_rules.should be_empty
      end
    end

    it "snapshots a captured response with from_flow_id, and refuses one it cannot" do
      with_store do |store|
        flow = mcp_seed_flow(store, "acme.test", "GET", "/api/me?x=1", 200,
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", %({"isAdmin":false}).to_slice)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","from_flow_id":#{flow}}}})
        created = mcp_tool_payload(mcp_drive(store, call)[0])
        created["match"].as_s.should eq("regex")
        rule = store.match_rules.first
        rule.host.should eq("acme.test")
        rule.pattern.should eq("\\AGET /api/me(\\?| )")
        rule.replacement.should eq("HTTP/1.1 200 OK\nContent-Type: application/json\n\n{\"isAdmin\":false}")

        pending = mcp_seed_flow(store, "acme.test", "GET", "/pending")
        refused = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","from_flow_id":#{pending}}}})
        res = mcp_drive(store, refused)[0]["result"]
        res["isError"].as_bool.should be_true
        res["structuredContent"]["error_code"].as_s.should eq(Gori::MockFromFlow::NO_RESPONSE)
        store.match_rules.size.should eq(1)
      end
    end

    # A client that sends every schema property sends "" for the ones it leaves alone, so with
    # from_flow_id an empty host or replacement keeps the flow's draft; '*' is all hosts.
    it "keeps the draft for empty fields and takes '*' as all hosts" do
      with_store do |store|
        flow = mcp_seed_flow(store, "api.acme.test", "GET", "/me", 200,
          "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n", "ok".to_slice)
        filled = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","from_flow_id":#{flow},"host":"","replacement":"","pattern":""}}})
        mcp_tool_payload(mcp_drive(store, filled)[0])
        store.match_rules.last.host.should eq("api.acme.test")
        all = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","from_flow_id":#{flow},"host":"*"}}})
        mcp_tool_payload(mcp_drive(store, all)[0])
        store.match_rules.last.host.should eq("*")
        Gori::Rules.host_matches?("*", "other.test").should be_true
      end
    end

    # A partial update keeps every sub-kind field it does not name.
    it "updates one mock argument and keeps the others" do
      with_store do |store|
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/pay","fault":"hang","hang_ms":5000}}})
        id = mcp_tool_payload(mcp_drive(store, create)[0])["id"].as_i64
        upd = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"delay_ms":100}}})
        mcp_tool_payload(mcp_drive(store, upd)[0])["updated"].as_bool.should be_true
        rule = store.match_rules.first
        rule.respond.fault?.should be_true
        rule.args.fault.should eq(Gori::Store::FaultKind::Hang)
        rule.args.hang_ms.should eq(5000)
        rule.args.delay_ms.should eq(100)
      end
    end

    # A non-short-circuit rule's unknown respond label is not rewritten to `inline` by an edit.
    it "keeps a raw respond label on a non-short-circuit rule it edits" do
      with_store do |store|
        id = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-A", "b",
          op: Gori::Store::RuleOp::SetHeader)
        store.@db.exec(%(UPDATE match_rules SET respond = 'future_resp', respond_args = '{"future":1}' WHERE id = ?), id)
        upd = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"name":"edited"}}})
        mcp_tool_payload(mcp_drive(store, upd)[0])["updated"].as_bool.should be_true
        rule = store.match_rules.first
        rule.name.should eq("edited")
        rule.respond_label.should eq("future_resp")
        rule.respond_args.should eq(%({"future":1}))
      end
    end

    # Switching a rule to another answer drops what the new one does not read, as the TUI's
    # `source:` row does — rather than carrying it over for the validator to refuse.
    it "switches an existing rule to another answer" do
      with_store do |store|
        hang = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/pay","fault":"hang","hang_ms":5000}}})
        id = mcp_tool_payload(mcp_drive(store, hang)[0])["id"].as_i64
        to_close = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"fault":"close"}}})
        mcp_tool_payload(mcp_drive(store, to_close)[0])["updated"].as_bool.should be_true
        store.match_rules.first.respond_args.should eq(%({"fault":"close"}))

        dir = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"GET /s/","dir":"/srv","strip_prefix":"/s/"}}})
        did = mcp_tool_payload(mcp_drive(store, dir)[0])["id"].as_i64
        to_inline = %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{did},"respond":"inline","replacement":"200 OK"}}})
        mcp_tool_payload(mcp_drive(store, to_inline)[0])["updated"].as_bool.should be_true
        rule = store.match_rules.find! { |r| r.id == did }
        rule.respond.inline?.should be_true
        rule.respond_args.should eq("")
        rule.body_file.should eq("")
      end
    end

    # A client that fills every schema property sends the mocking arguments empty.
    it "reads empty mocking arguments as absent, on a plain rule and a stub" do
      with_store do |store|
        blank = %("respond":"","dir":"","strip_prefix":"","fallthrough":false,"fault":"","delay_ms":0,"from_flow_id":0)
        plain = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"a","replacement":"b",#{blank}}}})
        mcp_tool_payload(mcp_drive(store, plain)[0])["id"].as_i64.should be > 0
        stub = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/x","replacement":"200 OK",#{blank}}}})
        mcp_tool_payload(mcp_drive(store, stub)[0])["respond"].as_s.should eq("inline")
      end
    end

    it "moves a dir rule's directory through body_file, and refuses two answers at once" do
      with_store do |store|
        dir = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"GET /s/","dir":"/srv/a","strip_prefix":"/s/"}}})
        id = mcp_tool_payload(mcp_drive(store, dir)[0])["id"].as_i64
        move = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"body_file":"/srv/b"}}})
        mcp_tool_payload(mcp_drive(store, move)[0])["updated"].as_bool.should be_true
        rule = store.match_rules.first
        rule.respond.dir?.should be_true
        rule.body_file.should eq(File.expand_path("/srv/b"))
        rule.args.strip_prefix.should eq("/s/")

        both = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/p","dir":"/x","fault":"reset"}}})
        mcp_drive(store, both)[0]["result"]["isError"].as_bool.should be_true
        named = %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/p","respond":"inline","replacement":"200 OK","fault":"reset"}}})
        mcp_drive(store, named)[0]["result"]["isError"].as_bool.should be_true
        store.match_rules.size.should eq(1)
      end
    end

    it "switches a stub to a fault without making the caller blank the response" do
      with_store do |store|
        stub = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/p","replacement":"200 OK\\n\\nhi"}}})
        id = mcp_tool_payload(mcp_drive(store, stub)[0])["id"].as_i64
        upd = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"fault":"reset"}}})
        mcp_tool_payload(mcp_drive(store, upd)[0])["updated"].as_bool.should be_true
        rule = store.match_rules.first
        rule.respond.fault?.should be_true
        rule.replacement.should eq("")
      end
    end

    it "names the replacement, with the format, for a stub that does not parse" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","pattern":"/x","replacement":"hello"}}})
        res = mcp_drive(store, call)[0]["result"]["structuredContent"]
        res["field"].as_s.should eq("replacement")
        res["message"].as_s.should contain("status line")
      end
    end

    it "lists the sub-kind only on a short-circuit rule" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"a","replacement":"b"}}})
        mcp_drive(store, call)
        rule = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_rules"}}))[0])["rules"][0]
        rule.as_h.has_key?("respond").should be_false
      end
    end

    it "refuses a literal match for a pattern it drafted, which could never match" do
      with_store do |store|
        flow = mcp_seed_flow(store, "acme.test", "GET", "/api/me", 200, "HTTP/1.1 200 OK\r\n\r\n", "ok".to_slice)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"op":"short_circuit","from_flow_id":#{flow},"match":"literal"}}})
        res = mcp_drive(store, call)[0]["result"]
        res["isError"].as_bool.should be_true
        res["structuredContent"]["message"].as_s.should contain("regex")
        store.match_rules.should be_empty
      end
    end
  end

  describe "match&replace rules" do
    it "creates, lists, toggles, and deletes a rule" do
      with_store do |store|
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"secret","replacement":"REDACTED","target":"response","part":"body"}}})
        id = mcp_tool_payload(mcp_drive(store, create)[0])["id"].as_i64
        id.should_not eq(0)

        listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_rules"}}))[0])
        listed["count"].as_i64.should eq(1)
        rule = listed["rules"][0]
        rule["pattern"].as_s.should eq("secret")
        rule["target"].as_s.should eq("response")
        rule["part"].as_s.should eq("body")
        rule["enabled"].as_bool.should be_true

        toggle = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_rule_enabled","arguments":{"id":#{id},"enabled":false}}})
        mcp_tool_payload(mcp_drive(store, toggle)[0])["enabled"].as_bool.should be_false
        store.match_rules[0].enabled?.should be_false

        del = %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":#{id}}}})
        mcp_tool_payload(mcp_drive(store, del)[0])["deleted"].as_bool.should be_true
        store.match_rules.should be_empty
      end
    end

    it "lists an unknown rule as inert, refuses enable/edit, and still allows deletion" do
      with_store do |store|
        id = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "POST /pay", "HTTP/1.1 200 OK", name: "future rule")
        store.@db.exec("UPDATE match_rules SET op = 'future_short_circuit', part = 'future_head' WHERE id = ?", id)

        listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_rules"}}))[0])
        rule = listed["rules"][0]
        rule["op"].as_s.should eq("future_short_circuit")
        rule["part"].as_s.should eq("future_head")
        rule["inert"].as_bool.should be_true
        rule["inert_reason"].as_s.should contain("unknown op \"future_short_circuit\"")

        enable = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"set_rule_enabled","arguments":{"id":#{id},"enabled":true}}})
        refused_enable = mcp_drive(store, enable)[0]["result"]
        refused_enable["isError"].as_bool.should be_true
        refused_enable["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        refused_enable["structuredContent"]["message"].as_s.should contain("cannot enable")
        store.match_rules.first.enabled?.should be_true

        update = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"replacement":"changed"}}})
        refused_update = mcp_drive(store, update)[0]["result"]
        refused_update["isError"].as_bool.should be_true
        refused_update["structuredContent"]["message"].as_s.should contain("cannot edit")
        store.match_rules.first.replacement.should eq("HTTP/1.1 200 OK")

        delete = %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":#{id}}}})
        mcp_tool_payload(mcp_drive(store, delete)[0])["deleted"].as_bool.should be_true
        store.match_rules.should be_empty
      end
    end

    # `ConfigLog` is recorded at the MODEL — see its header, which says one site there covers
    # TUI, CLI and MCP at once — but this tool family wrote straight at `Store`/`Settings` and
    # never reached it. So `rule_add`/`rule_update`/`rule_toggle`/`rule_remove` were events NO
    # headless surface ever emitted: an agent could install a rule that injects `$SESSION` into
    # every request, or one that answers an endpoint and never dials it, and the project's
    # config feed carried only `agent | "create_rule ok"` — the call, never the value.
    it "writes the config feed for every rule mutation, the way the TUI does" do
      with_store do |store|
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"tok_SECRET","replacement":"REDACTED","name":"redact"}}})
        id = mcp_tool_payload(mcp_drive(store, create)[0])["id"].as_i64
        upd = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"replacement":"gone"}}})
        mcp_tool_payload(mcp_drive(store, upd)[0])["updated"].as_bool.should be_true
        off = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_rule_enabled","arguments":{"id":#{id},"enabled":false}}})
        mcp_tool_payload(mcp_drive(store, off)[0])["enabled"].as_bool.should be_false
        del = %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":#{id}}}})
        mcp_tool_payload(mcp_drive(store, del)[0])["deleted"].as_bool.should be_true

        store.flush
        rows = store.events_recent(50, source: Gori::ConfigLog::SOURCE).rows
        rows.map(&.kind).sort!.should eq(["rule_add", "rule_remove", "rule_toggle", "rule_update"])
        rows.all?(&.message.includes?("redact")).should be_true
        # By IDENTITY, never the bytes. The motivating rule is a redaction, which puts the
        # token in the PATTERN and a harmless placeholder in the replacement, so a line that
        # echoed either half would leak the thing the rule exists to strip.
        rows.any?(&.message.includes?("tok_SECRET")).should be_false
        rows.any?(&.message.includes?("REDACTED")).should be_false
      end
    end

    # Presets (#821): list_rule_presets is read-only; create_rule_from_preset installs the
    # catalog's rules through the same insert path create_rule uses, so they are ordinary rows.
    it "lists presets and installs one as ordinary Match & Replace rules" do
      with_store do |store|
        presets = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_rule_presets"}}))[0])
        presets["items"].as_a.map(&.["key"].as_s).should contain("remove-csp")

        add = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_rule_from_preset","arguments":{"preset":"remove-csp"}}})
        res = mcp_tool_payload(mcp_drive(store, add)[0])
        res["created"].as_i64.should eq(2)
        res["ids"].as_a.size.should eq(2)
        store.match_rules.size.should eq(2)
        store.match_rules.all?(&.op.remove_header?).should be_true
        # And it shows up in list_rules like any hand-authored rule.
        listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_rules"}}))[0])
        listed["count"].as_i64.should eq(2)
      end
    end

    it "refuses an unknown preset key without persisting anything" do
      with_store do |store|
        bad = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule_from_preset","arguments":{"preset":"nope"}}})
        resp = mcp_drive(store, bad)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        resp["structuredContent"]["field"].as_s.should eq("preset")
        store.match_rules.should be_empty
      end
    end

    it "gates create_rule_from_preset in read-only mode but keeps list_rule_presets" do
      with_store do |store|
        list = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_rule_presets"}}), allow_actions: false)[0]
        list["result"]["isError"]?.try(&.as_bool).should_not be_true
        add = mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_rule_from_preset","arguments":{"preset":"remove-csp"}}}), allow_actions: false)[0]
        add["result"]["isError"].as_bool.should be_true
        store.match_rules.should be_empty
      end
    end

    # The scope half: a global rule lives in settings.json and applies in EVERY project, so
    # every by-id tool takes a `scope` alongside the id — the two stores number independently.
    it "creates a GLOBAL rule, overrides it per project, and refuses an unknown scope" do
      before = Gori::Settings.rewriter_rules
      counter = Gori::Settings.rewriter_next_rule_id
      begin
        Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
        Gori::Settings.rewriter_next_rule_id = 1_i64
        with_store do |store|
          create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"Server: nginx","replacement":"Server: gori","target":"response","scope":"global"}}})
          payload = mcp_tool_payload(mcp_drive(store, create)[0])
          payload["scope"].as_s.should eq("global")
          id = payload["id"].as_i64
          store.match_rules.should be_empty # not a project row
          Gori::Settings.rewriter_rules.size.should eq(1)

          listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_rules"}}))[0])
          rule = listed["rules"][0]
          rule["scope"].as_s.should eq("global")
          rule["enabled"].as_bool.should be_true
          rule["overridden"].as_bool.should be_false
          rule["default_enabled"].as_bool.should be_true

          # Disabling WITHOUT `everywhere` is this project's override — the library still says on.
          off = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_rule_enabled","arguments":{"id":#{id},"scope":"global","enabled":false}}})
          mcp_tool_payload(mcp_drive(store, off)[0])["enabled"].as_bool.should be_false
          Gori::Settings.rewriter_rules.first.enabled.should be_true
          store.rewriter_overrides[id].should be_false
          again = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_rules"}}))[0])
          again["rules"][0]["overridden"].as_bool.should be_true
          again["rules"][0]["default_enabled"].as_bool.should be_true

          # …and with it, the default itself.
          everywhere = %({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"set_rule_enabled","arguments":{"id":#{id},"scope":"global","enabled":false,"everywhere":true}}})
          mcp_tool_payload(mcp_drive(store, everywhere)[0])["everywhere"].as_bool.should be_true
          Gori::Settings.rewriter_rules.first.enabled.should be_false

          # An id that exists in the OTHER scope is not this rule.
          missing = %({"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":#{id}}}})
          mcp_drive(store, missing)[0]["result"]["isError"].as_bool.should be_true
          Gori::Settings.rewriter_rules.size.should eq(1)

          # A typo'd scope is REFUSED, never clamped to project — clamping would report
          # success for an edit the caller meant to make everywhere.
          bad = %({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":#{id},"scope":"globl"}}})
          mcp_drive(store, bad)[0]["result"]["isError"].as_bool.should be_true

          del = %({"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":#{id},"scope":"global"}}})
          mcp_tool_payload(mcp_drive(store, del)[0])["deleted"].as_bool.should be_true
          Gori::Settings.rewriter_rules.should be_empty
          store.rewriter_overrides.should be_empty # the disagreement dies with the rule
        end
      ensure
        Gori::Settings.rewriter_rules = before
        Gori::Settings.rewriter_next_rule_id = counter
      end
    end

    # `delete_rule` kept a LOCAL copy of the model's global delete, and it swept this project's
    # `rewriter_overrides` UNCONDITIONALLY. By the time that ran, `rule_exists?` above had
    # already ruled out the "no such rule" case the sweep is for — so the only way to reach it
    # with a false answer was "settings not saved", where the rule is still in the library on
    # disk. Clearing the override there drops this project back to the library's DEFAULT: a
    # rule the operator had switched off here turns back ON and resumes rewriting live traffic,
    # under a reply that says the rule is unchanged. `Rules#remove` captures which of the two
    # it was BEFORE the delete, because afterwards they are indistinguishable.
    it "keeps this project's override when a global delete does not commit" do
      with_global_library do
        with_store do |store|
          create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"A","replacement":"B","scope":"global"}}})
          id = mcp_tool_payload(mcp_drive(store, create)[0])["id"].as_i64
          off = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"set_rule_enabled","arguments":{"id":#{id},"scope":"global","enabled":false}}})
          mcp_tool_payload(mcp_drive(store, off)[0])["enabled"].as_bool.should be_false
          store.rewriter_overrides[id]?.should be_false # off HERE, on everywhere else

          # Point settings at a path whose parent is a plain file, so `save` fails and the
          # delete answers false with the rule still in the library.
          blocker = File.tempname("gori-mcp-settings-blocked", "")
          File.write(blocker, "")
          prev = Gori::Settings.path_override
          begin
            Gori::Settings.path_override = File.join(blocker, "settings.json")
            del = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":#{id},"scope":"global"}}})
            mcp_drive(store, del)[0]["result"]["isError"].as_bool.should be_true
          ensure
            Gori::Settings.path_override = prev
            File.delete?(blocker)
          end

          store.rewriter_overrides[id]?.should be_false # still off here, as the reply says
        end
      end
    end

    it "rejects an invalid target on create (persists nothing)" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"x","target":"sideways"}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]["isError"].as_bool.should be_true
        store.match_rules.should be_empty
      end
    end

    # The same "persists nothing" contract, on the EXTRACT tools. It did not hold: the rule
    # was written first and `enabled` was read after, so a rejected call left a live, ENABLED
    # extract rule behind — already observing every matching response and binding its name for
    # Match&Replace injection. `bool_arg` raises on a non-boolean, and clients that stringify
    # booleans (`"enabled": "yes"`) are exactly what its own comment warns about.
    it "rejects a non-boolean 'enabled' on extract create WITHOUT leaving the rule behind" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_extract_rule",) +
               %("arguments":{"name":"SESSION","kind":"cookie","selector":"sid","enabled":"yes"}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        # The caller's argument, so INVALID_ARGUMENT — not the catch-all's INTERNAL.
        resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        store.extract_rules.should be_empty
      end
    end

    it "rejects a non-boolean 'enabled' on extract update WITHOUT committing the other fields" do
      with_store do |store|
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_extract_rule",) +
                 %("arguments":{"name":"SESSION","kind":"cookie","selector":"sid"}}})
        id = mcp_tool_payload(mcp_drive(store, create)[0])["id"].as_i64
        call = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_extract_rule",) +
               %("arguments":{"id":#{id},"selector":"other","enabled":"nope"}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        store.extract_rules.first.selector.should eq("sid") # unchanged
      end
    end

    # The rule object `gori run rewriter extract --format json` prints too, key for key and in
    # the same order — one listing, two surfaces. `bound` is this server's own: a CLI listing is a
    # process that observed no response.
    it "lists an extract rule under the CLI's field names, in the CLI's order" do
      with_store do |store|
        id = store.insert_extract_rule("CSRF", "path:/login", Gori::ExtractKind::Position,
          pos_start: 3, pos_end: 9, host: "acme.test", enabled: false)
        r = tools_for(store).call("list_extract_rules", JSON.parse("{}"))
        r.is_error.should be_false
        payload = JSON.parse(r.text)
        payload["count"].as_i.should eq(1)
        rule = payload["rules"][0]
        rule.as_h.keys.should eq(%w[id enabled name when host kind selector pos_start pos_end bound])
        rule["id"].as_i64.should eq(id)
        rule["enabled"].as_bool.should be_false
        rule["name"].as_s.should eq("CSRF")
        rule["when"].as_s.should eq("path:/login")
        rule["host"].as_s.should eq("acme.test")
        rule["kind"].as_s.should eq("position")
        rule["selector"].as_s.should eq("")
        rule["pos_start"].as_i.should eq(3)
        rule["pos_end"].as_i.should eq(9)
      end
    end

    it "rejects an unrecognized match kind instead of silently coercing to literal" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"x","match":"regex-ignorecase"}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        resp["structuredContent"]["field"].as_s.should eq("match")
        store.match_rules.should be_empty # not coerced into a stray literal rule
      end
    end

    it "still accepts the valid regex/literal match kinds" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"a\\\\d+","replacement":"x","match":"regex"}}})
        mcp_tool_payload(mcp_drive(store, call)[0])["match"].as_s.should eq("regex")
        store.match_rules[0].match_kind.regex?.should be_true
      end
    end

    it "creates a rule already disabled (atomic) with enabled:false" do
      with_store do |store|
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"x","enabled":false}}})
        mcp_tool_payload(mcp_drive(store, create)[0])["enabled"].as_bool.should be_false
        store.match_rules[0].enabled?.should be_false # never live between create and disable
      end
    end

    it "updates an existing rule's pattern/part in place" do
      with_store do |store|
        id = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "old", "")
        upd = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"update_rule","arguments":{"id":#{id},"pattern":"new","part":"body"}}})
        mcp_tool_payload(mcp_drive(store, upd)[0])["updated"].as_bool.should be_true
        r = store.match_rules[0]
        r.pattern.should eq("new")
        r.part.body?.should be_true
        r.target.request?.should be_true # unchanged field preserved
      end
    end

    it "previews a rule's match count without creating it" do
      with_store do |store|
        mcp_seed_flow(store, "auth.test", "GET", "/x", 200) # request head has "auth.test"
        mcp_seed_flow(store, "other.test", "GET", "/y", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"preview_rule","arguments":{"pattern":"auth.test","target":"request","part":"head"}}})
        p = mcp_tool_payload(mcp_drive(store, call)[0])
        p["would_match"].as_i.should eq(1)
        p["scanned"].as_i.should eq(2)
        store.match_rules.should be_empty # preview creates nothing
      end
    end

    it "names the compile error for a bad regex on create_rule, update_rule and preview_rule (#1785)" do
      with_store do |store|
        id = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "old", "")
        bad = {"pattern" => JSON::Any.new("a(b"), "match" => JSON::Any.new("regex")}
        {
          {"create_rule", bad},
          {"update_rule", bad.merge({"id" => JSON::Any.new(id)})},
          {"preview_rule", bad},
        }.each do |tool, args|
          call = {"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
                  "params" => {"name" => tool, "arguments" => args}}.to_json
          resp = mcp_drive(store, call)[0]["result"]
          resp["isError"].as_bool.should be_true
          resp["structuredContent"]["field"].as_s.should eq("pattern")
          resp["structuredContent"]["message"].as_s.should contain("failed to compile: missing closing parenthesis at 3")
        end
        store.match_rules.map(&.pattern).should eq(["old"]) # nothing created, nothing changed
      end
    end

    it "rejects an uncompilable regex in preview_rule instead of a fake 0-match result" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"preview_rule","arguments":{"pattern":"[invalid\(regex","match":"regex"}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
        resp["structuredContent"]["field"].as_s.should eq("pattern")
        store.match_rules.should be_empty
      end
    end

    it "reports an error for delete/toggle of an unknown rule id" do
      with_store do |store|
        del = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delete_rule","arguments":{"id":999}}})
        mcp_drive(store, del)[0]["result"]["isError"].as_bool.should be_true
      end
    end

    # A rule that injects a session is where a project keeps one in the clear.
    it "masks credential header values in list_rules unless asked" do
      with_store do |store|
        tools = tools_for(store)
        add = ->(args : Hash(String, String)) { tools.call("create_rule", JSON.parse(args.to_json)).is_error.should be_false }
        add.call({"pattern" => "Authorization", "op" => "set_header", "replacement" => "Bearer s3cr3t-a"})
        add.call({"pattern" => "X-Trace", "op" => "add_header", "replacement" => "on"})
        add.call({"pattern" => "Cookie: sid=s3cr3t-b", "replacement" => "Cookie: sid=s3cr3t-c\r\nX-Role: admin"})
        add.call({"pattern" => "Cookie: sid=[a-z]+", "match" => "regex", "replacement" => "$0"})
        add.call({"pattern" => "GET /me", "op" => "short_circuit",
                  "replacement" => "200 OK\r\nSet-Cookie: sid=s3cr3t-d; HttpOnly\r\n\r\ncookie: kept, it is the body"})
        masked = tools.call("list_rules", JSON.parse("{}")).text
        masked.should_not contain("s3cr3t")
        rows = JSON.parse(masked)["rules"].as_a
        rows.map { |r| {r["pattern"].as_s, r["replacement"].as_s} }.should eq([
          {"Authorization", "[REDACTED]"},
          {"X-Trace", "on"},
          {"Cookie: [REDACTED]", "Cookie: [REDACTED]\r\nX-Role: admin"},
          {"Cookie: sid=[a-z]+", "$0"},
          {"GET /me", "200 OK\r\nSet-Cookie: sid=[REDACTED]; HttpOnly\r\n\r\ncookie: kept, it is the body"},
        ])
        shown = tools.call("list_rules", JSON.parse(%({"include_sensitive":true}))).text
        %w[s3cr3t-a s3cr3t-b s3cr3t-c s3cr3t-d].each { |value| shown.should contain(value) }
      end
    end

    it "shows the name of an env var or binding a credential rule uses" do
      with_store do |store|
        tools = tools_for(store)
        values = ["Bearer $ENV.TOKEN", "$BIND.SID", "Bearer s3cr3t$ENV.TOKEN", "s3cr3t $ENV.TOKEN"]
        values.each { |v| store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "Authorization", v, Gori::Store::RuleOp::SetHeader) }
        listed = -> { JSON.parse(tools.call("list_rules", JSON.parse("{}")).text)["rules"].as_a.map(&.["replacement"].as_s) }
        with_env_syntax(Gori::Env::Syntax::Namespaced) do
          listed.call.should eq(["Bearer $ENV.TOKEN", "$BIND.SID", "[REDACTED]", "[REDACTED]"])
        end
        listed.call.should eq(["[REDACTED]"] * 4) # the bare grammar: `$ENV` may be the password
      end
    end

    it "says so when a new rule would put list_rules' mask on the wire" do
      with_store do |store|
        tools = tools_for(store)
        warned = ->(args : String) { JSON.parse(tools.call("create_rule", JSON.parse(args)).text)["redacted_value_warning"]?.nil? }
        warned.call(%({"pattern":"Authorization","op":"set_header","replacement":"[REDACTED]"})).should be_false
        warned.call(%({"pattern":"x","replacement":"X-A: 1\\r\\nCookie: [REDACTED]"})).should be_false
        warned.call(%({"pattern":"Authorization","op":"set_header","replacement":"Bearer x"})).should be_true
        warned.call(%({"pattern":"token","replacement":"[REDACTED]"})).should be_true
      end
    end

    it "does not save list_rules' mask over the value a rule holds" do
      with_store do |store|
        tools = tools_for(store)
        id = JSON.parse(tools.call("create_rule",
          JSON.parse(%({"pattern":"Authorization","op":"set_header","replacement":"Bearer s3cr3t"}))).text)["id"].as_i64
        r = tools.call("update_rule", JSON.parse(%({"id":#{id},"replacement":"[REDACTED]","host":"a.test"})))
        r.error_code.should eq("INVALID_ARGUMENT")
        store.match_rules.first.replacement.should eq("Bearer s3cr3t")
        # The form `list_rules` prints once the install has a tag key.
        Gori::Redact.salt = "spec-salt"
        tagged = JSON.parse(tools.call("list_rules", JSON.parse("{}")).text)["rules"][0]["replacement"].as_s
        tagged.should match(/\A\[REDACTED:[0-9a-f]{8}\]\z/)
        r = tools.call("update_rule", JSON.parse({"id" => id, "replacement" => tagged}.to_json))
        r.error_code.should eq("INVALID_ARGUMENT")
        store.match_rules.first.replacement.should eq("Bearer s3cr3t")
        copied = tools.call("create_rule", JSON.parse({"pattern" => "Cookie", "op" => "set_header", "replacement" => tagged}.to_json))
        JSON.parse(copied.text)["redacted_value_warning"]?.should_not be_nil
        tools.call("update_rule", JSON.parse(%({"id":#{id},"host":"a.test"}))).is_error.should be_false
        tools.call("update_rule", JSON.parse(%({"id":#{id},"replacement":"Bearer new"}))).is_error.should be_false
        store.match_rules.first.replacement.should eq("Bearer new")
        # On a rule that holds no credential the text is the operator's.
        plain = JSON.parse(tools.call("create_rule", JSON.parse(%({"pattern":"token","replacement":"x"}))).text)["id"].as_i64
        tools.call("update_rule", JSON.parse(%({"id":#{plain},"replacement":"[REDACTED]"}))).is_error.should be_false
      end
    end

    it "gates rule write tools in read-only mode but keeps list_rules" do
      with_store do |store|
        create = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_rule","arguments":{"pattern":"x"}}})
        mcp_drive(store, create, allow_actions: false)[0]["result"]["isError"].as_bool.should be_true
        store.match_rules.should be_empty

        listed = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_rules"}}), allow_actions: false)[0])
        listed["count"].as_i64.should eq(0)
      end
    end
  end
end
