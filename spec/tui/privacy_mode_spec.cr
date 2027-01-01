require "../spec_helper"
require "../support/memory_backend"
require "../support/fake_context"

include Gori::Tui

private class PrivacyScreen
  getter mode : PrivacyMode
  getter history = HistoryView.new
  getter backend = MemoryBackend.new(110, 23)

  def initialize(history = true, *, activate = true)
    @mode = PrivacyMode.new(Gori::Verbs.registry, history)
    @mode.toggle if activate
  end

  def add(host = "host-secret.test", method = "GET", status = 201, target = "/path-secret?query-secret#fragment-secret",
          id = 1_i64, size = 456_i64, duration = 123000_i64, type = "application/json; boundary=header-secret")
    @history.rows << Gori::Store::FlowRow.new(id, 1_i64, "https", method, host, 443,
      target, status, 789_i64, Gori::Store::FlowState::Complete, size, duration, type,
      source: Gori::FlowSource::Kind::Proxy, source_ref: "source-secret",
      error: "error-secret", client_tag: "tag-secret")
  end

  def draw(*, failed = false, store = nil)
    @mode.render(Screen.new(@backend), @history, "project-secret", 14, store, failed: failed)
    @backend.size[1].times.map { |y| @backend.cluster_row(y) }.join('\n')
  end

  def press(key : Termisu::Input::Key, mod : Termisu::Input::Modifier = :none, char = nil)
    ev = Termisu::Event::Key.new(key, mod, char)
    @mode.handle_key(ev, PrivacyMode.area(*@backend.size), @history)
  end

  def command(query)
    press(:lower_p, :ctrl)
    query.each_char { |char| press(Termisu::Input::Key.from_char(char), :none, char) }
    press(:enter)
  end
end

private def with_private_fields(fields = Gori::Settings::DEFAULT_PRIVACY_FIELDS, &)
  old_path = Gori::Settings.path_override
  previous = Gori::Settings.privacy_fields
  dir = File.tempname("gori-private")
  Dir.mkdir_p(dir)
  begin
    Gori::Settings.path_override = File.join(dir, "settings.json")
    Gori::Settings.privacy_fields = fields.dup
    yield
  ensure
    Gori::Settings.path_override = old_path
    Gori::Settings.privacy_fields = previous
    FileUtils.rm_rf(dir)
  end
end

