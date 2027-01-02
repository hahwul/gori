require "termisu"
require "../capture_lock"
require "../disk_space"
require "../open_lock"
require "../capture_status"
require "../agent_presence"
require "../project"
require "../project_registry"
require "../project_archive"
require "../project_search"
require "../update"
require "../fuzzy"
require "./geometry"
require "./hint_row"
require "./layout"
require "./screen"
require "./text_field"
require "./fmt"
require "./theme"
require "./frame"
require "./confirm_dialog"
require "./project_marks"
require "./project_picker_layout"
require "./picker_wallpaper"
require "./custom_wallpaper"
require "./notifications"
require "./companion"
require "./settings_view"
require "./preferences_view"
require "./compact_overlay"
require "./project_search_overlay"
require "./export_overlay"
require "./import_overlay"
require "./name_prompt_overlay"
require "./tag_input"
require "./paste_gate"
require "./line_edit"
require "./viewport"
require "../plural"

module Gori::Tui
  # The startup screen: choose a project to open. New + Temp are always shown at
  # the top. Below them is a Search row (the "search area"). Arrow down to it to
  # "enter" search, then typing narrows the list below it: fuzzy (Gori::Fuzzy,
  # best-first) on the display name, then a substring of the directory slug, the short
  # id or the bound workspace path — the same vocabulary `gori run project list
  # --query` and MCP `list_projects{query}` accept (see ProjectPicker.narrow).
  # Search is *not* live on every keystroke
  # from anywhere (avoids the previous always-on filter which felt inconvenient).
  # On a project row, Space opens a small action menu (open / rename / delete) —
  # same discovery surface as the in-session space menu, scoped to the picker.
  # Each row shows the project's size and last activity. The two lines under the card belong
  # to the project the cursor is on: its flow and issue counts and creation date (counted off
  # the render path, see `tick_census`), then its tags.
  # Use arrows + ↵ , Space, ctrl-n/ctrl-t/ctrl-d etc. Returns chosen Project or nil
  # to quit. Monochrome, keyboard-first (Grok Build feel).
  #
  # The list also MARKS (ProjectMarks): Tab / ⇧Tab flip a project's mark and step, ⇧↑/⇧↓
  # extend a range, ctrl-a marks the whole filter, esc clears. The space menu's Delete then
  # acts on the marks if any are set, else the cursor row — the one target rule History and
  # the Issues list use. The chords deviate from the app-wide `t` / ⇧T ON PURPOSE and cannot
  # be "fixed" back: on this screen every printable key types into the search box (see
  # handle_list), so `t` would filter rather than mark. Tab is fzf's toggle in exactly this
  # shape of list, and ctrl-a is the same select-all everything else spells ⇧T.
  #
  # ctrl-f searches the captured FLOWS of every project rather than their names (#1229, see
  # ProjectSearchOverlay). A chord for the same reason: every printable key is already the
  # name filter's.
  class ProjectPicker
    # Throttle flock + status-file probes so the 50 ms poll loop doesn't hammer
    # the filesystem on every visible project row every frame.
    RUNNING_PROBE_TTL = 400.milliseconds
    # How often the list re-reads the registry for a project a peer (`gori run project new` /
    # `rename` / `rm`, MCP `create_project`) changed — see `tick_registry`.
    REGISTRY_POLL = 1.second

    record RunningProbe, at : Time::Instant, held : Bool, status : CaptureStatus::Status?,
      agents : Int32, size : String, idle : String, last_modified : Time?

    # A project's flow and issue counts (`Store.project_census`; nil = could not tell) and the
    # `last_modified` they were counted at.
    record Census, measured_at : Time::Instant, seen : Time?, flows : Int64?, issues : Int64?

    # Opening a database is not free, so a count is taken again only for a project written
    # to since, and at most this often: a live session moves its WAL's mtime on every flow.
    CENSUS_REFRESH = 2.seconds

    # One row in the project-list space menu (mnemonic key → action).
    record SpaceEntry, key : Char, label : String, action : Symbol

    # The letters are the app's own, so a mnemonic means one thing on both sides of the
    # picker: rename is `e` as it is on every sub-tab strip, export `E` as on Issues, Notes
    # and the Sitemap, clear marks `N` as on every marked list, delete `d` and open `o`.
    # Compress and Import archive have no in-app counterpart. Case is significant, as it is
    # in the app, so `e` and `E` are two entries rather than one.
    SPACE_ENTRIES = [
      SpaceEntry.new('o', "Open", :open),
      SpaceEntry.new('e', "Rename", :rename),
      SpaceEntry.new('c', "Compress", :compress),
      SpaceEntry.new('E', "Export (cursor)", :archive_export),
      SpaceEntry.new('i', "Import archive", :archive_import),
      SpaceEntry.new('d', "Delete", :delete),
    ]
    IMPORT_ONLY_ENTRIES = [SpaceEntry.new('i', "Import archive", :archive_import)]

    # The menu while marks are set. Delete is the batch verb and says so; the other four
    # are named SINGLE-target explicitly, the way the Runner tags its HISTORY_CURSOR_ONLY
    # verbs, so a menu opened over 3 marks can't read as an offer to do all four:
    #   • Open returns ONE project (that is the picker's whole return value).
    #   • Rename edits one display name.
    #   • Compress measures and VACUUMs synchronously on this event loop, with a per-project
    #     byte estimate in its popup — N of those is N multi-second freezes and an estimate
    #     that would be a fiction for every individual project.
    #   • Export snapshots the cursor project; archives don't combine marked projects.
    # Import always creates a separate project and applies to no marked target.
    # Clear marks is the in-app `*.mark-clear` entry, letter included.
    #
    # The order is the unmarked menu's, with Clear marks slotted in ahead of Delete: rows
    # never swap places when a mark is set, and the destructive entry renders last, as the
    # app's DANGER band does.
    #
    # Class-level and pure so the labels a destructive menu shows can be pinned in a spec:
    # the picker holds a live Termisu and cannot be built in one.
    def self.space_entries(marked : Int32) : Array(SpaceEntry)
      return SPACE_ENTRIES if marked <= 0
      [
        SpaceEntry.new('o', "Open (cursor)", :open),
        SpaceEntry.new('e', "Rename (cursor)", :rename),
        SpaceEntry.new('c', "Compress (cursor)", :compress),
        SpaceEntry.new('E', "Export (cursor)", :archive_export),
        SpaceEntry.new('i', "Import archive", :archive_import),
        SpaceEntry.new('N', "Clear marks", :mark_clear),
        SpaceEntry.new('d', "Delete #{Gori.plural(marked, "project")}", :delete),
      ]
    end

    # The row the picker opens on: the most recently used project (the registry lists MRU
    # first, below the three pinned rows), so a returning user's ↵ reopens their work rather
    # than creating a project. `+ New project` only when there is nothing to reopen.
    def self.initial_selection(project_count : Int32) : Int32
      project_count > 0 ? 3 : 0
    end

    # The mark count appended to the list divider, or "" with nothing marked (so an unmarked
    # picker's divider stays byte-identical to what it always drew).
    def self.mark_chip(marked : Int32, hidden : Int32) : String
      return "" if marked <= 0
      hidden > 0 ? " · #{marked} marked (#{hidden} hidden)" : " · #{marked} marked"
    end

    # `notice` is why the caller is showing the picker rather than a project — a session
    # that failed to open (a bad `--db`, an unreadable store). It rides the same h-3 row as
    # the update notice but in red, because without it a failed open is indistinguishable
    # from an empty gori: the operator lands on "no projects yet" and concludes their
    # capture is gone. See App#open_and_run.
    def initialize(@term : Termisu, @registry : ProjectRegistry, notice : String? = nil,
                   resume_search : ProjectSearchOverlay? = nil)
      @open_error = notice
      refresh_wallpaper
      # Held as the base Backend: TermisuBackend is generic over the terminal type.
      @backend = TermisuBackend.new(@term).as(Backend)
      # ENTRIES, not `list`: the search narrows on the same spellings (and tags) the two headless
      # listings do (see `ProjectPicker.narrow`), and those live in sidecars the registry
      # reads once per project here rather than per keystroke.
      # Count this snapshot as the first poll, even on a slow filesystem.
      @registry_polled_at = Time.instant
      @entries = @registry.entries
      # Derived ONCE per registry read, both of them. `@projects` keeps the unfiltered array
      # allocation-free for the idle path (see `filtered_projects`), and `@discriminators` is
      # constant between mutations while `render_list` runs ~20×/s on the idle poll.
      @projects = @entries.map(&.project).as(Array(Project))
      @discriminators = ProjectPicker.row_discriminators(@entries).as(Hash(String, String))
      # Shown only under the card for the project row the cursor is on — never on the rows.
      @tags_by_dir = ProjectPicker.tags_by_dir(@entries).as(Hash(String, Array(String)))
      @census = {} of String => Census
      @project_query = TextField.new
      @selected = ProjectPicker.initial_selection(@projects.size)
      @results_scroll = 0
      @mode = resume_search ? :global_search : :list
      @name = ""
      @desc = ""
      @tag_input = TagInput.new([] of String, [] of {String, Int32})
      @new_field = :name # :name | :desc | :tags (only in :new mode)
      @resized = false   # set on a Resize event → next frame full-repaints
      @preedit = ""      # live IME composing text for the active field (search/name/desc)
      # Bracketed pastes: which pasted keys reach the mode under them (see PasteGate).
      @paste = PasteGate.new
      @paste_note_mode = nil.as(Symbol?) # the mode a paste was refused in, while its note shows
      # Delete confirmation (project deletion is irreversible — wipes its dir).
      @confirm = nil.as(ConfirmDialog?)
      # The projects a confirmed delete will wipe — a LIST because the space menu's Delete
      # acts on the mark set (see target_projects). Captured when the confirm opens, so a
      # cursor move or a peer's write between the question and the answer can't retarget it.
      @pending_deletes = [] of Project
      # Multi-select over the project rows; every batch verb reads it through target_projects.
      @marks = ProjectMarks.new
      # Space menu over a project row (open/rename/compress/export/import/delete).
      @space_selected = 0
      @space_project = nil.as(Project?)
      @archive_export_overlay = nil.as(ExportOverlay?)
      @archive_import_overlay = nil.as(ImportOverlay?)
      @archive_name_overlay = nil.as(NamePromptOverlay?)
      @archive_export_project = nil.as(Project?)
      @archive_export_destination = nil.as(ProjectArchive::ExportDestination?)
      @prepared_export = nil.as(ProjectArchive::PreparedExport?)
      @prepared_import = nil.as(ProjectArchive::PreparedImport?)
      # Compress scope popup (space → Compress): choose what to strip, confirm, VACUUM.
      # The picker holds no open Store, so it acts on the project's db file directly.
      @compact = nil.as(CompactOverlay?)
      @compact_project = nil.as(Project?)
      @compact_source = nil.as(Store::CompactSource?)
      # ctrl-f: the cross-project flow search, and the flow a hit asked `run`'s caller to open
      # the chosen project on (see focus_flow_id).
      @search = resume_search
      @search.try &.resume(@projects, @discriminators)
      @focus_flow_id = nil.as(Int64?)
      @pending_compact = nil.as(Store::CompactPlan?)
      # Which action a shared ConfirmDialog commits (:delete wipes the dir, :compress runs Store.compact).
      @confirm_kind = :delete
      # Transient one-line result shown above the hint after a compaction (green ok / red fail),
      # cleared on the next list keystroke.
      @flash = nil.as(String?)
      @flash_ok = true
      # Rename prompt (display name only — directory slug stays put).
      @pending_rename = nil.as(Project?)
      @rename_name = ""
      # The SAME unified Preferences modal used in-app (Ctrl+,), so pre-project settings
      # aren't a separate surface. Only :theme is allowed as an opener here — the picker
      # can host the theme card (below); it has no tabs/hosts/env/hotkeys editors, so those
      # rows stay hidden.
      @preferences = PreferencesView.new(Set{:theme})
      @theme_card = SettingsView.new # the theme picker opened from the modal's Theme row
      @theme_card.on_theme_scroll = -> { preview_theme }
      @theme_restore = "" # active theme name to revert to on esc (live preview)
      @running_cache = {} of String => RunningProbe
      @art_frame = 0  # entrance-animation clock for the brand art; advances each frame until ART_ANIM_DONE
      @star_frame = 0 # starfield twinkle clock; unlike @art_frame it never freezes (wraps via &+)
      # Startup update check (see start_update_check / reconcile_update_check / the
      # notice in render_list). The background fiber only writes @remote_latest +
      # @remote_ready; every Settings mutation stays on the main fiber.
      @update_started = false          # guard: kick the check off exactly once
      @update_reconciled = false       # guard: fold the result in exactly once
      @remote_latest = nil.as(String?) # fetched (or cached) latest version, normalized
      @remote_ready = false            # set last by the producer so the reader sees a consistent pair
      @fetched_live = false            # true when @remote_latest came from a live fetch (→ refresh the cache)
      @update_notice = nil.as(String?) # the one-line notice text, once a fresh update is available
      @update_notice_version = ""      # the version the notice is for (persisted as the read-once marker)
      @notice_persisted = false        # guard: write the read-once marker after the notice's first real paint
      # Miss Ring (settings:companion), same widget the session runs — off by default, and the
      # same zero-cost no-op while off. She has no notification ring to watch here (the
      # picker exists before any project), so the one thing she has to say beyond her
      # hello is handed to her directly — see announce_update / Companion#say.
      @companion = Companion.new(Notifications.new)
      @companion_started_at = nil.as(Time::Instant?) # when she first ticked — the hello's t0
      @update_line = nil.as(String?)                 # her form of the update notice, until she says it
      @update_spoken = false                         # she has said it → her line counts as the notice's paint
    end

    # Once-a-day cache window: skip the network probe when the last successful check
    # is this recent (still surfaces a not-yet-notified update from the cached value).
    UPDATE_CHECK_TTL = 24 * 60 * 60

    # The flow a cross-project search hit picked, for the caller to open the returned project
    # on (History with that flow's detail showing). nil for every other way `run` returns a
    # project — a getter beside the return value rather than a wider return type, because
    # the picker is rebuilt for every pass of the app loop and so cannot carry it stale.
    getter focus_flow_id : Int64?

    def search_on_return : ProjectSearchOverlay?
      @search if @focus_flow_id
    end

    def run : Project?
      start_update_check
      loop do
        reconcile_update_check
        tick_companion
        tick_registry
        @search.try(&.tick) if @mode == :global_search
        # Not while a refused paste is still arriving: nothing on screen changes until it
        # ends, and a frame per drained burst made a 220 KB refused paste take ~10 s.
        render unless @paste.refusing?
        # After the paint, so a keypress's repaint never waits behind a database open.
        tick_census
        # Drive the entrance animation off the idle poll cadence (~50 ms/frame):
        # the loop re-renders whenever poll_event times out, so bumping the clock
        # here plays the reveal once, then freezes at ART_ANIM_DONE (static after).
        @art_frame += 1 if @art_frame < ART_ANIM_DONE
        @star_frame &+= 1
        # Own event loop, so the Runner's ⌥-alias fold doesn't reach it — apply it here too
        # or ⌥N (new project) / ⌥, (preferences) would be dead on this screen.
        if ev = Keybind.dealias_event(@term.poll_event(50))
          result = handle_event(ev)
          # A paste's queued keys are handled as one burst (see PasteGate#drain). The stop
          # test runs after each event, so the drain never polls one it would then drop.
          unless result
            @paste.drain(@term) do |more|
              result = handle_event(Keybind.dealias_event(more) || more)
              !result.nil?
            end
          end
          case result
          when Project then return result
          when :quit   then return nil
          end
        end
        @term.leave_paste! if @paste.end_if_stalled
      end
    ensure
      @prepared_export.try(&.close)
      @prepared_import.try(&.close)
    end

    # One polled event, through the paste gate first (see PasteGate). Returns what `run` returns
    # on: a Project to open, :quit, or nil to keep going.
    private def handle_event(ev : Termisu::Event::Any) : Project | Symbol?
      case @paste.filter(ev) { |key| takes_pasted?(key) }
      in .absorb? then return nil
      in .refuse?
        set_flash(@paste.note, ok: false)
        @paste_note_mode = @mode
        return nil
      in .deliver?
      end
      @scrollbars.try(&.cancel) unless ev.is_a?(Termisu::Event::Mouse)
      result = dispatch_event(ev)
      drop_paste_note_on_leave
      result
    end

    # The refusal is about the screen it was refused on. Only handle_list and the two forms
    # clear `@flash` on a key, so leaving the space menu, a confirm or Settings by esc used to
    # carry "paste stopped at the line break" onto the list. Only the paste's own note goes:
    # a flash the new mode set on the way (a delete result, a too-small window) stays.
    private def drop_paste_note_on_leave : Nil
      return unless mode = @paste_note_mode
      return if @mode == mode
      @paste_note_mode = nil
      @flash = nil if PasteGate.note?(@flash)
    end

    private def dispatch_event(ev : Termisu::Event::Any) : Project | Symbol?
      unless ev.is_a?(Termisu::Event::Resize) || fits?(*@backend.size)
        return :quit if ev.is_a?(Termisu::Event::Key) && ev.ctrl_c?
        return nil unless @mode != :list && ev.is_a?(Termisu::Event::Key) && ev.key.escape?
      end

      case ev
      when Termisu::Event::Resize
        # termisu already resized its buffer to these dims; re-fit the backend grids in
        # lockstep off the same event dims, and force a full repaint next frame.
        @backend.resize(ev.width, ev.height)
        @resized = true
        nil
      when Termisu::Event::Key
        @companion.wake_on_input # any key re-arms Miss Ring's idle clock (self-gated while off)
        return paste_into_query(ev) if @paste.pasting? && @mode == :list
        case @mode
        when :new                 then handle_new(ev)
        when :confirm             then handle_confirm(ev)
        when :settings            then handle_preferences(ev)
        when :theme               then handle_theme(ev)
        when :space               then handle_space(ev)
        when :rename              then handle_rename(ev)
        when :compress            then handle_compress(ev)
        when :archive_export_path then handle_archive_export_path(ev)
        when :archive_import_path then handle_archive_import_path(ev)
        when :archive_import_name then handle_archive_import_name(ev)
        when :global_search       then handle_global_search(ev)
        else                           handle_list(ev)
        end
      when Termisu::Event::Mouse
        @companion.wake_on_input
        handle_picker_mouse(ev)
      when Termisu::Event::Preedit
        # Live IME composition for whichever field is active; the committed
        # syllable arrives afterwards as a normal Key and clears this.
        if @mode == :settings
          @preferences.set_preedit(ev.text)
        elsif @mode == :global_search
          @search.try(&.set_preedit(ev.text))
        elsif @mode == :archive_export_path
          @archive_export_overlay.try { |ov| ov.set_preedit(ev.text) if overlay_visible?(ov) }
        elsif @mode == :archive_import_path
          @archive_import_overlay.try { |ov| ov.set_preedit(ev.text) if overlay_visible?(ov) }
        elsif @mode == :archive_import_name
          @archive_name_overlay.try(&.set_preedit(ev.text))
        elsif @mode == :list
          @project_query.set_preedit(ev.text) if @selected == 2
        else
          @preedit = ev.text
        end
        nil
      end
    end

    # Whether a key that arrived inside a bracketed paste reaches the mode under it: this
    # screen's `Overlay#takes_pasted?`. Text, and only where a text field has the keys: a
    # printable character and nothing else, so a pasted ↵ cannot create, rename or open, and a
    # pasted ↹ or control byte cannot move a field or run a chord (^D is delete on the list).
    # The archive cards are Overlays and are asked as well, but their default answer lets esc
    # and control bytes through, and around them this screen answers both: a pasted esc
    # cancelled the path card and typed the rest into the search, a pasted 0x03 quit gori from
    # the name prompt. Everywhere a bare key acts (the space menu, a confirm, the compress
    # card, the theme list, a busy step) a paste is refused outright: a clipboard is not a
    # menu pick, and a pasted `y` is not an answer.
    private def takes_pasted?(ev : Termisu::Event::Key) : Bool
      return false if LineEdit.typed_char(ev).nil?
      case @mode
      when :list, :new, :rename, :global_search then true
      when :settings                            then @preferences.takes_pasted?(ev)
      when :archive_export_path                 then !!@archive_export_overlay.try { |ov| overlay_visible?(ov) && ov.takes_pasted?(ev) }
      when :archive_import_path                 then !!@archive_import_overlay.try { |ov| overlay_visible?(ov) && ov.takes_pasted?(ev) }
      when :archive_import_name                 then !!@archive_name_overlay.try(&.takes_pasted?(ev))
      else                                           false
      end
    end

    # A pasted character on the list goes into the search, from any row. `handle_list` would
    # read a space on a project row as "open the action menu" and a comma on an empty query as
    # "open Settings", which is how a paste with a leading space reached Delete.
    private def paste_into_query(ev : Termisu::Event::Key) : Nil
      @project_query.set_preedit("")
      @flash = nil
      edit_project_query(ev)
    end

    # --- update check --------------------------------------------------------

    # Kick the startup update probe off exactly once (from `run`, not `initialize`,
    # so a picker built in a spec never phones home). A fresh cache is used inline
    # (no network); otherwise a background fiber fetches the latest release version
    # and hands it back via @remote_latest/@remote_ready — no Settings I/O here.
    private def start_update_check : Nil
      return if @update_started
      @update_started = true
      return unless Settings.update_check_enabled?

      cached = Settings.update_latest_seen
      if !cached.empty? && Update.check_cache_fresh?(Settings.update_checked_at, Time.utc.to_unix, UPDATE_CHECK_TTL)
        @remote_latest = cached
        @remote_ready = true
        return
      end

      spawn(name: "gori-update-check") do
        latest = Update.latest_version # nil on any failure (offline, rate-limited, …)
        @remote_latest = latest
        @fetched_live = true
        @remote_ready = true # set last so the reader never sees a half-written pair
      rescue ex
        # `latest_version` answers nil for every failure it knows about, so a raise here is one
        # it does not — and it is one file away, free to change without this one being read.
        # Unrescued it would print a backtrace onto the PICKER's alternate screen (#411) and
        # leave `@remote_ready` false, so the check would never resolve and never say why.
        # Ready-with-no-version is the same outcome an offline fetch already has: nothing
        # shown, the day cache untouched, retried next launch.
        ::Log.error(exception: ex) { "update check fiber died" }
        @remote_ready = true
      end
    end

    # Fold a ready result in once, on the main fiber: refresh the day cache after a
    # live fetch, then decide whether a fresh, not-yet-notified update should show.
    # The marker itself is persisted only when the notice actually paints (render_list).
    private def reconcile_update_check : Nil
      return unless @remote_ready
      return if @update_reconciled
      @update_reconciled = true

      latest = @remote_latest
      return unless latest # failed fetch → nothing to show, cache untouched (retry next launch)

      if @fetched_live
        Settings.update_latest_seen = latest
        Settings.update_checked_at = Time.utc.to_unix
        Settings.save
      end

      if nv = Update.notice_version(Gori::VERSION, latest, Settings.update_notified_version)
        @update_notice_version = nv
        @update_notice = "update available: v#{Update.normalize_version(Gori::VERSION)} → v#{nv} · run: gori update"
        announce_update(nv)
      end
    end

    # Hand the update to Miss Ring, to be said a beat after her hello (see #speak_update).
    # Deliberately NOT merged into the hello itself: a greeting that opens with a version
    # bump is a banner wearing a face, whereas hello-then-news is her telling you
    # something, which is the whole point of routing it through her.
    #
    # @update_notice stays set either way. She is off by default and needs room the card
    # doesn't always leave (see #companion_rect), so the row is still the notice's home — she
    # takes the row while she is talking and hands it back when she stops.
    private def announce_update(version : String) : Nil
      return unless Settings.companion? && Settings.companion_notices?
      @update_line = "heads up: v#{version} is out · run: gori update"
    end

    # --- Miss Ring -----------------------------------------------------------

    # Beat between her hello and the update line. Long enough that "hi!" reads as a
    # greeting rather than as a header on the notice, short enough to land while the
    # operator is still on this screen (her hello holds for Companion::GREET_TTL = 8s).
    UPDATE_SPEAK_AFTER = 3.seconds

    # Held back until the entrance animation has resolved, so the hero lands first and she
    # walks on afterwards rather than popping in mid-reveal. @art_frame advances on every
    # frame whether or not the art is shown, so short terminals get the same beat.
    #
    # No dirty-tracking around the tick (unlike the Runner's): this loop already repaints
    # every poll, so her `changed` verdict has nothing here to gate.
    #
    # Not at all while she has no room: her first tick spends the once-per-launch hello, and
    # one said where she is not drawn is one the session never gets to say.
    private def tick_companion : Nil
      return if @art_frame < ART_ANIM_DONE
      w, h = @backend.size
      return unless companion_rect(w, h)
      now = Time.instant
      @companion_started_at ||= now
      @companion.tick(now)
      speak_update(now)
    end

    private def speak_update(now : Time::Instant) : Nil
      return unless line = @update_line
      return unless started = @companion_started_at
      return if now - started < UPDATE_SPEAK_AFTER
      @update_line = nil
      @update_spoken = true
      @companion.say(line, now, :warn)
    end

    # Where Miss Ring stands, or nil when she has no room. Her stage is the canvas down to
    # the row above the notice row, which puts her plate on h-6..h-4 — clear of both footer
    # rows, with her bubble on the three rows above that.
    #
    # THE SPRITE is dropped OUTRIGHT rather than moved when that lands her on the picker
    # card: she paints last, and a mascot parked on the project list for the whole session
    # is a rendering bug rather than a mascot. With the 50-column card centred that needs
    # roughly 75 columns — under it she simply doesn't appear, the same bargain
    # `art_shown?` makes for the brand block.
    #
    # THE BUBBLE is held to no such rule, and floats over the card when what she is saying
    # is wider than the margin she stands in. That is the same trade `placement: body`
    # makes in the session, where she speaks over the tab body: a bubble is a few seconds
    # of her talking, it carries its own border rather than eating the card's, and a bubble
    # narrowed to a 20-column margin would truncate every line she has to say — which is
    # the one thing a speech bubble may not do.
    private def companion_rect(w : Int32, h : Int32) : Rect?
      return nil unless Settings.companion?
      ProjectPicker.companion_place(w, h)
    end

    # Whether she is mid-sentence. Not the text — nothing here paints her line, she says it
    # in her own bubble — only whether the notice row must stand down while she does.
    private def companion_speaking? : Bool
      !@companion.frame.try(&.bubble).nil?
    end

    # --- input ---------------------------------------------------------------

    private def entry_count : Int32
      entry_count_for(filtered_projects) # New, Temp, Search, then (filtered) projects
    end

    # Use the list already in hand for both the gesture and its bounds.
    private def entry_count_for(fp : Array(Project)) : Int32
      3 + fp.size
    end

    # Saved projects filtered by query (see `ProjectPicker.narrow`).
    # List layout: 0=New, 1=Temp, 2=Search bar (typing only active here), 3+=projects.
    # `@projects` itself while nothing is narrowing — the overwhelmingly common state, and
    # this is called several times per frame plus more per keystroke (render, entry_count,
    # activate, the three mark gestures, target_projects, entry_at). `narrow` already returns
    # its argument unmapped for a blank needle; the `map` that turns entries back into
    # projects is what would allocate an N-element array on every one of those calls.
    # Share the current search across frames. Keep one small result for
    # backspace/retype, without retaining a second full registry or a paste.
    private record Search, value : String, filter : ProjectRegistry::Entry::Filter,
      projects : Array(Project), indices : Array(Int32)? do
      # All three tests (name subsequence, address substring, tag
      # prefix/substring) only lose matches on a true extension. Check
      # both spellings: "red team" searches for "red-team" in tags.
      def candidates(next_filter : ProjectRegistry::Entry::Filter) : Array(Int32)?
        return unless indices
        return unless filter.prefix? == next_filter.prefix?
        return unless next_filter.needle.starts_with?(filter.needle) && next_filter.tag.starts_with?(filter.tag)
        return unless filter.needle.valid_encoding? && next_filter.needle.valid_encoding?
        indices
      end
    end

    @filtered : Search?
    @previous_filter : Search?

    private def filtered_projects : Array(Project)
      value = query
      if cached = @filtered
        return cached.projects if cached.value == value
      elsif value.empty?
        return @projects
      end
      # A previous nonblank search is already folded and ranked.
      if (previous = @previous_filter) && previous.value == value
        result = previous
      else
        unless q = ProjectRegistry.needle(value)
          @previous_filter = @filtered = nil
          return @projects
        end
        filter = ProjectRegistry::Entry::Filter.new(q)
        within = cached.try(&.candidates(filter))
        rows, indices = ProjectPicker.ranked(@entries, filter, within, retain: value.bytesize <= 256, &.project)
        result = Search.new(value, filter, rows, indices)
      end
      @previous_filter = cached if cached && cached.indices
      @filtered = result
      result.projects
    end

    # Which projects the search keeps, and in what order.
    #
    # TWO passes, because a picker has to be reachable by everything that ADDRESSES a
    # project. `gori run project list --query` and MCP `list_projects{query}` both narrow on
    # the display name, the directory slug, the short id AND the bound workspace path — one
    # predicate, `ProjectRegistry::Entry#matches?`, written so the two cannot disagree about
    # what "acme" means. This screen looked at the display NAME and nothing else, so a
    # project could not be found by the worktree it is bound to, by the short id every other
    # surface prints, or by the slug — and display names are deliberately NOT unique
    # (`create_for_workspace` names a project after its workspace basename, so two checkouts
    # called `api` share a display name while living in `api` and `api-2`), which made the
    # slug the ONLY way to tell them apart and the one spelling that was not accepted.
    #
    # Fuzzy on the name FIRST and ranked exactly as it always was, so the common gesture is
    # byte-identical. The other spellings and the tags then follow, below every fuzzy hit, matched
    # by plain SUBSTRING: a subsequence matcher over an absolute path matches very nearly any
    # query, so fuzzing those would fill the list with noise instead of finding anything. A
    # name that fails the fuzzy pass cannot pass a name-substring test either (a substring is
    # a subsequence), so nothing is listed twice.
    #
    # Folded through `ProjectRegistry.needle`, the same one-line folding the two listings
    # use, so a query that is trimmed on one surface and not on this one is the same drift as
    # a second predicate.
    def self.narrow(entries : Array(ProjectRegistry::Entry), query : String) : Array(ProjectRegistry::Entry)
      q = ProjectRegistry.needle(query)
      return entries unless q
      ranked(entries, ProjectRegistry::Entry::Filter.new(q)) { |entry| entry }[0]
    end

    # The picker needs only Projects. Build the requested rows directly
    # so a broad search never copies the full entries and their sidecars.
    protected def self.ranked(entries : Array(ProjectRegistry::Entry), filter : ProjectRegistry::Entry::Filter,
                              within : Array(Int32)? = nil, *, retain : Bool = false,
                              & : ProjectRegistry::Entry -> T) : {Array(T), Array(Int32)?} forall T
      return {[] of T, retain ? within : nil} if within.try(&.empty?)
      # Keep the sort stable on ties, moving only indices and scores.
      named = [] of {Int32, Int32}
      addressed = [] of Int32
      q = filter.needle
      (within ? within.size : entries.size).times do |i|
        index = within ? within[i] : i
        e = entries[index]
        # A tag query may still rank a literal '#' in a display name.
        # Other names cannot match, even after Unicode downcasing.
        score = if !filter.prefix? || e.project.name.includes?('#')
                  Gori::Fuzzy.score_folded(q, e.project.name)
                end
        if score
          named << {index, score}
        elsif e.matches_address?(filter)
          addressed << index
        end
      end
      indices = retained_indices(named, addressed, within, entries.size) if retain
      return {[] of T, indices} if named.empty? && addressed.empty?
      named.sort! { |a, b| b[1] <=> a[1] }
      result = Array(T).new(named.size + addressed.size)
      named.each { |(index, _)| result << (yield entries[index]) }
      addressed.each { |index| result << (yield entries[index]) }
      {result, indices}
    end

    # Restore registry order only when combining name and address hits.
    # A subset with no dropouts already has the right indices.
    private def self.retained_indices(named : Array({Int32, Int32}), addressed : Array(Int32),
                                      within : Array(Int32)?, total : Int32) : Array(Int32)?
      count = named.size + addressed.size
      # A selective first key can still leave hundreds of projects.
      # Bound both the extra indices and the previous result retained
      # for backspace. For a broad result, a rescan is cheaper.
      return if count > 256 || (count > 64 && count > total // 2)
      return within if within && within.size == count
      return addressed if named.empty?
      order = named.map(&.[0])
      addressed.empty? ? order : order.concat(addressed).sort!
    end

    # Each project's tags by directory, for the lines under the card. Only tagged ones.
    def self.tags_by_dir(entries : Array(ProjectRegistry::Entry)) : Hash(String, Array(String))
      by_dir = {} of String => Array(String)
      entries.each { |e| by_dir[e.project.dir] = e.tags unless e.tags.empty? }
      by_dir
    end

    # What tells a project apart from ANOTHER project on this host carrying the same display
    # name, keyed on the project directory. Only the ambiguous ones are in the map; a unique
    # name needs nothing beside it, and a discriminator on every row is noise.
    #
    # Display names are not unique by design — `ProjectRegistry#create_for_workspace` names a
    # project after its workspace basename, so two checkouts called `api` both display "api"
    # while living in slugs `api` and `api-2` (the registry's `#find` says so, and `gori run
    # project delete` refuses such a name outright rather than guess). Two identical rows is
    # the one ambiguity this list cannot let the operator resolve before pressing `↵` on an
    # irreversible delete.
    #
    # Judged over the WHOLE registry rather than the filtered view, because the delete confirm
    # reaches marks the current search is hiding.
    def self.row_discriminators(entries : Array(ProjectRegistry::Entry)) : Hash(String, String)
      counts = Hash(String, Int32).new(0)
      keys = entries.map do |e|
        key = e.project.name.downcase
        counts[key] += 1
        key
      end
      out = {} of String => String
      entries.each_with_index do |e, i|
        out[e.project.dir] = discriminator(e) if counts[keys[i]] > 1
      end
      out
    end

    # The shortest thing that actually distinguishes one of a same-named pair.
    #
    # The WORKSPACE where there is one, and specifically the component that is NOT the name:
    # `create_for_workspace` takes the name from the workspace basename, so for the very pair
    # this exists for the basename IS the name and the parent is the whole of the difference
    # (`billing` vs `payments`, not `api` vs `api`). The slug otherwise — unique, always
    # present, but for that pair a one-character tail on two identical strings, which is a
    # poor thing to read just before an `rm_rf`.
    def self.discriminator(entry : ProjectRegistry::Entry) : String
      if ws = entry.workspace.presence
        tail = File.basename(ws)
        part = tail.compare(entry.project.name, case_insensitive: true) == 0 ? File.basename(File.dirname(ws)) : tail
        return part unless part.empty? || part == "." || part == "/"
      end
      entry.slug
    end

    # Name and discriminator as ONE string, for a caller with nowhere to fit them separately
    # (the delete confirm). A single-space separator, not a padded one: `delete_confirm_body`
    # falls back to a bare count once the names run past `NAMED_DELETE_WIDTH`, so every column
    # spent on decoration is one that can cost the confirm the names it exists to print.
    def self.labelled(name : String, disambiguator : String?) : String
      disambiguator ? "#{name} · #{disambiguator}" : name
    end

    # …and the same pair fitted to a row, shortening the NAME rather than the tail.
    # `Screen#text` ellipsizes from the right, which on this label cuts off precisely the part
    # that disambiguates it — so on a narrow card the two rows this method exists to separate
    # went back to rendering identically.
    def self.fit_label(name : String, disambiguator : String?, width : Int32) : String
      return name unless disambiguator
      full = labelled(name, disambiguator)
      return full if Screen.display_width(full) <= width
      tail = " · #{disambiguator}"
      room = width - Screen.display_width(tail)
      # Under two columns of name there is nothing left to elide into; the discriminator alone
      # is still the more useful half, and the meta cell beside it keeps the row identifiable.
      room < 2 ? disambiguator : "#{Screen.fit(name, room)}#{tail}"
    end

    private def handle_list(ev : Termisu::Event::Key) : Project | Symbol?
      key = ev.key
      @project_query.set_preedit("")
      @flash = nil # a fresh keystroke dismisses the last compaction result line
      # Arrows are pure navigation (never filter). Typing a printable key jumps into
      # the Search row and filters — matching the "type to search" hint + the universal
      # picker expectation — so a user who lands on New/Temp and types a project name to
      # find it isn't met with silence. (↓ to the Search row also works.)
      # Space on a project row opens the action menu (open/rename/delete); on the
      # Search row it types a literal space into the query.
      if key.up?
        ev.shift? ? mark_extend(-1) : move_selection(-1)
      elsif key.down?
        ev.shift? ? mark_extend(1) : move_selection(1)
      elsif (key.tab? || key.back_tab?) && !ev.ctrl? && !ev.alt?
        # BEFORE the printable arm below: Tab reaches it as '\t' (Event::Key#char falls back
        # to key.to_char), which would type a tab into the search query instead of marking.
        # Modifier-guarded like every other arm here: ^I is byte-identical to Tab (0x09, so
        # termisu hands back Key::Tab), and ^I is not a request to mark anything.
        mark_toggle(key.tab? ? 1 : -1)
      elsif key.enter?
        return activate
      elsif key.space? && !ev.ctrl? && !ev.alt?
        if space_opens_menu?
          open_space_menu
        elsif @selected == 2
          edit_project_query(ev)
        end
      elsif key.escape?
        # Marks first — esc is the reflex for dropping a selection everywhere else in gori,
        # and a set that outlived the esc meant to clear it would go on aiming the next
        # delete. Only then does esc mean "clear the query", and only then "quit".
        if !@marks.empty?
          @marks.clear
        elsif query.empty?
          return :quit
        else
          @project_query.set("")
          @selected = 0
        end
      elsif ev.ctrl_c?
        return :quit
      elsif ProjectPicker.settings_key?(ev, query)
        # BEFORE the printable arm below, which would type the bare comma into the search.
        @preferences.open_default
        @mode = :settings
      elsif ev.ctrl? && key.lower_n?
        # ctrl-n: quick new. If query has text, prefill (or direct-create).
        name = ProjectPicker.quick_create_name(query)
        if name.nil?
          start_new
        elsif proj = safe_create(name)
          return proj
        end
      elsif ev.ctrl? && key.lower_t?
        return open_temp
      elsif ev.ctrl? && key.lower_d?
        request_delete
      elsif ev.ctrl? && key.lower_a?
        mark_all
      elsif ProjectPicker.global_search_chord?(ev)
        open_global_search
      else
        edit_project_query(ev)
      end
      nil
    end

    private def query : String
      @project_query.value
    end

    private def edit_project_query(ev : Termisu::Event::Key) : Nil
      return unless @selected == 2 || LineEdit.typed_char(ev)
      before = query
      return unless @project_query.handle_edit_key(ev)
      @selected = 2
      @results_scroll = 0 if before != query
    end

    # ctrl-, as in a session. tmux with extended-keys off (its default) cannot encode
    # Ctrl+comma and delivers a bare `,`, which typed into the search and left the footer's
    # chord with no keyboard path: the picker has no palette to fall back on. So a bare comma
    # on an EMPTY query opens Settings too. No name, slug, id, path or #tag search starts with
    # one; a comma later in a query is still text, so there the chord needs a terminal that
    # can send it. Bare means the character itself with no modifier: a terminal that reports
    # modifiers on text keys sends Shift+comma as this key with `<`. Class-level so a spec can
    # pin it — the picker holds a live Termisu and cannot be built in one.
    def self.settings_key?(ev : Termisu::Event::Key, query : String) : Bool
      return false unless ev.key.comma?
      return true if ev.ctrl?
      # `== None`, not `none?`: on this flags enum the member predicate is `includes?(None)`,
      # which every value satisfies.
      ev.modifiers == Termisu::Input::Modifier::None && ev.char == ',' && query.empty?
    end

    # The unified Preferences modal (Ctrl+,). The view handles editing/navigation itself;
    # we act on its Outcome — :close pops back to the list, :open (only :theme is allowed
    # here) opens the theme card, a save just persists (no live proxy to re-apply
    # pre-project). ^C still quits the picker.
    private def handle_preferences(ev : Termisu::Event::Key) : Project | Symbol?
      return :quit if ev.ctrl_c?
      return nil unless ev.key.escape? || settings_visible?(@preferences)
      @preedit = "" # a committed key ends any in-progress IME composition (the modal owns its own)
      outcome = @preferences.handle_key(ev)
      case outcome.kind
      when :close
        close_preferences
      when :saved
        refresh_wallpaper if outcome.section == :display || outcome.sections.try(&.includes?(:display))
        @resized = true # a saved Display/Layout pref may change how the picker draws
        # Mouse capture is armed once for the whole process in `App` and reconciled only
        # by the in-app save seam, so toggling it here used to persist and do nothing —
        # not even after opening a project — leaving native text selection broken for the
        # rest of the session with no hint that a restart was needed.
        if Settings.mouse
          @term.enable_mouse
          MouseDrag.enable # mode 1002 rides the same toggle — see MouseDrag
        else
          MouseDrag.disable
          @term.disable_mouse
        end
      when :open
        if outcome.section == :theme
          @theme_card.reload(:theme)
          @theme_restore = Settings.theme # revert target if the user cancels
          @mode = :theme
        end
      end
      nil
    end

    # The theme card opened from the modal's Theme row: ↑/↓ preview, ↵ apply + persist,
    # esc reverts. Mirrors the in-app theme editor, minus the proxy/toast.
    private def handle_theme(ev : Termisu::Event::Key) : Project | Symbol?
      key = ev.key
      return :quit if ev.ctrl_c?
      return nil unless key.escape? || settings_visible?(@theme_card)
      if key.escape?
        Theme.apply(@theme_restore) # drop the live preview
        @resized = true
        @mode = :settings # back to the modal (still on the Appearance/Theme row)
      elsif key.enter?
        @theme_card.save # persists Settings.theme = selection
        Theme.apply(Settings.theme)
        @theme_restore = Settings.theme
        @resized = true
        @mode = :settings
      elsif @theme_card.handle_theme_key(ev)
        preview_theme
      end
      nil
    end

    private def settings_visible?(view : PreferencesView | SettingsView) : Bool
      w, h = @backend.size
      !view.overlay_box(Rect.new(0, 0, w, h)).empty?
    end

    # Live-apply the highlighted theme so the whole picker previews it before committing.
    private def preview_theme : Nil
      if name = @theme_card.theme_value
        Theme.apply(name)
        @resized = true
      end
    end

    # Ctrl-C is the picker's global abort. The dialog handles the other cancel keys
    # even when a resize has hidden the question.
    private def handle_confirm(ev : Termisu::Event::Key) : Project | Symbol?
      @preedit = ""
      return nil unless dlg = @confirm
      return cancel_confirm if ev.ctrl_c?
      w, h = @backend.size
      area = Rect.new(0, 0, w, h)
      return nil unless dlg.accepts_key?(ev, confirmation_visible?(dlg, area) ? area : nil)
      case dlg.handle_key(ev)
      when :commit then commit_confirmed
      when :cancel then cancel_confirm
      end
      nil
    end

    # Archives require the full disclosure before proceeding. Use live geometry because a
    # resize and an answer can arrive in the same event batch, before the dialog redraws.
    private def confirmation_visible?(dialog : ConfirmDialog, area : Rect) : Bool
      !@confirm_kind.in?(:archive_export, :archive_import_review) || dialog.message_fits?(area)
    end

    # Runs the action the shared ConfirmDialog was opened for — delete wipes the
    # project dir, compress strips + VACUUMs its db in place.
    private def commit_confirmed : Nil
      case @confirm_kind
      when :compress              then commit_compress
      when :archive_export        then commit_archive_export
      when :archive_import_review then start_archive_import_name
      else                             commit_delete
      end
    end

    # Project-row space menu: ↑/↓ (tab/⇧tab) move, mnemonic key or ↵ run, esc dismiss.
    # Keys read as the in-app menu reads them (Runner#handle_space_menu_key): an unmapped
    # key dismisses, and ←/→ are inert because the card is one column.
    private def handle_space(ev : Termisu::Event::Key) : Project | Symbol?
      key = ev.key
      @preedit = ""
      if delta = ProjectPicker.space_nav(key)
        move_space_selection(delta)
      elsif key.enter?
        return activate_space_entry(space_entries[@space_selected])
      elsif (c = ev.char || key.to_char) && !ev.ctrl? && !ev.alt?
        return apply_space_key(ProjectPicker.space_key(space_entries, c))
      else
        close_space_menu # esc, ctrl-c and every other chord
      end
      nil
    end

    private def apply_space_key(hit : SpaceEntry | Symbol) : Project | Symbol?
      case hit
      when SpaceEntry then return activate_space_entry(hit)
      when :down      then move_space_selection(1)
      when :up        then move_space_selection(-1)
      when :dismiss   then close_space_menu
      end # :stay — h/l on a one-column card
      nil
    end

    private def move_space_selection(delta : Int32) : Nil
      @space_selected = (@space_selected + delta).clamp(0, space_entries.size - 1)
    end

    # The selection step a non-printing key makes: ↑/⇧tab up, ↓/tab down, and 0 for ←/→,
    # which have no second column to reach but must not dismiss the menu either.
    def self.space_nav(key : Termisu::Input::Key) : Int32?
      if key.up? || key.back_tab?
        -1
      elsif key.down? || key.tab?
        1
      elsif key.left? || key.right?
        0
      end
    end

    # What a printable key does in the space menu. Case-sensitive, as the in-app menu is:
    # `e` renames and `E` exports. A bound mnemonic always wins; j/k then fall back to
    # moving the selection and h/l to the (inert) column move, as they do in the app; any
    # other key dismisses. Class-level and pure so a spec can pin it.
    def self.space_key(entries : Array(SpaceEntry), c : Char) : SpaceEntry | Symbol
      if entry = entries.find { |e| e.key == c }
        entry
      elsif c == 'j'
        :down
      elsif c == 'k'
        :up
      elsif c == 'h' || c == 'l'
        :stay
      else
        :dismiss
      end
    end

    # The name (of a new project or a rename) and the description are typed at their end only.
    @name_undo = LineUndo.new
    @desc_undo = LineUndo.new

    private def end_edit(ev : Termisu::Event::Key) : Symbol?
      ev.key.backspace? ? :backspace : LineEdit.history_action(ev)
    end

    # Rename prompt: type a new display name, ↵ commit, esc cancel.
    private def handle_rename(ev : Termisu::Event::Key) : Project | Symbol?
      key = ev.key
      @preedit = ""
      @flash = nil # a fresh keystroke dismisses the last refusal, as on the list
      if key.escape?
        cancel_rename
      elsif key.enter?
        commit_rename
      elsif step = end_edit(ev)
        @rename_name, _ = LineEdit.apply(step, @rename_name, @rename_name.size, @name_undo)
      elsif ev.ctrl_c?
        return :quit
      elsif (c = ev.char || key.to_char) && !c.control? && !ev.ctrl? && !ev.alt? # termisu reads Tab as '\t'
        @rename_name, _ = LineEdit.insert(c, @rename_name, @rename_name.size, @name_undo)
      end
      nil
    end

    private def activate : Project?
      case @selected
      when 0
        start_new
        nil
      when 1
        open_temp
      when 2
        # Enter while on Search row: immediately pick the top match if any.
        # (Arrow down into the box if you want to choose a different result.)
        if filtered_projects.present?
          return filtered_projects[0]
        end
        nil
      else
        filtered_projects[@selected - 3]?
      end
    end

    private def start_new : Nil
      @mode = :new
      @name, tags = ProjectPicker.new_form_prefill(query)
      @desc = ""
      @name_undo.clear
      @desc_undo.clear
      @tag_input = TagInput.new(tags, ProjectRegistry.tag_counts(@entries))
      @new_field = :name
    end

    # The name ctrl-n (and its footer token) direct-creates from the search query, or nil when
    # it should open the New form instead: an empty query, or a `#tag` search, which names a
    # tag rather than a project called `#web`. One home, so the click and the chord agree.
    def self.quick_create_name(query : String) : String?
      name = query.strip
      name unless name.empty? || name.starts_with?('#')
    end

    # The New form's {name, tags} from the search query. A `#tag` search names a tag, so it
    # prefills that tag rather than a project called `#web`.
    def self.new_form_prefill(query : String) : {String, Array(String)}
      q = query.strip
      return {q, [] of String} unless q.starts_with?('#')
      {"", (ProjectRegistry.normalize_tags([q]) rescue [] of String)}
    end

    # Kept up on failure for the reason `safe_create` gives below: nothing above `run` rescues.
    private def open_temp : Project?
      @registry.temp(Random::Secure.hex(4))
    rescue ex : Gori::Error | IO::Error
      set_flash(ProjectPicker.failed_flash("create", "temp", ex), ok: false)
      nil
    end

    # Create a project, keeping the picker up when it cannot be done — an invalid name (a
    # punctuation-only name that slugifies to empty) OR a filesystem/DB failure (mkdir_p on
    # an unwritable root, Store.open on a full or locked disk) must not unwind to the event
    # loop and crash the whole TUI.
    #
    # …and SAYING so. Swallowed silently, `↵` on the New form did nothing whatsoever: the
    # form sat there with the operator's name still in it and no hint that gori had refused
    # it, which reads as a broken key rather than a rejected name — and the disk-full case
    # read the same way as the typo. The raised sentence is the reason, because only it can
    # tell "invalid project name" from "no space left on device".
    private def safe_create(name : String, description : String = "", tags : Array(String)? = nil) : Project?
      @registry.create(name, description, tags)
    rescue ex : Gori::Error | IO::Error | DB::Error | SQLite3::Exception
      set_flash(ProjectPicker.failed_flash("create", name, ex), ok: false)
      nil
    end

    # Why a create or a rename did not happen, in the picker's one message row. Pure +
    # class-level so a spec can pin the sentence: the picker holds a live Termisu and cannot
    # be built in one.
    def self.failed_flash(verb : String, name : String, ex : Exception) : String
      # The class name as the last resort: an exception with no message still has to produce
      # a sentence, since the whole point here is that silence is not an option.
      reason = ex.message.presence || ex.class.to_s
      %(can't #{verb} "#{name}" — #{reason})
    end

    # Open the delete-confirmation modal for the target set — the marks if any are set, else
    # the cursor project (project deletion wipes the directory, so it's always confirmed).
    # The ONE entry point: ctrl-d, the footer button and the space menu all land here, so
    # there is no path on which "delete" means something other than target_projects.
    private def request_delete : Nil
      targets = target_projects
      return if targets.empty?
      # Split off what can't be deleted BEFORE asking, so the dialog only ever offers a
      # delete that can actually happen. Two ways to be in use: another live instance
      # capturing into it, and a peer (an MCP server takes no capture lock) merely holding
      # the database open. `registry.delete` refuses both as the TOCTOU backstop.
      blocked = [] of Project
      deletable = targets.reject do |p|
        in_use = probe_running(p).held || OpenLock.in_use?(p.db_path)
        blocked << p if in_use
        in_use
      end
      # The SAME name the rows carry, so a confirm over two projects that share a display name
      # names each one unambiguously — `Delete "api"?` for one of a pair is exactly the
      # sentence an irreversible wipe must not print (see `row_discriminators`).
      name_of = ->(p : Project) { label_for(p) }
      if deletable.empty?
        # Said out loud even for the capture-lock case the green "● on" dot already flags:
        # a ctrl-d that does nothing at all reads as delete being broken rather than refused
        # — the same reasoning the post-confirm refusal below is written for.
        set_flash(ProjectPicker.delete_blocked_flash(blocked.map { |p| name_of.call(p) }), ok: false)
        return
      end
      shown = filtered_projects.map(&.dir).to_set
      hidden = deletable.count { |p| !shown.includes?(p.dir) }
      dialog = ConfirmDialog.new(deletable.size == 1 ? "DELETE PROJECT" : "DELETE PROJECTS",
        ProjectPicker.delete_confirm_body(deletable.map { |p| name_of.call(p) }, hidden, blocked.size),
        confirm_label: "delete", cancel_label: "cancel", danger: true)
      # ConfirmDialog DECLINES to draw on a terminal too small for its card (render and
      # overlay_box share the guard, the latter answering with a 0×0 rect). Its mouse path
      # already takes that as "not showing"; the key path never did, so on a short window
      # ctrl-d used to arm an invisible dialog that `y` then committed — an unattended,
      # unreadable rm_rf. Refuse to arm it at all instead: a delete you cannot read is a
      # delete you cannot have confirmed.
      w, h = @backend.size
      if dialog.overlay_box(Rect.new(0, 0, w, h)).w == 0
        set_flash("window too small to confirm a delete — make it taller", ok: false)
        return
      end
      @confirm = dialog
      @pending_deletes = deletable
      @confirm_kind = :delete
      @mode = :confirm
    end

    # How many projects the confirm names outright before falling back to the count.
    NAMED_DELETE_MAX = 3

    # …and how wide those names may run. ConfirmDialog caps its card at 60 columns and draws
    # each line with `width: box.w - 6`, so anything past this is ELLIPSIZED — which on this
    # dialog means the operator confirms an irreversible wipe having read `Delete "acme-01",
    # "acme-02", "acme-…`, with a project name and the question mark cut off. A count is a
    # worse sentence than three names but an honest one, so the width decides, not the count
    # alone. (Kept in step with ConfirmDialog#overlay_box / #render by the spec below.)
    NAMED_DELETE_WIDTH = 54

    # The last sentence read before N project directories are wiped, so it has to name the
    # whole set — including the marks the current filter is hiding, which is the one thing
    # the list itself cannot show.
    # Pure + class-level so a spec can pin it without a Termisu.
    def self.delete_confirm_body(names : Array(String), hidden : Int32, blocked : Int32) : String
      one = names.size == 1
      head = "Delete #{Gori.plural(names.size, "project")}?"
      if names.size <= NAMED_DELETE_MAX
        named = %(Delete #{names.map { |n| %("#{n}") }.join(", ")}?)
        # A single project is named whatever it costs: "Delete 1 project?" names nothing at
        # all, and ConfirmDialog ellipsizes a long name the same way the list row does.
        head = named if one || Screen.display_width(named) <= NAMED_DELETE_WIDTH
      end
      String.build do |io|
        io << head
        io << '\n' << "This permanently removes all of " << (one ? "its" : "their") << " captured data."
        if hidden > 0
          io << '\n'
          # "them" needs a plural to refer to; with one target the sentence is about it.
          one ? (io << "It is hidden by the current search.") : (io << hidden << " of them " << (hidden == 1 ? "is" : "are") << " hidden by the current search.")
        end
        io << '\n' << blocked << " more " << (blocked == 1 ? "is" : "are") << " in use and will be kept." if blocked > 0
      end
    end

    # Why a delete never got as far as the confirm: every target is in use.
    def self.delete_blocked_flash(names : Array(String)) : String
      return "nothing to delete" if names.empty?
      return %(can't delete "#{names.first}" — it's open in another gori instance) if names.size == 1
      "can't delete #{Gori.plural(names.size, "project")} — they're open in another gori instance"
    end

    private def commit_delete : Nil
      targets = @pending_deletes
      unless targets.empty?
        deleted = [] of String # dirs — only these are unmarked (a refusal stays marked to retry)
        refused = [] of String
        first_error = nil.as(String?)
        # N synchronous rm_rf calls, each potentially over a multi-GB project directory, on
        # the same event loop that draws. Paint the busy card first for the same reason the
        # compress path does (see commit_compress) — otherwise the picker freezes on the
        # stale confirm frame and reads as hung rather than as working.
        @mode = :deleting
        render
        # Captured BEFORE the loop: `reload_projects` below replaces `@discriminators` with a
        # registry the deleted projects are gone from — after which a refusal could not be
        # named the way the confirm the operator just read named it.
        labels = @discriminators
        targets.each do |project|
          @registry.delete(project) # refuses if it went live since request_delete
          deleted << project.dir
        rescue ex : Gori::Error
          # Became live (capturing, or opened by a peer) between the confirm and here. The
          # message names WHICH, and it has to reach the screen: swallowed, the dialog just
          # closed with the project still listed and nothing said, so the operator saw delete
          # as broken rather than as refused.
          refused << ProjectPicker.labelled(project.name, labels[project.dir]?)
          first_error ||= ex.message
        rescue ex : IO::Error
          # rm_rf hit a real filesystem failure (permission, locked file) — keep the TUI
          # alive; the directory may be partially removed, so the reload below re-reads it.
          # Its message is captured too: reported as the generic refusal it is NOT, this
          # reads as "close the other gori" and sends the operator after an instance that
          # was never there.
          label = ProjectPicker.labelled(project.name, labels[project.dir]?)
          refused << label
          first_error ||= %(can't delete "#{label}" — #{ex.message})
        end
        @marks.unmark(deleted)
        reload_projects
        @selected = 2 unless deleted.empty?
        if msg = ProjectPicker.delete_result_flash(deleted.size, refused, first_error)
          set_flash(msg, ok: refused.empty?)
        end
      end
      cancel_confirm
    end

    # What a committed delete says afterwards. A clean single delete stays silent (the row
    # is gone from the list — that IS the report, and the notice row belongs to the open
    # error); anything partial or refused has to say so.
    def self.delete_result_flash(deleted : Int32, refused : Array(String), first_error : String?) : String?
      return nil if refused.empty? && deleted <= 1
      if refused.empty?
        return "deleted #{Gori.plural(deleted, "project")}"
      end
      if deleted == 0 && refused.size == 1
        return first_error || %(can't delete "#{refused.first}")
      end
      # No cause named on the batch line: the refusals can be a mix of in-use and filesystem
      # failures, and one sentence cannot claim both. The single-target line above says which,
      # because there it can (it carries the raising error's own message).
      kept = refused.size == 1 ? %("#{refused.first}") : refused.size.to_s
      deleted == 0 ? "deleted nothing — kept #{kept}" : "deleted #{Gori.plural(deleted, "project")} — kept #{kept}"
    end

    private def cancel_confirm : Nil
      close_archive_export if @confirm_kind == :archive_export
      close_archive_import if @confirm_kind == :archive_import_review
      @mode = :list
      @confirm = nil
      @confirm_kind = :delete
      @pending_deletes = [] of Project
      @pending_compact = nil
      @compact_project = nil
      @compact_source = nil
    end

    # --- marks (multi-select) -------------------------------------------------

    # A plain arrow ends a ⇧arrow range gesture and hands its marks back, the way a GUI list
    # collapses its highlight when you let go of ⇧. Nothing is said about it: the picker's
    # one message row belongs to the open error (the only trace that a project failed to
    # open) and to the compaction flash, and the divider chip already carries a live count.
    private def move_selection(delta : Int32) : Nil
      @marks.end_gesture
      @selected = (@selected + delta).clamp(0, entry_count - 1)
    end

    # Tab / ⇧Tab — flip the cursor project's mark, then step, so a run of Tab marks
    # consecutive rows. From an action row it acts on the TOP VISIBLE match instead of doing
    # nothing: "type a filter, Tab Tab Tab" is the gesture this list is shaped for, and
    # after a keystroke of typing the cursor is parked on the Search row by definition.
    #
    # @results_scroll, not 0: it is the top drawn row by construction (see render_list), so
    # the mark lands on the row the operator is looking at. The two agree today — a render
    # runs between every keystroke, and `ensure_results_visible` zeroes the scroll while the
    # cursor sits on an action row — but that is an ordering argument, not an invariant this
    # method establishes, and it is one refactor away from marking an off-screen project.
    private def mark_toggle(step : Int32) : Nil
      fp = filtered_projects
      return if fp.empty?
      idx = @selected < 3 ? @results_scroll : @selected - 3
      return unless proj = fp[idx]?
      @marks.toggle(proj.dir)
      @selected = (idx + step + 3).clamp(3, entry_count_for(fp) - 1)
    end

    # ⇧↑/⇧↓ — extend a contiguous range from the anchor. Until the cursor is on a project
    # row there is nothing to anchor on, so it just moves, exactly like the plain arrow.
    private def mark_extend(delta : Int32) : Nil
      fp = filtered_projects
      if @selected < 3 || fp.empty?
        @selected = (@selected + delta).clamp(0, entry_count_for(fp) - 1)
        return
      end
      @selected = @marks.extend(fp.map(&.dir), @selected - 3, delta) + 3
    end

    # ctrl-a — mark everything the current filter shows (the list's ⇧T, respelled: see the
    # class comment for why the app-wide letter chords can't reach this screen).
    private def mark_all : Nil
      fp = filtered_projects
      return if fp.empty?
      @marks.mark_all(fp.map(&.dir), selected_project.try(&.dir))
    end

    # The set every batch verb acts on: the marks if any are set, else the cursor row. One
    # rule, so no verb here needs a notion of "batch mode" — the same shape as
    # HistoryView#target_ids. Marks outlive the fuzzy filter, so this deliberately reaches
    # projects the list is not currently showing; what that means for a delete is spelled
    # out in the confirm (see delete_confirm_body).
    private def target_projects : Array(Project)
      return [selected_project].compact if @marks.empty?
      by_dir = @entries.to_h { |e| {e.project.dir, e.project} }
      @marks.ordered(filtered_projects.map(&.dir)).compact_map { |dir| by_dir[dir]? }
    end

    # Re-read the registry after a mutation, dropping marks whose project is gone with it.
    # A project another process created, renamed or deleted was invisible until a picker action
    # happened to call `reload_projects`. Only in the plain list (a modal holds a Project it
    # acts on), and only on a real change of the SET of projects and their names — a capture
    # elsewhere reorders the mtime-sorted list, and rows shuffling under the cursor is not news.
    private def tick_registry : Nil
      return unless @mode == :list
      now = Time.instant
      return if now - @registry_polled_at < REGISTRY_POLL
      @registry_polled_at = now
      return if ProjectPicker.same_roster?(@projects, @registry.roster)
      keep = selected_project.try(&.dir)
      reload_projects
      idx = keep.try { |dir| filtered_projects.index { |p| p.dir == dir } }
      @selected = idx ? idx + 3 : @selected.clamp(0, {entry_count - 1, 0}.max)
    rescue IO::Error # an unreadable registry root: keep the list we have
    end

    # What `tick_registry` compares: which projects exist and what they are called, in no order.
    def self.roster(projects : Array(Project)) : Set({String, String})
      projects.to_set { |p| {p.dir, p.name} }
    end

    # Registry entries have one distinct directory per project, so we
    # can compare with the fresh set without building a second one.
    def self.same_roster?(projects : Array(Project), current : Set({String, String})) : Bool
      projects.size == current.size && projects.all? { |p| current.includes?({p.dir, p.name}) }
    end

    # Counts the cursor project for the lines under the card: at most ONE database open per
    # loop pass, and none while those lines have no room to be drawn.
    private def tick_census : Nil
      return unless @mode == :list && (proj = selected_project)
      w, h = @backend.size
      return unless fits?(w, h) && ProjectPicker.card_metrics(w, h)[0].bottom < h - 3
      now = Time.instant
      # Normally the row was just drawn. A missing timestamp is itself a
      # valid observation, so only fall back when the probe is absent or old.
      probe = @running_cache[proj.dir]?
      seen = probe && now - probe.at < RUNNING_PROBE_TTL ? probe.last_modified : proj.last_modified
      return unless ProjectPicker.census_due?(@census[proj.dir]?, now, seen)
      # A compress or a delete has it (and keeps moving its mtime): a reader inside the VACUUM
      # blocks its checkpoint, then pays for that checkpoint here. Counted once it lets go.
      return if OpenLock.guarded?(proj.db_path)
      flows, issues = count(proj)
      @census[proj.dir] = Census.new(now, seen, flows, issues)
    end

    # `project_census` rescues inside and answers nil (shown as `?`) for a file it cannot read.
    private def count(proj : Project) : {Int64?, Int64?}
      census = Store.project_census(proj.db_path, with_description: false)
      {census.flows, census.issues}
    end

    # Whether a count is missing or stale (see CENSUS_REFRESH) for a project last written at
    # `last_modified`.
    def self.census_due?(census : Census?, now : Time::Instant, last_modified : Time?) : Bool
      return true unless census
      now - census.measured_at >= CENSUS_REFRESH && last_modified != census.seen
    end

    private def reload_projects : Nil
      @registry_polled_at = Time.instant
      @entries = @registry.entries
      @previous_filter = @filtered = nil
      @projects = @entries.map(&.project)
      @discriminators = ProjectPicker.row_discriminators(@entries)
      @tags_by_dir = ProjectPicker.tags_by_dir(@entries)
      dirs = @projects.map(&.dir)
      @marks.retain(dirs)
      keep = dirs.to_set
      @census.select! { |dir, _| keep.includes?(dir) }
      invalidate_running_cache
    end

    # --- space menu (project row actions) ------------------------------------

    # This project as the list names it — the one seam the confirm and the refusal sentences
    # read, so they cannot drift from the row the operator is looking at.
    private def label_for(project : Project) : String
      ProjectPicker.labelled(project.name, @discriminators[project.dir]?)
    end

    private def selected_project : Project?
      return nil if @selected < 3
      filtered_projects[@selected - 3]?
    end

    private def space_entries : Array(SpaceEntry)
      return IMPORT_ONLY_ENTRIES unless @space_project || selected_project
      ProjectPicker.space_entries(@marks.size)
    end

    # Where `space` opens the action menu: a project row, marks or no marks. It was briefly
    # allowed from New/Temp while marks were set, and that was wrong twice over — four of the
    # seven entries (Open/Rename/Compress/Export) are cursor-only, so they closed the menu in
    # silence with no cursor project to act on. The footer then had to grow "space actions" on
    # the row that already carries ctrl-n/ctrl-t, pushing `ctrl-c quit` off an 80-column terminal.
    # Marks still reach a delete from anywhere via ctrl-d, which needs no cursor row.
    #
    # THE single source of the rule: the key ladder and the footer hint (whose "space actions"
    # token is clickable) both read it, so the row can never offer a button the chord doesn't
    # honour. The empty Search row opens Import; a non-empty search keeps spaces as query text.
    private def space_opens_menu? : Bool
      @selected >= 3 || (@selected == 2 && query.empty?)
    end

    private def open_space_menu : Nil
      project = selected_project
      return unless project || (@selected == 2 && query.empty?)
      @space_project = project
      @space_selected = 0
      @mode = :space
    end

    private def close_space_menu : Nil
      @mode = :list
      @space_project = nil
      @space_selected = 0
    end

    # Delete reads target_projects (marks, else the cursor) rather than the row the menu was
    # opened on, so it is the SAME resolver ctrl-d and the footer button go through. The
    # other four are single-target by design and stay on the cursor project — the menu says
    # so while marks are set (see ProjectPicker.space_entries).
    private def activate_space_entry(entry : SpaceEntry) : Project | Symbol?
      project = @space_project || selected_project
      close_space_menu
      case entry.action
      when :archive_import
        start_archive_import
        return nil
      when :delete
        request_delete
        return nil
      when :mark_clear
        @marks.clear
        return nil
      end
      return nil unless project
      case entry.action
      when :open
        project
      when :rename
        start_rename(project)
        nil
      when :compress
        start_compress(project)
        nil
      when :archive_export
        start_archive_export(project)
        nil
      end
    end

    private def start_rename(project : Project) : Nil
      @pending_rename = project
      @rename_name = project.name
      @name_undo.clear
      @preedit = ""
      @mode = :rename
    end

    private def commit_rename : Nil
      project = @pending_rename
      return cancel_rename unless project
      name = @rename_name.strip
      if name.empty?
        # ↵ on an emptied field used to fall straight through to `cancel_rename`: the prompt
        # CLOSED and the name was unchanged, which is indistinguishable from a rename that
        # was accepted and then lost. Refuse it here with the registry's OWN sentence
        # (`BLANK_NAME` — `#rename` raises exactly this), and stay, so `esc` remains the only
        # way to back out and the pre-check cannot drift from the rule it stands in for.
        set_flash(ProjectPicker.failed_flash("rename", project.name,
          Gori::Error.new(ProjectRegistry::BLANK_NAME)), ok: false)
        return
      end
      begin
        renamed = @registry.rename(project, name)
        reload_projects # the dir slug is untouched by a rename, so any mark on it survives
        # Keep the cursor on the renamed project when it still matches the filter;
        # otherwise clamp so we don't land past the end of a shrunken list.
        if idx = filtered_projects.index { |p| p.dir == renamed.dir }
          @selected = idx + 3
        else
          @selected = @selected.clamp(0, {entry_count - 1, 0}.max)
        end
      rescue ex : Gori::Error | IO::Error
        # An invalid name or a write failure — stay in rename so the operator can fix it, and
        # SAY which, for the same reason `safe_create` does: `↵` that leaves the prompt
        # exactly as it was, with nothing written anywhere, is indistinguishable from a dead
        # key. `rename` is deliberately not best-effort (see ProjectRegistry#rename), so
        # there is always a sentence to show here.
        set_flash(ProjectPicker.failed_flash("rename", name, ex), ok: false)
        return
      end
      cancel_rename
    end

    private def cancel_rename : Nil
      @mode = :list
      @pending_rename = nil
      @rename_name = ""
      @preedit = ""
    end

    # --- project archive import/export --------------------------------------

    # `Dir.current` raises once the launch directory is deleted, and nothing above `run`
    # rescues; the home directory is a default the operator can still edit.
    def self.export_base_dir : String
      Dir.current
    rescue File::Error
      Path.home.to_s
    end

    private def start_archive_export(project : Project) : Nil
      @archive_export_project = project
      default_path = File.join(ProjectPicker.export_base_dir, "#{@registry.slug_of(project)}.gori")
      @archive_export_overlay = ExportOverlay.new(:project_archive, default_path)
      @preedit = ""
      @mode = :archive_export_path
    end

    private def overlay_visible?(overlay : Overlay) : Bool
      w, h = @backend.size
      !!overlay.overlay_box(Rect.new(0, 0, w, h)).try { |box| !box.empty? }
    end

    private def move_visible_overlay(overlay : Overlay?, delta : Int32) : Nil
      overlay.try { |ov| ov.move(delta) if overlay_visible?(ov) }
    end

    private def handle_archive_export_path(ev : Termisu::Event::Key) : Project | Symbol?
      overlay = @archive_export_overlay
      return nil unless overlay
      @preedit = ""
      unless overlay_visible?(overlay)
        if ev.key.escape?
          close_archive_export
          @mode = :list
        end
        return nil
      end
      case overlay.handle_key(ev)
      when :cancel
        close_archive_export
        @mode = :list
      when :commit
        prepare_archive_export(overlay)
      end
      nil
    end

    private def prepare_archive_export(overlay : ExportOverlay) : Nil
      project = @archive_export_project
      return close_archive_export unless project
      @archive_export_destination = overlay.destination
      @archive_export_overlay = nil
      @mode = :preparing_archive
      render
      prepared = ProjectArchive.prepare_export(project)
      @prepared_export = prepared
      destination_note = overlay.destination.info ? "\nReplace the existing file at #{overlay.destination.path}?" : ""
      dialog = ConfirmDialog.new("EXPORT PROJECT",
        "#{ProjectArchive.disclosure(prepared.inventory)}#{destination_note}",
        confirm_label: "export", cancel_label: "cancel", danger: false)
      w, h = @backend.size
      unless dialog.message_fits?(Rect.new(0, 0, w, h))
        prepared.close
        close_archive_export
        @mode = :list
        set_flash("window too small to review a project export — make it taller", ok: false)
        return
      end
      @confirm = dialog
      @confirm_kind = :archive_export
      @mode = :confirm
    rescue ex : Gori::Error | File::Error | IO::Error | DB::Error | SQLite3::Exception
      close_archive_export
      @mode = :list
      set_flash("project export failed: #{ex.message}", ok: false)
    end

    private def commit_archive_export : Nil
      prepared = @prepared_export
      approved = @archive_export_destination
      unless prepared && approved
        cancel_confirm
        return
      end
      @mode = :exporting_archive
      render
      begin
        destination = prepared.write(approved, overwrite: !approved.info.nil?)
        set_flash("exported project #{prepared.project.name.inspect} to #{destination}", ok: true)
      rescue ex : Gori::Error | File::Error | IO::Error | DB::Error | SQLite3::Exception
        set_flash("project export failed: #{ex.message}", ok: false)
      ensure
        close_archive_export
        @mode = :list
        @confirm = nil
        @confirm_kind = :delete
        @pending_deletes = [] of Project
        @pending_compact = nil
        @compact_project = nil
        @compact_source = nil
      end
    end

    private def start_archive_import : Nil
      @archive_import_overlay = ImportOverlay.new(:project_archive)
      @preedit = ""
      @mode = :archive_import_path
    end

    private def handle_archive_import_path(ev : Termisu::Event::Key) : Project | Symbol?
      overlay = @archive_import_overlay
      return nil unless overlay
      @preedit = ""
      unless overlay_visible?(overlay)
        if ev.key.escape?
          close_archive_import
          @mode = :list
        end
        return nil
      end
      case overlay.handle_key(ev)
      when :cancel
        close_archive_import
        @mode = :list
      when :commit
        prepare_archive_import(overlay.path)
      end
      nil
    end

    private def prepare_archive_import(path : String) : Nil
      @archive_import_overlay = nil
      @mode = :preparing_archive
      render
      prepared = ProjectArchive.prepare_import(Path[path].expand(home: true).to_s)
      @prepared_import = prepared
      dialog = ConfirmDialog.new("IMPORT PROJECT",
        "Import archive #{prepared.manifest.project_name.inspect}?\n" \
        "#{ProjectArchive.disclosure(prepared.inventory)}",
        confirm_label: "continue", cancel_label: "cancel", danger: false)
      w, h = @backend.size
      unless dialog.message_fits?(Rect.new(0, 0, w, h))
        prepared.close
        close_archive_import
        @mode = :list
        set_flash("window too small to review a project archive — make it taller", ok: false)
        return
      end
      @confirm = dialog
      @confirm_kind = :archive_import_review
      @mode = :confirm
    rescue ex : Gori::Error | File::Error | IO::Error | DB::Error | SQLite3::Exception
      close_archive_import
      @mode = :list
      set_flash("project import failed: #{ex.message}", ok: false)
    end

    private def start_archive_import_name : Nil
      prepared = @prepared_import
      unless prepared
        cancel_confirm
        return
      end
      @confirm = nil
      @confirm_kind = :delete
      @archive_name_overlay = NamePromptOverlay.new("IMPORT PROJECT",
        "Archive reviewed. Name the new project.",
        initial: prepared.manifest.project_name, action: "import", noun: "project name")
      @preedit = ""
      @mode = :archive_import_name
    end

    private def handle_archive_import_name(ev : Termisu::Event::Key) : Project | Symbol?
      return :quit if ev.ctrl_c?
      overlay = @archive_name_overlay
      return nil unless overlay
      @preedit = ""
      case overlay.handle_key(ev)
      when :cancel
        close_archive_import
        @mode = :list
      when :commit
        commit_archive_import(overlay)
      end
      nil
    end

    private def commit_archive_import(overlay : NamePromptOverlay) : Nil
      prepared = @prepared_import
      return close_archive_import unless prepared
      @mode = :importing_archive
      render
      project = begin
        prepared.import_into(@registry, overlay.name)
      rescue ex : Gori::Error | File::Error | IO::Error
        # Keep the name field open so an existing project collision can be fixed in place —
        # and say why ON the card: the list's flash row is not drawn while it is up.
        @archive_import_overlay = nil
        @archive_name_overlay = overlay
        @mode = :archive_import_name
        overlay.error = "import failed: #{ex.message}"
        return
      end

      close_archive_import
      @mode = :list
      @project_query.set("")
      @results_scroll = 0
      begin
        reload_projects
      rescue ex : IO::Error
        set_flash("imported project #{project.name.inspect} — could not refresh the project list: #{ex.message}", ok: false)
        return
      end
      if index = filtered_projects.index { |candidate| candidate.dir == project.dir }
        @selected = index + 3
      end
      set_flash("imported project #{project.name.inspect} — #{prepared.inventory.summary}", ok: true)
    end

    private def close_archive_export : Nil
      @prepared_export.try(&.close)
      @prepared_export = nil
      @archive_export_overlay = nil
      @archive_export_project = nil
      @archive_export_destination = nil
    end

    private def close_archive_import : Nil
      @prepared_import.try(&.close)
      @prepared_import = nil
      @archive_import_overlay = nil
      @archive_name_overlay = nil
    end

    # --- compress (space → Compress) -----------------------------------------

    # Open the compress-scope popup for `project`. Refuses one another live
    # instance is capturing into (VACUUM/deletes would race its writer — the green
    # "● on" dot already flags it), flashing why. Measures reclaimable sizes up
    # front so each option shows roughly what it would free.
    private def start_compress(project : Project) : Nil
      if probe_running(project).held
        set_flash(%(can't compress "#{project.name}" — it's open in another window), ok: false)
        return
      end
      # measure runs several full-table scans synchronously on this event loop; on a large
      # project that blocks repaint/input for a beat, so paint a busy card first (mirrors the
      # VACUUM path) instead of freezing on the stale frame.
      @mode = :measuring
      render
      preview = begin
        Store.prepare_compact(project.db_path)
      rescue Gori::Error | IO::Error | DB::Error | SQLite3::Exception
        @mode = :list
        set_flash(%(can't read "#{project.name}" to compress), ok: false)
        return
      end
      unless preview
        @mode = :list
        set_flash(%(can't compress "#{project.name}" — it's open in another window), ok: false)
        return
      end
      stats, @compact_source = preview
      @compact_project = project
      @compact = CompactOverlay.new(project.name, stats)
      @mode = :compress
    end

    # Compress popup: ↑/↓ move, ‹/› cycle keep-flows, space toggle, ↵/space on the
    # Compress row opens the confirm (else toggles the focused row), esc dismiss.
    private def handle_compress(ev : Termisu::Event::Key) : Project | Symbol?
      ov = @compact
      return nil unless ov
      key = ev.key
      @preedit = ""
      if key.escape? || ev.ctrl_c?
        close_compact
        return nil
      end
      return nil unless compact_box(ov)
      if key.up?
        ov.move(-1)
      elsif key.down?
        ov.move(1)
      elsif key.left?
        ov.adjust(-1)
      elsif key.right?
        ov.adjust(1)
      elsif (key.enter? || key.space?) && !ev.ctrl? && !ev.alt?
        ov.on_run_row? ? request_compress(ov) : ov.toggle
      end
      nil
    end

    # Confirm before the destructive run (compaction can't be undone). Stashes the
    # plan, then reuses the shared danger ConfirmDialog (committed via @confirm_kind).
    private def request_compress(ov : CompactOverlay) : Nil
      return unless project = @compact_project
      plan = ov.plan
      before = ov.stats.db_bytes
      after = ov.stats.after_bytes(plan)
      change = "#{Fmt.size(before)} → ~#{Fmt.size(after)} (−#{Fmt.size(before - after)})" if after < before
      detail = if plan.removes_data?
                 change ? "Shrink #{change}?" : "Remove the selected data and reclaim disk?"
               else
                 change ? "Reclaim free space (VACUUM only): #{change}?" : "Reclaim free space (VACUUM only)?"
               end
      lines = [detail, compression_space(DiskSpace.available(project.db_path), before)]
      lines << "Selected data is permanently deleted before VACUUM." if plan.removes_data?
      confirm_compression(plan, "COMPRESS PROJECT", lines, "compress")
    end

    # The new copy and journal can together need twice the original size.
    # The actual amount depends on the plan and temporary volume, so warn
    # without treating this estimate as either a requirement or a guarantee.
    private def compression_space(free : Int64?, bytes : Int64) : String
      need = bytes.clamp(0_i64, Int64::MAX // 2) * 2
      label = free ? "#{Fmt.size(free)} free" : "Free space unknown"
      label = "Low space: #{label}" if free && free < need
      "#{label}. Temporary files may need ~#{Fmt.size(need)}."
    end

    private def confirm_compression(plan : Store::CompactPlan, title : String, lines : Array(String), button : String) : Nil
      @pending_compact = plan
      @confirm = ConfirmDialog.new(title, lines.join('\n'), confirm_label: button, danger: true)
      @confirm_kind = :compress
      @compact = nil
      @mode = :confirm
    end

    private def offer_reclaim(project : Project, plan : Store::CompactPlan, result : Store::CompactResult) : Nil
      lines = [] of String
      lines << "Selected data was permanently deleted." if plan.removes_data?
      lines << "Disk space was not reclaimed."
      lines << "Free up space before retrying." if result.vacuum_failure.try(&.disk_full?)
      lines << compression_space(DiskSpace.available(project.db_path), result.after_bytes)
      lines << "Retry VACUUM only? This will not delete any data."
      # Never replay the previous strip or keep-newest plan. Re-enter through
      # Store.compact so another opener still prevents the retry.
      confirm_compression(Store::CompactPlan.new, "RECLAIM FAILED", lines, "retry")
    end

    # Run the compaction synchronously (the picker has no background jobs — mirrors
    # the synchronous delete). Paints a brief "Compressing …" frame first since a
    # VACUUM on a large db can block, then flashes the reclaimed size (or failure).
    private def commit_compress : Nil
      project = @compact_project
      plan = @pending_compact
      source = @compact_source
      if project && plan && source
        @mode = :compressing
        render # paint the busy card before the blocking VACUUM
        begin
          if result = Store.compact(project.db_path, plan, source: source)
            if result.vacuumed
              reclaimed = result.reclaimed_bytes > 0 ? "  (−#{Fmt.size(result.reclaimed_bytes)})" : ""
              set_flash(%(compressed "#{project.name}"  #{Fmt.size(result.before_bytes)} → #{Fmt.size(result.after_bytes)}#{reclaimed}), ok: true)
            else
              reload_projects
              offer_reclaim(project, plan, result)
              return
            end
          else
            set_flash(%(can't compress "#{project.name}" — it's open in another window), ok: false)
          end
        rescue ex : Gori::Error | IO::Error | DB::Error | SQLite3::Exception
          set_flash("compress failed: #{ex.message}", ok: false)
        end
        reload_projects
      end
      cancel_confirm # resets mode → :list and clears the confirm/compress state
    end

    private def close_compact : Nil
      @mode = :list
      @compact = nil
      @compact_project = nil
      @compact_source = nil
    end

    private def compact_box(ov : CompactOverlay) : Rect?
      w, h = @backend.size
      ov.overlay_box(Rect.new(0, 0, w, h))
    end

    private def set_flash(msg : String, *, ok : Bool) : Nil
      @flash = msg
      @flash_ok = ok
    end

    private def handle_new(ev : Termisu::Event::Key) : Project | Symbol?
      key = ev.key
      composing = !@preedit.empty?
      @preedit = "" # any committed key ends an in-progress IME composition
      @flash = nil  # …and dismisses the last refusal, as on the list
      if key.escape?
        @mode = :list
      elsif @new_field == :tags
        case @tag_input.handle(ev)
        in .submit?    then return create_from_form
        in .refused?   then set_flash(@tag_input.refusal || "invalid tag", ok: false)
        in .unhandled? then move_new_field(key)
        in .handled?   then nil
        end
      elsif key.enter?
        if @new_field == :name
          if @name.strip.empty? || ProjectPicker.name_creates?(@projects.size, composing)
            # Not while an IME composition is open: its last syllable is not in @name yet,
            # and a create is not something the next key can take back. That ↵ advances
            # instead, as it always has.
            return create_from_form
          else
            @new_field = :desc
          end
        else
          @new_field = :tags # description is optional: ↵ moves on to the (optional) tags
        end
      elsif step = end_edit(ev)
        if @new_field == :name
          @name, _ = LineEdit.apply(step, @name, @name.size, @name_undo)
        else
          @desc, _ = LineEdit.apply(step, @desc, @desc.size, @desc_undo)
        end
      elsif key.up? || key.down? || key.tab? || key.back_tab?
        move_new_field(key)
      elsif (c = ev.char || key.to_char) && !c.control? && !ev.ctrl? && !ev.alt?
        if @new_field == :name
          @name, _ = LineEdit.insert(c, @name, @name.size, @name_undo)
        else
          @desc, _ = LineEdit.insert(c, @desc, @desc.size, @desc_undo)
        end
      end

      nil
    end

    NEW_FIELDS = [:name, :desc, :tags]

    # Whether ↵ on the name creates the project outright. The very first project does (#1841):
    # two optional fields were two more confirmations between a new user and the app, and both
    # can be written later from the Project tab. ↓ still reaches them from the name.
    def self.name_creates?(project_count : Int32, composing : Bool = false) : Bool
      project_count == 0 && !composing
    end

    def self.new_form_hints(field : Symbol, project_count : Int32, *, composing : Bool = false,
                            blank : Bool = false) : HintRow
      row = HintRow.new
      if field == :name && blank
        row.note("Type a name", :essential)
      else
        create = field == :name && name_creates?(project_count, composing)
        row.enter(create ? "Create" : "Next", :essential)
      end
      row.arrows("Fields", :primary)
      row.add("Esc", "Cancel", :exit)
      row
    end

    # ↓ / tab to the next field, ↑ / shift-tab to the previous one, wrapping. Any other key is
    # not a move.
    private def move_new_field(key : Termisu::Input::Key) : Nil
      return unless key.up? || key.down? || key.tab? || key.back_tab?
      i = NEW_FIELDS.index(@new_field) || 0
      @new_field = NEW_FIELDS[(i + (key.up? || key.back_tab? ? -1 : 1)) % NEW_FIELDS.size]
    end

    # ↵ on the tags field with nothing left to commit. A word still in the tags buffer is kept,
    # not dropped. Refused → stay on the form with the reason in the flash row.
    private def create_from_form : Project?
      name = @name.strip
      if name.empty?
        @new_field = :name
        set_flash(ProjectPicker.failed_flash("create", @name,
          Gori::Error.new(ProjectRegistry::UNSLUGGABLE_NAME)), ok: false)
        return nil
      end
      tags = begin
        @tag_input.final_tags
      rescue ex : Gori::Error
        set_flash(ex.message || "invalid tag", ok: false)
        return nil
      end
      # No tags typed leaves a reopened project's tags alone, as an empty description does —
      # `[]` would clear them.
      safe_create(name, @desc.strip, tags.empty? ? nil : tags)
    end

    # --- cross-project flow search (ctrl-f) ------------------------------------

    # ctrl-f — the in-app find chord, so the letter means "search" on both screens. Under the
    # alt command modifier ⌥F reaches here as ctrl-f too: `f` is a claimed key, and `run` folds
    # the alias (Keybind.dealias_event) before any handler sees the event. A bare `f` is a
    # letter of a project name. Class-level so a spec can pin the chord — the picker holds a
    # live Termisu and cannot be built in one.
    def self.global_search_chord?(ev : Termisu::Event::Key) : Bool
      ev.ctrl? && !ev.alt? && ev.key.lower_f?
    end

    # Over the WHOLE registry, most recently active first, whatever the name filter is showing:
    # the question is "which project saw this", and a project hidden by the filter is still an
    # answer to it.
    private def open_global_search : Nil
      @preedit = ""
      @search = ProjectSearchOverlay.new(@projects, @discriminators)
      @mode = :global_search
    end

    private def handle_global_search(ev : Termisu::Event::Key) : Project | Symbol?
      return close_global_search unless search = @search
      finish_global_search(search.handle_key(ev, search_area))
    end

    private def handle_global_search_mouse(w : Int32, h : Int32, mx : Int32, my : Int32) : Project | Symbol?
      return close_global_search unless search = @search
      finish_global_search(search.click(Rect.new(0, 0, w, h), mx, my))
    end

    # The overlay has already stopped any search before handing a hit over. Keep its
    # snapshot so returning from that project can restore the cursor and query.
    private def finish_global_search(outcome : ProjectSearchOverlay::Outcome) : Project | Symbol?
      case outcome.kind
      when :quit
        close_global_search
        return :quit
      when :close
        close_global_search
      when :open
        return open_global_search_hit(outcome)
      end
      nil
    end

    private def open_global_search_hit(outcome : ProjectSearchOverlay::Outcome) : Project?
      return unless hit_project = outcome.project
      project = @registry.list.find { |candidate| candidate.dir == hit_project.dir }
      unless project && File.file?(project.db_path)
        set_flash("that project is no longer available", ok: false)
        return nil
      end
      @focus_flow_id = outcome.flow_id
      project
    end

    private def search_area : Rect
      w, h = @backend.size
      Rect.new(0, 0, w, h)
    end

    private def close_global_search : Nil
      @search.try(&.close)
      @search = nil
      @mode = :list
    end

    # --- mouse ---------------------------------------------------------------

    # Maps a click to a picker entry index (0=New, 1=Temp, 2=Search, 3+=projects),
    # or nil outside the rows. Inverts render_list's layout: action rows at box.y+1+i,
    # a divider, then the windowed project list (from @results_scroll) at box.y+5.
    private def entry_at(mx : Int32, my : Int32) : Int32?
      w, h = @backend.size
      box, res_rows = ProjectPicker.card_metrics(w, h)
      return nil unless box.contains?(mx, my)
      arow = my - (box.y + 1)
      return arow if 0 <= arow < 3 # New / Temp / Search action rows
      list_top = box.y + 1 + 3 + 1 # action rows + divider
      vi = my - list_top
      return nil if vi < 0 || vi >= res_rows
      ri = @results_scroll + vi
      ri < filtered_projects.size ? ri + 3 : nil
    end

    @scrollbars : Scrollbars?

    private def handle_picker_mouse(ev : Termisu::Event::Mouse) : Project | Symbol?
      return nil if @scrollbars.try(&.handle_mouse(ev))
      if ev.wheel?
        return nil unless ev.button.wheel_up? || ev.button.wheel_down?
        return picker_wheel(ev.button.wheel_up? ? -3 : 3)
      end
      # Click handlers can confirm actions such as project deletion. Only a left press activates them.
      return nil unless ev.button.left? && ev.press?
      w, h = @backend.size
      mx, my = ev.x - 1, ev.y - 1
      case @mode
      when :confirm             then handle_confirm_mouse(w, h, mx, my)
      when :settings            then handle_preferences_mouse(w, h, mx, my)
      when :theme               then handle_theme_mouse(w, h, mx, my)
      when :space               then handle_space_mouse(w, h, mx, my)
      when :compress            then handle_compress_mouse(mx, my)
      when :global_search       then handle_global_search_mouse(w, h, mx, my)
      when :archive_export_path then handle_archive_export_click(w, h, mx, my)
      when :archive_import_path then handle_archive_import_click(w, h, mx, my)
      when :archive_import_name then handle_archive_name_click(w, h, mx, my)
      when :new, :rename        then nil # text form — keyboard only (cursor placement is Phase 2)
      else
        # A blocking step (VACUUM, measure, the batch rm_rf) owns the loop — ignore clicks
        # rather than let one land on the list drawn under the busy card.
        BUSY_LABELS.has_key?(@mode) ? nil : handle_list_mouse(mx, my)
      end
    end

    private def handle_archive_export_click(w : Int32, h : Int32, mx : Int32, my : Int32) : Nil
      overlay = @archive_export_overlay
      return unless overlay && overlay_visible?(overlay)
      if overlay.handle_click(Rect.new(0, 0, w, h), mx, my) == :cancel
        close_archive_export
        @mode = :list
      end
    end

    private def handle_archive_import_click(w : Int32, h : Int32, mx : Int32, my : Int32) : Nil
      overlay = @archive_import_overlay
      return unless overlay && overlay_visible?(overlay)
      if overlay.handle_click(Rect.new(0, 0, w, h), mx, my) == :cancel
        close_archive_import
        @mode = :list
      end
    end

    private def handle_archive_name_click(w : Int32, h : Int32, mx : Int32, my : Int32) : Nil
      outcome = @archive_name_overlay.try(&.handle_click(Rect.new(0, 0, w, h), mx, my))
      if outcome == :cancel
        close_archive_import
        @mode = :list
      end
    end

    # Click a compress-popup row to focus + toggle it (or open the confirm on the
    # Compress row); a click outside the card dismisses, like the other overlays.
    private def handle_compress_mouse(mx : Int32, my : Int32) : Project | Symbol?
      ov = @compact
      return nil if ov.nil?
      box = compact_box(ov)
      if box.nil? || !box.contains?(mx, my)
        close_compact
        return nil
      end
      if idx = ov.row_at(box, mx, my)
        ov.set_selected(idx)
        ov.on_run_row? ? request_compress(ov) : ov.toggle
      end
      nil
    end

    # List click: SELECT-FIRST — first click highlights the entry, a second click on
    # the already-selected entry activates it (same model as the History/Issues list).
    # The footer hint's buttons are checked first and fire on a SINGLE click: they're
    # commands, not a selection, so select-first would just make them feel broken.
    private def handle_list_mouse(mx : Int32, my : Int32) : Project | Symbol?
      w, h = @backend.size
      if action = hint_action_at(mx, my, w, h)
        return run_hint_action(action)
      end
      return nil unless idx = entry_at(mx, my)
      if idx == 2
        @marks.end_gesture if @selected != 2
        @selected = 2
        @results_scroll = 0
        @project_query.click_to_cursor(mx, my)
        nil
      elsif idx == @selected
        activate
      else
        # Like a plain arrow, moving the cursor by click ends a ⇧arrow range and hands its
        # marks back; deliberate Tab marks stay. (So does the wheel — on this screen it moves
        # the selection rather than scrolling under it. See picker_wheel.)
        @marks.end_gesture
        @selected = idx
        @results_scroll = 0 if idx < 3 # focusing an action row shows the list from the top
        nil
      end
    end

    private def picker_wheel(delta : Int32) : Nil
      case @mode
      when :settings                           then @preferences.wheel(delta)
      when :theme                              then (@theme_card.move_field(delta); preview_theme)
      when :space                              then @space_selected = (@space_selected + delta.sign).clamp(0, space_entries.size - 1)
      when :compress                           then @compact.try { |ov| ov.move(delta.sign) if compact_box(ov) }
      when :global_search                      then @search.try(&.wheel(delta, search_area))
      when :archive_export_path                then move_visible_overlay(@archive_export_overlay, delta)
      when :archive_import_path                then move_visible_overlay(@archive_import_overlay, delta)
      when :confirm                            then @confirm.try(&.handle_wheel(delta))
      when :new, :rename, :archive_import_name then nil # nothing to scroll
      when .in?(BUSY_LABELS.keys)              then nil # a blocking step owns the loop
      else
        # The picker's wheel moves the SELECTION (it has no independent scroll of its own),
        # so it is an arrow by another name and ends a ⇧arrow range exactly as one does.
        # Without this the anchor outlived a scroll: wheel down five rows, press ⇧↓ once,
        # and the range snapped back to the stale anchor — marking six projects on one key.
        move_selection(delta)
      end
    end

    private def confirm_hint(w : Int32, h : Int32) : HintRow
      if (dlg = @confirm) && confirmation_visible?(dlg, Rect.new(0, 0, w, h))
        return dlg.shortcut_hints
      end
      row = HintRow.new
      row.add("#{ConfirmDialog::CANCEL_KEY}/Esc", "Cancel", :exit, compact: "Esc")
      row
    end

    private def handle_confirm_mouse(w : Int32, h : Int32, mx : Int32, my : Int32) : Nil
      dlg = @confirm
      return if dlg.nil?
      area = Rect.new(0, 0, w, h)
      return unless confirmation_visible?(dlg, area)
      case dlg.handle_click(area, mx, my)
      when :commit then commit_confirmed
      when :cancel then cancel_confirm
      end
    end

    private def handle_preferences_mouse(w : Int32, h : Int32, mx : Int32, my : Int32) : Nil
      # click outside the card → the view returns :close, which pops back to the list
      close_preferences if @preferences.click(Rect.new(0, 0, w, h), mx, my).kind == :close
    end

    private def close_preferences : Nil
      @mode = :list
      # The current drawing may have been edited or restored while browsing,
      # even if the saved selection is unchanged.
      refresh_wallpaper if @preferences.browsed_wallpapers?
    end

    private def handle_theme_mouse(w : Int32, h : Int32, mx : Int32, my : Int32) : Nil
      box = @theme_card.overlay_box(Rect.new(0, 0, w, h))
      if box.contains?(mx, my)
        if idx = @theme_card.field_at(box, mx, my)
          @theme_card.set_field(idx)
          preview_theme
        end
      else
        Theme.apply(@theme_restore) # click outside → cancel the preview, back to the modal
        @resized = true
        @mode = :settings
      end
    end

    private def handle_space_mouse(w : Int32, h : Int32, mx : Int32, my : Int32) : Project | Symbol?
      entries = space_entries
      box = space_menu_box(w, h)
      return close_space_menu unless box.contains?(mx, my) # click away → dismiss
      if idx = space_row_at(box, mx, my)
        if idx == @space_selected
          return activate_space_entry(entries[idx])
        else
          @space_selected = idx
        end
      end
      nil
    end

    # --- rendering -----------------------------------------------------------

    # Decorative wordmark that rides above the "gori" title on the picker. Drawn
    # as a block (every line shares one left edge so the internal spacing — and
    # thus the shape — is preserved; per-line centering would shear it). Only
    # painted when the terminal has rows/cols to spare (see `art_shown?`); short
    # screens fall back to the plain wordmark. Kept in sync with `brand_h` so the
    # card geometry reserves exactly these rows above the card.
    # Shared with Help → About (see Brand). Aliased so the entrance timeline below
    # keeps deriving from the same figure.
    BRAND_ART = Brand::ART
    ART_H     = Brand::ART_H
    # Ink extent of the art: leftmost stroke column and inked width. Centering
    # uses these — not raw line widths — so the visible figure (rather than its
    # leading indentation) is what centres over the wordmark; raw-width centering
    # pushed the figure a few cells right of the wordmark's optical centre.
    ART_LEFT  = Brand::ART_LEFT
    ART_INK_W = Brand::ART_INK_W

    # Entrance effect — three phases on one frame clock (~50 ms/frame, the idle poll):
    #   1. Wave reveal: a diagonal front (top-left → bottom-right) materialises the
    #      art; each cell scrambles through ART_NOISE while its colour fades from
    #      near-canvas up to the gold, then settles on the mark's own block.
    #   2. Glint: a narrow bright band sweeps the same diagonal once — light
    #      catching the finished gold mark.
    #   3. The wordmark, then the tagline, fade in beneath it (see render_list).
    # Every timeline constant derives from BRAND_ART, so swapping the art re-times
    # the entrance. ART_ANIM_DONE is the frame at which everything has resolved —
    # the run loop freezes @art_frame there, and past it the same code paints the
    # identical static logo (band swept out, full gold, text at full strength).
    #
    # ART_NOISE is where the mark's personality lives: the resting figure is plain
    # blocks (legible, font-proof, same as the SVG — see Brand::ART), so the
    # scatter goes into the one second it takes to arrive. One band per reveal
    # stage, ordered light → heavy, so the cell still reads as ink accumulating
    # the way the old ░▒▓ ramp did while looking like noise resolving into a ring.
    # ASCII only: these land in real cells, so a two-cell glyph would smear the row.
    ART_NOISE = {
      {'.', ':', '\'', '`', ',', ';', '-'},
      {'+', '=', '*', '?', '/', '\\', '|', '<', '>'},
      {'#', '%', '&', '@', '8', '$', 'W', 'M'},
    }
    ART_ROW_SLOPE = 2 # diagonal metric d = col + row * SLOPE — the front's tilt
    ART_STAGGER   = 4 # d-units the wave front advances per frame
    ART_MAX_D     = BRAND_ART.map_with_index { |line, row| line.rstrip.size - 1 + row * ART_ROW_SLOPE }.max
    REVEAL_DONE   = ART_MAX_D // ART_STAGGER + ART_NOISE.size + 1
    GLINT_BAND    = 6 # width of the light band, in d-units
    GLINT_SPEED   = 7 # d-units the band advances per frame
    GLINT_DONE    = REVEAL_DONE + (ART_MAX_D + GLINT_BAND) // GLINT_SPEED + 1
    # Text staging: the wordmark starts fading in as the wave crests, the tagline
    # one beat later; each fade spans TEXT_FADE frames. ART_ANIM_DONE covers the
    # slower of glint/tagline so neither can freeze mid-animation.
    TEXT_FADE      = 5
    WORDMARK_START = REVEAL_DONE - 3
    TAGLINE_START  = REVEAL_DONE + 1
    ART_ANIM_DONE  = {GLINT_DONE, TAGLINE_START + TEXT_FADE}.max
    # The strapline under the wordmark (fades in last during the entrance).
    TAGLINE = Brand::TAGLINE

    # --- starfield ------------------------------------------------------------
    # A sparse field of stars behind the picker — the space backdrop the gold
    # mark floats on. Whether a cell holds a star (and its glyph + twinkle
    # phase) is a pure hash of (x, y), so the field is stable across frames and
    # resizes with no stored state; everything drawn later (card, logo,
    # overlays) simply paints over it. Twinkle steps once per
    # 2^STAR_TWINKLE_SHIFT frames, so a star's cell changes colour well under
    # twice a second and the per-frame diff flush stays tiny.
    STAR_DENSITY       = 61_u32                               # ~1 star per this many cells (prime → no visible lattice)
    STAR_TWINKLE_SHIFT =      4                               # frames per twinkle step (2^4 ≈ 0.8 s at the 50 ms poll)
    STAR_LEVELS        = {0.18, 0.30, 0.42, 0.55, 0.42, 0.30} # blend ratios toward the star hue: dim → bright → dim
    STAR_FADE          =    8                                 # frames the field takes to fade in with the entrance
    STAR_GOLD_BOOST    = 0.15                                 # extra brightness for the rare gold ✦ so it reads as a glint

    # Deterministic per-cell mix deciding star existence, glyph, and phase.
    # Wrapping ops only — must be pure and total for any cell at any size.
    private def star_hash(x : Int32, y : Int32) : UInt32
      h = (x.to_u32! &* 0x9E3779B1_u32) ^ (y.to_u32! &* 0x85EBCA77_u32)
      h ^= h >> 15
      h &*= 0xC2B2AE3D_u32
      h ^ (h >> 13)
    end

    # The sparse set of stars depends only on the dimensions. Colours
    # and phase still follow the current frame and live theme preview.
    private record Star, x : Int32, y : Int32, seed : UInt32
    @stars : {Int32, Int32, Array(Star)}?

    private def stars_for(w : Int32, h : Int32) : Array(Star)
      if (cached = @stars) && cached[0] == w && cached[1] == h
        return cached[2]
      end
      # When the width shrinks or stays put, copy the visible part of
      # each cached row and scan only new rows. Reserve space using
      # the density, with bounded headroom for variation in the hash.
      expected = (w.to_i64 * h // STAR_DENSITY).clamp(0, 4096).to_i
      stars = Array(Star).new(expected + expected // 4 + 4)
      start_row = 0
      if cached && cached[0] >= w
        cached[2].each do |star|
          break if star.y >= h
          stars << star if star.x < w
        end
        start_row = cached[1]
      end
      (start_row...h).each do |y|
        w.times do |x|
          seed = star_hash(x, y)
          stars << Star.new(x, y, seed) if seed % STAR_DENSITY == 0
        end
      end
      @stars = {w, h, stars}
      stars
    end

    # Paint the starfield across the whole canvas (right after the bg fill,
    # before any content). Mostly muted '·' dots; ~1 in 8 is a gold '✦' echoing
    # the mark. Colours blend toward Theme.bg so the field stays subtle on
    # every palette, light themes included. The fade-in rides the entrance
    # clock, so the sky appears just before the logo materialises.
    private def draw_starfield(screen : Screen, w : Int32, h : Int32) : Nil
      intro = (@art_frame / STAR_FADE.to_f).clamp(0.0, 1.0)
      return if intro <= 0
      step = @star_frame.to_u32! >> STAR_TWINKLE_SHIFT
      bg = Theme.bg
      stars_for(w, h).each do |star|
        hash = star.seed
        phase = ((step &+ (hash >> 5)) % STAR_LEVELS.size.to_u32).to_i
        gold = ((hash >> 8) & 7_u32) == 0
        t = STAR_LEVELS[phase]
        t += STAR_GOLD_BOOST if gold
        hue = gold ? Theme.focus_gold : Theme.muted
        screen.cell(star.x, star.y, gold ? '✦' : '·', Theme.blend(hue, bg, {t * intro, 1.0}.min), bg)
      end
    end

    @wallpaper_key : String?
    @wallpaper : PickerWallpaper | CustomWallpaper | String?

    private def refresh_wallpaper : Nil
      value = Settings.picker_wallpaper
      @wallpaper_key = value
      @wallpaper = if Settings.custom_wallpaper_name(value)
                     CustomWallpaper.load(value)
                   elsif value == "gold" || Settings::PICKER_SCENES.has_key?(value)
                     PickerWallpaper.new(name: value)
                   end
    end

    private def draw_wallpaper(screen : Screen, w : Int32, h : Int32) : Nil
      refresh_wallpaper if @wallpaper_key != Settings.picker_wallpaper
      case art = @wallpaper
      when PickerWallpaper
        return art.draw(screen, @art_frame)
      when CustomWallpaper
        below = @mode != :new && @mode != :rename
        if rect = art.placement(w, h, below: below)
          return art.draw(screen, rect, @art_frame)
        end
      end
      draw_starfield(screen, w, h)
    end

    private def render : Nil
      screen = Screen.new(@backend)
      bars = @scrollbars ||= Scrollbars.new
      bars.clear
      w, h = screen.width, screen.height
      screen.fill(Rect.new(0, 0, w, h), Theme.bg)
      unless fits?(w, h)
        screen.text(0, 0, "terminal too small for the project picker", Theme.red, Theme.bg)
        screen.text(0, 1, "resize to continue · Ctrl+C quits", Theme.muted, Theme.bg)
        present(screen)
        return
      end
      draw_wallpaper(screen, w, h)
      cw = {w - 4, MENU_WIDTH}.min
      cx = {(w - cw) // 2, 0}.max
      case @mode
      when :new
        render_new(screen, cx, cw, w, h)
      when :rename
        render_rename(screen, cx, cw, w, h)
      when :archive_export_path, :archive_import_path, :archive_import_name
        render_archive_overlay(screen, w, h)
      else
        render_list(screen, w, h)
        screen.scrollbars = bars
        render_confirmation(screen, Rect.new(0, 0, w, h)) if @mode == :confirm
        @preferences.render(screen, Rect.new(0, 0, w, h)) if @mode == :settings
        @theme_card.render(screen, Rect.new(0, 0, w, h)) if @mode == :theme
        render_space_menu(screen, w, h) if @mode == :space
        @compact.try(&.render(screen, Rect.new(0, 0, w, h))) if @mode == :compress
        @search.try(&.render(screen, Rect.new(0, 0, w, h))) if @mode == :global_search
        render_busy(screen, w, h) if BUSY_LABELS.has_key?(@mode)
      end
      present(screen)
    end

    private def render_confirmation(screen : Screen, area : Rect) : Nil
      return unless dlg = @confirm
      if confirmation_visible?(dlg, area)
        dlg.render(screen, area)
      else
        Overlay.too_small(screen, area, "resize to review the archive", "esc cancel")
      end
      if dlg.overlay_box(area).bottom < area.bottom
        confirm_hint(area.w, area.h).draw_centered(screen, area.bottom - 1, area.w)
      end
    end

    private def fits?(w : Int32, h : Int32) : Bool
      ProjectPicker.fits?(w, h)
    end

    private def present(screen : Screen) : Nil
      # Sync the terminal hardware cursor to the focused caret so the terminal's
      # own IME composition UI (jamo/candidate popup) anchors at the right cell —
      # same as the Runner does for the in-app fields. When no field is focused
      # (e.g. New/Temp rows) hide the cursor so it doesn't linger at a stale spot.
      if pos = screen.desired_cursor
        @term.set_cursor(pos[0], pos[1], visible: true)
      else
        @term.hide_cursor
      end
      # Full repaint right after a resize (the diff renderer would leave stale
      # cells, especially for the centered layout); a cheap diff otherwise. The
      # backend forwards only the cells that changed this frame.
      @backend.flush(sync: @resized)
      @resized = false
    end

    private def render_archive_overlay(screen : Screen, w : Int32, h : Int32) : Nil
      area = Rect.new(0, 0, w, h)
      card = case @mode
             when :archive_export_path then @archive_export_overlay
             when :archive_import_path then @archive_import_overlay
             when :archive_import_name then @archive_name_overlay
             end
      return unless card
      card.render(screen, area)
      card.shortcut_hints.draw_centered(screen, h - 1, w)
    end

    # Centered like a game main menu: title + menu block vertically centered,
    # the column itself horizontally centered, hints pinned to the bottom edge.
    #
    # Layout (search is *not* live-by-default):
    #   New
    #   Temp
    #   [blank for breathing room]
    #   🔍 Search   <--- arrow here ("enter" the search area) then type for fuzzy
    #   [gap]
    #   project matches (or all when no query)
    private def render_list(screen : Screen, w : Int32, h : Int32) : Nil
      fp = filtered_projects

      # One rounded card holds the actions (New / Temp / Search), a tee divider,
      # then the scrollable project list — the same header + divider + list shape
      # the overlays use, so the picker matches the rest of the app.
      actions = 3
      box, res_rows = ProjectPicker.card_metrics(w, h)
      top = box.y - 3 # the "𝓰𝓸𝓻𝓲" wordmark sits 3 rows above the card

      # The decorative art (when it fits) sits ART_GAP rows above the wordmark;
      # card_metrics reserved ART_H + ART_GAP rows above `top` for exactly this.
      # Draw directly over the wallpaper so the logo has no panel behind it.
      draw_brand_art(screen, top - ART_H - ART_GAP, w, @art_frame) if ProjectPicker.art_shown?(w, h)
      render_hero_text(screen, top, w, h)

      Frame.card(screen, box)

      # action rows — selection indices 0=New, 1=Temp, 2=Search
      picker_row(screen, box, 0, "+ New project", "")
      picker_row(screen, box, 1, "~ Temp project", "ephemeral · not saved", short_meta: "not saved")
      render_search_row(screen, box)

      # divider with the result count embedded (mirrors how a card title rides the
      # top border)
      div_y = box.y + 1 + actions
      Frame.tee_divider(screen, box, div_y, bg: Theme.panel)
      count = query.empty? ? "Projects (#{fp.size})" : "Matches (#{fp.size})"
      # The live mark count rides the divider the way the in-app mark chip rides the filter
      # row — including how much of the set the current search is hiding, since a mark
      # outlives the query that scrolled it off screen and still aims the next delete.
      unless @marks.empty?
        # Reload prunes marks to the current registry. A blank filter
        # therefore shows all marks, without a scan on every frame.
        hidden = fp.same?(@projects) ? 0 : @marks.hidden_count(fp, &.dir)
        count += ProjectPicker.mark_chip(@marks.size, hidden)
      end
      screen.text(box.x + 2, div_y, " #{count} ", Theme.muted, Theme.panel, width: {box.w - 4, 1}.max)
      list_top = div_y + 1

      ensure_results_visible(res_rows)
      if fp.empty?
        msg = query.empty? ? "no projects yet" : "no matches"
        screen.text(box.x + 3, list_top, msg, Theme.muted, Theme.panel)
        # The moment a name search comes up empty is the moment the operator may have meant
        # "which project SAW this" — say where that search lives (#1229).
        if !query.empty? && res_rows > 1
          screen.text(box.x + 3, list_top + 1, Hotkeys.retag("^F searches every project's flows"),
            Theme.muted, Theme.panel, width: {box.w - 5, 1}.max)
        end
      elsif !search_covers_rows?(box, list_top, res_rows, w, h)
        (0...res_rows).each do |vi|
          ri = @results_scroll + vi
          break if ri >= fp.size
          proj = fp[ri]
          py = list_top + vi
          is_selected = (ri + 3 == @selected)
          # A marked row reads as a dim band with a FULLER gutter bar, so it stays legible
          # as marked next to the cursor row (accent band + ▎) and on the cursor row that is
          # ALSO marked (accent band + ▌) — the same two glyphs every marking list in gori
          # uses. Both are single-width, so the row never shifts.
          marked = @marks.marked?(proj.dir)
          bg = is_selected ? Theme.accent_bg : (marked ? Theme.selection_dim : Theme.panel)
          screen.fill(Rect.new(box.x + 1, py, box.w - 2, 1), bg) if is_selected || marked
          screen.cell(box.x + 1, py, marked ? '▌' : (is_selected ? '▎' : ' '), Theme.accent, bg)
          fg = is_selected || marked ? Theme.text_bright : Theme.text
          draw_row(screen, box, py, proj, fg, bg)
        end
      end

      render_details(screen, box, h)
      companion = draw_companion(screen, w, h)
      render_notice_row(screen, companion, w, h)

      case @mode
      when :list
        row, fitted, x = list_hint_layout(w, fp.empty?)
        row.draw(screen, x, h - 2, fitted, bg: Theme.bg)
      when :space
        space_hints.draw_centered(screen, h - 2, w)
      when :compress
        @compact.try(&.shortcut_hints(Rect.new(0, 0, w, h)).draw_centered(screen, h - 2, w))
      when :global_search
        @search.try(&.shortcut_hints(Rect.new(0, 0, w, h)).draw_centered(screen, h - 2, w))
      else
        # Settings and confirmations own their instructions.
        if label = BUSY_LABELS[@mode]?
          centered(screen, h - 2, label.strip.downcase, Theme.muted, w)
        end
      end
    end

    # The opaque search card covers the project rows on most screens. Avoid
    # polling their file sizes, timestamps and running state every 50 ms.
    # The wordmark, details and notice can still be visible around the card.
    private def search_covers_rows?(box : Rect, top : Int32, rows : Int32, w : Int32, h : Int32) : Bool
      return false unless @mode == :global_search
      return false unless cover = @search.try(&.overlay_box(Rect.new(0, 0, w, h)))
      cover.contains?(box.x, top) && cover.contains?(box.right - 1, top + rows - 1)
    end

    private def space_hints : HintRow
      entries = space_entries
      row = HintRow.new
      row.arrows("Select") if entries.size > 1
      row.enter(entries[@space_selected]?.try(&.label) || "Run", :essential)
      entries.each do |entry|
        key = entry.key
        if key.uppercase?
          row.add("Shift+#{key}", entry.label, :extra, compact: "⇧#{key}")
        else
          row.add(key.to_s, entry.label, :extra)
        end
      end
      row.add("Esc", "Close", :exit)
      row
    end

    # Keep just the selected project's fitted lines. The registry owns the
    # tags, and the date can change for legacy projects without an ID file.
    private record Details, dir : String, census : Census?, room : Int32, theme : UInt32,
      at : Time::Instant, lines : Array(Array({String, Color}))

    @details : Details?

    private def detail_lines(proj : Project, room : Int32) : Array(Array({String, Color}))
      now = Time.instant
      census = @census[proj.dir]?
      if (cached = @details) && cached.dir == proj.dir && cached.census == census &&
         cached.room == room && cached.theme == Theme.revision && now - cached.at < RUNNING_PROBE_TTL
        return cached.lines
      end
      lines = [ProjectPicker.detail_facts(census, proj.created, room)]
      if tags = @tags_by_dir[proj.dir]?
        lines << ProjectPicker.fit_tags(tags, room)
      end
      lines.reject!(&.empty?)
      @details = Details.new(proj.dir, census, room, Theme.revision, now, lines)
      lines
    end

    # The cursor project's details, centred under the card: its counts and creation date, then
    # its tags. Tags are found by search (`#tag`) and read here, never drawn on the rows. Only
    # on rows clear of the notice row (h - 3) and the hint.
    private def render_details(screen : Screen, box : Rect, h : Int32) : Nil
      return if box.bottom >= h - 3
      return unless proj = selected_project
      room = {box.w - 4, 1}.max
      detail_lines(proj, room).each_with_index do |cells, i|
        y = box.bottom + i
        break if y >= h - 3
        x = box.x + (box.w - cells.sum { |(text, _)| Screen.display_width(text) }) // 2
        cells.each do |(text, color)|
          screen.text(x, y, text, color, Theme.bg)
          x += Screen.display_width(text)
        end
      end
    end

    # `360k flows · 12 issues · created 2026-09-14`: the counts read `…` until taken and `?`
    # when the census could not tell. A part that does not fit `room` is left out, last first;
    # issues and the date are also left out when the project has none to show.
    def self.detail_facts(census : Census?, created : Time?, room : Int32) : Array({String, Color})
      parts = [counted(census, census.try(&.flows), "flow")]
      parts << counted(census, census.try(&.issues), "issue") unless census && census.issues.nil?
      parts << [{"created #{created.to_local.to_s("%Y-%m-%d")}", Theme.muted}] if created
      cells = [] of {String, Color}
      parts.each_with_index do |part, i|
        part = [{" · ", Theme.muted}] + part if i > 0
        break if (cells + part).sum { |(text, _)| Screen.display_width(text) } > room
        cells.concat(part)
      end
      cells
    end

    private def self.counted(census : Census?, n : Int64?, noun : String) : Array({String, Color})
      number = census ? (n ? Fmt.count(n) : "?") : "…"
      [{number, n ? Theme.text : Theme.muted}, {n == 1 ? " #{noun}" : " #{noun}s", Theme.muted}]
    end

    # Miss Ring stands in the bottom-right corner, over the wallpaper and beside the card
    # — but only on the plain list: every other mode floats something of its own (the space
    # menu shares her corner outright), and the picker draws those AFTER the list, which
    # would clip her box and leave an orphaned corner behind.
    #
    # Returns her SPOT on this screen, which the notice row turns on — non-nil from the
    # frame she has room to stand on, not from the frame she first paints on. The gap is
    # the second the entrance animation holds her back for (see #tick_companion): the row must
    # already know she is coming, or it flashes the update notice she is about to deliver.
    private def draw_companion(screen : Screen, w : Int32, h : Int32) : Rect?
      return nil unless @mode == :list
      return nil unless rect = companion_rect(w, h)
      if frame = @companion.frame
        Companion.draw(screen, ProjectPicker.companion_stage(w, h), frame)
      end
      rect
    end

    # The row above the hint (h-3): a transient compaction result when present, else why
    # the last open failed, else the once-per-release "update available" notice. The
    # compaction flash is a direct response to a keypress, so it takes the row; the others
    # return when the flash clears on the next keystroke. The open error outranks the
    # update notice — one explains the screen the operator is looking at, the other is an
    # aside — and it persists rather than fading, since it is the ONLY on-screen trace that
    # a project failed to open.
    #
    # Miss Ring paints nothing here. She takes the row off the update notice while she is
    # saying it (and while she still owes it), because for those seconds her bubble IS the
    # notice — the row would otherwise carry the same news a second time, in a second
    # wording, three rows below the bubble carrying it.
    private def render_notice_row(screen : Screen, companion : Rect?, w : Int32, h : Int32) : Nil
      if flash = @flash
        centered(screen, h - 3, flash, @flash_ok ? Theme.green : Theme.red, w)
      elsif open_error = @open_error
        # Capped rather than left to run off the edge: a db path makes this the one notice
        # of unbounded length. The leading words carry the meaning, and gori.log has it all.
        centered(screen, h - 3, open_error, Theme.red, w, width: w - 2)
      elsif companion && (@update_line || companion_speaking?)
        # Her saying it IS the notice reaching the screen — the marker must burn here too,
        # or the row's own paint (seconds later, and only if the operator is still on this
        # screen) would be the sole path that ever records it.
        persist_update_notice if @update_spoken
      elsif notice = @update_notice
        centered(screen, h - 3, notice, Theme.yellow, w)
        persist_update_notice
      elsif (problem = @wallpaper).is_a?(String)
        centered(screen, h - 3, "#{problem} · showing stars", Theme.muted, w, width: w - 2)
      end
    end

    # Mark this release "read", once it has actually reached the screen — so a fetch that
    # lands as the user opens a project doesn't burn the one showing. Called from whichever
    # path painted it (the notice row, or Miss Ring saying it), hence the guard here rather
    # than at the call sites.
    private def persist_update_notice : Nil
      return if @notice_persisted
      @notice_persisted = true
      Settings.update_notified_version = @update_notice_version
      Settings.save
    end

    # Use the same fitted pairs for the centered footer and its buttons.
    # Only tokens with a click action act as buttons. Marking and clearing
    # remain keyboard gestures.
    # A single layout serves both painting and clicks. Rows past Search
    # share the same commands. Colours are resolved at draw time.
    private record HintKey, width : Int32, row : Int32, empty : Bool, searching : Bool,
      marked : Bool, ascii : Bool, alt : Bool, os : Verb::OsProfile::Os

    @hint_layout : {HintKey, HintRow, HintRow::Fitted}?

    private def list_hint_layout(w : Int32, empty : Bool = filtered_projects.empty?) : {HintRow, HintRow::Fitted, Int32}
      key = HintKey.new(w, {@selected, 3}.min, empty, !query.empty?, !@marks.empty?,
        ConsoleGlyphs.ascii?, Hotkeys.alias_active?, Verb::OsProfile.active)
      if (saved = @hint_layout) && saved[0] == key
        row, fitted = saved[1], saved[2]
      else
        row = list_hints(empty)
        fitted = row.fit(w)
        @hint_layout = {key, row, fitted}
      end
      {row, fitted, (w - fitted.width) // 2}
    end

    private def list_hints(empty : Bool) : HintRow
      row = HintRow.new
      row.arrows("Select")
      if action = enter_label(empty)
        row.add("Enter", action, :essential, compact: "↵", click: :open)
      end
      if space_opens_menu?
        row.add("Space", @selected == 2 ? "Import" : "Menu", :essential, click: :space)
      end
      if @selected >= 3
        row.tab("Mark", :secondary)
      else
        row.note("Type to search")
        row.command("n", "New", click: :new)
        row.command("t", "Temp", click: :temp)
      end
      unless @marks.empty? && query.empty?
        row.add("Esc", @marks.empty? ? "Clear" : "Unmark", :exit)
      end
      row.command("d", "Delete", click: :delete) if @selected >= 3 || !@marks.empty?
      row.command(",", "Settings", :context, click: :settings)
      row.command("c", "Quit", :exit, click: :quit)
      row.command("f", "Search all", click: :search_all)
      row
    end

    private def enter_label(empty : Bool) : String?
      case @selected
      when 0 then "New"
      when 1 then "Temp"
      when 2 then "Open" unless empty
      else        "Open"
      end
    end

    private def hint_action_at(mx : Int32, my : Int32, w : Int32, h : Int32) : Symbol?
      return nil unless @mode == :list && my == h - 2
      row, fitted, x = list_hint_layout(w)
      row.click_at(mx - x, fitted)
    end

    # Run a footer button. Each arm mirrors its chord in `handle_list_key` exactly — notably
    # `:new`, which (like ctrl-n) direct-creates when the search box already holds a name
    # rather than opening the form with it retyped.
    private def run_hint_action(action : Symbol) : Project | Symbol?
      case action
      # `return`, not a bare call: `activate`'s Project IS how the picker says "open
      # this" (see `run`). Without it the footer button did nothing, and on the Temp row
      # it silently created a project directory on disk and abandoned it, once per click.
      when :open           then return activate
      when :space          then open_space_menu
      when :archive_import then start_archive_import
      when :temp           then return open_temp
      when :quit           then return :quit
      when :new
        name = ProjectPicker.quick_create_name(query)
        return safe_create(name) if name
        start_new
      when :delete     then request_delete
      when :search_all then open_global_search
      when :settings
        @preferences.open_default
        @mode = :settings
      end
      nil
    end

    # Bottom-right space menu over the project list — open / rename / delete.
    # Mirrors the in-session SpaceMenu chrome (card + mnemonic + ▎ selection).
    private def space_menu_box(w : Int32, h : Int32) : Rect
      ProjectPicker.space_menu_box(w, h, space_entries, space_menu_title)
    end

    # "SPACE · 3 MARKED" while a mark set is live — the picker's form of the Runner's space
    # menu banner, so opening the menu over marks announces up front that Delete below is
    # plural. Sized for BOTH the widest label and this title: Frame.card ellipsizes a title
    # past `w - 4`, and a menu that silently truncates its own count is worse than no count.
    private def space_menu_title : String
      return "IMPORT" unless @space_project || selected_project
      @marks.empty? ? "SPACE" : "SPACE · #{@marks.size} MARKED"
    end

    def self.space_menu_box(w : Int32, h : Int32, entries : Array(SpaceEntry), title : String) : Rect
      label_w = entries.max_of { |e| Screen.display_width(e.label) }
      mw = {label_w + 6, Screen.display_width(title) + 5, 16}.max # border + ▎ + key + gap + label + border
      mw = {mw, w - 2}.min
      mh = entries.size + 2
      x = {w - mw - 2, 0}.max
      y = {h - mh - 3, 1}.max # above the hint row
      Rect.new(x, y, mw, mh)
    end

    private def space_row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      i = my - (box.y + 1)
      return nil if i < 0 || i >= space_entries.size
      return nil if mx <= box.x || mx >= box.right - 1
      i
    end

    private def render_space_menu(screen : Screen, w : Int32, h : Int32) : Nil
      box = space_menu_box(w, h)
      Frame.card(screen, box, space_menu_title, border: Theme.border_focus)
      space_entries.each_with_index do |entry, i|
        ry = box.y + 1 + i
        active = i == @space_selected
        bg = Frame.row_band(screen, box, ry, active)
        screen.text(box.x + 2, ry, entry.key.to_s, Theme.accent, bg, Attribute::Bold)
        screen.text(box.x + 4, ry, entry.label, active ? Theme.text_bright : Theme.text, bg,
          width: {box.w - 5, 0}.max)
      end
    end

    # A small centered busy card painted while a synchronous blocking step runs (the picker
    # has no background jobs / spinner), so the freeze reads as work — the measure scan on a
    # multi-GB project, then the VACUUM.
    # The blocking steps the picker runs on its own event loop, and what the busy card calls
    # each. Keyed by @mode so `render` needs no growing `||` chain, and so a mode added
    # without a label can't silently paint a blank card.
    BUSY_LABELS = {
      :measuring         => " Measuring … ",
      :compressing       => " Compressing … ",
      :deleting          => " Deleting … ",
      :preparing_archive => " Reading archive … ",
      :exporting_archive => " Writing archive … ",
      :importing_archive => " Importing project … ",
    }

    private def render_busy(screen : Screen, w : Int32, h : Int32) : Nil
      msg = BUSY_LABELS[@mode]? || " Working … "
      bw = {Screen.draw_width(msg) + 4, 22}.max
      bh = 3
      box = Rect.new({(w - bw) // 2, 0}.max, {(h - bh) // 2, 0}.max, bw, bh)
      Frame.card(screen, box, border: Theme.border_focus)
      screen.text(box.x + (box.w - Screen.draw_width(msg)) // 2, box.y + 1, msg, Theme.text_bright, Theme.panel, Attribute::Bold)
    end

    private def render_rename(screen : Screen, cx : Int32, cw : Int32, w : Int32, h : Int32) : Nil
      top = {(h - 4) // 2, 1}.max
      Chrome.render_wordmark(screen, 0, top, center_w: w, bg: Theme.bg)
      proj = @pending_rename
      subtitle = proj ? %(rename "#{proj.name}") : "rename project"
      centered(screen, top + 2, subtitle, Theme.muted, w)
      iy = top + 3
      screen.fill(Rect.new(cx, iy, cw, 1), Theme.panel)
      prefix = "name › "
      screen.text(cx + 2, iy, prefix, Theme.text_bright, Theme.panel)
      nbase = cx + 2 + Screen.display_width(prefix)
      nwidth = {cw - Screen.display_width(prefix) - 2, 1}.max
      screen.input_line(nbase, iy, @rename_name, @rename_name.size, @preedit, Theme.text_bright, Theme.panel, width: nwidth)
      render_form_flash(screen, w, h, iy)
      HintRow.input("Save", "Cancel").draw_centered(screen, h - 2, w)
    end

    # The refusal row for the two FORM modes (:new, :rename), which draw alone — `render_list`
    # and its `render_notice_row` are not on screen there, so without this the flash a refused
    # create or rename sets would be written and never painted. Same row and same colour as
    # the list's notice, so one message row means one thing on every screen of this picker.
    # Capped: a filesystem error carries a path of unbounded length.
    #
    # `panel_bottom` is the last row the form itself drew. On a short terminal the notice row
    # (`h - 3`) lands INSIDE that panel — at h = 9 the new-project panel occupies rows 5–7 and
    # `h - 3` is 6 — and painting there in the screen's background colour scribbles over the
    # `name ›` / `description ›` fields the operator is still editing. Slide below the panel
    # where there is room, and decline to draw at all where there is not: the same stance
    # ConfirmDialog takes on a card it cannot fit.
    private def render_form_flash(screen : Screen, w : Int32, h : Int32, panel_bottom : Int32) : Nil
      return unless flash = @flash
      y = {h - 3, panel_bottom + 1}.max
      return if y >= h - 2 # h - 2 is the hint row
      centered(screen, y, flash, @flash_ok ? Theme.green : Theme.red, w, width: w - 2)
    end

    # One action/result row inside the picker card: selection band + ▎ bar, label
    # left, meta right. Row `idx` 0/1 are New/Temp (Search is its own renderer).
    private def picker_row(screen : Screen, box : Rect, idx : Int32, label : String, meta : String, *, short_meta : String = "") : Nil
      y = box.y + 1 + idx
      selected = idx == @selected
      bg = selected ? Theme.accent_bg : Theme.panel
      screen.fill(Rect.new(box.x + 1, y, box.w - 2, 1), bg) if selected
      screen.cell(box.x + 1, y, selected ? '▎' : ' ', Theme.accent, bg)
      screen.text(box.x + 3, y, label, selected ? Theme.text_bright : Theme.text, bg)
      available = box.w - Screen.display_width(label) - 6 # padding and a gap after the label
      meta = short_meta if Screen.display_width(meta) > available
      screen.text(box.right - Screen.display_width(meta) - 2, y, meta, Theme.muted, bg) unless meta.empty?
    end

    # The search row (index 2): typing filters only when this row is selected.
    private def render_search_row(screen : Screen, box : Rect) : Nil
      y = box.y + 1 + 2
      selected = @selected == 2
      bg = selected ? Theme.accent_bg : Theme.panel
      screen.fill(Rect.new(box.x + 1, y, box.w - 2, 1), bg) if selected
      screen.cell(box.x + 1, y, selected ? '▎' : ' ', Theme.accent, bg)
      screen.text(box.x + 3, y, "›", selected ? Theme.accent : Theme.muted, bg)
      qx = box.x + 5
      if selected || !query.empty?
        @project_query.render(screen, qx, y, box.w - 7, selected, Theme.text_bright, bg)
      else
        @project_query.forget_geometry
        screen.text(qx, y, "search name, slug, id, path or #tag…", Theme.muted, bg, width: box.w - 7)
      end
    end

    private def render_new(screen : Screen, cx : Int32, cw : Int32, w : Int32, h : Int32) : Nil
      top = {(h - 6) // 2, 1}.max
      Chrome.render_wordmark(screen, 0, top, center_w: w, bg: Theme.bg)
      centered(screen, top + 2, "new project", Theme.muted, w)
      iy = top + 3
      # Input area: name (required), description and tags (optional), the tag suggestions
      screen.fill(Rect.new(cx, iy, cw, 4), Theme.panel)
      name_active = @new_field == :name
      name_fg = name_active ? Theme.text_bright : Theme.text
      name_prefix = "name › "
      screen.text(cx + 2, iy, name_prefix, name_fg, Theme.panel)
      nbase = cx + 2 + Screen.display_width(name_prefix)
      nwidth = {cw - Screen.display_width(name_prefix) - 2, 1}.max
      if name_active
        screen.input_line(nbase, iy, @name, @name.size, @preedit, name_fg, Theme.panel, width: nwidth)
      else
        screen.text(nbase, iy, @name, name_fg, Theme.panel, width: nwidth)
      end

      desc_active = @new_field == :desc
      desc_fg = desc_active ? Theme.text_bright : Theme.text
      if @desc.empty? && !desc_active
        screen.text(cx + 2, iy + 1, "description (optional) › ", desc_fg, Theme.panel)
      else
        desc_prefix = "description › "
        screen.text(cx + 2, iy + 1, desc_prefix, desc_fg, Theme.panel)
        dbase = cx + 2 + Screen.display_width(desc_prefix)
        dwidth = {cw - Screen.display_width(desc_prefix) - 2, 1}.max
        if desc_active
          screen.input_line(dbase, iy + 1, @desc, @desc.size, @preedit, desc_fg, Theme.panel, width: dwidth)
        else
          screen.text(dbase, iy + 1, @desc, desc_fg, Theme.panel, width: dwidth)
        end
      end

      render_tags_field(screen, cx, cw, iy + 2, h)

      render_form_flash(screen, w, h, iy + 3) # the panel is four rows tall
      row = if @new_field == :tags
              @tag_input.shortcut_hints(@name.strip.empty? ? "Name" : "Create", form: true)
            else
              ProjectPicker.new_form_hints(@new_field, @projects.size, composing: !@preedit.empty?, blank: @name.strip.empty?)
            end
      row.draw_centered(screen, h - 2, w)
    end

    # The form's tags row and, while it has focus, the suggestions beneath it.
    private def render_tags_field(screen : Screen, cx : Int32, cw : Int32, y : Int32, h : Int32) : Nil
      active = @new_field == :tags
      fg = active ? Theme.text_bright : Theme.text
      untouched = @tag_input.tags.empty? && @tag_input.buffer.empty? && !active
      prefix = untouched ? "tags (optional) › " : "tags › "
      screen.text(cx + 2, y, prefix, fg, Theme.panel)
      return if untouched
      base = cx + 2 + Screen.display_width(prefix)
      width = {cw - Screen.display_width(prefix) - 2, 1}.max
      @tag_input.render_field(screen, base, y, width, fg, Theme.panel, active, @preedit)
      # Off a terminal so short that the row would land on the hint (h - 2).
      if active && y + 1 < h - 2
        @tag_input.render_suggestions(screen, base, y + 1, width, Theme.panel)
      else
        @tag_input.hide_suggestions
      end
    end

    # `width` caps the drawn text (Screen#text ellipsizes past it). Uncapped by default,
    # matching every caller that passes a message it has already sized; pass it for text
    # of unbounded length (a db path in an open error), which would otherwise clamp to
    # x=0 and run off the right edge into the hint row.
    private def centered(screen : Screen, y : Int32, text : String, fg : Color, w : Int32,
                         attr : Attribute = Attribute::None, width : Int32? = nil) : Nil
      screen.text({(w - Screen.draw_width(text)) // 2, 0}.max, y, text, fg, Theme.bg, attr: attr, width: width)
    end

    # Draw BRAND_ART as one centered block: every line starts at the same left
    # edge (derived from the ink extent — see ART_LEFT/ART_INK_W) so the figure
    # keeps its shape rather than each row centering on its own width. Accent
    # colour so it reads as a logo mark distinct from the wordmark beneath it.
    #
    # `frame` drives the entrance (see the timeline constants above): the diagonal
    # wave front reveals cells by their d-coordinate, each scrambling through
    # ART_NOISE and fading up to the gold before settling on the figure's own
    # glyph; the glint band then sweeps the same diagonal once. Past ART_ANIM_DONE
    # every cell has settled, so the same call renders the final static logo — the
    # one Help → About draws.
    private def draw_brand_art(screen : Screen, y : Int32, w : Int32, frame : Int32) : Nil
      x = {(w - ART_INK_W) // 2 - ART_LEFT, 0}.max
      BRAND_ART.each_with_index do |line, i|
        line.each_char_with_index do |ch, col|
          next if ch == ' '
          d = col + i * ART_ROW_SLOPE
          prog = frame - d // ART_STAGGER
          next if prog <= 0 # not yet reached by the wave front
          settled = prog > ART_NOISE.size
          glyph, fg = art_cell(prog, ch, col, i, frame)
          fg = glint_tint(d, frame, fg) if settled
          screen.cell(x + col, y + i, glyph, fg, Theme.bg, attr: Attribute::Bold)
        end
      end
    end

    # Glyph + colour for a cell `prog` frames after the wave front reached it: a
    # scrambled ART_NOISE glyph from the band matching the stage, colour ramping
    # up toward full strength, then the cell's settled ink.
    #
    # `Brand.ink` resolves that settled pair — which for a far-ring cell is a
    # dimmed gold — and the ramp aims at it rather than at focus_gold, so the far
    # ring arrives at its own shade instead of reaching full gold and dropping
    # back a frame later.
    private def art_cell(prog : Int32, ch : Char, col : Int32, row : Int32, frame : Int32) : {Char, Color}
      glyph, settled_fg = Brand.ink(ch, Theme.focus_gold)
      return {glyph, settled_fg} if prog > ART_NOISE.size
      t = 0.35 + 0.65 * prog / (ART_NOISE.size + 1)
      {noise_glyph(col, row, frame, prog - 1), Theme.blend(settled_fg, Theme.bg, t)}
    end

    # A cell's scramble glyph. A pure hash of (col, row, frame, band) the way
    # star_hash is of (x, y): the reveal repaints several times per frame on a
    # resize or an overlay redraw, and a stored/random pick would make the same
    # frame render differently each time.
    private def noise_glyph(col : Int32, row : Int32, frame : Int32, band : Int32) : Char
      h = (col.to_u32! &* 0x9E3779B1_u32) ^ (row.to_u32! &* 0x85EBCA77_u32) ^ (frame.to_u32! &* 0xC2B2AE3D_u32)
      h ^= h >> 15
      h &*= 0x27D4EB2F_u32
      set = ART_NOISE[band]
      set[((h ^ (h >> 13)) % set.size.to_u32)]
    end

    # 0..1 progress of a text fade that starts at frame `start` and spans TEXT_FADE.
    private def fade_t(start : Int32) : Float64
      ((@art_frame - start) / TEXT_FADE.to_f).clamp(0.0, 1.0)
    end

    # The wordmark + tagline under the art. With the art shown they stage in —
    # the wordmark fades up as the wave crests, the tagline one beat later — each
    # skipped while still fully transparent. At ART_ANIM_DONE both fades sit at
    # 1.0, i.e. the same static render as the no-art path, which skips the
    # entrance entirely (short/narrow terminals shouldn't wait on a flourish).
    private def render_hero_text(screen : Screen, top : Int32, w : Int32, h : Int32) : Nil
      unless ProjectPicker.art_shown?(w, h)
        Chrome.render_wordmark(screen, 0, top, center_w: w, bg: Theme.bg)
        centered(screen, top + 1, TAGLINE, Theme.muted, w)
        return
      end
      if (t = fade_t(WORDMARK_START)) > 0
        Chrome.render_wordmark(screen, 0, top, center_w: w, bg: Theme.bg,
          fg: Theme.blend(Theme.focus_gold, Theme.bg, t))
      end
      if (t = fade_t(TAGLINE_START)) > 0
        centered(screen, top + 1, TAGLINE, Theme.blend(Theme.muted, Theme.bg, t), w)
      end
    end

    # The glint: a GLINT_BAND-wide highlight band sweeping down the diagonal after
    # the reveal — the bright accent catching the gilded mark at its leading edge,
    # trailing back off to the base gold (`fg`). A no-op before the sweep starts and
    # after the band has left the art, so the frozen frame is pure gold.
    private def glint_tint(d : Int32, frame : Int32, fg : Color) : Color
      return fg if frame <= REVEAL_DONE
      dist = (frame - REVEAL_DONE) * GLINT_SPEED - d
      return fg if dist < 0 || dist >= GLINT_BAND
      Theme.blend(Theme.accent, fg, 1.0 - dist / GLINT_BAND.to_f)
    end

    private def ensure_results_visible(list_h : Int32) : Nil
      if @selected < 3
        @results_scroll = 0 # focus is on New/Temp/Search → show the list from the top
        return
      end
      # The list is offset by the three pinned action rows, so the WINDOW tracks `@selected - 3`
      # against `filtered_projects` — the same array render_list windows from `@results_scroll`.
      @results_scroll = Viewport.scroll_to_show(@selected - 3, @results_scroll, list_h,
        filtered_projects.size)
    end

    private def invalidate_running_cache : Nil
      @running_cache.clear
      @details = nil
    end

    # A project row: the label, then the meta cell flush right.
    private def draw_row(screen : Screen, box : Rect, y : Int32, proj : Project, fg : Color, bg : Color) : Nil
      probe = probe_running(proj)
      segs, mdw = ProjectPicker.row_layout(probe.held, probe.status, probe.agents, probe.idle, probe.size, box.w)
      name_w = {ProjectPicker.row_name_w(box.w, mdw), 1}.max
      label = ProjectPicker.fit_label(proj.name, @discriminators[proj.dir]?, name_w)
      screen.text(box.x + 3, y, label, fg, bg, width: name_w)
      x = box.right - mdw - 2
      segs.each do |(text, color)|
        x = screen.text(x, y, text, color, bg) + CELL_GAP
      end
    end

    # Columns between a row's meta cells.
    CELL_GAP = 2

    # The total width of `cells` laid out CELL_GAP apart.
    def self.cells_width(cells : Array({String, Color})) : Int32
      return 0 if cells.empty?
      cells.sum { |(text, _)| Screen.display_width(text) } + CELL_GAP * (cells.size - 1)
    end

    # The row's meta cell carries the size, right-aligned so it lines up down the list
    # (the idle phrase is padded for the same reason; a capture chip is not, and its row's size
    # sits where the chip puts it). The size is the first thing to go: below NAME_MIN columns
    # of name the row would stop saying which project it is.
    SIZE_W   =  6
    IDLE_W   =  8
    NAME_MIN = 12

    def self.row_meta(held : Bool, status : CaptureStatus::Status?, agents : Int32, idle : String,
                      size : String, card_w : Int32) : Array({String, Color})
      row_layout(held, status, agents, idle, size, card_w)[0]
    end

    # Reuse the measured width for the name budget and right alignment.
    def self.row_layout(held : Bool, status : CaptureStatus::Status?, agents : Int32, idle : String,
                        size : String, card_w : Int32) : {Array({String, Color}), Int32}
      cells = meta_segments(held, status, agents, held ? idle : idle.rjust(IDLE_W), size.rjust(SIZE_W))
      width = cells_width(cells)
      return {cells, width} if row_name_w(card_w, width) >= NAME_MIN
      # The compact row keeps the same chips. Drop the size and
      # undo padding only for the idle text it was aligned with.
      cells.delete_at(cells.size - 2)
      cells[-1] = {idle, Theme.muted} unless held
      {cells, cells_width(cells)}
    end

    # The name's columns beside `cells`: the card less its borders, gutter, right padding and
    # a one-column gap, so an ellipsized name never runs into the meta cell.
    def self.row_name_w(card_w : Int32, cells : Array({String, Color})) : Int32
      row_name_w(card_w, cells_width(cells))
    end

    def self.row_name_w(card_w : Int32, meta_width : Int32) : Int32
      card_w - 6 - meta_width
    end

    # A lone first tag is cut short (rather than shown as only `+N`) from this many columns.
    TAG_CUT_MIN = 8

    # As many WHOLE tags as fit in `room`, in stored order, then the rest as a muted `+N`.
    # Never half a tag, but for one case: when not even the first fits and TAG_CUT_MIN
    # columns are free, that one is ellipsized rather than leaving the row a bare count.
    def self.fit_tags(tags : Array(String), room : Int32) : Array({String, Color})
      kept = [] of {String, Color}
      return kept if tags.empty? || room <= 0
      shown, count = whole_tags(tags, room)
      hidden = tags.size - count
      if count == 0 && room >= TAG_CUT_MIN
        more = hidden > 1 ? " +#{hidden - 1}" : ""
        kept << {Screen.fit("##{tags[0]}", room - more.size), Theme.syn_header}
        kept << {more, Theme.muted} unless more.empty?
        return kept
      end
      kept << {shown, Theme.syn_header} if count > 0
      if hidden > 0
        # whole_tags already reserved the suffix beside any shown tags.
        more = count > 0 ? " +#{hidden}" : "+#{hidden}"
        kept << {more, Theme.muted} if more.size <= room
      end
      kept
    end

    # The longest leading run of `#tag`s that fits in `room` with the `+N` for the rest.
    private def self.whole_tags(tags : Array(String), room : Int32) : {String, Int32}
      columns = bytes = count = 0
      tags.each_with_index do |tag, i|
        # A keycap or combining mark can join '#'. Keep the following
        # space with this tag too, in case it ends in Unicode Prepend.
        label = Screen.printable_ascii?(tag) ? nil : "##{tag}"
        width = label ? Screen.display_width(label) : 1 + tag.bytesize
        rest = tags.size - i - 1
        suffix = rest > 0 ? 2 + rest.to_s.size : 0
        break if columns + width + suffix > room
        bytes += (i == 0 ? 1 : 2) + tag.bytesize
        count += 1
        break if rest == 0
        columns += label ? Screen.display_width("#{label} ") : width + 1
      end
      return {"", 0} if count == 0
      shown = String.build(bytes) do |io|
        io << '#'
        count.times do |i|
          io << " #" if i > 0
          io << tags[i]
        end
      end
      {shown, count}
    end

    # The row's meta cell, as an ordered list of coloured segments (#815). Split from the probe
    # so a spec pins the composition rule without a live filesystem. `agents == 0` yields a
    # SINGLE segment. When agents are present, an accent `mcp`/`mcp×N` segment leads, and the
    # capture chip (or idle time) keeps the right-edge anchor — so a row reads
    # `mcp  ● 127.0.0.1:8070` or `mcp  3m ago`. `row_meta` builds on it.
    def self.meta_segments(held : Bool, status : CaptureStatus::Status?, agents : Int32,
                           idle : String, size : String? = nil) : Array({String, Color})
      right = if held
                if status && status.listening
                  {"● #{BindAddress.display(status.host, status.port, terse: true)}", Theme.green}
                elsif status
                  {"● off · #{BindAddress.display(status.host, status.port, terse: true)}", Theme.yellow}
                else
                  {"● off", Theme.yellow}
                end
              else
                {idle, Theme.muted}
              end
      chip = agent_chip(agents)
      if size
        middle = {size, Theme.text}
        chip.empty? ? [middle, right] : [{chip, Theme.accent}, middle, right]
      else
        chip.empty? ? [right] : [{chip, Theme.accent}, right]
      end
    end

    # The picker's compact agent segment: "" / "mcp" / "mcp×N". Narrower than the top bar's
    # `mcp:<client>` because a picker row has no space for a name and the count is the useful
    # fact here.
    def self.agent_chip(agents : Int32) : String
      case
      when agents <= 0 then ""
      when agents == 1 then "mcp"
      else                  "mcp×#{agents}"
      end
    end

    private def probe_running(proj : Project) : RunningProbe
      now = Time.instant
      cached = @running_cache[proj.dir]?
      return cached if cached && now - cached.at < RUNNING_PROBE_TTL
      held, status, agents = fetch_running(proj)
      stats = proj.listing_stats(include_wal: true)
      modified = stats[:last_modified]
      idle = modified ? Fmt.ago_phrase(Time.utc - modified) : "new"
      @running_cache[proj.dir] = RunningProbe.new(now, held, status, agents, Fmt.size(stats[:db_size]), idle, modified)
    end

    private def fetch_running(proj : Project) : {Bool, CaptureStatus::Status?, Int32}
      # A project an MCP client is bound to has no capture lock, so the agents probe is a
      # SIBLING of the held branch, not nested under it — otherwise an mcp-only project would
      # read as idle. `AgentPresence.count` never raises (it returns 0 on any hiccup) and skips
      # the marker-body read the picker does not need — so it sits OUTSIDE the begin below, and
      # the capture-probe rescue reports the count it already has rather than discarding it.
      agents = AgentPresence.count(proj.db_path)
      begin
        held = CaptureLock.held?(proj.dir)
        return {false, nil, agents} unless held
        status = CaptureStatus.read_at(CaptureStatus.path(proj.dir))
        status ||= CaptureStatus.read_at(CaptureStatus.path(proj.dir)) # retry once after a concurrent write
        {true, status, agents}
      rescue IO::Error | File::Error
        {false, nil, agents}
      end
    end
  end
end
