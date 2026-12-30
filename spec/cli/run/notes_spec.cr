require "../../spec_helper"
require "json"

# `gori run notes` — the listing row, the single-note object, and the whole-set array.
# The JSON shapes here are the documented contract scripts read; the MCP list_notes /
# get_note tools mirror the same fields.

describe "gori run notes — listing rows" do
  it "formats a row: 1-based index, title, '*' for the active note" do
    row = Gori::CLI::Output.note_row_text(1, 42_i64, "scope\nmore", current: true)
    row.should contain("* 2")   # 0-based 1 → shown as #2
    row.should contain("scope") # title = first non-blank line
    row.should contain("id 42")
    row.should contain("(id 42, 2 lines, ")                                                          # plural
    Gori::CLI::Output.note_row_text(0, 7_i64, "x", current: false).should contain(" 1")              # no '*'
    Gori::CLI::Output.note_row_text(0, 7_i64, "x", current: false).should contain("(id 7, 1 line, ") # stable id and singular
  end

  it "falls back to 'note N' for a blank note" do
    Gori::CLI::Output.note_row_text(2, 9_i64, "   \n\t", current: false).should contain("note 3")
    Gori::CLI::Output.note_label(2, "   \n\t").should eq("note 3")
    Gori::CLI::Output.note_label(0, "Title\nbody").should eq("Title")
  end

  it "uses the original line breaks and byte count while scrubbing only the displayed title" do
    text = "# Hi\e\a\rsecond"
    row = Gori::CLI::Output.note_row_text(0, 7_i64, text, current: true)
    row.should contain("Hi  (id 7, 1 line, #{text.bytesize}B)")
    row.should_not contain('\e')
    row.should_not contain("second")
    Gori::CLI::Output.note_label(1, "\a\e").should eq("note 2")
  end

  it "counts BYTES, not characters, in the row size" do
    # The size is a storage figure; a multi-byte note reported in characters would
    # under-report by 2-3× on any non-ASCII corpus.
    text = "데이터" # 3 chars, 9 bytes
    Gori::CLI::Output.note_row_text(0, 3_i64, text, current: false).should contain("9B")
  end
end

describe "gori run notes show --format json" do
  it "emits the documented fields, with the body only when asked" do
    entry = Gori::Notes::NoteEntry.new(42_i64, "Title\nbody")
    full = JSON.parse(Gori::CLI::Output.note_object_json(0, entry, current: true, with_text: true))
    full["id"].as_i64.should eq(42_i64)
    full["index"].as_i.should eq(1)
    full["title"].as_s.should eq("Title")
    full["lines"].as_i.should eq(2)
    full["bytes"].as_i.should eq("Title\nbody".bytesize)
    full["current"].as_bool.should be_true
    full["text"].as_s.should eq("Title\nbody")

    summary = JSON.parse(Gori::CLI::Output.note_object_json(0, entry, current: false, with_text: false))
    summary["text"]?.should be_nil # summary omits the body
    summary["title"].as_s.should eq("Title")
  end

  it "scrubs invalid UTF-8 out of the title and body so the document stays valid" do
    # `gori run notes create` takes its body from STDIN — piping a gzip/binary response body
    # (or a file $EDITOR wrote) stores raw bytes the settings KV round-trips verbatim. JSON
    # escapes control characters but passes an invalid BYTE straight through, so `--format
    # json` was writing a document whose own valid_encoding? was false.
    entry = Gori::Notes::NoteEntry.new(1_i64, String.new(Bytes[0x68, 0x69, 0x80, 0x0a, 0x78]))
    doc = Gori::CLI::Output.note_object_json(0, entry, current: true, with_text: true)
    doc.valid_encoding?.should be_true
    parsed = JSON.parse(doc)
    parsed["title"].as_s.should eq("hi\u{FFFD}")
    parsed["text"].as_s.should contain('\n') # a note is multi-line BY DESIGN — not collapsed
    parsed["bytes"].as_i.should eq(5)        # the STORED size, not the scrubbed one

    arr = Gori::CLI::Output.notes_array_json(
      Gori::Notes::Doc.new(0, [entry], 2_i64), with_text: true)
    arr.valid_encoding?.should be_true
    JSON.parse(arr)
  end

  it "emits a null title for a blank note rather than the positional fallback" do
    # The listing's "note 3" is a DISPLAY fallback; JSON must report the absence so a
    # script can tell "untitled" from a note literally titled "note 3".
    entry = Gori::Notes::NoteEntry.new(1_i64, "   \n\t")
    JSON.parse(Gori::CLI::Output.note_object_json(2, entry, current: false, with_text: false))["title"].raw.should be_nil
  end
