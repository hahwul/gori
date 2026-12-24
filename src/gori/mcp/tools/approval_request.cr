require "../request_builder"
require "../../env"
require "../../repeater/flow_request"
require "../../request_macro/runner"
require "../../sourcemap"

module Gori
  module MCP
    class Tools
      # What an approval card says a call does. The tool name reads the same for a GET and a
      # DELETE, for a passive scan and an active one, and for any host, so the operator could not
      # tell what they allowed.
      #
      # The method and path are named as History lists them. A header the call sets is named and
      # never shown with its value, and a body is only measured: those are where a secret sits.

      # Seeds (and origins) a card names before `+N more`, header names and arguments before the
      # same.
      APPROVAL_SEEDS_SHOWN =  3
      APPROVAL_NAMES_SHOWN =  6
      APPROVAL_ARGS_SHOWN  = 10

      # Flags that widen a call: the value that does it, and what it does in the operator's words.
      APPROVAL_FLAGS = {
        "active"         => {true, "active checks"},
        "aggressive"     => {true, "aggressive checks"},
        "unsafe"         => {true, "state-changing methods probed too"},
        "unsafe_methods" => {true, "unsafe methods allowed"},
        "insecure"       => {true, "TLS not verified"},
        "verify"         => {false, "TLS not verified"},
        "allow_unscoped" => {true, "scope check waived"},
      }

      # The arguments whose VALUE a card may show, in its order: which row, which mode, which name
      # or place. Any other is only named and measured, so an argument added later cannot put a
      # secret on a card by default.
      APPROVAL_SHOWN_ARGS = %w[mode enable enabled everywhere all dry_run direction containment item_id id ids
        job_id issue_id run_id variant_id variant_ids provider_id repeater_id repeater_ids flow_id flow_ids
        ref_kind ref_id owner_kind owner_id key name new_name title project kind op target part side region
        match match_kind host ip server endpoint path output_path dir body_file overwrite query object_param scope
        new_scope role category severity status preset respond fault code tag method provider sni tls_preset
        max_requests persist save apply save_as_repeater allow_cleanup keep_going confirm]

      # The ones that hold a URL, shown as its origin: the rest of one can hold a secret.
      APPROVAL_PLACE_ARGS = %w[target host server endpoint]

      # Already on the card of a call that sends, in its `Request:` or `Goes to:` line.
      APPROVAL_SEED_ARGS = %w[flow_id flow_ids repeater_id repeater_ids target server method path query active]

      # Already told by `approval_changes`.
      APPROVAL_CHANGE_ARGS = %w[headers remove_headers grpc_fields body body_base64 body_as payloads wordlist messages identities]

      # The card's lines about the call. Never raises: an argument it cannot read is the
      # handler's to refuse. `host_card`: the question already names the host.
      private def approval_request(name : String, h : Hash(String, JSON::Any), host_card : Bool) : String?
        sends = TOOL_PERMISSIONS[name]? == "send" || call_sends?(name, h)
        seeds = sends ? approval_seeds(name, h) : [] of String
        more = seeds.size - APPROVAL_SEEDS_SHOWN
        origins = sends && !host_card ? approval_origins(name, h, steps: more > 0) : approval_resolved_targets(h).compact_map { |t| approval_origin(t) }
        lines = [] of String?
        # Not through `approval_clip`, which writes an env value back as its name.
        lines << "Goes to: #{approval_first(origins.uniq, APPROVAL_SEEDS_SHOWN)}" unless origins.empty?
        lines.concat seeds.first(APPROVAL_SEEDS_SHOWN).map { |s| "Request: #{s}" }
        lines << "… and #{more} more" if more > 0
        lines << approval_steps_run(h) if name == "run_steps"
        told = sends && !(seeds.empty? && origins.empty?) ? APPROVAL_SEED_ARGS : [] of String
        lines << approval_sets(approval_changes(h) + approval_args(name, h, told, sends))
        lines.compact.join('\n').presence
      rescue Gori::Error
        approval_sets(approval_args(name, h, [] of String, false))
      end

      private def approval_sets(changes : Array(String)) : String?
        "This call sets: #{changes.join(" · ")}" unless changes.empty?
      end

      # The first `max` of a list whose entries are ready to show, and how many are not.
      private def approval_first(list : Array(String), max : Int32, sep : String = ", ") : String
        list.size > max ? "#{list.first(max).join(sep)} +#{list.size - max} more" : list.join(sep)
      end

      # Every origin a call that sends dials. A step names its own on its `Request:` line, so
      # `steps` asks for theirs only when some of those lines are not shown.
      private def approval_origins(name : String, h, *, steps : Bool) : Array(String)
        # `url` sets the origin of a request that a flow or a session only seeds.
        named = approval_url_args(h).compact_map { |v| approval_origin(Env.expand(v)) }
        return named unless named.empty?
        ids = approval_named_repeaters(h)
        ids += approval_step_repeaters(name, h)[0] if steps
        origins = ids.compact_map { |id| store.get_repeater(id).try { |r| approval_origin(Env.expand(r.target)) } }
        approval_flow_ids(h).each do |id|
          store.flow_row(id).try { |f| origins << approval_origin(f.scheme, f.host, f.port) }
        end
        str(h, "job_id").try { |id| @ws_jobs[id]? }.try { |job| approval_origin(job.audit.target).try { |o| origins << o } }
        origins
      end

      # What the call was given besides its request, `skip` being told elsewhere on the card.
      private def approval_args(name : String, h, skip : Array(String), sends : Bool) : Array(String)
        return [] of String if approval_facts_whole?(name)
        declared = declared_args[name]? || return [] of String
        given = h.keys.select { |k| declared.includes?(k) && !h[k].raw.nil? } - skip - APPROVAL_CHANGE_ARGS
        # A client that fills every property sends "" beside what it means, but a lone "" is the
        # call: `intercept_set_filter{query:""}` clears the filter.
        keys = given.select { |k| describes_value?(h[k]) }
        keys = given if keys.empty? && !sends
        wide = APPROVAL_FLAGS.compact_map { |k, (value, text)| text if keys.includes?(k) && bool_value(h[k]) == value }
        rest = (keys - APPROVAL_FLAGS.keys).sort_by! { |k| {APPROVAL_SHOWN_ARGS.index(k) || APPROVAL_SHOWN_ARGS.size, k} }
        told = rest.compact_map { |k| approval_arg(k, h[k], sends) }
        wide.uniq!
        wide << approval_first(told, APPROVAL_ARGS_SHOWN, " · ") unless told.empty?
        wide
      end

      # One argument: its value when it is one a card may show, else its name and size. A sending
      # call's others are left out, since its request is described above.
      private def approval_arg(key : String, value : JSON::Any, sends : Bool) : String?
        if APPROVAL_SHOWN_ARGS.includes?(key) && (shown = approval_arg_value(key, value))
          return "#{key} #{shown}"
        end
        return nil if sends
        case raw = value.raw
        when String      then "#{key} #{Gori.plural(raw.size, "char")}"
        when Array, Hash then "#{key} #{Gori.plural(raw.size, "item")}"
        else                  "#{key} set"
        end
      end

      private def approval_arg_value(key : String, value : JSON::Any) : String?
        if list = value.as_a?
          return nil if list.any? { |v| container_shape(v) }
          return approval_names(list.map(&.to_s))
        end
        return nil if value.as_h?
        text = value.to_s
        place = approval_origin(text) if text.includes?("://") && APPROVAL_PLACE_ARGS.includes?(key)
        place || (text.empty? ? %("") : approval_clip(text))
      end

      # `METHOD path` of each request the call sends or starts from.
      private def approval_seeds(name : String, h) : Array(String)
        fids = approval_flow_ids(h)
        case name
        when "unpack_sourcemap" then return fids.map { |id| approval_sourcemap_seed(id) }
        when "graphql_schema"   then return fids.map { |id| approval_introspection_seed(id) }
        when "ws_inject"        then return fids.map { |id| approval_inject_seed(h, id) }
        when "probe_scan"       then return [approval_probe_seed(h)]
        when "set_probe_mode"   then return ["active checks on in-scope traffic, as it is captured"]
        end
        seeds = approval_named_repeaters(h).map { |id| approval_repeater_seed(h, id) }
        seeds.concat(fids.map { |id| approval_flow_seed(h, id) })
        # `authorize_start`: every row it finds is replayed too, whatever its method.
        if query = str(h, "query").presence
          seeds << "every flow matching #{approval_clip(query)}"
        end
        if seeds.empty? && (own = approval_own_seed(name, h))
          seeds << own
        end
        steps, what = approval_step_repeaters(name, h)
        seeds.concat(steps.map { |id| approval_line({} of String => JSON::Any, repeater_line(id), approval_step_from(id, what)) })
      end

      private def approval_flow_ids(h) : Array(Int64)
        id_list_arg(h, "flow_id") + id_list_arg(h, "flow_ids")
      end

      # An active scan's targets are whatever was captured: no argument names a host.
      private def approval_probe_seed(h) : String
        query = str(h, "query").presence
        "active checks on every #{query ? "flow matching #{approval_clip(query)}" : "captured flow"} and every Repeater tab" \
        "#{bool_arg(h, "allow_unscoped", false) ? ", in scope or not" : " in scope"}"
      end

      # The frame, not the handshake of the socket it goes into.
      private def approval_inject_seed(h, id : Int64) : String
        payload = ws_inject_payload(h)
        size = payload.is_a?(Bytes) ? Gori.plural(payload.size, "byte") : "unreadable"
        way = str(h, "direction").try(&.strip) == "in" ? "server → client" : "client → server"
        "a #{approval_clip(str(h, "opcode").presence || "text", 20)} WebSocket frame (#{size}, #{way}) into #{approval_flow_seed(h, id)}"
      end

      # How often `run_steps` sends the requests above, and what it does to them.
      private def approval_steps_run(h) : String?
        scenario = int(h, "id").try { |id| store.get_steps_scenario(id) } || return
        only = describes?(h, "variant_ids") ? id_list_arg(h, "variant_ids") : nil
        plan = Steps::Plan.build(store, scenario, steps_slots, only)
        names = plan.runnable.map(&.label)
        "#{plan.confirm_note}#{names.empty? ? nil : " Variants: #{approval_names(names)}"}"
      end

      private def approval_named_repeaters(h) : Array(Int64)
        id_list_arg(h, "repeater_id") + id_list_arg(h, "repeater_ids")
      end

      # The sessions a call sends without naming them as its request, and what they are to it.
      private def approval_step_repeaters(name : String, h) : {Array(Int64), String}
        case name
        when "run_retest"
          steps = int(h, "issue_id").try { |id| store.retest_steps(id) } || [] of Store::RetestStep
          {steps.select(&.ref_kind.repeater?).map(&.ref_id), "retest step"}
        when "run_steps"
          steps = int(h, "id").try { |id| store.steps_items(id) } || [] of Store::StepsItem
          {steps.map(&.repeater_id), "step"}
        when "refresh_session_slot"
          {str(h, "name").try { |slot| fresh_slots.find(slot) }.try(&.refresh) || [] of Int64, "refresh step"}
        else
          steps = str_list(h, "macro_steps").flat_map { |s| RequestMacro::Spec.parse_steps(s) }
          {RequestMacro::Runner.session_ids(store, steps), "macro step"}
        end
      rescue Gori::Error
        {[] of Int64, ""} # a step that resolves to nothing is the handler's to refuse
      end

      # A step names the origin it dials, `$ENV` resolved: the card's own host is the call's. Not
      # through `approval_clip`, which writes a value back as the name it came from.
      private def approval_step_from(id : Int64, what : String) : String
        from = "#{what}, repeater ##{id}"
        return from unless target = store.get_repeater(id).try(&.target)
        scheme, host, port = Repeater::FlowRequest.parse_target(Env.expand(target))
        host.empty? ? from : "#{from}, #{approval_origin(scheme, host, port)}"
      end

      private def repeater_line(id : Int64) : {String, String}?
        store.get_repeater(id).try { |r| Repeater::FlowRequest.method_and_target(r.request) }
      end

      private def approval_repeater_seed(h, id : Int64) : String
        frames = describes?(h, "messages") ? 0 : approval_frames(id).size
        from = "repeater ##{id}"
        from += ", #{Gori.plural(frames, "WebSocket message")}" if frames > 0
        approval_line(h, repeater_line(id), from)
      end

      # The frames a WebSocket session sends. What it received is a transcript.
      private def approval_frames(id : Int64) : Array(Store::WsMessage)
        store.ws_messages_for_repeater(id).select(&.direction.==("out"))
      end

      private def approval_flow_seed(h, id : Int64) : String
        line = store.flow_row(id).try { |f| {f.method, f.target} }
        approval_line(h, line, "flow ##{id}")
      end

      # `graphql_schema` rewrites its flow: always a POST, without a GET query's parameters.
      private def approval_introspection_seed(id : Int64) : String
        target = store.flow_row(id).try { |f| Graphql::Introspection.post_target(f.target) } || "(no such request)"
        "GraphQL introspection as POST #{approval_clip(target)} (flow ##{id})"
      end

      # `unpack_sourcemap` does not replay its flow: it requests the URL the flow's body names,
      # which the page chose, so the card names that one.
      private def approval_sourcemap_seed(id : Int64) : String
        flow = store.get_flow(id)
        url = flow.try { |f| Sourcemap.fetch_url(f) }
        return "nothing (flow ##{id} names no source map to fetch)" unless flow && url
        # A waiver given on the card does not reach it, so the card must not read as if it did.
        other = ", on another origin: refused unless the scope includes it" unless Sourcemap.own_origin?(flow, url)
        "GET #{approval_line_safe(url, APPROVAL_FACT_MAX)} (the source map flow ##{id} names#{other})"
      end

      # Where the call's own URL arguments go once their `$ENV` names resolve, when that is not
      # what they say: any `write` call can change a name between the card and the retry.
      private def approval_resolved_targets(h) : Array(String)
        approval_url_args(h, APPROVAL_TARGET_ARGS).compact_map { |v| Env.expand(v).try { |to| to unless to == v } }
      end

      private def approval_url_args(h, keys : Array(String) = %w[url urls target server]) : Array(String)
        keys.flat_map do |key|
          h[key]?.try { |v| v.as_a?.try(&.compact_map(&.as_s?)) || [v.as_s?].compact } || [] of String
        end.reject(&.blank?)
      end

      # A resolved target on a card: its origin alone, since the rest can hold a secret.
      private def approval_origin(target : String) : String?
        scheme, host, port = Repeater::FlowRequest.parse_target(target)
        host.empty? ? nil : approval_origin(scheme, host, port)
      end

      private def approval_origin(scheme : String, host : String, port : Int32) : String
        approval_line_safe(Repeater::FlowRequest.build_target(scheme, host, port), APPROVAL_HOST_SHOWN)
      end

      # A stored request's line with the call's own `method` / `path` over it.
      private def approval_line(h, line : {String, String}?, from : String) : String
        method = str(h, "method").presence || line.try(&.[0]) || "?"
        target = str(h, "path").presence || line.try(&.[1]) || "(no such request)"
        "#{approval_method(h, method)} #{approval_clip(target)} (#{from})"
      end

      # `change_method` rewrites the request after every other edit, so the card says what goes
      # out (`Repeater::Transform.change_method`'s rule).
      private def approval_method(h, method : String) : String
        shown = approval_clip(method, 20)
        return shown unless bool_arg(h, "change_method", false)
        "#{shown} → #{method.upcase.in?("GET", "HEAD") ? "POST" : "GET"}"
      end

      # The request the call writes itself: a field list, raw bytes or a template, else `url`.
      private def approval_own_seed(name : String, h) : String?
        return "gRPC server reflection" if name == "grpc_reflect"
        if describes?(h, "h2_fields")
          fields = parse_h2_fields(h)
          # Every one: a second `:method` is a probe the operator should see.
          line = {":method", ":path"}.map { |n| fields.select { |(k, _)| k == n }.join(",", &.[1]) }
          return "#{approval_clip(line[0], 20)} #{approval_clip(line[1])}"
        end
        wire = base64_str(h, "raw_base64") || str(h, "raw").presence || str(h, "template").presence
        if wire
          line = Repeater::FlowRequest.method_and_target(wire.to_slice)
          first = line ? "#{approval_method(h, line[0])} #{approval_clip(line[1])}" : approval_clip(wire.each_line.first? || "")
          return "#{first} (#{wire.bytesize} bytes written by the agent)"
        end
        return nil unless url = str(h, "url").presence
        rest = url.partition("://")[2].presence || url
        at = rest.index(/[\/?#]/)
        path = at ? rest[at..] : "/"
        "#{approval_method(h, str(h, "method").presence || "GET")} #{approval_clip(path)}"
      end

      private def approval_changes(h) : Array(String)
        changes = [] of String
        set = approval_header_names(h)
        changes << "headers #{approval_names(set)}" unless set.empty?
        dropped = str_list(h, "remove_headers")
        changes << "drops #{approval_names(dropped)}" unless dropped.empty?
        grpc = str_list(h, "grpc_fields").map(&.partition('=')[0])
        changes << "gRPC fields #{approval_names(grpc)}" unless grpc.empty?
        approval_body_change(h).try { |c| changes << c }
        if as_type = str(h, "body_as").presence
          changes << "body as #{approval_clip(as_type, 20)}"
        end
        lists = approval_wordlists(h)
        changes << "wordlist #{lists.first(APPROVAL_NAMES_SHOWN).join(", ") { |f| approval_clip(f) }}" unless lists.empty?
        who = approval_identities(h)
        changes << "identities #{approval_names(who)}" unless who.empty?
        frames = h["messages"]?.try(&.as_a?).try(&.size) || (describes?(h, "messages") ? 1 : 0)
        changes << Gori.plural(frames, "WebSocket message") if frames > 0
        changes
      end

      private def approval_body_change(h) : String?
        body = RequestBuilder.body_arg(h) || return nil
        return if body.empty? && !flow_edits(h).includes?("body")
        "body #{Gori.plural(body.bytesize, "byte")}"
      end

      # The names in `authorize_start`'s identities. Their headers are credentials.
      private def approval_identities(h) : Array(String)
        v = h["identities"]? || return [] of String
        list = v.as_a? || v.as_s?.try { |s| (JSON.parse(s) rescue nil).try(&.as_a?) } || return [] of String
        list.map { |i| i.as_h?.try(&.["name"]?).try(&.as_s?).presence || "(unnamed)" }
      end

      # The files whose lines a run sends. A path reads as one only when it is on the card.
      private def approval_wordlists(h) : Array(String)
        sets = h["payloads"]?.try(&.as_a?) || [] of JSON::Any
        files = sets.flat_map { |set| (o = set.as_h?) ? [o["wordlist"]?, o["file"]?] : [] of JSON::Any? }
        [h["wordlist"]?].concat(files).compact_map(&.try(&.as_s?).try(&.presence)).uniq!
      end

      # The names in `headers`, whichever shape a tool takes them in: a map or pairs, or
      # `Name: value` lines.
      private def approval_header_names(h) : Array(String)
        RequestBuilder.header_pairs(h["headers"]?).map(&.[0])
      rescue Gori::Error
        # The handler refuses a line with no `:`, but only after the card is written, and such a
        # line can be a value on its own.
        str_list(h, "headers").map { |line| line.includes?(':') ? line.partition(':')[0] : "(not a header line)" }.uniq!
      end

      private def approval_names(names : Array(String)) : String
        approval_first(names.map { |n| approval_clip(n.strip, 40) }, APPROVAL_NAMES_SHOWN)
      end

      # One line of a card. A control byte in a captured or agent-written value would start a
      # line of its own and read as gori's, and a long value keeps both ends, so padding cannot
      # push the part that decides off the card.
      private def approval_clip(text : String, max : Int32 = APPROVAL_FACT_MAX) : String
        approval_line_safe(Env.mask_secrets(text.scrub), max)
      end

      private def approval_line_safe(text : String, max : Int32) : String
        line = text.scrub.gsub { |c| c.control? ? '·' : c }
        return line if line.size <= max
        tail = max // 3
        "#{line[0, max - tail - 1]}…#{line[-tail..]}"
      end

      # What a call's stored sessions would send, for its digest: a session can be rewritten
      # between the card and the retry, and the answer was about the one shown. Everything that
      # shapes the send counts: a WebSocket session's frames, and what its `$ENV` names mean.
      private def approval_subject(name : String, h) : String
        return "" if unbound?
        ids = approval_named_repeaters(h) + approval_step_repeaters(name, h)[0]
        targets = approval_resolved_targets(h)
        return "" if ids.empty? && targets.empty?
        variants = name == "run_steps" ? int(h, "id").try { |id| store.steps_variants(id) } : nil
        Digest::SHA256.hexdigest do |d|
          d.update(targets.inspect) unless targets.empty?
          variants.try(&.each { |v| d.update({v.id, v.name, v.edits.to_json}.inspect) })
          ids.each do |id|
            next unless r = store.get_repeater(id)
            d.update({id, r.target, r.request.size, r.http2?, r.http3?, r.sni, r.tls_preset, r.auto_content_length?,
                      r.ws_keep_key?, r.ws_http_only?}.inspect)
            d.update(r.request)
            {r.target, r.sni || "", String.new(r.request)}.each { |text| d.update({Env.expand(text)}.inspect) }
            approval_frames(id).each do |m|
              d.update({m.opcode, m.shape, m.payload.size}.inspect)
              d.update(m.payload)
              d.update({Env.expand(String.new(m.payload))}.inspect) if m.opcode == Proxy::WS::OP_TEXT.to_i
            end
          end
        end
      rescue Gori::Error
        ""
      end
    end
  end
end
