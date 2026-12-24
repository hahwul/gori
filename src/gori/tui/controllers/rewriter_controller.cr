require "../tab_controller"
require "../rewriter_view"
require "../text_area"
require "../read_pane"
require "../../store"
require "../../rules"
require "../../proxy/upstream"
require "../viewport"
require "../row_filter"
require "../../plural"

module Gori::Tui
  # The Rewriter tab: manage the project's Match & Replace rules (the shared Rules engine
  # the proxy reads live). A global list on top + a Caido-style live preview pair below
  # (editable sample HTTP | transformed by enabled rules). Add/edit opens the
  # RewriterRuleOverlay (modal, wired in the runner like the Probe custom-rule editor).
  class RewriterController < TabController
    # Default sample so a new project can demo head/body/header rules without pasting.
    DEFAULT_SAMPLE = "GET /index.html HTTP/1.1\r\nHost: example.com\r\nUser-Agent: gori\r\nCookie: session=REPLACE_ME\r\n\r\nhello world\r\n"

    # Extract rows have a single id. Binding rows also have a slot, which
    # can be nil for the global table. Neither key retains the value.
    private alias SubKey = Int64 | {Int64, String?}

    def initialize(host : Host)
      super(host)
      @view = RewriterView.new
      @sel = 0
      @scroll = 0
      # `rules` writes a value, `extract` reads one, `bindings` says whether the read worked.
      # One workflow, one body, three sub-tabs — see RewriterView::SUBS.
      @sub = :rules
      @sub_sel = 0
      @sub_scroll = 0
      # The rows under the two cursors, as `reanchor_selection` restores them: what the last
      # frame drew (for `on_enter`, after ticks this tab did not see) and what
      # `before_external_change` noted (for the tick itself).
      @drawn_rule = nil.as({Store::RuleScope, Int64}?)
      @drawn_sub = nil.as(SubKey?)
      @tick_anchor = nil.as({ {Store::RuleScope, Int64}?, SubKey? }?)
      @focus = :list # :list | :preview_in | :preview_out
      # The sample is per PROJECT (the rules it previews already are): an operator pastes a
      # real captured request in here, so it must not follow them into the next project.
      # Absent from the store = never edited here → the demo default.
      sample = @host.session.store.setting(Store::REWRITER_SAMPLE_KEY) || DEFAULT_SAMPLE
      @preview_input = TextArea.new(sample)
      @saved_sample = @preview_input.text # what the store holds, in the form `commit` compares
      # The transformed sample: caret, selection, both scroll axes and its whole draw. No gutter
      # — these rows are a rewritten MESSAGE, and the sample's own line numbers would only
      # invite the reader to map them onto the input pane, which a head/body rewrite can shift.
      # Soft wrap, matching the PREVIEW INPUT editor above it: the two panes show the same
      # message before and after a rule, so they have to agree about what a row is.
      @out = ReadPane.new(wrap: true)
      @last_body = Rect.new(0, 0, 0, 0) # last content rect — click/wheel geometry
      # The host the last transform scoped rules on — see `preview_host`.
      @preview_host = ""
      # What the OUTPUT pane was last computed from — see `sync_preview_out`.
      @out_key = nil.as({Int32, Store::RuleTarget, UInt32, UInt32, UInt64}?)
      @filter = RowFilter.new # the RULES list's `/` bar
      @view.on_scroll = ->(pos : Scrollbars::Position) do
        @focus = :list
        if @sub == :rules
          @sel, @scroll = pos.row, pos.top
        else
          @sub_sel, @sub_scroll = pos.row, pos.top
        end
        nil
      end
    end

    def tab : Symbol
      :rewriter
    end

    def command_scope : Verb::Scope
      Verb::Scope::Rewriter
    end

    # The focus area the space menu shows alongside COMMON. `:preview` while either preview pane
    # holds focus, `:rules` otherwise — so the rule actions are offered where a rule is selected
    # and the read actions where there is text to select, and neither view repeats a letter.
    def command_section : Symbol
      @sub == :rules && (@focus == :preview_in || @focus == :preview_out) ? :preview : :rules
    end

    def body_badge : Symbol
      @focus == :preview_in ? :editor : :body
    end

    private def rules_engine : Rules
      @host.session.rules
    end

    private def bindings : Bindings
      @host.session.bindings
    end

    # The FILTERED list — what the RULES card shows and what `@sel` indexes. `rules_engine.rules`
    # stays the source of truth for everything that writes, and every mutation below acts on the
    # selected rule's ID, so a narrowing cannot send one to the wrong row. Reordering is the
    # exception and `rewriter_move` refuses it while a query is held.
    private def rule_list(source : Array(Store::MatchRule) = rules_engine.rules) : Array(Store::MatchRule)
      query = @filter.query
      return source if query.empty?
      source.select { |r| @filter.matches?(rule_haystack(r), query) }
    end

    # What a row shows: the name, both halves of the rewrite, where it applies and its scope.
    private def rule_haystack(rule : Store::MatchRule) : String
      "#{rule.name} #{rule.pattern} #{rule.replacement} #{rule.host} #{rule.target} #{rule.part} #{rule.global? ? "global" : "project"}"
    end

    # --- the RULES list's `/` filter -------------------------------------------------------
    def list_filter_editing? : Bool
      @sub == :rules && @focus == :list && @filter.editing?
    end

    def handle_list_filter_key(ev : Termisu::Event::Key) : Bool
      source = rules_engine.rules
      prev = rule_list(source)[@sel]?.try { |r| {r.scope, r.id} }
      @filter.handle_key(ev)
      reanchor_rule(rule_list(source), prev)
      true
    end

    def rewriter_filter : Nil
      return @host.status("no rules to filter — a adds one") if !@filter.active? && rules_engine.rules.empty?
      @sub = :rules
      @focus = :list
      @filter.start
    end

    # The `/` bar takes the RULES card's top row while it is shown. ONE definition, read by
    # render and by every hit-test, so a click can never resolve to a row the bar is on.
    private def filter_row?(inner : Rect) : Bool
      @sub == :rules && @filter.shown? && inner.h > 1
    end

    private def rules_list_rect(inner : Rect) : Rect
      return inner unless filter_row?(inner)
      Rect.new(inner.x, inner.y + 1, inner.w, inner.h - 1)
    end

    private def extract_list : Array(Store::ExtractRule)
      bindings.rules
    end

    private def binding_rows : Array(Bindings::Row)
      bindings.rows
    end

    private def sub_count : Int32
      @sub == :extract ? extract_list.size : binding_rows.size
    end

    # Pull external (MCP / other-instance) rule edits when the tab becomes active.
    def on_enter : Nil
      rules_engine.reload
      bindings.reload
      reanchor_selection(@drawn_rule, @drawn_sub)
    end

    # The `data_version` tick, which since the live-reload work fires while this tab is on
    # screen rather than only on entry. Re-anchored by ID, not left on the index, for the reason
    # `IssuesView#apply_filter` gives for doing the same: a reload under live capture must not
    # jump the highlight to a different row. Here it is sharper than a cosmetic jump — the next
    # key the operator presses acts on `selected_rule`, so a peer's `delete_rule` landing one
    # row above the cursor would silently re-aim a toggle or a delete at the rule that slid up
    # into it.
    #
    # All three lists, because all three are reloaded here and all three drive an action:
    # the rules list (`@sel`) and, on the sub-tabs, the extract rules and the binding rows
    # (`@sub_sel` — which one it indexes depends on `@sub`, so the anchor is read and restored
    # through the same switch the renderer uses).
    #
    # Falls back to CLAMPING when the anchored row is gone — the peer deleted the very rule the
    # cursor was on — which is the one case where staying at the same index is the best answer
    # available: it leaves the operator where they were in the list rather than at the top.
    #
    # `Runner#apply_external_change` reloads the shared `Rules` / `Bindings` BEFORE calling this,
    # so the anchor is the one `before_external_change` took off the lists the cursor was moved
    # over — read here, it named whichever rule had already slid into the old slot. (Scope too:
    # a global and a project rule can share an id.)
    def before_external_change : Nil
      @tick_anchor = {selected_rule_key, sub_selection_key}
    end

    def on_external_change : Nil
      rule_key, sub_key = @tick_anchor || {selected_rule_key, sub_selection_key}
      @tick_anchor = nil
      rules_engine.reload
      bindings.reload
      reanchor_selection(rule_key, sub_key)
    end

    private def selected_rule_key : {Store::RuleScope, Int64}?
      rule_list[@sel]?.try { |r| {r.scope, r.id} }
    end

    private def reanchor_rule(list : Array(Store::MatchRule), key : {Store::RuleScope, Int64}?) : Nil
      @sel = key.try { |k| list.index { |r| {r.scope, r.id} == k } } ||
             @sel.clamp(0, {list.size - 1, 0}.max)
    end

    private def reanchor_selection(rule_key : {Store::RuleScope, Int64}?, sub_key : SubKey?) : Nil
      reanchor_rule(rule_list, rule_key)
      case @sub
      when :extract  then reanchor_sub(extract_list, sub_key)
      when :bindings then reanchor_sub(binding_rows, sub_key)
      end
    end

    private def sub_key(row : Store::ExtractRule) : SubKey
      row.id
    end

    private def sub_key(row : Bindings::Row) : SubKey
      {row.rule_id, row.slot}
    end

    private def sub_selection_key : SubKey?
      case @sub
      when :extract  then extract_list[@sub_sel]?.try { |r| sub_key(r) }
      when :bindings then binding_rows[@sub_sel]?.try { |r| sub_key(r) }
      end
    end

    private def reanchor_sub(rows, key : SubKey?) : Nil
      @sub_sel = key.try { |k| rows.index { |r| sub_key(r) == k } } ||
                 @sub_sel.clamp(0, {rows.size - 1, 0}.max)
    end

    # Flush an edited preview sample to the project store on leave/quit. Compared against the
    # last value known to be stored rather than tracked with a dirty flag: every edit path
    # funnels through this one TextArea, so the comparison cannot miss a site — and an
    # untouched sample never writes a row. A failed write leaves @saved_sample alone, so the
    # next leave retries.
    def commit : Bool
      text = @preview_input.text
      return true if text == @saved_sample
      return false unless @host.session.store.set_setting(Store::REWRITER_SAMPLE_KEY, text)
      @saved_sample = text
      true
    end

    def selected_rule : Store::MatchRule?
      rule_list[@sel]?
    end

    # Whether the RULES sub-tab is the one on screen. One workflow, three sub-tabs, and only
    # this one renders `rule_list` — so `selected_rule` alone is not "a rule the operator can
    # see", which is what the Rewriter verbs' `available:` predicates have to mean.
    def rules_sub? : Bool
      @sub == :rules
    end

    # …and the FOCUS half of the same question. `rules_sub?` says the list is on screen;
    # this says it is the thing the keyboard is pointed at. Both are needed now that the
    # rule verbs carry real chords: the preview panes sit in the same body, and `d` there
    # would otherwise delete the rule behind them. The menu was already safe by a different
    # route (`command_section` answers :preview, and the verbs are `section: :rules`) — a
    # chord has no section to hide behind.
    def rule_list_focused? : Bool
      @sub == :rules && @focus == :list
    end

    # Cards on the canvas, no outer frame (`BodyChrome.framed`).
    def body_shell? : Bool
      false
    end

    # --- render ---
    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      body_focused = focus == :body
      BodyChrome.framed(screen, rect, false, shell: body_shell?) do |inner|
        @last_body = inner
        case @sub
        when :extract  then render_extract(screen, inner, body_focused)
        when :bindings then render_bindings(screen, inner, body_focused)
        else                render_rules(screen, inner, body_focused)
        end
      end
    end

    private def render_rules(screen : Screen, inner : Rect, body_focused : Bool) : Nil
      @filter.render_bar(screen, Rect.new(inner.x + 1, inner.y, inner.w - 2, 1)) if filter_row?(inner)
      inner = rules_list_rect(inner)
      source = rules_engine.rules
      list = rule_list(source)
      @sel = @sel.clamp(0, {list.size - 1, 0}.max)
      @drawn_rule = list[@sel]?.try { |r| {r.scope, r.id} }
      ensure_visible(inner, list.size)
      # A preview pane that is no longer DRAWN cannot keep the focus: the pair drops out
      # below `LIST_MIN_H + PREVIEW_MIN_H` rows, and a terminal shrunk past that while the
      # sample was being edited left every keystroke typing into a pane the operator could
      # not see — with the footer still describing it. `enter_preview_in` already refuses to
      # focus a pane that is not shown; this is the same gate for one that stops being shown.
      visible = @view.preview_shown?(inner)
      @focus = :list unless visible
      target = visible ? preview_target : Store::RuleTarget::Request
      sync_preview_out(target) if visible
      @view.render(screen, inner, list, @sel, @scroll, source.size,
        @focus, body_focused, @preview_input, @out, target, @preview_host,
        empty_hint: list.empty? ? keys(rules_empty_hint(source.size)) : "")
      # At rest the filter rides the rules card's border, after its title and short of its
      # count. No count means no card was drawn, and then there is no border to ride.
      @view.meta_x.try do |mx|
        card, _, _ = @view.layout(inner)
        @filter.render_label(screen, Frame.after_title(card, RewriterView::RULES_TITLE), card.y, RowFilter.label_limit(card, mx), source.size, key: {@host.session.registry, "rewriter.filter"})
      end
    end

    # The empty list's one line. Short, so a 40-column pane still shows the preset half; and
    # a filter that matches nothing is told apart from a project with no rules, where
    # "add one" would be the wrong advice.
    private def rules_empty_hint(total : Int32) : String
      return "no rule matches — {rewriter.filter} edits the filter" if total > 0
      "no rules — {rewriter.add} add · {rewriter.preset} preset"
    end

    private def render_extract(screen : Screen, inner : Rect, body_focused : Bool) : Nil
      rules = extract_list
      bound = Set(String).new
      binding_rows.each { |r| bound << r.name if r.bound? }
      @sub_sel = @sub_sel.clamp(0, {rules.size - 1, 0}.max)
      @drawn_sub = rules[@sub_sel]?.try { |r| sub_key(r) }
      ensure_sub_visible(inner, rules.size)
      @view.render_extract(screen, inner, rules, bound, @sub_sel, @sub_scroll, body_focused,
        empty_hint: rules.empty? ? keys("no extract rules — press {rewriter.add} to add one, then log in from a Repeater tab") : "")
    end

    private def render_bindings(screen : Screen, inner : Rect, body_focused : Bool) : Nil
      rows = binding_rows
      @sub_sel = @sub_sel.clamp(0, {rows.size - 1, 0}.max)
      @drawn_sub = rows[@sub_sel]?.try { |r| sub_key(r) }
      ensure_sub_visible(inner, rows.size)
      @view.render_bindings(screen, inner, rows, @sub_sel, @sub_scroll, body_focused, Time.utc)
    end

    # `count` is whichever sub-tab list the caller is about to hand the view — `extract_list`
    # for EXTRACT, `binding_rows` for BINDINGS — so it is by construction the collection the
    # render walks.
    private def ensure_sub_visible(inner : Rect, count : Int32) : Nil
      @sub_scroll = Viewport.scroll_to_show(@sub_sel, @sub_scroll,
        @view.sub_row_capacity(inner), count)
    end

    # ⇥ / ⇧⇥ cycles the sub-tab strip. Selection and scroll reset because the three lists
    # are unrelated — carrying row 7 from `rules` into a two-row `bindings` list would be a
    # selection the operator never made.
    # ⇥ / ⇧⇥ walk the three sections (rules → extract → bindings) — the focus-ring hook, so
    # the shell's ⇥ lands here. `[` / `]` used to stand in for it, on the reading that the
    # shell owned ⇥; it does, and this is the hook it owns it through. Off either end the ring
    # returns to the tab bar, as every other multi-pane tab's does.
    def pane_advance(dir : Int32) : Bool
      i = RewriterView::SUBS.index(@sub) || 0
      ni = i + dir
      return false if ni < 0 || ni >= RewriterView::SUBS.size
      cycle_sub(dir)
      true
    end

    private def cycle_sub(d : Int32) : Nil
      i = RewriterView::SUBS.index(@sub) || 0
      @sub = RewriterView::SUBS[(i + d) % RewriterView::SUBS.size]
      @sub_sel = 0
      @sub_scroll = 0
      @focus = :list
    end

    # `count` is `rule_list.size` — the array `render_rules` hands straight to `@view.render`,
    # so the window and the draw walk the same list by construction.
    private def ensure_visible(inner : Rect, count : Int32) : Nil
      @scroll = Viewport.scroll_to_show(@sel, @scroll,
        @view.list_row_capacity(inner), count)
    end

    # Point the OUTPUT pane at the current transform. Called from `render_rules` and from each
    # selection/copy delegator, so a verb never reads a pane pointed at a stale transform; it
    # recomputes only when something the transform reads has moved. The sample is what an operator
    # pastes a multi-MB captured message into, and rewriting it on every frame also threw away the
    # pane's wrap memo each time.
    #
    # The key is the whole input: the sample's text and side, the rule set, and what a `$NAME` in
    # a replacement resolves to (env vars and their spelling on `Env.highlight_rev`, bound values
    # and the active slot on `Env.binding_rev`). Hooks never run here, so nothing else feeds it.
    #
    # `target` is passed in by the render (which needs it for the badge anyway) so the frame
    # asks the sample which side it is exactly once. The sample is joined ONCE here and the
    # host read off the same String: `TextArea#text` has no cache.
    private def sync_preview_out(target : Store::RuleTarget = preview_target) : Nil
      key = {@preview_input.edits, target, rules_engine.revision, Env.highlight_rev, Env.binding_rev}
      return if key == @out_key
      @out_key = key
      text = @preview_input.text
      @preview_host = host_from_sample(text)
      # `run_hooks: false`: this runs per keystroke in the sample, and a `pipe` rule would fork
      # the operator's command each time over a message they are only looking at (#818). The pane
      # says which rules it left out rather than showing a transform that quietly is not the
      # one the proxy applies — the rule editor's own "affects N of M flows" line is where a
      # pipe rule's reach is answered.
      transformed = rules_engine.transform_message(text, target, @preview_host, run_hooks: false)
      lines = transformed.empty? ? ["(empty)"] : transformed.split('\n')
      if rules_engine.pipes_for?(target, @preview_host)
        lines << "" << "(pipe rules are not run here — they run a command, and this pane redraws)"
      end
      @out.source(lines)
    end

    # WHICH SIDE the sample is, read off the sample itself: a message whose first line is a
    # status line is a response, everything else is a request.
    #
    # This pane used to pass `Request` unconditionally. Half the rule list is `RES` — the row
    # draws the badge — and every one of those rules previewed as "nothing happened", with
    # nothing on screen to say the pane could not test them. The preview is the only place a
    # rule can be tried before it is rewriting live traffic, so a side it silently cannot
    # reach is the half of the feature that most needs one.
    #
    # `first_nonblank_line`, not `text`: this runs per frame and `text` joins the whole buffer.
    def preview_target : Store::RuleTarget
      first = @preview_input.first_nonblank_line || ""
      first.starts_with?("HTTP/") ? Store::RuleTarget::Response : Store::RuleTarget::Request
    end

    # The host the last transform scoped rules on, which the OUTPUT badge names. Empty matches
    # ONLY an unscoped rule (`Rules.host_matches?`), and a RESPONSE head structurally carries no
    # `Host:` line — so a rule scoped `*.example.com` previews as a rule that did nothing. Naming
    # the host on the pane is what keeps the `RES rules` badge from asserting the opposite; an
    # operator who wants that rule previewed can put a `Host:` line in the sample, which
    # `host_from_sample` reads wherever it appears.
    def preview_host : String
      @preview_host
    end

    # The BARE host the sample names, which is what a rule's host glob is written against.
    #
    # `Rules.host_matches?` compares DNS labels (or an anchored glob) against the host the
    # proxy hands the rewrite seam, and that host never carries a port: `ClientConn` splits
    # the `Host:` header through `Upstream.split_host_port` before it rewrites anything, and
    # the h2 relay does the same to `:authority` (`H2::HeadRewrite#request_host`, which
    # carries the comment about the glob this exact mismatch defeats). Handing the raw header
    # value through instead made `Host: acme.test:8443` match no glob at all — so a rule
    # scoped `acme.test` previewed as a rule that changed nothing, indistinguishable from a
    # pattern that missed, while on the wire it fires. Samples pasted from a captured flow are
    # exactly the ones that carry the port.
    private def host_from_sample(text : String) : String
      text.each_line do |ln|
        # Allow both "Host:" and "host:" (HTTP/2-style lowercasing in samples).
        if ln.size >= 5 && ln[0, 5].downcase == "host:"
          raw = ln[5..].strip
          return raw if raw.empty?
          host, _ = Gori::Proxy::Upstream.split_host_port(raw, 0)
          return host.empty? ? raw : host
        end
      end
      ""
    end

    # --- keys ---
    # The rules sub-tab's preview INPUT pane is a real editor (it holds an HTTP message, which
    # cannot be typed without spaces — or digits). Everything else here is a list.
    def body_takes_text? : Bool
      (@sub == :rules && @focus == :preview_in) || list_filter_editing?
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      return handle_sub_key(ev) unless @sub == :rules
      case @focus
      when :preview_in  then handle_preview_in_key(ev)
      when :preview_out then handle_preview_out_key(ev)
      else                   handle_list_key(ev)
      end
    end

    # The `extract` and `bindings` sub-tabs share one list model: they are both a flat,
    # unordered list (extraction produces no bytes, so extract rules have no position to
    # reorder), so neither offers ⇧J/⇧K.
    private def handle_sub_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      # Modified chords defer to the keymap. `ev.char` falls back to `key.to_char` and termisu
      # decodes Ctrl+A as `(LowerA, Modifier::Ctrl)`, so every `c == 'x'` arm below (and in
      # `handle_sub_action_key`) fired on the Ctrl form too: `^A` opened ADD EXTRACT RULE and
      # `^E` ran extract_edit — and `^E` is a CLAIMED chord (the global "open in $EDITOR"),
      # which `Hotkeys::CLAIMED_CTRL_LETTERS` says no controller may hardcode. `^A`/`^X` are
      # bindable in the hotkey editor, so a binding on them was silently shadowed here.
      # Guarded at the sub-handlers rather than at `handle_body_key`: the preview INPUT pane
      # below is a real text editor and has to keep seeing `^Z` and `⌥⌫`.
      #
      # The extract sub-tab's two rebindable chords come BEFORE that guard: a `chord_of?`
      # match is exact, modifiers included, so a rebind onto a Ctrl chord reaches its action
      # here the way it reaches the rules list through the keymap.
      return true if @sub == :extract && handle_extract_chord(ev)
      return false if ev.ctrl? || ev.alt?
      c = ev.char || key.to_char
      case
      when key.space?  then @host.open_space_menu
      when key.escape? then @host.request_focus(:menu)
      when key.up?, c == 'k'
        @sub_sel <= 0 ? @host.request_focus(:menu) : (@sub_sel -= 1)
      when key.down?, c == 'j'
        @sub_sel = (@sub_sel + 1).clamp(0, {sub_count - 1, 0}.max)
      else
        return handle_sub_action_key(key, c)
      end
      true
    end

    # The extract sub-tab has no verbs of its own (`rewriter.add`'s chord is claimed in this
    # SCOPE by the rules list), so its add/on-off/delete keys are whatever `rewriter.add`,
    # `rewriter.toggle` and `rewriter.delete` are bound to — which is exactly what its strip
    # names for them (`shortcut_hints` spells `{rewriter.add} add`). They used to be the literal
    # `a`/`x`/`d`, so a rebind reached the strip and not the key under it.
    private def handle_extract_chord(ev : Termisu::Event::Key) : Bool
      if chord_of?(ev, "rewriter.add")
        extract_add
      elsif chord_of?(ev, "rewriter.toggle")
        extract_toggle
      elsif chord_of?(ev, "rewriter.delete")
        extract_delete
      else
        return false
      end
      true
    end

    # Edit stays literal — `rewriter.edit` is a two-chord verb no rebind can move — and so
    # does the bindings sub-tab's `d`, which clears a value, not a rule. On/off is NOT literal
    # any more: it follows `rewriter.toggle`'s chord through `handle_extract_chord` below, the
    # way add and delete already followed theirs.
    private def handle_sub_action_key(key : Termisu::Input::Key, c : Char?) : Bool
      if @sub == :bindings
        return false unless c == 'd'
        binding_clear
        return true
      end
      case
      when key.enter?, c == 'e' then extract_edit
      else                           return false
      end
      true
    end

    private def handle_list_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      # See `handle_sub_key` — the same Ctrl-carries-the-letter guard, for the same reason.
      # Without it `^X` toggled the selected rule and `^J`/`^K` walked the list.
      return false if ev.ctrl? || ev.alt?
      c = ev.char || key.to_char
      case
      when key.space?          then @host.open_space_menu
      when key.up?, c == 'k'   then move_up
      when key.down?, c == 'j' then list_down
      when key.escape?         then @host.request_focus(:menu)
      else
        # a/↵/e/d/t/⇧X/s/⇧J/⇧K defer to the central keymap, so the rule actions are
        # REBINDABLE and dispatch through the same `available?` gate the space menu uses —
        # which is now focus-aware (`rewriter_rule_list_focused?`), because a chord has no
        # `section:` to keep it away from the preview panes the way the menu entries do.
        # This list and the Colormarker's were the last two rule lists still hand-rolling
        # their keys while the other four bound real chords.
        return false
      end
      true
    end

    # PgUp/PgDn/Home/End on whichever LIST holds the focus — the shell routes them here
    # only after `handle_body_key` declined, which the list handlers do for every key they
    # do not name. The preview panes never reach this: the editor and the read pane consume
    # the same keys through their own motion tables. Without it the four keys did nothing on
    # a rule list that a single preset can grow past one screen.
    def body_scroll(delta : Int32) : Bool
      if @sub != :rules
        @sub_sel = (@sub_sel + delta).clamp(0, {sub_count - 1, 0}.max)
        return true
      end
      return false unless @focus == :list
      move_sel(delta)
      true
    end

    # The page for the list `body_scroll` moves, from the same capacities the scroll clamp
    # reads off the last drawn body. nil for the preview input (not a list).
    def page_rows : Int32?
      return nil if @last_body.empty?
      rows =
        if @sub != :rules
          @view.sub_row_capacity(@last_body)
        elsif @focus == :list
          @view.list_row_capacity(rules_list_rect(@last_body))
        else
          return nil
        end
      {rows - 2, 1}.max
    end

    # ↓ past the last rule (or empty list) enters the preview input when shown.
    private def list_down : Nil
      n = rule_list.size
      if n == 0 || @sel >= n - 1
        enter_preview_in if preview_available?
      else
        move_sel(1)
      end
    end

    # ↑/k at the top of the list releases focus back to the tab bar (like the Intercept
    # queue); otherwise it moves the selection up.
    private def move_up : Nil
      if @sel <= 0
        @host.request_focus(:menu)
      else
        move_sel(-1)
      end
    end

    # Everything below the three pane-crossing arms is `TextArea#handle_motion_key` — the ONE
    # editor keymap (⇧arrows select, Page keys, ⇧Home/⇧End, ⌥/⌃←→ by word, ⌥⌫). This pane was
    # the last TextArea editor still hand-rolling its own arrows, and the hand-rolled set passed
    # no `selecting:` anywhere: it had the MOUSE half of selection (drag + double-click, below)
    # and none of the keyboard half, while the OUTPUT pane beside it had ⇧arrows all along.
    #
    # A crossing arm claims only a BARE press. ⇧ means a selection is mid-build and leaving
    # would abandon it (the same line Notes and the Project description draw), and ⌥←/⌥↑ are
    # word/buffer motions this pane owns — routing them out would make ⌥← at column 0 jump to
    # the rule list instead of stepping back a word.
    private def handle_preview_in_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      ed = @preview_input
      crossing = !ev.shift? && !ev.ctrl? && !ev.alt?
      case
      when key.escape?
        @focus = :list
      when key.up? && crossing && ed.at_top?
        @focus = :list
      when key.down? && crossing && ed.at_bottom?
        @focus = :preview_out
      when key.left? && crossing && ed.at_start?
        @focus = :list
      when key.enter?
        ed.insert_newline
      when step = LineEdit.history_action(ev)
        ed.step_history(step)
        # Before plain ⌫, which would otherwise swallow the modified form as a one-character
        # delete on a terminal that reports ⌥⌫ as Backspace+Alt.
      when ed.word_delete_key?(ev)
        ed.handle_motion_key(ev)
      when key.backspace?
        ed.backspace
      when key.delete?
        ed.delete
      when ed.handle_motion_key(ev)
        # consumed: a caret motion, with or without a selection riding along
      else
        if (c = ev.char || key.to_char) && !ev.ctrl? && !ev.alt? && !c.control?
          # Space included, deliberately: `Key::Space.to_char` is `' '` and `' '.control?` is
          # false, so this arm claims it and types it. There used to be an `elsif key.space?`
          # below opening the space menu — unreachable behind this branch, and correctly so:
          # the sample is an HTTP message, which cannot be typed without spaces. The footer
          # names no `space cmds` here for the same reason.
          ed.insert(c)
          report_replaced(ed.last_replaced) # a printable over a selection REPLACES it
          ed.set_preedit("")
        else
          return false
        end
      end
      true
    end

    private def handle_preview_out_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      # ⇧←/→ grow the selection sideways, and they are checked BEFORE the bare ← that leaves for
      # the INPUT pane — inside the `case` below that arm claims EVERY left press, shifted or not,
      # so ⇧← left the pane instead of selecting. (ameba's Lint/DuplicateWhenCondition is what
      # named it: the later `when key.left?` was unreachable.) Same ordering the Comparer's
      # `handle_body_hscroll` and the Repeater use, for the same reason.
      if ev.shift? && (key.left? || key.right?)
        @out.move(0, key.left? ? -1 : 1, selecting: true)
        return true
      end
      case
      when key.escape?, key.left? then @focus = :preview_in
      when key.up?, key.lower_k?
        # At the top the ↑ crosses back to the INPUT editor, as it always did; below it the
        # caret steps, so ⇧↑ can grow a selection the way it does in every other read pane.
        @out.at_top? ? (@focus = :preview_in) : @out.move(-1, 0, selecting: ev.shift?)
      when key.down?, key.lower_j? then @out.move(1, 0, selecting: ev.shift?)
      when key.space? && !ev.ctrl? && !ev.alt?
        @host.open_space_menu
      else
        return @out.motion_key(ev) # Home / End / PgUp / PgDn, ⇧ extending
      end
      true
    end

    private def move_sel(d : Int32) : Nil
      n = rule_list.size
      return if n == 0
      @sel = (@sel + d).clamp(0, n - 1)
    end

    private def preview_available? : Bool
      return false if @last_body.empty?
      @view.preview_shown?(rules_list_rect(@last_body))
    end

    private def enter_preview_in : Nil
      return unless preview_available?
      @focus = :preview_in
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      inner = BodyChrome.frame_inner(rect, shell: body_shell?)
      @last_body = inner
      # The strip rides the RULES card, which the `/` bar pushes down a row: test where it is drawn.
      if s = @view.sub_at(rules_list_rect(inner), mx, my, @sub)
        unless s == @sub
          @sub = s
          @sub_sel = 0
          @sub_scroll = 0
          @focus = :list
        end
        return true
      end
      unless @sub == :rules
        count = sub_count
        if row = @view.gauge_row_at(inner, mx, my, count)
          @sub_sel = row
        elsif idx = @view.sub_row_at(inner, mx, my, @sub_scroll, count)
          @sub_sel = idx
        end
        return true
      end
      # The RULES list's scroll gauge rides the card's right hairline, which `row_at` excludes.
      inner = rules_list_rect(inner)
      count = rule_list.size
      if row = @view.rules_gauge_row_at(inner, mx, my, count)
        @focus = :list
        @sel = row
        return true
      end
      case @view.pane_at(inner, mx, my)
      when :list
        @focus = :list
        if idx = @view.row_at(inner, mx, my, @scroll, count)
          @sel = idx
        end
      when :preview_in
        @focus = :preview_in
        body = @view.preview_input_body(inner)
        @preview_input.click_to_cursor(body, mx, my) unless body.empty?
      when :preview_out
        @focus = :preview_out
        body = @view.preview_output_body(inner)
        sync_preview_out
        @out.click(body, mx, my) unless body.empty?
      end
      true
    end

    # --- mouse drag + double-click (see TabController#supports_drag?) ---
    # The OUTPUT pane only: the rule list selects rows and the INPUT editor is a TextArea the
    # shell already drags through its own arm below.
    def supports_drag? : Bool
      @sub == :rules && (@focus == :preview_in || @focus == :preview_out)
    end

    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      inner = rules_list_rect(BodyChrome.frame_inner(rect, shell: body_shell?))
      case @focus
      when :preview_in
        body = @view.preview_input_body(inner)
        @preview_input.click_to_cursor(body, mx, my, selecting: true) unless body.empty?
      when :preview_out
        body = @view.preview_output_body(inner)
        return if body.empty?
        sync_preview_out
        @out.click(body, mx, my, selecting: true)
      end
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      inner = rules_list_rect(BodyChrome.frame_inner(rect, shell: body_shell?))
      case @focus
      when :preview_in
        body = @view.preview_input_body(inner)
        body.empty? ? false : @preview_input.select_word_at(body, mx, my)
      when :preview_out
        body = @view.preview_output_body(inner)
        return false if body.empty?
        sync_preview_out
        @out.select_word(body, mx, my)
      else
        double_click_row(inner, mx, my)
      end
    end

    # A double-click on a rule row opens it in the editor, as the Colormarker's list and
    # every other rule list already did; here it read as two selects. Only when the pair
    # landed ON a row — the first press already selected it — so a double-click in the
    # card's empty space does not open whatever happened to be highlighted. The bindings
    # rows have nothing to open (a value, not a rule), so they keep answering false and the
    # shell falls through to the ordinary click.
    private def double_click_row(inner : Rect, mx : Int32, my : Int32) : Bool
      case @sub
      when :rules
        return false unless @view.row_at(inner, mx, my, @scroll, rule_list.size)
        rewriter_edit
      when :extract
        return false unless @view.sub_row_at(inner, mx, my, @sub_scroll, sub_count)
        extract_edit
      else
        return false
      end
      true
    end

    # --- READ-pane delegators (the Rewriter verbs + the Runner's read_* ladders) ---
    # Two panes, two selection models: `@out` is the read-only transform result, `@preview_input`
    # is the editable sample. The INPUT half used to be absent everywhere here, so a ⇧arrow
    # selection built in that editor could be destroyed by the next printable (TextArea#insert
    # cuts it) but never copied. Same shape as RepeaterView#pane_selection?.
    def selection_active? : Bool
      return false unless @sub == :rules
      case @focus
      when :preview_out then @out.selection?
      when :preview_in  then @preview_input.selection?
      else                   false
      end
    end

    def selection_text : String
      return "" unless @sub == :rules
      case @focus
      when :preview_in then @preview_input.selection_text || @preview_input.text
      when :preview_out
        sync_preview_out
        @out.copy_text
      else ""
      end
    end

    def select_line : Nil
      return unless @sub == :rules && @focus == :preview_out
      sync_preview_out
      @out.select_line
    end

    # Both panes, for the same reason `selection_active?` answers for both: the verb
    # that calls this is gated on THAT predicate, so a ⇧arrow band built in the INPUT editor
    # made "Clear selection" appear in the menu and then do nothing — the one gesture that
    # offers itself and refuses.
    def clear_selection : Nil
      return unless @sub == :rules
      case @focus
      when :preview_in  then @preview_input.clear_selection
      when :preview_out then @out.clear_selection
      end
    end

    # `y`: the selection, or the whole transformed sample when nothing is selected. The pane is
    # the only place the post-rewrite bytes exist — the sample in the store is the INPUT.
    # `copy_text`, the shape every other tab's copy verb uses, so the toast reads the same and
    # the OSC-52 truncation note is not re-derived here. An empty pane answers "nothing to copy"
    # rather than returning silently: on the INPUT sample `^Y` is the ONLY copy and the footer
    # names it, so an empty pane swallowing the chord reads as a dead key.
    def rewriter_copy : Nil
      sel, text = rewriter_copy_target
      return if text.nil? # not a preview pane — the verb's gate should have caught it
      copy_text(text, sel ? nil : "all")
    end

    # What `rewriter_copy` would put on the clipboard and whether it is a selection, without
    # writing it — the JWT half of this sweep grew `pane_copy_text` for the same reason: the
    # decision is worth asserting on its own, and `Clipboard.copy` writes OSC 52 to the tty.
    # `nil` text = a focus that has no copy (the rule list).
    #
    # This is NOT `selection_text`, which is the "Send selection to" payload and
    # always narrows to the band; a copy with no band falls back to the whole pane.
    def rewriter_copy_target : {Bool, String?}
      return {false, nil} unless @sub == :rules
      case @focus
      when :preview_in
        # The editable sample. `^Y` is the only way to copy a selection here: in INS a bare `y`
        # is a literal character, and typing it REPLACES the selection.
        sel = @preview_input.selection?
        {sel, sel ? @preview_input.selection_text : @preview_input.text}
      when :preview_out
        sync_preview_out
        sel = @out.selection?
        {sel, sel ? @out.copy_text : @out.copy_all}
      else
        {false, nil}
      end
    end

    # True while the OUTPUT pane is the focused one — the `available:` gate for its read verbs.
    def rewriter_preview_out_focused? : Bool
      @sub == :rules && @focus == :preview_out
    end

    def handle_wheel(step : Int32) : Bool
      unless @sub == :rules
        @sub_sel = (@sub_sel + step).clamp(0, {sub_count - 1, 0}.max)
        return true
      end
      case @focus
      when :preview_in  then @preview_input.scroll_view(step)
      when :preview_out then sync_preview_out; @out.scroll_view(step)
      else                   move_sel(step)
      end
      true
    end

    # On the RULES sub-tab the list and the two previews share the body, so the notch goes to
    # the pane under the pointer (#956); the other sub-tabs are one list and take the plain
    # wheel.
    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      return handle_wheel(step) unless @sub == :rules
      inner = rules_list_rect(BodyChrome.frame_inner(rect, shell: body_shell?))
      pin = @view.preview_input_body(inner)
      pout = @view.preview_output_body(inner)
      if !pin.empty? && pin.contains?(mx, my)
        @preview_input.scroll_view(step)
      elsif !pout.empty? && pout.contains?(mx, my)
        sync_preview_out
        @out.scroll_view(step)
      else
        move_sel(step)
      end
      true
    end

    def set_preedit(text : String) : Bool
      return @filter.set_preedit(text) if list_filter_editing?
      return false unless @focus == :preview_in
      @preview_input.set_preedit(text)
      true
    end

    # --- actions (also reached via the Rewriter verbs) ---
    def rewriter_add : Nil
      @host.open_rewriter_rule_editor(nil)
    end

    # Open the response-modification preset picker (#821). The runner builds the modal and
    # calls `install_preset` back — this side only owns the request, like `rewriter_add`.
    def rewriter_preset : Nil
      @host.open_rewriter_preset_picker
    end

    # Install a preset's rules into THIS project through the shared `add` path (P1), enabled,
    # then land the selection on the last rule added so the operator sees what appeared. A
    # preset installed a second time duplicates visibly (each row carries the preset's name)
    # rather than silently — the rules are deletable like any other.
    def install_preset(preset : RulePresets::Preset) : Nil
      prev = selected_rule_key
      ids = rules_engine.add_preset(preset, scope: Store::RuleScope::Project, enabled: true)
      if ids.empty?
        return @host.status("preset NOT installed (project busy or unwritable)")
      end
      @sub = :rules
      hidden = land_on(ids.map { |id| {Store::RuleScope::Project, id} }, prev)
      added = ": #{Gori.plural(ids.size, "rule")} added"
      if hidden == 0
        @host.status("installed #{quoted_fit(preset.name, "installed " + added)}#{added}")
      else
        suffix = RowFilter.hidden_suffix(keys("{rewriter.filter}"), hidden, ids.size)
        report_hidden("#{quoted_fit(preset.name, added + suffix)}#{added}", hidden, ids.size)
      end
    end

    # `"name"`, clipped so the toast it heads fits the status row with `rest` after it. A
    # preset's name is the one part of these toasts whose length nobody here controls.
    private def quoted_fit(name : String, rest : String) : String
      "\"#{Screen.fit(name, {RowFilter::TOAST_COLS - Screen.display_width(rest) - 2, 1}.max)}\""
    end

    def rewriter_edit : Nil
      if rule = selected_rule
        return @host.status("#{rule.inert_reason} — can't edit this rule; delete it or use a newer gori") if rule.inert?
        @host.open_rewriter_rule_editor(rule)
      else
        @host.status("no rewrite rule selected")
      end
    end

    def rewriter_delete : Nil
      rule = selected_rule || return @host.status("no rewrite rule selected")
      label = rule.name.empty? ? rule.pattern : rule.name
      # A global rule is deleted out of EVERY project, and the prompt has to say so — the row
      # looks the same as a project rule's apart from one badge, and the confirm is the last
      # place to notice which of the two is about to go.
      note = rule.global? ? " It is a GLOBAL rule — this removes it from every project." : ""
      @host.confirm("DELETE RULE", "Delete “#{label}”?#{note} This can't be undone.",
        confirm_label: "delete", danger: true) do
        # The store's answer, not an assumption: a rolled-back write left the rule rewriting
        # live traffic while this toasted "rule deleted". Both headless surfaces already
        # refuse to say that (`mcp/tools/rules.cr`, `cli/run/rewriter.cr`).
        ok = rules_engine.remove(rule.id, rule.scope)
        @sel = @sel.clamp(0, {rule_list.size - 1, 0}.max)
        @host.status(ok ? "rule deleted: #{label}" : "rule NOT deleted (project busy) — it is still rewriting traffic")
      end
    end

    # `x` toggles the rule HERE. For a project rule that is the row itself; for a global one it
    # is this project's override of the library's default, which is why the toast says where
    # the change lands — the same keypress means "off in this engagement", not "off everywhere"
    # (that is ⇧X / `rewriter_toggle_default`).
    def rewriter_toggle : Nil
      rule = selected_rule || return @host.status("no rewrite rule selected")
      unless rules_engine.toggle(rule.id, rule.scope)
        return @host.status("#{rule.inert_reason} — can't enable this rule; use a newer gori") if rule.inert? && !rule.enabled?
        return @host.status("enable/disable NOT applied (project busy) — the rule is unchanged")
      end
      state = rule.enabled? ? "disabled" : "enabled"
      @host.status(rule.global? ? "global rule #{state} in this project" : "rule #{state}")
    end

    # ⇧X: the global DEFAULT — what every project that has not overridden this rule follows.
    def rewriter_toggle_default : Nil
      rule = selected_rule || return @host.status("no rewrite rule selected")
      return @host.status("only a global rule has a default — this one is project-scoped") unless rule.global?
      if rule.inert? && (global = Settings.rewriter_rules.find { |r| r.id == rule.id }) && !global.enabled
        return @host.status("#{rule.inert_reason} — can't enable this rule; use a newer gori")
      end
      unless rules_engine.toggle_default(rule.id)
        return @host.status("default NOT changed (settings not writable) — the rule is unchanged")
      end
      after = rule_list.find { |r| r.global? && r.id == rule.id }
      note = after.try(&.overridden?) ? " (this project still overrides it)" : ""
      @host.status("global rule default flipped for every project#{note}")
    end

    def rewriter_move(dir : Int32) : Nil
      # Order is the composition order; a filtered list is not that order.
      return @host.status("clear the filter (esc on the / bar) to reorder — order is the whole list's") if @filter.active?
      rule = selected_rule || return @host.status("no rewrite rule selected")
      # Only follow the rule when it actually moved: ⇧J on the last GLOBAL rule cannot push it
      # into the project block (that is a scope change, `s`), and walking the cursor there
      # anyway would read as a swap that never happened.
      return @host.status("#{rule.inert_reason} — can't reorder this rule; use a newer gori") if rule.inert?
      scoped = rule_list.select { |r| r.scope == rule.scope }
      if i = scoped.index { |r| r.id == rule.id }
        j = i + (dir < 0 ? -1 : 1)
        if 0 <= j < scoped.size && (target = scoped[j]) && target.inert?
          return @host.status("#{target.inert_reason} — can't reorder this rule; use a newer gori")
        end
      end
      if rules_engine.move(rule.id, dir, rule.scope)
        move_sel(dir)
      elsif !at_scope_edge?(rule, dir)
        # Not an edge, so the reorder was refused by the store / settings write. Say so: a
        # silent no-op here reads exactly like "the rule is already at the end of its block",
        # and precedence decides which of two rules touching the same header wins — so an
        # operator who stops trying keeps testing against an order that reverts at next start.
        @host.status("precedence NOT changed (project busy or settings not writable)")
      end
    end

    # Whether the rule already sits at the first/last slot of its own SCOPE block, where `move`
    # legitimately answers false without attempting a write. The slice matters: the list renders
    # globals then project rules, so the merged index would read the last global as mid-list and
    # report a busy store for the one refusal that is by design.
    private def at_scope_edge?(rule : Store::MatchRule, dir : Int32) : Bool
      scoped = rule_list.select { |r| r.scope == rule.scope }
      i = scoped.index { |r| r.id == rule.id }
      return true unless i
      j = i + (dir < 0 ? -1 : 1)
      j < 0 || j >= scoped.size
    end

    # The copy inherits the ORIGINAL's on/off state, which `add`'s default (enabled, because
    # "add" means "start rewriting") would have overridden. Duplicating is not adding: the
    # operator is copying a rule they can see, and the row they pressed the key on says `·`
    # or `✓`. A disabled rule silently coming back armed is a live traffic rewrite nobody
    # asked for — and for a `stub` rule it is an endpoint that stops reaching the origin at
    # all. For a global rule `enabled?` is its state HERE, which is the state on that row.
    def rewriter_duplicate : Nil
      rule = selected_rule || return @host.status("no rewrite rule selected")
      return @host.status("#{rule.inert_reason} — can't duplicate this rule; use a newer gori") if rule.inert?
      # A stored host the write path now refuses (#1676): say so, not "project busy".
      if why = Gori::Rules.host_error(rule.host)
        return @host.status("can't duplicate this rule: #{why}; edit its host first")
      end
      name = rule.name.empty? ? "" : "#{rule.name} copy"
      copy = rules_engine.create(rule.target, rule.part, rule.pattern, rule.replacement,
        rule.op, rule.match_kind, name, rule.host, rule.body_file, scope: rule.scope,
        enabled: rule.enabled?, respond: rule.respond, respond_args: rule.respond_args)
      if copy == 0
        return @host.status("rule NOT duplicated (project busy or settings not writable)")
      end
      # Land on the copy, as `apply_rewriter_rule` lands on an added rule and `install_preset`
      # on a preset's last one. The copy is appended to the END of its scope block, which on a
      # list longer than the card is off screen — so the highlight stayed on the original, the
      # toast said "duplicated", and the `e` that duplicating is almost always followed by
      # re-opened the rule the operator had just copied instead of the copy.
      scope = rule.global? ? "global " : ""
      if land_on([{rule.scope, copy}], {rule.scope, rule.id}) == 0
        @host.status("#{scope}rule duplicated#{rule.enabled? ? "" : " (disabled, like the original)"}")
      else
        report_hidden("#{scope}rule copied#{rule.enabled? ? "" : " (off)"}")
      end
    end

    # `s`: move the selected rule between the global library and this project. The rule keeps
    # its fields and the state it has HERE; what changes is who else sees it.
    def rewriter_scope_toggle : Nil
      rule = selected_rule || return @host.status("no rewrite rule selected")
      return @host.status("#{rule.inert_reason} — can't move this rule; use a newer gori") if rule.inert?
      to = rule.global? ? Store::RuleScope::Project : Store::RuleScope::Global
      unless rules_engine.set_scope(rule, to)
        return @host.status("scope NOT changed (project busy or settings not writable) — the rule is unchanged")
      end
      # The rule moved between the two blocks, so its row moved too — follow it rather than
      # leaving the highlight on whatever slid into its old index. It lands at the END of the
      # destination block (both stores append), which is an exact answer where matching on the
      # fields would pick the wrong twin among duplicates.
      if land_on(appended(to), nil) == 0
        @host.status(to.global? ? "rule is now GLOBAL — it applies in every project" : "rule is now project-scoped")
      else
        report_hidden(to.global? ? "rule now GLOBAL (all projects)" : "rule now project-scoped")
      end
    end

    def rewriter_reload : Nil
      rules_engine.reload
      @host.status("rules reloaded")
    end

    # Commit the editor overlay: add a new rule or update the edited one, then re-select it.
    # The form's `scope:` row is part of the edit — changing it on an existing rule MOVES the
    # rule between the two stores (fields first, then the re-home, so a refused move leaves
    # the edit applied rather than silently dropping both halves).
    def apply_rewriter_rule(ov : RewriterRuleOverlay) : Bool
      return false unless ov.valid?
      (id = ov.edit_id) ? apply_rewriter_edit(ov, id) : apply_rewriter_add(ov)
    end

    private def apply_rewriter_edit(ov : RewriterRuleOverlay, id : Int64) : Bool
      from = ov.edit_scope || Store::RuleScope::Project
      return true if reject_inert_edit?(id, from)
      unless rules_engine.update(id, ov.target, ov.part, ov.pattern, ov.replacement,
               ov.op, ov.match_kind, ov.name, ov.host, ov.body_file, scope: from,
               respond: ov.respond, respond_args: ov.respond_args)
        @host.status("rule NOT saved (project busy or settings not writable) — it is unchanged")
        return true
      end
      # The rule keeps its row, but an edit can stop it matching a standing `/` query: then
      # `@sel` named whichever rule slid up into its slot, silently.
      landed = [{from, id}]
      if from != ov.scope
        # `rules_engine.rules`, not the filtered `rule_list`: an edit that stops matching a
        # standing `/` query would otherwise drop its scope change silently.
        moved = rules_engine.rules.find { |r| r.scope == from && r.id == id }
        if moved.nil?
          @host.status("rule saved, but it is gone now (deleted elsewhere) — not moved")
          return false
        end
        unless rules_engine.set_scope(moved, ov.scope)
          @host.status("rule saved, but the scope change did not commit — it is still #{from.label}")
          return true
        end
        # The rule left its block for the end of the other one, and `@sel` still named its
        # OLD index — the row that slid into it. `rewriter_scope_toggle` follows the move for
        # the same reason; the form's scope row is the same move, one dialog in.
        landed = appended(ov.scope)
      end
      report_hidden("rule saved") if land_on(landed, nil) > 0
      true
    end

    private def apply_rewriter_add(ov : RewriterRuleOverlay) : Bool
      prev = selected_rule_key
      new_id = rules_engine.create(ov.target, ov.part, ov.pattern, ov.replacement,
        ov.op, ov.match_kind, ov.name, ov.host, ov.body_file, scope: ov.scope,
        respond: ov.respond, respond_args: ov.respond_args)
      if new_id == 0
        # Report rather than re-select: with nothing added there is no row to land on.
        @host.status("rule NOT added (project busy or settings not writable)")
        return true
      end
      # By the id the write answered, not by position: a global rule lands at the end of the
      # GLOBAL block, which is not the end of the list. The row the cursor lands on is the
      # answer to "did it work"; only a rule the `/` query hides needs words.
      report_hidden(ov.scope.global? ? "global rule added" : "rule added") if land_on([{ov.scope, new_id}], prev) > 0
      true
    end

    # The WHOLE list, not the filtered `rule_list`: the inert gate is a property of the rule,
    # and a `/` query that happens to hide it must not wave its edit through.
    private def reject_inert_edit?(id : Int64, scope : Store::RuleScope) : Bool
      rule = rules_engine.rules.find { |r| r.id == id && r.scope == scope }
      return false unless rule && rule.inert?
      @host.status("#{rule.inert_reason} — can't edit this rule; delete it or use a newer gori")
      true
    end

    # Put the cursor on a rule a write just produced and answer how many of `targets` the `/`
    # query hides. The last target on screen gets the cursor.
    #
    # Looked up by identity in the list `@sel` indexes. The predecessor took "the last row of
    # the scope block" off the FILTERED list, so under a `/` query that hid the new rule it
    # landed on whatever visible row happened to close the block: the form closed silently,
    # the highlight sat on an unrelated rule (the next `e` edited it), and the new rule was
    # rewriting traffic off screen with only the header's `rules:N` to show for it. A target
    # the query hides leaves the cursor on the rule it was on (`prev`; nil when that rule is
    # the one now hidden, which clamps), and the caller says so (`report_hidden`).
    private def land_on(targets : Array({Store::RuleScope, Int64}), prev : {Store::RuleScope, Int64}?) : Int32
      list = rule_list
      shown = targets.compact_map { |key| list.index { |r| {r.scope, r.id} == key } }
      @sel = shown.max? || prev.try { |key| list.index { |r| {r.scope, r.id} == key } } ||
             @sel.clamp(0, {list.size - 1, 0}.max)
      targets.size - shown.size
    end

    # `head · hidden by /` on the status row, sized for its 59 columns at 80×24, and the long
    # form — which filter, how to clear it — in the Notifications card.
    private def report_hidden(head : String, hidden : Int32 = 1, of : Int32 = 1) : Nil
      key = keys("{rewriter.filter}")
      @host.status(head + RowFilter.hidden_suffix(key, hidden, of))
      @host.notifications.push(:info, "Rewriter: #{head}, hidden by the filter", source: "rewriter",
        detail: @filter.hidden_detail(key))
    end

    # The rule a scope MOVE just re-homed: both stores append, so it is the last row of its
    # new block in the WHOLE list — an exact answer where matching on the fields would pick the
    # wrong twin among duplicates. (`set_scope` answers only whether it committed.)
    private def appended(scope : Store::RuleScope) : Array({Store::RuleScope, Int64})
      rule = rules_engine.rules.reverse_each.find { |r| r.scope == scope }
      rule ? [{rule.scope, rule.id}] : [] of {Store::RuleScope, Int64}
    end

    # --- extract sub-tab actions (#501) ---

    def selected_extract_rule : Store::ExtractRule?
      extract_list[@sub_sel]?
    end

    def extract_add : Nil
      @host.open_extract_rule_editor(nil)
    end

    def extract_edit : Nil
      if rule = selected_extract_rule
        @host.open_extract_rule_editor(rule)
      else
        @host.status("no extract rule selected")
      end
    end

    def extract_toggle : Nil
      rule = selected_extract_rule || return @host.status("no extract rule selected")
      unless bindings.toggle(rule.id)
        return @host.status("enable/disable NOT applied (project busy) — the extract rule is unchanged")
      end
      # Disabling the WRITER also un-declares the name, so a rewrite rule naming it is skipped
      # rather than injecting a value nothing is refreshing any more (`Layer#withheld`).
      spelled = Env.spell(rule.name, Env::Namespace::Bind)
      @host.status(rule.enabled? ? "#{spelled} extract rule disabled" : "#{spelled} extract rule enabled")
    end

    def extract_delete : Nil
      rule = selected_extract_rule || return @host.status("no extract rule selected")
      @host.confirm("DELETE EXTRACT RULE", "Delete “#{Env.spell(rule.name, Env::Namespace::Bind)}”? Its binding is forgotten too.",
        confirm_label: "delete", danger: true) do
        ok = bindings.remove(rule.id)
        @sub_sel = @sub_sel.clamp(0, {extract_list.size - 1, 0}.max)
        @host.status(ok ? "extract rule deleted" : "extract rule NOT deleted (project busy) — it is still observing responses")
      end
    end

    # Forget one bound value without touching its rule — the next send naming it refuses
    # instead of going out with a stale token, which is the point of having the action.
    def binding_clear : Nil
      row = binding_rows[@sub_sel]? || return @host.status("no binding selected")
      spelled = Env.spell(row.name, Env::Namespace::Bind)
      return @host.status("#{spelled} is not bound") unless row.bound?
      # `clear_row` takes the row's OWN table, because the pane lists one row per (rule,
      # table) and the operator is pointing at ONE of them. The predecessor this replaced
      # forgot the current send context instead — the active slot plus the global table — so
      # pressing it on the `user` row while `admin` was active wiped admin's token and left
      # the row under the cursor still bound, with no way to clear it while that slot was not
      # the active one. It is deleted; `clear_row(name, nil)` is how the global table is cleared.
      bindings.clear_row(row.name, row.slot)
      @host.status(row.slot ? "#{spelled} cleared for #{row.slot}" : "#{spelled} cleared")
    end

    # Commit the extract-rule editor overlay. Returns false — and says why — when the table
    # refuses the rule (a duplicate name, an uncompilable regex), so the form stays open.
    def apply_extract_rule(ov : ExtractRuleOverlay) : Bool
      # `apply_rewriter_rule`'s guard, which this one was missing: the overlay's own
      # `invalid_reason` catches the local shape (an empty name, a missing selector, a
      # `position` range whose end is not past its start) and the Save row already renders it,
      # but Enter committed anyway — so a rule the form said was incomplete was persisted.
      return false unless ov.valid?
      err =
        if id = ov.edit_id
          bindings.update(id, ov.name, ov.match_filter, ov.kind, ov.selector,
            ov.pos_start, ov.pos_end, ov.host)
        else
          bindings.add(ov.name, ov.match_filter, ov.kind, ov.selector,
            ov.pos_start, ov.pos_end, ov.host)
        end
      if err
        @host.status(err)
        return false
      end
      @sub = :extract
      @sub_sel = {extract_list.index { |r| r.name == ov.name } || 0, 0}.max
      true
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return HintRow.input("Keep", "Clear") if list_filter_editing?
      row = HintRow.new(@host.session.registry, menu: menu)
      case @sub
      when :extract
        row.tab("Section", :secondary)
        row.binding("rewriter.add", "Add")
        if selected_extract_rule
          row.arrows("Select")
          row.add("Enter/e", "Edit", compact: "↵")
          row.binding("rewriter.toggle", "On/off", :secondary)
          row.binding("rewriter.delete", "Delete", :secondary)
        end
        row.escape("Tabs")
      when :bindings
        row.tab("Section")
        unless binding_rows.empty?
          row.arrows("Select")
          row.add("d", "Clear")
        end
        row.escape("Tabs")
      else
        rule_hints(row)
      end
      row
    end

    private def rule_hints(row : HintRow) : Nil
      case @focus
      when :preview_in
        row.note("Type sample HTTP")
        row.add("Shift+Arrows", "Select", :secondary, compact: "⇧←→")
        row.command("y", "Copy")
        row.direction("up", "List", :secondary)
        row.direction("down", "Output")
        row.escape("List")
      when :preview_out
        row.arrows("Move")
        row.add("Shift+Arrows", "Select", :secondary, compact: "⇧←→")
        row.verb("rewriter.copy", "Copy")
        row.verb("rewriter.select-line", "Line")
        row.menu_exit("Input")
      else
        row.tab("Section", :secondary)
        row.arrows("Select") if selected_rule
        row.verb("rewriter.add", "Add")
        row.verb("rewriter.filter", "Filter")
        if selected_rule
          row.verb("rewriter.edit", "Edit")
          row.verb("rewriter.toggle", "On/off", :secondary)
          row.menu_route("rewriter.scope", "Global/project", :extra)
          row.verb("rewriter.delete", "Delete", :secondary)
          row.alternatives("rewriter.move-up", "rewriter.move-down", "Reorder", :extra)
        end
        row.menu_exit("Tabs")
      end
    end
  end
end