end

describe "gori run notes --format json (whole set)" do
  it "emits an array marking the active note" do
    doc = Gori::Notes::Doc.new(1, [
      Gori::Notes::NoteEntry.new(1_i64, "one"),
      Gori::Notes::NoteEntry.new(2_i64, "two"),
    ], 3_i64)
    arr = JSON.parse(Gori::CLI::Output.notes_array_json(doc, with_text: false)).as_a
    arr.size.should eq(2)
    arr[0]["id"].as_i64.should eq(1_i64)
    arr[0]["index"].as_i.should eq(1)
    arr[0]["current"].as_bool.should be_false
    arr[1]["current"].as_bool.should be_true # cur == 1
    arr[0]["text"]?.should be_nil            # summary array

    with_text = JSON.parse(Gori::CLI::Output.notes_array_json(doc, with_text: true)).as_a
    with_text[1]["text"].as_s.should eq("two")
  end

  it "emits a valid empty array for a project with no notes" do
    # A script parsing `gori run notes --format json` must always get valid JSON, even in
    # the empty state (the text view prints its note to STDERR instead).
    empty = Gori::Notes::Doc.new(0, [] of Gori::Notes::NoteEntry, 1_i64)
    Gori::CLI::Output.notes_array_json(empty, with_text: false).should eq("[]")
  end

  it "carries a note body VERBATIM into JSON, escapes and all" do
    # JSON output is the byte-exact path for scripts (unlike the text view, which scrubs
    # control bytes before the terminal sees them) — the escaping must be JSON's, not ours.
    entry = Gori::Notes::NoteEntry.new(1_i64, "a\e[31m\tb")
    doc = Gori::Notes::Doc.new(0, [entry], 2_i64)
    parsed = JSON.parse(Gori::CLI::Output.notes_array_json(doc, with_text: true)).as_a
    parsed[0]["text"].as_s.should eq("a\e[31m\tb")
  end
end

# --- `notes delete --yes` (issue #1120) ------------------------------------------------
#
# The gate the rest of the delete family has had all along. The refusal helper is reached the
# same whitebox way `history delete`'s pins are: a bare call from inside the module, which
# Crystal permits where an explicit-receiver call from outside would not.

private def note(text : String) : Gori::Notes::NoteEntry
  Gori::Notes::NoteEntry.new(1_i64, text)
end

# `cmd_notes_delete`'s own lines — from its `def` to the NEXT one, the way
# `unknown_args_sweep_spec`'s `method_body` windows a method. Anchored on the following
# `def self.` rather than on a comment, so reordering the file cannot silently widen the
# window until a neighbour's code satisfies the assertions below.
private def notes_delete_body : String
  lines = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "notes.cr")).split("\n")
  starts = [] of Int32
  lines.each_with_index { |l, i| starts << i if l.matches?(/^      (private )?def self\./) }
  at = starts.index { |i| lines[i].matches?(/^      (private )?def self\.cmd_notes_delete\b/) }
  raise "cmd_notes_delete not found" unless at
  lines[starts[at]...(starts[at + 1]? || lines.size)].join("\n")
end

