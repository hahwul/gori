# The entity-links overlay (Issue/Note ⇄ flow / repeater / fuzz / mine session) —
# reopens Gori::Tui::Runner (see tui/runner.cr for the event loop, Host facade, overlays,
# and rendering). Every domain edge is injected at `open_links_overlay`, so the overlay
# itself stays free of Store lookups.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # --- entity links overlay ------------------------------------------------

  # Opened from an Issue/Note (space → l). Every domain edge is injected: opening a
  # link, removing one, and the add hand-off. The add round-trip rides the base's
  # nested-modal seam (Overlay#on_close) rather than any shell-side flag, so the three
  # @link_add_* ivars this used to need are gone.
  # `cursor` restores the selection when the card is rebuilt for a reason the user did
  # not ask for (a source with nothing to link); the ordinary pop-back after a
  # sub-picker leaves it at the top, which is what the pre-seam rebuild did.
  def open_links_overlay(owner_kind : Store::LinkOwnerKind, owner_id : Int64,
                         cursor : Int32? = nil) : Nil
    lo = LinksOverlay.new(owner_kind, owner_id)
    lo.reload(@session.store)
    lo.set_selected(cursor) if cursor
    opening = nil.as(Store::EntityLink?)
    # ↵/o: record what to open and let the shell drop the card. The navigation itself
    # must run AFTER that drop — navigate_link_ref sets its own @overlay for a flow (the
    # History DETAIL drill-in), which close_active_overlay would otherwise wipe. A ↵
    # with nothing selected reports false and leaves the card up, as it always did.
    lo.on_commit = -> {
      if res = lo.selected_link
        opening = res.link
        true
      else
        false
      end
    }
    lo.on_remove = -> { remove_selected_link(lo) }
    # Runs after the shell has dropped this card (see Overlay#on_close). At most one of
    # the three is armed: a source key sets pending_add, `f` sets pending_freeze, ↵/o sets
    # `opening`, esc none of them.
    lo.on_close = -> {
      if kind = lo.pending_add
        open_link_add_picker(lo, kind)
      elsif lo.pending_freeze?
        freeze_from_links_card(lo)
      elsif link = opening
        row = lo.selected # not `cursor`: a closure would write the parameter above
        navigate_link_ref(link.ref_kind, link.ref_id,
          reopen: -> { reopen_links_overlay(owner_kind, owner_id, row) })
      end
    }
    open_overlay(lo)
  end

  # The card again, once the flow opened from it is closed. Its issue or note can have been
  # deleted meanwhile, and a card over nothing would still take links.
  private def reopen_links_overlay(owner_kind : Store::LinkOwnerKind, owner_id : Int64, cursor : Int32) : Nil
    there = case owner_kind
            in .issue? then !@session.store.get_issue(owner_id).nil?
            in .note?  then notes_controller.view.show_note(owner_id)
            end
    return open_links_overlay(owner_kind, owner_id, cursor: cursor) if there
    @toast = "#{owner_kind.label} ##{owner_id} no longer exists"
  end

  # Put the chosen add sub-picker up in the links card's place. Whichever way it exits —
  # a pick, esc, or click-away — its own on_close pops back to a FRESH links card, which
  # is what the pre-seam close_flow_picker/close_subtab_picker pair did by rebuilding the
  # overlay. "Nothing to pick" (already toasted) pops straight back.
  private def open_link_add_picker(lo : LinksOverlay, kind : Char) : Nil
    owner_kind, owner_id = lo.owner_kind, lo.owner_id
    picker = build_link_add_picker(lo, kind)
    unless picker
      # Nothing to link (already toasted). The user never left the list, so put them
      # back on the row they were on rather than snapping to the top.
      open_links_overlay(owner_kind, owner_id, cursor: lo.selected)
      return
    end
    # Back on the row the pick was made from, like the "nothing to link" branch above.
    cursor = lo.selected
    picker.on_close = -> { open_links_overlay(owner_kind, owner_id, cursor: cursor) }
    open_overlay(picker)
  end

  # The add sub-picker for a source key, with its commit wired to attach the pick to
  # THIS overlay's owner — that closure is what used to be @link_add_owner /
  # @link_add_ref_kind on the Runner. nil means the source had nothing to offer.
  private def build_link_add_picker(lo : LinksOverlay, kind : Char) : PickerOverlay?
    case kind
    when 'f' then link_add_flow_picker(lo)
    when 'r' then link_add_subtab_picker(lo, "PICK REPEATER", repeater_controller,
      Store::LinkRefKind::Repeater, "no repeater sessions to link")
    when 'z' then link_add_subtab_picker(lo, "PICK FUZZ", fuzzer_controller,
      Store::LinkRefKind::Fuzz, "no fuzz sessions to link")
    when 'm' then link_add_subtab_picker(lo, "PICK MINER", miner_controller,
      Store::LinkRefKind::Miner, "no miner sessions to link")
    end
  end

  private def link_add_flow_picker(lo : LinksOverlay) : PickerOverlay
    fp = FlowPicker.for_store(@session.store, :link)
    fp.on_commit = -> {
      if row = fp.selected_row
        commit_link_to_owner(lo.owner_kind, lo.owner_id, Store::LinkRefKind::Flow, row.id)
        true
      else
        false
      end
    }
    fp
  end

  # One builder for the three session pickers (repeater / fuzz / miner): they differ
  # only by heading, the controller the rows come from, and link kind.
  private def link_add_subtab_picker(lo : LinksOverlay, title : String, ctrl : SessionPickerSource,
                                     ref_kind : Store::LinkRefKind, empty_toast : String) : PickerOverlay?
    rows = ctrl.subtab_search_rows
    if rows.empty?
      @toast = empty_toast
      return nil
    end
    ids = session_picker_ids(rows, ctrl)
    sp = SubtabPicker.new(title, rows, action: "link")
    sp.on_commit = -> {
      if rid = picked_session_id(sp, ids, ctrl)
        commit_link_to_owner(lo.owner_kind, lo.owner_id, ref_kind, rid)
      end
      true
    }
    sp
  end

  private alias SessionPickerSource = RepeaterController | FuzzerController | MinerController

  # A session picker's DB ids, snapshotted with its rows. The per-tick reconcile keeps running
  # under the card, so a peer's delete or move can reorder the sessions before ↵: resolving the
  # row's index THEN would link (or retest) a session the operator never saw.
  private def session_picker_ids(rows : Array(SubtabPicker::Row), ctrl : SessionPickerSource) : Hash(Int32, Int64?)
    rows.to_h { |r| {r.index, ctrl.db_id_at(r.index)} }
  end

  # The id the highlighted row named when the card opened — nil, with the toast said, when it
  # was never persisted or has been closed since.
  private def picked_session_id(sp : SubtabPicker, ids : Hash(Int32, Int64?), ctrl : SessionPickerSource) : Int64?
    return unless idx = sp.selected_index
    unless rid = ids[idx]?
      @toast = "session not persisted"
      return
    end
    return rid if ctrl.index_for_db_id(rid)
    @toast = "that session was closed — nothing picked"
    nil
  end

  private def remove_selected_link(lo : LinksOverlay) : Nil
    return unless link = lo.selected_entity_link
    # By what the row LINKS, as MCP `remove_link` and `gori run links rm` do, not by its row id:
    # `entity_links.id` is a rowid, so after a peer removed this link and added another, the
    # id on screen can name the other one.
    unless @session.store.remove_link(link.owner_kind, link.owner_id, link.ref_kind, link.ref_id)
      @toast = "link NOT removed (project busy) — it is unchanged"
      return
    end
    lo.reload(@session.store)
    refresh_link_owners(lo.owner_kind, lo.owner_id)
    @toast = "link removed"
  end

  private def refresh_link_owners(kind : Store::LinkOwnerKind, id : Int64) : Nil
    case kind
    when .issue?
      issues_controller.view.reload_detail_links(@session.store)
    when .note?
      refresh_note_link_preview(id)
    end
  end

  # ↵ on the link picker. The two create rows hand off — "+ New issue…" to the NEW ISSUE
  # form, "+ New note…" to a blank note — and a note row takes the link directly.
  # A create row arms on_close rather than opening the next modal here, because that
  # modal claims @overlay and the shell's close would tear it straight back down;
  # on_close runs after the drop, so the hand-off is the last write (see Overlay).
  #
  # An ISSUE row rides on_close for the same reason (#1038): ↵ there freezes the refs that
  # have an exchange, and a gate raises a confirm. The picker's own on_close (put the History
  # drill-in back) is folded into that hand-off as `back`, so the operator still lands where
  # they linked from. A note takes the pointer alone — a note owns no evidence.
  private def link_picked(lp : LinkPicker, refs : Array({Store::LinkRefKind, Int64}),
                          snaps : Array(LinkSnapshot)) : Bool
    back = lp.on_close || -> { }
    if kind = lp.selected_create
      # The filter doubles as the new issue's title: type it, ↵, and the form is filled.
      typed = lp.query.strip
      lp.on_close = if kind.issue?
                      -> { open_issue_form_freezing(refs, snaps, typed) }
                    else
                      -> { create_note_and_link(refs) }
                    end
      return true
    end
    if row = lp.selected_row
      # The toast names WHICH owner took the link, built from the owner's IDENTITY rather
      # than the row's display label — `3:` there is a sub-tab position, not an id.
      case row.kind
      in .issue?
        issue_id, owner = row.id, "issue ##{row.id}: #{link_title_snip(row.name)}"
        lp.on_close = -> { link_and_freeze(issue_id, owner, snaps, back) }
      in .note?
        # commit_links_to_owner already reported the counts for a batch; the single case
        # names the note.
        if commit_links_to_owner(row.kind, row.id, refs) && refs.size == 1
          @toast = "linked to note #{link_title_snip(row.name)}"
        end
      end
    end
    true
  end

  # Link… on a Fuzzer result: the row's exchange, and the session it came from. The flow is
  # written when something takes it, so leaving the card or the form writes nothing.
  private def link_fuzz_result(session : {Store::LinkRefKind, Int64}, result : FuzzExchange) : Nil
    lp = LinkPicker.new(link_picker_rows, freezable: true, subject: "RESULT ##{result.index}",
      linked: @session.store.ref_linked?(*session))
    lp.on_commit = -> { fuzz_result_picked(lp, session, result) }
    open_overlay(lp)
  end

  private def fuzz_result_picked(lp : LinkPicker, session : {Store::LinkRefKind, Int64},
                                 result : FuzzExchange) : Bool
    if lp.selected_create.try(&.issue?)
      typed = lp.query.strip
      lp.on_close = -> { open_issue_form_for_result(session, result, typed) }
      return true
    end
    row = lp.selected_row
    return true unless row || lp.selected_create
    flow = result.record(@session.store)
    # An owner that exists takes the session here, so the one toast is about the result.
    unless flow && (row.nil? || @session.store.ensure_link(row.kind, row.id, *session))
      @toast = "could not link the result (store busy): ↵ to retry"
      return false
    end
    refs = [{Store::LinkRefKind::Flow, flow}]
    refs << session unless row
    link_picked(lp, refs, evidence_snapshots(refs))
  end

  private def open_issue_form_for_result(session : {Store::LinkRefKind, Int64}, result : FuzzExchange,
                                         typed : String) : Nil
    with_freeze_gates([result.snapshot], "a new issue") do |copies|
      form = IssueForm.new(typed.presence || result.title, result.host, link_ref: session, notes: result.notes)
      form.on_evidence = -> do
        ids = [result.record(@session.store)].compact
        unless copies.empty?
          form.snapshots.concat(evidence_snapshots(ids.map { |id| {Store::LinkRefKind::Flow, id} }).compact_map(&.snapshot))
        end
        ids
      end
      open_issue_form(form)
    end
  end

  # Transition from the link picker into the NEW ISSUE form. Ownership of the ref moves
  # INTO the form (C3's `link_ref:`), so dropping the form — esc, click-away — drops the
  # pending link with it; nothing is parked on the Runner. `typed` is whatever was in the
  # filter box, and it WINS over the flow-derived title: the operator naming the issue is
  # more specific than "GET /path".
  #
  # `snapshots` (#1038) are the copies taken before the form opened — by the link picker, or
  # by History's Add issue; the form writes them once the issue exists.
  private def open_issue_form_for_link(refs : Array({Store::LinkRefKind, Int64}), typed : String = "",
                                       snapshots : Array(Evidence::Snapshot) = [] of Evidence::Snapshot) : Nil
    ref = refs.first
    # The form's own fields describe ONE flow (title/host/evidence); the rest of a marked
    # set rides along as extra_flow_ids and is linked after the insert (#442).
    extra = refs[1..].select { |kind, _| kind.flow? }.map { |_, id| id }
    if ref[0].flow?
      if row = @session.store.flow_row(ref[1])
        title = typed.empty? ? "#{row.method} #{row.target}" : typed
        open_issue_form(IssueForm.new(title, row.host, ref[1],
          link_ref: ref, extra_flow_ids: extra, snapshots: snapshots))
        return
      end
    end
    open_issue_form(IssueForm.new(typed, link_ref: ref, extra_flow_ids: extra, snapshots: snapshots))
  end

  # Blank note + link the workbench ref(s), then ask open vs stay. Reached from the link
  # picker's "+ New note…" row, on the same on_close hand-off as the issue form —
  # create_note_and_link ends on the open-vs-stay confirm, which claims @overlay.
  private def create_note_and_link(refs : Array({Store::LinkRefKind, Int64})) : Nil
    note_id = notes_controller.create_blank_note_id
    commit_links_to_owner(Store::LinkOwnerKind::Note, note_id, refs)
    # commit_links_to_owner set an ACCURATE batch summary — a mark whose flow is gone was
    # dropped, not attached. Prefix it rather than overwriting it: a flat "linked N flows"
    # here claimed the whole marked set even when two of them no longer resolved.
    @toast = refs.size == 1 ? "note created and linked" : "note created · #{@toast}"
    offer_open_created(:note, note_id)
  end

  # After create-and-link a NOTE from a workbench picker: offer to jump to it, or stay on the
  # caller tab. Default selection is stay (cancel) so a reflexive ↵ doesn't yank focus away
  # mid-recon.
  #
  # The ISSUE half of this is gone (#F19). An issue filed by hand is read next in ~every case,
  # so that path stopped asking: `Runner#open_filed_issue` opens the new issue's detail and the
  # toast names the way back. A note is different in kind — it is a place to WRITE, filed
  # mid-recon and returned to later — so the question is still a real one here.
  private def offer_open_created(kind : Symbol, id : Int64) : Nil
    # Drop whatever raised this BEFORE the confirm goes up, so the card's `parent` is not a
    # modal that would be restored under "stay".
    leave_overlay
    # The card carries the standing toast as its first line, because the status row no longer
    # can: while a confirm is up that row holds the card's KEYS (see `Runner#status_line`).
    news = @toast
    case kind
    when :note
      confirm("NOTE CREATED",
        "#{news || "note created and linked."}\nOpen it now, or stay here?",
        confirm_label: "open", cancel_label: "stay", danger: false) do
        navigate_to_created_note(id)
      end
    else
      @overlay = OverlayKind::None
    end
  end

  private def navigate_to_created_note(id : Int64) : Nil
    @active_tab = :notes
    @focus = :body
    @overlay = OverlayKind::None
    if notes_controller.view.switch_note_by_id(id)
      notes_controller.refresh_link_preview
      @toast = "opened note"
    else
      @toast = "note created"
    end
  end

  private def commit_link_to_owner(owner_kind : Store::LinkOwnerKind, owner_id : Int64,
                                   ref_kind : Store::LinkRefKind, ref_id : Int64) : Bool
    if @session.store.add_link(owner_kind, owner_id, ref_kind, ref_id)
      @toast = "linked"
      refresh_link_owners(owner_kind, owner_id)
      true
    else
      # nil is also a write that did not commit — only an existing row is "already linked".
      @toast = @session.store.link_id(owner_kind, owner_id, ref_kind, ref_id) ? "already linked" : "link NOT added (project busy)"
      false
    end
  end

  # Batch form (#442): attach N refs to ONE owner, after the issue/note was picked once.
  # A single ref delegates to commit_link_to_owner so that path stays byte-identical to before;
  # N goes through Store#add_links — ONE transaction for the whole set, because add_link blocks
  # the calling fiber on a write-batch reply and this runs on the render loop. Then it reports
  # once: one toast, one refresh_link_owners. A ref whose flow is gone (a stale mark) is dropped
  # before the write rather than filing an orphan link row, and counted in the summary.
  # Returns true when at least one link was created.
  private def commit_links_to_owner(owner_kind : Store::LinkOwnerKind, owner_id : Int64,
                                    refs : Array({Store::LinkRefKind, Int64})) : Bool
    return false if refs.empty?
    return commit_link_to_owner(owner_kind, owner_id, refs.first[0], refs.first[1]) if refs.size == 1
    live = refs.select { |kind, rid| !kind.flow? || !@session.store.flow_row(rid).nil? }
    gone = refs.size - live.size
    unless linked = @session.store.add_links(owner_kind, owner_id, live)
      @toast = "links NOT added (project busy)"
      return false
    end
    refresh_link_owners(owner_kind, owner_id)
    parts = ["linked #{linked}"]
    parts << "#{live.size - linked} already linked" if live.size > linked
    parts << "#{gone} no longer available" if gone > 0
    @toast = parts.join(" · ")
    linked > 0
  end

  # `reopen` puts back the card a flow was opened from, when its detail is left.
  def navigate_link_ref(ref_kind : Store::LinkRefKind, ref_id : Int64, reopen : Proc(Nil)? = nil) : Nil
    case ref_kind
    when .flow?
      @toast = "flow no longer captured" unless show_flow_detail(ref_id, reopen)
    when .repeater?
      if idx = repeater_controller.index_for_db_id(ref_id)
        @active_tab = :repeater
        repeater_controller.jump_subtab(idx)
        @focus = :body
      else
        @toast = "repeater session gone"
      end
    when .fuzz?
      if idx = fuzzer_controller.index_for_db_id(ref_id)
        @active_tab = :fuzzer
        fuzzer_controller.jump_subtab(idx)
        @focus = :body
      else
        @toast = "fuzz session gone"
      end
    when .miner?
      if idx = miner_controller.index_for_db_id(ref_id)
        @active_tab = :miner
        miner_controller.jump_subtab(idx)
        @focus = :body
      else
        @toast = "miner session gone"
      end
    end
  end

  private def refresh_note_link_preview(note_id : Int64) : Nil
    notes_controller.view.set_link_preview(note_link_preview_line(note_id), note_id)
  end

  private def note_link_preview_line(note_id : Int64) : String
    links = @session.store.list_links(Store::LinkOwnerKind::Note, note_id)
    return "" if links.empty?
    first = links.first
    line = Links.resolve(@session.store, first).line
    links.size > 1 ? "#{line} (+#{links.size - 1})" : line
  end

  # Every attachable owner on one list: issues first (the usual destination for evidence),
  # then the open notes. `detail` is scan context AND filter fodder — an issue's host and
  # status, a note's first line — so `issue pending h.test` narrows without leaving the card.
  private def link_picker_rows : Array(LinkPicker::Row)
    rows = @session.store.issue_rows.map do |f|
      # Joined from the parts that are actually there: an issue filed from a Repeater/Fuzz
      # session carries no host, and "#{nil} · open" renders as a dangling "· open".
      detail = [f.host, f.status.label].compact.reject(&.empty?).join(" · ")
      LinkPicker::Row.new(Store::LinkOwnerKind::Issue, f.id,
        "##{f.id} [#{f.severity.label}] #{f.title}", f.title, detail)
    end
    doc = Notes.load(@session.store)
    doc.notes.each_with_index do |entry, i|
      # "untitled", not "note N": `name` is what the toast says after the kind word, and
      # that fallback rendered as "linked to note note 1".
      # The line AFTER the title's, not "line two" — `Notes.title` may take a LATER line
      # (a first line that is a bare "#" heads nothing), and re-deriving "line one is the
      # title" here printed every such note's name twice, in both columns. `title_and_detail`
      # answers both from the one scan that knows which line it used.
      raw_title, detail = Notes.title_and_detail(entry.text)
      name = raw_title || "untitled" # not "note N": the toast reads "linked to note <name>"
      rows << LinkPicker::Row.new(Store::LinkOwnerKind::Note, entry.id, "#{i + 1}:#{name}",
        name, detail)
    end
    rows
  end
end
