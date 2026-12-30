require "json"
require "../../notes"
require "../../issues_export" # Issues::Export.one_line
require "../../utf8"
require "../../ascii_bytes"

module Gori
  module MCP
    class Tools
      NOTES_LIMIT = PageLimit.new(100, 500)

      # Characters of a note's first line a `title` carries; get_note has the text whole.
      NOTE_TITLE_MAX  =  200
      private NOTE_FEED_BYTES = 1024

      private def note_project_id : String
        if path = current_db_path
          return Notes.project_id(Project.new(@project_name || "", path))
        end
        # Embedded servers may bind a Store without a path.
        @project_id || "store:#{store.object_id}"
      end

      private def note_revision_arg(h) : String?
        return unless value = h["if_revision"]?
        token = value.as_s?
        unless token && token.matches?(/\A[0-9a-f]{64}\z/)
          raise ArgError.new("use the last note revision or omit 'if_revision'", "if_revision")
        end
        token
      end

      # Keep one read-only snapshot per binding. Bound both the source bytes
      # and the entry array (even a JSON null becomes a NoteEntry). Larger
      # documents remain readable through the normal uncached path.
      private NOTE_CACHE_BYTES   = 8 * 1024 * 1024
      private NOTE_CACHE_ENTRIES = 100_000

      private class NoteSnapshot
        getter project_id : String, check : Store::SettingCheck?, doc : Notes::Doc, revision : String
        getter? canonical : Bool
        @verified : Set(Int64)?

        def initialize(@project_id : String, @check : Store::SettingCheck?, @doc : Notes::Doc,
                       @revision : String, @canonical : Bool)
        end

        # The strict reader guarantees UTF-8. For imported documents,
        # remember only large bodies checked in this immutable snapshot.
        # At most 2,048 such IDs fit the 8 MiB cache. Malformed text
        # always goes through the usual replacement path.
        def text(entry : Notes::NoteEntry) : String
          return entry.text if canonical?
          return Utf8.subject(entry.text) unless check && entry.text.bytesize >= 4096
          verified = @verified ||= Set(Int64).new
          return entry.text if verified.includes?(entry.id)
          value = Utf8.subject(entry.text)
          verified << entry.id if value.same?(entry.text)
          value
        end

        # Canonical IDs increase but can have gaps after a deletion.
        # Imported sets can be out of order and keep their stored order.
        def index(id : Int64) : Int32?
          notes = doc.notes
          return notes.index { |note| note.id == id } unless canonical? && notes.size > 32
          return 0 if notes.first.id == id
          idx = notes.bsearch_index { |note| note.id >= id }
          idx if idx && notes[idx].id == id
        end
      end

      @note_snapshot : NoteSnapshot?

      private def read_notes : NoteSnapshot
        project = note_project_id
        # Check the project and the stored row even on an unguarded read.
        if (cached = @note_snapshot) && cached.project_id == project &&
           (check = cached.check) && store.setting_is?(check)
          return cached
        end

        @note_snapshot = nil
        doc, raw, revision, canonical = Notes.load_snapshot(store, project)
        if raw && raw.bytesize <= NOTE_CACHE_BYTES && doc.size <= NOTE_CACHE_ENTRIES
          check = Store::SettingCheck.new(Notes::DOCS_KEY, raw)
          @note_snapshot = NoteSnapshot.new(project, check, doc, revision, canonical)
        else
          NoteSnapshot.new(project, nil, doc, revision, canonical)
        end
      end

      # Resolve IDs only after checking the project and the document. Return
      # the same revision we checked, even if a peer edits during rendering.
      private def note_read_snapshot(h) : NoteSnapshot?
        expected = note_revision_arg(h)
        snapshot = read_notes
        return if expected && expected != snapshot.revision
        snapshot
      end

      private def expected_notes(h, doc : Notes::Doc? = nil) : Notes::Doc?
        return unless token = note_revision_arg(h)
        # mutate_docs compares this same snapshot again inside the write transaction.
        Notes.expected(doc || Notes.load(store), note_project_id, token)
      end

      private NOTE_COLUMNS = %w[id title title_truncated line_count text_bytes current]

      private def note_columns(h) : Array(String)
        return NOTE_COLUMNS unless value = h["fields"]?
        columns = value.as_a?.try(&.compact_map(&.as_s?))
        if columns && !columns.empty? && columns.size == value.as_a.size &&
           columns.size == columns.uniq.size && columns.all? { |key| NOTE_COLUMNS.includes?(key) }
          return columns
        end
        raise ArgError.new("choose one or more distinct fields from #{NOTE_COLUMNS.join(", ")}", "fields")
      end

      private def note_query(h) : String?
        return unless value = h["query"]?
        query = value.as_s?
        raise ArgError.new("expected a non-blank search string", "query") unless query && !query.blank?
        query
      end

      private NOTE_SORTS = %w[stored text_bytes_desc text_bytes_asc]

      private def note_sort_direction(h) : Int32?
        return unless value = h["sort"]?
        order = value.as_s?
        unless order && NOTE_SORTS.includes?(order)
          raise ArgError.new("expected sort to be one of #{NOTE_SORTS.join(", ")}", "sort")
        end
        return if order == "stored"
        order == "text_bytes_desc" ? -1 : 1
      end

      # Literal search on the chosen bytes, with the same byte offset as
      # String#byte_index. Skip to the first possible match, then scan for
      # two-byte prefixes. Fall back to the rolling search on dense input
      # so a repeated prefix cannot cause a full comparison at every byte.
      private def note_contains?(text : String, query : String, offset = 0) : Bool
        n = query.bytesize
        return !text.byte_index(query, offset).nil? unless n.in?(1..32)
        start = text.byte_index(query.byte_at(0), offset)
        return false unless start && start <= text.bytesize - n
        return true if n == 1
        hay = text.to_slice
        needle = query.to_slice
        return true if AsciiBytes.at?(hay, start, needle)
        # A shared heading can be the only occurrence of the first
        # byte. Skip the gap before starting the dense prefix scan.
        next_start = start + 1
        if text.bytesize - start >= 32 && hay[next_start] != needle[0]
          next_start = text.byte_index(needle[0], next_start) || return false
        end
        attempts = 0
        AsciiBytes.each_start(hay, needle, next_start, 0_u8, 0_u8) do |at|
          return true if AsciiBytes.at?(hay, at, needle)
          attempts += 1
          return !text.byte_index(query, at + 1).nil? if attempts == 8
        end
        false
      end

      private def each_note_match(snapshot : NoteSnapshot, query : String, body_only : Bool, & : Notes::NoteEntry ->) : Nil
        # Replacing malformed bytes cannot change an ASCII match.
        raw = !body_only && (snapshot.canonical? || query.ascii_only?)
        snapshot.doc.notes.each do |entry|
          text = raw ? entry.text : snapshot.text(entry)
          # Test the repaired length before scanning for a heading.
          next if text.bytesize < query.bytesize
          offset = body_only ? Notes.body_offset(text) : 0
          next unless note_contains?(text, query, offset)
          yield entry
        end
      end

      private def note_page(h, snapshot : NoteSnapshot, query : String?, pg : Page) : {Array(Notes::NoteEntry), Int32}
        entries = snapshot.doc.notes
        body_only = h.fetch("body_only", JSON::Any.new(false)).as_bool?
        raise ArgError.new("expected true or false", "body_only") if body_only.nil?
        direction = note_sort_direction(h)
        if query
          total = 0
          matches = [] of Notes::NoteEntry
          each_note_match(snapshot, query, body_only) do |entry|
            # Stored order needs only this page. Count every hit for
            # pagination, without computing offset + limit in Int32.
            if direction || (total >= pg.offset && matches.size < pg.limit)
              matches << entry
            end
            total += 1
          end
          return {matches, total} unless direction
          entries = matches
        end
        if direction && entries.size > 1
          # A query owns its matches. Never reorder the stored snapshot.
          entries = entries.dup unless query
          sort_notes!(entries, snapshot, direction)
        end
        page = entries[pg.offset, pg.limit]? || [] of Notes::NoteEntry
        {page, entries.size}
      end

      private def sort_notes!(entries : Array(Notes::NoteEntry), snapshot : NoteSnapshot, direction : Int32) : Nil
        # Imported text may need repair. Compute that size once per row.
        unless snapshot.canonical?
          entries.sort_by! { |entry| {direction * snapshot.text(entry).bytesize, entry.id} }
          return
        end

        # Canonical text is valid. Length is constant time and the
        # unique ID breaks every tie, so no array of sort keys is needed.
        entries.sort! do |a, b|
          cmp = a.text.bytesize <=> b.text.bytesize
          cmp.zero? ? a.id <=> b.id : direction * cmp
        end
      end

      @[Tool("list_notes", feature: "notes")]
      private def list_notes(h) : Result
        pg = page_args(h, NOTES_LIMIT)
        columns = note_columns(h)
        query = note_query(h)
        unless snapshot = note_read_snapshot(h)
          return err("Project or notes changed. Check the project, discard earlier pages and restart at offset 0 without 'if_revision'.",
            "REVISION_CONFLICT", field: "if_revision")
        end
        doc = snapshot.doc
        revision = snapshot.revision
        cur_id = doc.notes[doc.cur]?.try(&.id)
        page, total = note_page(h, snapshot, query, pg)
        title = columns.includes?("title")
        flag = columns.includes?("title_truncated")
        lines = columns.includes?("line_count")
        bytes = columns.includes?("text_bytes")
        current = columns.includes?("current")
        parts = buffered_rows(page, title ? 128 : 64) do |rj, entry, _|
          rj.object do
            rj.field "id", entry.id
            emit_note_title(rj, entry, title, flag)
            rj.field "line_count", Notes.line_count(entry.text) if lines
            rj.field "text_bytes", snapshot.text(entry).bytesize if bytes
            rj.field "current", cur_id == entry.id if current
          end
        end
        Result.new(page_json(parts) do |j|
          j.object do
            # The current note's ID, not `Doc#cur`'s 0-based INDEX, which is what this used to
            # publish under the name `cur`. Every other number in this payload is an id, and
            # `get_note`/`update_note`/`delete_note` are id-addressed, so an index sitting there
            # reads as one: on the demo project it was `{"cur":4}` while the current note was
            # `id:5` — and `id:4` exists and is a different note. The CLI twin
            # (`gori run notes --format json`) names its `id` and its (1-based) `index` on every
            # row rather than leaving one bare number to be read either way.
            # nil when `cur` addresses no note: `Notes.parse` accepts `{"cur":0,"notes":[]}`.
            j.field "revision", revision
            j.field "current_id", cur_id
            j.field("notes") { raw_rows(j, parts) }
            emit_page(j, pg, parts.size, total, cut: parts.size < page.size)
          end
        end)
      end

      # Only reads accept "current". A write must still name the numeric ID.
      private def note_read_id(h) : Int64?
        return if h["id"]? == "current"
        if id = int(h, "id")
          return id
        end
        problem = present?(h, "id") ? "invalid" : "missing required"
        raise ArgError.new("#{problem} 'id' (expected an integer or 'current')", "id")
      end

      private NOTE_PREVIEW_FROM = %w[start end]
      private NOTE_LINE_BYTES   = 4096

      private record NotePreview, bytes : Int64?, lines : Int64?, from_end : Bool do
        # Return the selected text and whether the byte cap bound the selection.
        # Scan only the requested window, even for a very long unterminated line.
        def select(text : String) : {String, Bool}
          budget = bytes || return {text, false}
          limit = Math.min(budget, text.bytesize).to_i
          if count = lines
            if width = line_width(text, count, limit)
              start = from_end ? text.bytesize - width : 0
              return {text.byte_slice(start, width), false}
            end
          end
          return {text, false} if limit == text.bytesize
          {clip(text, limit), true}
        end

        # A boundary lies AFTER LF or a lone CR. Ignore the very end of the
        # document: a final terminator belongs to its line, not an extra row.
        private def line_width(text : String, count : Int64, limit : Int32) : Int32?
          return trailing_width(text, count, limit) if from_end
          # A multi-byte search pays off on long lines. For densely packed
          # lines, check the bytes directly instead of restarting each search.
          return leading_width(text, count, limit) if count <= limit // 8
          text.to_slice[0, limit].each_with_index do |b, i|
            next unless b == '\n'.ord || (b == '\r'.ord && text.byte_at?(i + 1) != '\n'.ord)
            count -= 1
            return i + 1 if count.zero? && i + 1 < text.bytesize
          end
          nil
        end

        private def trailing_width(text : String, count : Int64, limit : Int32) : Int32?
          return trailing_blocks(text, count, limit) if count <= limit // 128
          1.upto(limit) do |width|
            pos = text.bytesize - width
            break if pos == 0
            prev = text.byte_at(pos - 1)
            next unless prev == '\n'.ord || (prev == '\r'.ord && text.byte_at(pos) != '\n'.ord)
            count -= 1
            return width if count.zero?
          end
          nil
        end

        private def trailing_blocks(text : String, count : Int64, limit : Int32) : Int32?
          # Exclude the last byte and examine at most limit preceding
          # bytes. Skip blocks without CR/LF and count hits in reverse.
          bytes = text.to_slice
          pos = bytes.size - 1
          left = Math.max(pos - limit, 0)
          while pos > left
            first = Math.max(pos - 64, left)
            if pos - first >= 16 && AsciiBytes.index_any(bytes[0, pos], first, 0x0a_u8, 0x0d_u8) == pos
              pos = first
              next
            end
            while pos > first
              pos -= 1
              next unless bytes[pos] == '\n'.ord || (bytes[pos] == '\r'.ord && bytes[pos + 1] != '\n'.ord)
              count -= 1
              return bytes.size - pos - 1 if count.zero?
            end
          end
          nil
        end

        # Bound the delimiter search to the requested preview. Look one
        # byte past it only to distinguish a lone CR from a split CRLF.
        private def leading_width(text : String, count : Int64, limit : Int32) : Int32?
          bytes = text.to_slice
          prefix = bytes[0, limit]
          pos = 0
          while pos < limit
            at = AsciiBytes.index_any(prefix, pos, 0x0a_u8, 0x0d_u8)
            break if at == limit
            pos = at + 1
            pos += 1 if bytes[at] == '\r'.ord && bytes[pos]? == '\n'.ord
            break if pos > limit || pos == bytes.size
            count -= 1
            return pos if count.zero?
          end
          nil
        end

        private def clip(text : String, limit : Int32) : String
          unless from_end
            return text.byte_slice(0, Serialize.utf8_whole_prefix(text.to_slice[0, limit]))
          end
          # Already scrubbed. Skip any continuation bytes at the left cut.
          start = text.bytesize - limit
          while start < text.bytesize && (text.byte_at(start) & 0xC0) == 0x80
            start += 1
          end
          text.byte_slice(start, text.bytesize - start)
        end
      end

      private def note_preview_limit(h, key : String) : Int64?
        return unless h.has_key?(key)
        value = int(h, key)
        raise ArgError.new("expected a positive integer", key) unless value && value > 0
        value
      end

      private def note_preview(h) : NotePreview
        # Existing clients can send null for an omitted byte cap.
        bytes = note_preview_limit(h, "preview_bytes") if present?(h, "preview_bytes")
        lines = note_preview_limit(h, "preview_lines")
        bytes ||= NOTE_LINE_BYTES.to_i64 if lines
        direction = h["preview_from"]?
        if direction
          unless NOTE_PREVIEW_FROM.includes?(direction.as_s?)
            raise ArgError.new("expected start or end", "preview_from")
          end
          raise ArgError.new("set preview_bytes or preview_lines", "preview_from") unless bytes
        end
        NotePreview.new(bytes, lines, direction == "end")
      end

      # Reserve for the returned slice, never the full document on
      # a short preview. Escapes can grow past this capped estimate.
      private def note_json(text : String, &) : String
        size = Math.min(text.bytesize, 16 * 1024 * 1024)
        String.build(size + size // 16 + 256) do |io|
          JSON.build(io) { |j| yield j }
        end
      end

      @[Tool("get_note", feature: "notes")]
      private def get_note(h) : Result
        id = note_read_id(h)
        include_title = h.fetch("include_title", JSON::Any.new(true)).as_bool?
        raise ArgError.new("expected true or false", "include_title") if include_title.nil?
        preview = note_preview(h)
        unless snapshot = note_read_snapshot(h)
          return err("Project or notes changed. Check the active project and reselect the note before reading it.",
            "REVISION_CONFLICT", field: "if_revision")
        end
        doc = snapshot.doc
        revision = snapshot.revision
        idx = id ? snapshot.index(id) : doc.cur
        entry = doc.notes[idx]? if idx
        return not_found(id ? "no note with id #{id}" : "no note is open") unless entry
        # Previews and text_bytes refer to the same UTF-8 text, including
        # replacements for invalid bytes in imported notes.
        full = snapshot.text(entry)
        text, byte_limited = preview.select(full)
        Result.new(note_json(text) do |j|
          j.object do
            j.field "revision", revision
            j.field "id", entry.id
            j.field "text", text
            j.field "text_bytes", full.bytesize
            j.field "truncated", text.bytesize < full.bytesize
            j.field "byte_limited", byte_limited if preview.lines
            emit_note_title(j, entry, true, true) if include_title
            j.field "current", doc.cur == idx
          end
        end)
      end

      private def note_text(h) : String?
        str(h, "text")
      rescue ex : Gori::Error
        raise ArgError.new(ex.to_s, "text")
      end

      # `Notes.create`, not load → serialize → `set_setting`: the note set is ONE settings row
      # holding the whole document, so an append done as two statements commits a document
      # built before a peer's row landed and DELETES it. Two `gori mcp` processes against one
      # project kept 103 of 200 notes that way, every call answering `isError:false`.
      # `Notes.create` runs the read and the write inside one `BEGIN IMMEDIATE` (see
      # `Store#mutate_setting`), and mints the id from the set the transaction read — so two
      # concurrent creates get two ids and both notes survive.
      @[Tool("create_note", gated: true, agent_action: true, permission: "write", open_world: false, destructive: false, feature: "notes")]
      private def create_note(h) : Result
        # Refused, as `gori run notes create` refuses "no note text": a blank note is a row the
        # caller has to find and delete, and usually a misspelt argument.
        text = note_text(h)
        return err("missing required 'text'", "INVALID_ARGUMENT", field: "text") unless text
        return err("'text' is empty — a note needs a body", "INVALID_ARGUMENT", field: "text") if text.empty?
        new_id = Notes.create(store, text, expected: expected_notes(h))
        return busy("note NOT saved (store busy or unwritable); nothing was persisted") unless new_id

        with_event(Result.new({id: new_id, message: "Note created successfully"}.to_json), note_feed(new_id, text))
      end

      @[Tool("update_note", gated: true, agent_action: true, permission: "write", open_world: false, feature: "notes")]
      private def update_note(h) : Result
        edit_note(h, append: false)
      end

      @[Tool("append_note", gated: true, agent_action: true, permission: "write", open_world: false, destructive: false, feature: "notes")]
      private def append_note(h) : Result
        edit_note(h, append: true)
      end

      private def edit_note(h, *, append : Bool) : Result
        id = required_id(h, "id")
        text = note_text(h)
        return with_event(err("missing required 'text'", "INVALID_ARGUMENT", field: "text"), "note #{id}") unless text
        return with_event(err("'text' is empty — provide at least one character. The note is unchanged.", "INVALID_ARGUMENT", field: "text"), "note #{id}") if text.empty?

        # Appended text is a body fragment. Never publish it as a title in the activity feed.
        label = append ? "note #{id}" : note_feed(id, text)
        case Notes.update(store, id, text, append: append, expected: expected_notes(h))
        when .missing?
          return with_event(not_found("no note with id #{id}"), "note #{id}")
        when .busy?
          return with_event(busy("note NOT updated (store busy or unwritable); it is unchanged"), label)
        end
        message = append ? "Text appended successfully" : "Note updated successfully"
        with_event(Result.new({id: id, message: message}.to_json), label)
      end

      @[Tool("delete_note", gated: true, agent_action: true, permission: "write", open_world: false, feature: "notes")]
      private def delete_note(h) : Result
        id = required_id(h, "id")
        # The title is read before the delete. The write itself still decides whether the
        # id was in the set it amended; this line is only the feed's label.
        doc = Notes.load(store)
        entry = doc.notes.find { |n| n.id == id }
        note = entry ? note_feed(id, entry.text) : "note #{id}"

        case Notes.delete(store, id, expected: expected_notes(h, doc))
        when .missing?
          return with_event(not_found("no note with id #{id}"), "note #{id}")
        when .busy?
          return with_event(busy("note NOT deleted (store busy or unwritable); it is unchanged"), note)
        end

        with_event(Result.new({id: id, message: "Note deleted successfully"}.to_json), note)
      end

      # The note's display title, scrubbed for the JSON-RPC wire. `one_line` rather than
      # `scrub`: `Notes.title` returns ONE line (the first with text, Markdown heading
      # marker dropped), so it is a single-line field here exactly as an issue's `title` is —
      # and a stray C0 inside that line would otherwise ride out into a field a
      # client renders inline.
      private def emit_note_title(j : JSON::Builder, entry : Notes::NoteEntry, title : Bool, flag : Bool) : Nil
        return unless title || flag
        line = note_title_line(Notes.title(entry.text) || "")
        cut = Notes.prefix_cut(line, NOTE_TITLE_MAX)
        if title
          preview = cut ? line.byte_slice(0, cut) : line
          j.field "title", (preview.presence || "Untitled")
        end
        j.field "title_truncated", !cut.nil? if flag
      end

      # A pasted single line can be megabytes. Stop once a complete
      # prefix already contains more than a page title after scrubbing.
      # A run of controls or leading blanks can shrink that prefix, so
      # use the whole line when it does not prove truncation.
      private def note_title_line(text : String) : String
        probe = (NOTE_TITLE_MAX + 1) * 4
        if text.bytesize > probe
          bytes = Utf8.trim_incomplete_end(text.to_slice[0, probe])
          line = Issues::Export.one_line(String.new(bytes))
          return line if line.size > NOTE_TITLE_MAX
        end
        Issues::Export.one_line(text)
      end

      # The first line only. A note body can be a pasted response, and the feed is not
      # where that text belongs. A Unicode line separator would otherwise carry
      # the body into the row.
      # Omit the title if the raw preview contains a secret. Keeping only the ID also
      # preserves the first-line boundary when a matched secret itself contains a break.
      private def note_feed(id : Int64, text : String) : String
        label = "note #{id}"
        prefix = text.byte_slice(0, NOTE_FEED_BYTES)
        return label if Env.mask_secrets(text, source_bytes: NOTE_FEED_BYTES) != prefix
        title = Issues::Export.one_line(Notes.title(note_first_line(prefix)) || "")
        title.empty? ? label : "#{label} #{title}"
      end

      # Enough prefix for `Notes.title` to skip blank lines and an empty heading.
      # The feed keeps 160 characters of whatever line that is. A pasted body
      # after the break is not copied.
      private def note_first_line(text : String) : String
        String.build do |io|
          text.each_char do |ch|
            io << (note_line_break?(ch) ? '\n' : ch)
          end
        end
      end

      private def note_line_break?(ch : Char) : Bool
        ch == '\r' || ch == '\n' || ch == '\v' || ch == '\f' ||
          ch == '\u{0085}' || ch == '\u{2028}' || ch == '\u{2029}'
      end

      private NOTE_WRITE_OUTPUT = {
        type:       "object",
        properties: {id: {type: "integer"}, message: {type: "string"}},
        required:   %w[id message],
      }

      private NOTE_FIELDS = {
        id:              {type: "integer"},
        title:           {type: "string"},
        title_truncated: {type: "boolean"},
        text_bytes:      {type: "integer"},
        current:         {type: "boolean"},
      }
      private NOTE_OUTPUT = {
        type:       "object",
        properties: NOTE_FIELDS.merge({revision: {type: "string"}, text: {type: "string"}, truncated: {type: "boolean"}, byte_limited: {type: "boolean"}}),
        required:   %w[revision id text_bytes current text truncated],
      }
      private NOTES_OUTPUT = {
        type:       "object",
        properties: {
          revision:   {type: "string"},
          current_id: {type: %w[integer null]},
          notes:      {type: "array", items: {
            type:       "object",
            properties: NOTE_FIELDS.merge({line_count: {type: "integer"}}),
            required:   %w[id],
          }},
          returned:           {type: "integer"},
          offset:             {type: "integer"},
          limit:              {type: "integer"},
          total:              {type: "integer"},
          has_more:           {type: "boolean"},
          next_offset:        {type: %w[integer null]},
          cut_by:             {type: "string"},
          requested_limit:    {type: "integer"},
          requested_offset:   {type: "integer"},
          pagination_warning: {type: "string"},
        },
        required: %w[revision current_id notes returned offset limit total has_more next_offset],
      }

      # Match String#blank? across validators. Their \s classes disagree on
      # U+0085 and U+FEFF, so spell out ASCII whitespace and Unicode separators.
      private NOTE_QUERY_SCHEMA = JSON.parse(<<-'JSON')
        {
          "type":"string","minLength":1,
          "pattern":"[^\u0009-\u000D \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]",
          "description":"Case-sensitive literal in full note text including headings. Non-blank. Filters before pagination and total."
        }
        JSON

      private def list_notes_tools(j : JSON::Builder) : Nil
        # Some validators let $ match before a final newline.
        guard = JSON.parse(%({"type":"string","maxLength":64,"pattern":"^[0-9a-f]{64}$","description":"Require unchanged project and notes."}))
        tool j, "list_notes",
          "List/search notes. fields=[\"text_bytes\"] gives sizes without titles. " \
          "Titles cap at #{NOTE_TITLE_MAX} chars. current_id identifies the open note even off-page.", output_schema: NOTES_OUTPUT do |s|
          s.field "sort", enumprop("Stored order by default. Sort by UTF-8 bytes before paging (ties by ID). Longest: text_bytes_desc, limit=1.", NOTE_SORTS)
          s.field "query", NOTE_QUERY_SCHEMA
          s.field "body_only", boolprop("When searching, skip a leading Markdown heading. Keep plain first lines.")
          s.field "fields", JSON.parse(%({"type":"array","items":{"type":"string","enum":#{NOTE_COLUMNS.to_json}},"minItems":1,"uniqueItems":true,"description":"Only these row fields plus id. Omit for all."}))
          s.field "limit", limitprop("max rows", NOTES_LIMIT)
          s.field "offset", intprop("Keep sort and filters. Use next_offset with the first revision as if_revision. On conflict restart at 0.")
          s.field "if_revision", guard
        end

        tool j, "get_note", "Read a note with if_revision from selection. text_bytes is full size. If truncated, read fully before replacing.", output_schema: NOTE_OUTPUT do |s|
          s.field "id", JSON.parse(%({"anyOf":[{"type":"integer"},{"type":"string","enum":["current"]}],"description":"ID or 'current' for open note. Write by numeric ID."})), required: true
          s.field "if_revision", guard
          s.field "include_title", boolprop("False omits title and title_truncated. Default true.")
          s.field "preview_bytes", JSON.parse(%({"type":"integer","minimum":1,"description":"Max UTF-8 bytes, whole characters."}))
          s.field "preview_lines", JSON.parse(%({"type":"integer","minimum":1,"description":"Count headings and blanks. If byte_limited, raise preview_bytes (default #{NOTE_LINE_BYTES})."}))
          s.field "preview_from", enumprop("Requires preview_lines or preview_bytes. Default start.", NOTE_PREVIEW_FROM)
        end

        return unless @allow_actions

        body = JSON.parse(%({"type":"string","minLength":1,"description":"Full note text"}))
        tool j, "create_note", "Create a note.", output_schema: NOTE_WRITE_OUTPUT do |s|
          s.field "text", body, required: true
          s.field "if_revision", guard
        end

        tool j, "update_note", "Replace full text. Pass if_revision from the full read to avoid overwriting edits.", output_schema: NOTE_WRITE_OUTPUT do |s|
          s.field "id", intprop("note id"), required: true
          s.field "text", body, required: true
          s.field "if_revision", guard
        end

        tool j, "append_note", "Add text on a new line after the latest saved body. Repeating an unguarded call adds it again.", output_schema: NOTE_WRITE_OUTPUT do |s|
          s.field "id", intprop("note id"), required: true
          s.field "text", JSON.parse(%({"type":"string","minLength":1,"description":"Only the new text"})), required: true
          s.field "if_revision", guard
        end

        tool j, "delete_note", "Delete a note.", output_schema: NOTE_WRITE_OUTPUT do |s|
          s.field "id", intprop("note id"), required: true
          s.field "if_revision", guard
        end
      end
    end
  end
end