describe "gori run notes delete" do
  it "refuses without --yes and names the note that would go" do
    err = Gori::CLI::Run.note_delete_confirmation_error_for_spec(2, note("SSRF candidate on /fetch"), false).not_nil!
    err.should contain("note #2")
    err.should contain(%("SSRF candidate on /fetch")) # the first line, so a wrong index is visible
    err.should contain("--yes")
  end

  it "passes once --yes is given" do
    Gori::CLI::Run.note_delete_confirmation_error_for_spec(2, note("SSRF candidate"), true).should be_nil
  end

  it "says nothing extra for a blank note rather than echoing the index back as a name" do
    # `CLI::Output.note_label` would hand back "note 3" here; repeating the number the
    # operator just typed, in quotes, reads like a title they can check it against.
    err = Gori::CLI::Run.note_delete_confirmation_error_for_spec(3, note("   \n\t"), false).not_nil!
    err.should contain("note #3")
    err.should_not contain("\"")
  end

  it "still refuses a blank note, unlike the TUI's close-confirm" do
    # `notes.close` skips its modal for a blank note because the TUI judges the BUFFER on
    # screen. Headless reads the last committed text, so "blank" here can just mean a peer
    # has not saved yet — and the sentence must stay true of that note.
    err = Gori::CLI::Run.note_delete_confirmation_error_for_spec(3, note(""), false).not_nil!
    err.should contain("cannot be recovered")
    err.should_not contain("exists nowhere else")
  end

  it "names the control bytes a terminal would act on, INCLUDING the Cf class" do
    # A note is free text taken from $EDITOR, a paste or a pipe, so its "title" can carry
    # ANSI — this sentence goes straight to a terminal. `should_not contain('\e')` alone
    # would be vacuous (inspect escapes ESC by itself), so assert the visible ESC badge too.
    err = Gori::CLI::Run.note_delete_confirmation_error_for_spec(1, note("a\e[31mred"), false).not_nil!
    err.should_not contain('\e')
    err.should_not contain("\\u001B") # what inspect alone, without term_safe, would leave
    err.should contain("a⟨ESC⟩[31mred")

    # U+202E (RIGHT-TO-LEFT OVERRIDE) reverses everything after it without changing a byte —
    # the one input class that can defeat "is this the note I meant". Crystal's `Char#control?`
    # is Cc AND Cf, so `term_safe` catches it where `Issues::Export.one_line`'s `[[:cntrl:]]`
    # (Cc only) would not; this is why the helper does not reuse that one.
    bidi = Gori::CLI::Run.note_delete_confirmation_error_for_spec(1, note("a\u{202E}gnitset"), false).not_nil!
    bidi.should_not contain('\u{202E}')
    bidi.should contain("a⟨RLO⟩gnitset")
  end

  it "clamps a long first line, and clamps before scrubbing so the work fits the message" do
    long = Gori::CLI::Run.note_delete_confirmation_error_for_spec(1, note("x" * 200), false).not_nil!
    long.should contain("…")
    long.should_not contain("x" * 41)
  end
end

