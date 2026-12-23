require "../../spec_helper"
require "file_utils"
require "json"

# `gori run project create / delete` — project resolution and the delete preview. These
# operate on the on-disk registry, so they are the CLI surface where a wrong answer
# destroys data: the delete preview is the only thing standing between `rm -rf` and a
# project the operator did not mean to name.

# Private CLI glue — reopen the module for bare-call wrappers.
module Gori::CLI::Run
  def self.project_object_counts_for_spec(project : Gori::Project) : {Int64?, Int32?}
    project_object_counts(project)
  end

  def self.delete_preview_verdict_for_spec(project : Gori::Project, locked : Bool,
                                           open_elsewhere : Bool) : String
    delete_preview_verdict(project, locked, open_elsewhere)
  end

  def self.scope_rule_json_for_spec(rule : Gori::Scope::Rule) : JSON::Any
    JSON.parse(JSON.build { |j| scope_rule_json(j, rule) })
  end

  def self.cmd_project_rename_for_spec(args : Array(String)) : Nil
    cmd_project_rename(args)
  end

  def self.cmd_project_describe_for_spec(args : Array(String)) : Nil
    cmd_project_describe(args)
  end

  def self.cmd_project_tag_for_spec(args : Array(String)) : Nil
    cmd_project_tag(args)
  end
end

private def with_project_root(&)
  root = File.tempname("gori-projroot")
  begin
    yield Gori::ProjectRegistry.new(root)
  ensure
    FileUtils.rm_rf(root)
  end
end

private def seed_project_flow(store) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "ex.test", port: 443,
    method: "GET", target: "/", http_version: "HTTP/1.1",
    head: "GET / HTTP/1.1\r\nHost: ex.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
end

# One handle, closed exactly once — Store#close is NOT idempotent (a 2nd @done.receive
# blocks forever), so each open gets its own short block instead of a close-then-flag.
private def with_project_store(project : Gori::Project, &)
  store = Gori::Store.open(project.db_path)
  begin
    yield store
  ensure
    store.close
  end
end

describe "gori run project create" do
  it "reports created-vs-reopened from the registry, not from a name lookup" do
    with_project_root do |registry|
      project, created = registry.create_or_reopen("spec proj")
      created.should be_true
      # A name that is a PREFIX of the first project's short id: #find would resolve it to
      # that project and call this brand-new one a reopen.
      id = registry.id_of(project).not_nil!
      other, other_created = registry.create_or_reopen(id[0, 4])
      other_created.should be_true
      other.dir.should_not eq(project.dir)

      registry.create_or_reopen("spec proj")[1].should be_false # same name → reopen
    end
  end

  it "materializes the DB so a description-less project is immediately listed" do
    with_project_root do |registry|
      # #list skips a directory with no DB; a lazily-created one would stay invisible to
      # `project list` / --project until something captured into it.
      project = registry.create("spec proj")
      File.exists?(project.db_path).should be_true
      registry.list.map(&.name).should eq(["spec proj"])
    end
  end

  it "refuses a project name containing invalid UTF-8 as a clean registry error" do
    with_project_root do |registry|
      invalid = String.new(Bytes[0xff, 0xfe])
      error = expect_raises(Gori::Error) { registry.create(invalid) }
      error.message.not_nil!.should contain("valid UTF-8")
    end
  end

  it "leaves an existing DB untouched when create reopens the project" do
    with_project_root do |registry|
      project = registry.create("spec proj")
      with_project_store(project) { |store| seed_project_flow(store) }
      registry.create("spec proj") # reopen path: must not recreate the DB
      with_project_store(project, &.count.should(eq(1)))
    end
  end
end

