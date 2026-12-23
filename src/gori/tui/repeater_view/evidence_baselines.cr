# What the captured request arrived with: the `$NAME` tokens an EVIDENCE tab sends as they are,
# derived from the seed bytes and re-derived when the token grammar flips.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # A REOPENED evidence tab's baselines, taken from the capture it was seeded off rather than
  # the restored row. `restore` can only seed them from the row, so after a project reopen a
  # `$ENV.X` the operator had typed into the capture read as the capture's own and
  # went out literally — while `gori run repeater send` and MCP `send_request{repeater_id}`
  # expanded it. The same per-name rule the tab applied before the reopen.
  def adopt_capture_baselines(detail : Store::FlowDetail) : Nil
    return unless @evidence
    wire = origin_form_text(detail)
    # Once a conversion has decoded an escaped `$` of the capture's, any name in this text may be it.
    wire += @editor.wire_text if Settings.env_prefix[0]?.try { |c| CapturedText.decoded?(@editor.wire_text, wire, c) }
    adopt_evidence_env_seed(wire)
  end

  # Called from every loader AFTER the editor is set, so the baseline describes the bytes gori
  # was handed rather than anything typed since.
  #
  # Record the SEED BYTES every `$NAME` baseline is derived from, and derive them now — the
  # env-var pass's names, the send seam's literal set, and the editor's painted one.
  #
  # The bytes rather than the name sets, because every derivation reads the token GRAMMAR and
  # the operator can flip it mid-session (Project tab `s`, Settings env card `s`): a set computed
  # under one grammar answers the wrong question under the other. Seeded namespaced and flipped
  # to bare, a captured GraphQL `$id` was in NEITHER set — `token_names(ns: Env)` had found no
  # namespaced token to name, so `vars_without({})` handed the send path the whole table and the
  # capture's `$id` was substituted. Flipped the other way, the literal set held the bare `id`
  # while the painter asks about `ENV.id`.
  #
  # Assigned unconditionally, including on a draft: a loader can turn a tab that WAS evidence
  # into one that isn't (load_blank after a ^R, a duplicate), and a stale baseline would keep
  # withholding substitution on a buffer that expands every token.
  private def adopt_evidence_env_seed(wire : String = @editor.wire_text) : Nil
    @evidence_env_seed = wire
    @evidence_env_rev = Env.highlight_rev
    @evidence_env_names = derive_evidence_env_names(wire)
    @evidence_send_literals = Env.literal_keys(wire)
    # The EDITOR is keyed by what it PAINTS — a qualified `ENV.id` under the namespaced grammar
    # and a bare `id` under the bare one — so it is handed the BYTES too and re-derives its own
    # set on the same signal (`TextArea#env_literal_source=`).
    @editor.env_literal_source = @evidence ? wire : nil
  end

  # BARE names in the ENV namespace: this set feeds `Env.vars_without`, which SUBTRACTS from a
  # table keyed by bare name (see `operator_env_vars`). Qualified keys would subtract nothing and
  # every captured `$id` would resolve again.
  private def derive_evidence_env_names(wire : String) : Set(String)
    Env.token_names(wire, ns: Env::Namespace::Env).to_set
  end

  # The baseline, re-derived from the seed bytes when the grammar moved under it. Read through
  # this and never off the ivar: the one consumer that mattered is on the SEND path
  # (`operator_env_vars`), where being one grammar behind means putting a project value into a
  # request nobody captured.
  protected def evidence_env_names : Set(String)
    refresh_evidence_baselines
    @evidence_env_names
  end

  # The capture's names as the SEND seam looks them up — `Repeater::PlanOptions#evidence_literals`,
  # which decides which `$BIND`/`$GEN` tokens in an evidence tab are the operator's.
  #
  # Empty on a draft, where every token is the operator's, and the caller passes it only for an
  # evidence tab (`RepeaterController#repeater_plan`) — a set is what turns the send pass back
  # on down there, so handing one over for a draft would say something true about the names and
  # nothing about provenance.
  #
  # `Env.literal_keys` and not `token_names`: this set is looked up by the QUALIFIED key under
  # the namespaced grammar and the bare one under bare, which is what `literal_keys` stores and
  # exactly what the editor is handed for painting (`TextArea#env_literal_source=`). One
  # derivation for both, so the tokens the pane greys out as literal are the ones the socket
  # gets literally.
  def evidence_send_literals : Set(String)
    refresh_evidence_baselines
    @evidence_send_literals
  end

  # Both baselines answer the grammar's question, so they move together when it flips.
  private def refresh_evidence_baselines : Nil
    rev = Env.highlight_rev
    return if @evidence_env_rev == rev
    @evidence_env_rev = rev
    @evidence_env_names = derive_evidence_env_names(@evidence_env_seed)
    @evidence_send_literals = Env.literal_keys(@evidence_env_seed)
  end
end
