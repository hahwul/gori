require "json"
require "../../notes"
require "../../issues_export" # Issues::Export.one_line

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

      private def expected_notes(h, doc : Notes::Doc? = nil) : Notes::Doc?
        return unless value = h["if_revision"]?
        token = value.as_s?
        unless token && token.matches?(/\A[0-9a-f]{64}\z/)
          raise ArgError.new("use the last note revision or omit 'if_revision'", "if_revision")
        end
        # mutate_docs compares this same snapshot again inside the write transaction.
        Notes.expected(doc || Notes.load(store), note_project_id, token)
      end

      @[Tool("list_notes", feature: "notes")]
      private def list_notes(h) : Result
        pg = page_args(h, NOTES_LIMIT)
        doc = Notes.load(store)
        cur_id = doc.notes[doc.cur]?.try(&.id)
        page = doc.notes[pg.offset, pg.limit]? || [] of Notes::NoteEntry
        parts = fit_rows(page) do |rj, entry, _|
          {
            id:         entry.id,
            title:      note_title(entry),
            line_count: Notes.line_count(entry.text),
            text_bytes: entry.text.scrub.bytesize,
            current:    cur_id == entry.id,
          }.to_json(rj)
        end
        Result.new(JSON.build do |j|
          j.object do
            # The current note's ID, not `Doc#cur`'s 0-based INDEX, which is what this used to
            # publish under the name `cur`. Every other number in this payload is an id, and
            # `get_note`/`update_note`/`delete_note` are id-addressed, so an index sitting there
            # reads as one: on the demo project it was `{"cur":4}` while the current note was
            # `id:5` — and `id:4` exists and is a different note. The CLI twin
            # (`gori run notes --format json`) names its `id` and its (1-based) `index` on every
            # row rather than leaving one bare number to be read either way.
            # nil when `cur` addresses no note: `Notes.parse` accepts `{"cur":0,"notes":[]}`.
            j.field "revision", Notes.revision(doc, note_project_id)
            j.field "current_id", cur_id
            j.field("notes") { raw_rows(j, parts) }
            emit_page(j, pg, parts.size, doc.notes.size, cut: parts.size < page.size)
          end
        end)
      end

      @[Tool("get_note", feature: "notes")]
      private def get_note(h) : Result
        id = required_id(h, "id")
        preview = optional_int_arg(h, "preview_bytes")
        if preview && preview < 1
          return err("'preview_bytes' must be positive", "INVALID_ARGUMENT", field: "preview_bytes")
        end
        doc = Notes.load(store)
        entry = doc.notes.find { |n| n.id == id }
        return not_found("no note with id #{id}") unless entry
        idx = doc.notes.index(entry).not_nil!
        # Count the UTF-8 text the caller receives, including replacements for
        # invalid bytes imported from files. Only narrow a budget that fits.
        text = entry.text.scrub
        total = text.bytesize
        if preview && preview < total
          text = text.byte_slice(0, Serialize.utf8_whole_prefix(text.to_slice[0, preview.to_i]))
        end
        Result.new(JSON.build do |j|
          j.object do
            j.field "revision", Notes.revision(doc, note_project_id)
            j.field "id", entry.id
            j.field "text", text
            j.field "text_bytes", total
            j.field "truncated", text.bytesize < total
            j.field "title", note_title(entry)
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
      # and a lone CR or a stray C0 inside that line would otherwise ride out into a field a
      # client renders inline.
      private def note_title(entry : Notes::NoteEntry) : String
        Issues::Export.one_line(Notes.title(entry.text) || "")[0, NOTE_TITLE_MAX].presence || "Untitled"
      end

      # The first line only. A note body can be a pasted response, and the feed is not
      # where that text belongs. `Notes.title` splits on `\n` only, so a CR or a
      # Unicode line separator would otherwise carry the body into the row.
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

      private NOTE_FIELDS = {
        id:         {type: "integer"},
        title:      {type: "string"},
        text_bytes: {type: "integer"},
        current:    {type: "boolean"},
      }
      private NOTE_OUTPUT = {
        type:       "object",
        properties: NOTE_FIELDS.merge({revision: {type: "string"}, text: {type: "string"}, truncated: {type: "boolean"}}),
        required:   %w[revision id title text_bytes current text truncated],
      }
      private NOTES_OUTPUT = {
        type:       "object",
        properties: {
          revision:   {type: "string"},
          current_id: {type: %w[integer null]},
          notes:      {type: "array", items: {
            type:       "object",
            properties: NOTE_FIELDS.merge({line_count: {type: "integer"}}),
            required:   %w[id title text_bytes current line_count],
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

      private def list_notes_tools(j : JSON::Builder) : Nil
        tool j, "list_notes",
          "List notes with title (up to #{NOTE_TITLE_MAX} chars), line count and full UTF-8 text_bytes. " \
          "`current_id` is the open note (null if none).", output_schema: NOTES_OUTPUT do |s|
          s.field "limit", limitprop("max rows", NOTES_LIMIT)
          s.field "offset", intprop("start row (default 0)")
        end

        tool j, "get_note", "Read a note. text_bytes is the full size. If truncated, read the full text before replacing it.", output_schema: NOTE_OUTPUT do |s|
          s.field "id", intprop("note id"), required: true
          s.field "preview_bytes", JSON.parse(%({"type":"integer","minimum":1,"description":"Limit text to this many UTF-8 bytes, rounded down to a whole character. Omit for full text."}))
        end

        return unless @allow_actions

        guard = JSON.parse(%({"type":"string","pattern":"^[0-9a-f]{64}$","description":"Use revision from a notes read to reject changes to the project or note set."}))
        body = JSON.parse(%({"type":"string","minLength":1,"description":"Full note text"}))
        tool j, "create_note", "Create a note." do |s|
          s.field "text", body, required: true
          s.field "if_revision", guard
        end

        tool j, "update_note", "Replace full text. Pass if_revision from the full read to avoid overwriting edits." do |s|
          s.field "id", intprop("note id"), required: true
          s.field "text", body, required: true
          s.field "if_revision", guard
        end

        tool j, "append_note", "Add text on a new line after the latest saved body. Repeating an unguarded call adds it again." do |s|
          s.field "id", intprop("note id"), required: true
          s.field "text", JSON.parse(%({"type":"string","minLength":1,"description":"Only the new text"})), required: true
          s.field "if_revision", guard
        end

        tool j, "delete_note", "Delete a note." do |s|
          s.field "id", intprop("note id"), required: true
          s.field "if_revision", guard
        end
      end
    end
  end
end