# The wiring itself, asserted over the SOURCE for the two reasons `unknown_args_sweep_spec`
# gives: `abort` calls `exit`, so the refusal is not catchable in-process, and the defect is an
# ABSENCE — the pre-#1120 bug was exactly a missing flag and a missing gate, and every example
# above stays green if the flag is dropped or the gate is moved below the write.
describe "gori run notes delete — the gate is actually wired" do
  body = notes_delete_body

  it "registers -y/--yes on the delete parser and lets it reach the gate" do
    body.should match(/p\.on\("-y", "--yes"/)
    body.should match(/\{ yes = true \}/)
    body.should contain("note_delete_confirmation_error(n, target, yes)")
  end

  it "runs the gate BEFORE the write, not after it" do
    gate = body.index("note_delete_confirmation_error").not_nil!
    save = body.index("Notes.delete").not_nil!
    gate.should be < save
  end
end

module Gori::CLI::Run
  def self.note_delete_confirmation_error_for_spec(n : Int32, entry : Notes::NoteEntry,
                                                   yes : Bool) : String?
    note_delete_confirmation_error(n, entry, yes)
  end

  def self.note_created_output_for_spec(doc : Notes::Doc, new_id : Int64, format : Symbol) : String
    note_created_output(doc, new_id, format)
  end
end

# --- `notes create --format json` (#1117) ----------------------------------------------
#
# The object is the note's row from `gori run notes --format json`, built from the set read
# back after the commit, so `id` is the stable id and `index` the position the text names.
describe "gori run notes create --format json" do
  it "prints the new note's listing row, id included" do
    with_store do |store|
      Gori::Notes.create(store, "first")
      new_id = Gori::Notes.create(store, "# Login bypass\nsteps").should_not be_nil
      doc = Gori::Notes.load(store)
      created = JSON.parse(Gori::CLI::Run.note_created_output_for_spec(doc, new_id, :json))
      created["id"].as_i64.should eq(new_id)
      created["index"].as_i.should eq(2)
      created["title"].as_s.should eq("Login bypass")
      created["current"].as_bool.should be_true # `create` makes the new note the active one

      listed = JSON.parse(Gori::CLI::Output.notes_array_json(doc, with_text: false)).as_a
        .find! { |o| o["id"].as_i64 == new_id }
      created.as_h.keys.should eq(listed.as_h.keys)
      created.should eq(listed)
    end
  end

  # The position and the stable id both appear, labelled: `Note #1` alone read as an id next to
  # `links`' `note #5`, which IS one.
  it "names the note by position and id" do
    doc = Gori::Notes::Doc.new(0, [Gori::Notes::NoteEntry.new(4_i64, "x")], 5_i64)
    Gori::CLI::Run.note_created_output_for_spec(doc, 4_i64, :text).should eq("Note 1 (id 4) created.")
    # A peer deleted it in that instant: text falls back to the id alone.
    Gori::CLI::Run.note_created_output_for_spec(doc, 9_i64, :text).should eq("Note (id 9) created.")
  end
end

describe "gori run notes update/delete --id" do
  it "registers --id on the show, update and delete parsers, beside the positional <n>" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "notes.cr"))
    src.scan(/p\.on\("--id=ID"/).size.should eq(3)
    # Each parser must carry the previous selection into the duplicate check.
    src.scan("note_id = parse_note_id(v, note_id,").size.should eq(3)
    src.scan("position = parse_note_index(v, position)").size.should eq(3)
    notes_delete_body.should contain("resolve_note_index(store, persisted, n_arg, note_id")
    # `update 3 --id 7` must not read the stray "3" as note 7's new text.
    src.should contain(%(pass <n> or --id ID, not both (with --id, give the text as --text or on STDIN)"\) if note_id && !positional.empty?))
    # …nor `update 2 --position 3 hello` the stray "2" as part of note 3's new text.
    src.should contain(%(pass <n> or --position N, not both (with --position, give text that starts with a number as --text)"\) if position && positional.first?.try(&.to_i?)))
  end
end

# A bare `<n>` is a list position while `--json` prints each note's `id`, so a script passing an
# id deleted whichever note sat at that position (ux-cli finding 1). Under `--json`, `<n>` that is
# ALSO another note's id is refused, naming both; `--position N` and `--id N` say which is meant.
# Without `--json` a bare `<n>` stays the position a person reads off the listing.
private def with_shifted_notes(&)
  db = File.tempname("gori-notes-addr", ".db")
  store = Gori::Store.open(db)
  # ids 1..4, then note id 1 deleted: positions 1-3 hold ids 2, 3, 4.
  ids = %w[alpha beta gamma delta].map { |t| Gori::Notes.create(store, t).not_nil! }
  Gori::Notes.delete(store, ids.first)
  store.close
  begin
    yield db
  ensure
    delete_db_files(db)
  end
end

private def note_texts(db : String) : Array(String)
  store = Gori::Store.open(db)
  Gori::Notes.load(store).notes.map(&.text)
ensure
  store.try &.close
end

describe "gori run notes — a bare <n> that is also another note's id" do
  doc = Gori::Notes::Doc.new(0, [2_i64, 3_i64, 4_i64].map { |i| Gori::Notes::NoteEntry.new(i, "n#{i}") }, 5_i64)

  it "refuses it under --json, naming both readings and the two explicit spellings" do
    Gori::CLI::Run.note_position_error(doc, 2, json: true).should eq(
      "2 is ambiguous: note #2 is id 3, and id 2 is note #1 — pass --position 2 or --id 2")
    Gori::CLI::Run.note_position_error(doc, 2).should be_nil # a person typing a position
    Gori::CLI::Run.note_position_error(doc, 4).should eq(
      "no note #4 (this project has 3 notes); id 4 is note #3 — pass --id 4")
  end

  it "reads it as a position when that agrees or is no note's id, and under --position" do
    agreeing = Gori::Notes::Doc.new(0, [1_i64, 2_i64].map { |i| Gori::Notes::NoteEntry.new(i, "n#{i}") }, 3_i64)
    Gori::CLI::Run.note_position_error(agreeing, 2).should be_nil
    Gori::CLI::Run.note_position_error(doc, 1).should be_nil # id 1 is gone
    Gori::CLI::Run.note_position_error(doc, 2, explicit: true, json: true).should be_nil
    Gori::CLI::Run.note_position_error(doc, 5).should eq("no note #5 (this project has 3 notes)")
  end

  it "routes show, update, append and delete through it" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "notes.cr"))
    src.scan(/p\.on\("--position=N"/).size.should eq(3)
    src.should contain(%(resolve_note_index(store, doc, index, note_id, "gori run notes", format, !position.nil?)))
    src.should contain("if err = note_position_error(doc, n, explicit, format == :json)")
    notes_delete_body.should contain(%(resolve_note_index(store, persisted, n_arg, note_id, "gori run notes delete", format, !position.nil?)))
  end

  it "keeps a bare <n> a position for a person after a delete shifts the ids" do
    db = File.tempname("gori-notes-human", ".db")
    store = Gori::Store.open(db)
    %w[a b c d e].each { |t| Gori::Notes.create(store, t) }
    store.close
    begin
      %w[1 2 3].each { |n| stdout_captured { Gori::CLI::Run.dispatch(["notes", "delete", n, "--yes", "--db", db]) } }
      note_texts(db).should eq(%w[b d])
      stdout_captured { Gori::CLI::Run.dispatch(["notes", "update", "2", "D", "--db", db]) }
      note_texts(db).should eq(%w[b D])
    ensure
      delete_db_files(db)
    end
  end

  it "scrubs each body and title on --all without changing the stored text" do
    with_shifted_notes do |db|
      text = "# Title\e\a\rnext\nline"
      stdout_captured { Gori::CLI::Run.dispatch(["notes", "update", "--id", "2", "--text", text, "--db", db]) }
      output = stdout_captured { Gori::CLI::Run.dispatch(%w[notes --all --db] << db) }
      output.should contain("=== note 1: Title ===")
      output.should contain("# Titlenext\nline")
      output.should_not contain('\e')
      output.should_not contain('\a')
      note_texts(db).first.should eq(text)
    end
  end

  it "shows by <n>, --position and --id, end to end" do
    with_shifted_notes do |db|
      stdout_captured { Gori::CLI::Run.dispatch(%w[notes 2 --db] << db) }.should eq("gamma\n")
      JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(%w[notes --id 2 --json --db] << db) })["text"].should eq("beta")
      JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(%w[notes --position 2 --json --db] << db) })["text"].should eq("gamma")
    end
  end

  it "deletes and updates by --position and --id, end to end" do
    with_shifted_notes do |db|
      printed = stdout_captured { Gori::CLI::Run.dispatch(%w[notes delete --position 2 --yes --json --db] << db) }
      JSON.parse(printed)["id"].as_i64.should eq(3_i64)
      note_texts(db).should eq(%w[beta delta])
      stdout_captured { Gori::CLI::Run.dispatch(%w[notes update --id 4 --text DELTA --db] << db) }
      stdout_captured { Gori::CLI::Run.dispatch(%w[notes append --position 1 more --db] << db) }
      note_texts(db).should eq(["beta\nmore", "DELTA"])
    end
  end
