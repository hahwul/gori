require "../spec_helper"

# Column padding in the `gori run` listings, measured in TERMINAL CELLS.
#
# `String#ljust` counts CODEPOINTS, so every listing that padded an operator-typed name with
# it under-padded a CJK or emoji cell by one column per wide character and stepped every
# column right of it out of line — on exactly the rows a Korean or Japanese engagement reads
# all day. The TUI's own History list has never had the defect (it draws through
# `Screen.display_width`), so this was a surface divergence rather than a missing feature:
# `spec/cli/settings_import_spec.cr` pins the same property for `gori settings import`, which
# is where the measure was first corrected.
#
# The examples below assert the DRAWN column of the field after the padded one, never the
# character index — a character index is equal in both rows even when the bug is present.
private def cells(s : String) : Int32
  Gori::Tui::Screen.display_width(s)
end

# The drawn column `needle` starts at in `row`.
private def column_of(row : String, needle : String) : Int32
  idx = row.index(needle)
  idx.should_not be_nil
  cells(row[0, idx.not_nil!])
end

describe "CLI::Output.pad" do
  it "pads to a TERMINAL-CELL width, not a codepoint count" do
    Gori::CLI::Output.cell_width("한글").should eq(4)
    Gori::CLI::Output.pad("한글", 6).should eq("한글  ")
    Gori::CLI::Output.pad("abcd", 6).should eq("abcd  ")
  end

  it "never pads past the column when the value already fills it" do
    Gori::CLI::Output.pad("한글 호스트", 4).should eq("한글 호스트")
  end
end

describe "CLI::Output.pad_cell" do
  it "keeps the one-space separator for a value already AT the column width" do
    # The existing guarantee: an `OPTIONS` in a 7-column method cell still gets its gap.
    Gori::CLI::Output.pad_cell("OPTIONS", 7).should eq("OPTIONS ")
  end

  it "measures the value in cells, so a wide one is not padded as if it were narrow" do
    # "주문" is 2 codepoints and 4 cells: the codepoint measure saw 2 < 4 and padded to a
    # 6-cell run inside a 4-cell column.
    cells(Gori::CLI::Output.pad_cell("주문", 4)).should eq(5)
  end
end

describe "gori run views — the name column" do
  it "lines the query column up when a view name carries wide characters" do
    wide = Gori::SavedViews::View.new("1", "한글 호스트", "host:a", "project")
    plain = Gori::SavedViews::View.new("2", "webdav", "host:b", "project")
    w = Gori::CLI::Run.view_name_width([wide, plain])
    w.should eq(11) # 한글(4) + space + 호스트(6)
    column_of(Gori::CLI::Run.view_row(wide, nil, w), "host:a")
      .should eq(column_of(Gori::CLI::Run.view_row(plain, nil, w), "host:b"))
  end
end

describe "gori run session — the slot column" do
  it "lines the summary up when a slot name carries wide characters" do
    wide = Gori::SessionSlot.new("관리자", set_headers: [{"X-A", "1"}])
    plain = Gori::SessionSlot.new("admin", set_headers: [{"X-A", "1"}])
    column_of(Gori::CLI::Run.session_slot_row(wide, false), "sets")
      .should eq(column_of(Gori::CLI::Run.session_slot_row(plain, false), "sets"))
  end
end

describe "gori run colormarker — the colour column" do
  it "measures a custom colour name in cells" do
    rules = [color_rule(color: "형광"), color_rule(color: "red")]
    Gori::CLI::Run.colormarker_color_width(rules).should eq(6)
  end

  it "lines the condition up when a custom colour name carries wide characters" do
    wide = color_rule(color: "형광", filter: "host:a")
    plain = color_rule(color: "red", filter: "host:b")
    w = Gori::CLI::Run.colormarker_color_width([wide, plain])
    column_of(Gori::CLI::Run.colormarker_rule_row(wide, w), "host:a")
      .should eq(column_of(Gori::CLI::Run.colormarker_rule_row(plain, w), "host:b"))
  end
end

