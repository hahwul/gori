require "../spec_helper"
require "../support/tui_probes"
require "../support/tui_contract"
require "../support/memory_backend"
require "../support/overlay_harness"

private def rows(picker : Gori::Tui::EncodePicker, w = 80, h = 24) : Array(String)
  backend = MemoryBackend.new(w, h)
  picker.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, w, h))
  (0...h).map { |y| backend.row(y) }
end

private def pick(text : String, label : String) : String
  picker = Gori::Tui::EncodePicker.new(text)
  picker.set_selected(Gori::Tui::EncodePicker::ENCODINGS.index { |e| e.label == label } || fail "no #{label} row")
  picker.result
end

describe Gori::Tui::EncodePicker do
  it "shows the selection and what each row would write" do
    drawn = rows(Gori::Tui::EncodePicker.new("' OR 1=1--")).join('\n')
    drawn.should contain("ENCODE SELECTION")
    drawn.should contain("' OR 1=1--")
    drawn.should match(/URL +%27%20OR%201%3D1--/)
    drawn.should match(/URL \(all\) +%27%20%4F%52%20%31/)
    drawn.should match(/Base64 +JyBPUiAxPTEtLQ==/)
    drawn.should match(/HTML +&#39; OR 1=1--/)
    drawn.should match(/URL decode +' OR 1=1--/)
  end

  it "encodes bytes, not characters: a selection that is not UTF-8 is not repaired" do
    pick("a\xFFb", "URL").should eq("a%FFb")
    pick("\xFF", "URL (all)").should eq("%FF")
    pick("\xFF", "Base64").should eq("/w==")
    pick("<\xFF>", "HTML").to_slice.should eq("&lt;\xFF&gt;".to_slice)
    pick("%FF%00", "URL decode").to_slice.should eq(Bytes[0xFF, 0x00])
  end

  it "encodes the whole of a long selection, whose rows show only its start" do
    long = "a b" * 1000
    pick(long, "URL").should eq("a%20b" * 1000)
    rows(Gori::Tui::EncodePicker.new(long)).join('\n').should match(/URL +a%20ba%20b.*…/)
  end

  it "keeps a line break or a control byte in the selection off the terminal" do
    Gori::Tui::EncodePicker.one_line("a\r\nb\nc\e[31m").should eq("a⏎b⏎c·[31m")
  end

  it "scrolls its rows in a short window and refuses one with no room" do
    picker = Gori::Tui::EncodePicker.new("x")
    picker.set_selected(4)
    rows(picker, 60, 7).join('\n').should contain("URL decode")
    rows(picker, 60, 4).join('\n').should contain("larger window")
  end
end

describe Gori::Tui::SelectionEdit do
  head = "POST / HTTP/1.1\r\nHost: a\r\n\r\n"
  # A blank tab's request is a template: its `§…§` are live.
  repeater = ->(text : String) do
    view = Gori::Tui::RepeaterView.new
    view.load_blank
    view.focus_pane(:request)
    view.replace_edit_buffer(text)
    view
  end
  fuzzer = ->(text : String) do
    view = Gori::Tui::FuzzerView.new
    view.load_blank
    view.focus_pane(:template)
    view.read_edit_buffer.not_nil![0].set_text(text)
    view
  end
  select_in = ->(view : Gori::Tui::RepeaterView | Gori::Tui::FuzzerView, y0 : Int32, x0 : Int32, y1 : Int32, x1 : Int32) do
    area, read = view.read_edit_buffer.not_nil!
    area.select_span(y0, x0, y1, x1)
    read.adopt_editor_selection(area)
    view.selection_edit.not_nil!
  end
  wire = ->(view : Gori::Tui::RepeaterView | Gori::Tui::FuzzerView) { view.read_edit_buffer.not_nil![0].wire_text }

  it "replaces a READ selection as one undo step and leaves the result selected" do
    view = repeater.call("GET /?q=a b HTTP/1.1\r\nHost: a\r\n\r\n")
    edit = select_in.call(view, 0, 8, 0, 11)
    edit.text.should eq("a b")
    edit.replace("a%20b").should eq("replaced 3 chars with 5")
    wire.call(view).should eq("GET /?q=a%20b HTTP/1.1\r\nHost: a\r\n\r\n")
    view.selection_edit.not_nil!.text.should eq("a%20b") # ready to encode again
    view.edit_undo
    wire.call(view).should eq("GET /?q=a b HTTP/1.1\r\nHost: a\r\n\r\n")
  end

  it "replaces an INSERT selection" do
    view = repeater.call("GET /?q=a b HTTP/1.1\r\nHost: a\r\n\r\n")
    view.enter_request_insert!
    view.read_edit_buffer.not_nil![0].select_span(0, 8, 0, 11)
    view.selection_edit.not_nil!.replace("YSBi").should eq("replaced 3 chars with 4")
    wire.call(view).should start_with("GET /?q=YSBi HTTP/1.1")
  end

  it "reads the line endings a selection covers, and keeps them" do
    [repeater, fuzzer].each do |pane|
      view = pane.call("#{head}a&\r\nb\nc\r\n")
      edit = select_in.call(view, 3, 0, 5, 1)
      edit.text.should eq("a&\r\nb\nc")
      edit.replace(pick(edit.text.not_nil!, "HTML"))
      wire.call(view).should end_with("\r\n\r\na&amp;\r\nb\nc\r\n")
    end
  end

  it "reads a head line typed by hand with the CRLF it is sent with" do
    view = repeater.call("GET / HTTP/1.1\nHost: a\n\nx\ny")
    select_in.call(view, 0, 11, 1, 4).text.should eq("1.1\r\nHost")
    select_in.call(view, 3, 0, 4, 1).text.should eq("x\ny")
  end

  it "writes a decoded CRLF, control byte or non-UTF-8 byte as it is, and keeps Content-Length" do
    view = repeater.call("POST / HTTP/1.1\r\nContent-Length: 14\r\n\r\nx%0D%0Ay%00%FF")
    edit = select_in.call(view, 3, 0, 3, 14)
    edit.replace(pick(edit.text.not_nil!, "URL decode"))
    String.new(view.request_bytes).to_slice.should eq("POST / HTTP/1.1\r\nContent-Length: 6\r\n\r\nx\r\ny\0\xFF".to_slice)
  end

  it "says so when the result is the same text, and edits nothing" do
    view = repeater.call("#{head}ab")
    before = view.read_edit_buffer.not_nil![0].edits
    select_in.call(view, 3, 0, 3, 2).replace("ab").should eq(Gori::Tui::SelectionEdit::SAME_TEXT)
    view.read_edit_buffer.not_nil![0].edits.should eq(before)
  end

  it "takes an escaped § for the character it sends, and escapes one it writes" do
    [repeater, fuzzer].each do |pane|
      view = pane.call("GET /?q=§a§§b§&r=c§§ HTTP/1.1\r\nHost: a\r\n\r\n")
      edit = select_in.call(view, 0, 9, 0, 13) # the whole value
      edit.text.should eq("a§b")
      edit.replace("a%C2%A7b")
      wire.call(view).should start_with("GET /?q=§a%C2%A7b§&r=c§§ HTTP/1.1")
      view.selection_edit.not_nil!.replace("a§b")
      wire.call(view).should start_with("GET /?q=§a§§b§&r=c§§ HTTP/1.1")
    end
  end

  it "refuses a selection that takes a marker's own syntax" do
    text = "GET /?q=§a b§&r=§c¦url-encode§ HTTP/1.1\r\nHost: a\r\n\r\n"
    view = repeater.call(text)
    select_in.call(view, 0, 8, 0, 13).text.should be_nil  # the whole marker
    select_in.call(view, 0, 6, 0, 10).text.should be_nil  # across its opener
    select_in.call(view, 0, 19, 0, 24).text.should be_nil # its chain
    select_in.call(view, 0, 9, 0, 12).text.should eq("a b")
    select_in.call(view, 0, 17, 0, 18).text.should eq("c")
  end

  it "leaves a capture's own § alone: there it is a byte, not a marker" do
    view = Gori::Tui::RepeaterView.new
    view.restore("https://a.test", "GET /?q=§a§ HTTP/1.1\nHost: a.test\n\n", false, false, evidence: true)
    view.focus_pane(:request)
    select_in.call(view, 0, 8, 0, 11).text.should eq("§a§")
  end
end

describe "Insert marker over a selection" do
  request = "GET /?id=5001&x=1 HTTP/1.1\nHost: a.test\n\n"

  it "wraps it in the Repeater, in READ and in INSERT, as one undo step" do
    [false, true].each do |insert|
      view = Gori::Tui::RepeaterView.new
      view.restore("https://a.test", request, false, false)
      view.focus_pane(:request)
      area, read = view.read_edit_buffer.not_nil!
      view.enter_request_insert! if insert
      area.select_span(0, 9, 0, 13)
      read.adopt_editor_selection(area) unless insert
      view.insert_marker.should eq("marked selection — 1 position")
      view.edit_buffer_text.should start_with("GET /?id=§5001§&x=1 HTTP/1.1")
      area.undo
      view.edit_buffer_text.should start_with("GET /?id=5001&x=1 HTTP/1.1")
    end
  end

  it "wraps it in the Fuzzer, and refuses one that touches a marker without editing" do
    view = Gori::Tui::FuzzerView.new
    view.load_blank
    view.focus_pane(:template)
    area, read = view.read_edit_buffer.not_nil!
    area.set_text(request)
    area.select_span(0, 6, 0, 17) # across `=` and `&`, which Mark word never picks
    read.adopt_editor_selection(area)
    view.insert_marker.should eq("marked selection — 1 position")
    area.text.should start_with("GET /?§id=5001&x=1§ HTTP/1.1")
    area.select_span(0, 5, 0, 9)
    read.adopt_editor_selection(area)
    view.insert_marker.should contain("touches a § marker")
    area.text.should start_with("GET /?§id=5001&x=1§ HTTP/1.1")
  end

  it "still drops one § with nothing selected" do
    view = Gori::Tui::RepeaterView.new
    view.restore("https://a.test", request, false, false)
    view.focus_pane(:request)
    view.insert_marker.should contain("marker opened")
    view.edit_buffer_text.count('§').should eq(1)
  end

  it "wraps an escaped § without doubling it again" do
    view = Gori::Tui::FuzzerView.new
    view.load_blank
    view.focus_pane(:template)
    area, read = view.read_edit_buffer.not_nil!
    area.set_text("GET /?q=a§§b HTTP/1.1\nHost: a\n\n")
    area.select_span(0, 8, 0, 12)
    read.adopt_editor_selection(area)
    view.insert_marker.should eq("marked selection — 1 position")
    Gori::Fuzz::Template.parse(area.text).default_payloads.should eq(["a§b"])
  end

  it "closes the region an earlier press opened, at the end of the selection" do
    view = Gori::Tui::FuzzerView.new
    view.load_blank
    view.focus_pane(:template)
    area, read = view.read_edit_buffer.not_nil!
    area.set_text("GET /?id=§5001 HTTP/1.1\nHost: a\n\n")
    area.select_span(0, 10, 0, 14)
    read.adopt_editor_selection(area)
    view.insert_marker.should eq("marked point — 1 position")
    area.text.should start_with("GET /?id=§5001§ HTTP/1.1")
  end

  it "names a capture's lone § instead of blaming the selection" do
    view = Gori::Tui::RepeaterView.new
    view.restore("https://a.test", "GET /?p=5§&id=1 HTTP/1.1\nHost: a\n\n", false, false, evidence: true)
    view.focus_pane(:request)
    area, read = view.read_edit_buffer.not_nil!
    area.select_span(0, 14, 0, 15)
    read.adopt_editor_selection(area)
    view.insert_marker.should contain("a lone §")
    area.text.should start_with("GET /?p=5§&id=1 HTTP/1.1")
  end
end