end

describe "note project identity" do
  it "identifies the same database across note operations and separates standalone files" do
    with_shifted_notes do |db|
      list = JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(%w[notes --json --db] << db) })
      id = list[0]["project_id"].as_s
      id.should start_with("db:")
      [%w[notes --id 2], %w[notes create --text a], %w[notes update --id 2 --text b], %w[notes delete --id 2 --yes]].each do |args|
        result = stdout_captured { Gori::CLI::Run.dispatch(args + ["--json", "--db", db]) }
        JSON.parse(result)["project_id"].should eq(id)
      end
      with_shifted_notes do |other|
        result = stdout_captured { Gori::CLI::Run.dispatch(%w[notes --all --json --db] << other) }
        JSON.parse(result)[0]["project_id"].should_not eq(id)
      end
    end
  end
end

describe "note previews" do
  it "bounds one-line summaries while preserving complete details and byte counts" do
    ["가" * 10_000, "📝" * 10_000, "x" * 121].each do |body|
      entry = Gori::Notes::NoteEntry.new(1_i64, body)
      doc = Gori::Notes::Doc.new(0, [entry], 2_i64)
      summary = Gori::CLI::Output.notes_array_json(doc, with_text: false, project_id: "alpha")
      summary.bytesize.should be <= 1024
      row = JSON.parse(summary)[0]
      row["title"].as_s.should eq(body[0, 119] + "…")
      row["title_truncated"].as_bool.should be_true
      row["bytes"].as_i.should eq(body.bytesize)
      full = JSON.parse(Gori::CLI::Output.notes_array_json(doc, with_text: true))[0]
      full["title"].should eq(body)
      full["text"].should eq(body)
      full["title_truncated"]?.should be_nil
    end
  end

  it "omits the body only when requested on update" do
    with_shifted_notes do |db|
      args = %w[notes append --id 2 --text more --json --db] << db
      brief = JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(args + ["--brief"]) })
      brief["text"]?.should be_nil
      brief["lines"].should eq(2)
      JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(args) })["text"].should eq("beta\nmore\nmore")
    end
  end