describe "gori run project delete (preview)" do
  it "counts the flows and issues that deleting would destroy" do
    with_project_root do |registry|
      project = registry.create("spec proj")
      with_project_store(project) do |store|
        2.times { seed_project_flow(store) }
        store.insert_issue("finding", Gori::Store::Severity::Low, "ex.test", nil)
      end
      Gori::CLI::Run.project_object_counts_for_spec(project).should eq({2_i64, 1})
      # The whole directory is what rm_rf takes, so the preview sizes it (DB + WAL/SHM +
      # sidecars), never just the DB file.
      project.disk_size.should be > project.db_size
    end
  end

  it "reports nil counts for a project whose DB was deleted under it" do
    with_project_root do |registry|
      project = registry.create("empty proj")
      File.delete(project.db_path)
      Gori::CLI::Run.project_object_counts_for_spec(project).should eq({nil, nil})
      project.disk_size.should be > 0 # the .name/.id sidecars still go with the directory
    end
  end

  it "sizes a directory whose path contains glob metacharacters" do
    root = File.tempname("gori-proj[root]") # `[...]` is a glob character class
    begin
      project = Gori::ProjectRegistry.new(root).create("globby")
      project.disk_size.should be > 0
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # `ProjectRegistry#delete` refuses on EITHER lock, so a preview that ends in "re-run with
  # --yes" while one of them is held is promising a delete its own next step declines.
  it "predicts the refusal instead of inviting --yes when the project is held" do
    with_project_root do |registry|
      project = registry.create("held proj")
      free = Gori::CLI::Run.delete_preview_verdict_for_spec(project, false, false)
      free.should contain("re-run with --yes")

      # The case the preview used to miss entirely: nobody is capturing, a peer merely has
      # the database open (an MCP server takes no capture lock and writes issues and notes
      # all the same).
      open_only = Gori::CLI::Run.delete_preview_verdict_for_spec(project, false, true)
      open_only.should contain("held by another gori instance")
      open_only.should_not contain("--yes to remove")

      capturing = Gori::CLI::Run.delete_preview_verdict_for_spec(project, true, false)
      capturing.should contain("held by a live capture")
    end
  end

  # The probe behind the second half of that verdict, against a REAL open handle — the
  # counts above run through a read-only Store of their own, so the preview has to ask
  # after closing it or it finds its own lock and calls every project held.
  it "reads a live peer's handle as 'open in another instance', and its own as not" do
    with_project_root do |registry|
      project = registry.create("lock proj")
      Gori::OpenLock.in_use?(project.db_path).should be_false
      with_project_store(project) do |_store|
        Gori::OpenLock.in_use?(project.db_path).should be_true
      end
      Gori::CLI::Run.project_object_counts_for_spec(project) # opens and closes its own handle
      Gori::OpenLock.in_use?(project.db_path).should be_false
    end
  end
end

describe "gori run project delete (resolution)" do
  # The delete resolves through `ProjectRegistry#find`, which refuses a name that addresses
  # two projects on every surface (#1163) — the rule this command used to keep privately.
  it "refuses a display name shared by two projects, and accepts either slug" do
    root = File.tempname("gori-projroot")
    begin
      registry = Gori::ProjectRegistry.new(root)
      # What create_for_workspace produces for two checkouts with the same basename:
      # distinct slugs (my-api, my-api-2), one shared display name.
      first = registry.create("My API")
      twin = File.join(root, "my-api-2")
      Dir.mkdir_p(twin)
      File.write(File.join(twin, Gori::ProjectRegistry::NAME_FILE), "My API")
      Gori::Store.open(File.join(twin, Gori::Project::DB_FILE)).close

      registry.list.count { |p| p.name == "My API" }.should eq(2)
      expect_raises(Gori::ProjectRegistry::Ambiguous) { registry.find("My API") }
      expect_raises(Gori::ProjectRegistry::Ambiguous) { registry.find("my api") } # case-insensitive
      # Slugs are unique, so an exact one is never called ambiguous.
      registry.find("my-api").try(&.dir).should eq(first.dir)
      registry.find("my-api-2").try(&.dir).should eq(twin)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "does not call a uniquely-named project ambiguous" do
    with_project_root do |registry|
      alpha = registry.create("alpha")
      registry.create("beta")
      registry.find("alpha").try(&.dir).should eq(alpha.dir)
    end
  end

  it "does not call an unknown name ambiguous (that is a separate, clearer error)" do
    # Raising for a name that matches nothing would report a collision where the real
    # problem is a typo.
    with_project_root do |registry|
      registry.create("alpha")
      registry.find("no-such-project").should be_nil
    end
  end
