require "digest/sha256"
require "uri"
require "./store"
require "./env"
require "./url"
require "./filter_ast"
require "./proxy/codec/http1"
require "./repeater/flow_request"

module Gori
  # Frozen issue evidence (#1038): the exact bytes that proved a finding at a point in time,
  # taken FROM a mutable workbench object and kept where nothing on the workbench can reach
  # them again.
  #
  # Tags and Collections say how a session is organised, entity links say what is RELATED to
  # an issue, a retest says how to run the check again — and none of those keeps the
  # material the same. A linked Repeater tab's next send replaces its response; a linked
  # History flow is one retention sweep from gone; a stale link keeps the reference and
  # loses the bytes. This module builds the copy (`Snapshot`) from either live source, and
  # `Store#freeze_evidence` writes it in one transaction with the link.
  #
  # The copy carries its own provenance — source kind and id, the moment it was taken, and
  # a SHA-256 of what was stored — so a report can say what it was handed even after the
  # source is gone. Nothing here resolves back through the source.
  module Evidence
    # Ceiling on what one project's frozen evidence may hold, summed over `bytes`. Bodies
    # are already capture-capped per flow, so this bounds the COUNT of large snapshots, not
    # any one of them; `Store#freeze_evidence` refuses past it rather than evicting — an
    # eviction would be a retention sweep over the one table that exists to be exempt.
    QUOTA_BYTES = 256_i64 * 1024 * 1024

    # Above this a freeze is CONFIRMED with its byte cost shown, below it the copy just
    # happens. Most exchanges are a few KiB and asking about each would train the operator
    # to answer without reading; a multi-MiB download is the case the question is for.
    LARGE_BYTES = 1_i64 * 1024 * 1024

    # What a freeze writes — every fact the row keeps, computed ONCE here so the store, the
    # confirm dialog ("this will cost 3.2MB") and the toast all describe the same copy.
    #
    # `request_head`/`response_head` are the heads AS THE SOURCE HOLDS THEM, bodies likewise
    # (still chunked/compressed, P7); the viewer decodes for display the way every other pane
    # does. For a captured flow that is the wire form. For a Repeater tab it is the tab's
    # SAVED request — `$KEY` bindings unexpanded, no Authorize-slot overlay, exactly what
    # `repeaters.request` holds, because the tab keeps no request-as-sent — beside the last
    # response the store holds for it. The hashes cover these stored bytes.
    record Snapshot,
      source_kind : Store::LinkRefKind,
      source_id : Int64,
      method : String,
      url : String,
      protocol : String?,
      status : Int32?,
      duration_us : Int64?,
      error : String?,
      request_head : Bytes,
      request_body : Bytes?,
      response_head : Bytes?,
      response_body : Bytes?,
      request_truncated : Bool = false,
      response_truncated : Bool = false,
      request_drifted : Bool = false do
      def request_truncated? : Bool
        @request_truncated
      end

      def response_truncated? : Bool
        @response_truncated
      end

      # The request and the response in this copy are NOT one exchange: the source is a
      # Repeater tab whose saved request was edited after the stored response arrived. See
      # `Evidence.from_repeater` for how it is decided and `DRIFT_REFUSAL` for what the
      # surfaces do about it. Always false for a captured flow, whose two halves are one row
      # written once.
      def request_drifted? : Bool
        @request_drifted
      end

      # SHA-256 over head + body, exactly the bytes the row stores. Computed on demand —
      # a snapshot built only to show its byte cost in a confirm never pays for it.
      def request_sha256 : String
        Evidence.sha256(@request_head, @request_body)
      end

      # nil when there is no response at all (a send that errored before one arrived, a
      # pending flow), so a reader can tell "hashed to nothing" from "nothing to hash".
      def response_sha256 : String?
        head = @response_head
        return nil if head.nil? && @response_body.nil?
        Evidence.sha256(head || Bytes.empty, @response_body)
      end

      # What the row costs against QUOTA_BYTES: the four blobs. Text columns are noise
      # beside them and are not counted.
      def bytes : Int64
        @request_head.size.to_i64 + (@request_body.try(&.size) || 0) +
          (@response_head.try(&.size) || 0) + (@response_body.try(&.size) || 0)
      end

      # Has the source ever produced a response? A request-only copy is refused at the
      # surface for a Repeater (see `from_repeater`), but a captured flow that errored is
      # still evidence of the error and freezes with `error` set.
      def response? : Bool
        !@response_head.nil? || !@response_body.nil?
      end
    end

    # A FROZEN row read back as the copy it is. The stored bytes and provenance ARE a
    # snapshot — `freeze_evidence` wrote one — so the read-only viewer can hold a single
    # shape whether it was handed a persisted row or a live exchange, and the hashes it
    # shows for a frozen row still come from the row (`IssueEvidenceMeta`), never recomputed
    # here. Nothing resolves back through the source; this is a projection of the copy.
    def self.to_snapshot(ev : Store::IssueEvidence) : Snapshot
      m = ev.meta
      Snapshot.new(
        source_kind: m.source_kind,
        source_id: m.source_id,
        method: m.method,
        url: m.url,
        protocol: m.protocol,
        status: m.status,
        duration_us: m.duration_us,
        error: m.error,
        request_head: ev.request_head,
        request_body: ev.request_body,
        response_head: ev.response_head,
        response_body: ev.response_body,
        request_truncated: m.request_truncated?,
        response_truncated: m.response_truncated?,
      )
    end

    # Which link kinds a snapshot can be taken from. A fuzz or miner session has no single
    # exchange — it is a template plus a run — so those links stay live-only.
    def self.freezable?(kind : Store::LinkRefKind) : Bool
      kind.flow? || kind.repeater?
    end

    # A captured flow, as History holds it. The flow's OWN facts (status, timing, protocol,
    # error, truncation flags) travel with the bytes rather than being re-derived from the
    # head, so an h2 flow keeps `HTTP/2` and an errored flow keeps its error string.
    def self.from_flow(d : Store::FlowDetail) : Snapshot
      row = d.row
      Snapshot.new(
        source_kind: Store::LinkRefKind::Flow,
        source_id: row.id,
        method: row.method,
        url: row.url,
        protocol: d.http_version,
        status: row.status,
        duration_us: row.duration_us,
        error: d.error,
        request_head: d.request_head,
        request_body: d.request_body,
        response_head: d.response_head,
        response_body: d.response_body,
        request_truncated: d.request_body_truncated?,
        response_truncated: d.response_body_truncated?,
      )
    end

    # A Repeater tab's saved request and the last response the STORE holds for it. nil when
    # the tab has never been sent — there is no exchange to freeze, and a request-only row
    # labelled as evidence of a response that never happened is exactly the misleading
    # artefact this feature exists to prevent. The caller says so and leaves the tab alone.
    #
    # Two facts about that pairing, both consequences of the `repeaters` row's shape and
    # named in the docs: the TUI and CLI persist a response only for a SUCCESSFUL send, so
    # after a failed re-send the copy carries the last good response (the pane shows the
    # error, the row does not); and the request is the tab's CURRENT saved text, so a request
    # edited since that send freezes beside the response of the earlier one.
    #
    # The second of those is the one case that breaks the feature's own promise — one
    # exchange — so it is DETECTED rather than only documented (#1038). `response_request_sha256`
    # (Schema V28) is the digest of the request that produced the stored outcome; when it is
    # present and disagrees with the request the row holds now, `request_drifted` is set and
    # every surface says so before writing a copy.
    #
    # Computed past the never-sent guard, so it covers an ERRORED send as well as a response:
    # "these bytes could not be delivered" is a claim about the request that was sent, and an
    # edit since makes it as wrong as a mispaired 200 would be.
    #
    # A NULL digest leaves it FALSE. That is a response persisted before V28 (or by a gori
    # that did not record it), and "not recorded" is not evidence of a mismatch — an unknown
    # must not be reported as one. For those rows the old rule still stands: freeze right
    # after the send that proved the finding, which is when the two agree.
    #
    # The request is one wire blob (`repeaters.request`, head and body together); it is
    # split at the blank line the way `Env.split_head_body` splits it, tolerating a
    # bare-LF head, and the head KEEPS its terminator — the shape `flows.request_head`
    # has, so the viewer and the hash treat both sources alike. The start line is read
    # leniently for the same reason, and filed as the Repeater's History row files it (#1423).
    def self.from_repeater(rec : Store::RepeaterRecord) : Snapshot?
      resp_head = rec.response_head
      return nil if resp_head.nil? && rec.response_error.nil?
      boundary = Env.head_body_boundary(rec.request)
      req_head = rec.request[0, boundary]
      body_size = rec.request.size - boundary
      req_body = body_size > 0 ? rec.request[boundary, body_size] : nil
      method, target, version = FlowMapper.authored_request(req_head, http2: repeater_field_framed?(rec))
      # MCP's save-as-repeater path persists an errored send as an EMPTY head, and an empty
      # head is "no response", not a response of zero bytes.
      resp_head = nil if resp_head && resp_head.empty?
      status = resp_head.try { |h| Proxy::Codec::Http1.parse_response_head(h).status }
      status = nil if status == 0
      Snapshot.new(
        source_kind: Store::LinkRefKind::Repeater,
        source_id: rec.id,
        method: method.empty? ? "?" : method,
        url: repeater_url(rec.target, target),
        protocol: repeater_protocol(rec, version),
        status: status,
        duration_us: rec.response_duration_us,
        error: rec.response_error,
        request_head: req_head,
        request_body: req_body,
        response_head: resp_head,
        response_body: resp_head ? rec.response_body : nil,
        request_drifted: drifted?(rec),
      )
    end

    # HTTP/3 wins over HTTP/2. A stored version token is kept only when the row is neither.
    private def self.repeater_protocol(rec : Store::RepeaterRecord, version : String) : String?
      return "HTTP/3" if rec.http3?
      return "HTTP/2" if rec.http2?
      version.empty? ? nil : version
    end

    private def self.repeater_field_framed?(rec : Store::RepeaterRecord) : Bool
      rec.http2? || rec.http3?
    end

    # Does the row's request still hash to the one that produced its stored outcome? Over
    # `rec.request` whole, which is head + body as `from_repeater` splits them — the same
    # bytes, and therefore the same digest, as the Snapshot's own `request_sha256`.
    #
    # An absent or empty digest is NOT RECORDED and answers false: a pre-V28 response, and
    # an unknown must not be reported as a mismatch.
    def self.drifted?(rec : Store::RepeaterRecord) : Bool
      sent = rec.response_request_sha256
      return false if sent.nil? || sent.empty?
      sent != request_digest(rec.request)
    end

    # What the headless surfaces refuse a DRIFTED Repeater snapshot with (#1038), beside
    # `snapshot_for`'s other refusal sentences so the three surfaces say one thing. The TUI
    # asks instead of refusing — it has a modal and an operator looking at the tab — but the
    # FACT it states is this one.
    #
    # The fix comes first and is the same on every surface (send the tab again); the override
    # is named per surface because a flag and a JSON field are not interchangeable, and a
    # sentence that offered both would be wrong on both.
    DRIFT_REFUSAL = "the tab's request was edited after this response was received, so the copy " \
                    "would pair the edited request with the older response"

    # nil when there is nothing to refuse — not a drifted snapshot, or the caller said to
    # freeze it anyway. `override` is the surface's own spelling of that permission.
    def self.drift_refusal(snap : Snapshot, allow_drift : Bool, override : String) : String?
      return nil if allow_drift || !snap.request_drifted?
      "#{DRIFT_REFUSAL} — send the tab again, or pass #{override} to freeze the edited " \
      "request beside the old response"
    end

    # The digest `update_repeater_response` stores beside a response and `from_repeater`
    # compares the tab's current request against. Over the SAVED request bytes — what
    # `repeaters.request` holds — and deliberately NOT over the wire: `Repeater::Sender#wire`
    # expands `$NAME` bindings and overlays the active session slot, so a wire digest would
    # differ from the stored request on every tab that uses either and call all of them
    # drifted. Same hash as `Snapshot#request_sha256`, which is what makes the comparison
    # meaningful at all.
    def self.request_digest(request : Bytes) : String
      sha256(request, nil)
    end

    # The snapshot for a live ref, or the sentence that says why there is none — the shared
    # answer for the headless surfaces (`gori run evidence freeze`, MCP `freeze_evidence`),
    # which refuse by name where the TUI toasts. A String, not a raise: none of these is an
    # error in the program, each is a fact about the project.
    def self.snapshot_for(store : Store, kind : Store::LinkRefKind, id : Int64) : Snapshot | String
      case kind
      when .flow?
        d = store.get_flow(id)
        return "no flow with id #{id} — it may have been pruned" unless d
        # A Pending flow has no exchange yet: the response is still in flight and will land
        # on this same row a moment later, so a copy taken now would say "no response" about
        # a request that got one — the Repeater's never-sent refusal, one source over.
        if d.row.state.pending?
          return "flow ##{id} has no response yet — wait for it to complete, then freeze the exchange"
        end
        from_flow(d)
      when .repeater?
        rec = store.get_repeater_full(id)
        return "no repeater with id #{id}" unless rec
        from_repeater(rec) || "repeater ##{id} has never been sent — send it first, then freeze the exchange"
      else
        "only a flow or a repeater exchange can be frozen (#{kind.label} sessions have no single exchange)"
      end
    end

    # `https://a.test/login` from a tab's target and its request-line target. An
    # absolute-form request target already IS the URL; an origin-form one is appended to the
    # ORIGIN the tab dials — `{scheme, host, port}` as `FlowRequest.parse_target` reads them,
    # not the target string verbatim, because the sender ignores any path typed there and a
    # tab whose target reads `https://a.test/api` still sends `GET /login` to `/login`;
    # the host as the tab spells it, since a duplicate of this copy dials it again;
    # anything else (`*`, an authority-form CONNECT) is shown beside it rather than glued on.
    def self.repeater_url(target_field : String, target : String) : String
      return target if Url.absolute_form?(target)
      scheme, host, port = Repeater::FlowRequest.parse_target(target_field)
      spelled = Repeater::FlowRequest.authority(scheme, Repeater::FlowRequest.spelled_host(target_field), port)
      origin = host.empty? ? target_field : "#{scheme}://#{spelled}"
      return "#{origin}#{target}" if target.starts_with?('/')
      target.empty? ? origin : "#{origin} #{target}"
    end

    def self.sha256(head : Bytes, body : Bytes?) : String
      d = Digest::SHA256.new
      d.update(head)
      d.update(body) if body
      d.hexfinal
    end

    # `GET a.test/login` — the RELATED row's identity: the copy's url without its scheme.
    # Close to `Links.resolve_flow`'s `method host+target`, which also keeps a non-default
    # port (`a.test:8443/x`) since #1685 — a report reads the port off either one.
    #
    # `.scrub`, because the url is display text built from captured wire bytes and the TUI
    # funnels display text through `Hotkeys.retag`, whose regex raises on non-UTF-8.
    # The status, flagged when the copy also stored an error: a partial read keeps its status,
    # and a bare `200` read as a clean exchange. The CLI listing and the Markdown report say it.
    def self.outcome(meta : Store::IssueEvidenceMeta) : String
      return (meta.error ? "error" : "no response") unless st = meta.status
      meta.error ? "#{st} (error)" : st.to_s
    end

    def self.label(meta : Store::IssueEvidenceMeta) : String
      u = meta.url
      if Url.absolute_form?(u) && (i = u.index("://"))
        u = u[(i + 3)..]
      end
      "#{meta.method} #{u}".scrub
    end

    # The normalized origin-form path used by the archive list and its free-text/filter
    # projection. A malformed/operator-authored URL is evidence too, so parse failure falls
    # back to the captured string rather than hiding the row.
    def self.path(meta : Store::IssueEvidenceMeta) : String
      uri = URI.parse(meta.url)
      p = uri.path.empty? ? "/" : uri.path
      uri.query ? "#{p}?#{uri.query}" : p
    rescue
      meta.url.scrub
    end

    def self.host(meta : Store::IssueEvidenceMeta) : String
      (URI.parse(meta.url).host || "").scrub
    rescue
      ""
    end

    # The strongest current lifecycle state among the Issues linked to a snapshot. It is a
    # projection of mutable links/statuses, never stored beside the immutable bytes.
    def self.confirmation(meta : Store::IssueEvidenceMeta,
                          statuses : Hash(Int64, Store::Status)) : String
      linked = meta.issue_ids.compact_map { |id| statuses[id]? }
      return "orphaned" if linked.empty?
      return "confirmed" if linked.any?(&.confirmed?)
      return "open" if linked.any?(&.open?)
      return "resolved" if linked.all?(&.resolved?)
      return "false-positive" if linked.all?(&.false_positive?)
      "mixed"
    end

    # In-memory archive filter (#1039). The table is project-bounded by the 256 MiB evidence
    # quota and rows carry metadata only, so filtering here avoids putting captured strings
    # into dynamic SQL while retaining the boolean grammar used by the Issues list.
    class Filter
      FIELDS = %w[issue: host: method: status: confirmation: source: date:]

      private record Term, field : Symbol, value : String, negate : Bool

      def self.parse(query : String) : Filter
        new(FilterAst.build(FilterAst.parse(query)) { |t| build_term(t) })
      end

      def initialize(@tree : FilterAst::Tree(Term)?)
      end

      def apply(rows : Array(Store::IssueEvidenceMeta),
                statuses : Hash(Int64, Store::Status)) : Array(Store::IssueEvidenceMeta)
        tree = @tree
        return rows unless tree
        rows.select { |m| eval(tree, m, statuses) }
      end

      private def self.build_term(t : FilterAst::Term) : Term
        tok = t.text
        if at = tok.index(':')
          field = tok[0...at].downcase
          value = tok[(at + 1)..].downcase
          kind = case field
                 when "issue"                   then :issue
                 when "host"                    then :host
                 when "method"                  then :method
                 when "status"                  then :status
                 when "confirmation", "confirm" then :confirmation
                 when "source", "src"           then :source
                 when "date"                    then :date
                 else                                :text
                 end
          return Term.new(kind, kind == :text ? tok.downcase : value, t.negate?)
        end
        Term.new(:text, tok.downcase, t.negate?)
      end

      private def eval(tree : FilterAst::Tree(Term), m : Store::IssueEvidenceMeta,
                       statuses : Hash(Int64, Store::Status)) : Bool
        case tree.op
        in .leaf? then match_term(tree.leaf, m, statuses)
        in .not?  then !eval(tree.children.first, m, statuses)
        in .and?  then tree.children.all? { |c| eval(c, m, statuses) }
        in .or?   then tree.children.any? { |c| eval(c, m, statuses) }
        end
      end

      private def match_term(t : Term, m : Store::IssueEvidenceMeta,
                             statuses : Hash(Int64, Store::Status)) : Bool
        return !t.negate if t.value.empty?
        hit = case t.field
              when :issue        then match_issue(t.value, m)
              when :host         then Evidence.host(m).downcase.includes?(t.value)
              when :method       then m.method.scrub.downcase == t.value
              when :status       then match_status(t.value, m)
              when :confirmation then Evidence.confirmation(m, statuses).includes?(t.value)
              when :source       then m.source_kind.label == t.value || m.source_kind.tag == t.value
              when :date         then LocalTime.at(m.created_at).try(&.to_s("%Y-%m-%d").starts_with?(t.value)) || false
              else                    free_text(t.value, m, statuses)
              end
        t.negate ? !hit : hit
      end

      private def match_issue(value : String, m : Store::IssueEvidenceMeta) : Bool
        return m.orphaned? if value == "orphaned" || value == "none"
        id = value.lstrip('#').to_i64?
        !!id && m.issue_ids.includes?(id)
      end

      private def match_status(value : String, m : Store::IssueEvidenceMeta) : Bool
        return !m.error.nil? if value == "error"
        return m.status.nil? && m.error.nil? if value == "none" || value == "no-response"
        if value.size == 3 && value.ends_with?("xx") && (hundred = value[0].to_i?)
          return (s = m.status) ? s // 100 == hundred : false
        end
        code = value.to_i?
        !!code && m.status == code
      end

      private def free_text(value : String, m : Store::IssueEvidenceMeta,
                            statuses : Hash(Int64, Store::Status)) : Bool
        fields = [m.id.to_s, m.method.scrub, Evidence.host(m), Evidence.path(m), m.source_label,
                  Evidence.confirmation(m, statuses)]
        fields.any?(&.downcase.includes?(value)) || m.issue_ids.any? { |id| id.to_s == value.lstrip('#') }
      end
    end
  end
end