end

describe "note revisions" do
  it "binds a write to a project and a snapshot, independent of list formatting" do
    with_shifted_notes do |db|
      args = %w[notes --meta --json --db] << db
      before = JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(args) })
      full = JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(args + ["--all"]) })
      full["revision"].should eq(before["revision"])
      before["notes"].as_a.map(&.["id"].as_i).should eq([2, 3, 4])
      before["notes"][0]["text"]?.should be_nil
      full["notes"].as_a.map(&.["text"].as_s).should eq(%w[beta gamma delta])
      before["project_id"].should eq(before["notes"][0]["project_id"])
      with_shifted_notes do |other|
        peer = JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(%w[notes --json --meta --db] << other) })
        peer["revision"].should_not eq(before["revision"])
      end
      write = %w[notes append --id 2 --text done --json --if-revision] + [before["revision"].as_s, "--db", db]
      stdout_captured { Gori::CLI::Run.dispatch(write) }
      after = JSON.parse(stdout_captured { Gori::CLI::Run.dispatch(args) })
      after["revision"].should_not eq(before["revision"])
      note_texts(db).first.should eq("beta\ndone")
    end
  end
end

module Gori::CLI::Run
  def self.local_help_args_for_spec(args : Array(String)) : Array(String)
    local_help_args(args)
  end
end

describe "local help paths" do
  it "maps exact paths without forwarding arbitrary arguments to writers" do
    [%w[notes], %w[notes create], %w[notes update], %w[project list], %w[fuzz], %w[repeater race]].each do |path|
      Gori::CLI::Run.local_help_args_for_spec(["help"] + path).should eq(path + ["--help"])
    end
    [%w[help notes create --text], %w[help notes delete --yes], %w[help project create --]].each do |args|
      Gori::CLI::Run.local_help_args_for_spec(args).should eq(args)
    end
    # A verb nobody lists shows its command's help. A command nobody has is refused by name.
    Gori::CLI::Run.local_help_args_for_spec(%w[help fuzz nope]).should eq(%w[fuzz --help])
    Gori::CLI::Run.local_help_args_for_spec(%w[help fuz]).should eq(%w[fuz])
  end
end