end

# `scope add --format json` (#1117): the success line used to carry no id at all, so a script
# that added a rule it meant to remove later had nothing to remove it by. The object is the one
# `scope --format json` lists, because both call `scope_rule_json`.
describe "gori run project scope add --format json" do
  it "is the listed rule, id included" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", " api.example.test ").should be_true
      rule = scope.rules.find { |r| r.pattern == "api.example.test" }.not_nil!
      j = Gori::CLI::Run.scope_rule_json_for_spec(rule)
      j.as_h.keys.should eq(["id", "kind", "type", "pattern"])
      {j["id"].as_i64, j["kind"].as_s, j["type"].as_s, j["pattern"].as_s}
        .should eq({rule.id, "include", "host", "api.example.test"})
    end
  end
end

# #1388: `scope list` said "Scope filtering: DISABLED" while `gori run send` refused an
# out-of-scope target — the gate is armed by the rules existing, enabled or not.
describe "gori run project scope — the active-send gate line" do
  it "says ON whenever a rule exists, whatever the enabled flag" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      Gori::CLI::Run.scope_gate_line(scope).should contain("no rules")
      scope.add("include", "host", "example.com")
      scope.enabled?.should be_false
      Gori::CLI::Run.scope_gate_line(scope).should start_with("Active-send gate: ON (1 rule)")
    end
  end

  # #1694: the Sandbox refuses an out-of-scope send whatever --allow-unscoped says, a sweep's
  # exclude holds under it too, and an excludes-only scope includes nothing.
  it "names the Sandbox, the sweeps' excludes and an excludes-only scope" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.enable_sandbox
      line = Gori::CLI::Run.scope_gate_line(scope)
      line.should contain("no rules")
      line.should contain("the Sandbox refuses every send")
      line.should_not contain("not restricted")

      scope.add("exclude", "string", "/admin")
      line = Gori::CLI::Run.scope_gate_line(scope)
      line.should contain("an exclude rule still stops fuzz/mine/discover")
      line.should contain("No include rule, so every target is out of scope")
      line.should contain("Sandbox ON: an out-of-scope send is refused even under --allow-unscoped")

      scope.add("include", "host", "example.com")
      scope.disable_sandbox
      line = Gori::CLI::Run.scope_gate_line(scope)
      line.should_not contain("No include rule")
      line.should_not contain("Sandbox")
    end
  end
end

# #1389: an import that clashes with an existing name said "choose another name" and never
# which flag does that.
describe "gori run project import — the name clash hint" do
  it "names --name when it was not passed, and only for the clash" do
    msg = %(project "demo" already exists — choose another name)
    Gori::CLI::Run.import_error_message(msg, nil).should end_with("(pass --name NEW to import it under another; `gori run project rename` changes either name later)")
    Gori::CLI::Run.import_error_message(msg, "demo").should eq(msg)
    Gori::CLI::Run.import_error_message("archive is corrupt", nil).should eq("archive is corrupt")
  end
end

