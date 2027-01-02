require "../../spec_helper"

include Gori::Tui

# The Repeater's §…§ send expands env tokens and THEN parses markers, so a project value is
# spliced as a literal there too: it must not open a position or arm a `¦chain`.
describe "RepeaterView marker send with an env value" do
  it "sends a marker+exec value as its own bytes and runs nothing" do
    posix_only!("a #!/bin/sh hook script")
    dir = File.tempname("gori-rv-splice")
    Dir.mkdir_p(dir)
    hook = File.join(dir, "h.sh")
    tally = File.join(dir, "tally")
    File.write(hook, "#!/bin/sh\necho ran >> '#{tally}'\ncat\n")
    File.chmod(hook, 0o755)
    prev = Gori::Settings.project_env_vars
    value = "§z¦exec:#{hook}§"
    Gori::Settings.project_env_vars = [{"P", value}]
    Gori::Env.bump_highlight_rev
    begin
      view = RepeaterView.new
      view.restore("https://h.test", "GET /?a=§v§&t=$P HTTP/1.1\r\nHost: h.test\r\n\r\n", false, true)
      String.new(view.request_bytes).lines.first.should eq("GET /?a=v&t=#{value} HTTP/1.1")
      File.exists?(tally).should be_false
    ensure
      Gori::Settings.project_env_vars = prev
      Gori::Env.bump_highlight_rev
      FileUtils.rm_rf(dir)
    end
  end

  it "refuses a send whose env value supplies the chain's command step, and runs nothing" do
    posix_only!("a #!/bin/sh hook script")
    dir = File.tempname("gori-rv-envexec")
    Dir.mkdir_p(dir)
    hook = File.join(dir, "h.sh")
    tally = File.join(dir, "tally")
    File.write(hook, "#!/bin/sh\necho ran >> '#{tally}'\ncat\n")
    File.chmod(hook, 0o755)
    prev = Gori::Settings.project_env_vars
    Gori::Settings.project_env_vars = [{"P", "exec:#{hook}"}, {"H", hook}]
    Gori::Env.bump_highlight_rev
    begin
      view = RepeaterView.new
      view.restore("https://h.test", "POST /?a=x HTTP/1.1\r\nHost: h.test\r\nContent-Length: 3\r\n\r\n§abc¦$P§", false, true)
      expect_raises(Gori::Fuzz::ChainError, Gori::Fuzz::Plan::ENV_COMMAND_REFUSAL) { view.request_bytes }
      # Nor does the explicit `^L` reflection, which may otherwise spend one run.
      view.toggle_auto_content_length
      File.exists?(tally).should be_false
      # A template that names the exec step itself still takes its argument from env.
      named = RepeaterView.new
      named.restore("https://h.test", "GET /?a=§abc¦exec:$H§ HTTP/1.1\r\nHost: h.test\r\n\r\n", false, true)
      String.new(named.request_bytes).lines.first.should eq("GET /?a=abc HTTP/1.1")
      File.read(tally).lines.size.should eq(1)
    ensure
      Gori::Settings.project_env_vars = prev
      Gori::Env.bump_highlight_rev
      FileUtils.rm_rf(dir)
    end
  end

  it "refuses a value it cannot place beside a marker, and one adding a command step beside a literal one" do
    posix_only!("a #!/bin/sh hook script")
    dir = File.tempname("gori-rv-misplace")
    Dir.mkdir_p(dir)
    hook = File.join(dir, "h.sh")
    tally = File.join(dir, "tally")
    File.write(hook, "#!/bin/sh\necho ran >> '#{tally}'\ncat\n")
    File.chmod(hook, 0o755)
    prev = Gori::Settings.project_env_vars
    Gori::Settings.project_env_vars = [{"M", "§a"}, {"P", "exec:#{hook}"}]
    Gori::Env.bump_highlight_rev
    begin
      view = RepeaterView.new
      view.restore("https://h.test", "GET /?a=§$M§ HTTP/1.1\r\nHost: h.test\r\n\r\n", false, true)
      expect_raises(Gori::Fuzz::ChainError, Gori::Fuzz::Plan::ENV_SPLICE_REFUSAL) { view.request_bytes }
      added = RepeaterView.new
      added.restore("https://h.test", "GET /?a=§v¦exec:#{hook}|$P§ HTTP/1.1\r\nHost: h.test\r\n\r\n", false, true)
      expect_raises(Gori::Fuzz::ChainError, Gori::Fuzz::Plan::ENV_COMMAND_REFUSAL) { added.request_bytes }
      File.exists?(tally).should be_false
    ensure
      Gori::Settings.project_env_vars = prev
      Gori::Env.bump_highlight_rev
      FileUtils.rm_rf(dir)
    end
  end
end

