require "../spec_helper"
require "../support/mcp_harness"

# Project lifecycle drives Tools directly against an ISOLATED GORI_HOME so it
# never touches the developer's real ~/.gori/projects (delete is destructive).
describe "Gori::MCP::Tools project lifecycle" do
  it "rejects a note revision after switching to a project with identical documents" do
    with_isolated_projects do |tools|
      mcp_ok_json(tools, "create_project", %({"name":"Alpha"}))
      mcp_ok_json(tools, "create_note", %({"text":"same"}))
      revision = mcp_ok_json(tools, "list_notes", "{}")["revision"]
      mcp_ok_json(tools, "create_project", %({"name":"Beta"}))
      mcp_ok_json(tools, "switch_project", %({"project":"Beta"}))
      tools.@note_snapshot.should be_nil
      mcp_ok_json(tools, "create_note", %({"text":"same"}))
      request = JSON.parse({id: 1, if_revision: revision}.to_json)
      tools.call("get_note", request).error_code.should eq("REVISION_CONFLICT")
      mcp_ok_json(tools, "get_note", %({"id":1}))["revision"].should_not eq(revision)
    end
  end

  it "creates, lists, switches, and (dry-run → token) deletes projects in isolation" do
    root = File.tempname("gori-projhome")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    cur_db = File.join(root, "current.db")
    store = Gori::Store.open(cur_db)
    tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, db_path: cur_db)
    begin
      # create two projects (already bound → create does NOT auto-switch)
      doomed = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Doomed","description":"scratch"}))).text)
      doomed["created"].as_bool.should be_true
      doomed["switched"]?.try(&.as_bool?).should be_false
      doomed_slug = doomed["slug"].as_s
      alt = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Alt"}))).text)["slug"].as_s

      # list shows both (neither current — server serves current.db, not a registry project)
      listed = JSON.parse(tools.call("list_projects", JSON.parse("{}")).text)["projects"].as_a.map(&.["slug"].as_s)
      listed.should contain(doomed_slug)
      listed.should contain(alt)

      # switch to Alt → subsequent tools serve it
      sw = JSON.parse(tools.call("switch_project", JSON.parse(%({"project":#{alt.to_json}}))).text)
      sw["switched"].as_bool.should be_true
      JSON.parse(tools.call("project_info", JSON.parse("{}")).text)["project_slug"].as_s.should eq(alt)

      # delete Doomed: a real delete without a token is refused
      no_token = tools.call("delete_project", JSON.parse(%({"project":#{doomed_slug.to_json},"dry_run":false})))
      no_token.is_error.should be_true

      # dry_run issues a confirmation token + preview
      dry = JSON.parse(tools.call("delete_project", JSON.parse(%({"project":#{doomed_slug.to_json}}))).text)
      dry["dry_run"].as_bool.should be_true
      token = dry["confirmation_token"].as_s
      dry["flows"].as_i.should eq(0)

      # a wrong token is refused
      tools.call("delete_project", JSON.parse(%({"project":#{doomed_slug.to_json},"dry_run":false,"confirmation_token":"del_bogus"}))).is_error.should be_true

      # the real delete with the issued token succeeds
      done = JSON.parse(tools.call("delete_project", JSON.parse(%({"project":#{doomed_slug.to_json},"dry_run":false,"confirmation_token":#{token.to_json}}))).text)
      done["deleted"].as_bool.should be_true
      # Every dry_run:false attempt is on the bound project's activity feed — the two refused
      # ones as failures, the delete as ok — and the dry run is not.
      deletes = tools.current_store.not_nil!.events_after(0_i64, 500)
        .select { |e| e.kind == "agent_action" && e.message.starts_with?("delete_project") }
      deletes.map(&.message).count(&.starts_with?("delete_project ok")).should eq(1)
      deletes.size.should eq(3)

      # Doomed is gone, Alt remains
      after = JSON.parse(tools.call("list_projects", JSON.parse("{}")).text)["projects"].as_a.map(&.["slug"].as_s)
      after.should_not contain(doomed_slug)
      after.should contain(alt)

      # deleting the currently-served project (Alt) is refused, and not as something a retry fixes
      served = tools.call("delete_project", JSON.parse(%({"project":#{alt.to_json}})))
      served.is_error.should be_true
      served.error_code.should eq("INVALID_ARGUMENT")
      served.retryable.should be_false
    ensure
      store.close rescue nil
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end
end

describe "Gori::MCP::Tools project description receipts" do
  it "keeps the two counts independent of description data on a legacy project" do
    with_isolated_projects do |tools|
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      project = registry.create("Docs", "Local description", tags: ["Blue Team"])
      DB.open(Gori::Store.sqlite_url(project.db_path, "busy_timeout=2000")) { |db| db.exec("DROP TABLE settings") }

      listed = mcp_ok_json(tools, "list_projects", %({"query":"#Blue T"}))
      listed["total"].as_i.should eq(1)
      row = listed["projects"].as_a.first
      row["flows"].as_i.should eq(0)
      row["issues"].as_i.should eq(0)
      row["description"]?.should be_nil
      row["tags"].as_a.map(&.as_s).should eq(["Blue-Team"])
    end
  end

  # #2021: `db_size` cannot say which projects hold traffic, so each row of the PAGE is counted.
  it "counts flows and issues on each listed row, null where the read failed" do
    root = File.tempname("gori-projhome")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    cur_db = File.join(root, "current.db")
    store = Gori::Store.open(cur_db)
    tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, db_path: cur_db)
    begin
      busy = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Busy"}))).text)
      empty = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Empty"}))).text)
      broken = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Broken"}))).text)
      other = Gori::Store.open(busy["db_path"].as_s)
      begin
        id = mcp_seed_flow(other, "a.test", "GET", "/a", 200)
        mcp_seed_flow(other, "a.test", "GET", "/b", 200)
        other.insert_issue("t", Gori::Store::Severity::Low, "a.test", id)
        other.flush
      ensure
        other.close
      end
      File.write(broken["db_path"].as_s, "not a database, but a file")

      rows = -> do
        JSON.parse(tools.call("list_projects", JSON.parse("{}")).text)["projects"].as_a
          .to_h { |r| {r["slug"].as_s, r} }
      end
      listed = rows.call
      listed[busy["slug"].as_s]["flows"].as_i.should eq(2)
      listed[busy["slug"].as_s]["issues"].as_i.should eq(1)
      listed[empty["slug"].as_s]["flows"].as_i.should eq(0)
      # Not 0: a project gori could not read is not an empty one.
      listed[broken["slug"].as_s]["flows"].raw.should be_nil
      listed[broken["slug"].as_s]["issues"].raw.should be_nil

      # The bound project is counted through its own store, and still listed when empty.
      tools.call("switch_project", JSON.parse(%({"project":#{empty["slug"].to_json}}))).is_error.should be_false
      mcp_seed_flow(tools.current_store.not_nil!, "b.test", "GET", "/", 200)
      bound = rows.call[empty["slug"].as_s]
      bound["current"].as_bool.should be_true
      bound["flows"].as_i.should eq(1)
    ensure
      store.close rescue nil
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end

  it "reports prolonged project creation contention as retryable" do
    with_isolated_projects do |tools|
      mcp_ok_json(tools, "create_project", %({"name":"Other"}))
      File.open(File.join(Gori::Paths.projects_dir, ".claims", "busy"), "a") do |lock|
        lock.flock_exclusive
        result = tools.call("create_project", JSON.parse(%({"name":"Busy"})))
        result.error_code.should eq("PROJECT_BUSY")
        result.retryable.should be_true
        result.field.should be_nil
      end
    end
  end

  it "identifies a malformed project description without creating a differently named project" do
    with_isolated_projects do |tools|
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      registry.create("Docs", "Original")
      {"[]", "{}"}.each do |bad|
        args = JSON.parse(%({"name":"Docs","description":#{bad}}))
        result = tools.call("create_project", args)
        result.error_code.should eq("INVALID_ARGUMENT")
        result.field.should eq("description")
        result.text.should contain("expected a string")
        tools.current_store.should be_nil
      end
      info = mcp_ok_json(tools, "create_project", %({"name":"Docs"}))
      info["created"].as_bool.should be_false
      info["description"].as_s.should eq("Original")
      registry.list.map(&.name).should eq(["Docs"])
    end
  end

  it "reports a project metadata failure without blaming a valid name" do
    with_isolated_projects do |tools|
      mcp_ok_json(tools, "create_project", %({"name":"Docs","description":"before"}))
      store = tools.current_store.not_nil!
      store.@db.exec("CREATE TRIGGER refuse_description BEFORE UPDATE OF value ON settings " \
                     "WHEN NEW.key = 'description' BEGIN SELECT RAISE(ABORT, 'description write refused'); END")
      result = tools.call("create_project", JSON.parse(%({"name":"Docs","description":"after"})))
      result.is_error.should be_true
      result.error_code.should eq("INTERNAL")
      result.field.should be_nil
      result.text.should contain("could not save project settings")
    end
  end

  it "shares capped guidance on auto-bind and switch, but omits it without a rebind" do
    root = File.tempname("gori-description")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    prev_layer = Gori::Env.layer
    ENV["GORI_HOME"] = root
    tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false)
    begin
      description = "계정 안내\n" + "가" * 2_000
      made = mcp_ok_json(tools, "create_project", {name: "Described", description: description}.to_json)
      made["switched"].as_bool.should be_true
      made["description"].as_s.should eq(description[0, 2_000])
      made["description"].as_s.size.should eq(2_000)
      made["description_truncated"].as_bool.should be_true
      made["description_next_call"].as_s.should contain("project_info")
      note = made["description_note"].as_s
      note.should contain("not an authorization")
      note.should contain("scope, the Sandbox and this server's permissions")

      other = mcp_ok_json(tools, "create_project", {name: "Other", description: "Other guidance"}.to_json)
      other["switched"].as_bool.should be_false
      other.as_h.keys.select(&.starts_with?("description")).should be_empty
      mcp_ok_json(tools, "project_info", "{}")["description"].as_s.should eq(description)

      switched = mcp_ok_json(tools, "switch_project", {project: "Described"}.to_json)
      %w[description description_note description_truncated description_next_call].each do |key|
        switched[key].should eq(made[key])
      end

      # The limit counts characters, keeps line breaks and scrubs stored non-UTF-8 bytes.
      boundary = "나" * 1_998 + "\n" + String.new(Bytes[0xff])
      tools.current_store.not_nil!.set_setting(Gori::Project::DESCRIPTION_KEY, boundary)
      switched = mcp_ok_json(tools, "switch_project", {project: "Described"}.to_json)
      switched["description"].as_s.should eq(boundary.scrub)
      switched["description_note"].as_s.should eq(note)
      switched["description_truncated"]?.should be_nil
      switched["description_next_call"]?.should be_nil

      # Reopening while already bound must not expose the other project's description either.
      reopened = mcp_ok_json(tools, "create_project", {name: "Other", description: "Updated"}.to_json)
      reopened["created"].as_bool.should be_false
      reopened.as_h.keys.select(&.starts_with?("description")).should be_empty

      mcp_ok_json(tools, "create_project", {name: "Undescribed"}.to_json)
      empty = mcp_ok_json(tools, "switch_project", {project: "Undescribed"}.to_json)
      empty.as_h.has_key?("description").should be_true
      empty["description"].raw.should be_nil
      empty["description_note"]?.should be_nil

      mcp_ok_json(tools, "switch_project", {unbind: true}.to_json)
      reopened = mcp_ok_json(tools, "create_project", {name: "Other"}.to_json)
      reopened["created"].as_bool.should be_false
      reopened["switched"].as_bool.should be_true
      reopened["description"].as_s.should eq("Updated")
      reopened["description_note"].as_s.should eq(note)

      mcp_ok_json(tools, "switch_project", {unbind: true}.to_json)
      empty = mcp_ok_json(tools, "create_project", {name: "Undescribed"}.to_json)
      empty["switched"].as_bool.should be_true
      empty["description"].raw.should be_nil
      empty["description_note"]?.should be_nil
    ensure
      tools.current_store.try(&.close)
      Gori::Env.layer = prev_layer
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end
end

describe "Gori::MCP::Tools project tags" do
  it "rejects blank tag replacements before changing project metadata or binding" do
    with_isolated_projects do |tools|
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      existing = registry.create("Docs", "Original", ["keep"])
      {"", "  ", ", ,", "#", ["  ", "#"], %([" ","#"])}.each do |tags|
        args = {name: "Docs", description: "Changed", tags: tags}
        result = tools.call("create_project", JSON.parse(args.to_json))
        result.error_code.should eq("INVALID_ARGUMENT")
        result.field.should eq("tags")
        result.text.should contain("omit 'tags'")
        result.text.should contain("[]")
        tools.current_store.should be_nil
        registry.tags_of(existing).should eq(["keep"])
      end
      info = mcp_ok_json(tools, "create_project", %({"name":"Docs","tags":null}))
      info["description"].as_s.should eq("Original")
      info["tags"].as_a.map(&.as_s).should eq(["keep"])
      mcp_ok_json(tools, "create_project", %({"name":"Docs","tags":"[ ]"}))
      registry.tags_of(existing).should be_empty
    end
  end

  it "stores create_project tags, lists them, narrows #tag, and reports them in project_info" do
    root = File.tempname("gori-projtags")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    prev_layer = Gori::Env.layer
    tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
      selection_source: "unbound")
    begin
      made = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Tagged","tags":["web","#External"]}))).text)
      made["tags"].as_a.map(&.as_s).should eq(["web", "External"])
      plain = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Plain","tags":"api,mobile"}))).text)
      plain["tags"].as_a.map(&.as_s).should eq(["api", "mobile"]) # a comma string splits, as on the CLI
      refused = tools.call("create_project", JSON.parse(%({"name":"Bad","tags":["#{"x" * 40}"]})))
      refused.is_error.should be_true
      refused.text.should contain("invalid tag")

      hits = JSON.parse(tools.call("list_projects", JSON.parse(%({"query":"#external"}))).text)["projects"].as_a
      hits.map(&.["name"].as_s).should eq(["Tagged"])
      JSON.parse(tools.call("list_projects", JSON.parse(%({"query":"#mob"}))).text)["projects"].as_a.map(&.["name"].as_s).should eq(["Plain"])
      hits.first["tags"].as_a.map(&.as_s).should eq(["web", "External"])
      # create_project auto-bound the first project, so project_info reads its tags
      JSON.parse(tools.call("project_info", JSON.parse("{}")).text)["tags"].as_a.map(&.as_s).should eq(["web", "External"])
      # a reopen with tags replaces them; [] clears
      tools.call("create_project", JSON.parse(%({"name":"Tagged","tags":[]})))
      JSON.parse(tools.call("project_info", JSON.parse("{}")).text)["tags"].as_a.should be_empty
    ensure
      tools.@store.try(&.close) rescue nil
      Gori::Env.layer = prev_layer
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end
end

describe "Gori::MCP::Tools project name resolution (#1163)" do
  it "refuses a name that addresses two projects, naming each by a handle that is unique" do
    root = File.tempname("gori-projambig")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    prev_layer = Gori::Env.layer
    tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
      selection_source: "unbound")
    begin
      created = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Client 2024"}))).text)
      created["slug"].as_s.should eq("client-2024")
      # A create that would make `client-2024` mean two projects is refused up front…
      refused = tools.call("create_project", JSON.parse(%({"name":"client-2024"})))
      refused.is_error.should be_true
      refused.text.should contain("already the directory slug")

      # …and a pair left behind by an older gori is refused at resolve time, not guessed.
      twin = File.join(Gori::Paths.projects_dir, "client-2024-2")
      Dir.mkdir_p(twin)
      File.write(File.join(twin, Gori::ProjectRegistry::NAME_FILE), "client-2024")
      Gori::Store.open(File.join(twin, Gori::Project::DB_FILE)).close
      {"switch_project" => %({"project":"client-2024"}),
       "delete_project" => %({"project":"client-2024"}),
       "diff_projects"  => %({"from":"client-2024","to":"client-2024-2"})}.each do |tool, args|
        r = tools.call(tool, JSON.parse(args))
        r.is_error.should be_true
        r.text.should contain("is ambiguous")
        r.text.should contain("client-2024-2")
      end
      sw = JSON.parse(tools.call("switch_project", JSON.parse(%({"project":"client-2024-2"}))).text)
      sw["switched"].as_bool.should be_true
    ensure
      tools.@store.try(&.close) rescue nil # the store the switch opened belongs to Tools
      Gori::Env.layer = prev_layer
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end
end

describe "Gori::MCP::Tools unbound mode" do
  it "connects without a store, refuses traffic tools, and binds on create" do
    root = File.tempname("gori-unbound")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
      selection_source: "unbound")
    begin
      info = JSON.parse(tools.call("project_info", JSON.parse("{}")).text)
      info["bound"].as_bool.should be_false
      info["selection_source"].as_s.should eq("unbound")
      info["note"]?.try(&.as_s?).should_not be_nil

      hist = tools.call("list_history", JSON.parse("{}"))
      hist.is_error.should be_true
      hist.error_code.should eq("NO_PROJECT")

      # pure tools work unbound
      dec = tools.call("decode", JSON.parse(%({"input":"aGVsbG8=","spec":"base64-decode"})))
      dec.is_error.should be_false

      # `ql_explain` is a GRAMMAR tool and is listed in UNBOUND_SAFE, so it must not reach for a
      # project — including for the `scope:` lens, whose `store` raises here. It answers about the
      # query and says the project question could not be asked, rather than "no scope rules".
      ex = tools.call("ql_explain", JSON.parse(%({"query":"host:acme"})))
      ex.is_error.should be_false
      JSON.parse(ex.text)["scope_rules_configured"].raw.should be_nil

      scoped = tools.call("ql_explain", JSON.parse(%({"query":"scope:in"})))
      scoped.is_error.should be_false
      p_scoped = JSON.parse(scoped.text)
      p_scoped["applied_terms"].as_a.map(&.as_s).should eq(["scope:in"]) # compiled, not dropped
      p_scoped["scope_rules_configured"].raw.should be_nil
      p_scoped["warnings"].as_a.map(&.as_s).join(" ").should contain("no project is selected")

      # create auto-binds when unbound
      created = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"First"}))).text)
      created["created"].as_bool.should be_true
      created["switched"].as_bool.should be_true

      info2 = JSON.parse(tools.call("project_info", JSON.parse("{}")).text)
      info2["bound"].as_bool.should be_true
      info2["project"].as_s.should eq("First")

      hist2 = tools.call("list_history", JSON.parse("{}"))
      hist2.is_error.should be_false
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end

  it "allows switch_project and create_project under read-only when unbound" do
    root = File.tempname("gori-unbound-ro")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    # Seed a project via registry so switch has a target without using create.
    reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
    seeded = reg.create("Seeded", "Read-only engagement guidance")
    Gori::Store.open(seeded.db_path).close

    tools = Gori::MCP::Tools.new(nil, allow_actions: false, verify_upstream: false,
      selection_source: "unbound")
    begin
      send = tools.call("send_request", JSON.parse(%({"url":"http://example.test/"})))
      send.is_error.should be_true
      # unbound gate fires first for traffic tools that need a project
      send.error_code.should eq("NO_PROJECT")

      sw = JSON.parse(tools.call("switch_project", JSON.parse(%({"project":"Seeded"}))).text)
      sw["switched"].as_bool.should be_true
      sw["description"].as_s.should eq("Read-only engagement guidance")
      sw["description_note"].as_s.should contain("not an authorization")

      # after bind, send is still disabled by read-only
      send2 = tools.call("send_request", JSON.parse(%({"url":"http://example.test/"})))
      send2.is_error.should be_true
      send2.error_code.should eq("TOOL_DISABLED")

      # create under read-only is refused once bound
      cr = tools.call("create_project", JSON.parse(%({"name":"Nope"})))
      cr.is_error.should be_true
      cr.error_code.should eq("TOOL_DISABLED")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end

  # A project that cannot be OPENED (corrupt db, unreadable projects dir) used to abort the
  # process before the handshake, which every MCP client reports as one dead "server failed
  # to start" line — the reason reachable only in a log, and no way for the agent to fix it.
  # The server now starts unbound CARRYING the reason, so the failure is visible on the
  # surface the agent reads and the tools that repair it stay reachable.
  describe "degraded start (bind_error)" do
    it "names the failure in instructions and in every NO_PROJECT error" do
      input = IO::Memory.new(<<-JSON)
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_history","arguments":{}}}
        {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"project_info","arguments":{}}}
        JSON
      output = IO::Memory.new
      Gori::MCP::Server.new(nil, allow_actions: true, verify_upstream: false,
        selection_source: "unbound", bind_error: "cannot open database /tmp/x.db: file is not a database",
        input: input, output: output).run
      lines = output.to_s.each_line.reject(&.strip.empty?).map { |l| JSON.parse(l) }.to_a

      lines[0]["result"]["instructions"].as_s.should contain("file is not a database")

      lines[1]["result"]["isError"].as_bool.should be_true
      err = lines[1]["result"]["structuredContent"]
      err["error_code"].as_s.should eq("NO_PROJECT")
      err["message"].as_s.should contain("file is not a database")
      err["message"].as_s.should contain("switch_project") # the recovery, still named

      info = JSON.parse(lines[2]["result"]["content"][0]["text"].as_s)
      info["bound"].as_bool.should be_false
      info["bind_error"].as_s.should contain("file is not a database")
    end

    it "stops blaming the failed db once a switch binds a working one" do
      root = File.tempname("gori-bind-error")
      Dir.mkdir_p(root)
      prev = ENV["GORI_HOME"]?
      ENV["GORI_HOME"] = root
      reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      seeded = reg.create("Seeded")
      Gori::Store.open(seeded.db_path).close

      tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
        selection_source: "unbound", bind_error: "cannot open database /tmp/x.db: file is not a database")
      begin
        tools.call("list_history", JSON.parse("{}")).text.should contain("file is not a database")
        JSON.parse(tools.call("switch_project", JSON.parse(%({"project":"Seeded"}))).text)["switched"].as_bool.should be_true
        JSON.parse(tools.call("project_info", JSON.parse("{}")).text)["bind_error"]?.should be_nil
      ensure
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(root)
      end
    end
  end

  # `instructions` is delivered at the handshake and the client caches that text for the whole
  # session; nothing pushes an update (a stateless client can re-ask with `server/discover`,
  # but no server-initiated refresh exists in either era). So the sentence naming the project must
  # not read as a permanent pin ("this server is pinned to X" went on naming X while every
  # later call read and wrote Y), and a client that DOES re-handshake has to be told the
  # binding in force now rather than the one the process booted with (#1003).
  describe "project binding in the handshake instructions" do
    it "follows a mid-session switch and points at project_info as the authority" do
      root = File.tempname("gori-instr-binding")
      Dir.mkdir_p(root)
      prev = ENV["GORI_HOME"]?
      ENV["GORI_HOME"] = root
      # `switch_project` installs the new project's bindings as the PROCESS-GLOBAL send-time
      # layer, and the store it opens belongs to Tools (nothing out here can close it). The
      # project dir is removed below, so without this the rest of the suite inherits an
      # `Env.layer` backed by a deleted database — the swap hazard #910 already records.
      prev_layer = Gori::Env.layer
      reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      alpha = reg.create("Alpha")
      beta = reg.create("Beta")
      Gori::Store.open(beta.db_path).close
      store = Gori::Store.open(alpha.db_path)
      begin
        input = IO::Memory.new(<<-JSON)
          {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
          {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"switch_project","arguments":{"project":"Beta"}}}
          {"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
          JSON
        output = IO::Memory.new
        Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
          project_name: alpha.name, project_slug: reg.slug_of(alpha), db_path: alpha.db_path,
          selection_source: "workspace-created", input: input, output: output).run
        lines = output.to_s.each_line.reject(&.strip.empty?).map { |l| JSON.parse(l) }.to_a

        first = lines[0]["result"]["instructions"].as_s
        first.should contain("Alpha")
        # The claim that could go false, and the pointer that replaces it. The hedge is
        # "nothing pushes an update" and NOT "never re-sent" — line 3 below re-sends it.
        first.should_not contain("pinned")
        first.should contain("nothing pushes an update")
        first.should contain("project_info")

        # The switch result is the one place the contradiction can be settled as it is made.
        sw = JSON.parse(lines[1]["result"]["content"][0]["text"].as_s)
        sw["project"].as_s.should eq("Beta")
        sw["previous_project"].as_s.should eq("Alpha")
        sw["note"].as_s.should contain("project_info")

        # What a reconnecting client is handed: the project in force NOW.
        second = lines[2]["result"]["instructions"].as_s
        second.should contain("Beta")
        second.should_not contain("Alpha")
        second.should contain("via switch_project")
      ensure
        store.close rescue nil # bind_project already closed it; close is idempotent
        Gori::Env.layer = prev_layer
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(root)
      end
    end

    # The other half of the same staleness, and BOTH server-side copies it came from: a server
    # that started with nothing bound said so in `instructions`, and a degraded start went on
    # blaming the db it could not open — each to a re-handshake taken after a switch had given
    # it a working project. `project_info` reported the truth all along; the handshake text
    # read from its own construction-time copies and did not.
    it "stops reporting 'no project bound' (and the failed db) once a switch has bound one" do
      root = File.tempname("gori-instr-unbound")
      Dir.mkdir_p(root)
      prev = ENV["GORI_HOME"]?
      ENV["GORI_HOME"] = root
      prev_layer = Gori::Env.layer
      reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      seeded = reg.create("Seeded")
      Gori::Store.open(seeded.db_path).close
      begin
        input = IO::Memory.new(<<-JSON)
          {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
          {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"switch_project","arguments":{"project":"Seeded"}}}
          {"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
          JSON
        output = IO::Memory.new
        Gori::MCP::Server.new(nil, allow_actions: true, verify_upstream: false,
          selection_source: "unbound", bind_error: "cannot open database /tmp/x.db: file is not a database",
          input: input, output: output).run
        lines = output.to_s.each_line.reject(&.strip.empty?).map { |l| JSON.parse(l) }.to_a

        first = lines[0]["result"]["instructions"].as_s
        first.should match(/No project is bound/i)
        first.should contain("file is not a database")

        JSON.parse(lines[1]["result"]["content"][0]["text"].as_s)["switched"].as_bool.should be_true

        second = lines[2]["result"]["instructions"].as_s
        second.should_not match(/No project is bound/i)
        second.should contain("Seeded")
        second.should_not contain("file is not a database")
      ensure
        Gori::Env.layer = prev_layer
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(root)
      end
    end

    # #1090: a switch is a new feed, and both operator-message cursors have to be re-anchored
    # to ITS end. Left at the old project's numbers, the server either replays the new
    # project's whole message backlog into the agent's next tool result (an id below the stale
    # floor) or reads a feed through a cursor that belongs to another one. Nothing else in the
    # suite touched these two lines.
    it "re-anchors both operator-message cursors on a project switch" do
      root = File.tempname("gori-msg-switch")
      Dir.mkdir_p(root)
      prev = ENV["GORI_HOME"]?
      ENV["GORI_HOME"] = root
      prev_layer = Gori::Env.layer
      tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
        selection_source: "unbound")
      begin
        tools.call("create_project", JSON.parse(%({"name":"Alpha"})))
        alpha = tools.current_store.not_nil!
        # Alpha's feed is driven WELL past Beta's and the carry is READ there, so the cursor
        # this server holds is unmistakably Alpha's. Two projects created a moment apart
        # otherwise sit at the same id, and a spec on them passes whether the cursors were
        # re-anchored or not.
        40.times { |i| alpha.insert_event("probe", "probe_finding", "info", "alpha #{i}") }
        tools.pending_operator_note("list_history").should be_nil
        tools.messages_cursor.should eq(alpha.last_event_id)
        alpha.post_agent_message("said in alpha", "all", nil)
        tools.call("create_project", JSON.parse(%({"name":"Beta"})))
        JSON.parse(tools.call("switch_project", JSON.parse(%({"project":"Beta"}))).text)["switched"].as_bool.should be_true

        beta = tools.current_store.not_nil!
        tools.messages_floor.should eq(beta.last_event_id)
        tools.messages_cursor.should eq(tools.messages_floor)
        beta.last_event_id.should be < alpha.last_event_id # the cursors really had to move
        # Nothing Alpha said is owed here…
        tools.pending_operator_note("list_history").should be_nil
        # …and a line said in Beta, whose id is far below Alpha's cursor, is still carried.
        id = beta.post_agent_message("said in beta", "all", nil)
        tools.pending_operator_note("list_history").not_nil!.ids.should eq([id])
      ensure
        Gori::Env.layer = prev_layer
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(root)
      end
    end

    # A switch to the project ALREADY bound is the same feed: re-anchoring there dropped every
    # operator message posted before it and not yet read, on every route at once.
    it "keeps the operator-message cursors on a switch to the project already bound" do
      root = File.tempname("gori-msg-self-switch")
      Dir.mkdir_p(root)
      prev = ENV["GORI_HOME"]?
      ENV["GORI_HOME"] = root
      prev_layer = Gori::Env.layer
      tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
        selection_source: "unbound")
      begin
        tools.call("create_project", JSON.parse(%({"name":"Alpha"})))
        alpha = tools.current_store.not_nil!
        id = alpha.post_agent_message("before the rebind", "all", nil)
        JSON.parse(tools.call("switch_project", JSON.parse(%({"project":"Alpha"}))).text)["switched"].as_bool.should be_true
        tools.pending_operator_note("list_history").not_nil!.ids.should eq([id])
      ensure
        Gori::Env.layer = prev_layer
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(root)
      end
    end

    # The other path that rebinds, and the only one create_project takes: it auto-binds when
    # the server started unbound, so it owes the same receipt as a switch.
    it "gives create_project's auto-bind the same rebind receipt as a switch" do
      root = File.tempname("gori-instr-create")
      Dir.mkdir_p(root)
      prev = ENV["GORI_HOME"]?
      ENV["GORI_HOME"] = root
      prev_layer = Gori::Env.layer
      tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
        selection_source: "unbound")
      begin
        made = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Fresh"}))).text)
        made["switched"].as_bool.should be_true
        made["note"].as_s.should contain("project_info")
        # Present and null rather than absent: a client parsing rebind receipts uniformly must
        # not have to tell "this path omits the key" from "there was nothing to move off".
        made.as_h.has_key?("previous_project").should be_true
        made["previous_project"].raw.should be_nil

        # A second create does NOT rebind (already bound), so it owes no receipt…
        second = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Second"}))).text)
        second["switched"].as_bool.should be_false
        second.as_h.has_key?("note").should be_false

        # …and the switch that does names the project it moved off.
        moved = JSON.parse(tools.call("switch_project", JSON.parse(%({"project":"Second"}))).text)
        moved["project"].as_s.should eq("Second")
        moved["previous_project"].as_s.should eq("Fresh")
      ensure
        Gori::Env.layer = prev_layer
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(root)
      end
    end
  end

  # `gori mcp --db /engagements/acme.db` binds a file that is not a registry project, so it has
  # no display name and no slug — and `previous_project: null` on the first switch would read as
  # "there was no previous project" for a binding that had been capturing all along.
  it "names a --db binding by its path when a switch moves off it" do
    root = File.tempname("gori-prev-db")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    prev_layer = Gori::Env.layer
    reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
    seeded = reg.create("Seeded")
    Gori::Store.open(seeded.db_path).close
    loose = File.join(root, "acme.db")
    store = Gori::Store.open(loose)
    tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false,
      db_path: loose, selection_source: "--db")
    begin
      sw = JSON.parse(tools.call("switch_project", JSON.parse(%({"project":"Seeded"}))).text)
      sw["previous_project"].as_s.should eq(loose)
    ensure
      store.close rescue nil
      Gori::Env.layer = prev_layer
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end

  it "handshakes an unbound Server over stdio" do
    input = IO::Memory.new(<<-JSON)
      {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}
      {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
      JSON
    output = IO::Memory.new
    Gori::MCP::Server.new(nil, allow_actions: true, verify_upstream: false,
      selection_source: "unbound", input: input, output: output).run
    lines = output.to_s.each_line.reject(&.strip.empty?).map { |l| JSON.parse(l) }.to_a
    lines.size.should eq(2)
    init = lines[0]["result"]
    init["serverInfo"]["name"].as_s.should eq("gori")
    init["instructions"].as_s.should match(/No project is bound/i)
    names = lines[1]["result"]["tools"].as_a.map(&.["name"].as_s)
    names.should contain("list_projects")
    names.should contain("create_project")
    names.should contain("switch_project")
    names.should contain("list_history")
  end
end

describe "MCP agent event feed" do
  it "records the intercept write verbs the human needs to see" do
    with_store do |store|
      tools = tools_for(store)
      # No live capturing instance, so each verb fails — the feed logs failures too, which is
      # exactly what an operator wants to see an agent attempting on held traffic.
      tools.call("intercept_forward", JSON.parse(%({"item_id":1}))).is_error.should be_true
      tools.call("intercept_toggle", JSON.parse(%({"enable":false}))).is_error.should be_true

      logged = store.events_after(0_i64, 50).select { |e| e.kind == "agent_action" }.map(&.payload)
      logged.should contain "intercept_forward"
      logged.should contain "intercept_toggle"
    end
  end

  it "in_scope narrows the report to in-scope hosts, all flows still scanned" do
    with_store do |store|
      # A `?apikey=` value fires the passive secret_in_url rule on each host.
      mcp_seed_flow(store, "alpha.test", "GET", "/x?apikey=longsecretvalue123", 200)
      mcp_seed_flow(store, "beta.test", "GET", "/y?apikey=longsecretvalue123", 200)
      store.add_scope_rule("include", "host", "alpha.test") # lens never enabled
      tools = tools_for(store)

      all = mcp_ok_json(tools, "probe_scan", "{}")
      all["flows_scanned"].as_i.should eq(2) # every flow scanned regardless
      all["issues"].as_a.map(&.["host"].as_s).uniq!.sort!.should eq(["alpha.test", "beta.test"])

      scoped = mcp_ok_json(tools, "probe_scan", %({"in_scope":true}))
      scoped["flows_scanned"].as_i.should eq(2)                                  # still scanned all
      scoped["issues"].as_a.map(&.["host"].as_s).uniq!.should eq(["alpha.test"]) # report narrowed
    end
  end

  it "records an ACTIVE probe scan but not a passive one" do
    with_store do |store|
      mcp_seed_flow(store, "/a")
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      tools = tools_for(store)

      mcp_ok_json(tools, "probe_scan", "{}")                   # passive — sends nothing
      tools.call("probe_scan", JSON.parse(%({"active":true}))) # sends real requests

      logged = store.events_after(0_i64, 50).select { |e| e.kind == "agent_action" && e.payload == "probe_scan" }
      # The argument decides, not the tool name: a passive rescan would bury the outbound ones.
      logged.size.should eq 1
    end
  end
end

describe "MCP job project binding" do
  # A finished job outlives a switch_project (only a RUNNING one blocks the switch), and its
  # buffered results carry History flow ids that resolve to unrelated rows in the new DB.
  # Isolated GORI_HOME, like the project-lifecycle spec — switch_project touches the registry.
  it "refuses to serve a finished job's results after switch_project" do
    root = File.tempname("gori-jobhome")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    cur_db = File.join(root, "current.db")
    store = Gori::Store.open(cur_db)
    tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, db_path: cur_db)
    begin
      Gori::Scope.load(store).add("include", "host", "127.0.0.1")
      started = mcp_ok_json(tools, "fuzz_start",
        %({"url":"http://127.0.0.1:1","template":"GET /§x§ HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\n\\r\\n",) +
        %("payloads":[{"list":["a"]}],"max_requests":1,"retries":0,"timeout_ms":50}))
      job_id = started["job_id"].as_s

      # Let the job reach a terminal state so it does not block the switch.
      40.times do
        break unless JSON.parse(tools.call("fuzz_status", JSON.parse(%({"job_id":"#{job_id}"}))).text)["status"].as_s == "running"
        sleep 25.milliseconds
      end
      mcp_ok_json(tools, "fuzz_status", %({"job_id":"#{job_id}"}))["job_complete"].as_bool.should be_true

      other = JSON.parse(tools.call("create_project", JSON.parse(%({"name":"Other"}))).text)["slug"].as_s
      mcp_ok_json(tools, "switch_project", %({"project":#{other.to_json}}))

      # The job is still remembered, but its results are no longer meaningful here.
      %w[fuzz_status fuzz_results fuzz_stop get_job stop_job].each do |verb|
        r = tools.call(verb, JSON.parse(%({"job_id":"#{job_id}"})))
        r.error_code.should eq "PROJECT_CHANGED"
      end
      # list_jobs still SHOWS it, flagged, so the agent can see why its id refuses.
      listed = mcp_ok_json(tools, "list_jobs", "{}")["jobs"].as_a.find { |x| x["job_id"].as_s == job_id }
      listed.should_not be_nil
      listed.not_nil!["project_changed"].as_bool.should be_true
    ensure
      store.close rescue nil
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end
end

# #1085 — `list_projects` used to serialise EVERY project on the host in one result. On a
# machine with a project per worktree that ran past the MCP client's per-tool-result budget,
# so the listing was spilled to a temp file instead of reaching the agent. These pin the
# narrowing that replaced it, and — just as important — the two places where a shortened
# listing must not read as a finding about the host.
describe "Gori::MCP::Tools list_projects narrowing" do
  it "keeps separate project JSON rows across a byte cut and an oversized next row" do
    with_isolated_projects do |tools|
      reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      names = ["서울 \"one\"", "two", "큰" * 15000, "four"]
      names.each_with_index do |value, i|
        project = reg.create("project-#{i}")
        File.write(File.join(project.dir, ".name"), value)
        File.touch(project.db_path, Time.utc(2025, 1, 4 - i))
      end
      [true, false].each do |brief|
        results = [] of String
        [0, 2, 3].each do |offset|
          page = mcp_ok_json(tools, "list_projects", {brief: brief, offset: offset}.to_json)
          page["total"].should eq(4)
          page["returned"].should eq(offset == 0 ? 2 : 1)
          results.concat(page["projects"].as_a.map(&.["name"].as_s))
          if offset < 3
            page["cut_by"].should eq("bytes")
            page["next_offset"].should eq(results.size)
          else
            page["has_more"].as_bool.should be_false
            page["next_offset"].raw.should be_nil
          end
        end
        results.should eq(names)
      end
    end
  end

  it "keeps host totals past the last page and searches hidden workspace paths in brief mode" do
    with_isolated_projects do |tools|
      registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      registry.create("Other")
      project = registry.create_for_workspace("Calendar Display", File.join(Gori::Paths.projects_dir, "folder-only"))
      File.touch(project.db_path)
      page = mcp_ok_json(tools, "list_projects", %({"brief":true,"query":"folder-only"}))
      page["total_projects"].should eq(2)
      page["total"].should eq(1)
      page["projects"][0]["name"].should eq(project.name)
      page["projects"][0]["workspace"]?.should be_nil
      past = mcp_ok_json(tools, "list_projects", {brief: true, offset: Int32::MAX}.to_json)
      past["total_projects"].should eq(2)
      past["total"].should eq(2)
      past["projects"].as_a.should be_empty
      past["has_more"].as_bool.should be_false
    end
  end

  it "keeps matches, tags and paging in brief listings without paths or counts" do
    with_isolated_projects do |tools|
      %w[Alpha Beta].each do |name|
        mcp_ok_json(tools, "create_project", {name: name, tags: ["review"]}.to_json)
      end
      full = mcp_ok_json(tools, "list_projects", %({"query":"#rev","limit":1}))
      full.as_h.has_key?("projects_root").should be_true
      full["projects"][0].as_h.has_key?("db_path").should be_true
      page = mcp_ok_json(tools, "list_projects", %({"query":"#rev","limit":1,"brief":true}))
      %w[bound current_project current_project_id current_project_slug total total_projects next_offset].each do |key|
        page[key].should eq(full[key])
      end
      page["total"].should eq(2)
      page["next_offset"].should eq(1)
      page["current_db_path"]?.should be_nil
      page["projects_root"]?.should be_nil
      row = page["projects"][0]
      row.as_h.keys.sort!.should eq(%w[current id name slug tags])
      row["tags"].as_a.map(&.as_s).should eq(["review"])
      last = mcp_ok_json(tools, "list_projects", %({"query":"#rev","offset":1,"brief":true}))
      last["projects"][0]["id"].should_not eq(row["id"])
      last["has_more"].as_bool.should be_false
      invalid = tools.call("list_projects", JSON.parse(%({"brief":"true"})))
      {invalid.error_code, invalid.field}.should eq({"INVALID_ARGUMENT", "brief"})
    end
  end

  it "pages, narrows by query, and never lets a short page read as an empty host" do
    root = File.tempname("gori-projlist")
    Dir.mkdir_p(root)
    prev = ENV["GORI_HOME"]?
    ENV["GORI_HOME"] = root
    cur_db = File.join(root, "current.db")
    store = Gori::Store.open(cur_db)
    tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, db_path: cur_db)
    begin
      reg = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
      slugs = (1..7).map { |n| reg.slug_of(reg.create("Acme #{n}")) }
      lone = reg.slug_of(reg.create("Zeta store"))
      bound = reg.create_for_workspace("Bound", "/tmp/gori-ws-1085")
      Gori::Store.open(bound.db_path).close # create_for_workspace lays the sidecars, not the db
      bound_slug = reg.slug_of(bound)
      bound_id = reg.id_of(bound).not_nil!
      total = slugs.size + 2

      full = JSON.parse(tools.call("list_projects", JSON.parse("{}")).text)
      full["total"].as_i.should eq(total)
      full["total_projects"].as_i.should eq(total)
      full["returned"].as_i.should eq(total)
      full["has_more"].as_bool.should be_false
      full["limit"].as_i.should eq(50)

      # Paging reaches every row exactly once, and the truncated page says so.
      first = JSON.parse(tools.call("list_projects", JSON.parse(%({"limit":5}))).text)
      first["returned"].as_i.should eq(5)
      first["has_more"].as_bool.should be_true
      first["note"].as_s.should contain("showing 5 of #{total}")
      first["note"].as_s.should contain("offset:5")
      rest = JSON.parse(tools.call("list_projects", JSON.parse(%({"limit":5,"offset":5}))).text)
      rest["has_more"].as_bool.should be_false
      rest["note"]?.should be_nil
      paged = (first["projects"].as_a + rest["projects"].as_a).map(&.["slug"].as_s)
      paged.sort.should eq((slugs + [lone, bound_slug]).sort)

      # query is a substring over name / slug / short id / bound workspace path.
      by_name = JSON.parse(tools.call("list_projects", JSON.parse(%({"query":"acme"}))).text)
      by_name["total"].as_i.should eq(slugs.size)
      by_name["total_projects"].as_i.should eq(total)
      by_name["query"].as_s.should eq("acme")
      by_name["projects"].as_a.map(&.["slug"].as_s).sort!.should eq(slugs.sort)

      JSON.parse(tools.call("list_projects", JSON.parse(%({"query":"zeta-st"}))).text)["projects"]
        .as_a.map(&.["slug"].as_s).should eq([lone])
      JSON.parse(tools.call("list_projects", JSON.parse(%({"query":#{bound_id.to_json}}))).text)["projects"]
        .as_a.map(&.["slug"].as_s).should eq([bound_slug])
      JSON.parse(tools.call("list_projects", JSON.parse(%({"query":"gori-ws-1085"}))).text)["projects"]
        .as_a.map(&.["slug"].as_s).should eq([bound_slug])

      # A query that matched nothing is NOT "this host has no projects".
      miss = JSON.parse(tools.call("list_projects", JSON.parse(%({"query":"nosuchthing"}))).text)
      miss["total"].as_i.should eq(0)
      miss["projects"].as_a.should be_empty
      miss["total_projects"].as_i.should eq(total)
      miss["note"].as_s.should contain("this host has #{total} projects")

      # The binding is reported whether or not the page happens to carry its row — here it
      # never can, because the server is bound to a loose --db outside the registry.
      full["bound"].as_bool.should be_true
      full["current_db_path"].as_s.should eq(cur_db)
      full["projects"].as_a.map(&.["current"].as_bool).should_not contain(true)

      sw = tools.call("switch_project", JSON.parse(%({"project":#{bound_slug.to_json}})))
      sw.is_error.should be_false
      narrowed = JSON.parse(tools.call("list_projects", JSON.parse(%({"query":"acme"}))).text)
      narrowed["projects"].as_a.map(&.["current"].as_bool).should_not contain(true)
      narrowed["current_project"].as_s.should eq("Bound")
      narrowed["current_project_slug"].as_s.should eq(bound_slug)
      narrowed["current_project_id"].as_s.should eq(bound_id)
      narrowed["current_db_path"].as_s.should eq(bound.db_path)

      # A page off the end of a real match is the cursor's doing, not an empty host.
      past = JSON.parse(tools.call("list_projects", JSON.parse(%({"offset":900}))).text)
      past["returned"].as_i.should eq(0)
      past["total"].as_i.should eq(total)
      past["has_more"].as_bool.should be_false
      past["note"].as_s.should contain("past the last of #{total} matching projects")

      # An out-of-range page is clamped and NAMED, like every other paged tool here.
      over = JSON.parse(tools.call("list_projects", JSON.parse(%({"limit":9999,"offset":-3}))).text)
      over["limit"].as_i.should eq(500)
      over["offset"].as_i.should eq(0)
      over["pagination_warning"].as_s.should_not be_empty

      # A typo'd argument is refused rather than silently widening the listing back out.
      tools.call("list_projects", JSON.parse(%({"quer":"acme"}))).is_error.should be_true
      tools.call("list_projects", JSON.parse(%({"limit":"many"}))).is_error.should be_true
    ensure
      store.close rescue nil
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(root)
    end
  end
end

module Gori::MCP
  class Tools
    def hold_discover_job_for_projects_spec(djob : DiscoverJob) : Nil
      @discover_jobs[djob.id] = djob
    end
  end
end

# A discover job sitting at :running — its engine is never started.
private def running_discover_job(tools : Gori::MCP::Tools) : Gori::MCP::Tools::DiscoverJob
  engine = Gori::Discover::Engine.new("http://t/", [] of String,
    Gori::Discover::Sender.new(verify: false), Gori::Discover::Config.new)
  djob = Gori::MCP::Tools::DiscoverJob.new("dj1", engine,
    Gori::MCP::Tools::JobAudit.new("http://t/", nil, 1, nil, 0_i64), nil)
  tools.hold_discover_job_for_projects_spec(djob)
  djob
end

private def with_isolated_projects(asked_permissions = nil, &)
  root = File.tempname("gori-projhome")
  Dir.mkdir_p(root)
  prev = ENV["GORI_HOME"]?
  prev_layer = Gori::Env.layer
  ENV["GORI_HOME"] = root
  tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false, asked_permissions: asked_permissions)
  begin
    yield tools
  ensure
    tools.current_store.try(&.close) rescue nil
    Gori::Env.layer = prev_layer
    Gori::Settings.load_project_network(nil, bind: false) # process globals a bind installs
    prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
    FileUtils.rm_rf(root)
  end
end

describe "Gori::MCP::Tools project switch refusals" do
  # #1556 — the refusal named a hand-typed "fuzz/mine" whatever was running, sending an agent
  # to look for a job that did not exist.
  it "names the kind of the job that blocks a switch" do
    with_isolated_projects do |tools|
      slug = mcp_ok_json(tools, "create_project", %({"name":"Busy"}))["slug"].as_s
      djob = running_discover_job(tools)
      r = tools.call("switch_project", JSON.parse(%({"project":#{slug.to_json}})))
      r.error_code.should eq("PROJECT_BUSY")
      r.text.should contain("discover job(s) are running")
      r.text.should_not contain("fuzz")
      # A drain rescue or a non-terminal ErrorEvent flips status to :error while the engine still
      # runs against this project; only the runner fiber leaving (`finalize_job`) frees it.
      djob.status = :error
      tools.call("switch_project", JSON.parse(%({"project":#{slug.to_json}}))).error_code.should eq("PROJECT_BUSY")
      # …and still `live?`, the predicate `stop_job` asks too: an agent told "stop them first"
      # must be able to stop it, not hear `already_finished`.
      djob.live?.should be_true
      djob.finalized = true
      mcp_ok_json(tools, "switch_project", %({"project":#{slug.to_json}}))["switched"].as_bool.should be_true
    end
  end

  it "drops pending reviews, answers and rule grants on switch and explicit unbind" do
    with_isolated_projects(Set{"write"}) do |tools|
      tools.enable_host_reviews
      mcp_ok_json(tools, "create_project", %({"name":"First"}))
      mcp_ok_json(tools, "create_project", %({"name":"Second"}))
      args = JSON.parse(%({"pattern":"x","replacement":"y"}))
      list = -> { JSON.parse(tools.host_review(%({"op":"list"}))) }
      [%({"project":"Second"}), %({"unbind":true})].each do |target|
        tools.call("create_rule", args).error_code.should eq("APPROVAL_PENDING")
        snapshot = list.call
        card = snapshot["pending"][0]
        answer = {op: "decide", session: snapshot["session"], project: snapshot["project"],
                  id: card["id"], token: card["token"], decision: "project_rules"}.to_json
        JSON.parse(tools.host_review(answer))["ok"].as_bool.should be_true
        tools.call("create_rule", args).is_error.should be_false
        tools.call("create_note", JSON.parse(%({"text":"held"}))).error_code.should eq("APPROVAL_PENDING")
        mcp_ok_json(tools, "switch_project", target)
        after = list.call
        after["pending"].as_a.should be_empty
        after["resolved"].as_a.should be_empty
        after["project"].should_not eq(snapshot["project"])
        JSON.parse(tools.host_review(answer))["error"].should eq("stale")
      end
      mcp_ok_json(tools, "switch_project", %({"project":"Second"}))
      tools.call("create_rule", args).error_code.should eq("APPROVAL_PENDING")
    end
  end

  # #1558 — deleting the served project needs a way off it, and a server bound to its one
  # temporary project had nowhere to switch to.
  it "unbinds with unbind:true so the project it served can be deleted" do
    with_isolated_projects do |tools|
      slug = mcp_ok_json(tools, "create_project", %({"name":"Temp"}))["slug"].as_s

      both = tools.call("switch_project", JSON.parse(%({"project":#{slug.to_json},"unbind":true})))
      both.error_code.should eq("INVALID_ARGUMENT")
      both.field.should eq("unbind")

      djob = running_discover_job(tools)
      busy = tools.call("switch_project", JSON.parse(%({"unbind":true})))
      busy.error_code.should eq("PROJECT_BUSY")
      busy.text.should contain("discover job(s) are running")
      djob.status = :done
      djob.finalized = true

      # A project pinned to a jump host: the bind installs it as the process's route.
      tools.current_store.not_nil!.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "http://jump.internal:3128")
      mcp_ok_json(tools, "switch_project", %({"project":#{slug.to_json}}))
      Gori::Settings.upstream_route("collector.example").host.should eq("jump.internal")

      left = mcp_ok_json(tools, "switch_project", %({"unbind":true}))
      left["switched"].as_bool.should be_true
      left["project"].raw.should be_nil
      left["previous_project"].as_s.should eq("Temp")
      info = mcp_ok_json(tools, "project_info", "{}")
      info["bound"].as_bool.should be_false
      info["project"].raw.should be_nil
      mcp_ok_json(tools, "list_projects", "{}")["bound"].as_bool.should be_false
      tools.call("list_history", JSON.parse("{}")).error_code.should eq("NO_PROJECT")
      # …and an unbound OAST dial no longer leaves through the old project's jump host.
      Gori::Settings.project_upstream_proxy.should be_nil
      Gori::Settings.upstream_route("collector.example").host.should_not eq("jump.internal")

      # Unbinding an unbound server is a no-op, not an error.
      mcp_ok_json(tools, "switch_project", %({"unbind":true}))["switched"].as_bool.should be_false

      dry = mcp_ok_json(tools, "delete_project", %({"project":#{slug.to_json}}))
      dry["deletable"].as_bool.should be_true
      done = mcp_ok_json(tools, "delete_project",
        %({"project":#{slug.to_json},"dry_run":false,"confirmation_token":#{dry["confirmation_token"].as_s.to_json}}))
      done["deleted"].as_bool.should be_true
      mcp_ok_json(tools, "list_projects", "{}")["total_projects"].as_i.should eq(0)
    end
  end
end
