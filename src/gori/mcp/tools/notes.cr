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

      @[Tool("list_notes", feature: "notes")]
      private def list_notes(h) : Result
        doc = Notes.load(store)
        cur_id = doc.notes[doc.cur]?.try(&.id)
        pg = page_args(h, NOTES_LIMIT)
        page = doc.notes[pg.offset, pg.limit]? || [] of Notes::NoteEntry
        parts = fit_rows(page) do |rj, entry, _|
          {
            id:         entry.id,
            title:      note_title(entry),
            line_count: Notes.line_count(entry.text),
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
            j.field "current_id", cur_id
            j.field("notes") { raw_rows(j, parts) }
            emit_page(j, pg, parts.size, doc.notes.size, cut: parts.size < page.size)
          end
        end)
      end

      @[Tool("get_note", feature: "notes")]
      private def get_note(h) : Result
        id = required_id(h, "id")
        doc = Notes.load(store)
        entry = doc.notes.find { |n| n.id == id }
        return not_found("no note with id #{id}") unless entry
        idx = doc.notes.index(entry).not_nil!
        Result.new(JSON.build do |j|
          j.object do
            j.field "id", entry.id
            # A note body does NOT always originate inside gori: `gori run notes create` takes
            # it from --text, positional args, or STDIN — and its own banner suggests
            # `some-tool | gori run notes create`, so piping a gzip/binary response body (or a
            # file the external $EDITOR wrote) stores raw non-UTF-8 bytes, which the settings KV
            # round-trips verbatim. Unscrubbed, that byte reached JSON::Builder and broke this
            # tool's whole JSON-RPC line. See `Serialize.text`'s contract; `scrub` (not
            # `one_line`) because a note is multi-line BY DESIGN, the same split
            # `Serialize.issue` makes for an issue's free-text `notes`.
            j.field "text", entry.text.scrub
            j.field "title", note_title(entry)
            j.field "current", doc.cur == idx
          end
        end)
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
        text = str(h, "text")
        return err("missing required 'text'", "INVALID_ARGUMENT", field: "text") unless text
        return err("'text' is empty — a note needs a body", "INVALID_ARGUMENT", field: "text") if text.empty?
        new_id = Notes.create(store, text)
        return busy("note NOT saved (store busy or unwritable); nothing was persisted") unless new_id

        with_event(Result.new({id: new_id, message: "Note created successfully"}.to_json), note_feed(new_id, text))
      end

      @[Tool("update_note", gated: true, agent_action: true, permission: "write", open_world: false, feature: "notes")]
      private def update_note(h) : Result
        id = required_id(h, "id")
        text = str(h, "text")
        return with_event(Result.new("missing 'text' parameter", is_error: true), "note #{id}") unless text
        # As create_note and `gori run notes update` refuse it; delete_note removes a note.
        return with_event(err("'text' is empty — a note needs a body (delete_note removes one)", "INVALID_ARGUMENT", field: "text"), "note #{id}") if text.empty?

        # The id is looked up INSIDE the write transaction — see `create_note`. That is also
        # what makes `Missing` trustworthy: it is "not in the set this write is amending",
        # not "not in a copy we read some milliseconds ago".
        case Notes.update(store, id, text)
        when .missing?
          return with_event(not_found("no note with id #{id}"), "note #{id}")
        when .busy?
          return with_event(busy("note NOT updated (store busy or unwritable); it is unchanged"), note_feed(id, text))
        end

        with_event(Result.new({id: id, message: "Note updated successfully"}.to_json), note_feed(id, text))
      end

      @[Tool("delete_note", gated: true, agent_action: true, permission: "write", open_world: false, feature: "notes")]
      private def delete_note(h) : Result
        id = required_id(h, "id")
        # The title is read before the delete. The write itself still decides whether the
        # id was in the set it amended; this line is only the feed's label.
        entry = Notes.load(store).notes.find { |n| n.id == id }
        note = entry ? note_feed(id, entry.text) : "note #{id}"

        case Notes.delete(store, id)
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

      # The tools/list schemas for the note tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_notes_tools(j : JSON::Builder) : Nil
        tool j, "list_notes",
          "List project notes (title cut to #{NOTE_TITLE_MAX} chars, line count, ...). `current_id` is " \
          "the open note (null if none); each row's `current` says the same." do |s|
          s.field "limit", limitprop("max rows", NOTES_LIMIT)
          s.field "offset", intprop("start row (default 0)")
        end

        tool j, "get_note", "Full text and metadata of a note." do |s|
          s.field "id", intprop("note id"), required: true
        end

        return unless @allow_actions

        tool j, "create_note", "Create a note." do |s|
          s.field "text", strprop("the note's text"), required: true
        end

        tool j, "update_note", "Replace a note's text." do |s|
          s.field "id", intprop("note id"), required: true
          s.field "text", strprop("new text"), required: true
        end

        tool j, "delete_note", "Delete a note." do |s|
          s.field "id", intprop("note id"), required: true
        end
      end
    end
  end
end