# `repeater.change-method` / `repeater.body-to-*`: the tab's half of `Repeater::Transform` (the
# conversions themselves are spec/repeater/transform_spec.cr).
describe "RepeaterView#transform_request" do
  json = "POST /api HTTP/1.1\nHost: a.test\nX-Trace: 1\nContent-Type: application/json\nContent-Length: 11\n\n{\"a\":\"1 2\"}"
  to_form = Gori::Repeater::Transform::Encoding::Form

  it "updates the send hint after a rebind and a clear" do
    previous = Gori::Settings.keymap_overrides
    reg = Gori::Verbs.registry
    view = RepeaterView.new
    view.menu_registry = reg
    view.restore("https://a.test", json, false, true)
    Gori::Settings.keymap_overrides = {"repeater.send" => ["z"]}
    view.transform_request(body_as: to_form).should contain("send it with z")
    view.restore("https://a.test", json, false, true)
    Gori::Settings.keymap_overrides = {"repeater.send" => [] of String}
    note = view.transform_request(body_as: to_form)
    note.should contain(Gori::Hotkeys.menu_chip(reg, "repeater.send"))
    note.should_not contain("^R")
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end

  it "converts the body as one undoable edit, and undo restores the request exactly" do
    view = RepeaterView.new
    view.restore("https://a.test", json, false, true)
    view.transform_request(body_as: to_form).should eq("converted the body from JSON to form-urlencoded — send it with ^R")
    view.request_text.should eq("POST /api HTTP/1.1\nHost: a.test\nX-Trace: 1\n" \
                                "Content-Type: application/x-www-form-urlencoded\nContent-Length: 5\n\na=1+2")
    view.dirty?.should be_true
    view.focus_pane(:request)
    view.edit_undo
    view.request_text.should eq(json)
  end

  it "frames the new body only under auto-Content-Length" do
    view = RepeaterView.new
    view.restore("https://a.test", json, false, false)
    view.transform_request(body_as: to_form)
    view.request_text.should contain("Content-Length: 11\n")
  end

  it "changes the method, the query into a body and back" do
    view = RepeaterView.new
    view.restore("https://a.test", "GET /s?q=a%20b HTTP/1.1\nHost: a.test\n\n", false, true)
    view.transform_request(change_method: true)
      .should eq("changed the method from GET to POST and moved the query into the body — send it with ^R")
    view.request_text.should eq("POST /s HTTP/1.1\nHost: a.test\nContent-Type: application/x-www-form-urlencoded\n" \
                                "Content-Length: 7\n\nq=a%20b")
    view.transform_request(change_method: true)
    view.request_text.should eq("GET /s?q=a%20b HTTP/1.1\nHost: a.test\n\n")
  end

  # Auto-Content-Length off means gori does not manage the length — for the method change too.
  it "leaves Content-Length alone on a method change under auto-Content-Length off, and says so" do
    view = RepeaterView.new
    view.restore("https://a.test", "GET /s?q=1 HTTP/1.1\nHost: a.test\n\n", false, false)
    view.transform_request(change_method: true).should contain("auto Content-Length is off")
    view.request_text.should eq("POST /s HTTP/1.1\nHost: a.test\nContent-Type: application/x-www-form-urlencoded\n\nq=1")
  end

  # The tab is a draft the operator reads before ^R, so a token may ride into the query here.
  it "moves a token into the query, where the editor shows it" do
    view = RepeaterView.new
    view.restore("https://a.test", "POST /l HTTP/1.1\nHost: a.test\nContent-Type: application/x-www-form-urlencoded\n\nu=a&p=$PW", false, true)
    view.transform_request(change_method: true)
    view.request_text.should eq("GET /l?u=a&p=$PW HTTP/1.1\nHost: a.test\n\n")
  end

  # The tab passes its own marker provenance: a capture whose `§` was never declared sends it as
  # a byte, so the conversion splits and encodes it as one; a draft keeps a marker whole.
  it "follows the tab's marker provenance" do
    req = "POST /p HTTP/1.1\nHost: a.test\nContent-Type: application/x-www-form-urlencoded\n\na=§1&b=§2"
    evidence = RepeaterView.new
    evidence.restore("https://a.test", req, false, true, evidence: true)
    evidence.literal_markers?.should be_true
    evidence.transform_request(body_as: Gori::Repeater::Transform::Encoding::Json)
    evidence.request_text.should end_with(%({"a":"§1","b":"§2"}))
    draft = RepeaterView.new
    draft.restore("https://a.test", req, false, true)
    draft.transform_request(body_as: Gori::Repeater::Transform::Encoding::Json)
    draft.request_text.should end_with(%({"a":"§1&b=§2"}))
  end

  it "keeps $ENV tokens and §markers§ as text, so they still expand at send" do
    view = RepeaterView.new
    view.restore("https://a.test", "POST /p HTTP/1.1\nHost: a.test\nContent-Type: application/x-www-form-urlencoded\n\n" \
                                   "k=$ENV.KEY&m=§v§", false, true)
    view.transform_request(body_as: Gori::Repeater::Transform::Encoding::Json)
    view.request_text.should end_with(%({"k":"$ENV.KEY","m":"§v§"}))
  end

  it "shows a refusal on the status line and leaves the pane unchanged" do
    req = "POST /p HTTP/1.1\nHost: a.test\nContent-Type: application/json\n\n[1]"
    view = RepeaterView.new
    view.restore("https://a.test", req, false, true)
    view.transform_request(body_as: to_form).should eq("convert body: the JSON body is not an object at its top level")
    view.transform_request(change_method: true).should eq("change method: the body is not form-urlencoded; convert it first")
    view.request_text.should eq(req)
    view.dirty?.should be_false
  end

  it "edits nothing for a conversion to the body's own encoding" do
    view = RepeaterView.new
    view.restore("https://a.test", json, false, true)
    view.transform_request(body_as: Gori::Repeater::Transform::Encoding::Json)
      .should eq("the body is already JSON — nothing to convert")
    view.dirty?.should be_false
  end

  it "refuses a %%% group and hex mode" do
    group = "POST /a HTTP/1.1\nHost: a\nContent-Type: application/json\n\n{}\n%%%\nGET /b HTTP/1.1\nHost: a\n\n"
    view = RepeaterView.new
    view.restore("https://a", group, false, true)
    view.transform_request(change_method: true).should contain("%%%")
    view.request_text.should eq(group)
    hex = RepeaterView.new
    hex.restore("https://a.test", json, false, true)
    hex.toggle_request_hex.should be_true
    hex.transform_request(change_method: true).should contain("hex mode")
  end