describe "gori run notes output" do
  it "writes the same size and project fields across note summary buffers" do
    id = "db:" + "a" * 64
    texts = ["a" * 1023, "한" * 341 + "\n", "# Sample\r\n" + "x" * 4096, "\xff\t"]
    entries = texts.map_with_index { |text, i| Gori::Notes::NoteEntry.new(i + 1_i64, text) }
    doc = Gori::Notes::Doc.new(2, entries, 5_i64)
    entries.each_with_index do |entry, i|
      row = Gori::CLI::Output.note_row_text(i, entry.id, entry.text, i == 2)
      row.should end_with(", #{Gori::CLI::Output.human_size(entry.text.bytesize.to_i64)})")
    end
    [true, false].each do |all|
      array = JSON.parse(Gori::CLI::Output.notes_array_json(doc, all, id))
      meta = JSON.parse(Gori::CLI::Output.notes_metadata_json(doc, all, id, "rev"))
      meta["notes"].should eq(array)
      entries.each_with_index do |entry, i|
        array[i]["project_id"].should eq(id)
        array[i].should eq(JSON.parse(Gori::CLI::Output.note_object_json(i, entry, i == 2, all, id)))
      end
    end
  end
end

describe "CLI buffered note lists" do
  it "flushes the last partial block and restores the original line policy for both formats" do
    db = File.tempname("notes-buffer", ".db")
    store = Gori::Store.open(db)
    entries = Array.new(320) { |i| Gori::Notes::NoteEntry.new(1_i64 + i, "# Day #{i}\n내용\t\xff") }
    store.set_setting("notes.docs", Gori::Notes.serialize(31, entries, 321_i64))
    store.close
    begin
      previous = STDOUT.flush_on_newline?
      text = stdout_captured { Gori::CLI::Run.dispatch(["notes", "--db", db]) }
      STDOUT.flush_on_newline?.should eq(previous)
      # The JSON reader replaces the malformed byte after the escapes.
      # Compare the byte counts of the decoded bodies.
      expected = entries.map_with_index do |entry, i|
        Gori::CLI::Output.note_row_text(i, entry.id, entry.text.scrub, i == 31)
      end
      text.should eq(expected.join("\n") + "\n")
      all = stdout_captured { Gori::CLI::Run.dispatch(["notes", "--all", "--db", db]) }
      STDOUT.flush_on_newline?.should eq(previous)
      bodies = entries.map_with_index do |entry, i|
        "=== note #{i + 1}: Day #{i}#{i == 31 ? " *" : ""} ===\n#{entry.text.scrub}\n"
      end
      all.should eq(bodies.join("\n"))
    ensure
      delete_db_files(db)
    end
  end
end

describe "gori run notes display boundaries" do
  it "limits cleaned titles after leading controls and complete characters" do
    ["가" * 900, "x" + "😀" * 600, "\e" * 600 + "제목", "a" * 119 + "\u200e" * 200 + "b",
     "z" * 119 + "\0" * 500 + "xy", "\e" * 600].each do |text|
      label = Gori::CLI::Output.note_label(2, text)
      preview = Gori::Notes.title_preview(label, 120)
      row = Gori::CLI::Output.note_row_text(2, 7_i64, text, current: false)
      row.should contain("#{preview}  (id 7,")
      row.valid_encoding?.should be_true
    end
  end

  it "keeps the raw heading boundary when cleaning a whole note" do
    ["# First\rSecond", "\uFEFF# 제목 ###\nbody", "\a\e", "\t \n", "\r\na\u202eb\n\t",
     String.new(Bytes[0xff, 0x61, 0x0d, 0x62])].each do |text|
      label, body = Gori::CLI::Output.note_text_parts(3, text)
      label.should eq(Gori::CLI::Output.note_label(3, text))
      body.should eq(Gori::Markdown.scrub_controls(text))
    end
  end

  it "keeps exactly forty characters and clips longer confirmation labels before quoting" do
    [40, 41, 4096].each do |size|
      title = "가" * size
      err = Gori::CLI::Run.note_delete_confirmation_error_for_spec(1, note(title), false).not_nil!
      err.should contain((size == 40 ? title : "가" * 39 + "…").inspect)
    end
  end
end