# #1703: renaming a project, or clearing its description, had no headless form — `create` on a
# reopen keeps the name and skips an empty description.
describe "gori run project rename / describe" do
  it "renames the display name and keeps the slug and short id" do
    registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
    project = registry.create("rename-1703")
    begin
      Gori::CLI::Run.cmd_project_rename_for_spec([registry.id_of(project).not_nil!, "Renamed 1703"])
      renamed = registry.find("Renamed 1703").not_nil!
      renamed.dir.should eq(project.dir)
      registry.id_of(renamed).should eq(registry.id_of(project))
      registry.find("rename-1703").try(&.dir).should eq(project.dir) # the slug still answers
    ensure
      registry.delete(project)
    end
  end

  it "sets and clears the description, which create cannot clear" do
    registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
    project = registry.create("describe-1703", "d1")
    begin
      registry.create("describe-1703", "") # a reopen: the description is left as it was
      with_project_store(project, &.setting(Gori::Project::DESCRIPTION_KEY).should(eq("d1")))
      Gori::CLI::Run.cmd_project_describe_for_spec(["describe-1703", "  staging sweep  "])
      with_project_store(project, &.setting(Gori::Project::DESCRIPTION_KEY).should(eq("staging sweep")))
      # The words an archive brought, set again here, are this operator's.
      with_project_store(project, &.set_setting(Gori::Project::IMPORTED_DESCRIPTION_KEY, Gori::Project.description_mark("staging sweep")).should(be_true))
      Gori::CLI::Run.cmd_project_describe_for_spec(["describe-1703", "staging sweep"])
      with_project_store(project, &.setting(Gori::Project::IMPORTED_DESCRIPTION_KEY).should(be_nil))
      Gori::CLI::Run.cmd_project_describe_for_spec(["describe-1703", "--clear"])
      with_project_store(project, &.setting(Gori::Project::DESCRIPTION_KEY).should(be_nil))
    ensure
      registry.delete(project)
    end
  end

  it "replaces and clears the tags, comma-separated arguments included" do
    registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
    project = registry.create("tag-cli", tags: ["old"])
    begin
      Gori::CLI::Run.cmd_project_tag_for_spec(["tag-cli", "web,External", "#api"])
      registry.tags_of(project).should eq(["web", "External", "api"])
      Gori::CLI::Run.cmd_project_tag_for_spec(["tag-cli", "--clear"])
      registry.tags_of(project).should be_empty
    ensure
      registry.delete(project)
    end
  end
end

# `scope update <id>` with no field printed "updated" and exited 0. `abort` exits, so the
# refusal is pinned over the source: it must precede the store write.
describe "gori run project scope update — nothing to change" do
  it "refuses a call that sets no field before touching the store" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "project.cr"))
    body = src[src.index!("def self.cmd_scope_update")..]
    refusal = body.index!("nothing to change — pass --kind, --type and/or --pattern")
    refusal.should be < body.index!("with_store(project)")
  end
end