end

# The slot pairs the response on screen with the request it answers. The editor holds the
# operator's next one.
describe "RepeaterView#comparer_slot" do
  req = ->(path : String) { "GET #{path} HTTP/1.1\r\nHost: h.test\r\n\r\n" }
  ok = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "hi".to_slice, nil, 1_i64)
  requested = ->(slot : ComparerSlot?) { slot.not_nil!.lines(:request).first }

  it "holds the request that was sent, its name and its target, after an edit" do
    view = RepeaterView.new
    view.restore("https://h.test", req.call("/sent"), false, true)
    view.sent_request = {view.target, view.request_text, false, true, nil, false}
    view.sent_wire = req.call("/sent?slot=1").to_slice # the seam's own pass is in the wire
    view.apply(ok)
    view.replace_request(req.call("/edited").sub("GET", "POST"))
    view.focus_pane(:target)
    ".evil".each_char { |c| view.target_insert(c) }
    view.target.should eq("https://h.test.evil")
    slot = view.comparer_slot.not_nil!
    slot.label.should eq("GET /sent?slot=1")
    slot.method.should eq("GET")
    slot.host.should eq("h.test")
    requested.call(slot).should eq("GET /sent?slot=1 HTTP/1.1")
  end

  it "holds the restored send, and the new one once it lands" do
    view = RepeaterView.new
    view.restore("https://h.test", req.call("/1"), true, true) # HTTP/2: the same text, other frames
    %w[/1 /2].each do |path|
      view.replace_request(req.call(path))
      view.sent_request = {view.target, view.request_text, true, true, nil, false}
      view.sent_wire = view.request_bytes
      view.apply(ok)
    end
    view.restore_send(view.send_history[0])
    view.replace_request(req.call("/3"))
    view.comparer_slot.not_nil!.label.should eq("GET /1")
  end

  # Editor text rather than wire: a stored row, or a member of a marked send.
  it "sends the answered text through the same pass a send takes when only the text was kept" do
    previous = Gori::Settings.project_env_vars
    Gori::Settings.project_env_vars = [{"TOKEN", "val"}]
    Gori::Env.bump_highlight_rev
    view = RepeaterView.new
    view.restore("https://h.test", "GET /$TOKEN?m=§a¦base64-encode§ HTTP/1.1\nHost: h.test\n\n", false, true,
      response_head: "HTTP/1.1 200 OK\r\n\r\n".to_slice)
    requested.call(view.comparer_slot).should eq("GET /val?m=YQ== HTTP/1.1") # untouched: as it would go out
    view.replace_request(req.call("/edited"))
    requested.call(view.comparer_slot).should eq("GET /val?m=§a¦base64-encode§ HTTP/1.1")
  ensure
    Gori::Settings.project_env_vars = previous if previous
    Gori::Env.bump_highlight_rev
  end

  it "holds the handshake a WebSocket send dialled" do
    handshake = "GET /chat HTTP/1.1\r\nHost: h.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    view = RepeaterView.new
    view.restore("wss://h.test", handshake, false, true, ws_messages: [Gori::Store::WsOutMessage.text("hi")])
    view.inflight = true
    view.replace_request(handshake.sub("/chat", "/edited"))
    view.apply_ws(Gori::Repeater::WsEngine::Result.new("HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice,
      [] of Gori::Repeater::WsEngine::Message, 1_i64, upgraded: true))
    view.inflight = false
    view.comparer_slot.not_nil!.label.should eq("GET /chat")
  end
end
