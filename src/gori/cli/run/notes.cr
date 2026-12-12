require "digest/sha256"

# `gori run notes` — read the project's notes (list, show one, or --all),
# or write them (create, delete). Notes are addressed by their 1-based list
# position <n> (the same number `notes <n>` and the listing show); show, `update` and `delete`
# also take `--id ID`, the stable id the listing prints as "(id N)", and `--position N`; under
# `--json` a bare <n> that is also another note's id is refused as ambiguous (`resolve_note_index`).
module Gori
  module CLI
    module Run
      @[Subcommand("notes", help: [
        {"notes [<n>|--id ID]", "Read or write the project's notes (list, <n>, --all, create)"},
        {"notes update <n>|--id ID", "Replace (or --append to) the text of the note at list position <n>"},
        {"notes delete <n>|--id ID", "Delete the note at 1-based list position <n> (needs --yes)"},
      ])]
      private def self.cmd_notes(args : Array(String)) : Nil
        case sub = args.first?
        when "create" then cmd_notes_create(args[1..])
        when "update", "edit", "append"
          cmd_notes_update(args[1..], append: args.first == "append")
        when "delete", "rm" then cmd_notes_delete(args[1..])
        when "list"         then cmd_notes_read(args[1..])
        else
          # `notes` takes a bare `<n>`, so `verb_token?` alone cannot decide: "3" is a verb token
          # but is legitimately DATA. Only a NON-NUMERIC bare word can have been meant as a verb.
          # Without this, `notes remove 2` aborted with "too many arguments (expected at most one
          # note number)" — non-zero, so never the silent no-op class, but it never told the
          # operator that notes has verbs and `remove` is not one, unlike its issues/links siblings.
          if (s = sub) && verb_token?(s) && !s.each_char.all?(&.ascii_number?)
            usage_abort("gori run notes: unknown subcommand '#{CLI::Output.term_safe(s)}' " \
                        "(create, update/append, delete/rm, list) — or pass a note number")
          end
          cmd_notes_read(args)
        end
      rescue Notes::RevisionConflict
        reason = "project or notes changed — read notes --json --meta and check the result before retrying"
        puts failure_json(reason, "conflict", "REVISION_CONFLICT") if json_stdout?
        abort "gori run notes: #{reason}"
      end

      private def self.note_revision(doc : Notes::Doc, project_id : String) : String
        Digest::SHA256.hexdigest(project_id + ":" + Notes.serialize(doc.cur, doc.notes, doc.next_id))
      end

      private def self.expected_notes(doc : Notes::Doc, project_id : String, revision : String?) : Notes::Doc?
        return unless revision
        raise Notes::RevisionConflict.new unless revision == note_revision(doc, project_id)
        doc
      end

      private def self.note_revision_option(p : OptionParser, &set : String ->) : Nil
        previous = nil.as(String?)
        p.on("--if-revision=HASH", "Only write if the project and notes still match notes --json --meta") do |value|
          previous = once(previous, value, "--if-revision")
          usage_abort("gori run notes: expected the revision from notes --json --meta") unless value.matches?(/\A[0-9a-f]{64}\z/)
          set.call(value)
        end
      end

      # Only the registry's own gori.db owns the directory's ID. Two standalone
      # files in one directory must stay distinct, even when opened through aliases.
      private def self.note_project_id(project : Project) : String
        path = Paths.canonical_file(project.db_path)
        if File.basename(path) == Project::DB_FILE && File.dirname(File.dirname(path)) == Paths.canonical_file(Paths.projects_dir)
          registered = Project.new(project.name, path)
          if id = ProjectRegistry.new(Paths.projects_dir).id_of(registered)
            return id if id.matches?(/\A[0-9a-f]{8}\z/i)
          end
        end
        "db:#{Digest::SHA256.hexdigest(path)}"
      end

      private def self.check_note_read_options(args : Array(String)) : Nil
        if args.first? == "--json" && (verb = args[1]?) && verb.in?("list", "create", "update", "append", "delete")
          usage_abort("gori run notes: put --json after the verb, e.g. gori run notes #{verb} --json")
        end
      end

      private def self.cmd_notes_read(args : Array(String)) : Nil
        check_note_read_options(args)
        proj = ProjectFlags.new
        format = :text
        all = false
        meta = false
        note_id : Int64? = nil
        position : Int32? = nil

        positional = parse_args(args, "gori run notes") do |p|
          p.banner = <<-HELP
            Usage: gori run notes [list|<n>|--id ID|--position N] [options]

            List summaries, read one note, or pass --all for full text. Under --json, an
            ambiguous number is refused. Reuse --project and --id across calls.

            Examples:
              gori run notes list --project demo --json --meta
              gori run notes create --project demo --text "Minutes" --json
              gori run notes --project demo --id 1 --json
              gori run notes append --project demo --id 1 --text "Done" --json --brief
              gori run notes update --project demo --id 1 --text "Revised" --json
              gori run notes delete --project demo --id 1 --yes

            JSON goes to stdout, diagnostics to stderr. After a lost reply, read back
            before repeating a write. Use --if-revision on writes to reject stale state.
            HELP
          project_options(p, proj, "read")
          p.on("--meta", "With --json, wrap the list with project_id and revision for guarded writes") { meta = true }
          p.on("--all", "Print full titles and bodies (list titles are limited to 120 characters)") { all = true }
          p.on("--id=ID", "Print the note with this stable id (the listing's \"id N\") instead of <n>") { |v| note_id = parse_note_id(v, note_id, "gori run notes") }
          p.on("--position=N", "Print the note at this 1-based list position, even where N is also another note's id") { |v| position = parse_note_index(v, position) }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        index = note_read_position(positional, note_id, position, all, meta, format)
        project = resolve_read_project(proj.name, proj.db)
        with_store(project, read_only: true) do |store|
          project_id = note_project_id(project)
          doc = Notes.load(store)
          if meta
            puts note_list_metadata(doc, project_id, all)
          elsif index || note_id
            # The resolver `update` and `delete` use, so a script passing the id `--json` printed
            # is refused rather than shown another note.
            show_note(doc, resolve_note_index(store, doc, index, note_id, "gori run notes", format, !position.nil?), format, project_id)
          elsif all
            show_all_notes(doc, format, project_id)
          else
            list_notes(doc, format, project_id)
          end
        end
      end

      private def self.note_read_position(positional : Array(String), note_id : Int64?, position : Int32?,
                                          all : Bool, meta : Bool, format : Symbol) : Int32?
        usage_abort("gori run notes: too many arguments (expected at most one note number)") if positional.size > 1
        usage_abort("gori run notes: pass one of <n>, --position N or --id ID") if [!positional.empty?, note_id, position].count(&.itself) > 1
        index = position || parse_note_index(positional.first?)
        usage_abort("gori run notes: --meta requires --json") if meta && format != :json
        usage_abort("gori run notes: --all and --meta are list options, omit the note selector") if (index || note_id) && (all || meta)
        index
      end

      private def self.note_list_metadata(doc : Notes::Doc, project_id : String, all : Bool) : String
        JSON.build do |j|
          j.object do
            j.field "project_id", project_id
            j.field "revision", note_revision(doc, project_id)
            j.field("notes") { j.raw CLI::Output.notes_array_json(doc, with_text: all, project_id: project_id) }
          end
        end
      end

      private def self.cmd_notes_create(args : Array(String)) : Nil
        proj = ProjectFlags.new
        text : String? = nil
        format = :text

        revision = nil.as(String?)
        positional = parse_args(args, "gori run notes create") do |p|
          p.banner = "Usage: gori run notes create [--text TEXT] [options]\n\n" \
                     "Create a note. Body comes from --text, else the positional args,\n" \
                     "else STDIN. Repeated creates add separate notes unless guarded by --if-revision."
          project_options(p, proj, "update")
          note_revision_option(p) { |value| revision = value }
          p.on("--text=TEXT", "Note body (else positional args, else STDIN)") { |v| text = v }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        # Same refusal as `notes update`: `--text x extra words` saved "x" and dropped the rest.
        usage_abort("gori run notes create: pass the text as --text or as positional words, not both") if text && !positional.empty?
        body = text || (positional.empty? ? nil : positional.join(' '))
        body ||= read_stdin_fallback(STDIN, "gori run notes", "note text") unless STDIN.tty?
        usage_abort("gori run notes create: no note text (use --text, positional args, or pipe via STDIN)") if body.nil? || body.empty?

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          # `Notes.create` — the READ, the merge and the write in one transaction. Reading the
          # set here and writing it back was two statements, and a peer (a TUI on the same
          # project, a `gori mcp`, a second shell) that appended between them had its note
          # erased by our commit while both calls printed success. Minting the id inside the
          # transaction matters just as much: `next_id` read out here is the SAME number the
          # peer read, so two concurrent creates claimed one id and the merge treated the
          # second as an EDIT of the first.
          #
          # `cur` is left on the note just created — `gori run notes create` is the operator
          # saying "this is what I am working on now", the same thing `^N` means in the TUI
          # — which is what `Notes.create` persists.
          project_id = note_project_id(project)
          expected = expected_notes(Notes.load(store), project_id, revision) if revision
          new_id = Notes.create(store, body, expected: expected)
          new_id || busy_abort("gori run notes create", "project is busy (write did not commit) — try again", store)
          # The position is a DISPLAY figure read back after the commit, so it names the note
          # where it actually landed among a peer's; a peer that deletes it in that instant
          # leaves nothing to number, and the id is then the only honest thing to print.
          puts note_created_output(Notes.load(store), new_id, format, store, project_id)
        end
      end

      # `gori run notes update <n>` (#1388) — MCP's `update_note`, addressed by the list position
      # every other `notes` verb takes. `--append` (or the `append` verb) adds to the note
      # instead of replacing it. The text comes from where `notes create` takes it: --text, the
      # positional words after <n>, or a pipe.
      private def self.cmd_notes_update(args : Array(String), *, append : Bool = false) : Nil
        proj = ProjectFlags.new
        text : String? = nil
        note_id : Int64? = nil
        position : Int32? = nil
        format = :text

        brief = false
        revision = nil.as(String?)
        positional = parse_args(args, "gori run notes update") do |p|
          p.banner = "Usage: gori run notes update <n> [--append] [--text TEXT | TEXT…] [options]\n" \
                     "       gori run notes update|append --id ID [--text TEXT] [options]\n       gori run notes append <n> [--text TEXT | TEXT…] [options]\n\n" \
                     "Replace the text of the note at 1-based list position <n> (or stable --id ID), or\n" \
                     "add to it with --append. With --id, supply text via --text or STDIN.\n" \
                     "Under --json, a bare <n> that is also the id of a note at another position is refused: pass --position N or --id N."
          p.on("--brief", "With --json, return the updated summary without the body") { brief = true }
          p.on("--append", "Add the text on a new line after the note's current text instead of replacing it") { append = true }
          p.on("--id=ID", "Address the note by its stable id (the listing's \"id N\") instead of <n>") { |v| note_id = parse_note_id(v, note_id, "gori run notes update") }
          p.on("--position=N", "Address the note by its 1-based list position, even where N is also another note's id") { |v| position = parse_note_index(v, position) }
          project_options(p, proj, "update")
          note_revision_option(p) { |value| revision = value }
          p.on("--text=TEXT", "The text (else the words after <n>, else STDIN)") { |v| text = v }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        usage_abort("gori run notes update: --brief requires --json") if brief && format != :json
        n = note_update_position(positional, note_id, position)
        body = note_update_text(text, n && !position ? positional[1..] : positional)
        project = resolve_read_project(proj.name, proj.db)
        store = open_store(project)
        apply_note_update(store, n, note_id, body, append, format, note_project_id(project), revision: revision, brief: brief, explicit: !position.nil?)
      end

      private def self.note_update_position(positional : Array(String), note_id : Int64?, position : Int32?) : Int32?
        usage_abort("gori run notes update: pass --position N or --id ID, not both") if note_id && position
        # With --id there is no <n>, so a word left over would be read as the text: `update 3
        # --id 7` would overwrite note 7 with "3". Refused, as `notes delete` refuses the pair.
        usage_abort("gori run notes update: pass <n> or --id ID, not both (with --id, give the text as --text or on STDIN)") if note_id && !positional.empty?
        # `--position N` takes <n>'s place, so a leading number is a second <n>, not text:
        # `update 2 --position 3 hello` wrote "2 hello" into note 3.
        usage_abort("gori run notes update: pass <n> or --position N, not both (with --position, give text that starts with a number as --text)") if position && positional.first?.try(&.to_i?)
        # `--position N` takes the place of <n>, so the words after it are all text.
        note_id ? nil : (position || parse_note_index(positional.first?) || usage_abort("gori run notes update: missing <n> (or --id ID)"))
      end

      # The text for `notes update`: --text, else the words after <n>, else a pipe. An empty
      # replacement would blank the note and an empty append would do nothing — neither is what
      # a script that lost its input meant, so both are refused.
      private def self.note_update_text(text : String?, words : Array(String)) : String
        usage_abort("gori run notes update: pass the text as --text or as words after <n>, not both") if text && !words.empty?
        body = text || (words.empty? ? nil : words.join(' '))
        body ||= read_stdin_fallback(STDIN, "gori run notes", "note text") unless STDIN.tty?
        usage_abort("gori run notes update: no note text (use --text, words after <n>, or pipe via STDIN)") if body.nil? || body.empty?
        body
      end

      private def self.apply_note_update(store : Store, n : Int32?, note_id : Int64?, body : String,
                                         append : Bool, format : Symbol, project_id : String, *, revision : String?, brief : Bool, explicit : Bool = false) : Nil
        doc = Notes.load(store)
        expected = expected_notes(doc, project_id, revision)
        # By the note's STABLE id, inside the write transaction — see `Notes.update`.
        id = doc.notes[resolve_note_index(store, doc, n, note_id, "gori run notes update", format, explicit)].id
        case Notes.update(store, id, body, append: append, expected: expected)
        when .busy?
          busy_abort("gori run notes update", "project is busy (write did not commit) — try again", store)
        when .missing?
          not_found_abort("gori run notes update", "note (id #{id}) was deleted before it could be updated", format, store)
        end
        after = Notes.load(store)
        idx = after.notes.index { |e| e.id == id }
        if format == :json
          # A peer deleted it between the commit and this read. Say that the update committed.
          i = idx || not_found_abort("gori run notes update", "note (id #{id}) was updated, but it was gone before it could be read back", format, store)
          puts CLI::Output.note_object_json(i, after.notes[i], current: after.cur == i, with_text: !brief, project_id: project_id)
        else
          puts "#{note_ref(idx, id)} #{append ? "appended to" : "updated"}."
        end
      ensure
        store.close
      end

      # What `notes create` prints, from the set read back after the commit. `--format json`
      # (#1117) is the note's row from `gori run notes --format json` — the listing view, so
      # no `text`: the caller just supplied it — with `id` the stable id and `index` the
      # position the text sentence names. A note a peer deleted in that instant has no row,
      # so text reports the id alone and JSON reports a failed readback after the write.
      private def self.note_created_output(doc : Notes::Doc, new_id : Int64, format : Symbol,
                                           store : Store? = nil, project_id : String? = nil) : String
        idx = doc.notes.index { |n| n.id == new_id }
        if format == :json
          i = idx || not_found_abort("gori run notes create", "note (id #{new_id}) was created, but it was gone before it could be read back", format, store)
          CLI::Output.note_object_json(i, doc.notes[i], current: doc.cur == i, with_text: false, project_id: project_id)
        else
          "#{note_ref(idx, new_id)} created."
        end
      end

      # How a write names the note it touched: the list position AND the stable id, since
      # `notes` addresses by the first and `links --note` by the second. A note a peer deleted
      # in that instant has no position, so the id alone is the honest name.
      private def self.note_ref(idx : Int32?, id : Int64) : String
        idx ? "Note #{idx + 1} (id #{id})" : "Note (id #{id})"
      end

      # The 0-based index of the note `<n>`, `--position N` (`explicit`) or `--id ID` names, or
      # abort naming what is missing or ambiguous.
      private def self.resolve_note_index(store : Store, doc : Notes::Doc, n : Int32?, id : Int64?, cmd : String,
                                          format : Symbol = :text, explicit : Bool = false) : Int32
        if id
          doc.notes.index { |e| e.id == id } || not_found_abort(cmd, "no note with id #{id}", format, store)
        else
          n ||= usage_abort("#{cmd}: missing note number or --id", store: store)
          if err = note_position_error(doc, n, explicit, format == :json)
            n > doc.size ? not_found_abort(cmd, err, format, store) : usage_abort("#{cmd}: #{err}", store: store)
          end
          n - 1
        end
      end

      # Why `<n>` names no one note, or nil. A bare `<n>` is a list position, while `--json`
      # prints each note's `id` first, so a script passing an id deleted whichever note sat at
      # that position. Under `--json` (the script contract) a bare `<n>` that is ALSO the id of
      # a note at another position is therefore refused, naming both readings. Without it, `<n>`
      # is the position a person reads off the listing, as always: notes made here get
      # sequential ids, so after one delete nearly every position is some other note's id, and
      # the reply names the note it touched. `--position N` (`explicit`) says which is meant.
      def self.note_position_error(doc : Notes::Doc, n : Int32, explicit : Bool = false, json : Bool = false) : String?
        at = explicit ? nil : doc.notes.index { |e| e.id == n }
        if n > doc.size
          "no note ##{n} (this project has #{Gori.plural(doc.size, "note")})" \
          "#{at.try { |i| "; id #{n} is note ##{i + 1} — pass --id #{n}" }}"
        elsif json && at && at != n - 1
          "#{n} is ambiguous: note ##{n} is id #{doc.notes[n - 1].id}, and id #{n} is note ##{at + 1} — " \
          "pass --position #{n} or --id #{n}"
        end
      end

      # `gori run notes delete <n> --yes` — remove one note by its 1-based list position.
      #
      # `--yes` is required for the reason the rest of the delete family requires it, only more
      # so: a note is prose the operator typed, and unlike a flow or a fuzz run there is no
      # capture or re-run that reproduces it. The TUI already confirms here — `notes.close` puts
      # up a "Its text will be discarded" modal and `notes.clear` another — and headless was the
      # one surface that took the number and ran.
      #
      # MCP is NOT covered by that and this comment does not claim it is: `delete_note` is
      # `gated:`, but the gate is a per-SERVER enable, which is why `clear_history` and
      # `delete_repeaters` each ask for `confirm:true` on top of it. `delete_note` asks for
      # nothing, and closing that is a change to the MCP contract rather than to this file.
      private def self.cmd_notes_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        yes = false
        note_id : Int64? = nil
        position : Int32? = nil
        format = :text

        revision = nil.as(String?)
        positional = parse_args(args, "gori run notes delete") do |p|
          p.banner = "Usage: gori run notes delete <n>|--id ID --yes [options]\n\n" \
                     "Delete the note at 1-based list position <n> (as shown by `notes`), or by its stable --id ID.\n" \
                     "Under --json, a bare <n> that is also the id of a note at another position is refused: pass --position N or --id N."
          p.on("-y", "--yes", "Confirm the deletion (required — there is no interactive prompt here)") { yes = true }
          p.on("--id=ID", "Address the note by its stable id (the listing's \"id N\") instead of <n>") { |v| note_id = parse_note_id(v, note_id, "gori run notes delete") }
          p.on("--position=N", "Address the note by its 1-based list position, even where N is also another note's id") { |v| position = parse_note_index(v, position) }
          project_options(p, proj, "update")
          note_revision_option(p) { |value| revision = value }
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end

        n_arg = note_delete_position(positional, note_id, position)

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          persisted = Notes.load(store)
          project_id = note_project_id(project)
          expected = expected_notes(persisted, project_id, revision)
          idx = resolve_note_index(store, persisted, n_arg, note_id, "gori run notes delete", format, !position.nil?)
          n = idx + 1
          target = persisted.notes[idx]
          # Gated AFTER the note is resolved, so the refusal can name the text that would go —
          # and after the "no note #n" abort, so a typo'd number still gets the specific answer.
          #
          # NOT free: `open_store` above already migrated the schema and re-spelled the stored
          # env tokens, so a refused invocation is not a no-op on disk. It stays here anyway,
          # because resolving the position on a separate read-only handle and reopening for
          # write would let a peer's insert or delete land between the two — and `n` is a
          # POSITION, so the note this refusal names would no longer be the note the second
          # handle deletes. One handle is what keeps the name honest.
          if err = note_delete_confirmation_error(n, target, yes)
            usage_abort("gori run notes delete: #{err}", store: store)
          end
          target_id = target.id
          case Notes.delete(store, target_id, expected: expected)
          when .busy?
            busy_abort("gori run notes delete", "project is busy (write did not commit) — try again", store)
          when .missing?
            not_found_abort("gori run notes delete", "note (id #{target_id}) was already deleted", format, store)
          end
          puts format == :json ? deleted_json("id", target_id, project_id: project_id) : "#{note_ref(idx, target_id)} deleted."
        end
      end

      # The position `notes delete` was given (`<n>` or `--position N`), nil under `--id`, or
      # abort when the three are combined or none is given.
      private def self.note_delete_position(positional : Array(String), note_id : Int64?, position : Int32?) : Int32?
        usage_abort("gori run notes delete: pass one of <n>, --position N or --id ID") if (note_id || position) && !positional.empty? || note_id && position
        usage_abort("gori run notes delete: missing <n> (or --id ID)") if positional.empty? && !note_id && !position
        usage_abort("gori run notes delete: too many arguments (expected one note number)") if positional.size > 1
        position || parse_note_index(positional.first?)
      end

      # The refusal `notes delete` owes an operator who did not pass --yes, or nil when they
      # did. Split from the delete itself so a spec can pin the wording — `cmd_notes_delete`
      # ends in `abort`, which a spec cannot drive (the same reason `delete_confirmation_error`
      # is its own method in `history.cr`).
      #
      # The target is NAMED, where `repeater delete`'s gate only counts: a note is addressed by
      # its 1-based LIST POSITION, so `notes delete 2` means a different note once an earlier
      # one is gone, and the first line is the only thing that tells the operator whether the
      # number they typed is the note they meant. A blank note has no first line, and echoing
      # the listing's "note N" fallback here would repeat the number back as if it were a name,
      # so that case says nothing extra.
      #
      # It still REFUSES a blank note, where the TUI's `notes.close` skips its modal for one.
      # That is not drift: the TUI calls a note blank on the buffer the operator is looking at,
      # while this reads the last COMMITTED text, and a peer typing into that note in a TUI or
      # through `update_note` has not committed yet. So the sentence stays true of a blank note
      # too — "cannot be recovered", not "its text exists nowhere else", which would be a claim
      # about text this surface cannot see.
      #
      # Takes the ENTRY, not a title: `Notes.title` splits the whole note body, and the happy
      # `--yes` path must not pay for a string the first line here throws away.
      private def self.note_delete_confirmation_error(n : Int32, entry : Notes::NoteEntry, yes : Bool) : String?
        return nil if yes
        named = Notes.title(entry.text).try { |t| " (#{note_title_for_message(t)})" } || ""
        "refusing to delete note ##{n}#{named} without --yes; positions shift when a note is " \
        "removed, and a deleted note cannot be recovered"
      end

      # A note's first line, fit to print inside a one-line terminal message.
      #
      # Clamped BEFORE it is scrubbed, so the work is proportional to the message rather than
      # to the note: a note body is unbounded (`notes create` reads STDIN) and can be one very
      # long line, and scrubbing all of it to keep 39 characters is a copy of the whole thing.
      #
      # `CLI::Output.term_safe`, NOT `Issues::Export.one_line` — which is what MCP wraps this
      # same title in. The two are not interchangeable here: `one_line` collapses `[[:cntrl:]]`,
      # which is Cc ONLY, while `term_safe` tests Crystal's `Char#control?`, which is Cc AND Cf.
      # Cf is the class that matters for a line a terminal renders — U+202E and the bidi
      # isolates reverse the display without changing a byte, so an operator checking "is this
      # the note I meant" could be shown a name that is not the one that would go. See the same
      # reasoning spelled out at `CLI::Settings.unsafe_char?`.
      #
      # `inspect` last, for the quotes: a first line containing one cannot forge the end of the
      # name. It escapes, so the rendered name can exceed the clamp — the clamp bounds the
      # note's characters, not the printed width.
      private def self.note_title_for_message(title : String) : String
        clamped = title.size > 40 ? "#{title[0, 39]}…" : title
        CLI::Output.term_safe(clamped).inspect
      end

      private def self.parse_note_id(value : String, previous : Int64?, cmd : String) : Int64
        usage_abort("#{cmd}: --id is given twice — pass it once") if previous
        value.to_i64? || usage_abort("#{cmd}: invalid --id #{value.inspect} (expected an integer)")
      end

      private def self.parse_note_index(arg : String?, previous : Int32? = nil) : Int32?
        usage_abort("gori run notes: --position is given twice — pass it once") if previous
        return nil unless arg
        n = arg.to_i?
        usage_abort("gori run notes: invalid note number '#{arg}' (expected a positive integer)") unless n && n > 0
        n
      end

      # Print one note (`idx` 0-based) in full: its exact text, or a full JSON object.
      private def self.show_note(doc : Notes::Doc, idx : Int32, format : Symbol, project_id : String) : Nil
        entry = doc.notes[idx]
        text = entry.text
        if format == :json
          puts CLI::Output.note_object_json(idx, entry, current: doc.cur == idx, with_text: true, project_id: project_id)
        else
          STDOUT.puts Issues::Export.scrub_controls(text)
        end
      end

      private def self.show_all_notes(doc : Notes::Doc, format : Symbol, project_id : String) : Nil
        if format == :json
          puts CLI::Output.notes_array_json(doc, with_text: true, project_id: project_id)
        elsif doc.empty?
          STDERR.puts "no notes"
        else
          doc.texts.each_with_index do |text, i|
            puts "" if i > 0
            puts "=== note #{i + 1}: #{CLI::Output.note_label(i, text)}#{doc.cur == i ? " *" : ""} ==="
            STDOUT.puts Issues::Export.scrub_controls(text)
          end
        end
      end

      private def self.list_notes(doc : Notes::Doc, format : Symbol, project_id : String) : Nil
        if format == :json
          puts CLI::Output.notes_array_json(doc, with_text: false, project_id: project_id)
        elsif doc.empty?
          STDERR.puts "no notes"
        else
          doc.notes.each_with_index do |entry, i|
            text = Issues::Export.scrub_controls(entry.text)
            puts CLI::Output.note_row_text(i, entry.id, text, current: doc.cur == i)
          end
        end
      end
    end
  end
end
