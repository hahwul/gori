require "../spec_helper"

# A minimal `Gori::Tui::Host` for specs that need to drive a CONTROLLER rather than a view.
#
# Shared because the distinction matters and has already cost a bug: a controller's wiring —
# which key reaches which reload, which sub-tab transition refreshes what — is invisible to a
# spec that calls the view's methods directly. Two live defects in the Activity pane (a filter
# release that never re-queried, and a sub-tab entry that never refreshed) shipped green under
# view-level specs for exactly that reason.
#
# Records `status` so a spec can assert on the toast a controller path produced.
class FakeHost
  include Gori::Tui::Host

  getter statuses = [] of String

  def initialize(@session : Gori::Session, @active_tab : Symbol = :project)
    @jobs = Gori::Tui::Jobs.new
    @notifications = Gori::Tui::Notifications.new
  end

  def session : Gori::Session
    @session
  end

  def jobs : Gori::Tui::Jobs
    @jobs
  end

  def notifications : Gori::Tui::Notifications
    @notifications
  end

  def status(message : String) : Nil
    @statuses << message
  end

  def request_overlay(kind : Symbol) : Nil
  end

  getter mine_reconfigures = 0

  def reconfigure_mine : Nil
    @mine_reconfigures += 1
  end

  getter focus_requests = [] of Symbol

  def request_focus(pane : Symbol) : Nil
    @focus_requests << pane
  end

  getter focus_body_calls = 0

  def focus_body : Nil
    @focus_body_calls += 1
  end

  def resolve_subtab_focus : Nil
  end

  def switch_tab(tab : Symbol) : Nil
  end

  def goto_tab(tab : Symbol) : Nil
  end

  def open_palette : Nil
  end

  # Recorded, not ignored: each `/` bar routes `?` to its OWN reference page, and the
  # surface symbol is the whole of that wiring — hand `:issues` the Probe tables and every
  # other assertion still passes.
  getter help_query_surfaces = [] of Symbol

  def open_help_query(surface : Symbol) : Nil
    @help_query_surfaces << surface
  end

  getter sitemap_opens = 0

  def sitemap_open_flow : Nil
    @sitemap_opens += 1
  end

  # The three cross-tab ↵ bodies a row's double-click reaches through the Host (see
  # `Host#activity_open`) — counted, like `sitemap_open_flow`, so a spec can tell the gesture
  # reached the seam without a Runner.
  getter activity_opens = 0
  getter discover_opens = 0
  getter diff_comparer_sends = 0

  def activity_open : Nil
    @activity_opens += 1
  end

  def discover_open_flow : Nil
    @discover_opens += 1
  end

  def diff_to_comparer : Nil
    @diff_comparer_sends += 1
  end

  # The Issues detail's RELATED row ↵ — same shape, same reason: a double-click on a link row
  # has to be shown reaching the seam, and the navigation itself is the Runner's.
  getter issue_link_opens = 0

  def issue_open_link : Nil
    @issue_link_opens += 1
  end

  def open_space_menu : Nil
  end

  # The list the wordlist card answers with; nil is a card left open.
  property wordlist : String? = nil
  getter wordlist_opens = 0

  def open_wordlist(title : String, blurb : String, &pick : String -> Nil) : Nil
    @wordlist_opens += 1
    wordlist.try { |list| pick.call(list) }
  end

  def open_fuzz_set_editor(edit_index : Int32?) : Nil
  end

  def open_fuzz_advanced_editor : Nil
  end

  def open_fuzz_together_prompt : Nil
  end

  def open_authorize_identities : Nil
  end

  def reconfigure_sequence : Nil
  end

  # The rule EDITORS a row's ↵ / double-click asks the shell to raise — recorded, so a spec can
  # tell the gesture reached the request without a Runner to build the form.
  getter scope_rule_edits = [] of Int64?
  getter custom_rule_edits = [] of Gori::Probe::CustomRule?

  def open_scope_rule_editor(edit_id : Int64?, kind : String, match_type : String, pattern : String) : Nil
    @scope_rule_edits << edit_id
  end

  def open_custom_rule_editor(rule : Gori::Probe::CustomRule?) : Nil
    @custom_rule_edits << rule
  end

  def open_rewriter_preset_picker : Nil
  end

  def open_rewriter_rule_editor(rule : Gori::Store::MatchRule?) : Nil
  end

  def open_colormarker_rule_editor(rule : Gori::Store::ColorRule?) : Nil
  end

  def open_colormarker_color_editor(color : Gori::Settings::ColormarkerColor?) : Nil
  end

  def open_extract_rule_editor(rule : Gori::Store::ExtractRule?) : Nil
  end

  def open_chain_save : Nil
  end

  def open_chain_load : Nil
  end

  def open_oast_provider_editor(provider : Gori::Oast::ProviderConfig?) : Nil
  end

  # Recorded BEFORE the action runs, so a spec can ask whether a destructive path went through
  # a prompt at all and what that prompt SAID — the two halves of a wipe's contract that a
  # "did the rows go" assertion cannot see. `action.call` keeps every existing caller's
  # behaviour: the dialog is not what those examples are about.
  getter confirms = [] of {String, String}
  # Runs while the dialog is "up", before the action: a data_version tick under the modal.
  property under_modal : Proc(Nil)? = nil
  # False leaves the dialog unanswered.
  property? accept_confirms : Bool = true

  def confirm(title : String, message : String, *, confirm_label : String, danger : Bool,
              return_to : Symbol = :none, &action : -> Nil) : Nil
    @confirms << {title, message}
    @under_modal.try(&.call)
    action.call if accept_confirms?
  end

  # The Repeater's send card, answered with `send_mode` (nil leaves it open), and the timing
  # prompt, answered with `timing_pairs`.
  getter send_cards = [] of Gori::Tui::RepeaterSendCard
  property send_mode : Gori::Tui::RepeaterSendCard::Mode? = nil
  property timing_pairs : Int32? = nil
  getter timing_subjects = [] of String

  def open_repeater_send(card : Gori::Tui::RepeaterSendCard, &action : Gori::Tui::RepeaterSendCard::Mode -> Nil) : Nil
    @send_cards << card
    @send_mode.try { |mode| action.call(mode) }
  end

  def prompt_timing_pairs(subject : String, &action : Int32 -> Nil) : Nil
    @timing_subjects << subject
    @timing_pairs.try { |n| action.call(n) }
  end

  # The three-button card: recorded beside `confirms` (so a wording assertion reads one list)
  # with its alt label, answered by `alt_answer` — false accepts the confirm button, true the
  # alt one, nil declines (the action never runs, as on esc).
  getter alt_confirms = [] of {String, String, String, String?}
  property alt_answer : Bool? = false

  def confirm_or_alt(title : String, message : String, *, confirm_label : String,
                     alt_label : String?, danger : Bool, return_to : Symbol = :none,
                     &action : Bool -> Nil) : Nil
    @confirms << {title, message}
    @alt_confirms << {title, message, confirm_label, alt_label}
    answer = @alt_answer
    action.call(answer) unless answer.nil?
  end

  def overlay : Symbol
    :none
  end

  property active_tab : Symbol = :project

  def focus : Symbol
    :body
  end

  def reveal? : Bool
    false
  end

  def toggle_reveal : Nil
  end

  def pretty? : Bool
    false
  end

  def toggle_pretty : Nil
  end

  def toggle_scope_lens : Nil
  end

  def toggle_sandbox : Nil
  end

  def apply_project_network(bind_host : String, bind_port : Int32, upstream : String,
                            connect_secs : Int32, io_secs : Int32, capture_mib : Int32) : {String, Bool}
    {"", true}
  end

  def apply_project_protos(spec : String) : {String, Bool}
    {"", true}
  end
end
