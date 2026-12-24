require "../spec_helper"
require "../support/overlay_harness"

include Gori::Tui

private RUN = Gori::Decoder::EXEC_PREFIX

# A page can write gori's own marker syntax into a request. Marking anything in the tab makes every
# `§` live, so the page's `§x¦exec:…§` ran its command on the next send.
private def captured_view(body : String, type : String? = nil, & : RepeaterView, String, Gori::Store::FlowDetail, Gori::Store ->)
  marker = File.tempname("gori-captured-cmd")
  path = case type
         when "application/x-www-form-urlencoded" then URI.encode_www_form(marker)
         when "application/json"                  then marker.to_json[1...-1] # a Windows path has backslashes
         else                                          marker
         end
  body = body.gsub("CMD", "touch #{path}")
  wire = "POST /p HTTP/1.1\r\nHost: h.test\r\n#{type.try { |t| "Content-Type: #{t}\r\n" }}Content-Length: #{body.bytesize}\r\n\r\n"
  with_store do |store|
    id = store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: 1_i64, scheme: "http", host: "h.test", port: 80, method: "POST", target: "/p",
      http_version: "HTTP/1.1", head: wire.to_slice, body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
    view = RepeaterView.new
    detail = store.get_flow(id).not_nil!
    view.load(detail)
    view.focus_pane(:request)
    yield view, marker, detail, store
  end
ensure
  File.delete?(marker) if marker
end

private def enter(view : RepeaterView)
  view.handle_chain_pane_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter))
end

# The row as RepeaterController opens it.
private def reopened(store : Gori::Store, id : Int64) : RepeaterView
  rec = store.get_repeater(id).not_nil!
  view = RepeaterView.new
  view.restore(rec.target, String.new(rec.request), rec.http2?, rec.auto_content_length?, evidence: rec.captured?)
  if detail = rec.flow_id.try { |fid| store.get_flow(fid) }
    view.adopt_capture_markers(detail.request_head, detail.request_body)
    view.adopt_capture_baselines(detail)
  end
  view.focus_pane(:request)
  view
end