private def color_rule(color : String, filter : String = "host:x") : Gori::Store::ColorRule
  Gori::Store::ColorRule.new(1_i64, true, filter, color)
end

# The compact size / latency cells, against the ONE rounding convention this repo states.
#
# `Tui::Fmt` documents it for the History column — "the unit is picked from the ROUNDED
# magnitude so a value just under a boundary rolls up to the next unit instead of the
# misleading '1024KB'" — and the CLI's copies picked theirs from the RAW quotient, so the
# headless listing of the same flow printed a quantity outside its own unit: 1,048,570 bytes
# as `1024.0kB` where the TUI says `1.0MB`, and 999,960 µs as `1000.0ms` against `1.0s`.
# `human_us` also stopped at seconds, so a 3.5-hour long poll read `12600.0s` in
# `gori run history` and `3.5h` one surface over.
describe "CLI::Output.human_size" do
  it "rolls up rather than naming a quantity outside its own unit" do
    Gori::CLI::Output.human_size(1_048_570_i64).should eq("1.0MB")
    Gori::CLI::Output.human_size(1_073_741_300_i64).should eq("1.0GB")
    # The two share the RULE, not the spelling: `Fmt` writes a whole number at and above 10,
    # so a size in the last half-cell of a unit is `1023.5kB` here and `1.0MB` there. This is
    # one input where they land on the same string, not a promise that they always do.
    Gori::CLI::Output.human_size(1_048_570_i64).should eq(Gori::Tui::Fmt.size(1_048_570_i64))
  end

  it "leaves everything below the boundary exactly as it was" do
    Gori::CLI::Output.human_size(0_i64).should eq("0B")
    Gori::CLI::Output.human_size(1023_i64).should eq("1023B")
    Gori::CLI::Output.human_size(1536_i64).should eq("1.5kB")
    Gori::CLI::Output.human_size(1_048_576_i64).should eq("1.0MB")
  end
end

describe "CLI::Output.human_us" do
  it "rolls up rather than naming a quantity outside its own unit" do
    Gori::CLI::Output.human_us(999_960_i64).should eq("1.0s")
  end

  it "carries the minute and hour tiers the History column has" do
    # A 3.5-hour long poll is a real captured row (scripts/seed_demo.cr's Act five).
    Gori::CLI::Output.human_us(12_600_000_000_i64).should eq("3.5h")
    Gori::CLI::Output.human_us(214_000_000_i64).should eq("3.6m")
    Gori::CLI::Output.human_us(90_000_000_i64).should eq("1.5m")
  end

  it "leaves everything below the boundary exactly as it was" do
    Gori::CLI::Output.human_us(999_i64).should eq("999µs")
    Gori::CLI::Output.human_us(43_000_i64).should eq("43.0ms")
    Gori::CLI::Output.human_us(1_200_000_i64).should eq("1.2s")
  end
end

