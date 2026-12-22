# JWT workbench — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # --- jwt workbench (sub-tab + lens actions). The body's text editing + focus nav
  # stay inline in JwtController; these power the space menu + palette. ---
  def jwt_new : Nil
    jwt_controller.new_session
  end

  def jwt_close : Nil
    jwt_controller.close_session
    resolve_subtab_focus # don't strand on a now-hidden strip
  end

  def jwt_rename_subtab : Nil
    open_rename(current_subtab_index)
  end

  def jwt_duplicate_subtab : Nil
    jwt_controller.duplicate_session
  end

  def jwt_clear : Nil
    jwt_controller.clear_all
  end

  def jwt_toggle_mode : Nil
    jwt_controller.toggle_mode
  end

  def jwt_cycle_alg : Nil
    jwt_controller.cycle_alg
  end

  def jwt_load_decoded : Nil
    jwt_controller.load_decoded
  end

  def jwt_copy : Nil
    jwt_controller.copy_pane
  end

  def jwt_copy_token : Nil
    jwt_controller.copy_output
  end

  forward jwt_copy_attack : Nil, to: jwt_controller

  def jwt_read_mode? : Bool
    jwt_controller.read_mode?
  end

  # Host: the wordlist the JWT KEY card asks for.
  def open_wordlist(title : String, blurb : String, &pick : String -> Nil) : Nil
    ov = WordlistOverlay.new(title, blurb)
    ov.on_commit = -> {
      pick.call(ov.path)
      true
    }
    open_overlay(ov)
  end
end
