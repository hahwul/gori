require "json"
require "digest/sha256"
require "./project_registry"
require "./ascii_bytes"
require "./utf8"
require "./store"
require "./issues_export" # Issues::Export.scrub_controls — the shared terminal-safety helper

module Gori
  # Shared reader/writer for the Notes tab's persisted documents. The TUI
  # `Tui::NotesView` and the headless `gori run notes` CLI both go through here,
  # so the on-disk layout has a single source of truth.
  #
  # Layout: a JSON document set lives in the project settings KV under
  # "notes.docs" — {"cur":Int32, "notes":[{"id":Int64,"text":String}, ...],
  # "next_id":Int64}. A project written by the pre-multi (single-note) build instead
  # has a plain-text body under the legacy "notes" key; `load` migrates that into a
  # one-note set on read. It never writes the legacy key back (it's left untouched).
  module Notes
    DOCS_KEY   = "notes.docs" # JSON note set (see above)
    LEGACY_KEY = "notes"      # pre-multi single plain-text note

    # One persisted note document with a stable id (used by entity_links).
    record NoteEntry, id : Int64, text : String

    # A parsed note set: `cur` is the active sub-tab index (0-based).
    record Doc, cur : Int32, notes : Array(NoteEntry), next_id : Int64 do
      def empty? : Bool
        notes.empty?
      end

      def size : Int32
        notes.size
      end

      # Note bodies in tab order, sanitized for terminal display — this is the CLI listing
      # accessor (`gori run notes` prints these straight to STDOUT). Control characters a TTY
      # would treat as escape sequences (ESC/BEL/OSC/CSI, other C0/C1) are stripped while
      # newlines/tabs are preserved, so a note body carrying an OSC "set window title" /
      # clipboard-write can't drive the terminal. The stored NoteEntry text is left untouched,
      # so persistence and TUI editing still see the raw bytes.
      def texts : Array(String)
        notes.map { |n| Issues::Export.scrub_controls(n.text) }
      end

      # The stable id at sub-tab position `idx`, or nil when there is no such position.
      # Array#[]? counts a negative index from the end.
      def note_id(idx : Int32) : Int64?
        return nil if idx < 0
        notes[idx]?.try(&.id)
      end
    end

    # Load the persisted note set, applying the legacy-key fallback. Returns an
    # empty Doc (no texts) when the project has never had a note saved.
    def self.load(store : Store) : Doc
      load_with_source(store).first
    end

    # Only a successfully parsed DOCS_KEY can stand in for the whole document
    # on a later read. A missing or malformed row also depends on LEGACY_KEY.
    def self.load_with_source(store : Store) : {Doc, String?}
      doc, raw, _ = read_stored(store)
      {doc, raw}
    end

    # Compute the revision before handing out the mutable entries. Only the
    # exact format written by serialize can supply the revision bytes directly.
    def self.load_with_revision(store : Store, project_id : String) : {Doc, String?, String}
      doc, raw, token, _ = load_snapshot(store, project_id)
      {doc, raw, token}
    end

    # A successful StoredReader pass also guarantees valid UTF-8 and
    # strictly increasing IDs. These guarantees apply only to the document
    # as read, and must not be used after an edit.
    def self.load_snapshot(store : Store, project_id : String) : {Doc, String?, String, Bool}
      doc, raw, canonical = read_stored(store)
      token = canonical && raw ? revision_bytes(raw, project_id) : revision(doc, project_id)
      {doc, raw, token, canonical}
    end

    private def self.read_stored(store : Store) : {Doc, String?, Bool}
      if raw = store.setting(DOCS_KEY)
        if doc = StoredReader.new(raw).read
          return {doc, raw, true}
        elsif doc = parse_json(raw)
          return {doc, raw, false}
        end
      end
      {doc_from(nil, store.setting(LEGACY_KEY)), nil, false}
    end

    # A document build from the two raw rows `load` reads, with the same legacy fallback.
    # Split out of `load` so the TRANSACTIONAL mutators below can rebuild the doc from the
    # blob the store handed them inside the write transaction (see `Store#mutate_setting`)
    # rather than from a second, racy read.
    def self.doc_from(raw : String?, legacy : String?) : Doc
      if raw && (doc = parse(raw))
        return doc
      end
      if legacy && !legacy.empty?
        return Doc.new(0, [NoteEntry.new(1_i64, legacy)], 2_i64)
      end
      Doc.new(0, [] of NoteEntry, 1_i64)
    end

    # What a transactional mutation did. Three outcomes, and the middle one is why this is
    # not a Bool: "no note with that id" is a DETERMINISTIC refusal the caller must report as
    # such, while `Busy` is transient and retryable (an agent that retries the first loops
    # forever, the split `SessionSlots` documents for the same reason).
    enum Write
      Committed
      Missing
      Busy
    end

    # ── transactional mutators ────────────────────────────────────────────────
    #
    # The note set is ONE settings row holding the whole document, so every edit is a
    # read-modify-write. Done as two statements it loses a peer's notes: both processes read
    # the same set, both append one note, both commit — and the second commit's document
    # never contained the first's row. MEASURED at 103 of 200 surviving across two `gori mcp`
    # processes, every call reporting success. `Store#mutate_setting` puts the read and the
    # write inside one `BEGIN IMMEDIATE`, which is the whole fix; these four wrappers are what
    # make the surfaces use it.
    #
    # The blocks below run on the writer fiber and touch nothing but their arguments — see
    # `Store#mutate_setting` for that contract. `legacy` is read BEFORE the transaction on
    # purpose: gori never WRITES the legacy key, so its value cannot move under us, and
    # reading it from inside the block would need a second statement on the writer's
    # connection for a row that is absent in every project written this decade.

    class RevisionConflict < Exception
    end

    # Only the registry's own gori.db owns the directory's ID. Two standalone
    # files in one directory must stay distinct, even when opened through aliases.
    def self.project_id(project : Project) : String
      path = Paths.canonical_file(project.db_path)
      if File.basename(path) == Project::DB_FILE && File.dirname(File.dirname(path)) == Paths.canonical_file(Paths.projects_dir)
        registered = Project.new(project.name, path)
        if id = ProjectRegistry.new(Paths.projects_dir).id_of(registered)
          return id if id.matches?(/\A[0-9a-f]{8}\z/i)
        end
      end
      "db:#{Digest::SHA256.hexdigest(path)}"
    end

    # A revision covers the whole note set, including the selection and next ID.
    # Keep the CLI wire format so a reader on either surface can guard a write.
    def self.revision(doc : Doc, project_id : String) : String
      revision_bytes(serialize(doc.cur, doc.notes, doc.next_id), project_id)
    end

    private def self.revision_bytes(bytes : String, project_id : String) : String
      Digest::SHA256.new.update(project_id).update(":").update(bytes).hexfinal
    end

    def self.expected(doc : Doc, project_id : String, revision : String?) : Doc?
      return unless revision
      raise RevisionConflict.new unless revision == self.revision(doc, project_id)
      doc
    end

    # Compare the caller's snapshot under the same write lock as the edit. A
    # conflict returns nil to the writer and is raised on the caller's fiber.
    # doc_from parses a private array on each invocation. The edit can change
    # it in place without mutating the caller's snapshot or copying all rows.
    private def self.mutate_docs(store : Store, expected : Doc?, &edit : Doc -> String?) : Bool
      legacy = store.setting(LEGACY_KEY)
      stale = false
      committed = store.mutate_setting(DOCS_KEY) do |raw|
        doc = doc_from(raw, legacy)
        if expected && expected != doc
          stale = true
          nil
        else
          edit.call(doc)
        end
      end
      raise RevisionConflict.new if stale
      committed
    end

    # Append one note and return its id, or nil when the store did not commit. The id is
    # minted from the set as it exists INSIDE the transaction, so two processes appending at
    # once get two different ids and both notes survive.
    def self.create(store : Store, text : String, *, expected : Doc? = nil) : Int64?
      created = nil.as(Int64?)
      committed = mutate_docs(store, expected) do |doc|
        id = doc.next_id
        notes = doc.notes << NoteEntry.new(id, text)
        created = id
        # `&+`, here and at every id step: a stored id at Int64::MAX (a foreign or hand-edited
        # row) made each of them raise, so the notes could be neither read nor saved.
        serialize(notes.size - 1, notes, id &+ 1)
      end
      committed ? created : nil
    end

    # Replace one note's text. `Missing` when the id is not in the set the transaction read —
    # which is the authoritative one, so a note a peer deleted a moment ago reports Missing
    # rather than being silently resurrected by our stale copy.
    #
    # `append:` adds `text` after the note's current text, on a line of its own (`gori run notes
    # update --append`, #1388). It is joined HERE, against the text the transaction read, so an
    # edit a peer made a moment ago is appended to rather than overwritten by our older copy.
    def self.update(store : Store, id : Int64, text : String, *, append : Bool = false, expected : Doc? = nil) : Write
      found = false
      committed = mutate_docs(store, expected) do |doc|
        idx = doc.notes.index { |n| n.id == id }
        if idx
          found = true
          notes = doc.notes
          notes[idx] = NoteEntry.new(id, append ? appended(notes[idx].text, text) : text)
          serialize(doc.cur, notes, doc.next_id)
        end
      end
      return Write::Busy unless committed
      found ? Write::Committed : Write::Missing
    end

    # `text` after `existing`, starting a new line unless `existing` is empty or already ends one.
    def self.appended(existing : String, text : String) : String
      return text if existing.empty?
      existing.ends_with?('\n') ? existing + text : "#{existing}\n#{text}"
    end

    # Keep the active note, or select its next neighbour (previous for the last note).
    def self.delete(store : Store, id : Int64, *, expected : Doc? = nil) : Write
      found = false
      committed = mutate_docs(store, expected) do |doc|
        idx = doc.notes.index { |n| n.id == id }
        if idx
          found = true
          notes = doc.notes
          notes.delete_at(idx)
          cur = doc.cur
          cur -= 1 if idx < cur
          serialize(cur.clamp(0, {notes.size - 1, 0}.max), notes, doc.next_id)
        end
      end
      return Write::Busy unless committed
      return Write::Missing unless found
      drop_links(store, [id])
      Write::Committed
    end

    # The `entity_links` a note owned, dropped once the note itself is GONE FROM DISK. Owner
    # rows are keyed by (Note, id) and nothing else ever reclaims them, so a note deleted
    # anywhere but the TUI used to leave its evidence links behind for the life of the
    # project. AFTER the commit, never before: `Tui::NotesController` dropped them the moment
    # a tab was closed, so a save the writer then refused left the note alive on disk with its
    # links already destroyed — the operator's evidence gone to a write that did not happen.
    private def self.drop_links(store : Store, ids : Enumerable(Int64)) : Nil
      ids.each { |id| store.delete_links_for_owner(Store::LinkOwnerKind::Note, id) }
    end

    # `merge` applied to the persisted set INSIDE the write transaction, for the two surfaces
    # that hold a whole session's worth of notes (the TUI's Notes tab, `gori run notes`).
    # Returns the merged document as committed, or nil when the store did not commit.
    #
    # This is the same reconciliation those surfaces already do; what changes is WHERE the
    # `persisted` argument comes from. Re-reading it just before `set_setting` — which is
    # what they do today — still merges against a set a peer can replace between the read and
    # the write, and the merge's whole promise is that a peer's note is kept.
    def self.save(store : Store, mine : Array(NoteEntry), deleted : Set(Int64),
                  cur_id : Int64?, next_id : Int64) : Doc?
      save_edits(store, mine, deleted, cur_id, next_id).try(&.doc)
    end

    # `raw` is the text `doc` was committed as. `rebased` means another writer's document was
    # underneath, so `doc` holds more than the caller's own list and edits.
    record SaveResult, doc : Doc, copies : Hash(Int64, Int64), kept : Int32, raw : String, rebased : Bool do
      # Another writer changed a note this save writes or closes.
      def conflict? : Bool
        kept > 0 || !copies.empty?
      end
    end

    # A session supplies the persisted text it edited. Compare it inside the same
    # transaction that writes the document, and keep both versions when it changed. `known` is
    # a row this session already parsed: parsing the whole set was most of every save, and the
    # row is still that one unless another writer got there first.
    #
    # `background` is a save the operator did not ask for. It never waits for another process's
    # lock, and where another writer changed a note it would write or close, it writes nothing
    # and raises `RevisionConflict`: a second copy of a note is for the operator to ask for.
    def self.save_edits(store : Store, mine : Array(NoteEntry), deleted : Set(Int64),
                        cur_id : Int64?, next_id : Int64, *, baseline : Hash(Int64, String)? = nil,
                        known : {String, Doc}? = nil, background : Bool = false) : SaveResult?
      legacy = store.setting(LEGACY_KEY)
      result = nil.as(SaveResult?)
      removed = Set(Int64).new
      refused = false
      committed = store.mutate_setting(DOCS_KEY, known: known.try(&.[0]), wait: !background) do |raw|
        mine_still = known if known && raw && raw.same?(known[0])
        before = mine_still ? mine_still[1] : doc_from(raw, legacy)
        copies = {} of Int64 => Int64
        edits = baseline && !mine.empty? ? preserve_conflicts(before, mine, baseline, next_id, copies) : mine
        current = cur_id.try { |id| copies[id]? || id }
        kept = pending_deletes(before, deleted, baseline, removed)
        doc = merge(before, edits, removed, current, next_id)
        fresh = serialize(doc.cur, doc.notes, doc.next_id)
        result = saved = SaveResult.new(doc, copies, kept, fresh, rebased: mine_still.nil?)
        refused = background && saved.conflict?
        fresh unless refused
      end
      return nil unless committed
      raise RevisionConflict.new if refused
      drop_links(store, removed)
      result
    end

    # Check closes under the same lock as edits. A stale tab cannot consent
    # to deleting text it never showed. Only committed removals lose links.
    private def self.pending_deletes(before : Doc, deleted : Set(Int64), baseline : Hash(Int64, String)?,
                                     removed : Set(Int64)) : Int32
      return 0 if deleted.empty?
      kept = 0
      before.notes.each do |note|
        next unless deleted.includes?(note.id)
        if baseline && baseline[note.id]? != note.text
          kept += 1
        else
          removed << note.id
        end
      end
      kept
    end

    private def self.preserve_conflicts(before : Doc, mine : Array(NoteEntry),
                                        baseline : Hash(Int64, String), next_id : Int64,
                                        copies : Hash(Int64, Int64)) : Array(NoteEntry)
      latest = before.notes.to_h { |note| {note.id, note.text} }
      used = nil.as(Set(Int64)?)
      candidate = {before.next_id, next_id, 1_i64}.max
      mine.map do |note|
        disk = latest[note.id]?
        next note if disk == baseline[note.id]? || disk == note.text
        occupied = used ||= latest.keys.to_set.tap { |ids| mine.each { |n| ids << n.id } }
        candidate = available_id(candidate, occupied)
        occupied << candidate
        copies[note.id] = candidate
        NoteEntry.new(candidate, note.text)
      end
    end

    # Parse the JSON document set; nil on malformed data so callers can fall back.
    def self.parse(raw : String) : Doc?
      # TUI reloads and peer edits read the same stored format as load.
      StoredReader.new(raw).read || parse_json(raw)
    end

    private def self.parse_json(raw : String) : Doc?
      # Read the root through `as_h?` rather than indexing the JSON::Any directly:
      # `JSON::Any#[]?` RAISES a bare Exception ("Expected Hash for #[]?") when the
      # root is valid JSON that is not an object (`[]`, `42`, `null`), which the
      # `JSON::ParseException` rescue below does not catch. A corrupt or externally
      # written "notes.docs" row would then escape as a backtrace out of `gori run
      # notes`, and re-raise every TUI tick until the tick-error breaker exits.
      doc = JSON.parse(raw).as_h?
      return nil unless doc
      arr = doc["notes"]?.try(&.as_a?)
      return nil unless arr
      cur = doc["cur"]?.try(&.as_i64?).try(&.clamp(0, Int32::MAX).to_i32) || 0
      next_id = doc["next_id"]?.try(&.as_i64?) || 0_i64
      entries, next_id = read_entries(arr, next_id)
      Doc.new(cur, entries, next_id)
    rescue JSON::ParseException
      nil
    end

    # Reserve stored ids before numbering legacy entries. The first explicit owner keeps
    # its id (and its evidence links), even when a legacy entry precedes it in the array.
    private def self.read_entries(arr : Array(JSON::Any), next_id : Int64) : {Array(NoteEntry), Int64}
      used = Set(Int64).new
      ids = arr.map do |value|
        id = value.as_h?.try(&.["id"]?).try(&.as_i64?)
        id if id && used.add?(id)
      end
      candidate = 1_i64
      entries = arr.map_with_index do |value, i|
        if id = ids[i]
          candidate = {candidate, id &+ 1}.max
        else
          id = available_id(candidate, used)
          used << id
          candidate = id == Int64::MAX ? 1_i64 : id + 1
        end
        text = value.as_h?.try(&.["text"]?).try(&.as_s?) || value.as_s? || ""
        NoteEntry.new(id, text)
      end
      {entries, available_id({candidate, next_id}.max, used)}
    end

    # A stored high-water mark can equal an existing id at Int64::MAX. Wrap only
    # when needed, skipping occupied ids so a new note can be addressed on its own.
    private def self.available_id(candidate : Int64, used : Set(Int64)) : Int64
      candidate = {candidate, 1_i64}.max
      while used.includes?(candidate)
        candidate = candidate == Int64::MAX ? 1_i64 : candidate + 1
      end
      candidate
    end

    # Read the common output of serialize without a JSON tree. The first
    # escape in a JSON string sends the rest of it through a character buffer,
    # even for megabytes of plain text after a title and its newline.
    #
    # Every successful read must serialize back to the same bytes. A different
    # layout, an ID needing repair or any unfamiliar escape goes through parse,
    # which also handles legacy documents and malformed input.
    private struct StoredReader
      @pos = 0

      def initialize(@raw : String)
      end

      def read : Doc?
        return unless take(%({"cur":)) && Utf8.valid?(@raw.to_slice)
        cur = number || return
        return unless cur <= Int32::MAX && take(%(,"next_id":))
        next_id = number || return
        return unless next_id > 0 && take(%(,"notes":[))
        notes = entries(next_id) || return
        Doc.new(cur.to_i, notes, next_id) if @pos == @raw.bytesize
      end

      private def entries(next_id : Int64) : Array(NoteEntry)?
        notes = [] of NoteEntry
        previous = 0_i64
        until take("]}")
          return unless notes.empty? || take(",")
          return unless take(%({"id":))
          id = number || return
          # Increasing IDs below the high-water mark need no renumbering.
          return unless previous < id < next_id && take(%(,"text":"))
          text = body || return
          return unless take("}")
          notes << NoteEntry.new(id, text)
          previous = id
        end
        notes
      end

      private def take(literal : String) : Bool
        return false unless @raw.to_slice[@pos, literal.bytesize]? == literal.to_slice
        @pos += literal.bytesize
        true
      end

      # Accumulate decimal digits without allocating a string for each
      # ID. Check the next digit before multiplying so overflow and
      # noncanonical spellings still go through the regular JSON reader.
      private def number : Int64?
        start = @pos
        value = 0_i64
        while (b = @raw.byte_at?(@pos)) && 0x30 <= b <= 0x39
          digit = b - 0x30
          return if value > (Int64::MAX - digit) // 10
          value = value * 10 + digit
          @pos += 1
        end
        return if @pos == start || (@pos - start > 1 && @raw.byte_at(start) == '0'.ord)
        value
      end

      # Copy the runs between escapes in bulk. Leave Unicode escapes and
      # noncanonical spellings (including an unescaped DEL) to the JSON reader.
      private def body : String?
        start = @pos
        buffer = nil
        bytes = @raw.to_slice
        while b = @raw.byte_at?(@pos)
          case b
          when '"'
            last = @pos
            @pos += 1
            return @raw.byte_slice(start, last - start) unless buffer
            buffer.write @raw.to_slice[start, last - start]
            return buffer.to_s
          when '\\'
            escaped = @raw.byte_at?(@pos + 1) || return
            decoded = unescape(escaped) || return
            # The next quote is only a capacity hint. An escaped quote
            # may shorten the estimate but never ends the read early.
            buffer ||= begin
              stop = @raw.byte_index('"', @pos + 2) || @pos
              String::Builder.new((stop - start).clamp(64, 1024 * 1024))
            end
            buffer.write @raw.to_slice[start, @pos - start]
            buffer.write_byte(decoded)
            @pos += 2
            start = @pos
          when .<(0x20), 0x7f
            return
          else
            # Consecutive escapes stay on the byte path. Only look
            # ahead when an ordinary string run has actually begun.
            @pos = AsciiBytes.json_string_stop(bytes, @pos + 1)
          end
        end
        nil
      end

      private def unescape(byte : UInt8) : UInt8?
        case byte
        when '"', '\\' then byte
        when 'n'       then '\n'.ord.to_u8
        when 'r'       then '\r'.ord.to_u8
        when 't'       then '\t'.ord.to_u8
        when 'b'       then '\b'.ord.to_u8
        when 'f'       then '\f'.ord.to_u8
        end
      end
    end

    # Serialize a note set back to the "notes.docs" JSON value.
    def self.serialize(cur : Int32, notes : Array(NoteEntry), next_id : Int64) : String
      # Sized up front, with room for the escapes of ordinary prose: growing a buffer by
      # doubling left as many bytes behind as the set holds.
      size = notes.sum(0_i64) { |n| n.text.bytesize.to_i64 + 48 }
      String.build((size + size // 16 + 64).clamp(0, Int32::MAX // 2).to_i) do |io|
        JSON.build(io) do |j|
          j.object do
            j.field "cur", cur
            j.field "next_id", next_id
            j.field "notes" do
              j.array do
                notes.each do |n|
                  j.object do
                    j.field "id", n.id
                    j.field "text", n.text
                  end
                end
              end
            end
          end
        end
      end
    end

    # Reconcile THIS session's notes with the currently-persisted set before a save,
    # so two TUI sessions open on the same project don't clobber each other's notes.
    # `persisted` is re-read at save time; `mine` is the notes this session CHANGED (id → text),
    # never its whole loaded set — every entry is an edit that wins, so passing an untouched,
    # stale copy reverts a peer's edit to that note (#1415; see `Tui::NotesView#save`);
    # `deleted` is the ids this session closed. Merge rules (per-note last-writer-wins,
    # keyed by the stable id):
    #   - a persisted note THIS session also has  → this session's text (an edit)
    #   - a persisted note only the PEER has      → kept (was silently dropped before)
    #   - a persisted note THIS session deleted   → dropped
    #   - a note only THIS session has (new)      → appended
    # (`mine` carry cross-session-unique ids, so a peer's new note can't be mistaken
    # for an edit of ours.) next_id advances past every surviving id AND never below the
    # persisted allocator — see the comment at the return.
    #
    # The active note arrives as `cur_id`, a STABLE ID, not as an index. The merged order is
    # the persisted one (minus this session's deletes) with this session's new notes appended,
    # which is NOT the caller's own list order — so an index meant "my note #2" and landed on
    # whatever the merge happened to put there. Two ways that bit: a peer adding a note ahead
    # of ours parked the persisted `cur` on the PEER's note instead of the one being typed in,
    # and `gori run notes delete 1` left `cur` on its old number, i.e. one note further down
    # than the one that was active. An id cannot drift. Unresolvable (a peer deleted it) → 0.
    def self.merge(persisted : Doc, mine : Array(NoteEntry), deleted : Set(Int64),
                   cur_id : Int64?, next_id : Int64) : Doc
      mine_by_id = {} of Int64 => String
      mine.each { |n| mine_by_id[n.id] = n.text }
      result = [] of NoteEntry
      seen = Set(Int64).new
      persisted.notes.each do |p|
        next if deleted.includes?(p.id)
        result << NoteEntry.new(p.id, mine_by_id[p.id]? || p.text)
        seen << p.id
      end
      mine.each do |n|
        next if deleted.includes?(n.id) || seen.includes?(n.id)
        result << n
        seen << n.id
      end
      max_id = result.max_of?(&.id) || 0_i64
      cur = cur_id.try { |id| result.index { |n| n.id == id } } || 0
      # `persisted.next_id` is part of the max, and leaving it out let a save hand the
      # allocator BACK. It is a high-water mark, not a function of the surviving notes: a peer
      # that created notes 2..4 and closed them again leaves 5 on disk with only note 1 alive,
      # so a session that opened before any of that (and still counts from 2) rebuilt the mark
      # from `mine` + the survivors and wrote 2. The next `create` then re-minted id 2 — an id
      # an earlier note already used — which breaks this merge's own premise that `mine` carry
      # cross-session-unique ids: the two notes fold into one and the later text wins. It also
      # adopts the deleted note's `entity_links`, since those are keyed by (Note, id).
      Doc.new(cur.clamp(0, {result.size - 1, 0}.max), result,
        available_id({next_id, persisted.next_id, max_id &+ 1}.max, seen))
    end

    # The note's title: its first non-blank line, trimmed, with a Markdown ATX heading marker
    # removed; nil when the note is empty/all-whitespace. Mirrors how the TUI derives each
    # sub-tab's label.
    #
    # A note IS Markdown — `export_basename` writes ".md", and the demo project's own notes
    # open with "# …" — so almost every titled note starts its first line with hashes. They
    # were carried through verbatim, which cost two columns of a sub-tab chip that is already
    # truncating ("1:# Demo engagem…"), opened every `gori run notes` row with punctuation,
    # and put a leading '#' on the exported filename. Stripped HERE, in the one home the
    # comment above already claims, so the four surfaces cannot disagree about it.
    #
    # CommonMark's ATX rule, not a bare lstrip: one to six '#' after at most three spaces of
    # indent, and then a space/tab or the end of the line. "#hashtag" and "#1042" are NOT
    # headings and keep their '#' — a note whose first line is an issue reference should not
    # lose it. The optional closing run ("## Title ##") goes too, and a heading with no text
    # after the marker falls through to the next non-blank line rather than titling the note
    # with "".
    private def self.heading_start(line : String) : Int32?
      i = 0
      while i < 3 && line.byte_at?(i) == ' '.ord
        i += 1
      end
      start = i
      while i - start < 6 && line.byte_at?(i) == '#'.ord
        i += 1
      end
      return if i == start
      marker_end = i
      while heading_space?(line.byte_at?(i))
        i += 1
      end
      return if i == marker_end && i < line.bytesize
      # Keep malformed headings as ordinary text for the caller's scrubber.
      # Short titles cannot use the 64-byte ASCII blocks in Utf8.
      i if (line.bytesize < 64 ? line.valid_encoding? : Utf8.valid?(line.to_slice))
    end

    private def self.heading_space?(b : UInt8?) : Bool
      b == ' '.ord || b == '\t'.ord
    end

    # Walk back from the end once. The closing run can be followed by spaces
    # or tabs, and can consume the entire heading ("# ###").
    private def self.heading_text(line : String, start : Int32) : String
      stop = line.bytesize
      while stop > start && heading_space?(line.byte_at(stop - 1))
        stop -= 1
      end
      first_hash = stop
      while first_hash > start && line.byte_at(first_hash - 1) == '#'.ord
        first_hash -= 1
      end
      if first_hash < stop && (first_hash == start || heading_space?(line.byte_at(first_hash - 1)))
        stop = first_hash
      end
      line.byte_slice(start, stop - start).strip
    end

    # Use the block form for stored strings to avoid allocating a line
    # iterator per title. The editor already supplies an iterator.
    private def self.each_source_line(lines : String | Iterator(String), chomp : Bool, & : String ->) : Nil
      if lines.is_a?(String)
        lines.each_line(chomp: chomp) { |line| yield line }
      else
        lines.each { |line| yield line }
      end
    end

    # Markdown also accepts lone CR. Keep the original byte offsets when the
    # caller supplies line endings, so skipping a heading never rewrites the body.
    private def self.each_markdown_line(lines : String | Iterator(String), chomp = true, & : String, Int32 ->) : Nil
      base = 0
      first = true
      each_source_line(lines, chomp) do |raw|
        line = raw.chomp
        start = first && line.starts_with?('\uFEFF') ? 3 : 0
        first = false
        while cr = line.byte_index('\r', start)
          yield line.byte_slice(start, cr - start), base + cr + 1
          start = cr + 1
        end
        base += raw.bytesize
        yield (start.zero? ? line : line.byte_slice(start)), base
      end
    end

    # Only a leading ATX heading is metadata. Plain first lines are searchable.
    def self.body(text : String) : String
      offset = body_offset(text)
      offset.zero? ? text : text.byte_slice(offset)
    end

    # Search from a byte offset so a short heading does not force a copy
    # of the whole remaining document for every query.
    def self.body_offset(text : String) : Int32
      # A printable non-space ASCII character other than '#' starts
      # an ordinary first line. BOM and whitespace still need the scan.
      first = text.byte_at?(0) || return 0
      return 0 if 0x21 <= first <= 0x7e && first != '#'.ord
      each_markdown_line(text, chomp: false) do |line, offset|
        next if line.blank?
        return offset if heading_start(line)
        break
      end
      0
    end

    def self.title(text : String) : String?
      scan_title(text, detail: false)[0]
    end

    # Return a byte boundary only if there are more than limit
    # characters. With an ellipsis, reserve one character for the mark.
    # Do not decode a whole single-line paste for a small preview.
    def self.prefix_cut(text : String, limit : Int32, *, ellipsis = false) : Int32?
      return if text.bytesize <= limit
      return 0 if limit <= 0
      reader = Char::Reader.new(text)
      (limit - 1).times do
        return unless reader.has_next?
        reader.next_char
      end
      stop = reader.pos + reader.current_char_width
      return if stop >= text.bytesize
      ellipsis ? reader.pos : stop
    end

    def self.title_preview(title : String, limit : Int32) : String
      return "" if limit <= 0
      cut = prefix_cut(title, limit, ellipsis: true) || return title
      String.build(cut + 3) do |io|
        io.write(title.to_slice[0, cut])
        io << '…'
      end
    end

    # The same title, from a buffer already split into lines — the TUI editor's own shape
    # (`TextArea#each_line`). See the Iterator overload of `title_and_detail`.
    def self.title(lines : Iterator(String)) : String?
      scan_title(lines, detail: false)[0]
    end

    # `title`, plus the first non-blank line AFTER the one the title came from — the second
    # line a picker row shows beside the name. Both come off ONE scan because a caller that
    # re-derives "line one is the title" gets it wrong the moment a title falls through an
    # empty heading: `Runner#note_link_rows` did exactly that and printed the note's own name
    # in both columns, which is the thing its comment says it exists to prevent.
    #
    # `each_line` with an early return, not `split('\n')`: this runs on the TUI render path —
    # `NotesView::Note#label` calls it for every chip, every frame — and a note is free text
    # that may hold a pasted 10k-line response. The old spelling materialised that array to
    # read line one of it.
    def self.title_and_detail(text : String) : {String?, String}
      scan_title(text, detail: true)
    end

    # The scan itself, over lines with their `\n` already gone — `String#each_line` for a
    # stored body, or `TextArea#each_line` for the TUI's live buffer, whose `text` JOINS the
    # whole note to hand it here. That join is what the chip labels paid, per chip, several
    # times a frame: 4 notes of 750 KB was ~3 MB allocated per `subtab_labels` call to read
    # one line of each. The two sources yield the same lines (a TextArea line never holds a
    # `\n`; a `\r` before one is stripped below either way), so the answer is the same.
    def self.title_and_detail(lines : Iterator(String)) : {String?, String}
      scan_title(lines, detail: true)
    end

    private def self.scan_title(lines : String | Iterator(String), *, detail : Bool) : {String?, String}
      title = nil.as(String?)
      each_markdown_line(lines) do |line, _|
        next if line.blank?
        if found = title
          return {found, line.strip}
        end
        head = if start = heading_start(line)
                 heading_text(line, start)
               else
                 line.strip
               end
        next if head.empty?
        return {head, ""} unless detail
        title = head
      end
      {title, ""}
    end

    # Number of editor lines in a note (split on '\n'); an empty note is one line.
    def self.line_count(text : String) : Int32
      # LF is a single byte in every encoding the editor accepts. Keep
      # the empty final line without allocating one String per row.
      lines = 1
      offset = 0
      while lf = text.byte_index('\n', offset)
        lines += 1
        # Search across sparse newlines. When lines are very short,
        # count a bounded block before the next search instead.
        nearby = offset > 0 && lf - offset < 8
        offset = lf + 1
        if nearby && text.bytesize - offset >= 128
          count = 0
          text.to_slice[offset, 128].each { |b| count &+= (b == 10).to_unsafe }
          lines += count
          offset += 128
        end
      end
      lines
    end

    FILENAME_MAX_CHARS = 48

    # A filesystem-safe basename for "export this note", derived from its title the same
    # way the sub-tab label is.
    #
    # UNICODE IS PRESERVED — a Korean/CJK title stays legible in the filename. Neither of
    # the codebase's other name-manglers fits: ProjectRegistry#slugify must emit an ASCII
    # *directory* slug and so hashes a non-ASCII name to project-<sha256>, and Runner's
    # title_safe caps at 40 with a '…' that has no business in a filename. Only bytes a
    # path cannot carry are replaced here.
    #
    # `index` is the sub-tab position behind the "note N" fallback, matching
    # NotesView::Note#label, so an untitled note exports as note-3.md and never as a bare
    # ".md". Path separators are replaced BEFORE the strip, so a title like "../../etc/passwd"
    # can only ever yield "etc-passwd.md".
    #
    # The cap is in CHARACTERS, not bytes: 48 × 4 bytes worst case plus ".md" is still far
    # under the 255-byte limit every filesystem gori runs on enforces.
    def self.export_basename(text : String, index : Int32) : String
      raw = (title(text) || "").scrub
      # Fold all separators into one dash and skip leading dots
      # before counting the 48 visible filename characters.
      safe = String.build(FILENAME_MAX_CHARS) do |io|
        length = 0
        dash = false
        raw.each_char do |c|
          if c.control? || c.whitespace? || "/\\:*?\"<>|-".includes?(c)
            next if length.zero? || dash
            c = '-'
          end
          next if length.zero? && c == '.'
          io << c
          dash = c == '-'
          length += 1
          break if length == FILENAME_MAX_CHARS
        end
      end.rstrip("-.")
      safe = "note-#{index + 1}" if safe.empty?
      # On every platform, like the hostile characters above: `con.md` is a device on Windows,
      # and a note exported on macOS may be opened there.
      safe = "note-#{safe}" if Paths.device_name?(safe, windows: true)
      "#{safe}.md"
    end
  end
end
