# The #123 live-intercept bridge: the capture-lock holder mirrors its held queue into the
# Store so a separate `gori mcp` process can see and decide on it — reopens
# Gori::Tui::Runner (see tui/runner.cr for the event loop, Host facade, overlays, and
# rendering). Commands arrive as Store rows and are applied on the shell's own fiber.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # --- #123 live-intercept bridge (capture-lock holder publishes for the MCP process) ------

  # Mirror the currently-held intercept queue into the store so the separate `gori mcp`
  # process can list/get held items. Called only when the queue changed (revision) and only
  # in the lock holder. Maps each in-memory Item to a HeldRow (wall-clock held_at_ms so the
  # MCP-side age is stable across republishes).
  private def publish_intercept_snapshot(ic : Interceptor, edit_id : Int64?) : Nil
    token = @session.intercept_token
    rows = ic.pending.map do |it|
      # `edit_refusal`/`head_only` ride along so the MCP process and `gori run intercept
      # get`/`list` can say "edits cannot be applied to this message" BEFORE one is written.
      # They are known at hold time and were dropped here, which is why every cross-process
      # surface described a CRLF-carrying h2 message as ordinarily editable.
      # `edited` is the OPERATOR's in-progress edit on this hold (`InterceptView#held_edit_id`),
      # and it was hardcoded false — so `intercept_list` answered `edited: false` for every
      # item that has ever been held, while the fact it names is exactly what an agent needs
      # before forwarding a message the human is part-way through rewriting.
      Store::HeldRow.new(token, it.id, it.kind.to_s.downcase, it.method, it.host, it.port,
        it.scheme, it.target, it.raw, it.held_at_ms, it.flow_id, it.id == edit_id, 0_i64,
        it.edit_refusal, it.head_only?, it.binary?, it.client_gone?)
    end
    @session.store.publish_intercept_held(token, rows)
  end

  # Drain agent-written intercept commands past the watermark and apply each to the live
  # interceptor exactly once (ascending id). Runs ONLY in the lock holder (caller-gated).
  # A command whose session_token != ours targets a prior session's item ids → acked stale,
  # never applied. Returns true if any command was applied (forces a re-render). #123 Phase 2.
  private def drain_intercept_commands : Bool
    store = @session.store
    cmds = store.intercept_commands_after(@intercept_cmd_watermark, 50)
    return false if cmds.empty?
    ic = @session.interceptor
    applied = false
    cmds.each do |cmd|
      @intercept_cmd_watermark = cmd.id # exactly-once: advance even for stale/failed commands
      if cmd.session_token != @session.intercept_token
        store.ack_intercept_command(cmd.id, "stale", "command targeted a previous capture session")
        next
      end
      @intercept_agent_seen = true # a command for OUR session ⇒ an agent is/was here
      applied = true if apply_intercept_command(ic, store, cmd)
    end
    applied
  end

  # Apply one agent command to the live interceptor and ack the outcome. forward/drop
  # self-guard (a no-longer-held id is a no-op), so we look the item up first to (a) ack
  # no_such_item precisely and (b) describe the action in the visible agent Note.
  private def apply_intercept_command(ic : Interceptor, store : Store, cmd : Store::CommandRow) : Bool
    case cmd.verb
    when "forward", "drop", "forward_edit"
      item_id = cmd.item_id
      unless item_id
        store.ack_intercept_command(cmd.id, "error", "#{cmd.verb} missing item_id"); return false
      end
      item = ic.get(item_id)
      unless item
        store.ack_intercept_command(cmd.id, "no_such_item", "item #{item_id} is no longer held")
        return false
      end
      # `Item#label` composes per kind. The one expression that used to live here glued
      # `host` onto `target`, and `target` is overloaded per kind — so a held response acked
      # as `POST 127.0.0.1200 OK` (reads as HTTP status 1200) and a proxied h1 request as
      # `POST 127.0.0.1http://127.0.0.1:19201/held`. This string is the agent's only receipt
      # for an irreversible action.
      desc = item.label
      case cmd.verb
      when "forward"
        # The store's ack is the agent's only record, so it reports what actually happened:
        # `forward` is false when somebody else settled the item first (the operator's own
        # decision, `forward_all`, the reaper), and acking "forwarded" for that is the same
        # silent-no-op class the rest of this batch removed.
        unless ic.forward(item_id)
          store.ack_intercept_command(cmd.id, "error", "already decided by another surface: #{desc}")
          return false
        end
        store.ack_intercept_command(cmd.id, "forwarded", desc)
        push_agent_note(:success, "forwarded #{desc}", item)
      when "drop"
        # Same claim `forward` above makes, for the same reason: `drop` is a no-op on an item
        # somebody else settled first, and the h2/WS gates fail a hold OPEN from a PROXY fiber
        # (buffer ceiling, RST_STREAM, teardown) concurrently with this one. Acking "dropped"
        # there tells the agent gori blocked a message that is already on the wire.
        unless ic.drop(item_id)
          store.ack_intercept_command(cmd.id, "error", "already decided by another surface: #{desc}")
          return false
        end
        store.ack_intercept_command(cmd.id, "dropped", desc)
        push_agent_note(:warn, "dropped #{desc}", item)
      when "forward_edit"
        bytes = cmd.bytes
        unless bytes
          store.ack_intercept_command(cmd.id, "error", "forward_edit missing bytes"); return false
        end
        # An edit gori will not apply is REFUSED HERE, at the surface that asked for it, and
        # the item stays held so the operator can forward it, drop it, or edit it again.
        #
        # Both refusals are decided by the settle side (`H2::StreamGate` / `HeadRewrite`) and
        # used to be discovered there, on the gate's wait fiber, with no path back — the ack
        # two lines below had already gone out saying "edited". On an h2 message whose head
        # has no HTTP/1.1 text form that meant gori accepted every edit and applied none,
        # which is exactly the state a CRLF-injection probe INDUCES. Both facts are pure
        # functions of the held block, so they are known at hold time and readable here.
        if refusal = item.refuse_edit(bytes)
          store.ack_intercept_command(cmd.id, "error", "edit refused (#{desc} is still held) — #{refusal}")
          push_agent_note(:warn, "intercept edit REFUSED, still held: #{desc}", item)
          return false
        end
        # Forward the AGENT's edited bytes DIRECTLY — never through view.pending_edit, which
        # would pull the human editor buffer and re-expand $VARS (wrong bytes + secret leak).
        unless ic.forward(item_id, bytes)
          store.ack_intercept_command(cmd.id, "error", "already decided by another surface: #{desc}")
          return false
        end
        # Labelled from the EDITED bytes, NOT `desc` (the item's ORIGINAL held metadata): the
        # ack is the caller's only record of what actually went out, so an edit that turns
        # `GET /bf2` into `DELETE /changed?x=1` must say DELETE (#1430), and one that changes
        # a WS message's length must say the new size. `Item#edited_label` reads both.
        edited_desc = item.edited_label(bytes)
        store.ack_intercept_command(cmd.id, "edited", edited_desc)
        push_agent_note(:success, "forwarded (edited) #{edited_desc}", item)
      end
      true
    when Store::WS_INJECT_VERB
      apply_ws_inject(store, cmd)
    when "toggle"
      apply_intercept_toggle(ic, store, cmd)
    when "set_filter"
      q = cmd.arg || ""
      ic.set_filter(q)
      store.ack_intercept_command(cmd.id, "filter_set", q.empty? ? "(cleared)" : q)
      push_config_note(q.empty? ? "agent cleared intercept filter" : "agent set intercept filter: #{q}")
      true
    when "set_direction"
      unless dir = Interceptor::Direction.from_arg?(cmd.arg || "")
        store.ack_intercept_command(cmd.id, "error", "invalid direction #{(cmd.arg || "").inspect} (expected both|request|response)")
        return false
      end
      ic.set_direction(dir)
      store.ack_intercept_command(cmd.id, "direction_set", dir.to_s.downcase)
      push_config_note("agent set intercept direction: #{dir.to_s.downcase}")
      true
    else
      store.ack_intercept_command(cmd.id, "error", "unknown verb #{cmd.verb}")
      false
    end
  end

  # One frame for a live proxied WebSocket (#1630), from `gori mcp` or `gori run intercept
  # inject`: only this process holds the socket. `Live.apply_command` spawns the boundary wait,
  # so the drain never stalls. Layer 1 was the sender's; Layer 2 (Sandbox) is asked on the
  # socket, against the handshake's host.
  private def apply_ws_inject(store : Store, cmd : Store::CommandRow) : Bool
    flow_id = cmd.item_id || 0_i64
    Proxy::WS::Live.apply_command(store, @session.proxy.sink, Outbound.interactive(@session.scope), cmd) do |receipt|
      @notifications.push(:info, "injected #{receipt}", Jobs::Goto.new(:history, flow_id), source: "agent")
    end
  end

  # Desired-state (idempotent): flip only if current != requested, so a re-applied command
  # can't oscillate. Enabling reaches live connections too: h1 asks the hold gate per request
  # and h2 per stream (`H2::StreamGate`), since #492 step 3 retired the h2→h1 downgrade.
  #
  # The ack names how many held messages the flip FORWARDED, for the reason
  # `Interceptor::ToggleResult` exists: disabling catch is a bulk irreversible forward, and
  # `enabled=false` alone told the agent nothing about the four requests it had just released.
  # The detail names the EDITOR, not the bytes: a toggle is a fail-open release, so it carries
  # no surface's in-progress edit — but the active session slot's overlay still applies, as it
  # does on every forward, so calling the bytes "unedited" would be a false claim.
  private def apply_intercept_toggle(ic : Interceptor, store : Store, cmd : Store::CommandRow) : Bool
    want = cmd.arg == "true"
    released = ic.enabled? == want ? 0 : ic.toggle.released
    detail = "enabled=#{ic.enabled?}"
    detail += ", auto-forwarded #{released} held message(s) with no in-progress edit applied" if released > 0
    store.ack_intercept_command(cmd.id, "toggled", detail)
    push_config_note("agent #{ic.enabled? ? "enabled" : "disabled"} intercept")
    true
  end

  # An agent config action (toggle/filter/direction) has no held item, so it jumps to the
  # intercept tab rather than a flow.
  private def push_config_note(msg : String) : Nil
    @notifications.push(:info, msg, Jobs::Goto.new(:intercept), source: "agent")
  end

  # #123 safety net: auto-forward (original bytes, fail-open) any item held past max_hold that
  # NOBODY is watching — neither the human (not on the intercept tab within the window) nor an
  # agent (no recent MCP intercept_list/get, tracked via viewed_ms). hold() has no timeout, so
  # this stops a dead MCP client from wedging a proxy connection forever. CRITICAL: only fires
  # in a session where an agent has actually attached (@intercept_agent_seen) — a pure-human
  # session keeps the base P4 contract (indefinite hold). Disabled when
  # @intercept_max_hold_ms <= 0. Returns true if anything was released.
  private def reap_stale_holds : Bool
    # Time on the tab is watching, and it has to be RECORDED, not only honoured while it lasts
    # (#1418): the skip below used to be the human's whole share, so a two-second glance at
    # History released every hold the operator had sat watching past the window. Stamped ahead
    # of every return, so the last tick on the tab is the one leaving it is measured from, and
    # on the MONOTONIC clock: the stamp is in-process and covers every hold at once, so a wall
    # clock stepped back would leave it in the future and freeze the reaper for the whole queue.
    @intercept_operator_watched_at = Time.instant if @active_tab == :intercept
    return false if @intercept_max_hold_ms <= 0
    # Short-circuit only — `hold_reap_due?` already says "not due" for a stamp taken this tick —
    # so the on-tab tick skips the `intercept_viewed_ms` read below.
    return false if @active_tab == :intercept
    # The hold the operator has unsaved bytes typed into is the strongest form of "somebody is
    # watching this one", and the reaper forwards `it.raw` — so it threw the edit away with a
    # toast that said only "auto-forwarded". `edited` is published across the bridge precisely
    # so a REMOTE agent leaves such a hold alone; gori's own auto-forward has to honour it
    # first. Nil (no edit anywhere) leaves every item eligible, as before.
    editing = intercept_controller.held_edit_id
    ic = @session.interceptor
    pending = ic.pending
    return false if pending.empty?
    # `intercept_viewed_ms`, NOT `intercept_held`: this runs on the 750ms cross-process cadence
    # for as long as anything is held, and the full row carries the held `raw` BLOB — a held
    # multi-MiB response was being read out of SQLite and copied more than once a second to
    # answer a question that is one Int64 per row.
    viewed = @session.store.intercept_viewed_ms(@session.intercept_token)
    @intercept_agent_seen = true if viewed.each_value.any? { |v| v > 0 } # an agent polled the queue
    return false unless @intercept_agent_seen                            # no agent ever attached → P4: hold indefinitely
    now_ms = Time.utc.to_unix_ms
    operator_ms = intercept_operator_watched_ms(now_ms)
    reaped = false
    seeded = repeater_controller.held_source_ids
    pending.each do |it|
      next if Runner.reap_exempt?(it.id, editing, seeded)
      next unless Runner.hold_reap_due?(now_ms, @intercept_max_hold_ms, it.held_at_ms,
                    viewed[it.id]? || 0_i64, operator_ms)
      # original bytes (fail-open), same as toggle-off / release_all. A false answer means
      # the operator decided it in the same tick — say nothing rather than claim a reap.
      next unless ic.forward(it.id)
      secs = @intercept_max_hold_ms // 1000
      goto = (fid = it.flow_id) ? Jobs::Goto.new(:history, fid) : nil
      @notifications.push(:warn, "auto-forwarded held #{it.label} (unwatched for #{secs}s)", goto, source: "app")
      reaped = true
    end
    reaped
  end

  # A hold the reaper leaves alone however long it has gone unwatched: the one the operator is
  # mid-edit on, and one sent to a Repeater tab that is still open (Send flow to… → Repeater),
  # since `goto_tab(:repeater)` is exactly what starts the unwatched clock, and the toast that
  # sent them there said "still held". Closing the tab returns the hold to the ordinary rule.
  def self.reap_exempt?(id : Int64, editing : Int64?, seeded : Set(Int64)) : Bool
    id == editing || seeded.includes?(id)
  end

  # The operator's last tick on the Intercept tab, carried onto the wall clock the per-item
  # times use as "that long before `now_ms`" — a monotonic age, so a clock step moves it with
  # `now_ms` instead of leaving it in the future. 0 when they have not been on the tab.
  private def intercept_operator_watched_ms(now_ms : Int64) : Int64
    return 0_i64 unless at = @intercept_operator_watched_at
    now_ms - (Time.instant - at).total_milliseconds.to_i64
  end

  # Whether a hold has gone a whole `max_hold_ms` with nobody watching it: the window runs from
  # the LATEST of the hold itself, the agent's last look at this item, and the operator's last
  # tick on the Intercept tab (which watches every item in the queue at once). Pure, so the
  # reaper's timing is specced without a Runner, which owns a terminal.
  def self.hold_reap_due?(now_ms : Int64, max_hold_ms : Int64, held_at_ms : Int64,
                          agent_viewed_ms : Int64, operator_watched_ms : Int64) : Bool
    return false if max_hold_ms <= 0
    now_ms - {held_at_ms, agent_viewed_ms, operator_watched_ms}.max >= max_hold_ms
  end

  # Surface an agent intercept action in the human notification center (source :agent, so it
  # renders distinctly). A held response jumps to its captured flow; a held request (no flow
  # row yet) jumps to the intercept queue.
  private def push_agent_note(level : Symbol, msg : String, item : Interceptor::Item) : Nil
    goto = (fid = item.flow_id) ? Jobs::Goto.new(:history, fid) : Jobs::Goto.new(:intercept)
    @notifications.push(level, msg, goto, source: "agent")
  end

  # Refresh the bridge blob (config mirror + liveness heartbeat). Tiny single-row upsert kept
  # fresh every cross-process cadence so a mutating MCP verb can refuse when no live holder.
  private def publish_intercept_bridge(ic : Interceptor) : Nil
    json = JSON.build do |j|
      j.object do
        j.field "session_token", @session.intercept_token
        j.field "capturing", true
        j.field "enabled", ic.enabled?
        j.field "direction", ic.direction.to_s.downcase
        j.field "filter", ic.filter_source
        j.field "pending_count", ic.pending_count
        j.field "heartbeat_ms", Time.utc.to_unix_ms
      end
    end
    @session.store.set_intercept_bridge(json)
  end
end
