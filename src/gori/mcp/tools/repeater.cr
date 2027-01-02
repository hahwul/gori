require "json"
require "../../env"
require "../../store"
require "../../plural"

module Gori
  module MCP
    class Tools
      # Only when it FIRED. `summary` is the masked projection, so without this an author who
      # sent a live value reads a summary spelling it `$CTOK` with no statement anywhere that
      # the two are the same bytes — a silent substitution where a named report belonged.
      # The TARGET is read alongside the request because BOTH are projected through
      # `mask_secrets` into the replies above, and reading only the request left a masking that
      # fired on the target ALONE unreported — which is the silent substitution this report
      # exists to prevent, not a case it was meant to skip. On a project whose `$SHOP` holds
      # `https://shop.example`, `create_repeater{target:"https://shop.example"}` answered
      # `"target":"$SHOP"` with nothing saying the two are the same bytes, and with the row
      # holding the author's spelling — so an agent reading the reply back had no way to tell a
      # display mask from a session that had actually been stored env-bound.
      private def emit_secrets_masked(j : JSON::Builder, raw : String, masked : String,
                                      target : String, masked_target : String) : Nil
        names = (masked_names(raw, masked) + masked_names(target, masked_target)).uniq!.sort!
        return if names.empty?
        j.field("secrets_masked") { j.array { names.each { |n| j.string n } } }
        j.field "secrets_masked_note",
          "#{Env.token_list(names)} #{names.size == 1 ? "resolves" : "resolve"} to a value present in this " \
          "session's request or target; the stored session keeps your bytes and only this result masks them"
      end

      # The names `mask_secrets` rewrote in these bytes, so the reply can name them. gori no
      # longer edits the stored draft, but an author who handed over a live credential should
      # be told gori recognised one rather than left to infer it from a `summary` that reads
      # differently from what they sent. A name the author TYPED as `$NAME` is excluded — it
      # was already `$NAME` before the pass and nothing was substituted for it.
      private def masked_names(raw : String, masked : String) : Array(String)
        return [] of String if raw == masked
        prefix = Settings.env_prefix
        return [] of String if prefix.empty?
        # `masking_table`, not a name list: a name can exist in BOTH namespaces and the two are
        # different secrets with different spellings, so the test has to be the spelling
        # `mask_secrets` would have written.
        Env.masking_table
          .map { |(ref, _)| {ref, Env.spell(ref)} }
          .select { |(_, spelled)| masked.includes?(spelled) && !raw.includes?(spelled) }
          .map { |(ref, _)| Env.report_name(ref) }
          .uniq!
          .sort!
      end

      # The 1-based number the TUI paints on a Repeater sub-tab chip ("6:POST /api").
      #
      # Derived from the SAME order the TUI builds its strip in — `ORDER BY position, id`
      # (`Store#repeaters_meta`; `RepeaterController#reconcile` re-sorts to exactly that on
      # every peer commit, and `#subtab_labels` is `map_with_index { |tab, i| "#{i + 1}:…" }`)
      # — so an agent and the operator can name the same tab. Every repeater reply carries it
      # because that mapping was otherwise something a caller had to keep re-deriving, and
      # acting on the wrong tab is how an audit trail gets polluted.
      #
      # It is a RANK, not an address, and no tool here accepts it as a selector. It shifts on
      # every create, delete and move, so a caller acting on a remembered number could reach
      # a session it never read. `id` stays the only address (never reused since V40).
      #
      # Unsaved and ephemeral sub-tabs (a gRPC or split-decode duplicate, `db_id == nil`) have
      # no row at all; `reconcile` sorts them after every saved one, so they never shift these.
      private def repeater_tui_index(id : Int64, ordered : Array(Store::RepeaterRecord)) : Int32?
        i = ordered.index { |r| r.id == id }
        i ? i + 1 : nil
      end

      # The same, for a caller with no ordered list already in hand. Only the ids are read, which
      # is what makes this cheap enough to put on every reply: `repeaters_meta`'s columns sit
      # behind the stored answer, so reading them walks every tab's response.
      private def repeater_tui_index(id : Int64) : Int32?
        store.repeater_ids.index(id).try(&.+(1))
      end

      # A `tags` argument, normalised through the ONE grammar that owns it
      # (`Repeater::Tags`, which the TUI's `t` editor and the sub-tab filter both read): split
      # on whitespace/commas, leading `#` stripped, deduped case-insensitively, space-joined.
      # `nil` when the argument clears the column — an explicit blank, or a value that held no
      # token at all (`"#"`, `","`), which must not be stored as a tag nothing can match.
      #
      # Masked on the way in, unlike `target`/`sni`: a tag is a TUI caption and never reaches a
      # socket, so masking it costs nothing and keeps a secret out of a string the strip paints
      # (see `create_repeater` for the fields where that reasoning does NOT hold).
      private def repeater_tags_arg(h, key : String = "tags") : String?
        raw = str(h, key)
        return nil unless raw
        Repeater::Tags.stored(raw)
      end

      # Everything a captured flow contributes to a new Repeater session.
      #
      # Extracted because `create_repeaters` seeds the SAME way per flow, and a second copy of
      # this block is the shape that has already cost this file twice: `create_repeater` once
      # hand-assembled head+body and so skipped all three jobs `FlowRequest.build` exists for
      # (below), and `Repeater::Plan#with_requests` once dropped `tls_preset` on a copy — a
      # forgotten field in a copy-constructor reports one thing and sends another.
      #
      # `nil` fields mean "the flow contributed nothing here", never "false": `http2`/`http3` are
      # a real three-state at the call site (absent = inherit from the seed), and folding it in
      # here would flatten that.
      private record FlowSeed,
        target : String,
        request : String,
        http2 : Bool,
        rewrote_request_line : Bool = false,
        ws_messages : Array(Store::WsOutMessage)? = nil,
        notice_rows_dropped : Int32 = 0,
        http3 : Bool = false

      # Seed through `FlowRequest.build`, exactly as `gori run repeater create --flow` and
      # `send_request{flow_id}` do. Hand-assembling head+body here skipped all three things
      # that function exists for:
      #   * `resync_truncated_head` — a capture cut at CAPTURE_MAX keeps its original
      #     `Transfer-Encoding: chunked` over a body with no terminating 0-chunk (or a
      #     Content-Length promising bytes that no longer exist), so the send blocked for
      #     the full 30 s io_timeout and put a partial chunked stream on the wire. That
      #     function's stated reason for existing is "so the repeater terminates instead
      #     of hanging"; this was the one caller that did not get it.
      #   * `origin_form_bytes` — every plain-HTTP flow gori captures has an ABSOLUTE-form
      #     request line (that is how a proxy client writes it), which was then sent
      #     verbatim to an origin that expects origin-form.
      #   * `build_target` — this was a third hand-rolled copy of the authority formula,
      #     without the ws/wss default-port fold or IPv6 re-bracketing the shared one has.
      #
      # `origin_form_bytes` is also the one of the three that is not always housekeeping:
      # on a flow gori recorded from a DIRECT send the absolute-form line is the routing /
      # cache-poisoning / SSRF payload, and baking the rewrite in here made the loss
      # PERMANENT — the stored session no longer holds the line, so not even
      # `send_repeater --verbatim` can recover it. `keep_request_line` turns it off and
      # `request_line_rewritten` reports it when it fires, matching
      # `gori run repeater --keep-request-line` and `send_request`.
      private def seed_from_flow(flow, flow_id : Int64, keep_request_line : Bool,
                                 seed_ws_messages : Bool) : FlowSeed
        built = Repeater::FlowRequest.build(flow, rewrite_absolute_form: !keep_request_line)
        target = built.target
        request = String.new(built.bytes)

        # The gate is `WsEngine.replayable?` and not `row.status == 101` (#742). A seed has to
        # produce a session `send_websocket` can actually run, and `WsEngine` re-opens a socket
        # from either handshake: an HTTP/1.1 `Upgrade:` head, or an RFC 8441 extended CONNECT
        # over h2 (#733: `CONNECT`, answered `200`). The status was the h1 handshake's,
        # standing in for the handshake itself — so the h2 shape took the ordinary-HTTP path
        # and its frames went nowhere, unmentioned.
        if Repeater::WsEngine.replayable?(String.new(flow.request_head)) && seed_ws_messages
          # Opcode and raw bytes, both kept. The `&& m.text?` filter dropped every captured
          # BINARY out-frame with no warning at all (the CLI at least printed one), and the
          # `.scrub` rewrote an invalid-UTF-8 TEXT payload to U+FFFD before it was stored —
          # so a §8.1/§5.6 test case could not be seeded into a repeater from MCP.
          # A `[gori]` advisory row is a diagnostic about the socket, not traffic it
          # carried; seeding one would replay gori's own sentence as a client frame. The
          # count rides back to the agent — a seed quietly holding fewer frames than the
          # capture is as wrong as one holding an extra. See `CLI::Run.ws_seed_rows`.
          rows, dropped = CLI::Run.ws_seed_rows(store.ws_messages(flow_id))
          msgs = rows.map { |m| Store::WsOutMessage.new(m.opcode, m.payload, CLI::Run.seed_shape(m.shape)) }
          return FlowSeed.new(target, request, built.http2, built.rewrote_request_line,
            ws_messages: msgs, notice_rows_dropped: dropped, http3: built.http3)
        end

        FlowSeed.new(target, request, built.http2, built.rewrote_request_line, http3: built.http3)
      end

      # The unterminated-head marker (#1075), on every MCP payload that reports a repeater
      # request — the two writes (`create_repeater`, `update_repeater`), the session emitter
      # `get_repeater_context` lists through, and `send_request`'s result.
      #
      # One emitter so the FIELD NAMES cannot drift across four payloads: an agent that learns
      # to read `head_unterminated` on a create must find the same key on the listing it polls
      # afterwards, or the marker is only as good as the surface it was first seen on. The
      # predicate is the caller's, because "is this row malformed" (`CLI::Run.unterminated_head?`,
      # which owns the WebSocket exemption) and "are these wire bytes malformed" are two
      # different questions and the answer must come from whichever one the caller holds.
      #
      # Absent — not `false` — when the head is fine, so an untouched workbench serialises
      # exactly the payload it always did.
      private def emit_head_unterminated(j : JSON::Builder, unterminated : Bool) : Nil
        return unless unterminated
        j.field "head_unterminated", true
        j.field "head_unterminated_note", CLI::Run.unterminated_head_note
      end

      # `target`, `request` and `sni` are STORED as the author wrote them, never through
      # `Env.mask_secrets`: a masked row put `$NAME` on the wire from the TUI and the value from
      # MCP and the CLI, and a binding value masked into an SNI minted a `$NAME` no send path can
      # resolve. Redaction happens on the way OUT: every field returned to the LLM is masked.
      # Lists, or builds one and saves it as a Repeater tab. The variant is never answered as text:
      # an agent copying kilobytes of base64 by hand breaks the signature it is testing.
      @[Tool("saml_attacks", gated: true, agent_action: true, permission: "write", feature: "repeater")]
      private def saml_attacks(h) : Result
        flow_id = int(h, "flow_id")
        return Result.new(id_error(h, "flow_id"), is_error: true) if flow_id.nil?
        flow = store.get_flow(flow_id)
        return not_found("no flow with id #{flow_id}") unless flow
        doc = Saml.from_flow(flow.row.target, flow.request_head, flow.request_body, nil, nil)
        if why = saml_attack_refusal(doc)
          return err("flow #{flow_id}: #{why}", "INVALID_ARGUMENT", field: "flow_id")
        end
        return err("flow #{flow_id} carries no SAML message", "INVALID_ARGUMENT", field: "flow_id") unless doc
        attacks = begin
          Saml.attacks(doc.xml, str(h, "name_id").presence)
        rescue ex : Gori::Error
          return Result.new(ex.message || "cannot build SAML variants", is_error: true)
        end
        name = str(h, "attack").presence
        return items_result(Saml.attacks_json(attacks)) unless name
        attack = attacks.find { |a| a.name == name }
        unless attack
          return err("unknown attack #{name.inspect}; one of: #{Saml::ATTACK_NAMES.join(", ")}", "INVALID_ARGUMENT", field: "attack")
        end
        xml = attack.xml
        return err("#{name} does not fit this response: #{attack.note}", "INVALID_ARGUMENT", field: "attack") unless xml
        request = saml_attack_request(flow, doc.param, xml)
        return Result.new("flow #{flow_id}'s request head does not end in CRLF CRLF, so its Content-Length cannot be updated for the new body", is_error: true) unless request
        create_repeater({
          "flow_id"        => JSON::Any.new(flow_id),
          "request_base64" => JSON::Any.new(Base64.strict_encode(request)),
          "name"           => JSON::Any.new("saml #{name}"),
        })
      end

      private def saml_attack_refusal(doc : Saml::Doc?) : String?
        case
        when doc.nil?                    then "carries no SAML message"
        when doc.param != "SAMLResponse" then "holds a #{doc.param}; the variants are for a SAMLResponse"
        when doc.binding != :post        then "uses the Redirect binding, which signs the URL and not the XML"
        when doc.location != :body       then "carries the SAMLResponse outside the form body"
        when doc.projected               then "has a chunked or compressed body, so an edited value cannot be put back into it"
        end
      end

      private def saml_attack_request(flow, param : String, xml : String) : Bytes?
        bytes = Repeater::FlowRequest.build(flow).bytes
        at, width = Env.head_body_separator(bytes) || return nil
        # `resync_content_length` edits a CRLF head only; behind any other the new body would go
        # out under the old length.
        return nil unless width == 4
        body = Saml.replace_param(String.new(bytes[at + width..]), param, Saml.encode_value(xml, :post))
        Repeater::FlowRequest.resync_content_length("#{String.new(bytes[0, at + width])}#{body}".to_slice)
      end

      @[Tool("create_repeater", gated: true, agent_action: true, permission: "write", feature: "repeater")]
      private def create_repeater(h) : Result
        issue_id = int(h, "issue_id")
        return Result.new(id_error(h, "issue_id"), is_error: true) if issue_id.nil? && present?(h, "issue_id")
        flow_id = int(h, "flow_id")
        return Result.new(id_error(h, "flow_id"), is_error: true) if flow_id.nil? && present?(h, "flow_id")

        target = str(h, "target")
        # `request_base64` wins over `request`: it is the byte-exact form, the only way to
        # seed a repeater whose stored bytes carry a latin-1 header value, an invalid-UTF-8
        # traversal payload, or a binary body. A JSON string reaches the store as its UTF-8
        # encoding, so those bytes could previously only arrive via a Burp XML file on disk.
        request = base64_str(h, "request_base64") || str(h, "request")
        # `curl` is the third way to hand a request in (#1244): a copied curl command, parsed by
        # the importer every surface shares, which also answers `target` (the URL's origin) and
        # `http2`/`http3` (curl's --http2/--http3) unless those are given. A second request source beside it
        # would have to lose silently, so it is refused like the CLI's pair of sources is.
        curl_req = nil.as(Import::Curl::Request?)
        if curl_text = str(h, "curl")
          if request
            return Result.new("pass 'curl' or 'request'/'request_base64', not both — each one is the whole request",
              is_error: true)
          end
          curl_req = Import::Curl.parse_one(curl_text)
          request = curl_req.text
          target = curl_req.origin if target.nil? || target.empty?
        end

        if issue_id
          issue = store.get_issue(issue_id)
          return not_found("no issue with id #{issue_id}") unless issue
          if fid = issue.flow_id
            # Two sources for one seed are refused, as `curl` beside `request` is above: taking
            # the issue's flow over the caller's silently changed which capture the session holds
            # and links as evidence.
            if flow_id && flow_id != fid
              return err("issue #{issue_id} is linked to flow #{fid}, not flow #{flow_id} — pass " \
                         "'issue_id' or 'flow_id', not two different seeds", "INVALID_ARGUMENT", field: "flow_id")
            end
            flow_id = fid
          elsif flow_id.nil? && (target.nil? || target.empty? || request.nil? || request.empty?)
            return Result.new("issue #{issue_id} has no associated flow_id", is_error: true)
          end
        end

        # Three-state on purpose: `http2`/`http3` absent means "inherit from the seed" (below),
        # which is not the same as `http2:false`. `transport_arg` resolves the pair against
        # whichever seed answered. `auto_content_length` has no seed to inherit from, so it is a
        # plain default-on flag.
        seed_h2, seed_h3 = false, false
        auto_cl = bool_arg(h, "auto_content_length", true)
        # Read here rather than at its one use below, so an unintelligible value is refused on
        # EVERY call and not only on the flow-seeded ones — an argument that is validated in
        # one branch and ignored in another is the same silent-substitution trap one level up.
        keep_request_line = bool_arg(h, "keep_request_line", false)
        ws_messages_override = nil.as(Array(Store::WsOutMessage)?)
        rewrote_request_line = false
        notice_rows_dropped = 0
        flow_sni = nil.as(String?)

        if flow_id
          flow = store.get_flow(flow_id)
          return not_found("no flow with id #{flow_id}") unless flow

          seed = seed_from_flow(flow, flow_id, keep_request_line,
            seed_ws_messages: !present?(h, "ws_out_messages"))
          if target.nil? || target.empty?
            target = seed.target
            # The capture's SNI goes with the capture's origin, never onto a caller's `target`.
            # Same default `gori run repeater create --flow` takes; an explicit `sni` wins.
            flow_sni = Repeater::FlowRequest.seed_sni(flow)
          end
          if request.nil? || request.empty?
            request = seed.request
            # Only when the SEEDED bytes are the ones being stored: an explicit `request`
            # argument was never rewritten.
            rewrote_request_line = seed.rewrote_request_line
          end
          seed_h2, seed_h3 = seed.http2, seed.http3
          ws_messages_override = seed.ws_messages
          notice_rows_dropped = seed.notice_rows_dropped
        end
        if c = curl_req
          seed_h2, seed_h3 = c.http2?, c.http3?
        end
        http2, http3 = transport_arg(h, seed_h2, seed_h3)
        # Neither is required ON ITS OWN — four sources answer them (a flow, an issue's flow, a
        # curl command, or the pair spelled out) — so the refusal names all four rather than
        # sending an agent that called with nothing to add a `target` and fail on `request`.
        if (target.nil? || target.empty?) && (request.nil? || request.empty?)
          return err("nothing to seed the repeater from: pass flow_id, issue_id, curl, or target + request",
            "INVALID_ARGUMENT", field: "flow_id")
        end
        if target.nil? || target.empty?
          return err("missing 'target' (the origin to send to, e.g. https://host) beside 'request' — " \
                     "or seed from flow_id, issue_id or curl instead", "INVALID_ARGUMENT", field: "target")
        end
        if request.nil? || request.empty?
          return err("missing 'request' (the raw HTTP request) beside 'target' — " \
                     "or seed from flow_id, issue_id or curl instead", "INVALID_ARGUMENT", field: "request")
        end
        # Refused at write time, as `send_request{url}` refuses it up front — not at the first send.
        if why = Repeater::Plan.target_error(target)
          return err("invalid 'target': #{why}", "INVALID_ARGUMENT", field: "target")
        end

        # `""` is unset on create, as in `gori run repeater create --sni ""` (`given.presence`).
        sni = str(h, "sni").presence || flow_sni

        position = int(h, "position")
        if position.nil?
          return Result.new(id_error(h, "position"), is_error: true) if present?(h, "position") # present but non-integer
          position = store.next_repeater_position.to_i64
        elsif position < Int32::MIN || position > Int32::MAX
          return Result.new("'position' out of range", is_error: true)
        end

        # Masked for the REPLY only. There is no `masked_sni`: this reply never carried the
        # SNI, so that projection would exist for the STORE alone.
        masked_target = Env.mask_secrets(target)
        masked_request = Env.mask_secrets(request)
        # `name` is a TAB LABEL: it never reaches a socket, so masking it on the way in costs
        # nothing and keeps a secret out of a string the TUI paints. `target` and `sni` do
        # reach one, and are stored as authored.
        name = str(h, "name").try { |n| Env.mask_secrets(n) }
        # Same standing as `name`, and readable here for the same reason the flags above are:
        # `update_repeater` has always taken `tags` and this tool did not, so a session created
        # from MCP could only be grouped by a second call — and `create_repeaters` needs one
        # spelling to hand every row it seeds.
        tags = present?(h, "tags") ? repeater_tags_arg(h) : nil

        # WebSocket mode check — on the bytes that will be STORED and sent, not a projection,
        # and over both handshakes (`replayable?`).
        is_ws = Repeater::WsEngine.replayable?(request)

        if (commands = marker_commands(request)) && (denied = exec_refusal(commands))
          return denied
        end

        # Read and REFUSED before the insert, like the frames below: an unknown preset name
        # applies nothing, so a session stored with one would dial with gori's bare hello on
        # every later send while the row claimed a browser. See `Settings.tls_preset_error`.
        tls_preset = tls_preset_arg(h)
        if err = Settings.tls_preset_error(tls_preset)
          return Result.new(err, is_error: true)
        end

        # Parsed BEFORE the row is inserted: a refused frame must leave nothing behind. Doing
        # it after produced a half-created session — an error result and a persisted repeater
        # whose message list was empty — which is the "partial operation reported as one
        # outcome" this refusal exists to stop.
        ws_messages =
          if is_ws
            present?(h, "ws_out_messages") ? ws_out_messages_arg(h) : (ws_messages_override || [] of Store::WsOutMessage)
          end

        id = store.insert_repeater(
          target: target,
          request: request.to_slice,
          http2: http2,
          http3: http3,
          auto_cl: auto_cl,
          flow_id: flow_id,
          position: position.to_i32,
          sni: sni,
          ws_keep_key: bool_arg(h, "ws_keep_key", false),
          ws_http_only: bool_arg(h, "ws_http_only", false),
          tls_preset: tls_preset
        )

        return busy("failed to persist repeater (store busy or unwritable)") if id == 0

        # An explicit `position` is a 0-based tab INDEX, not a raw sort key: stored as-is it tied
        # with the row already there (and a negative or past-the-end one stayed verbatim), so the
        # tab landed somewhere else. Clamped and renumbered the way `move_repeater` writes it.
        if present?(h, "position")
          ids = store.repeaters_mcp.map(&.id).reject { |rid| rid == id }
          position = position.clamp(0_i64, ids.size.to_i64)
          ids.insert(position.to_i, id)
          unless store.set_repeater_positions(ids)
            return with_event(busy("repeater ##{id} created, but NOT moved to position #{position} (store busy or unwritable); move it with move_repeater"),
              repeater_feed(id, masked_target, "not moved"), flow_id)
          end
        end

        if issue_id && !link_issue_repeater(issue_id, id)
          return with_event(busy("repeater ##{id} created but its issue link NOT written (store busy or unwritable); " \
                                 "retry with update_issue(id: #{issue_id}, repeater_id: #{id})"),
            repeater_feed(id, masked_target, "issue link not written"), flow_id)
        end

        # Checked, like the row insert above: the reply names the session's `name` and its
        # `ws_out_message_count`, so a rolled-back batch would report a label and a frame count
        # the row does not have. The row — and any `issue_id` link written just above it — is
        # already committed here, so the error says what EXISTS rather than claiming nothing
        # was created; a retry of the whole call would otherwise mint a second session.
        if name && !name.empty?
          unless store.set_repeater_name(id, name)
            return with_event(busy("repeater ##{id} exists (with any issue link this call made), but its NAME was NOT saved (store busy or unwritable); set it with update_repeater"),
              repeater_feed(id, masked_target, "name not saved"), flow_id)
          end
        end

        # Its own batch after the name, like `update_repeater`'s: each write commits or rolls
        # back alone, so the refusal has to name which half landed rather than report a partial
        # create as one outcome.
        if tags
          unless store.set_repeater_tags(id, tags)
            return with_event(busy("repeater ##{id} exists (with any issue link and name this call made), but its TAGS were NOT saved (store busy or unwritable); set them with update_repeater"),
              repeater_feed(id, masked_target, "tags not saved"), flow_id)
          end
        end

        # WebSocket messages handling
        ws_count = ws_messages.try(&.size)
        if (messages = ws_messages) && !messages.empty?
          unless store.update_repeater_ws_messages(id, messages)
            return with_event(busy("repeater ##{id} exists (with any issue link this call made), but its WS FRAMES were NOT saved (store busy or unwritable); it holds none — set them with update_repeater"),
              repeater_feed(id, masked_target, "ws frames not saved"), flow_id)
          end
        end

        summary = repeater_summary(request)

        with_event(Result.new(JSON.build { |j|
          j.object do
            j.field "id", id
            j.field "name", name || ""
            j.field "target", masked_target
            j.field "summary", summary
            j.field "tags", tags if tags
            j.field "position", position
            # The chip number the operator will see for this session — read AFTER the insert,
            # because `position` is a sort key and not a rank: a caller that passed
            # `position: 0` gets tab 1, whatever the column says.
            repeater_tui_index(id).try { |n| j.field "tui_index", n }
            # Only when it FIRED, and it is worth more here than on `send_request`: the stored
            # session no longer carries the absolute-form line, so this is the only record
            # that it was ever there.
            j.field "request_line_rewritten", true if rewrote_request_line
            # Over `request` — the bytes just stored — and not a re-read of the row: the
            # report describes this write. `ws_http_only` is read off the same argument the
            # insert above used, so the exemption and the row agree.
            emit_head_unterminated(j, CLI::Run.unterminated_head?(request.to_slice,
              ws_http_only: bool_arg(h, "ws_http_only", false), http2: http2 || http3))
            emit_placeholder_warning(j, request)
            emit_secrets_masked(j, request, masked_request, target, masked_target)
            # How many frames were actually stored, so an agent authoring a multi-frame
            # sequence can assert on it rather than take the count on trust.
            j.field "ws_out_message_count", ws_count if ws_count
            # What the curl command said that the session does not carry (its transport flags,
            # a path curl would have collapsed), masked like every other echoed string here.
            if (c = curl_req) && !c.notes.empty?
              j.field "curl_notes", c.notes.map { |n| Env.mask_secrets(n) }
            end
            # Only when it FIRED. The seed holds fewer frames than the capture, and a count
            # an agent asserts on has to come with the reason it is short.
            if notice_rows_dropped > 0
              j.field "ws_notice_rows_dropped", notice_rows_dropped
              j.field "note", CLI::Run.ws_notice_dropped_note(notice_rows_dropped)
            end
          end
        }), repeater_feed(id, name.try(&.presence) || masked_target), flow_id)
      rescue ex : Gori::Error
        # A bad `request_base64` is caller input, not a server fault — return the message
        # instead of letting call()'s generic "tool error:" wrapper swallow it.
        # This fires before a session exists, so the feed stays the bare failure.
        Result.new(ex.message || "invalid repeater arguments", is_error: true)
      end

      # The `ws_out_messages` argument, in any of the three forms the schema advertises: an
      # array of strings, a newline-separated string, or an array of objects.
      #
      # The OBJECT form is what makes a binary frame expressible from MCP at all. Every
      # string form is a TEXT frame (opcode 1) — that was the only shape this tool could ever
      # produce, so `{"payload_base64": …}` (opcode 2 unless `opcode` says otherwise) is the
      # one addition, and it is where a later fin/rsv/mask field belongs too.
      # An unparseable entry RAISES rather than being dropped. `compact_map` used to discard
      # the nil, so `create_repeater` reported `isError:false` while storing 2 of the 4 frames
      # it was handed — and the run then "passed" against a sequence that was never sent. The
      # identical grammar on `send_websocket{messages}` has always refused the same entry;
      # one grammar gets one behaviour. Both callers already rescue `Gori::Error`.
      private def ws_out_messages_arg(h) : Array(Store::WsOutMessage)
        if arr = h["ws_out_messages"]?.try(&.as_a?)
          return arr.map do |item|
            msg, err = ws_out_message_item(item)
            raise Gori::Error.new(ws_entry_error("ws_out_messages", item, err)) unless msg
            msg
          end
        end
        return [] of Store::WsOutMessage unless str_val = str(h, "ws_out_messages")
        ws_text_lines(str_val)
      end

      # The newline-separated STRING form `ws_out_messages_prop` advertises: one plain TEXT
      # frame per non-blank line. Shared by every argument declared with that schema.
      private def ws_text_lines(text : String) : Array(Store::WsOutMessage)
        text.split('\n').compact_map { |l| l.strip.empty? ? nil : Store::WsOutMessage.text(l) }
      end

      # The refusal for one bad `ws_out_messages` / `messages` entry. The entry is echoed so a
      # caller building a long sequence can find it, and the parser's own sentence is appended
      # so the answer is "which field, and why" rather than "something in here".
      private def ws_entry_error(field : String, item : JSON::Any, detail : String?) : String
        "invalid '#{field}' entry #{item.to_json}#{detail ? " — #{detail}" : ""}"
      end

      # One `ws_out_messages` / `messages` entry, in any form the schema advertises.
      #
      # A bare STRING stays a plain TEXT frame — that is the overwhelmingly common case and
      # it must not acquire a syntax, because the moment a marker prefix means something a
      # payload starting with it becomes unsendable. A string that carries a `=` in the
      # `WsFrameSpec` grammar (`opcode=ping,text=hi`) is the scripted authoring form, shared
      # verbatim with `gori run repeater send --message-frame`; the OBJECT form is the same
      # fields spelled out, and is what a caller building JSON programmatically wants.
      # `{message, nil}` or `{nil, the reason}` — the same pair `WsFrameSpec.parse` returns,
      # so a caller reports rather than guesses.
      private def ws_out_message_item(item : JSON::Any) : {Store::WsOutMessage?, String?}
        if text = item.as_s?
          return Repeater::WsFrameSpec.parse(text) if ws_frame_spec?(text)
          return {Store::WsOutMessage.text(text), nil}
        end
        return {nil, "expected a string or an object"} unless obj = item.as_h?
        ws_out_message_object(obj)
      end

      # The OBJECT form, routed through the ONE parser the string form uses.
      #
      # It used to re-read the keys here, and that is the whole defect: `as_i?` returns nil
      # for the NAMED opcode the schema advertises, `as_bool?` returns nil for the `0`/`1` it
      # advertises for `fin`/`mask`, and every nil fell through to the encoder default. So a
      # PING went out as TEXT, a CLOSE as BINARY, `fin:0` as FIN=1 and `mask:0` masked — with
      # `isError:false`, and (through `ws_out_messages`) persisted into the project database,
      # so every later send from any surface replayed the wrong frame. `rsv`, `mask_key`,
      # `len` and any unknown key were dropped the same silent way.
      #
      # Building the spec string rather than reaching into `WsFrameSpec::Fields` keeps the
      # grammar — the name table, the range checks, the "unknown field" refusal — in the one
      # place that owns it. The two forms the schema presents as equivalent now are.
      private def ws_out_message_object(obj : Hash(String, JSON::Any)) : {Store::WsOutMessage?, String?}
        return {nil, "no frame fields (expected at least one of #{ws_object_field_list})"} if obj.empty?
        spec, err = ws_spec_from_object(obj)
        return {nil, err} unless spec
        Repeater::WsFrameSpec.parse(spec)
      end

      # Object key → `WsFrameSpec` key, for the SHAPE fields. `len` is accepted alongside
      # `declared_len` because the schema text has always named both.
      WS_OBJECT_SHAPE = {
        "opcode" => "opcode", "fin" => "fin", "rsv" => "rsv", "mask" => "mask",
        "mask_key" => "mask_key", "declared_len" => "len", "len" => "len",
      }
      # Object key → `WsFrameSpec` key, for the PAYLOAD. Exactly one may be present: two
      # payloads in one object have no defensible reading, and picking one silently is the
      # class of bug this method exists to remove.
      WS_OBJECT_PAYLOAD = {"text" => "text", "payload_base64" => "b64", "payload_hex" => "hex"}

      private def ws_object_field_list : String
        (WS_OBJECT_SHAPE.keys.to_a + WS_OBJECT_PAYLOAD.keys.to_a).join(", ")
      end

      # The object rendered as one `WsFrameSpec` spec, or the reason it cannot be. The payload
      # goes LAST because `text=` swallows the remainder of the spec — that is what lets a
      # payload contain a comma without an escape nobody would remember.
      private def ws_spec_from_object(obj : Hash(String, JSON::Any)) : {String?, String?}
        parts = [] of String
        payload = nil.as({String, String}?)
        obj.each do |k, v|
          if key = WS_OBJECT_SHAPE[k]?
            s = ws_scalar(v)
            return {nil, "bad #{k} #{v.to_json} (expected a string, number or boolean)"} unless s
            parts << "#{key}=#{s}"
          elsif key = WS_OBJECT_PAYLOAD[k]?
            return {nil, "pass only one of #{WS_OBJECT_PAYLOAD.keys.to_a.join(", ")}"} if payload
            s = v.as_s?
            return {nil, "bad #{k} #{v.to_json} (expected a string)"} unless s
            payload = {key, s}
          else
            return {nil, "unknown frame field #{k.inspect} (expected #{ws_object_field_list})"}
          end
        end
        parts << "#{payload[0]}=#{payload[1]}" if payload
        {parts.join(','), nil}
      end

      # A JSON scalar as the text `WsFrameSpec` validates. Lenient on the ENCODING (a number,
      # a boolean and their stringified forms all mean the same thing — clients and LLMs
      # serialize tool args every which way, and `Tools#bool`/`#int` exist for that reason),
      # strict on the VALUE: whatever comes out still has to satisfy the grammar.
      private def ws_scalar(v : JSON::Any) : String?
        case raw = v.raw
        when String  then raw
        when Bool    then raw.to_s
        when Int64   then raw.to_s
        when Float64 then (raw.finite? && raw == raw.trunc) ? raw.to_i64.to_s : nil
        end
      end

      # Does this string use the `WsFrameSpec` grammar? A leading `key=` in the known field
      # set, and nothing else. Deliberately narrow: `hello=world` is a payload, not a spec,
      # and misreading it would mean gori sending something other than what was asked for.
      private def ws_frame_spec?(s : String) : Bool
        # `valid_encoding?` guard, NOT a scrub: an invalid-UTF-8 message is a legitimate
        # WebSocket TEXT payload to send (`send.cr` keeps it unscrubbed on purpose), so the
        # string must not be rewritten — but PCRE2 raises `ArgumentError` on it, which
        # surfaced as an INTERNAL error instead of sending the frame. Such a string cannot
        # start with one of these ASCII keys anyway, so "not a spec" is the right answer.
        return false unless s.valid_encoding?
        s.matches?(/\A(opcode|fin|rsv|mask|mask_key|len|hex|b64|text)=/)
      end

      # The `tls_preset` argument, normalised to the spelling the dial and the SSL-context
      # cache key see — so a tab stored as `"Chrome "` and one stored as `"chrome"` are one
      # policy rather than two contexts. Blank/absent is nil ("no override").
      #
      # An UNKNOWN name comes back as itself (lowercased) rather than as nil: the CALLER's
      # `Settings.tls_preset_error` is what names it, and folding a typo to "no override" here
      # would store a session that silently dials with gori's bare hello.
      private def tls_preset_arg(h) : String?
        raw = str(h, "tls_preset")
        return nil if raw.nil? || raw.strip.empty?
        Settings.tls_preset_normalize(raw)
      end

      # A `§value¦chain§` in a stored request is the TUI Repeater's draft language, and the
      # operator's send runs its chain, `exec:` steps included. An agent may write the request
      # but not arm the command (DESIGN.md §7, 2026-10-11), so the `exec` gate is asked here, as
      # `create_fuzzer` asks it of a template.
      #
      # The chains that run one, or nil: the approval card names them.
      private def marker_commands(request : String) : String?
        Fuzz::Template.command_chains(request).join(" ; ").presence
      end

      @[Tool("update_repeater", gated: true, agent_action: true, permission: "write", feature: "repeater")]
      private def update_repeater(h) : Result
        id = int(h, "id")
        return Result.new("missing or invalid required 'id'", is_error: true) unless id

        existing = store.get_repeater(id)
        return with_event(not_found("no repeater with id #{id}"), repeater_feed(id)) unless existing

        target = str(h, "target") || existing.target
        auto_cl = bool_arg(h, "auto_content_length", existing.auto_content_length?)
        request = updated_repeater_request(h, id, String.new(existing.request), auto_cl)
        return with_event(request, repeater_feed(id, target)) if request.is_a?(Result)
        # An explicitly-passed empty string is truthy in Crystal, so guard it here to
        # mirror create_repeater's invariant — a blank target/request can't be sent.
        return with_event(Result.new("target must not be empty", is_error: true), repeater_feed(id)) if target.empty?
        return with_event(Result.new("request must not be empty", is_error: true), repeater_feed(id)) if request.empty?
        # Only a target this call names: a rename must not fail over the row's stored one.
        if present?(h, "target") && (why = Repeater::Plan.target_error(target))
          return with_event(err("invalid 'target': #{why}", "INVALID_ARGUMENT", field: "target"), repeater_feed(id, target))
        end

        # Only a request this call writes: renaming a tab the operator armed is not arming it.
        if request != String.new(existing.request) && (commands = marker_commands(request)) && (denied = exec_refusal(commands))
          return with_event(denied, repeater_feed(id, target))
        end

        http2, http3 = transport_arg(h, existing.http2?, existing.http3?)

        sni = present?(h, "sni") ? str(h, "sni") : existing.sni
        ws_keep_key = bool_arg(h, "ws_keep_key", existing.ws_keep_key?)
        ws_http_only = bool_arg(h, "ws_http_only", existing.ws_http_only?)
        # Same shape as `sni` above, and for the same reason `update_repeater`'s SQL demands
        # it: every column is written unconditionally, so a call that does not mention this
        # one must hand back what the row already holds or a plain rename would drop the
        # tab's fingerprint. `present?` (not `.presence`) so an explicit `""` can CLEAR it.
        tls_preset = present?(h, "tls_preset") ? tls_preset_arg(h) : existing.tls_preset
        if err = Settings.tls_preset_error(tls_preset)
          return with_event(Result.new(err, is_error: true), repeater_feed(id, target))
        end

        # Masked for the REPLY only. `target`/`sni` are stored as authored (`create_repeater`) —
        # this is the write that made a plain RENAME destroy them: both fall back to the
        # EXISTING row when the caller did not mention them, so re-masking here rewrote a
        # field nobody touched.
        masked_target = Env.mask_secrets(target)
        masked_request = Env.mask_secrets(request)
        name = present?(h, "name") ? str(h, "name").try { |n| Env.mask_secrets(n) } : existing.name

        # Parsed before the first write, as in create_repeater: a refused frame or tag list must
        # not leave the target/request (and name) half-updated behind an error result.
        ws_msgs = present?(h, "ws_out_messages") ? ws_out_messages_arg(h) : nil
        tags_given = present?(h, "tags")
        tags = tags_given ? repeater_tags_arg(h) : nil

        unless store.update_repeater(
                 id: id,
                 target: target,
                 request: request.to_slice,
                 http2: http2,
                 http3: http3,
                 auto_cl: auto_cl,
                 sni: sni,
                 ws_keep_key: ws_keep_key,
                 ws_http_only: ws_http_only,
                 tls_preset: tls_preset,
                 edited: true
               )
          return with_event(busy("repeater NOT updated (store busy or unwritable); it is unchanged"), repeater_feed(id, target))
        end

        # What the session SENDS changed, so a slot that replays it on its own stops doing so.
        # Here, before the writes below: each of them can refuse and return.
        rewired = ws_msgs || target != existing.target || sni != existing.sni || request != String.new(existing.request)
        disarmed = rewired ? disarm_slots_refreshing(id) : [] of String

        # These three are checked, but NOT with :466's wording: by the time they run the
        # request-side update has already COMMITTED, so "it is unchanged" would be a lie. Each
        # is its own writer batch, so the first rollback also means the ones after it were
        # never attempted — the error names which half landed instead of reporting a partial
        # write as one outcome (the rule `create_repeater`'s pre-insert parse states above).
        if present?(h, "name")
          unless store.set_repeater_name(id, name)
            return with_event(busy("request updated, but the NAME was NOT saved (store busy or unwritable) — the row keeps its previous name, and any tags/ws frames in this call were not attempted; retry"),
              repeater_feed(id, masked_target, "name not saved"))
          end
        end

        # Tags are the TUI's subtab labels (the `t` key) — the grouping a human uses to keep a
        # long session navigable. An explicit blank clears them.
        if tags_given
          unless store.set_repeater_tags(id, tags)
            return with_event(busy("request updated, but the TAGS were NOT saved (store busy or unwritable) — the row keeps its previous tags, and any ws frames in this call were not attempted; retry"),
              repeater_feed(id, masked_target, "tags not saved"))
          end
        end

        # WebSocket messages handling
        ws_count = ws_msgs.try(&.size)
        if ws_msgs && !store.update_repeater_ws_messages(id, ws_msgs)
          # That write opens with `DELETE FROM ws_messages`, so a rollback leaves the session
          # on its PREVIOUS frames — reporting a `ws_out_message_count` for it would send the
          # old bytes on the next send while the caller believed the new ones were stored.
          return with_event(busy("request updated, but the WS FRAMES were NOT saved (store busy or unwritable) — the session still holds its previous frames; retry"),
            repeater_feed(id, masked_target, "ws frames not saved"))
        end

        summary = repeater_summary(request)

        with_event(Result.new(JSON.build { |j|
          j.object do
            j.field "id", id
            j.field "name", name || ""
            j.field "target", masked_target
            j.field "summary", summary
            j.field "position", existing.position
            emit_auto_refresh_disarmed(j, disarmed)
            repeater_tui_index(id).try { |n| j.field "tui_index", n }
            j.field "ws_out_message_count", ws_count if ws_count
            # The write door `create_repeater`'s notice would otherwise leave open: this tool
            # replaces the stored request wholesale, so a session created well-formed can
            # become unterminated here and nothing else on this reply would say so.
            emit_head_unterminated(j, CLI::Run.unterminated_head?(request.to_slice,
              ws_http_only: ws_http_only, http2: http2 || http3))
            emit_placeholder_warning(j, request)
            emit_secrets_masked(j, request, masked_request, target, masked_target)
            # `flow_id` is unchanged by this write, and it is not a label: the TUI turns it
            # into `RepeaterView#evidence?`, which suppresses `$NAME` expansion because a
            # capture's `$filter` is a byte and not a reference. Once these bytes are no
            # longer the flow's, that reading is wrong — so the row is reported as what it
            # now IS rather than left advertising a provenance none of its bytes have.
            # Clearing the column outright needs a store change (`update_repeater` does not
            # write `flow_id` at all); until then the disagreement is stated, not hidden.
            if (fid = existing.flow_id) && String.new(existing.request) != request
              j.field "flow_id", fid
              j.field "derived_from_flow_note", Repeater::DraftMarkers.derived_from_flow_note(id, fid)
            end
          end
        }), repeater_feed(id, name.try(&.presence) || masked_target))
      rescue ex : Gori::Error
        # Argument parsing, before the write. The session id is not on this path's sentence:
        # a refused frame list has not touched the row.
        Result.new(ex.message || "invalid repeater arguments", is_error: true)
      end

      @[Tool("delete_repeater", gated: true, agent_action: true, permission: "write", open_world: false, feature: "repeater")]
      private def delete_repeater(h) : Result
        id = int(h, "id")
        return Result.new("missing or invalid required 'id'", is_error: true) unless id

        ordered = store.repeaters_meta
        existing = store.get_repeater(id)
        return with_event(not_found("no repeater with id #{id}"), repeater_feed(id)) unless existing

        # Read BEFORE the delete — it is the number the tab HAD, and it is the whole point of
        # echoing it: a caller that acted on "tab 6" needs the reply to name the object that
        # was actually destroyed, not `{"success":true}` and a re-listing to find out.
        was = repeater_tui_index(id, ordered)
        owners = store.link_owners(Store::LinkRefKind::Repeater, id)

        note = repeater_feed(id, existing.name.try(&.presence) || existing.target)
        return with_event(busy("repeater NOT deleted (store busy or unwritable); it is unchanged"), note) unless store.delete_repeater(id)

        # Renumber the survivors densely. `position` had no writer other than the insert, so a
        # close used to leave a gap that the next `create_repeater` collided with; now that
        # there is one, the workbench is repaired on the way out of every delete.
        rest = ordered.reject { |r| r.id == id }
        store.set_repeater_positions(rest.map(&.id))

        with_event(Result.new(JSON.build do |j|
          j.object do
            j.field "success", true
            j.field "id", id
            j.field "name", existing.name || ""
            if n = was
              j.field "was_tui_index", n
              # Only when something moved. A caller holding numbers from an earlier listing has
              # to be told they are stale — that is the failure mode this echo exists to close,
              # and staying silent would leave it believing tab 7 is still tab 7.
              j.field "note", "tab #{n} is gone; every session after it shifted down by one — " \
                              "re-read tui_index from get_repeater_context before naming a tab again" if rest.size >= n
            end
            j.field "remaining", rest.size
            emit_unlinked(j, owners)
          end
        end), note)
      end

      # How many sessions one bulk call may create. A `flow_ids` list is the OpenAPI-import
      # path's second hop, so it is legitimately long — but each seed reads a whole flow
      # (`get_flow` materialises both BLOBs) and stores its request bytes, so an unbounded list
      # is an unbounded read. Refused up front and named, never truncated: a caller that asked
      # for 400 tabs and got 100 without a word would believe its workbench is complete.
      MCP_REPEATER_BULK_MAX = 100

      # The 1-based tab order, as the reply's `order` field: what every session's number IS
      # after the write this call just made. Emitted by the tools that CHANGE the order, so a
      # caller never has to re-list to learn the numbers it must use next.
      private def emit_repeater_order(j : JSON::Builder, rows : Array(Store::RepeaterRecord)) : Nil
        j.field("order") do
          j.array do
            rows.each_with_index do |r, i|
              {id: r.id, tui_index: i + 1, name: r.name || ""}.to_json(j)
            end
          end
        end
      end

      # A session's tag column with `add` folded in and `remove` taken out.
      #
      # Removal first, so `{tags_add: "x", tags_remove: "x"}` ends with the tag rather than
      # depending on which line ran last; and the result is re-parsed rather than concatenated,
      # so the case-insensitive de-duplication is `Repeater::Tags`' and not a second copy of it
      # written here.
      private def repeater_tags_edited(current : String?, add : Array(String),
                                       remove : Array(String)) : String?
        drop = remove.map(&.downcase).to_set
        kept = Repeater::Tags.parse(current).reject { |t| drop.includes?(t.downcase) }
        Repeater::Tags.serialize(Repeater::Tags.parse((kept + add).join(' ')))
      end

      # The label the TUI derives for a session with no stored name: "METHOD /path" off the
      # first non-blank request line. Through `SubtabFilter::Subject`, which is where that
      # derivation lives for the headless surfaces — a second copy here would be a second
      # answer to "what is this tab called".
      private def repeater_derived_name(r : Store::RepeaterRecord) : String
        Repeater::SubtabFilter::Subject.summary_of(String.new(r.request))
      end

      # The `summary` every repeater tool returns (create/update_repeater, get_repeater_context).
      private def repeater_summary(request : String) : String
        Repeater::SubtabFilter::Subject.listing_summary(request)
      end

      # Id, then the short failure, then the label the strip paints. A cap then keeps
      # the outcome. The stored request is the session, not this sentence.
      private def repeater_feed(id : Int64, label : String? = nil, extra : String? = nil) : String
        head = extra ? "repeater #{id}; #{extra}" : "repeater #{id}"
        text = label.try(&.strip.presence)
        text ? "#{head} #{text}" : head
      end

      # "created 2 repeaters 4, 5; failed 1". A long selection keeps the first few
      # ids and the count.
      private def repeaters_outcome(verb : String, ids : Array(Int64), failed : String? = nil) : String
        n = ids.size
        noun = n == 1 ? "repeater" : "repeaters"
        list = feed_ids(ids)
        head = list.empty? ? "#{verb} #{n} #{noun}" : "#{verb} #{n} #{noun} #{list}"
        failed ? "#{head}; #{failed}" : head
      end

      # An empty list is an argument error before any session is named, so it stays
      # the bare failure. A list that names ids says which sessions were refused.
      private def noted_bulk_refusal(sel : Result, ids : Array(Int64)) : Result
        return sel if ids.empty?
        with_event(sel, "repeaters #{feed_ids(ids)}")
      end

      # The ids named in `key`, refused as a set when any of them is unknown.
      # Returns the ordered rows to act on, or the Result that refuses.
      #
      # Refusal comes BEFORE any write, and it NAMES the missing ids. Deleting the eight that
      # exist and reporting the ninth as skipped is a partial operation dressed as one outcome,
      # and on this tool the partial half is irreversible.
      private def repeater_bulk_selection(h, key : String) : {Array(Store::RepeaterRecord), Array(Store::RepeaterRecord)} | Result
        ids = id_list_arg(h, key)
        if ids.empty?
          return err("missing required #{key.inspect} — pass the database ids to act on " \
                     "(get_repeater_context lists them beside each tab's tui_index)",
            "INVALID_ARGUMENT", field: key)
        end
        if ids.size > MCP_REPEATER_BULK_MAX
          return noted_bulk_refusal(err("#{ids.size} ids is over the #{MCP_REPEATER_BULK_MAX}-session cap for one bulk call — " \
                                        "split it, so a short result is never mistaken for a complete one",
            "INVALID_ARGUMENT", field: key), ids)
        end
        rows = store.repeaters_mcp
        by_id = rows.index_by(&.id)
        missing = ids.reject { |i| by_id.has_key?(i) }
        unless missing.empty?
          return noted_bulk_refusal(err("no repeater with id #{missing.join(", ")} — NOTHING was changed. " \
                                        "Ids are per-project and a deleted session's id is never reissued, so re-read them " \
                                        "from get_repeater_context rather than replaying a remembered list",
            "NOT_FOUND", field: key,
            details: JSON.parse({"missing" => missing}.to_json)), ids)
        end
        {ids.map { |i| by_id[i] }, rows}
      end

      # Move one session to another place in the sub-tab strip.
      #
      # `to_index` is the 1-based chip number — the number a human says out loud — and it is
      # the one place on this surface where an index is accepted at all. That is deliberate and
      # narrow: it is a DESTINATION, not a selector. A stale `to_index` puts the tab somewhere
      # else; a stale index in `id`'s place would act on a different session entirely, which is
      # why `id` stays a database id everywhere (see `repeater_tui_index`).
      @[Tool("move_repeater", gated: true, agent_action: true, permission: "write", open_world: false, feature: "repeater")]
      private def move_repeater(h) : Result
        id = required_id(h, "id")
        note = "repeater #{id}"

        rows = store.repeaters_mcp
        from = repeater_tui_index(id, rows)
        return with_event(not_found("no repeater with id #{id}"), note) unless from

        has_to = present?(h, "to_index")
        dir_s = str(h, "direction").try(&.strip.downcase).presence

        if has_to && dir_s
          return with_event(err("pass 'to_index' or 'direction', not both — they are two answers to one question " \
                                "and choosing one silently is how a tab lands somewhere nobody asked for",
            "INVALID_ARGUMENT", field: "to_index"), note)
        end

        target =
          if has_to
            to = required_id(h, "to_index")
            # REFUSED, not clamped. A clamp would move the tab somewhere other than where the
            # call named, report success, and leave the caller's model of the strip wrong.
            unless 1 <= to <= rows.size
              return with_event(err("'to_index' #{to} is outside this workbench — tab numbers are 1-based and there " \
                                    "#{rows.size == 1 ? "is 1 session" : "are #{rows.size} sessions"} (1-#{rows.size})",
                "INVALID_ARGUMENT", field: "to_index"), note)
            end
            to.to_i32
          elsif dir_s
            step = case dir_s
                   when "up"   then -1
                   when "down" then 1
                   else             return with_event(err("invalid 'direction' (expected #{MOVE_DIRS.join("|")})",
                     "INVALID_ARGUMENT", field: "direction"), note)
                   end
            t = from + step
            if t < 1 || t > rows.size
              return with_event(err("repeater #{id} is already at the #{step < 0 ? "start" : "end"} of the workbench " \
                                    "(tab #{from} of #{rows.size})", "INVALID_ARGUMENT", field: "direction"), note)
            end
            t
          else
            return with_event(err("pass one of 'to_index' (the 1-based tab number to move it to) or " \
                                  "'direction' (#{MOVE_DIRS.join("|")})", "INVALID_ARGUMENT", field: "to_index"), note)
          end

        moved = target != from
        if moved
          ids = rows.map(&.id)
          ids.delete_at(from - 1)
          ids.insert(target - 1, id)
          unless store.set_repeater_positions(ids)
            return with_event(busy("repeater NOT moved (store busy or unwritable) — the workbench order is unchanged"), note)
          end
          rows = store.repeaters_mcp
        end

        with_event(Result.new(JSON.build do |j|
          j.object do
            j.field "id", id
            j.field "name", rows.find { |r| r.id == id }.try(&.name) || ""
            j.field "from_index", from
            j.field "to_index", target
            # A no-op placement is a SUCCESS, not an error: a caller declaring an order one
            # call at a time will land on this for every tab already in place, and refusing
            # would turn "already correct" into a failure to handle.
            j.field "moved", moved
            emit_repeater_order(j, rows)
          end
        end), "repeater #{id} tab #{from} -> #{target}")
      end

      # Seed a Repeater tab from each of several captured flows — the last hop of the
      # OpenAPI/HAR path. `import_flows{kind:"oas"}` already parses the spec AND joins
      # `servers[0].url` with each operation path, so the base-path assembly a caller would
      # otherwise do by hand is work the importer has already done; what was missing was a way
      # to turn the resulting flows into tabs without one call each.
      #
      # Every flow is checked to EXIST before the first insert (`flow_row`, the row-only probe
      # — `get_flow` materialises both BLOBs and is read one flow at a time inside the loop, so
      # a long list never holds every response in memory at once).
      @[Tool("create_repeaters", gated: true, agent_action: true, permission: "write", open_world: false, destructive: false, feature: "repeater")]
      private def create_repeaters(h) : Result
        flow_ids = id_list_arg(h, "flow_ids")
        if flow_ids.empty?
          return err("missing required 'flow_ids' — pass the captured flow ids to seed from " \
                     "(list_history returns them; after import_flows, filter with query \"src:import\")",
            "INVALID_ARGUMENT", field: "flow_ids")
        end
        if flow_ids.size > MCP_REPEATER_BULK_MAX
          return with_event(err("#{flow_ids.size} flows is over the #{MCP_REPEATER_BULK_MAX}-session cap for one bulk call — " \
                                "split it, so a short result is never mistaken for a complete one",
            "INVALID_ARGUMENT", field: "flow_ids"), "flows #{feed_ids(flow_ids)}")
        end
        missing = flow_ids.reject { |fid| store.flow_row(fid) }
        unless missing.empty?
          return with_event(err("no flow with id #{missing.join(", ")} — NOTHING was created. Check list_history " \
                                "(a pruned or cleared flow is gone, and its id can come back on a different flow)",
            "NOT_FOUND", field: "flow_ids",
            details: JSON.parse({"missing" => missing}.to_json)), "flows #{feed_ids(flow_ids)}")
        end

        if pending = bulk_exec_approval(flow_ids)
          return pending
        end

        keep_request_line = bool_arg(h, "keep_request_line", false)
        # An empty affix renames nothing, so it is absent: storing it would freeze the derived
        # label as a fixed name (a schema-filling client sends "" for what it leaves alone).
        name_prefix = str(h, "name_prefix").try { |v| v.empty? ? nil : Env.mask_secrets(v) }
        tags = present?(h, "tags") ? repeater_tags_arg(h) : nil

        created = [] of {Int64, Int64, String?, Bool, Int32, Array(String)}
        failed = [] of {Int64, String}
        pos = store.next_repeater_position

        flow_ids.each do |fid|
          flow = store.get_flow(fid)
          # It existed a moment ago; a peer can still delete between the sweep and here. Named
          # rather than silently short, like every other per-id outcome in this reply.
          next failed << {fid, "flow disappeared before it could be seeded"} unless flow

          seed = seed_from_flow(flow, fid, keep_request_line, seed_ws_messages: true)
          # The `create_repeater` gate, per flow: a capture can carry a `§v¦exec:…§` too (an
          # imported HAR), and a session holding one is a command the operator's send can run.
          # Refuses only while the group is off: `bulk_exec_approval` has asked already.
          if (commands = marker_commands(seed.request)) && (denied = exec_refusal(commands))
            next failed << {fid, "its request holds a §…§ chain that runs a local command: #{denied.text}"}
          end
          id = store.insert_repeater(
            target: seed.target,
            request: seed.request.to_slice,
            http2: seed.http2 && !seed.http3,
            http3: seed.http3,
            auto_cl: true,
            flow_id: fid,
            position: pos,
            sni: Repeater::FlowRequest.seed_sni(flow) # as `create_repeater{flow_id}` seeds it
          )
          next failed << {fid, "store busy or unwritable"} if id == 0
          # Saturating, for the same reason `next_repeater_position` saturates: a base already
          # at `Int32::MAX` (a poisoned `create_repeater{position}`) would otherwise overflow
          # this `Int32` on the second insert of the batch and abort mid-loop, leaving the
          # rows already committed unreported.
          pos = pos < Int32::MAX ? pos + 1 : Int32::MAX

          # Named off the bytes just stored, not off a re-read of the row: the round trip
          # would answer the same thing and cost a query, and it would have to assert the row
          # it just inserted is there.
          #
          # Each write answers whether it committed, and one that did not is NAMED on the row
          # (`unsaved`) rather than reported as saved — `create_repeater` and the CLI check the
          # same three. The session itself did commit, so it stays under `created`.
          name = name_prefix.try { |pre| "#{pre}#{Repeater::SubtabFilter::Subject.summary_of(seed.request)}" }
          unsaved = [] of String
          if name && !store.set_repeater_name(id, name)
            unsaved << "name"
            name = nil
          end
          unsaved << "tags" if tags && !store.set_repeater_tags(id, tags)
          if (msgs = seed.ws_messages) && !msgs.empty? && !store.update_repeater_ws_messages(id, msgs)
            unsaved << "ws_messages"
          end
          created << {fid, id, name, seed.rewrote_request_line,
                      seed.notice_rows_dropped, unsaved}
        end

        rows = store.repeaters_mcp
        created_ids = created.map(&.[1])
        failed_note = failed.empty? ? nil : "failed #{failed.size}"
        jump = created.size == 1 && store.flow_row(created[0][0]) ? created[0][0] : nil
        with_event(Result.new(JSON.build do |j|
          j.object do
            j.field "created_count", created.size
            j.field("created") do
              j.array do
                created.each do |(fid, id, name, rewrote, dropped, unsaved)|
                  j.object do
                    j.field "flow_id", fid
                    j.field "id", id
                    j.field "name", name || ""
                    repeater_tui_index(id, rows).try { |n| j.field "tui_index", n }
                    j.field "request_line_rewritten", true if rewrote
                    j.field "ws_notice_rows_dropped", dropped if dropped > 0
                    unless unsaved.empty?
                      j.field "unsaved", unsaved
                      j.field "unsaved_note", "the session committed but these did not (store busy or unwritable) — " \
                                              "set them with update_repeater"
                    end
                  end
                end
              end
            end
            unless failed.empty?
              j.field("failed") do
                j.array do
                  failed.each { |(fid, why)| j.object { j.field "flow_id", fid; j.field "reason", why } }
                end
              end
              j.field "note", "#{failed.size} of #{flow_ids.size} flows produced no session — the ones " \
                              "listed under created DID commit, so retry only the failed ids"
            end
            j.field "tags", tags if tags
          end
        end), repeaters_outcome("created", created_ids, failed_note), jump)
      rescue ex : Gori::Error
        Result.new(ex.message || "invalid repeater arguments", is_error: true)
      end

      # One card naming every command the flows of a bulk call bring, before any session is made:
      # "Allow once" lifts `exec` for the whole call, and a flow that needs no card would be
      # seeded again by the retry.
      private def bulk_exec_approval(flow_ids : Array(Int64)) : Result?
        return nil unless approval_asks.includes?("exec")
        commands = flows_commands(flow_ids)
        commands.is_a?(String) ? exec_refusal(commands) : commands
      end

      # Delete several sessions by database id.
      #
      # `ids` only — never a filter. The set a caller SAW and the set this destroys are then
      # the same set, which a filter evaluated here could not promise: it would match whatever
      # the workbench holds now, and a session created since the listing would be deleted
      # without ever having been read. Narrow the listing (`get_repeater_context{filter}`),
      # then pass the ids it returned.
      @[Tool("delete_repeaters", gated: true, agent_action: true, permission: "write", open_world: false, feature: "repeater")]
      private def delete_repeaters(h) : Result
        sel = repeater_bulk_selection(h, "ids")
        return sel if sel.is_a?(Result)
        targets, rows = sel

        unless bool_arg(h, "confirm", false)
          n = targets.size
          return with_event(err("refusing to delete #{n} repeater session#{n == 1 ? "" : "s"} without confirm:true — " \
                                "this cannot be undone: a session's request bytes, its stored WebSocket frames and any " \
                                "issue link pointing at it go with it",
            "CONFIRM_REQUIRED", field: "confirm",
            details: JSON.parse({"repeaters" => n, "ids" => targets.map(&.id)}.to_json)),
            "repeaters #{feed_ids(targets.map(&.id))} not deleted")
        end

        deleted = [] of {Int64, String?, Int32?, Array({Store::LinkOwnerKind, Int64})}
        failed = [] of Int64
        targets.each do |r|
          was = repeater_tui_index(r.id, rows)
          owners = store.link_owners(Store::LinkRefKind::Repeater, r.id)
          if store.delete_repeater(r.id)
            deleted << {r.id, r.name, was, owners}
          else
            failed << r.id
          end
        end

        gone = deleted.map { |(id, _, _, _)| id }.to_set
        survivors = rows.reject { |r| gone.includes?(r.id) }
        # Renumber once, after the whole batch: renumbering per delete would make every
        # `was_tui_index` above relative to a different strip.
        store.set_repeater_positions(survivors.map(&.id))
        survivors = store.repeaters_mcp
        failed_note = failed.empty? ? nil : "failed #{feed_ids(failed)}"

        with_event(Result.new(JSON.build do |j|
          j.object do
            j.field "deleted_count", deleted.size
            j.field("deleted") do
              j.array do
                deleted.each do |(id, name, was, owners)|
                  j.object do
                    j.field "id", id
                    j.field "name", name || ""
                    j.field "was_tui_index", was if was
                    emit_unlinked(j, owners)
                  end
                end
              end
            end
            unless failed.empty?
              j.field "failed" { j.array { failed.each { |id| j.number id } } }
              j.field "note", "#{Gori.plural(failed.size, "session")} could NOT be deleted " \
                              "(store busy or unwritable) and #{failed.size == 1 ? "is" : "are"} unchanged; " \
                              "the ones under deleted are gone — retry only the failed ids"
            end
            j.field "remaining", survivors.size
            emit_repeater_order(j, survivors)
          end
        end), repeaters_outcome("deleted", deleted.map { |(rid, _, _, _)| rid }, failed_note))
      rescue ex : Gori::Error
        Result.new(ex.message || "invalid repeater arguments", is_error: true)
      end

      # Re-label several sessions at once: tags and name affixes, nothing else.
      #
      # LABELS ONLY, by design. `update_repeater` is the one that writes request bytes, target,
      # transport flags and WebSocket frames — a bulk tool that could reach those would let one
      # call change what many sessions PUT ON THE WIRE, and no per-id report makes that
      # reviewable. Everything this writes is a caption the strip paints.
      @[Tool("update_repeaters", gated: true, agent_action: true, permission: "write", open_world: false, feature: "repeater")]
      private def update_repeaters(h) : Result
        sel = repeater_bulk_selection(h, "ids")
        return sel if sel.is_a?(Result)
        targets, _rows = sel
        named = "repeaters #{feed_ids(targets.map(&.id))}"

        has_set = present?(h, "tags_set")
        set_tags = has_set ? repeater_tags_arg(h, "tags_set") : nil
        add = Repeater::Tags.parse(str(h, "tags_add").try { |t| Env.mask_secrets(t) })
        remove = Repeater::Tags.parse(str(h, "tags_remove").try { |t| Env.mask_secrets(t) })
        if has_set && !(add.empty? && remove.empty?)
          return with_event(err("pass 'tags_set' or 'tags_add'/'tags_remove', not both — one replaces the tag set " \
                                "and the others edit it, and applying both in some order is a rule nobody could predict",
            "INVALID_ARGUMENT", field: "tags_set"), named)
        end
        # "" is absent, as in create_repeaters: an empty affix would only materialise the label.
        prefix = str(h, "name_prefix").try { |v| v.empty? ? nil : Env.mask_secrets(v) }
        suffix = str(h, "name_suffix").try { |v| v.empty? ? nil : Env.mask_secrets(v) }
        renaming = !(prefix.nil? && suffix.nil?)

        unless has_set || renaming || !add.empty? || !remove.empty?
          return with_event(err("nothing to change — pass at least one of tags_set, tags_add, tags_remove, " \
                                "name_prefix, name_suffix",
            "INVALID_ARGUMENT", field: "tags_add"), named)
        end

        updated = [] of {Int64, String?, String?, Bool}
        failed = [] of {Int64, String}

        targets.each do |r|
          new_tags = if has_set
                       set_tags
                     elsif add.empty? && remove.empty?
                       r.tags
                     else
                       repeater_tags_edited(r.tags, add, remove)
                     end

          # A row with no stored name shows a label DERIVED from its request line. Affixing to
          # that materialises it as a stored name, which is a real change — the caption stops
          # tracking the request — so those ids are named in the reply rather than left to be
          # noticed later.
          materialised = renaming && r.name.nil?
          new_name = renaming ? "#{prefix}#{r.name || repeater_derived_name(r)}#{suffix}" : r.name

          if new_tags != r.tags && !store.set_repeater_tags(r.id, new_tags)
            next failed << {r.id, "tags not saved (store busy or unwritable); the session is unchanged"}
          end
          if renaming && !store.set_repeater_name(r.id, new_name)
            next failed << {r.id, "name not saved (store busy or unwritable); any tag change in this call DID commit"}
          end
          updated << {r.id, new_name, new_tags, materialised}
        end

        rows = store.repeaters_mcp
        updated_ids = updated.map(&.[0])
        failed_note = failed.empty? ? nil : "failed #{feed_ids(failed.map(&.[0]))}"
        with_event(Result.new(JSON.build do |j|
          j.object do
            j.field "updated_count", updated.size
            j.field("updated") do
              j.array do
                updated.each do |(id, name, tags, materialised)|
                  j.object do
                    j.field "id", id
                    repeater_tui_index(id, rows).try { |n| j.field "tui_index", n }
                    j.field "name", name || ""
                    j.field "tags", tags || ""
                    j.field "name_materialised", true if materialised
                  end
                end
              end
            end
            if (mats = updated.count { |(_, _, _, m)| m }) > 0
              j.field "name_materialised_note",
                "#{Gori.plural(mats, "session")} had no stored name, so the affix was applied to the " \
                "label gori derives from the request line and that label is now STORED — it no longer " \
                "follows the request if you edit it"
            end
            unless failed.empty?
              j.field("failed") do
                j.array do
                  failed.each { |(id, why)| j.object { j.field "id", id; j.field "reason", why } }
                end
              end
              j.field "note", "#{failed.size} of #{targets.size} sessions were not updated — the ones under " \
                              "updated DID commit, so retry only the failed ids"
            end
          end
        end), repeaters_outcome("updated", updated_ids, failed_note))
      rescue ex : Gori::Error
        Result.new(ex.message || "invalid repeater arguments", is_error: true)
      end

      # The tools/list schemas for the Repeater tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_repeater_tools(j : JSON::Builder) : Nil
        return unless @allow_actions

        tool j, "saml_attacks",
          "Signature-bypass variants of the SAMLResponse in a captured form POST (signature " \
          "removal, signature wrapping, NameID comment). No key is needed or forged. Without " \
          "`attack`: {items:[{name, applies, note}]}. With it, saves that variant as a repeater " \
          "session and replies like create_repeater; send it with send_request{repeater_id}. " \
          "Assertions expire, so capture a fresh login first." do |s|
          s.field "flow_id", intprop("the captured POST to the service provider"), required: true
          s.field "attack", enumprop("the variant to save", Gori::Saml::ATTACK_NAMES)
          s.field "name_id", strprop("user to name in the forged assertion (default: the original)")
        end

        tool j, "create_repeater",
          "Create a repeater session from target + request (or curl), flow_id or issue_id. " \
          "Reply: 'id' (the database id every tool takes) and 'tui_index' (the TUI chip number " \
          "the operator says). For many flows use create_repeaters." do |s|
          s.field "target", strprop("absolute target URL (scheme+host+optional port); $ENV tokens resolve on each send")
          s.field "curl", strprop("a curl command to build the request (and target/http2/http3) from; ignored transport flags are listed in curl_notes. Exclusive with request/request_base64")
          s.field "request", strprop("raw HTTP request, stored byte-for-byte, never repaired or refused. A head missing its blank-line terminator is kept and flagged head_unterminated:true")
          s.field "request_base64", strprop("the raw request as base64, byte-exact (binary, non-UTF-8). Overrides 'request'")
          s.field "http2", boolprop("use HTTP/2 (default false)")
          s.field "http3", boolprop("use HTTP/3 (default false)")
          s.field "auto_content_length", boolprop("auto-calculate Content-Length header (default true)")
          s.field "flow_id", intprop("original flow id this repeater stems from")
          s.field "keep_request_line", boolprop("flow_id/issue_id: keep an absolute-form request line (GET http://h/p) instead of rewriting it to origin-form (default false). The rewrite is PERMANENT; `request_line_rewritten:true` reports it")
          s.field "issue_id", intprop("issue id to populate target/request/messages from")
          s.field "position", intprop("0-based index to insert at, clamped (default: append)")
          s.field "sni", strprop("TLS SNI override")
          s.field "name", strprop("custom tab name")
          s.field "tags", strprop("tags, space- or comma-separated (filter: get_repeater_context{filter:\"tag:x\"})")
          s.field "ws_out_messages", ws_out_messages_prop
          s.field "ws_keep_key", boolprop("WebSocket: send this session's own Sec-WebSocket-Key instead of a fresh one (default false)")
          s.field "tls_preset", strprop("ClientHello fingerprint stored for this session's sends: #{Settings::TLS_PRESET_NAMES.join(" | ")}. Approximate, NOT byte-exact JA3; https only")
          s.field "ws_http_only", boolprop("WebSocket: send the handshake as plain HTTP, reading the 101 as the response (default false)")
        end

        tool j, "update_repeater",
          "Update a repeater session by database id (any field below). To change part of the request pass " \
          "method/path/headers/remove_headers/body*; the rest, credentials included, stays as stored. " \
          "Bulk re-label: update_repeaters." do |s|
          s.field "id", intprop("repeater DATABASE id ('id'), not the TUI chip number ('tui_index')"), required: true
          s.field "target", strprop("absolute target URL; $ENV tokens resolve on each send")
          s.field "method", strprop("replace the method")
          s.field "path", strprop("replace the path and query")
          s.field "headers", header_map_prop("headers to set or add; the others stay")
          s.field "remove_headers", strarrprop("header names to drop")
          s.field "body", strprop("replace the body (Content-Length follows while auto_content_length is on)")
          s.field "body_base64", strprop("binary body, base64; overrides body")
          s.field "request", strprop("the WHOLE raw HTTP request instead of the edits above, stored byte-for-byte. Refused if it would replace a stored credential with gori's [REDACTED] mask")
          s.field "request_base64", strprop("the whole raw request as base64, byte-exact. Overrides 'request'")
          s.field "http2", boolprop("use HTTP/2")
          s.field "http3", boolprop("use HTTP/3")
          s.field "auto_content_length", boolprop("auto-calculate Content-Length")
          s.field "sni", strprop("TLS SNI override")
          s.field "name", strprop("custom tab name")
          s.field "tags", strprop("free-text tags; empty string clears them")
          s.field "ws_out_messages", ws_out_messages_prop
          s.field "ws_keep_key", boolprop("WebSocket: send this session's own Sec-WebSocket-Key instead of a fresh one")
          s.field "tls_preset", strprop("ClientHello fingerprint (#{Settings::TLS_PRESET_NAMES.join(" | ")}); \"\" clears it")
          s.field "ws_http_only", boolprop("WebSocket: send the handshake as plain HTTP")
        end

        tool j, "delete_repeater",
          "Delete a repeater session by database id; the reply names it (id, name, " \
          "was_tui_index). Later tabs shift down, so earlier-read tab numbers go stale." do |s|
          s.field "id", intprop("repeater DATABASE id, not the TUI chip number"), required: true
        end

        tool j, "move_repeater",
          "Reorder a repeater session in the TUI tab strip. Exactly one of to_index / direction. " \
          "The reply has the full new order with each tui_index." do |s|
          s.field "id", intprop("repeater DATABASE id of the session to move"), required: true
          s.field "to_index", intprop("1-based destination tab NUMBER; out of range is refused, not clamped")
          s.field "direction", enumprop("move one place: up toward tab 1, down toward the end; refused at that end", MOVE_DIRS)
          s.requires_one_of "to_index", "direction"
        end

        tool j, "create_repeaters",
          "Create one repeater session per captured flow, appended in order (e.g. after " \
          "import_flows, ids from list_history{query:\"src:import\"}). All flows are checked " \
          "before any is created. For one tab or raw bytes use create_repeater." do |s|
          s.field "flow_ids", id_list_prop("captured flow ids, in tab order (or a comma list). At most #{MCP_REPEATER_BULK_MAX}"), required: true
          s.field "name_prefix", strprop("prepend to each derived name (\"METHOD /path\")")
          s.field "tags", strprop("tags for every new session")
          s.field "keep_request_line", boolprop("keep absolute-form request lines (default false; see create_repeater)")
        end

        tool j, "delete_repeaters",
          "Delete several repeater sessions by database id; irreversible. Ids only, never a " \
          "filter (get them from get_repeater_context{filter}). Any unknown id refuses the whole " \
          "call, nothing deleted." do |s|
          s.field "ids", id_list_prop("repeater DATABASE ids (or a comma list). At most #{MCP_REPEATER_BULK_MAX}"), required: true
          s.field "confirm", boolprop("must be true to delete; otherwise refused with the count"), required: true
        end

        tool j, "update_repeaters",
          "Re-label several repeater sessions: tags and name affixes only (update_repeater " \
          "edits the rest). Any unknown id refuses the whole call, nothing changed." do |s|
          s.field "ids", id_list_prop("repeater DATABASE ids (or a comma list). At most #{MCP_REPEATER_BULK_MAX}"), required: true
          s.field "tags_set", strprop("replace the tags (\"\" clears). Exclusive with tags_add/tags_remove")
          s.field "tags_add", strprop("add tags to the existing ones")
          s.field "tags_remove", strprop("remove these tags")
          s.field "name_prefix", strprop("prepend to each name (an unnamed session's derived label is stored first; the reply lists those)")
          s.field "name_suffix", strprop("append to each name")
        end
      end
    end
  end
end
