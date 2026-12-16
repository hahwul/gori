# Notes scratchpad — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  def notes_links : Nil
    notes_controller.save_notes
    id = notes_controller.view.current_note_id
    refresh_note_link_preview(id)
    open_links_overlay(Store::LinkOwnerKind::Note, id)
  end

  # --- notes scratchpad (sub-tab actions). The body's text editing stays inline
  # in NotesController; these power the space menu reachable from the sub-tab strip. ---
  forward notes_new : Nil, to: notes_controller
  forward reopen_note : Nil, to: notes_controller

  def notes_close : Nil
    notes_controller.notes_close
    resolve_subtab_focus
  end

  def notes_duplicate_subtab : Nil
    notes_controller.notes_duplicate
  end

  forward notes_read_mode? : Bool,
    notes_clear : Nil,
    to: notes_controller

  # Write the current note to a .md file (space menu → "Export note…").
  #
  # The emptiness check happens BEFORE the popup: asking for a path and then refusing to
  # write is worse than not asking at all (issues_export's "no issues to export" is the same
  # call). No focus_pane(:body) either — unlike notes_goto/notes_find, this doesn't target
  # the body's cursor.
  def notes_export : Nil
    view = notes_controller.view
    text = view.current_text
    if text.strip.empty?
      @toast = "note is empty — nothing to export"
      return
    end
    # A peer can delete the selected note while the destination dialog is open.
    base = Notes.export_basename(text, view.current_index)
    open_export(:note, File.join(Dir.current, base)) { |dest| notes_controller.notes_export_to(dest, text) }
  end

  def notes_edit : Nil
    focus_pane(:body)
    run_external_editor(notes_controller.view.current_text, :notes) { |t| notes_controller.view.replace_current(t) }
  end

  def notes_goto : Nil
    focus_pane(:body)
    open_goto(:notes)
  end

  def notes_find : Nil
    focus_pane(:body)
    open_search(:notes)
  end
end
