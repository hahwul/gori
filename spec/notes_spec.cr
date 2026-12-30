require "./spec_helper"
require "../src/gori/notes"

describe Gori::Notes do
  it "keeps closing hashes separate from attached hashes at byte boundaries" do
    [63, 64, 65, 4096].each do |n|
      head = "가" + "z" * n + "C#"
      Gori::Notes.title("  ## #{head} \t### \t\ntext").should eq(head)
      Gori::Notes.title("# #{head}### \t").should eq(head + "###")
      Gori::Notes.title("# " + "a" * n + String.new(Bytes[255])).not_nil!.should start_with("# ")
    end
  end

  it "preserves plain first lines and the exact offset after a Markdown heading" do
    ["!title", "a line\n# Heading", "제목", "#reference", ""].each do |text|
      Gori::Notes.body_offset(text).should eq(0)
    end
    ["# Title\r\n", "\uFEFF  \n## 제목\r", "   ### Hello\n"].each do |prefix|
      Gori::Notes.body_offset(prefix + "body").should eq(prefix.bytesize)
    end
  end

  it "counts adjacent LF bytes at both ends of dense blocks" do
    (125..131).each do |len|
      ["\n", "\r\n", "a\n", "word\n"].each do |unit|
        text = "\n\n" + unit * len + "x" * 512 + "\n" + unit * len
        Gori::Notes.line_count(text).should eq(4 + len * 2)
      end
    end
  end

  it "cuts previews by character without shortening a title that fits" do
    ["a", "🎯", "한", String.new(Bytes[255])].each do |unit|
      [40, 120, 200].each do |limit|
        label = unit * limit
        Gori::Notes.prefix_cut(label, limit).should be_nil
        Gori::Notes.title_preview(label, limit).should eq(label)
        Gori::Notes.prefix_cut(label + "x", limit).should eq(label.bytesize)
        Gori::Notes.title_preview(label + "x", limit).should eq(unit * (limit - 1) + "…")
      end
    end
  end

  it "returns the exact stored source only for a self-contained document" do
    with_store do |store|
      store.set_setting("notes", "legacy")
      Gori::Notes.load_with_source(store).last.should be_nil
      store.set_setting("notes.docs", "null")
      fallback, source = Gori::Notes.load_with_source(store)
      source.should be_nil
      fallback.texts.should eq(["legacy"])

      raw = %({ "notes": ["new"] })
      store.set_setting("notes.docs", raw)
      doc, source = Gori::Notes.load_with_source(store)
      source.should eq(raw)
      doc.texts.should eq(["new"])
    end
  end

  it "reads saved bodies and computes the same project revision as a fresh serialization" do
    with_store do |store|
      texts = ["", "제목\n" + "word 📝\t" * 4096, "a\b\f\r\n\t\"\\", %q("}],"cur":1), "tail\\"]
      entries = texts.map_with_index { |text, i| Gori::Notes::NoteEntry.new(2_i64 * i + 1, text) }
      raw = Gori::Notes.serialize(3, entries, Int64::MAX)
      store.set_setting("notes.docs", raw)
      doc, source, token = Gori::Notes.load_with_revision(store, "project")
      source.should eq(raw)
      doc.should eq(Gori::Notes::Doc.new(3, entries, Int64::MAX))
      doc.should eq(Gori::Notes.parse(raw))
      token.should eq(Gori::Notes.revision(doc, "project"))
      doc.notes.clear
      Gori::Notes.revision(doc, "project").should_not eq(token)
    end
  end

  it "applies the original normalization and legacy fallback before computing a revision" do
    with_store do |store|
      store.set_setting("notes", "legacy")
      raw = %({"cur":0,"next_id":3,"notes":[{"id":1,"text":"A"},{"id":2,"text":"B"}]})
      [
        raw, raw.sub("A", %q(\u0041)), raw.sub("B", %q(\/)), raw.sub("B", "\x7f"),
        raw.sub("A", "\xff"), raw.sub("B", "\n"), raw.sub("B", %q(\q)), raw + "junk",
        raw.sub(":0", ":01"), raw.sub(":0", ":2147483648"), raw.sub(":3", ":2"),
        raw.sub(":2", ":1"), raw.sub(":1", ":-1"), raw.sub(":2", ":9223372036854775807"),
        raw.sub(":3", ":9223372036854775808"), raw.sub(":3", ":0"), raw.sub("},{", "},,{"),
        raw.sub("}]}", "},]}"), raw.byte_slice(0, raw.bytesize - 1), %({"notes":["old"]}),
      ].each do |row|
        store.set_setting("notes.docs", row)
        expected = Gori::Notes.doc_from(row, "legacy")
        doc, source, token = Gori::Notes.load_with_revision(store, "p")
        doc.should eq(expected), row.inspect
        source.should eq(Gori::Notes.parse(row) ? row : nil), row.inspect
        token.should eq(Gori::Notes.revision(expected, "p")), row.inspect
      end
    end
  end

  describe "Doc#texts" do
    it "strips terminal control sequences from note bodies but preserves newlines/tabs and leaves stored text raw" do
      # `gori run notes` (and --all) print doc.texts straight to STDOUT. A note body carrying an
      # OSC "set window title" (ESC ] 0 ; … BEL) would drive the terminal — texts is the CLI
      # listing accessor, so it neutralizes the control bytes while keeping the note's own line
      # breaks/tabs. The STORED NoteEntry text must stay raw (persistence + TUI editing see it).
      esc = 27.chr # ESC 0x1B
      bel = 7.chr  # BEL 0x07
      raw = "line1#{esc}]0;INJECTED#{bel}\nline2\twith tab"
      entries = [Gori::Notes::NoteEntry.new(1_i64, raw)]
      doc = Gori::Notes::Doc.new(0, entries, 2_i64)

      out = doc.texts.first
      out.includes?(esc).should be_false # ESC stripped
      out.includes?(bel).should be_false # BEL stripped
      out.should contain("line1")
      out.should contain("INJECTED")   # payload text remains (defanged)
      out.should contain("\nline2")    # newline preserved (multi-line notes stay intact)
      out.should contain("\twith tab") # tab preserved

      doc.notes.first.text.should eq(raw) # stored entry untouched — round-trips raw for persistence
    end
  end

  it "counts LF boundaries including empty and unterminated editor lines" do
    ["", "\n", "\n\n", "가\r\n나\r", "a\nb", String.new(Bytes[255, 10])].each do |text|
      Gori::Notes.line_count(text).should eq(text.split('\n').size)
    end
  end

  it "keeps revision tokens compatible with the canonical document bytes" do
    doc = Gori::Notes.parse(%({"notes":["가","B"]})).not_nil!
    raw = Gori::Notes.serialize(doc.cur, doc.notes, doc.next_id)
    Gori::Notes.revision(doc, "project").should eq(Digest::SHA256.hexdigest("project:" + raw))
  end

  describe ".title" do
    it "does not request the detail line to return a title" do
      lines = ["", "# Title", "detail"].each
      Gori::Notes.title(lines).should eq("Title")
      lines.next.should eq("detail")
    end

    it "ignores closing hashes with trailing spaces and skips empty closed headings" do
      Gori::Notes.title("# 제목 ### \t").should eq("제목")
      Gori::Notes.title_and_detail("## ###  \n# Title\nbody").should eq({"Title", "body"})
      Gori::Notes.title("# C#  ").should eq("C#")
      Gori::Notes.title("# a # b").should eq("a # b")
      Gori::Notes.title("# a" + " " * 100_000 + "###").should eq("a")
    end

    # A note is Markdown (`export_basename` writes ".md"), so its first line is almost always
    # an ATX heading. The marker used to ride along into the TUI sub-tab chip, the `gori run
    # notes` listing, the MCP note title and the exported filename.
    it "drops a Markdown heading marker from the derived title" do
      Gori::Notes.title("# Demo engagement — recon notes\n\nbody").should eq("Demo engagement — recon notes")
      Gori::Notes.title("### Tooling cheatsheet").should eq("Tooling cheatsheet")
      Gori::Notes.title("   ## indented up to three spaces").should eq("indented up to three spaces")
      Gori::Notes.title("## closed atx ##").should eq("closed atx")
    end

    it "recognizes a leading BOM and Markdown line breaks without normalizing the body" do
      ["\r", "\n", "\r\n"].each do |br|
        body = "반품\r\nnext\rlast\n"
        text = "\uFEFF#{br}  ## 일정 ###{br}#{body}"
        Gori::Notes.title_and_detail(text).should eq({"일정", "반품"})
        Gori::Notes.title_and_detail(text.split('\n').each).should eq({"일정", "반품"})
        Gori::Notes.body(text).should eq(body)
      end
      Gori::Notes.body("\uFEFF# 제목").should eq("")
      ["\uFEFFplain\rbody", "\n\uFEFF# later\nbody", "  #tag\rbody"].each do |text|
        Gori::Notes.body(text).should eq(text)
      end
    end

    it "keeps a '#' that is not a heading marker" do
      # CommonMark needs a space (or end of line) after the hashes. An issue reference or a
      # hashtag on line one is the note's title, '#' and all — and seven hashes is not a
      # heading either.
      Gori::Notes.title("#1042 IDOR on /v1/users").should eq("#1042 IDOR on /v1/users")
      Gori::Notes.title("#recon notes").should eq("#recon notes")
      Gori::Notes.title("####### seven hashes").should eq("####### seven hashes")
      Gori::Notes.title("    # four spaces is an indented code block").should eq("# four spaces is an indented code block")
    end

    it "does not raise on a first line gori cannot decode" do
      # A note body is operator bytes (P7) — the MCP and CLI note tools hand this the raw
      # column. PCRE2 RAISES on invalid UTF-8 rather than failing to match, so the heading
      # test has to be gated on the line being decodable; an undecodable one takes the
      # pre-Markdown path and comes back for the caller's scrubber to handle.
      raw = String.new(Bytes[0x68, 0x69, 0x80, 0x0a, 0x78])
      Gori::Notes.title(raw).should eq(String.new(Bytes[0x68, 0x69, 0x80]))
      # Even when the undecodable byte follows what looks like a marker.
      hashed = String.new(Bytes[0x23, 0x20, 0x68, 0x69, 0x80])
      Gori::Notes.title(hashed).should eq(hashed)
    end

    it "falls through an empty heading to the next line with text" do
      # "#" alone titles nothing; the note is still named after its content rather than "".
      Gori::Notes.title("#\n\nthe actual first line").should eq("the actual first line")
      Gori::Notes.title("##   \nbody").should eq("body")
      Gori::Notes.title("#").should be_nil
    end
  end

  describe ".export_basename" do
    it "derives the filename from the note's title" do
      Gori::Notes.export_basename("My Note\nbody text", 0).should eq("My-Note.md")
      Gori::Notes.export_basename("  leading blank\n\nfirst real line", 0).should eq("leading-blank.md")
    end

    it "PRESERVES Korean/CJK titles instead of collapsing them to ASCII" do
      # The anti-regression against reaching for ProjectRegistry#slugify, which must emit an
      # ASCII directory slug and so hashes a non-ASCII name to project-<sha256>. A note titled
      # in Korean has to stay findable in a file listing.
      Gori::Notes.export_basename("인증 우회\n상세 내용", 0).should eq("인증-우회.md")
      Gori::Notes.export_basename("日本語のメモ", 0).should eq("日本語のメモ.md")
    end

    it "replaces path separators, so a title can never traverse" do
      Gori::Notes.export_basename("../../etc/passwd", 0).should eq("etc-passwd.md")
      Gori::Notes.export_basename("a/b\\c:d", 0).should eq("a-b-c-d.md")
      Gori::Notes.export_basename("re*port?<>|\"", 0).should eq("re-port.md")
    end

    # Windows opens `CON.md` as the console, whatever extension follows the device name.
    it "never proposes a Windows device name" do
      Gori::Notes.export_basename("con", 0).should eq("note-con.md")
      Gori::Notes.export_basename("Nul.v2", 0).should eq("note-Nul.v2.md")
      Gori::Notes.export_basename("# LPT1", 0).should eq("note-LPT1.md")
      Gori::Notes.export_basename("console", 0).should eq("console.md")
    end

    it "falls back to note-N when the title yields nothing usable" do
      # The index is the sub-tab position, matching NotesView::Note#label's "note N" — a bare
      # ".md" (hidden, nameless) must be impossible.
      Gori::Notes.export_basename("", 2).should eq("note-3.md")
      Gori::Notes.export_basename("   \n\t ", 0).should eq("note-1.md")
      Gori::Notes.export_basename("..", 4).should eq("note-5.md")
      Gori::Notes.export_basename(".", 0).should eq("note-1.md")
      Gori::Notes.export_basename("///", 0).should eq("note-1.md")
    end

    it "strips control bytes that can never reach a filename" do
      esc = 27.chr
      bel = 7.chr
      out = Gori::Notes.export_basename("ti#{esc}tle#{bel}x", 0)
      out.includes?(esc).should be_false
      out.includes?(bel).should be_false
      out.should eq("ti-tle-x.md")
    end

    it "caps the length in CHARACTERS with no trailing separator, and always ends in .md" do
      long = Gori::Notes.export_basename("a" * 200, 0)
      long.size.should eq(Gori::Notes::FILENAME_MAX_CHARS + 3) # + ".md"
      long.should end_with(".md")

      # A cut landing on a '-' must not leave one dangling before the extension.
      cut = Gori::Notes.export_basename("#{"b" * (Gori::Notes::FILENAME_MAX_CHARS - 1)} tail", 0)
      cut.should_not contain("-.md")
      cut.should end_with(".md")

      # The cap is chars, not bytes: 48 multi-byte chars stay 48 chars.
      cjk = Gori::Notes.export_basename("가" * 200, 0)
      cjk.should eq("#{"가" * Gori::Notes::FILENAME_MAX_CHARS}.md")
    end
  end
  # The id allocator is a HIGH-WATER MARK, and `merge` used to rebuild it from the surviving
  # notes alone — so a save could hand it BACK, and the next `create` re-minted an id an
  # earlier note had already used. That breaks the merge's own premise ("`mine` carry
  # cross-session-unique ids, so a peer's new note can't be mistaken for an edit of ours"):
  # the two notes with one id fold into one, and whichever text merged last wins.
  describe ".merge" do
    it "skips occupied ids when a surviving id wraps the allocator" do
      doc = Gori::Notes.parse(%({"notes":[{"id":1,"text":"one"}]})).not_nil!
      edits = [Gori::Notes::NoteEntry.new(2_i64, "two"), Gori::Notes::NoteEntry.new(Int64::MAX, "max")]
      merged = Gori::Notes.merge(doc, edits, Set(Int64).new, 1_i64, 2_i64)
      merged.next_id.should eq(3_i64)
    end

    it "never hands the id allocator back below what the persisted set already spent" do
      # Notes 2..4 were created and deleted by a peer, so nothing surviving carries their ids —
      # only `next_id` remembers them. This session opened before any of that and still counts
      # from 2.
      persisted = Gori::Notes::Doc.new(0, [Gori::Notes::NoteEntry.new(1_i64, "kept")], 5_i64)
      mine = [Gori::Notes::NoteEntry.new(1_i64, "kept, edited")]

      merged = Gori::Notes.merge(persisted, mine, Set(Int64).new, 1_i64, 2_i64)

      merged.notes.map(&.id).should eq([1_i64])
      merged.next_id.should eq(5_i64)
    end

    it "still advances past a surviving id the persisted allocator had not reached" do
      persisted = Gori::Notes::Doc.new(0, [Gori::Notes::NoteEntry.new(1_i64, "kept")], 2_i64)
      mine = [Gori::Notes::NoteEntry.new(1_i64, "kept"), Gori::Notes::NoteEntry.new(9_i64, "new")]
      Gori::Notes.merge(persisted, mine, Set(Int64).new, 9_i64, 10_i64).next_id.should eq(10_i64)
    end
  end

  it "never mutates a caller's revision snapshot during a successful write" do
    with_store do |store|
      empty = Gori::Notes.load(store)
      id = Gori::Notes.create(store, "first", expected: empty).not_nil!
      empty.should be_empty
      first = Gori::Notes.load(store)
      Gori::Notes.update(store, id, "next", expected: first).committed?.should be_true
      first.texts.should eq(["first"])
      second = Gori::Notes.load(store)
      Gori::Notes.delete(store, id, expected: second).committed?.should be_true
      second.texts.should eq(["next"])
    end
  end

  describe ".delete" do
    it "keeps the active note when deleting an earlier note, then selects its neighbour on deletion" do
      with_store do |store|
        store.set_setting(Gori::Notes::DOCS_KEY, %({"cur":1,"notes":["first","active","next","last"]}))
        doc = Gori::Notes.load(store)
        ids = doc.notes.map(&.id)
        [{ids[0], ids[1]}, {ids[1], ids[2]}, {ids[3], ids[2]}].each do |deleted, active|
          Gori::Notes.delete(store, deleted).should eq(Gori::Notes::Write::Committed)
          after = Gori::Notes.load(store)
          after.notes[after.cur].id.should eq(active)
        end
      end
    end
  end

  # `entity_links` rows are keyed by (Note, id), and nothing else ever reclaims them. Only the
  # TUI dropped a closed note's links, and it dropped them on the KEYPRESS — before the
  # document that removes the note had been written — so a refused save left the note alive
  # with its evidence links already destroyed. Both engine entry points do it after the commit
  # now, which also covers `gori run notes delete` and MCP `delete_note`.
  describe ".save_edits(background:)" do
    it "writes nothing over a note another session changed, and raises" do
      with_store do |store|
        id = Gori::Notes.create(store, "base").not_nil!
        Gori::Notes.update(store, id, "theirs")
        mine = [Gori::Notes::NoteEntry.new(id, "mine")]
        before = store.setting(Gori::Notes::DOCS_KEY)
        expect_raises(Gori::Notes::RevisionConflict) do
          Gori::Notes.save_edits(store, mine, Set(Int64).new, id, 9_i64, baseline: {id => "base"}, background: true)
        end
        store.setting(Gori::Notes::DOCS_KEY).should eq(before)
      end
    end

    it "does not close a note another session changed, nor drop its links" do
      with_store do |store|
        id = Gori::Notes.create(store, "base").not_nil!
        flow = store.insert_issue("i", Gori::Store::Severity::Low, nil, nil)
        store.add_link(Gori::Store::LinkOwnerKind::Note, id, Gori::Store::LinkRefKind::Flow, flow)
        Gori::Notes.update(store, id, "theirs")
        expect_raises(Gori::Notes::RevisionConflict) do
          Gori::Notes.save_edits(store, [] of Gori::Notes::NoteEntry, Set{id}, nil, 9_i64, baseline: {id => "base"}, background: true)
        end
        Gori::Notes.load(store).notes.map(&.text).should eq(["theirs"])
        store.list_links(Gori::Store::LinkOwnerKind::Note, id).size.should eq(1)
      end
    end

    it "keeps a note another session added beside the one it writes" do
      with_store do |store|
        id = Gori::Notes.create(store, "base").not_nil!
        Gori::Notes.create(store, "added elsewhere")
        mine = [Gori::Notes::NoteEntry.new(id, "mine")]
        result = Gori::Notes.save_edits(store, mine, Set(Int64).new, id, 9_i64, baseline: {id => "base"}, background: true)
        result.not_nil!.copies.should be_empty
        Gori::Notes.load(store).notes.map(&.text).should eq(["mine", "added elsewhere"])
      end
    end
  end

  describe "link cleanup" do
    it "drops a deleted note's links once the write has committed" do
      with_store do |store|
        id = Gori::Notes.create(store, "evidence").not_nil!
        store.add_link(Gori::Store::LinkOwnerKind::Note, id, Gori::Store::LinkRefKind::Flow, 7_i64)
        store.list_links(Gori::Store::LinkOwnerKind::Note, id).size.should eq(1)

        Gori::Notes.delete(store, id).should eq(Gori::Notes::Write::Committed)
        store.list_links(Gori::Store::LinkOwnerKind::Note, id).should be_empty
      end
    end

    it "drops them for a whole-session save that closed the note, and leaves a survivor's alone" do
      with_store do |store|
        closed = Gori::Notes.create(store, "closing").not_nil!
        kept = Gori::Notes.create(store, "keeping").not_nil!
        store.add_link(Gori::Store::LinkOwnerKind::Note, closed, Gori::Store::LinkRefKind::Flow, 7_i64)
        store.add_link(Gori::Store::LinkOwnerKind::Note, kept, Gori::Store::LinkRefKind::Flow, 8_i64)

        merged = Gori::Notes.save(store, [Gori::Notes::NoteEntry.new(kept, "keeping")],
          Set{closed}, kept, 3_i64).not_nil!
        merged.notes.map(&.id).should eq([kept])

        store.list_links(Gori::Store::LinkOwnerKind::Note, closed).should be_empty
        store.list_links(Gori::Store::LinkOwnerKind::Note, kept).size.should eq(1)
      end
    end
  end

  # `gori run notes update --append` (#1388): the join happens against the text the write
  # transaction read, on a line of its own.
  describe ".update(append:)" do
    it "appends on a new line, and replaces without the flag" do
      with_store do |store|
        id = Gori::Notes.create(store, "first").not_nil!
        Gori::Notes.update(store, id, "second", append: true).committed?.should be_true
        Gori::Notes.load(store).notes.first.text.should eq("first\nsecond")
        Gori::Notes.update(store, id, "only").committed?.should be_true
        Gori::Notes.load(store).notes.first.text.should eq("only")
        Gori::Notes.update(store, 999_i64, "x", append: true).missing?.should be_true
      end
    end

    it "does not double a newline the note already ends with, nor lead an empty note with one" do
      Gori::Notes.appended("a\n", "b").should eq("a\nb")
      Gori::Notes.appended("", "b").should eq("b")
    end
  end
end

describe "Gori::Notes.parse with out-of-range numbers" do
  it "reads a cur or id past Int32/Int64 without raising" do
    doc = Gori::Notes.parse(%({"cur":9223372036854775807,"notes":[{"id":9223372036854775807,"text":"a"},"b"]})).not_nil!
    doc.notes.size.should eq(2)
    Gori::Notes.parse(%({"notes":[{"id":9223372036854775806,"text":"a"},"b","c"]})).not_nil!.notes.size.should eq(3)
  end

  it "returns an unused id that addresses the new note when the stored counter is full" do
    with_store do |store|
      store.set_setting(Gori::Notes::DOCS_KEY, %({"cur":0,"notes":[{"id":9223372036854775807,"text":"original"},{"id":1,"text":"another"}],"next_id":9223372036854775807}))
      id = Gori::Notes.create(store, "new").not_nil!
      id.should be > 0
      Gori::Notes.update(store, id, "edited").should eq(Gori::Notes::Write::Committed)
      Gori::Notes.load(store).texts.should eq(["original", "another", "edited"])
      Gori::Notes.delete(store, id).should eq(Gori::Notes::Write::Committed)
      Gori::Notes.load(store).texts.should eq(["original", "another"])
    end
  end

  it "keeps explicit ids and gives mixed legacy and duplicate notes stable distinct identities" do
    raw = %({"cur":3,"notes":["legacy",{"id":1,"text":"owner"},{"id":1,"text":"duplicate"},{"text":"unnumbered"},{"id":0,"text":"zero"},{"id":-1,"text":"negative"},{"id":5,"text":"later"}]})
    with_store do |store|
      store.set_setting(Gori::Notes::DOCS_KEY, raw)
      doc = Gori::Notes.load(store)
      ids = doc.notes.map(&.id)
      ids.uniq.size.should eq(ids.size)
      [ids[0], ids[2], ids[3]].all?(&.positive?).should be_true
      ids[4..5].should eq([0_i64, -1_i64])
      ids[1].should eq(1_i64)
      ids.last.should eq(5_i64)
      doc.cur.should eq(3)
      store.setting(Gori::Notes::DOCS_KEY).should eq(raw)
      owner = Gori::Store::LinkOwnerKind::Note
      store.add_link(owner, ids[1], Gori::Store::LinkRefKind::Flow, 7_i64)
      Gori::Notes.update(store, ids[2], "recovered").should eq(Gori::Notes::Write::Committed)
      saved = Gori::Notes.load(store)
      saved.notes.map(&.id).should eq(ids)
      saved.texts.should eq(["legacy", "owner", "recovered", "unnumbered", "zero", "negative", "later"])
      Gori::Notes.delete(store, ids[2]).should eq(Gori::Notes::Write::Committed)
      store.list_links(owner, ids[1]).size.should eq(1)
    end
  end
end

describe Gori::Notes::RevisionConflict do
  it "checks the snapshot inside each write and leaves newer edits intact" do
    with_store do |store|
      empty = Gori::Notes.load(store)
      id = Gori::Notes.create(store, "first", expected: empty).not_nil!
      first = Gori::Notes.load(store)
      Gori::Notes.update(store, id, "second", append: true, expected: first).committed?.should be_true
      expect_raises(Gori::Notes::RevisionConflict) { Gori::Notes.create(store, "first", expected: empty) }
      expect_raises(Gori::Notes::RevisionConflict) { Gori::Notes.update(store, id, "second", append: true, expected: first) }
      expect_raises(Gori::Notes::RevisionConflict) { Gori::Notes.delete(store, id, expected: first) }
      Gori::Notes.load(store).texts.should eq(["first\nsecond"])
    end
  end
end

describe Gori::Notes do
  it "keeps title and body handling aligned at the ATX indentation limit" do
    ["body", "한글", "\t# h", "    # h", "# \xff"].each do |line|
      Gori::Notes.body_offset(line + "\nrest").should eq(0)
    end
    Gori::Notes.body("   # title\r\n한글").should eq("한글")
    Gori::Notes.title(" # title ###\rnext").should eq("title")
  end
end

describe Gori::Notes do
  it "caps sanitized names after leading punctuation and drops a separator at the cut" do
    title = "# ..//-" + "한" * 47 + " /:→rest"
    Gori::Notes.export_basename(title, 0).should eq("한" * 47 + ".md")
    Gori::Notes.export_basename("# ... /NUL.txt", 0).should eq("note-NUL.txt.md")
  end
end

describe Gori::Notes do
  it "keeps escaped characters and revision bytes across word boundaries in long stored lines" do
    with_store do |store|
      entries = Array.new(24) do |i|
        Gori::Notes::NoteEntry.new(i.to_i64 + 1, ("a" * i + "한글\"\\\n\t" + "😀" * 50) * 3)
      end
      raw = Gori::Notes.serialize(0, entries, 25_i64)
      store.set_setting("notes.docs", raw)
      doc, source, token = Gori::Notes.load_with_revision(store, "local")
      source.should eq(raw)
      doc.notes.should eq(entries)
      token.should eq(Gori::Notes.revision(doc, "local"))
    end
  end
end

describe Gori::Notes do
  it "keeps the strict snapshot flag tied to canonical IDs and decoded contents" do
    with_store do |store|
      text = "a\n" + "한\t\"b\\c\r\n" * 128 + "z" * 4096
      raw = Gori::Notes.serialize(0, [Gori::Notes::NoteEntry.new(Int64::MAX - 1, text)], Int64::MAX)
      store.set_setting("notes.docs", raw)
      doc, source, revision, canonical = Gori::Notes.load_snapshot(store, "p")
      canonical.should be_true
      doc.notes.first.text.should eq(text)
      source.should eq(raw)
      revision.should eq(Gori::Notes.revision(doc, "p"))

      [raw.sub("9223372036854775807", "9223372036854775808"), raw.sub(":0", ":00"),
       raw.sub("a", %q(\u0061)), raw.sub("a", "\xff"), raw.sub("a", "\u007f"), raw + " "].each do |row|
        store.set_setting("notes.docs", row)
        parsed, _, token, strict = Gori::Notes.load_snapshot(store, "p")
        strict.should be_false
        parsed.should eq(Gori::Notes.doc_from(row, nil))
        token.should eq(Gori::Notes.revision(parsed, "p"))
      end
    end
  end

  it "shares ATX boundaries across stored strings and live lines" do
    ["", " ", "   ", "    ", "\t"].each do |prefix|
      [1, 6, 7].each do |count|
        ["", " ", "\t", "\f", "\u00a0"].each do |separator|
          first = prefix + "#" * count + separator + "제목"
          heading = prefix.bytesize <= 3 && prefix != "\t" && count <= 6 && separator.in?(" ", "\t")
          text = "\uFEFF\r\n" + first + "\r\nbody\rnext"
          result = {heading ? "제목" : first.strip, "body"}
          Gori::Notes.title_and_detail(text).should eq(result)
          Gori::Notes.title_and_detail(text.each_line).should eq(result)
          Gori::Notes.body(text).should eq(heading ? "body\rnext" : text)
        end
      end
    end
    Gori::Notes.body_offset("# bad\xff\nbody").should eq(0)
    Gori::Notes.title_and_detail("#\r\r\n# name\r\r\nline").should eq({"name", "line"})
  end
end

describe "Notes.parse stored rows" do
  it "agrees with the general reader on exact rows and rejects truncated input" do
    texts = ["", "A\r\nB\t\"\\", "x\0z", "한글", "🙂", "A\x7f", "\r" * 65]
    entries = texts.map_with_index { |text, i| Gori::Notes::NoteEntry.new(2_i64*i + 1, text) }
    raw = Gori::Notes.serialize(2, entries, Int64::MAX)
    Gori::Notes.parse(raw).should eq(Gori::Notes::Doc.new(2, entries, Int64::MAX))
    Gori::Notes.parse(raw).should eq(Gori::Notes.parse(" " + raw))
    Gori::Notes.parse(raw.rchop).should be_nil
    Gori::Notes.parse(raw + "?").should be_nil
  end

  it "still repairs repeated IDs and retains out-of-order and older notes" do
    raw = %({"cur":0,"next_id":6,"notes":[{"id":5,"text":"first"},{"id":5,"text":"second"},{"id":1,"text":"third"}]})
    doc = Gori::Notes.parse(raw).not_nil!
    doc.notes.map(&.id).should eq([5, 6, 1])
    doc.next_id.should eq(7)
    Gori::Notes.parse(%({"notes":["legacy"]})).not_nil!.texts.should eq(["legacy"])
  end
end