describe "a command a captured request brings into a template" do
  it "is refused by name once the operator marks something else" do
    captured_view("a=§x¦#{RUN}CMD§") do |view, marker|
      view.goto_request_line(1)
      view.mark_word.should contain("marked position")
      ex = expect_raises(Gori::Fuzz::ChainError) { view.request_bytes }
      ex.message.not_nil!.should contain("#{RUN}touch")
      ex.message.not_nil!.should contain("may be the capture's own")
      view.captured_command_refusal.should_not be_nil # Send to Fuzzer asks this one
      view.toggle_auto_content_length                 # ^L renders the chains too
      File.exists?(marker).should be_false
    end
  end

  it "runs after the operator saves that chain in the chain editor" do
    captured_view("a=§x¦#{RUN}CMD§") do |view, marker|
      view.goto_request_line(1)
      view.mark_word
      text = view.request_text
      at = text.index!("§x¦") + 1
      view.read_edit_buffer.not_nil![0].place_at_offset(at)
      view.focus_chain_pane.should be_nil
      enter(view)
      view.request_text.should eq(text)
      view.captured_command_refusal.should be_nil
      view.request_bytes
      File.exists?(marker).should be_true
    end
  end

  it "stays data when Insert marker closes a region over it" do
    captured_view("a=x¦#{RUN}CMD&b=1") do |view, marker|
      area = view.read_edit_buffer.not_nil![0]
      from = area.text.index!("x¦")
      area.place_at_offset(from)
      view.insert_marker.should contain("marker opened")
      area.place_at_offset(area.text.index!("&b=1"))
      view.insert_marker.should contain("marked point")
      String.new(view.request_bytes).should contain("a=x¦#{RUN}touch")
      File.exists?(marker).should be_false
    end
  end

  it "leaves a captured § that runs nothing usable, and the operator's own command alone" do
    captured_view("a=§x¦base64-encode§&b=2") do |view, _|
      view.goto_request_line(1)
      view.mark_word
      String.new(view.request_bytes).should contain("a=eA==")
    end
    captured_view("a=1&b=2") do |view, marker|
      view.goto_request_line(1)
      view.mark_word
      view.focus_chain_pane.should be_nil
      "#{RUN}touch #{marker}".each_char { |c| view.handle_chain_pane_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      view.commit_chain_pane
      view.captured_command_refusal.should be_nil
    end
  end

  # The captured bytes hold no `§` here; converting the body writes one into the tab.
  {
    "form"  => {"application/x-www-form-urlencoded", "a=#{URI.encode_www_form("§x¦#{RUN}CMD§")}&b=word"},
    "JSON"  => {"application/json", %({"a":"\\u00a7x\\u00a6#{RUN}CMD\\u00a7","b":"word"})},
    "split" => {"application/json", %({"\\u00a7x\\u00a6#{RUN}CMD #":{"\\u00a7":"1"},"b":"word"})},
    "XML"   => {"application/xml", "<r><a>&#167;x&#xA6;#{RUN}CMD&#167;</a><b>word</b></r>"},
  }.each do |name, (type, body)|
    it "is refused when a #{name} body spelled it with escapes and the operator converted it" do
      captured_view(body, type) do |view, marker|
        to = name == "form" ? Gori::Repeater::Transform::Encoding::Json : Gori::Repeater::Transform::Encoding::Multipart
        view.transform_request(body_as: to).should contain("converted")
        view.request_text.should contain("§x¦#{RUN}touch")
        area = view.read_edit_buffer.not_nil![0]
        area.place_at_offset(area.text.index!("word") + 1)
        view.mark_word.should contain("marked position")
        expect_raises(Gori::Fuzz::ChainError) { view.request_bytes }

        File.exists?(marker).should be_false
      end
    end
  end

  it "is refused in a reopened tab, and once its flow is deleted, whatever else the page wrote" do
    # Escapes of escapes: a conversion turns each into the escape itself, so counting those told nothing.
    {"", "&c=%25C2%25A7%25C2%25A6%25C2%25A7"}.each do |decoy|
      captured_view("a=#{URI.encode_www_form("§x¦#{RUN}CMD§")}&b=word#{decoy}", "application/x-www-form-urlencoded") do |view, marker, detail, store|
        view.transform_request(body_as: Gori::Repeater::Transform::Encoding::Json).should contain("converted")
        id = store.insert_repeater(view.target, view.request_text.to_slice, false, true, detail.row.id, 0)
        expect_raises(Gori::Fuzz::ChainError, "may be the capture's own") { reopened(store, id).request_bytes }

        store.delete_flow(detail.row.id)
        again = reopened(store, id)
        again.literal_markers?.should be_true
        String.new(again.request_bytes).should contain("§x¦#{RUN}touch")
        area = again.read_edit_buffer.not_nil![0]
        area.place_at_offset(area.text.index!("word") + 1)
        again.mark_word.should contain("marked position")
        expect_raises(Gori::Fuzz::ChainError, "may be the capture's own") { again.request_bytes }
        File.exists?(marker).should be_false
      end
    end
  end

  # The capture's escape is gone because the operator typed over it, not because gori decoded it.
  it "leaves what the operator typed live in a reopened tab when they removed an escape" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      Gori::Settings.env_vars = [{"PASS", "s3cret"}]
      captured_view("note=%C2%A7+5&pass=P%24w0rd&id=1", "application/x-www-form-urlencoded") do |view, _, detail, store|
        typed = view.request_text.sub("note=%C2%A7+5&pass=P%24w0rd&id=1", "note=x&pass=$ENV.PASS&id=§1¦#{RUN}cat§")
        again = reopened(store, store.insert_repeater(view.target, typed.to_slice, false, true, detail.row.id, 0))
        String.new(again.request_bytes).should end_with("note=x&pass=s3cret&id=1")
      end
    end
  ensure
    Gori::Settings.env_vars = [] of {String, String}
  end

  it "goes back to captured data when the marking is undone" do
    captured_view("a=§x§") do |view, _|
      sent = view.request_bytes
      view.goto_request_line(1)
      view.mark_word.should contain("^Z undoes")
      view.markers_active?.should be_true
      view.edit_undo
      view.markers_active?.should be_false
      view.request_bytes.should eq(sent)
      # A redo places the operator's markers again, so they are markers again.
      view.edit_undo(redo: true)
      view.markers_active?.should be_true
      view.edit_undo
      view.markers_active?.should be_false
      view.request_bytes.should eq(sent)
    end
  end
end

describe "a command a pasted curl line brings into a Repeater tab" do
  enter = Termisu::Input::Key::Enter

  it "is named, and opens on a second ↵ over the same text" do
    ov = CurlPasteOverlay.new(:repeater)
    h = OverlayHarness.new(ov)
    ov.paste_text("curl https://acme.test/ -d 'a=§x¦base64-encode > #{RUN}touch /tmp/x§'")
    h.press(enter).should eq(:open)
    ov.preview[0].should contain("#{RUN}touch /tmp/x")
    h.type(" ") # an edit asks again
    h.press(enter).should eq(:open)
    h.commits.should eq(0)
    h.press(enter).should eq(:closed)
    h.commits.should eq(1)
  end

  it "asks nothing for a marker that runs no command, nor for History" do
    text = "curl https://acme.test/ -d 'a=§x¦%s§'"
    {CurlPasteOverlay.new(:repeater) => text % "base64-encode", CurlPasteOverlay.new(:history) => text % "#{RUN}id"}.each do |ov, t|
      h = OverlayHarness.new(ov)
      ov.paste_text(t)
      h.press(enter).should eq(:closed)
    end
  end

  it "is named by `gori run repeater create` and `update` on stderr" do
    note = Gori::CLI::Run.marker_command_note("GET / HTTP/1.1\r\nX: §a¦#{RUN}id\e[2J§\r\n\r\n").not_nil!
    note.should contain("#{RUN}id")
    note.should_not contain('\e')
    Gori::CLI::Run.marker_command_note("GET / HTTP/1.1\r\nX: §a¦base64-encode§\r\n\r\n").should be_nil
  end
end