describe Gori::Tui::PrivacyMode do
  it "keeps History columns, selection and theme colours at each width" do
    with_private_fields do
      ui = PrivacyScreen.new
      ui.add
      ui.add(method: "POST", status: 404)
      ui.history.move_list(1)
      {40, 68, 80, 96, 114, 162}.each do |width|
        layout = Layout.compute(width, 22)
        focused = width > 96
        normal = MemoryBackend.new(width, 22)
        masked = MemoryBackend.new(width, 22)
        screen = Screen.new(normal)
        screen.fill(Rect.new(0, 0, width, 22), Theme.bg)
        BodyChrome.framed(screen, layout.body, focused) do |inner|
          ui.history.render_list(screen, inner, focused)
        end
        ui.mode.render(Screen.new(masked), ui.history, "project-secret", 0, nil, body_focused: focused)
        header = layout.body.y + 2
        masked.row(header).should eq(normal.row(header))
        masked.row(header + 1).should eq(normal.row(header + 1))
        masked.contains?("secret").should be_false
        selected = header + 3
        masked.bg_grid[selected].should eq(normal.bg_grid[selected])
        {"TIME" => 8, "METHOD" => 8, "PROTO" => 5, "STA" => 3, "SRC" => 5, "TYPE" => 6}.each do |label, span|
          if x = normal.row(header).index(label)
            masked.row(selected)[x, span].should eq(normal.row(selected)[x, span])
            masked.fg_at(x, selected).should eq(normal.fg_at(x, selected))
          end
        end
      end
    end
  end

  it "shows the four metadata columns by default and remembers each independent opt-out" do
    columns = {"time" => "TIME", "protocol" => "PROTO", "source" => "SRC", "type" => "TYPE"}
    columns.each do |key, heading|
      with_private_fields do
        ui = PrivacyScreen.new
        ui.add
        ui.draw.should_not contain("secret")
        header = Layout.compute(*ui.backend.size).body.y + 2
        headings = ui.backend.row(header)
        original = ui.backend.row(header + 2)
        original.should contain("HTTPS")
        original.should contain("PROXY")
        original.should contain("json")
        original.should_not contain("••:••:••")
        ui.mode.configure
        Gori::Settings::PRIVACY_FIELDS.keys.index(key).not_nil!.times { ui.press(:down) }
        ui.draw.should contain("[x] #{Gori::Settings::PRIVACY_FIELDS[key]}")
        ui.press(:space)
        ui.press(:enter)
        ui.draw.should_not contain("SHOW MORE FIELDS?")
        saved = JSON.parse(File.read(Gori::Settings.path))["privacy"]["visible_fields"].as_a.map(&.as_s)
        saved.should eq(Gori::Settings::DEFAULT_PRIVACY_FIELDS - [key])
        resumed = PrivacyScreen.new
        resumed.add
        resumed.draw.should contain("host-01")
        row = resumed.backend.row(header + 2)
        columns.each_value do |label|
          x = headings.index(label).not_nil!
          if label == heading
            row[x, 3].should eq(label == "TIME" ? "••:" : "•••")
          else
            row[x, 3].should eq(original[x, 3])
          end
        end
        resumed.mode.reset
        resumed.draw
        resumed.press(:lower_y)
        resumed.draw
        resumed.backend.row(header + 2).should eq(original)
      end
    end
  end

  it "keeps media parameters and unrecognised subtypes out of the default TYPE column" do
    with_private_fields do
      ui = PrivacyScreen.new
      ui.add(type: "IMAGE/WEBP; secret=value")
      ui.add(type: "application/javascript")
      ui.add(type: "application/secret")
      ui.add(type: "text/event-stream; secret=value")
      frame = ui.draw
      {"webp", "js", "other", "sse", "SSES"}.each { |v| frame.should contain(v) }
      frame.should_not contain("secret")
      frame.should_not contain("Type: ")
    end
  end

  it "never renders ordinary filter text, custom columns or colours derived from hidden values" do
    with_private_fields([] of String) do
      ui = PrivacyScreen.new
      ui.add(method: "POST", status: 503)
      ui.history.set_query("secret cache:hit")
      ui.history.toggle_ttfb_column
      ui.history.set_columns([Gori::Store::DisplayColumn.new(1_i64, 0, "Secret", Gori::MessageSide::Response,
        Gori::ExtractKind::Header, "x-secret", 0, 0, 8)])
      frame = ui.draw
      frame.downcase.should_not contain("secret")
      {"POST", "503", "TTFB", "CACHE", "123ms", "456B", "HTTPS", "PROXY", "json"}.each { |v| frame.should_not contain(v) }
      header = Layout.compute(*ui.backend.size).body.y + 2
      {"TIME", "METHOD", "PROTO", "STA", "SRC", "TYPE"}.each do |label|
        x = ui.backend.row(header).index(label).not_nil!
        ui.backend.fg_at(x, header + 2).should eq(Theme.muted)
      end
      ui.history.rows.clear
      ui.draw.should contain("No rows")
      ui.draw.downcase.should_not contain("secret")
    end
  end

  it "routes only privacy commands from the private palette" do
    with_private_fields do
      ctx = FakeExecContext.new
      palette = PaletteState.new(Gori::Verbs.registry)
      palette.reset(ctx)
      "privacy".each_char { |char| palette.append(char, ctx) }
      ui = PrivacyScreen.new
      ui.press(:lower_p, :ctrl)
      choices = ui.draw
      choices.should contain("PRIVACY ON")
      choices.should contain("Privacy Mode: Toggle")
      choices.should_not contain("Quit gori")
      PrivacyMode::COMMANDS.each do |id|
        palette.results.map(&.id).should contain(id)
        verb = ui.command(id.split('.').last).not_nil!
        verb.id.should eq(id)
        verb.call(ctx)
      end
      ctx.calls.map(&.name).should eq([:toggle_privacy, :configure_privacy, :reset_privacy])
      ui.command("quit").should be_nil
      ui.press(:escape)
      ui.press(:lower_y).should be_nil
      ui.press(:enter).should be_nil
      ui.mode.enabled?.should be_true
    end
  end

  it "clears prior cells and projects only known values, with stable per-session aliases" do
    with_private_fields do
      ui = PrivacyScreen.new
      ui.add
      ui.add("second-secret.test", "secret", 999)
      ui.add
      Screen.new(ui.backend).text(10, 14, "prior-secret", Theme.text)
      ui.history.move_list(1)
      frame = ui.draw
      frame.should_not contain("secret")
      frame.should_not contain("999")
      frame.should_not contain("789")
      {"PRIVACY ON", "GET", "201", "456B", "123ms", "host-02"}.each { |v| frame.should contain(v) }
      frame.scan("host-01").size.should eq(2)
      ui.history.selected.should eq(1)
      ui.press(:down)
      ui.history.selected.should eq(2)
      ui.draw.scan("host-01").size.should eq(2)
      restarted = PrivacyScreen.new
      restarted.add("second-secret.test")
      restarted.draw.should contain("host-01")
    end
  end

  it "hides other tabs, failed frames and small windows without leaking the previous display" do
    with_private_fields do
      ui = PrivacyScreen.new(history: false)
      ui.add
      ui.draw.should contain("This view is hidden")
      ui.draw.should_not contain("GET")
      ui.press(:lower_h, :none, 'h')
      ui.draw.should contain("GET")
      ui.draw(failed: true).should_not contain("GET")
      ui.draw(failed: true).should_not contain("secret")
      small = MemoryBackend.new(32, 7)
      screen = Screen.new(small)
      screen.text(0, 2, "prior-secret", Theme.text)
      ui.mode.render(screen, ui.history, "project-secret", 14, nil)
      small.contains?("secret").should be_false
      small.contains?("PRIVACY ON").should be_true
    end
  end

  it "keeps an entire History window of aliases stable and masks overflow" do
    with_private_fields do
      ui = PrivacyScreen.new
      HistoryView::MAX_ROWS.times { |i| ui.add("secret-#{i}.test") }
      screen = Screen.new(ui.backend)
      # Walk one page at a time without skipping any host.
      step = BodyChrome.frame_inner(Layout.compute(screen.width, screen.height).body).h - 3
      (0...HistoryView::MAX_ROWS).step(step) do |index|
        ui.history.select_row(index)
        ui.mode.render(screen, ui.history, "project-secret", 0, nil)
      end
      ui.history.select_row(HistoryView::MAX_ROWS - 1)
      ui.draw.should contain("host-#{HistoryView::MAX_ROWS}")
      ui.history.rows.clear
      ui.add("new-secret.test")
      ui.add("secret-0.test")
      ui.history.select_row(0)
      frame = ui.draw
      frame.should contain("host-01")
      frame.should_not contain("secret")
    end
  end

  it "refreshes numeric cells when the selected row changes in place" do
    with_private_fields do
      ui = PrivacyScreen.new
      ui.add(status: nil, size: nil, duration: nil)
      ui.draw.should_not contain("456B")
      ui.history.rows.clear
      ui.add
      frame = ui.draw
      frame.should contain("456B")
      frame.should contain("123ms")
      ui.history.rows.clear
      ui.add(status: 204, size: 28_i64, duration: 125_i64)
      updated = ui.draw
      updated.should contain("204")
      updated.should contain("28B")
      updated.should contain("125µs")
      updated.should_not contain("456B")
      updated.should_not contain("123ms")
    end
  end

  it "requires a visible confirmation before leaving, with cancel as the default" do
    with_private_fields do
      ui = PrivacyScreen.new
      ui.mode.toggle
      ui.press(:lower_y)
      ui.draw.should contain("LEAVE PRIVACY MODE?")
      small = MemoryBackend.new(32, 7)
      ui.mode.render(Screen.new(small), ui.history, "project-secret", 0, nil)
      ui.press(:lower_y)
      ui.draw.should contain("LEAVE PRIVACY MODE?")
      ui.press(:enter)
      ui.mode.finished?.should be_false
      ui.mode.toggle
      ui.draw
      ui.press(:escape)
      ui.mode.enabled?.should be_true
      ui.mode.toggle
      ui.draw
      ui.press(:lower_y, :ctrl)
      ui.mode.enabled?.should be_true
      ui.press(:lower_y)
      ui.mode.finished?.should be_true
    end
  end

  it "lets the user prepare or cancel preferences before sharing without activating the mode" do
    with_private_fields do
      mode = PrivacyMode.new(Gori::Verbs.registry, true)
      mode.configure
      mode.enabled?.should be_false
      mode.finished?.should be_false
      history = HistoryView.new
      area = PrivacyMode.area(100, 30)
      mode.handle_key(Termisu::Event::Key.new(:space), area, history)
      mode.handle_key(Termisu::Event::Key.new(:escape), area, history)
      mode.finished?.should be_true
      Gori::Settings.privacy_fields.should eq(Gori::Settings::DEFAULT_PRIVACY_FIELDS)
      mode.configure
      mode.handle_key(Termisu::Event::Key.new(:space), area, history)
      mode.handle_key(Termisu::Event::Key.new(:enter), area, history)
      mode.finished?.should be_true
      Gori::Settings.privacy_fields.should_not contain("method")
    end
  end

  it "compares edits before sharing against saved fields and confirms them again on activation" do
    with_private_fields(%w[method host]) do
      ui = PrivacyScreen.new(activate: false)
      ui.add
      ui.mode.configure
      ui.press(:space) # hide Method
      2.times { ui.press(:down) }
      ui.press(:space) # request Path, keeping the saved Host
      ui.press(:enter)
      prompt = ui.draw
      prompt.should contain("Show Path?")
      prompt.should_not contain("Host")
      ui.press(:lower_n)
      Gori::Settings.privacy_fields.should eq(["host"])
      ui.mode.toggle
      ui.draw.should contain("SHOW SAVED FIELDS?")
      ui.press(:escape)
      frame = ui.draw
      frame.should_not contain("secret")
      frame.should_not contain("GET")
      frame.should contain("host-01")
    end
  end

  it "keeps fields hidden when the preferences cannot be saved" do
    with_private_fields do
      File.write(Gori::Settings.path, "")
      Gori::Settings.path_override = File.join(Gori::Settings.path, "secret", "settings.json")
      ui = PrivacyScreen.new
      ui.add
      ui.mode.configure
      ui.press(:space)
      ui.press(:enter)
      ui.mode.save_failed?.should be_true
      frame = ui.draw
      frame.should contain("Fields not saved")
      frame.should_not contain("GET")
      frame.should_not contain("secret")
    end
  end

  it "applies reductions directly and persists only confirmed additions, with a guarded reset" do
    with_private_fields do
      ui = PrivacyScreen.new
      ui.add
      ui.mode.configure
      ui.draw.should contain("[x] Method")
      ui.press(:space)
      ui.press(:enter)
      ui.draw.should_not contain("GET")
      Gori::Settings.privacy_fields.should_not contain("method")
      ui.mode.configure
      ui.press(:down)
      ui.press(:space)
      ui.press(:enter)
      ui.draw.should contain("SHOW MORE FIELDS?")
      ui.press(:escape)
      ui.draw.should_not contain("secret")
      ui.press(:enter)
      ui.draw
      ui.press(:lower_y)
      ui.draw.should contain("host-secret.test")
      ui.draw.should_not contain("path-secret")
      ui.mode.save_failed?.should be_false
      raw = File.read(Gori::Settings.path)
      raw.should_not contain("secret")
      JSON.parse(raw)["privacy"]["visible_fields"].as_a.map(&.as_s).should contain("host")

      ui.mode.reset
      ui.draw.should contain("RESET PRIVACY FIELDS?")
      ui.press(:lower_y)
      ui.draw.should contain("GET")
      ui.draw.should_not contain("secret")
      Gori::Settings.privacy_fields.should eq(Gori::Settings::DEFAULT_PRIVACY_FIELDS)
      JSON.parse(File.read(Gori::Settings.path))["privacy"]?.should be_nil
    end
  end

  it "asks again on each activation and separates path, query and fragment" do
    {"path" => "path-secret", "query_string" => "query-secret", "project_name" => "project-secret"}.each do |field, shown|
      with_private_fields([field]) do
        ui = PrivacyScreen.new
        ui.add
        ui.draw.should contain("SHOW SAVED FIELDS?")
        ui.press(:escape)
        ui.draw.should_not contain("secret")
        ui = PrivacyScreen.new
        ui.add
        ui.add(target: "https://absolute-secret.test/path-secret?query-secret")
        ui.draw
        ui.press(:lower_y)
        frame = ui.draw
        frame.should contain(shown)
        frame.gsub(shown, "").should_not contain("secret")
        frame.should_not contain("GET")
      end
    end
  end

  it "keeps reductions when additions in the same edit are declined" do
    with_private_fields do
      ui = PrivacyScreen.new
      ui.add
      ui.mode.configure
      ui.press(:space) # hide Method
      ui.press(:down)
      ui.press(:space) # request the actual Host
      ui.press(:enter)
      ui.draw.should contain("SHOW MORE FIELDS?")
      ui.press(:lower_n)
      ui.press(:escape)
      frame = ui.draw
      frame.should_not contain("GET")
      frame.should_not contain("secret")
      frame.should contain("host-01")
      Gori::Settings.privacy_fields.should eq(Gori::Settings::DEFAULT_PRIVACY_FIELDS - ["method"])
    end
  end

  it "never treats a malformed host as permission to show other fields" do
    with_private_fields(%w[host headers]) do
      ui = PrivacyScreen.new
      ui.add("real.example", type: "application/secret")
      ui.add("[::1]")
      {"secret/path", "secret?x=1", "user:secret@site", "secret\r\nh", "secret#part",
       "secret=value", "secret\xff", "secret:443"}.each { |bad| ui.add(bad) }
      ui.draw
      ui.press(:lower_y)
      frame = ui.draw
      frame.should contain("real.example")
      frame.should contain("[::1]")
      frame.should contain("Type: other")
      frame.should_not contain("secret")
    end
  end

  it "masks malformed, overlong and ambiguous request targets even after path and query opt-in" do
    with_private_fields(%w[path query_string]) do
      ui = PrivacyScreen.new
      ui.add(target: "/valid?ok=yes#secret")
      {"//secret", "/\\secret", "/secret\r\n", "/secret?x=1\t", "secret",
       "/secret" + "a" * 8192}.each { |bad| ui.add(target: bad) }
      ui.draw
      ui.press(:lower_y)
      frame = ui.draw
      frame.should contain("/valid?ok=yes")
      frame.should_not contain("secret")
    end
  end

  it "limits headers, bodies and notifications to summaries and never reads a replacement row" do
    with_private_fields(%w[headers body notifications]) do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "host-secret.test", port: 443,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 201,
          head: "HTTP/1.1 201 OK\r\n\r\n".to_slice, body: "body-secret".to_slice, body_size: 11_i64))
        store.stored_response_body_size(id, 2_i64).should be_nil
        ui = PrivacyScreen.new
        ui.add(id: id)
        frame = ui.draw(store: store)
        frame.should contain("application/json")
        frame.should contain("Stored body: 11B")
        frame.should contain("14 unread")
        frame.should_not contain("456B")
        frame.should_not contain("secret")
      end
    end
  end
end
