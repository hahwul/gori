require "json"
require "digest/sha256"
require "../../store"
require "../../outbound"

module Gori
  module MCP
    class Tools
      # #1585: a Preferences group in `ask` is served, and each call in it waits on the
      # operator's approval — a card in the TUI, the `ask_operator` card with gori's own facts
      # on it. The server runs one call at a time (`Server`), so nothing here waits: the call
      # returns APPROVAL_PENDING at once, the answer reaches the agent as an operator message
      # with `in_reply_to` set to the approval id, and the agent retries the SAME call, which
      # reads the answer from the store (`settle_approvals`).
      #
      # Two places ask. A `send` tool that gates its target through `Outbound` asks per HOST at
      # Layer 1 (`agent_outbound` → `Outbound::Approval`, answered in `scope_blocked`), so a
      # grant can name the host; every other call asks here, per call, before dispatch.
      APPROVAL_ONCE      = "Allow once"
      APPROVAL_HOST      = "Always this host"
      APPROVAL_HOST_PORT = "Always host:port"
      APPROVAL_ALWAYS    = "Always (this server)"
      APPROVAL_RULES     = "Project rules (this session)"
      APPROVAL_DENY      = "Deny"

      # The `send` tools whose every target passes `Outbound#check` and, when held, comes back
      # through `scope_blocked` before a byte goes out: they ask per host. Any other send tool
      # asks per call, so a tool missing here still asks, only without a host to grant.
      # `discover_start` is per call on purpose: a crawl reaches more than its seed, and its
      # plan reads a waiver off `Outbound#reason`, which a held waiver does not set.
      # `ws_session_open` dials and comes back through `scope_blocked`, so its grant names the
      # host like `send_websocket`. `ws_session_send` is NOT here: it rides the socket the open
      # already admitted and runs no scope check, so it asks per call under `send` (if asked).
      # `ws_inject` checks the flow's host through `scope_blocked`, so it names the host too.
      # `unpack_sourcemap` dials a host the captured page chose (`Sourcemap::Report#pending`).
      HOST_APPROVED_TOOLS = Set{"send_request", "race_requests", "timing_requests", "send_websocket",
                                "ws_session_open", "ws_inject", "fuzz_start", "mine_start", "sequence_start",
                                "minimize_repeater", "cache_deception_check", "cache_poisoning_check", "grpc_reflect",
                                "probe_confirm", "unpack_sourcemap"}

      # Calls that follow up on something an approval already started, and never ask: the
      # read-only pollers, and stopping a job or a listener — refusing a stop until the
      # operator answers would be the wrong way round.
      APPROVAL_FREE_TOOLS = Set{"stop_job", "oast_poll", "oast_payload", "oast_release"} +
                            TOOL_NAMES.select(&.ends_with?("_stop")).to_set

      # One approval this server put to the operator: the call it holds, the groups it asks
      # for, and the host:port for a per-host one.
      record PendingApproval, id : Int64, tool : String, digest : String, groups : Array(String),
        host : String?, port : Int32?, expires_at : Int64, scope : String, subject_id : Int64?,
        facts : String? = nil, request : String? = nil, review_token : String? = nil

      # Only Match & Replace mutations. In particular a new tool in the same feature
      # (or even the same permission group) never inherits this consent.
      RULE_WRITES   = %w[create_rule create_rule_from_preset update_rule set_rule_enabled delete_rule]
      GLOBAL_WRITES = %w[create_custom_color update_custom_color delete_custom_color
        save_wordlist rename_wordlist delete_wordlist]

      @project_rules_allowed = false

      private def approval_scope(name : String, h) : String
        return "global" if GLOBAL_WRITES.includes?(name)
        if h["scope"]?.try(&.as_s?).try(&.downcase) == "global" || h["new_scope"]?.try(&.as_s?).try(&.downcase) == "global"
          if name.in?("set_rule_enabled", "set_color_rule_enabled") && !bool_arg(h, "everywhere", false)
            return "global_rule_override"
          end
          return "global"
        end
        return "project_rules" if RULE_WRITES.includes?(name) && rule_scope(h) == Store::RuleScope::Project
        return "projects" if TOOL_PERMISSIONS[name]? == "projects"
        "project"
      end

      APPROVAL_HOST_SHOWN =  80
      APPROVAL_FACT_MAX   = 120
      # A command decides more than any other fact on a card, so it gets the room to be read.
      APPROVAL_COMMAND_MAX = 600

      @asked_permissions = Set(String).new
      @approvals = {} of Int64 => PendingApproval
      # Answers waiting for their retry, by (tool, args digest): the groups an "Allow once"
      # grants that call, the host:port one on a host card grants it (never the whole group:
      # the same arguments can dial elsewhere next time, through an env var or an edited
      # repeater), and the calls a "Deny" refuses once. Per project: cleared on a rebind.
      @once_grants = {} of {String, String} => Set(String)
      @once_hosts = {} of {String, String} => Set(String)
      # The once-hosts answered on a card that asked for the waiver as well.
      @once_waivers = {} of {String, String} => Set(String)
      @deny_once = Set({String, String}).new
      # "Always (this server)": memory only, so it ends with this process, or at a rebind.
      @always_groups = Set(String).new
      # For the call in flight: its digest, and the groups an "Allow once" lifted for it.
      @calling_digest = nil.as(String?)
      @call_approved = Set(String).new
      @call_hosts = Set(String).new
      @call_waivers = Set(String).new

      # The groups in `ask` on this server, in Preferences order — for `instructions`.
      def asked_groups : Array(Settings::McpPermission)
        Settings.mcp_permission_groups(@asked_permissions)
      end

      # What a call was asked to do, for its card: the tool name alone reads the same for
      # `set_sandbox` on and off, for an include of everything and an exclude of one host, and
      # for a waived crawl of any seed. The arguments are the call the answer is bound to
      # (`call_digest`), so they are gori's fact, not the agent's account of it. Only declared
      # ones, each clipped on its own: an undeclared `_` key sorts first, and a long one would
      # push the argument that decides off the card. A fence writer shows them all; a waived
      # call shows where it goes, and nothing that may hold a secret.
      private def approval_facts(name : String, h : Hash(String, JSON::Any)) : String?
        keys = approval_fact_keys(name, h)
        return nil if keys.empty?
        pairs = keys.sort!.map do |k|
          v = JSON.build { |j| canonical_json(h[k], j) }
          "#{k.to_json}:#{v.size > APPROVAL_FACT_MAX ? "#{v[0, APPROVAL_FACT_MAX]}…" : v}"
        end
        "{#{pairs.join(",")}}"
      end

      private def approval_fact_keys(name : String, h : Hash(String, JSON::Any)) : Array(String)
        declared = declared_args[name]? || return [] of String
        keys = h.keys.select { |k| declared.includes?(k) }
        return keys if approval_facts_whole?(name)
        bool_value(h["allow_unscoped"]?) ? keys & APPROVAL_TARGET_ARGS : [] of String
      end

      # A fence writer's card shows its arguments whole, so nothing else on it lists them.
      private def approval_facts_whole?(name : String) : Bool
        TOOL_PERMISSIONS[name]? == "scope" || FENCE_TOOLS.includes?(name)
      end

      # The arguments that say where a waived call goes.
      APPROVAL_TARGET_ARGS = %w[url urls target flow_id flow_ids repeater_id]

      @calling_facts = nil.as(String?)
      # What an `exec` card is about, set only while `exec_approval` writes one.
      @calling_command = nil.as(String?)
      # The arguments of the call in flight, read again only if a card is written for it.
      @calling_args = {} of String => JSON::Any

      # The groups that still ask for the call in flight.
      private def approval_asks : Set(String)
        @asked_permissions - @always_groups - @call_approved
      end

      # The per-call half, from `call` just before dispatch: nil to run the call, or the
      # refusal / APPROVAL_PENDING to return instead.
      private def approval_gate(name : String, h) : Result?
        return nil if @asked_permissions.empty?
        digest = call_digest(name, h)
        @calling_digest = digest
        @calling_facts = approval_facts(name, h)
        @calling_args = h
        settle_approvals
        key = {name, digest}
        return approval_denied(name) if @deny_once.delete(key)
        @call_approved = @once_grants.delete(key) || Set(String).new
        @call_hosts = @once_hosts.delete(key) || Set(String).new
        @call_waivers = @once_waivers.delete(key) || Set(String).new
        return nil if APPROVAL_FREE_TOOLS.includes?(name) || READ_ONLY_TOOLS.includes?(name)
        groups = call_approval_groups(name, h)
        groups.empty? ? nil : pending_approval(groups)
      end

      private def apply_write_grant(asks : Set(String), name : String, h) : Nil
        return unless @asked_permissions.includes?("write") && !@call_approved.includes?("write")
        case approval_scope(name, h)
        when "global", "global_rule_override"
          # A group-wide TUI answer on another write cannot cover global data.
          asks.add("write")
        when "project_rules"
          # Do not silently answer a second already-open question.
          return unless @project_rules_allowed
          return if @approvals.each_value.any? { |a| a.digest == @calling_digest && a.groups.includes?("write") }
          asks.delete("write")
        end
      end

      # The groups this call asks for before dispatch. A per-host tool leaves `send`, and its
      # waiver, to Layer 1.
      private def call_approval_groups(name : String, h) : Array(String)
        asks = approval_asks
        apply_write_grant(asks, name, h)
        per_host = HOST_APPROVED_TOOLS.includes?(name)
        groups = [] of String
        if (g = call_permission(name, h, asks)) && !(g == "send" && per_host)
          groups << g
        end
        # A per-host send that also writes still asks for the write: `call_permission` named
        # `send` first.
        groups << "write" if asks.includes?("write") && call_writes?(name, h) && !groups.includes?("write")
        # `unknown_args` already refused the flag on a tool that does not take it.
        waives = !per_host && bool_arg(h, "allow_unscoped", false)
        groups << "scope" if waives && asks.includes?("scope") && !groups.includes?("scope")
        groups
      end

      # `exec`'s half: asked from `exec_refusal`, inside the handler that is about to accept a
      # command.
      private def exec_approval(what : String?) : Result?
        return nil unless approval_asks.includes?("exec")
        @calling_command = what
        pending_approval(["exec"])
      ensure
        @calling_command = nil
      end

      # A Layer-1 refusal the operator could lift (`Outbound::Verdict#pending`), from
      # `scope_blocked`.
      private def host_approval(sc : ScopeCheck) : Result
        groups = sc.pending == Outbound::PENDING_WAIVER ? ["scope"] : [] of String
        groups << "send" if approval_asks.includes?("send")
        pending_approval(groups, sc.host.downcase, sc.port)
      end

      # Hand the operator a card for the call in flight, or the open one already asking for
      # it, and answer APPROVAL_PENDING.
      private def pending_approval(groups : Array(String), host : String? = nil, port : Int32? = nil) : Result
        tool = @calling || ""
        digest = @calling_digest || ""
        key = {tool, digest}
        keep_once_answers(key)
        titles = Settings.mcp_permission_groups(groups).join(", ", &.title)
        st = @store
        unless st && @allow_actions && !st.read_only?
          return err("this '#{tool}' call needs the operator's approval (\"#{titles}\" is set to ask in gori " \
                     "Settings › AI › MCP permissions), but this server has no writable project to put " \
                     "the approval card on", "TOOL_DISABLED")
        end
        now = Time.utc.to_unix_ms * 1000
        # Counted before the card is written, as `AgentPresence.tui_windows?` asks.
        windows = AgentPresence.tui_windows?(@db_path)
        scope = approval_scope(tool, @calling_args)
        approval = @approvals.each_value.find { |a| a.tool == tool && a.digest == digest && a.expires_at > now } ||
                   approval_card(st, PendingApproval.new(0_i64, tool, digest, groups, host, port, 0_i64,
                     scope, @calling_args["id"]?.try(&.as_i64?), @calling_facts,
                     approval_shown(tool, host_card: !host.nil?), @host_reviews.try { Random::Secure.hex(16) }), titles, now)
        return approval if approval.is_a?(Result)
        err("this '#{tool}' call is waiting for the operator's approval in gori (approval id #{approval.id}; " \
            "\"#{titles}\" is set to ask). Do not wait on it: carry on, and when the operator's answer arrives " \
            "as an operator message with in_reply_to = #{approval.id}, retry this same call unchanged.#{approval_reach(windows)}",
          "APPROVAL_PENDING", retryable: true, details: approval_details(approval, windows))
      end

      # What the card says the call does: the command first, since it is what an `exec` answer
      # allows, then the request.
      private def approval_shown(tool : String, host_card : Bool) : String?
        command = @calling_command.try do |c|
          "Runs or serves: #{approval_clip(c, APPROVAL_COMMAND_MAX)}#{" (cut, #{c.size} characters in all)" if approval_command_cut?(c)}"
        end
        [command, approval_request(tool, @calling_args, host_card)].compact.join('\n').presence
      end

      private def approval_command_cut?(command : String) : Bool
        approval_clip(command, Int32::MAX).size > APPROVAL_COMMAND_MAX
      end

      # What to add when the card may be in front of nobody: "waiting" alone reads as if
      # someone were looking at it. Empty when a gori TUI is open.
      private def approval_reach(windows : Int32?) : String
        return "" if @host_reviews
        case windows
        when 0
          " No gori TUI is open on this project, so nobody can see the card yet: the next one to open " \
          "shows it until it expires. Say so in your own output, so the operator knows to open gori."
        when nil then " This server cannot tell whether a gori TUI is open to show it, so say it in your own output too."
        else          ""
        end
      end

      # This call did not run, so what an "Allow once" already lifted for it waits for the
      # retry beside the new answer (a `write` card, then an `exec` one, for one rule).
      private def keep_once_answers(key : {String, String}) : Nil
        (@once_grants[key] ||= Set(String).new).concat(@call_approved) unless @call_approved.empty?
        (@once_hosts[key] ||= Set(String).new).concat(@call_hosts) unless @call_hosts.empty?
        (@once_waivers[key] ||= Set(String).new).concat(@call_waivers) unless @call_waivers.empty?
      end

      private def approval_details(a : PendingApproval, windows : Int32?) : JSON::Any
        JSON.parse(JSON.build do |j|
          j.object do
            j.field "approval_id", a.id
            j.field "expires_at", a.expires_at
            j.field "expires_at_iso", Gori.iso_micros(a.expires_at)
            j.field "key", a.groups.join(",")
            a.host.try { |h| j.field "host", h }
            a.port.try { |p| j.field "port", p }
            j.field("tui") { AgentPresence.tui_json(j, windows) }
          end
        end)
      end

      # Hosted sessions offer the same bounded choices in both windows. An exec
      # card for a rule is a separate question and cannot grant any rule writes.
      private def approval_choices(a : PendingApproval) : Array(String)
        if a.scope == "project_rules" && a.groups == ["write"]
          [APPROVAL_ONCE, APPROVAL_RULES, APPROVAL_DENY]
        elsif a.review_token || a.scope.in?("global", "global_rule_override")
          [APPROVAL_ONCE, APPROVAL_DENY]
        elsif a.host
          [APPROVAL_ONCE, APPROVAL_HOST, APPROVAL_HOST_PORT, APPROVAL_DENY]
        else
          [APPROVAL_ONCE, APPROVAL_ALWAYS, APPROVAL_DENY]
        end
      end

      # Write the card for `want` (its id and expiry not yet set) and track it, or the refusal.
      private def approval_card(st : Store, want : PendingApproval, titles : String, now : Int64) : PendingApproval | Result
        expires_at = (Time.utc + AgentQuestion::EXPIRES_DEFAULT_MINUTES.minutes).to_unix_ms * 1000
        host, port, tool = want.host, want.port, want.tool
        target = host ? " to #{host}#{":#{port}" if port}" : ""
        # The question is one clipped line, and a hostname's owner is at its END: a long host
        # shows its tail there, and whole in the detail.
        shown = host && host.size > APPROVAL_HOST_SHOWN ? " to …#{host[-APPROVAL_HOST_SHOWN..]}#{":#{port}" if port}" : target
        question = "Allow #{tool}#{shown}?"
        # The request first: it is what the answer allows.
        detail = "#{want.request.try { |r| "#{r}\n\n" }}#{session_label} asked gori mcp to run #{tool}#{target}#{want.facts.try { |f| " with #{f}" }}. " \
                 "#{titles} is set to ask in Settings › AI › MCP permissions."
        choices = approval_choices(want)
        label = session_label
        pid = Process.pid.to_i64
        id = st.record_agent_question(question, detail, choices, APPROVAL_DENY, label, pid, expires_at, approval: true)
        return busy("the approval card for '#{tool}' was not written (project busy or unwritable); retry the call") if id <= 0
        # Expired by the courier like an `ask_operator` question, so the agent hears it.
        @asked_questions[{question_key, id}] = AgentQuestion.new(id, question, nil, choices, APPROVAL_DENY,
          label, pid, expires_at, now, approval: true)
        @approvals[id] = want.copy_with(id: id, expires_at: expires_at)
      end

      private def approval_denied(name : String) : Result
        err("the operator denied this '#{name}' call in gori. Do not retry it unless they ask you to; a retry " \
            "puts the question to them again.", "TOOL_DISABLED")
      end

      # Read the operator's answers to this server's open approvals and turn each into the
      # grant its retry will find. Never waits: an approval nobody answered stays open until
      # it expires, and an expired one is dropped, so its next retry asks again.
      private def settle_approvals : Nil
        return if @approvals.empty?
        return unless st = @store
        now = Time.utc.to_unix_ms * 1000
        answers = st.agent_question_answers(@approvals.keys)
        oldest = st.oldest_event_id || Int64::MAX
        @approvals.values.each do |a|
          m = answers[a.id]?
          if a.id < oldest || (!m && a.expires_at <= now)
            expire_approval(a, removed: a.id < oldest)
            next
          end
          next unless m
          @approvals.delete(a.id)
          apply_approval(st, a, approval_answer(a, m))
        end
      end

      private def apply_approval(st : Store, a : PendingApproval, answer : String) : Nil
        key = {a.tool, a.digest}
        @host_reviews.try(&.resolved(a.id, answer))
        case answer
        when APPROVAL_ONCE   then allow_once(key, a)
        when APPROVAL_RULES  then @project_rules_allowed = true
        when APPROVAL_ALWAYS then @always_groups.concat(a.groups)
        when APPROVAL_HOST
          grant_host(st, key, a, a.host)
        when APPROVAL_HOST_PORT
          grant_host(st, key, a, a.host.try { |h| "#{h}:#{a.port}" })
        else @deny_once << key
        end
      end

      private def expire_approval(a : PendingApproval, *, removed : Bool) : Nil
        @approvals.delete(a.id)
        # The courier still has to post expiry for a card retained in the feed.
        forget_question(a.id) if removed
        @host_reviews.try(&.resolved(a.id, "expired"))
      end

      private def approval_answer(a : PendingApproval, m : AgentMessage) : String
        return APPROVAL_DENY unless m.approval && m.target == "pid:#{Process.pid}" && m.created_at < a.expires_at
        return APPROVAL_DENY unless m.outcome == AgentQuestion::OUTCOME_ANSWERED && approval_choices(a).includes?(m.text)
        m.text
      end

      # A host grant, persisted for the project. One that did not commit still lets the call
      # it answered run once, rather than turning the operator's yes into a second question.
      private def grant_host(st : Store, key : {String, String}, a : PendingApproval, grant : String?) : Nil
        return unless grant
        # Each list takes what the card asked: one that named only the waiver grants no send.
        ok = true
        ok &&= st.add_mcp_host_grant(grant) unless a.groups == ["scope"]
        ok &&= st.add_mcp_host_grant(grant, Store::MCP_WAIVER_GRANTS_KEY) if a.groups.includes?("scope")
        allow_once(key, a) unless ok
      end

      private def allow_once(key : {String, String}, a : PendingApproval) : Nil
        if h = a.host
          (@once_hosts[key] ||= Set(String).new) << "#{h}:#{a.port}"
          (@once_waivers[key] ||= Set(String).new) << "#{h}:#{a.port}" if a.groups.includes?("scope")
        else
          (@once_grants[key] ||= Set(String).new).concat(a.groups)
        end
      end

      # A host override now repoints `host` (#1585): an "Allow once" for it, and a card still
      # open for it, named the server it dialled before. Its persisted grants are dropped by
      # `HostOverrides`; these live only here. A dropped card's answer is never read, so the
      # retry asks again, under the new override.
      private def forget_host_approvals(host : String) : Nil
        key = OverrideHost.key(host)
        names = ->(g : String) { OverrideHost.key(Store.grant_host(g)) == key }
        {@once_hosts, @once_waivers}.each(&.each_value { |set| set.subtract(set.select(&names)) })
        @approvals.reject! { |_, a| a.host.try(&names) || false }
      end

      # A rebind to another project: an answer given there is not one for this project, an
      # "Always (this server)" included, since the agent chooses where it rebinds.
      def forget_approvals : Nil
        @project_rules_allowed = false
        @host_reviews.try(&.clear)
        @always_groups.clear
        @approvals.clear
        @once_grants.clear
        @once_hosts.clear
        @once_waivers.clear
        @deny_once.clear
      end

      # The tool and its arguments, with object keys sorted so a retry that spells the same
      # call in another key order is the same call, and the stored requests it names by id.
      private def call_digest(name : String, h : Hash(String, JSON::Any)) : String
        canonical = JSON.build do |j|
          j.array do
            j.string name
            canonical_json(JSON::Any.new(h), j)
            j.string approval_subject(name, h)
          end
        end
        Digest::SHA256.hexdigest(canonical)
      end

      private def canonical_json(v : JSON::Any, j : JSON::Builder) : Nil
        if o = v.as_h?
          j.object { o.keys.sort!.each { |k| j.field(k) { canonical_json(o[k], j) } } }
        elsif a = v.as_a?
          j.array { a.each { |x| canonical_json(x, j) } }
        else
          v.to_json(j)
        end
      end

      # The `Outbound::Approval` an agent send is held to, or nil when nothing asks.
      private def outbound_approval(allow_unscoped : Bool) : Outbound::Approval?
        asks = approval_asks
        waiver = allow_unscoped && asks.includes?("scope")
        every = asks.includes?("send")
        return nil unless waiver || every
        Outbound::Approval.new(every_send: every, waiver: waiver,
          hosts: (@store.try(&.mcp_host_grants) || [] of String) + @call_hosts.to_a,
          waiver_hosts: (@store.try(&.mcp_host_grants(Store::MCP_WAIVER_GRANTS_KEY)) || [] of String) + @call_waivers.to_a)
      end
    end
  end
end