describe "gori run project scope sync document" do
  it "accepts a leading UTF-8 BOM on the scope document" do
    text = "\uFEFF" + %({"rules":[],"sandbox":true})
    doc = Gori::CLI::Run.parse_scope_doc(text).as(Gori::CLI::Run::ScopeDoc)
    doc.rules.should eq([] of {String, String, String})
    doc.sandbox.should be_true
  end

  it "reads the shape `scope --format json` prints, ignoring its read-only facts" do
    text = <<-JSON
      {"enabled":false,"active_send_gate":true,"sandbox":true,
       "rules":[{"id":3,"kind":"include","type":"host","pattern":" *.acme.test "},
                {"kind":"exclude","type":"regex","pattern":"^https://a\\\\.test/admin"},
                {"pattern":"plain.test"},{"pattern":"plain.test"}]}
      JSON
    doc = Gori::CLI::Run.parse_scope_doc(text)
    doc = doc.as(Gori::CLI::Run::ScopeDoc)
    doc.rules.should eq([{"include", "host", "*.acme.test"}, {"exclude", "regex", "^https://a\\.test/admin"},
                         {"include", "host", "plain.test"}])
    doc.sandbox.should be_true
    doc.enabled.should be_false
    Gori::CLI::Run.parse_scope_doc("{\"rules\":[]}").as(Gori::CLI::Run::ScopeDoc).sandbox.should be_nil
    Gori::CLI::Run.parse_scope_doc("{\"rules\":[]}").as(Gori::CLI::Run::ScopeDoc).bypass.should be_nil
    Gori::CLI::Run.parse_scope_doc("{\"rules\":[],\"bypass_hosts\":[\"api.anthropic.com\",\"*.openai.com\"]}")
      .as(Gori::CLI::Run::ScopeDoc).bypass.should eq(["api.anthropic.com", "*.openai.com"])
  end

  it "refuses a document it cannot apply whole" do
    {
      "[1]"                                                                => "must be a JSON object",
      "{\"rules\":[],\"redirects\":[\"x\"]}"                               => %(unknown key "redirects"),
      "{\"rules\":[],\"bypass_hosts\":[\"api.*.test\"]}"                   => "bypass_hosts[0]: \"api.*.test\": only an exact host or *.domain",
      "{\"rules\":[],\"bypass_hosts\":[\"api.test:0\"]}"                   => "bypass_hosts[0]: \"api.test:0\": a port is 1 to 65535",
      "{\"rules\":[],\"bypass_hosts\":[\"*.co.uk\"]}"                      => "co.uk is a registry suffix",
      "{\"rules\":[],\"bypass_hosts\":\"api.test\"}"                       => "bypass_hosts must be an array",
      "{\"sandbox\":\"yes\",\"rules\":[]}"                                 => "sandbox must be true or false",
      "{}"                                                                 => "nothing to sync",
      "{\"rules\":[{\"pattern\":\"\"}]}"                                   => "rules[0]: pattern is required",
      "{\"rules\":[{\"kind\":\"Include\",\"pattern\":\"a\"}]}"             => "rules[0]: invalid kind",
      "{\"rules\":[{\"type\":\"glob\",\"pattern\":\"a\"}]}"                => "rules[0]: invalid type",
      "{\"rules\":[{\"type\":\"regex\",\"pattern\":\"(\"}]}"               => "rules[0]:",
      "{\"rules\":[{\"type\":\"host\",\"pattern\":\"https://a.test/x\"}]}" => "rules[0]:",
      "{\"rules\":[{\"pattern\":\"a\",\"method\":\"GET\"}]}"               => %(rules[0]: unknown key "method"),
      "not json"                                                           => "not JSON",
      "{\"rules\":[{\"kind\":[\"exclude\"],\"pattern\":\"x.test\"}]}"      => "rules[0]: kind must be a string",
      "{\"rules\":[{\"kind\":null,\"pattern\":\"x.test\"}]}"               => "rules[0]: kind must be a string",
      "{\"rules\":[{\"type\":7,\"pattern\":\"x.test\"}]}"                  => "rules[0]: type must be a string",
      "{\"rules\":[{\"pattern\":[\"x.test\"]}]}"                           => "rules[0]: pattern must be a string",
      "{\"rules\":[{\"id\":\"3\",\"pattern\":\"x.test\"}]}"                => "rules[0]: id must be an integer",
      "{\"rules\":[],\"active_send_gate\":\"no\"}"                         => "active_send_gate must be true or false",
    }.each do |text, reason|
      Gori::CLI::Run.parse_scope_doc(text).as(String).should contain(reason)
    end
  end
end

describe "gori run project scope sync and bypass conflicts" do
  # `abort` exits, so the wiring is read off the source, as for `scope update` above.
  it "refuses a bypass entry an exclude names before anything is written, dry run or not" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "project.cr"))
    body = src[src.index!("private def self.cmd_scope_sync")..]
    src[/private def self\.scope_sync_conflict.*?\n      end/m].should contain("Scope.bypass_conflict(")
    conflict = body.index!("scope_sync_conflict(doc, scope)")
    conflict.should be < body.index!("scope.sync(")
    conflict.should be < body.index!("scope.sync_diff(")
  end
end

describe "gori run project scope sync partial documents" do
  it "leaves out what a document leaves out, and refuses a document that names nothing" do
    doc = Gori::CLI::Run.parse_scope_doc(%({"bypass_hosts": ["api.model.test"]})).as(Gori::CLI::Run::ScopeDoc)
    doc.rules.should be_nil
    doc.sandbox.should be_nil
    doc.bypass.should eq(["api.model.test"])
    Gori::CLI::Run.parse_scope_doc(%({"rules": []})).as(Gori::CLI::Run::ScopeDoc).rules.should eq([] of {String, String, String})
    Gori::CLI::Run.parse_scope_doc("{}").as(String).should contain("nothing to sync")
    Gori::CLI::Run.parse_scope_doc(%({"rules": null})).as(String).should contain("rules must be an array")
    Gori::CLI::Run.parse_scope_doc(%({"rules": [], "generation": 4})).should be_a(Gori::CLI::Run::ScopeDoc)
    Gori::CLI::Run.parse_scope_doc(%({"rules": [], "generation": "4"})).as(String).should contain("generation must be an integer")
  end
end