describe Gori::CLI::Output do
  describe ".notes_array_json" do
    it "escapes the repeated project identifier once without changing array rows" do
      id = "db:한글\t\"\\\n" + "x" * 64
      [15, 16, 128].each do |n|
        entries = Array.new(n) { |i| Gori::Notes::NoteEntry.new(i + 1_i64, "# Day #{i}\n🗓") }
        doc = Gori::Notes::Doc.new(1, entries, n + 1_i64)
        [true, false].each do |full|
          array = Gori::CLI::Output.notes_array_json(doc, full, id)
          rows = entries.map_with_index { |row, i| Gori::CLI::Output.note_object_json(i, row, i == 1, full, id) }
          array.should eq("[#{rows.join(',')}]")
          meta = Gori::CLI::Output.notes_metadata_json(doc, full, id, "r")
          JSON.parse(meta)["notes"].as_a.map(&.["project_id"].as_s).should eq(Array.new(n, id))
        end
      end
    end

    it "keeps both copies of a large standalone title with and without line breaks" do
      first = "한글🎯"*1024
      ["", "\nbody", "\rbody", "\r\nbody"].each do |tail|
        entry = Gori::Notes::NoteEntry.new(9_i64, first + tail)
        row = JSON.parse(Gori::CLI::Output.note_object_json(0, entry, true, true, "pid"))
        row["title"].should eq(first)
        row["text"].should eq(entry.text)
      end
    end

    it "reserves space for large bodies only when exporting them" do
      text = "# Weekly plan\n" + "x" * (64 * 1024)
      notes = Array.new(8) { |i| Gori::Notes::NoteEntry.new(i.to_i64 + 1, text) }
      doc = Gori::Notes::Doc.new(0, notes, 9_i64)
      body_bytes = text.bytesize * notes.size

      GC.collect
      before = GC.stats.total_bytes
      summary = Gori::CLI::Output.notes_array_json(doc, with_text: false)
      (GC.stats.total_bytes - before).should be < body_bytes // 2
      JSON.parse(summary)[0]["text"]?.should be_nil

      # Growing by doubling used to allocate nearly four times the body size.
      before = GC.stats.total_bytes
      full = Gori::CLI::Output.notes_array_json(doc, with_text: true)
      (GC.stats.total_bytes - before).should be < body_bytes * 3
      JSON.parse(full).as_a.map(&.["text"].as_s).should eq(notes.map(&.text))

      # The metadata envelope must not build a second copy of the whole array.
      before = GC.stats.total_bytes
      wrapped = Gori::CLI::Output.notes_metadata_json(doc, true, "p", "rev")
      (GC.stats.total_bytes - before).should be < body_bytes * 3
      rows = Gori::CLI::Output.notes_array_json(doc, with_text: true, project_id: "p")
      wrapped.should eq(%({"project_id":"p","revision":"rev","notes":#{rows}}))
    end

    it "grows past the estimate when JSON escaping expands the body" do
      text = "계획\n" + "\u{0}\"\\\t" * 1024
      doc = Gori::Notes::Doc.new(0, [Gori::Notes::NoteEntry.new(1_i64, text)], 2_i64)
      full = Gori::CLI::Output.notes_array_json(doc, with_text: true)
      JSON.parse(full)[0]["text"].as_s.should eq(text)
    end

    it "preserves valid UTF-8 and scrubs malformed bytes even after a NUL" do
      prefix = "Title\n" + "a" * 57 # A four-byte character crosses the 64-byte boundary.
      bodies = ["", prefix + "🌻한글\u{0}e\u{301}\r\n", prefix + "🌻한글\u{0}\xffend", prefix + "\xf0\x9f\x8c"]
      notes = bodies.map_with_index { |body, i| Gori::Notes::NoteEntry.new(i.to_i64 + 1, body) }
      doc = Gori::Notes::Doc.new(0, notes, 5_i64)
      full = Gori::CLI::Output.notes_array_json(doc, with_text: true)
      full.valid_encoding?.should be_true
      rows = JSON.parse(full).as_a
      bodies.each_with_index do |body, i|
        rows[i]["text"].as_s.should eq(body.scrub)
        rows[i]["bytes"].as_i.should eq(body.bytesize)
      end
    end
  end

  describe ".write_value" do
    it "does not add a line feed to a piped string value" do
      output = IO::Memory.new
      Gori::CLI::Output.write_value(output, "decoded text", false)
      output.to_slice.should eq("decoded text".to_slice)
    end

    it "keeps a terminal line break for string values" do
      output = IO::Memory.new
      Gori::CLI::Output.write_value(output, "decoded text", true)
      output.to_s.should eq("decoded text\n")
    end

    it "does not add a line feed to piped raw bytes" do
      bytes = Bytes[0x00_u8, 0xff_u8, 0x41_u8]
      output = IO::Memory.new
      Gori::CLI::Output.write_value(output, bytes, false)
      output.to_slice.should eq(bytes)
    end

    it "adds a terminal line break after raw bytes only when needed" do
      bytes = Bytes[0x41_u8]
      output = IO::Memory.new
      Gori::CLI::Output.write_value(output, bytes, true)
      output.to_slice.should eq(Bytes[0x41_u8, 0x0a_u8])

      terminated = Bytes[0x41_u8, 0x0a_u8]
      output = IO::Memory.new
      Gori::CLI::Output.write_value(output, terminated, true)
      output.to_slice.should eq(terminated)
    end
  end
end

# `--format json` is for scripts, and a JSON string carries NBSP / ZWSP / bidi controls
# safely — so these fields hold the captured value, not `term_safe`'s terminal badges. Only
# invalid UTF-8 is scrubbed, the one thing that would break the whole document.
describe "CLI::Output JSON emitters — no display projection" do
  it "keeps hidden Unicode in History `columns` keys and values" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    columns = [{"a\u{a0}b", "/a\u{a0}b/\u{200b}"}, {"dup", "\u{202e}x"}, {"dup", "y\ez"}]
    json = JSON.parse(Gori::CLI::Output.flow_row_json(row, columns: columns))
    json["columns"]["a\u{a0}b"].as_s.should eq("/a\u{a0}b/\u{200b}")
    json["columns"]["dup"].as_a.map(&.as_s).should eq(["\u{202e}x", "y\ez"])
  end

  it "still scrubs invalid UTF-8 in a History column so the document parses" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    bad = String.new(Bytes[0x68, 0xff, 0x69])
    doc = Gori::CLI::Output.flow_row_json(row, columns: [{bad, bad}])
    doc.valid_encoding?.should be_true
    JSON.parse(doc)["columns"]["h\u{fffd}i"].as_s.should eq("h\u{fffd}i")
  end

  it "keeps hidden Unicode in a flow's advisory lines" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete,
      advisory: "rule\u{a0}x skipped\tbody")
    json = JSON.parse(Gori::CLI::Output.flow_row_json(row))
    json["advisory"].as_a.map(&.as_s).should eq(["rule\u{a0}x skipped\tbody"])
  end

  it "keeps hidden Unicode in sitemap host, label, path and tag" do
    hosts = Gori::Sitemap.build([{"a\u{a0}.test", "GET", "/a\u{a0}b/\u{200b}"}])
    Gori::Sitemap.stamp_tags!(hosts, { {"a\u{a0}.test", "/a\u{a0}b"} => "memo\u{202e}" })
    hosts.each { |h| h.endpoints = Gori::Sitemap.endpoint_count(h) }
    doc = Gori::CLI::Output.sitemap_json(hosts)
    doc.should_not contain("⟨")
    host = JSON.parse(doc).as_a[0]
    host["host"].as_s.should eq("a\u{a0}.test")
    node = host["children"].as_a[0]
    node["label"].as_s.should eq("a\u{a0}b")
    node["path"].as_s.should eq("/a\u{a0}b")
    node["tag"].as_s.should eq("memo\u{202e}")
    node["children"].as_a[0]["path"].as_s.should eq("/a\u{a0}b/\u{200b}")
  end

  it "still scrubs invalid UTF-8 in the sitemap JSON" do
    bad = String.new(Bytes[0x2f, 0x78, 0xff])
    doc = Gori::CLI::Output.sitemap_json(Gori::Sitemap.build([{"h", "GET", bad}]))
    doc.valid_encoding?.should be_true
    JSON.parse(doc)
  end
end

# `JSON::Builder` escapes the ASCII controls only, so the 8-bit ones reached a terminal raw.
describe "Gori::CLI::Output.json_safe" do
  it "spells C1 controls as escapes that parse back to the same value" do
    value = {"k\u{9b}" => "a\u{7f}b\u{80}\u{9b}31m\u{9d}0;x\u{9c}\u{9f}\u{a0}é한\e"}
    doc = Gori::CLI::Output.json_safe(value.to_json)
    doc.should eq(%q({"k\u009b":"a\u007fb\u0080\u009b31m\u009d0;x\u009c\u009f) + "\u{a0}é한" + %q(\u001b"}))
    Hash(String, String).from_json(doc).should eq(value)
  end

  it "returns the same String when there is nothing to escape" do
    doc = {"a" => "\u{a0}é한©\u{202e}"}.to_json
    Gori::CLI::Output.json_safe(doc).should be(doc)
  end

  it "covers a flow row and a streamed fuzz array" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h\u{9b}2J", port: 443,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    doc = Gori::CLI::Output.flow_row_json(row)
    doc.should_not contain('\u{9b}')
    JSON.parse(doc)["host"].as_s.should eq("h\u{9b}2J")
  end
end

# A crawled href is page-authored; Discover's encoder leaves C1 controls and bidi overrides alone.
describe "Gori::CLI::Output.discover_row_text" do
  it "scrubs terminal controls out of a crawled URL" do
    f = Gori::Discover::Finding.new("http://d.test/a\u202Egpj.exe\u009B2J", "GET", 200, 4_i64, "text/html",
      Gori::Discover::Source::Crawled, 1, 0.95, nil)
    line = Gori::CLI::Output.discover_row_text(f)
    line.should_not contain('‮')
    line.should_not contain('\u009B')
    line.should contain("http://d.test/a")
  end
end

describe "Gori::CLI::Output.term_line" do
  it "folds control runs and badges the bidi controls one_line leaves alone" do
    line = Gori::CLI::Output.term_line("a\r\n\e[2Jb\u202Ec")
    line.should_not contain('\e')
    line.should_not contain('\n')
    line.should_not contain('‮')
  end
end

# Named extractors (#1592) on a `gori run fuzz` row: the old `--extract` value keeps its bare
# `⟦…⟧`, each named one prints `LABEL=⟦…⟧` on every row, and JSON carries `extracts` unmasked.
describe "CLI fuzz row extracts" do
  list = Gori::Fuzz::Extractor.parse(["RID=header:x-request-id", "cookie:sid"], "c=(\\d+)").as(Array(Gori::Fuzz::Extractor))
  row = Gori::Fuzz::Result.new(0_i64, ["p"], nil, 200, 2_i64, 1, 1, 1000_i64, nil, true, false, "9",
    extracts: ["9", "r\e1", nil], extractors: list)

  it "prints the legacy value bare and every named value labelled, a miss included" do
    text = Gori::CLI::Output.fuzz_row_text(row)
    text.should contain("  ⟦9⟧  RID=⟦r")
    text.should_not contain("\e")
    text.should contain("  sid=⟦⟧")
  end

  it "prints `extracted` alone for a row with no extractor labels" do
    plain = Gori::Fuzz::Result.new(0_i64, ["p"], nil, 200, 2_i64, 1, 1, 1000_i64, nil, true, false, "9")
    Gori::CLI::Output.fuzz_row_text(plain).should contain("  ⟦9⟧")
  end

  it "carries `extracts` in JSON, the cookie unmasked on the operator's own terminal" do
    json = JSON.parse(Gori::CLI::Output.fuzz_row_json(row))
    json["extracts"].as_h.transform_values(&.as_s).should eq({"extracted" => "9", "RID" => "r\e1", "sid" => ""})
  end
end

describe "CLI fuzz row group" do
  it "names the group a row went out in, and nothing for any other run" do
    row = Gori::Fuzz::Result.new(4_i64, ["p"], nil, 200, 2_i64, 1, 1, 1000_i64, nil, true, false, nil, group: 3_i64)
    Gori::CLI::Output.fuzz_row_text(row).should contain("g3")
    JSON.parse(Gori::CLI::Output.fuzz_row_json(row))["group"].as_i.should eq(3)

    plain = Gori::Fuzz::Result.new(4_i64, ["p"], nil, 200, 2_i64, 1, 1, 1000_i64, nil, true, false, nil)
    JSON.parse(Gori::CLI::Output.fuzz_row_json(plain))["group"]?.should be_nil
  end
end

# A bulk listing into a pipe is block-buffered (Crystal line-flushes a non-TTY STDOUT, one
# `write(2)` per row), and flushed — line flushing back on — when the listing ends.
describe "Gori::CLI::Output.bulk" do
  it "holds the rows until the block ends, then flushes them and restores line flushing" do
    reader, writer = IO.pipe
    writer.sync = false # a non-TTY STDOUT: buffered, flushed per line
    writer.flush_on_newline = true
    reader.read_timeout = 50.milliseconds
    Gori::CLI::Output.bulk(writer) do
      writer.puts "a"
      writer.puts "b"
      expect_raises(IO::TimeoutError) { reader.gets }
    end
    writer.flush_on_newline?.should be_true
    reader.gets.should eq("a")
    reader.gets.should eq("b")
  ensure
    reader.try(&.close)
    writer.try(&.close)
  end
end

describe "client tags in machine and text rows (Gori::ClientTag)" do
  tagged = Gori::Store::FlowRow.new(7_i64, 1_i64, "https", "GET", "a.test", 443, "/x", 200, 10_i64,
    Gori::Store::FlowState::Complete, client_tag: "agent-1")
  plain = Gori::Store::FlowRow.new(8_i64, 1_i64, "https", "GET", "a.test", 443, "/y", 200, 10_i64,
    Gori::Store::FlowState::Complete)

  it "emits client_tag on a tagged row only, in the CLI and the MCP projections alike" do
    cli = JSON.parse(JSON.build { |j| Gori::CLI::Output.flow_row_fields(j, tagged) })
    cli["client_tag"].as_s.should eq("agent-1")
    JSON.parse(JSON.build { |j| Gori::CLI::Output.flow_row_fields(j, plain) }).as_h.has_key?("client_tag").should be_false
    mcp = JSON.parse(JSON.build { |j| Gori::MCP::Serialize.flow_row(j, tagged) })
    mcp["client_tag"].as_s.should eq("agent-1")
    JSON.parse(JSON.build { |j| Gori::MCP::Serialize.flow_row(j, plain) }).as_h.has_key?("client_tag").should be_false
  end

  it "names the tag in a text listing as the client: value" do
    Gori::CLI::Output.flow_row_text(tagged).should contain("[client agent-1]")
    Gori::CLI::Output.flow_row_text(plain).should_not contain("[client")
  end
end

describe Gori::CLI::Output do
  it "preserves multiline badge and newline semantics on both sides of the ASCII boundary" do
    ["", "👩‍💻", "한글", "a\u0301", "\xff", "a" * 1024].each do |prefix|
      input = prefix + "a\t\r\n\n\r\r\nb\u007f\u0000"
      Gori::CLI::Output.term_safe_multiline(input).should eq(prefix.scrub + "a⟨TAB⟩\n\n⟨CR⟩\nb⟨DEL⟩⟨NUL⟩")
      Gori::CLI::Output.term_safe(input).should eq(prefix.scrub + "a⟨TAB⟩⟨CR⟩⟨LF⟩⟨LF⟩⟨CR⟩⟨CR⟩⟨LF⟩b⟨DEL⟩⟨NUL⟩")
    end
  end
end

describe Gori::CLI::Output do
  it "clips long Note labels at 120 code points including the ellipsis" do
    [118, 119, 120, 121, 5000].each do |n|
      row = Gori::CLI::Output.note_row_text(0, 7_i64, "한" * n, true)
      row.should contain("  " + (n <= 120 ? "한" * n : "한" * 119 + "…") + "  (id 7,")
    end
  end
end

describe Gori::CLI::Output do
  it "escapes every C1 value in a dense JSON string without changing its decoded text" do
    chars = (0x7f..0xa0).join(&.chr)
    json = Gori::CLI::Output.json_safe(chars.to_json)
    JSON.parse(json).as_s.should eq(chars)
    (0x80..0x9f).each { |cp| json.should contain("\\u00#{cp.to_s(16)}") }
  end
end

describe Gori::CLI::Output do
  it "keeps exactly one fractional digit after rounding across unit boundaries" do
    Gori::CLI::Output.human_us(59_999_999_i64).should eq("1.0m")
    Gori::CLI::Output.human_us(3_599_999_999_i64).should eq("1.0h")
    Gori::CLI::Output.human_size(1_099_511_627_775_i64).should eq("1.0TB")
  end
end

describe Gori::CLI::Output do
  it "serializes a standalone note with and without its large multiline body" do
    entry = Gori::Notes::NoteEntry.new(7_i64, "# heading\n" + "한\t글\n" * 2000)
    full = JSON.parse(Gori::CLI::Output.note_object_json(1, entry, true, true, "project"))
    brief = JSON.parse(Gori::CLI::Output.note_object_json(1, entry, true, false, "project"))
    full["text"].as_s.should eq(entry.text)
    brief.as_h.has_key?("text").should be_false
    full["title"].should eq(brief["title"])
  end
end

describe "CLI::Output.flow_row_text location" do
  it "keeps IPv6, non-default ports, special targets and absolute form" do
    {"*" => "[::1]:9443/*", "" => "[::1]:9443", "/한" => "[::1]:9443/한",
     "HTTP://other.test/x" => "HTTP://other.test/x"}.each do |target, expected|
      row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", "GET", "::1", 9443,
        target, 200, 1_i64, Gori::Store::FlowState::Complete)
      Gori::CLI::Output.flow_row_text(row).should contain("https #{expected}  -> 200")
    end
  end
end

describe "CLI::Output column padding" do
  it "uses the cell deficit for spaces and preserves full width values" do
    ["", "한글", "a\u0301", "😀", "\t", "abc"].each do |text|
      width = cells(text)
      Gori::CLI::Output.pad(text, width).should eq(text)
      Gori::CLI::Output.pad_cell(text, width).should eq(text + " ")
      Gori::CLI::Output.pad(text, width + 3).should eq(text + "   ")
      Gori::CLI::Output.pad_cell(text, width + 300).should eq(text + " " * 300)
    end
  end
end

describe Gori::CLI::Output do
  it "repairs malformed bytes in repeated long request headers and preserves key casing" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    long = "a" * 4096
    head = "GET / HTTP/1.1\r\nHost: h\r\nX-Long: #{long}\xff\r\nX-long: 한글\r\n\r\n".to_slice
    values = JSON.parse(Gori::CLI::Output.flow_row_json(row, head))["headers"]["X-Long"]
    values.as_a.map(&.as_s).should eq([long + "�", "한글"])
  end
end

describe Gori::CLI::Output do
  it "preserves grapheme boundaries when plain text, controls and CRLF alternate" do
    text = "a한\xff\tX\r\n👩‍💻e\u0301\n日\rZ"
    Gori::CLI::Output.term_safe_multiline(text).should eq("a한�⟨TAB⟩X\n👩‍💻e\u0301\n日⟨CR⟩Z")
  end
end

describe "History text prefix" do
  it "streams the same sizes and timings into a row across unit transitions" do
    [{0_i64, 0_i64}, {1023_i64, 999_i64}, {1024_i64, 1000_i64},
     {1_048_570_i64, 59_999_999_i64}, {1_099_511_627_775_i64, 3_600_000_000_i64}].each do |size, duration|
      row = Gori::Store::FlowRow.new(7_i64, 1_i64, "https", "GET", "a.test", 443,
        "/", 200, size, Gori::Store::FlowState::Complete, duration_us: duration)
      label = Gori::CLI::Output.human_size(size)
      elapsed = Gori::CLI::Output.human_us(duration)
      Gori::CLI::Output.flow_row_text(row).should end_with("  #{label} #{elapsed}")
    end
  end

  it "pads short ids, separates wide ids and preserves scheme character padding" do
    {7_i64 => "#7     ", 123456_i64 => "#123456 ", Int64::MIN => "##{Int64::MIN} "}.each do |id, prefix|
      row = Gori::Store::FlowRow.new(id, 0_i64, "한글", "GET", "a.test", 80, "/",
        200, 31_i64, Gori::Store::FlowState::Complete)
      Gori::CLI::Output.flow_row_text(row).should start_with(prefix + "GET    한글    a.test/")
    end
  end
end

describe "Single-line terminal output" do
  it "trims printable lines and retains the shared control and Unicode handling" do
    ["", " ", "  one  two ", "\t title\r\nbody", "A\xffB", "a\u202eb", "한글\u{00a0}"].each do |text|
      expected = Gori::CLI::Output.term_safe(Gori::Issues::Export.one_line(text))
      Gori::CLI::Output.term_line(text).should eq(expected)
    end
  end
end
