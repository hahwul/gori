require "json"
require "../ascii_bytes"
require "../url"
require "../token_extract"
require "../flow_source"
require "../proxy/ws/frame"
require "../proxy/h2/head_codec" # PROTOCOL_MARKER — see FlowDetail#websocket?

module Gori
  class Store
    # Gives a stored enum its `label` (the lowercase member name) and that label's EXACT inverse
    # (`from_label?`, or the name `parse:` gives). Called right after the enum, since an enum body
    # cannot hold a macro call. Exact on purpose: stdlib `Enum.parse?` is case-insensitive and would widen which stored Rewriter
    # labels count as known (`addheader` must stay inert — `MatchRule#inert?`).
    macro lowercase_label(type, parse = from_label?)
      enum {{ type }}
        def label : String
          to_s.downcase
        end

        def self.{{ parse.id }}(s : String) : {{ type }}?
          values.find { |v| v.label == s }
        end
      end
    end

    # Lifecycle of a captured flow. Stored as the enum value (INTEGER).
    enum FlowState
      Pending  # request captured, response not yet received
      Complete # response captured
      Error    # upstream/parse/tls failure (captured anyway, P7)
      Aborted  # connection died mid-flow

      # These wire values occur on every JSON history row. Keep the
      # existing fallback for unrecognised integer states in a stored DB.
      def label : String
        case self
        when .pending?  then "pending"
        when .complete? then "complete"
        when .error?    then "error"
        when .aborted?  then "aborted"
        else                 to_s.downcase
        end
      end
    end

    # Persist-time DTO produced by a proxy fiber for the request side.
    # `head`/`body` are the byte-exact wire octets (truth, P7); the rest are
    # projections the History list/QL need. Built only by `Gori::FlowMapper`.
    struct CapturedRequest
      getter created_at : Int64 # unix micros
      getter scheme : String
      getter host : String
      getter port : Int32
      getter method : String
      getter target : String
      getter http_version : String
      getter sni : String?
      getter alpn : String?
      getter tls_version : String?
      getter head : Bytes
      getter body : Bytes? # captured body, possibly truncated to the capture cap
      getter? body_truncated : Bool
      getter body_size : Int64? # TRUE wire body size (nil → derive from `body`); ≥ body.size when truncated
      # When this flow is a decoded HTTP/2 stream, links back to its raw frame log.
      getter h2_conn_id : Int64?
      getter h2_stream_id : Int64?
      # gori ANSWERED this request itself — a short-circuit rule matched and no origin was
      # dialed (#511). Carried on the request DTO because the proxy decides it before the
      # response exists; `Store#insert_one` persists it to `flows.short_circuited`.
      getter? short_circuited : Bool
      # What gori has to SAY about this flow that its bytes cannot — see `FlowRow#advisory`.
      # Settable for the proxy's record funnel, which adds what it removed from the head.
      property advisory : String?
      # The RFC 8441 / RFC 9220 extended CONNECT's `:protocol` pseudo-header, verbatim (nil = this was not
      # one, or the capture path cannot know). Carried on the DTO rather than lifted off `head`
      # by the store the way `request_content_type` is: `:protocol` is a pseudo-header, so it
      # survives into the stored head only as `HeadCodec`'s synthetic `X-Gori-Protocol` marker
      # line — and a marker line is forgeable by an IMPORTED flow, where a pseudo-header the h2
      # decoder read off the wire is not. The h2 and h3 capture paths set this. See V16.
      getter connect_protocol : String?
      # Which gori tool produced this flow, which surface issued it, and which of that tool's
      # sessions it belongs to. See `Gori::FlowSource` and the V17 migration.
      #
      # `source` is a REQUIRED named argument with no default, and that is the whole point: a
      # recorder added later that forgets it would otherwise label gori's own traffic as
      # captured proxy traffic, which is the exact failure these columns exist to prevent. A
      # caller that has not been threaded through is a compile error rather than a row that
      # lies — the same argument `Repeater::Sender` makes for requiring an `Outbound` and
      # `Repeater::HistoryRecord` for requiring the sent `wire`.
      getter source : FlowSource::Kind
      # nil = no gori surface originated this (a proxy capture: the request came from the
      # client's own program). NOT "unknown".
      getter source_surface : FlowSource::Surface?
      getter source_ref : String?
      # The request as the client sent it, when the operator EDITED it at Intercept before
      # forwarding (#1378): `head`/`body` above are the edited bytes that went upstream, this is
      # what they replaced. nil for every flow nobody edited. See the V44 migration.
      getter intercept_original : Bytes?
      # What Match&Replace changed on this request (#1589): `head`/`body` above are what went
      # upstream. Set by the proxy after the DTO is built, so not a constructor argument.
      property rewrite : Rewrite? = nil
      # The client tag the request's proxy credential named (`Gori::ClientTag`, V55), or nil for
      # a client that sent none. Set by the proxy's record funnel, so not a constructor argument.
      property client_tag : String? = nil

      def initialize(@created_at, @scheme, @host, @port, @method, @target,
                     @http_version, @head, @body = nil,
                     @sni = nil, @alpn = nil, @tls_version = nil,
                     @body_truncated = false, @body_size = nil,
                     @h2_conn_id = nil, @h2_stream_id = nil, @short_circuited = false,
                     @advisory = nil, @connect_protocol = nil,
                     *, @source : FlowSource::Kind,
                     @source_surface : FlowSource::Surface? = nil, @source_ref : String? = nil,
                     @intercept_original : Bytes? = nil)
      end
    end

    # Persist-time DTO for the response side, keyed to an existing flow id.
    struct CapturedResponse
      getter flow_id : Int64
      getter status : Int32
      getter reason : String?
      getter content_type : String?
      # Content-Encoding header value (nil = none/identity). Extracted once by the proxy
      # where the response headers are already parsed, without re-parsing the raw head per flow.
      getter content_encoding : String?
      getter head : Bytes
      getter body : Bytes? # captured body, possibly truncated to the capture cap
      getter? body_truncated : Bool
      getter body_size : Int64? # TRUE wire body size (nil → derive from `body`)
      getter ttfb_us : Int64?
      getter duration_us : Int64?
      getter state : FlowState
      getter error : String?
      # See `FlowRow#advisory`. nil means "nothing new to say", which is NOT the same as ""
      # — a response-side advisory has to be able to leave the request side's alone, so
      # `Store#update_one` only writes the column when this is non-nil.
      property advisory : String?
      # The interim 1xx responses the origin sent before `head`, or nil when it sent none —
      # which is nearly every exchange. See `Interims`.
      getter interims : Interims?
      # What Match&Replace changed on this response (#1589): `head`/`body` above are what the
      # client got. Set by the proxy after the DTO is built, like `CapturedRequest#rewrite`.
      property rewrite : Rewrite? = nil
      # The response as the origin sent it, when the operator EDITED it at Intercept before
      # forwarding: `head`/`body` above are the edited bytes the client got, this is what they
      # replaced (head + body, before any rule). nil for every response nobody edited. Set by the
      # proxy after the DTO is built, like `rewrite`. See the V54 migration.
      property intercept_original : Bytes? = nil
      # The proxy appended this body to `flow_live_chunks` while it streamed (#1631), so the
      # write that finalizes the flow also deletes those chunks. False on every other response,
      # which then never runs the extra statement.
      property? live : Bool = false
      # A live stream's event arrivals, packed (`Sse::Arrivals.pack`): the final write replaces
      # the rows the appends left with these, so the times survive close. nil when untimed.
      property event_times : Bytes? = nil

      def initialize(@flow_id, @status, @head, @body = nil, @reason = nil,
                     @content_type = nil, @ttfb_us = nil, @duration_us = nil,
                     @state = FlowState::Complete, @error = nil,
                     @body_truncated = false, @body_size = nil, @content_encoding = nil,
                     @advisory = nil, @interims = nil)
      end
    end

    # The interim (1xx) responses an origin sent before a flow's final one (RFC 9110 §15.2):
    # a `100 Continue`, a `103 Early Hints`. The proxy relays each to the client byte-exact and
    # reads on for the final response, and until this was kept the capture held only that final
    # head — no surface could tell an interim had been sent at all.
    #
    # Stored beside the flow (`flow_interims`, V45), in wire order, and NOT prepended to
    # `response_head`: every reader of that column parses it as ONE response (status, framing,
    # content type, HAR, the Repeater seed, the cache classifier), and a 103 in front of a 200
    # would make every one of them read the 103.
    #
    # Bounded, because the origin decides how many to send: the kept heads are a PREFIX of the
    # ones that arrived — the first `MAX_KEPT` that fit in `MAX_BYTES`, the first one always,
    # which is no larger than the head cap a final response already has. From the first head
    # that does not fit, every later one is only counted in `omitted`; `accepting?` lets a
    # caller that has to BUILD a head (h2 synthesizes one) skip the build once that point is
    # reached.
    class Interims
      MAX_KEPT  = 16
      MAX_BYTES = 64 * 1024
      # The longest run of interims anyone counts. h1 refuses a longer run outright
      # (`Proxy::ClientConn::MAX_INTERIM` is this); h2 relays frames it cannot refuse, so its
      # capture stops counting here and says so instead (`saturated?`).
      MAX_RUN = 64

      # One interim response head: its status, its octets exactly as they arrived (an h2
      # interim is the synthesized head `HeadCodec` gives any h2 response), and whether gori
      # passed it on to the client. It does not always: RFC 9110 §15.2 forbids forwarding a
      # 1xx to an HTTP/1.0 client, and a client can be gone before the write lands.
      record Head, status : Int32, head : Bytes, relayed : Bool = true do
        def relayed? : Bool
          relayed
        end
      end

      getter heads : Array(Head)
      # How many interims arrived past the caps and were not kept.
      getter omitted : Int32

      @bytes : Int32

      def initialize(@heads = [] of Head, @omitted = 0)
        @bytes = @heads.sum(&.head.size)
      end

      # Would the next head still be considered for keeping? False once one has been omitted.
      def accepting? : Bool
        @omitted == 0 && @heads.size < MAX_KEPT && @bytes < MAX_BYTES
      end

      def add(status : Int32, head : Bytes, relayed : Bool = true) : Nil
        if accepting? && (@heads.empty? || @bytes + head.size <= MAX_BYTES)
          @heads << Head.new(status, head, relayed)
          @bytes += head.size
        else
          omit
        end
      end

      # Has this log counted `MAX_RUN` interims? A caller that cannot refuse the run stops there.
      def saturated? : Bool
        @heads.size + @omitted >= MAX_RUN
      end

      # Count one interim that is not kept, without its bytes.
      def omit : Nil
        @omitted += 1
      end

      def empty? : Bool
        @heads.empty? && @omitted == 0
      end

      # Every kept head back to back, in arrival order — relayed or not.
      def wire : Bytes
        io = IO::Memory.new(@bytes)
        @heads.each { |h| io.write(h.head) }
        io.to_slice
      end

      # The kept heads the client actually received, back to back: what went out ahead of the
      # final head.
      def relayed_wire : Bytes
        io = IO::Memory.new(@bytes)
        @heads.each { |h| io.write(h.head) if h.relayed? }
        io.to_slice
      end

      # The sentence a surface prints when the caps cut the list, or nil when nothing was cut.
      def omitted_note : String?
        return nil if @omitted == 0
        "the origin sent #{@heads.size + @omitted} interim 1xx responses; gori kept the first " \
        "#{@heads.size} (at most #{MAX_KEPT}, #{MAX_BYTES // 1024} KiB) and did not record the other #{@omitted}"
      end

      # The sentence a surface prints when a kept head never reached the client, or nil.
      def unrelayed_note : String?
        n = @heads.count { |h| !h.relayed? }
        return nil if n == 0
        "#{n} of the recorded interim 1xx response#{@heads.size == 1 ? "" : "s"} " \
        "#{n == 1 ? "was" : "were"} not relayed to the client (an HTTP/1.0 client is never sent one, " \
        "and a client can close before it arrives)"
      end
    end

    # Read model for the History list — projections only, NO blobs (rows stay
    # light for fast scrolling). `status` is nil while Pending.
    struct FlowRow
      getter id : Int64
      getter created_at : Int64
      getter scheme : String
      getter method : String
      getter host : String
      getter port : Int32
      getter target : String
      getter status : Int32?
      getter size : Int64 # total bytes (request + response) — used by the clipboard copy
      getter state : FlowState
      getter response_size : Int64? # response bytes alone (nil until the response lands)
      getter duration_us : Int64?   # request→response latency in µs (nil until complete)
      # request→first response byte in µs. nil unless filled by `Store#with_late_columns` or
      # `get_flow`, like `error`.
      getter ttfb_us : Int64?
      getter content_type : String? # response Content-Type header (nil until the response lands)
      # gori answered this flow itself — a short-circuit rule matched and no origin was
      # dialed (#511). In the LIST projection, not just the detail, because the whole point
      # is that a fabricated response must not look like an ordinary row while scrolling.
      getter? short_circuited : Bool
      # What gori has to say about this flow that neither its bytes nor its `error` can.
      #
      # A WebSocket flow has had this since #518: `WS::Relay` writes `[gori] …` rows into
      # `ws_messages`, so "the handshake's `Sec-WebSocket-Extensions` was stripped" or "the
      # §5.4 interleave was given up" travels with the flow into History, `gori run show`,
      # MCP `get_flow` and an export. An HTTP flow had nowhere to put the same kind of
      # statement, so two facts gori KNOWS ended up as a `gori.log`/STDERR line correlated
      # with nothing (a Match&Replace rule that structurally could not run on this message)
      # or as a header synthesized into the stored request head (a server PUSH_PROMISE).
      #
      # A COLUMN and not a rows table, unlike the WebSocket case, because the two differ in
      # what the record is about: a `ws_messages` advisory is positioned IN a stream of
      # messages and its position names the frames it applies to, while an HTTP advisory is
      # a property of the exchange as a whole. A join on every History page for a value that
      # is NULL on all but a handful of rows buys nothing; `error` is the same shape and the
      # surfaces already know how to read a nullable flow-level string.
      #
      # Newline-separated when more than one applies (request- and response-direction
      # advisories can land on one flow). NULL — not "" — when there is nothing to say.
      getter advisory : String?
      # The REQUEST's declared Content-Type. NULL means "not recorded" — a row captured before
      # the column existed — NOT "the request declared none"; `Proto.classify` treats it as
      # unknown and falls back to what it always read. See the V14 migration.
      getter request_content_type : String?
      # The extended CONNECT's `:protocol` token — `websocket` for a WebSocket over
      # HTTP/2 or HTTP/3, `connect-udp`/`connect-ip`/… for protocols that are not RFC 6455
      # framing. NULL means "not recorded" — a row captured before the column existed, or any
      # flow that was not an extended CONNECT — NOT "this is not a WebSocket"; `Proto.classify`
      # treats it as unknown and falls back to what it always read. See the V16 migration.
      getter connect_protocol : String?
      # Which gori tool produced this flow. NULL — here a nil `Kind` — means "not recorded": a
      # row written before the V17 columns existed. It does NOT mean `Proxy`; gori could already
      # record a repeater send, a fuzz hit, an MCP `send_request`, a crawl and an import before
      # that migration, so guessing would put a fact no capture produced on the row. The SRC
      # column draws it as `—` and a `src:` term matches it in neither direction.
      getter source : FlowSource::Kind?
      # nil = no gori surface originated the request (a proxy capture) — or, when `source` is
      # also nil, simply not recorded.
      getter source_surface : FlowSource::Surface?
      # The originating tool's own session/job id, opaque and meaningful only beside `source`.
      getter source_ref : String?

      # Is this the request that proved an active Probe finding (`Probe::Proof`)? It holds gori's
      # own payload, so no scan reads it again.
      def probe_proof? : Bool
        @source.try(&.probe?) || false
      end

      # The operator edited this request at Intercept, and the client's original is kept
      # (`Store#intercept_original`, V44). Read off the side table, not a `flows` column.
      getter? intercept_edited_request : Bool
      # The operator edited this RESPONSE at Intercept, and the origin's original is kept (V54).
      getter? intercept_edited_response : Bool
      # The Match&Replace rules that changed this flow's bytes (V49), or nil when none did — or
      # when the flow predates the record, which is "not recorded", not "untouched".
      getter rewritten_by : Array(RuleRef)?
      # The stored failure of an Error/Aborted flow (`FlowDetail#error`), so a row feed says why
      # without a `show` per errored flow (#1680). nil unless filled by `Store#with_late_columns`
      # or `get_flow` — `SELECT_ROW` never reads it.
      getter error : String?
      # The client tag the request's proxy credential named (`Gori::ClientTag`, V55), or nil
      # when the client sent none — which is every flow before V55 and every untagged client.
      getter client_tag : String?

      def initialize(@id, @created_at, @scheme, @method, @host, @port, @target,
                     @status, @size, @state, @response_size = nil, @duration_us = nil,
                     @content_type = nil, @short_circuited = false, @advisory = nil,
                     @request_content_type = nil, @connect_protocol = nil,
                     @source = nil, @source_surface = nil, @source_ref = nil,
                     @intercept_edited_request = false, @rewritten_by = nil, @error = nil,
                     *, @intercept_edited_response = false, @client_tag = nil, @ttfb_us = nil)
      end

      # Either side holds the operator's bytes rather than its peer's: SRC's `EDIT`, the
      # `intercept_edited` field of every machine row.
      def intercept_edited? : Bool
        @intercept_edited_request || @intercept_edited_response
      end

      # Whether `side` was edited at Intercept, so its original is `Store#intercept_original`.
      def intercept_edited?(side : RuleTarget) : Bool
        side.request? ? @intercept_edited_request : @intercept_edited_response
      end

      def rewritten? : Bool
        !@rewritten_by.nil?
      end

      # This row carrying the columns a list read leaves out. A struct, so it mutates and
      # returns the caller's copy.
      def with_late_columns(@ttfb_us : Int64?, @error : String?) : FlowRow
        self
      end

      # Did gori itself put this request on the wire? nil (`source` not recorded) answers false:
      # an unknown provenance must not be reported as gori's own traffic.
      def sent_by_gori? : Bool
        !!@source.try(&.sent_by_gori?)
      end

      # The advisory as a list of statements, empty when there is none.
      def advisories : Array(String)
        lines = [] of String
        each_advisory { |line| lines << line }
        lines
      end

      # A listing needs only the marker. A missing or LF-only value
      # contains no nonempty statements, just as in each_advisory.
      def has_advisory? : Bool
        return false unless text = @advisory
        text.to_slice.any? { |byte| byte != '\n'.ord }
      end

      def each_advisory(& : String ->) : Nil
        return unless text = @advisory
        text.split('\n') { |line| yield line unless line.empty? }
      end

      # True when `target` already carries its own scheme+authority — an ABSOLUTE-FORM
      # request line, the wire shape a plain-HTTP forward-proxy request arrives in (curl -x,
      # a browser proxying a non-TLS site, a hand-written `raw` template, …). Case-insensitive
      # (RFC 3986 §3.1: URI schemes are case-insensitive), so `HTTP://host/x` is caught too —
      # a naive case-sensitive check would let it double into `http://hostHTTP://host/x`.
      # Shared by #url below and Scope.request_url (scope.cr) so this check only lives once.
      #
      # Byte-level, NOT a Regex: `target` is the request line an operator or a peer put on
      # the wire, so it is not guaranteed to be valid UTF-8 — and PCRE2 RAISES
      # (`ArgumentError: UTF-8 error`) rather than simply not matching. On the fuzz path that
      # raise reached `Outbound.scope_url` inside a worker fiber and killed the whole sweep,
      # unhandled, the first time a payload carried a high byte. A URI scheme is ASCII by
      # definition, so nothing about the check needed a Regex.
      # The rule itself moved to core `Gori::Url` (three other surfaces spell it out and one
      # of them, `Interceptor::Item`, cannot require the store); this stays as the name its
      # existing callers — `Scope.request_url`, `Outbound`, `CLI::Output` — already use.
      def self.absolute_form?(target : String) : Bool
        Gori::Url.absolute_form?(target)
      end

      HTTP_PREFIX  = Gori::Url::HTTP_PREFIX
      HTTPS_PREFIX = Gori::Url::HTTPS_PREFIX

      # The full absolute URL of the request. Plaintext forward-proxy requests are captured
      # ABSOLUTE-form (`http://host:port/path` — the wire truth, P7), so `target` already
      # carries the scheme+authority; return it verbatim. Origin-form targets (the HTTPS /
      # CONNECT case — a bare "/path") get scheme+host[:port] prefixed, keeping a non-default
      # port and bracketing an IPv6 literal (mirrors FlowRequest.build_target). Prevents the
      # doubled "http://hosthttp://host/path" a naive "#{scheme}://#{host}#{target}" produced.
      def url : String
        FlowRow.url_of(scheme, host, port, target)
      end

      # `#url` from the four addressing columns alone, for a caller that has them without a
      # row to hand. `Store#flow_id_for_url` is the reason: it resolves a URL STRING back to
      # the flow it came from and has to compare against exactly what `#url` produces, so the
      # rule stays in one place rather than being spelled a second time in SQL — where the
      # default-port and IPv6-bracket cases are precisely what a re-derivation gets wrong.
      def self.url_of(scheme : String, host : String, port : Int32, target : String) : String
        # The rule itself is `Gori::Url.request_url` — the same one the live scope gate and
        # `QL::URL_EXPR` build from, so History's url column, a `url:` query and a scope
        # string/regex rule all read one string. It also carries the asterisk-form guard
        # (`Url.url_path`): `OPTIONS *` used to render `https://host*`, which re-imports as a
        # host of `host*` and, once the port is non-default, does not parse at all.
        Gori::Url.request_url(scheme, host, target, port)
      end
    end

    # Full detail incl. truth bytes — loaded lazily when a row is selected.
    struct FlowDetail
      getter row : FlowRow
      getter http_version : String
      getter request_head : Bytes
      getter request_body : Bytes?
      getter response_head : Bytes?
      getter response_body : Bytes?
      getter? request_body_truncated : Bool
      getter? response_body_truncated : Bool
      getter h2_conn_id : Int64?
      getter h2_stream_id : Int64?
      getter error : String? # upstream/parse/tls failure message for Error/Aborted flows (response side is empty)
      getter sni : String?
      # When each SSE event of the response arrived, in µs from its head (`flow_event_times`,
      # #1631), keyed by event index. nil for any other response, or one captured untimed.
      property event_times : Array(Int64)? = nil
      # Whether the response was a sign-in form, on a copy that no longer holds its body
      # (`Authorize::Round.lean`). nil: read the body.
      property? sign_in_form : Bool? = nil
      # And the start of that body, decoded, with the size of all of it.
      property response_start : {Bytes, Int32}? = nil
      # The request's head and body (nil: the stored one) before a Match&Replace rule changed them.
      # Read for a Probe scan only (`Store#get_flow_for_scan`), and nil when no rule did.
      property client_request : {Bytes, Bytes?}? = nil

      def initialize(@row, @http_version, @request_head, @request_body,
                     @response_head, @response_body, @h2_conn_id = nil, @h2_stream_id = nil,
                     @request_body_truncated = false, @response_body_truncated = false, @error = nil, @sni = nil)
      end

      # This flow for a caller that keeps many and is done with the response body, which is marked
      # cut so nobody takes its absence for an empty answer.
      def without_response_body : FlowDetail
        lean = FlowDetail.new(@row, @http_version, @request_head, @request_body, @response_head, nil,
          @h2_conn_id, @h2_stream_id, @request_body_truncated, true, @error, @sni)
        lean.event_times = @event_times
        lean
      end

      # This flow with the request its client sent, before a rule changed it.
      def with_client_request : FlowDetail
        return self unless original = @client_request
        head, body = original
        FlowDetail.new(@row, @http_version, head, body || @request_body, @response_head, @response_body,
          @h2_conn_id, @h2_stream_id, @request_body_truncated, @response_body_truncated, @error, @sni)
      end

      # Whether the capture cap cut the body on one side — `:request`, or anything else for
      # the response — so the stored bytes are a PREFIX. A comparison over that side cannot
      # call two matching prefixes matching bodies; `gori run compare` and MCP
      # `compare_flows` both name such a side in `source_truncated`.
      def body_truncated?(side : Symbol) : Bool
        side == :request ? request_body_truncated? : response_body_truncated?
      end

      # Did this flow OPEN a WebSocket? The one place that answers it, across both transports
      # gori captures a socket over (#742).
      #
      # ## Why this exists
      #
      # Every surface used to ask `row.status == 101` — History's MESSAGES pane, the TUI /
      # CLI / MCP repeater seeds, `gori run show`, MCP `get_flow`, the HAR writer, and the HAR
      # reader on the way back in. Nine copies of one rule, and `Export::Har`'s said out loud
      # that it was copied ("the 101 status is how every other surface asks … so it is asked
      # the same way here"). Then #733 landed WebSocket capture over RFC 8441 extended CONNECT
      # — `CONNECT /path HTTP/2` answered `200`, never `101` — and all nine drifted at once:
      # the frames were decoded and written to `ws_messages`, and not one reader could see
      # them.
      #
      # ## What it is NOT
      #
      # It is not "does gori hold a transcript for this flow". That question is answered by
      # the rows themselves — `Store#ws_messages(id)` returns an empty array for anything that
      # is not a socket — and every DISPLAY surface asks it that way, holding no predicate at
      # all. This one is for the two callers that must answer before (or without) reading the
      # rows: `Export::Har.skip_reason`, which has to tell "a socket whose transcript we do
      # not have" apart from "an ordinary HTTP flow", and `gori run repeater <flow-id>`, which
      # refuses a one-shot replay of a socket.
      #
      # It is also not "can the Repeater re-establish this socket" — that is
      # `Repeater::WsEngine.replayable?`, which asks about the REQUEST alone. The two differ in
      # both directions: this one additionally requires the origin to have ANSWERED (101 / 2xx),
      # while `replayable?` says yes to a handshake that was refused, because a refused
      # handshake is still one gori can put back on the wire.
      #
      # ## The two shapes
      #
      # * HTTP/1.1 (RFC 6455): a request carrying `Upgrade: websocket` that was ANSWERED 101.
      #   The status is required — a handshake the origin rejected with a 403 is an ordinary
      #   failed request, and HAR must keep exporting it as one.
      # * HTTP/2 or HTTP/3 (RFC 8441 / RFC 9220): an extended CONNECT whose `:protocol` is `websocket`,
      #   answered 2xx. `HeadCodec` filters every pseudo-header out of the stored head and
      #   re-adds this one as `X-Gori-Protocol`, so the marker line IS the `:protocol`
      #   pseudo-header; a peer field of the same name is renamed away by the same codec, and
      #   the rewrite path passes no protocol at all, so the line cannot be forged from the
      #   wire on an h2 head. 2xx is required for the same reason 101 is: before the origin
      #   answers there is no socket, and a refusal never opens one.
      def websocket? : Bool
        status = @row.status
        return true if status == 101 && Gori::Proxy::WS.upgrade_request?(String.new(@request_head))
        return false unless status && status >= 200 && status < 300
        # Method and version before the head scan: an extended CONNECT is a CONNECT over h2/h3 by
        # definition, and those two columns settle every other flow without touching bytes.
        @row.method == "CONNECT" && @http_version.in?("HTTP/2", "HTTP/3") && extended_connect_websocket_protocol?
      end

      # The `X-Gori-Protocol: websocket` marker `HeadCodec.synth_request` writes for an
      # extended CONNECT. Token-only recognition, matching `H2::WsCapture.websocket?`:
      # `connect-udp` (RFC 9298) and `connect-ip` (RFC 9484) are extended CONNECTs too and are
      # not RFC 6455 framing.
      private def extended_connect_websocket_protocol? : Bool
        marker = Gori::Proxy::H2::HeadCodec::PROTOCOL_MARKER
        String.new(@request_head).scrub.each_line do |line|
          name, _, value = line.partition(':')
          next unless name.compare(marker, case_insensitive: true) == 0
          return Gori::Proxy::WS.protocol_token?(value.strip)
        end
        false
      end

      # The TRUE wire request body size (recovered by subtracting head size from request total).
      def request_wire_body_size : Int64
        stored = request_body.try(&.size.to_i64) || 0_i64
        req_total = row.size - (row.response_size || 0_i64)
        n = req_total - request_head.size
        n > stored ? n : stored
      end

      # The TRUE wire response body size (recovered by subtracting head size from response total).
      def response_wire_body_size : Int64
        stored = response_body.try(&.size.to_i64) || 0_i64
        return stored unless resp_total = row.response_size
        head_size = (response_head.try(&.size) || 0).to_i64
        n = resp_total - head_size
        n > stored ? n : stored
      end
    end

    # The frame-shape columns V7 added, shared with the proxy that fills them in. Aliased
    # rather than redeclared: capture, persistence and the send path have to mean the same
    # thing by "fin", or the round trip this whole feature is about silently stops being one.
    alias WsShape = Gori::Proxy::WS::Shape

    # A captured WebSocket message belonging to a (101) flow. `direction` is
    # "out" (client→server) or "in" (server→client); opcode 1=text, 2=binary, and since V7
    # also 8=close, 9=ping, 10=pong — control frames the relay used to forward without ever
    # telling anyone, which is how the close code and reason existed nowhere on the proxy
    # path while the repeater engine reported them.
    struct WsMessage
      getter id : Int64
      getter flow_id : Int64
      getter repeater_id : Int64?
      getter created_at : Int64
      getter direction : String
      getter opcode : Int32
      getter payload : Bytes
      getter shape : WsShape
      # Who put this message on the wire (V51): nil for the peer, `ORIGIN_GORI` for a frame the
      # operator injected into the live socket.
      getter origin : String?

      def initialize(@id, @flow_id, @repeater_id, @created_at, @direction, @opcode, @payload,
                     @shape : WsShape = WsShape::DEFAULT, @origin : String? = nil)
      end

      ORIGIN_GORI = "gori"

      # A frame gori injected (#1630). It is real traffic, unlike `notice?`: the peer received
      # it, so readers mark it rather than refuse it.
      def injected? : Bool
        @origin == ORIGIN_GORI
      end

      def text? : Bool
        @opcode == 1
      end

      # RFC 6455 §5.5: opcodes 8..15 are control frames. Until V7 the relay never captured
      # one, so no reader had to ask.
      def control? : Bool
        @opcode >= 8
      end

      # A row gori wrote ABOUT this socket rather than a frame a peer sent — the handshake
      # advisory, the §5.4 parking-ceiling advisory, the teardown-loss notice, the ping-flood
      # marker, the oversized-frame marker.
      #
      # **A diagnostic is not traffic.** Every surface that seeds a WebSocket repeater from a
      # captured flow — `run repeater create --flow`, MCP `create_repeater`, the TUI — takes
      # each `direction == "out"` row's opcode and BYTES straight across, deliberately and
      # with no interpretation, because a binary frame and an invalid-UTF-8 text frame both
      # have to round-trip. A notice row taken that way is replayed to the application under
      # test as a message the operator never authored: a masked 242-byte TEXT frame of gori's
      # own prose, or a PING carrying the flood marker. For anything that parses its inbound
      # text — JSON-RPC, STOMP, a game protocol — that is a fabricated malformed message
      # injected into the operator's own test case, and the send count says one more message
      # than the client ever sent. **Every seed reader must reject these rows.**
      #
      # `Relay::NOTICE_DIRECTION` keeps new advisories off the direction a seed reads, so this
      # is the second guard rather than the only one — but it is the one that covers a flow
      # captured by an OLDER build, and the two markers that legitimately keep the frame's own
      # opcode and direction because they stand in for a real frame at its own position.
      #
      # A prefix test and not a column: it is what makes an already-stored row readable, and
      # the prefix has been the convention for these rows since they existed. The cost is a
      # genuine peer message that happens to open with `[gori] ` — a seed reader that drops
      # one should say which row it dropped rather than go quiet.
      def notice? : Bool
        Gori::Proxy::WS.notice?(@payload)
      end

      # A CLOSE frame's status code (§5.5.1: 2 bytes, network order), or nil when the frame
      # is not a CLOSE or carries no code. The single most diagnostic thing a failed
      # WebSocket test produces, and it existed nowhere on the proxy path.
      def close_code : Int32?
        return nil unless @opcode == 8 && @payload.size >= 2
        (@payload[0].to_i << 8) | @payload[1].to_i
      end

      # A CLOSE frame's reason (§5.5.1: UTF-8 after the code). Bytes, not String — the
      # reason is where a server echoes something back, so it is exactly where invalid
      # UTF-8 turns up.
      def close_reason : Bytes?
        return nil unless @opcode == 8 && @payload.size > 2
        @payload[2, @payload.size - 2]
      end

      # This message's frame shape as a bracketed note, EMPTY when there is nothing unusual to
      # say. Silence is the point for the ordinary case: annotating every TEXT frame with
      # `[TEXT fin=1 rsv=0]` would bury the one line that is not ordinary. A control frame
      # always names itself, because until V7 it did not appear at all.
      #
      # On the MODEL and not in `CLI::Output`, where it began, for the reason `emit_shape_json`
      # below gives at length: three renderers read it — `gori run show`, the TUI's History
      # MESSAGES pane and (through `WsOutMessage#shape_label`) the Repeater transcript — and a
      # helper the TUI has to call may not live in the CLI. That edge is exactly how the
      # History pane came to be the only one of the three showing none of this: a PING, a
      # CLOSE with its code, a 3-frame message and an §5.1 masking violation all rendered
      # `«binary Nb»` there while the other two spelled them out.
      def shape_note : String
        s = shape
        parts = [] of String
        parts << (WsOutMessage::OPCODE_NAMES[@opcode]? || "op#{@opcode}") if control?
        parts << "fin=0" unless s.fin
        parts << "rsv=#{s.rsv}" if s.rsv != 0
        masking_violation.try { |word| parts << word }
        parts << "#{s.frames} frames" if s.frames > 1
        parts.empty? ? "" : "[#{parts.join(' ')}]"
      end

      # The §5.1 masking violation this row carries, or nil when the frame was masked the way
      # its direction requires (and nil for a pre-V7 row, which does not know).
      #
      # BOTH violations, because §5.1 has two halves: a client→server frame MUST be masked and
      # a server→client frame MUST NOT be. Only the outbound half was named here, so a server
      # that masked its frames — the inbound violation, and the one a peer cannot help
      # noticing because it has to unmask to read anything — rendered byte-identically to an
      # ordinary reply on every capture surface at once: History's MESSAGES pane, `gori run
      # show`, `--format json` and MCP `get_flow`. The repeater transcript spelled it out the
      # whole time (`WsOutMessage#shape_label(to_server: false)` → `TEXT masked`), so pointing
      # the two surfaces at the SAME origin gave two different answers about the same frame.
      private def masking_violation : String?
        m = shape.masked
        return nil if m.nil?
        return "UNMASKED" if !m && @direction == "out"
        "MASKED" if m && @direction == "in"
      end

      # The part of a control frame worth reading: a CLOSE's code and reason, a ping/pong's
      # payload. This is the diagnostic that existed nowhere on the proxy path.
      #
      # Returns the bytes as they are (scrubbed only for UTF-8 validity). A caller writing to a
      # real terminal owns the control-character question — `CLI::Output.term_safe` for the
      # CLI, `Screen`'s own cell mapping for the TUI — and answering it here would double-escape
      # on one of the two.
      def control_detail : String
        if code = close_code
          reason = close_reason.try { |r| String.new(r).scrub }
          return reason && !reason.empty? ? "#{code} #{reason}" : code.to_s
        end
        return "(no payload)" if @payload.empty?
        body = String.new(@payload)
        body.valid_encoding? ? body.scrub : "0x#{@payload.hexstring}"
      end

      # This message's frame SHAPE as JSON fields, emitted into an open object. Only what
      # departs from the default is written, so an ordinary message's object is exactly the
      # shape it was before V7 — a script keying off field presence is not broken by a feature
      # it did not ask for. The JSON sibling of `WsOutMessage#shape_label` / `ws_shape_note`.
      #
      # Lives on the MODEL, the way `Probe.group_json` and `Jwt.decode_json` do, because two
      # surfaces render it and neither owns it: `gori run show --format json` and MCP's
      # `emit_ws_messages`. It used to live in `CLI::Output`, which `MCP::Serialize` then called
      # — and since `cli/run/{intercept,history}.cr` already call `MCP::Serialize.*`, that made
      # the two surfaces MUTUALLY dependent, with none of the files declaring the require (it
      # links only because `src/gori.cr` happens to pull in both). DESIGN.md §2.1 documents the
      # CLI→MCP direction and prescribes exactly this move.
      #
      # This removes the `CLI::Output` edge, NOT the whole cycle: `MCP::Serialize` and
      # `mcp/tools/{send,repeater}.cr` still reach into `CLI::Run` for `incomplete_reason`,
      # `ws_seed_rows`, `seed_shape` and `ws_notice_dropped_note` — four more pure functions
      # over `Repeater::Result` / `Store::WsMessage` that belong under `Repeater::` by the same
      # argument. Moving them is the rest of this job.
      def emit_shape_json(j : JSON::Builder) : Nil
        s = shape
        j.field "fin", false unless s.fin
        j.field "rsv", s.rsv if s.rsv != 0
        # `masked` is emitted where it is the §5.1 VIOLATION for this direction and nowhere
        # else — see `masking_violation`. It used to be emitted whenever the frame was
        # unmasked, which is the NORM on the inbound side: every ordinary server frame carried
        # `"masked": false` while a server that masked (the inbound violation) carried nothing
        # at all. Both halves were backwards on the one surface that cannot look at the wire.
        j.field "masked", s.masked if masking_violation
        j.field "frames", s.frames if s.frames > 1
        close_code.try { |c| j.field "close_code", c }
        close_reason.try { |r| j.field "close_reason", String.new(r).scrub }
      end
    end

    # One captured WebSocket message being RESTORED onto a flow — the import counterpart of
    # `WsMessage`, which is what a read hands back.
    #
    # It carries its own `created_at` and that is the whole reason it exists: `insert_ws_message`
    # stamps `now_us` at enqueue, which is right for a frame gori is watching go past and wrong
    # for one it is reading out of a file. A HAR gori wrote records each message's time, so
    # re-stamping them at import collapsed a whole transcript onto the import instant and broke
    # export→import→export as a fixed point (`Export::Har` derives `_webSocketMessages[].time`
    # from this column).
    #
    # No `shape`: HAR's `_webSocketMessages` is Chrome's `{type, time, opcode, data}` and has no
    # field for FIN/RSV/mask, so an imported message takes `WsShape::DEFAULT` rather than a
    # fabricated one. `direction` is the stored "out"/"in", not HAR's send/receive — the
    # translation belongs to the format reader, so every store row means one thing.
    # `origin` is `WsMessage#origin` (#1630): gori's own HAR marks an injected frame.
    record ImportedWsMessage, created_at : Int64, direction : String, opcode : Int32,
      payload : Bytes, origin : String? = nil

    # One outbound message to persist on a repeater SESSION. Carries the OPCODE and raw
    # BYTES, because `update_repeater_ws_messages` used to take `Array(String)` and write a
    # hardcoded `opcode 1`: a captured BINARY frame could not round-trip a session at all
    # (`gori run repeater create` warned on stderr and dropped it; MCP and the TUI dropped it
    # silently), and every TEXT frame went through `String#scrub`, which rewrote an
    # invalid-UTF-8 payload — `696e76616c6964fffe`, 9 bytes — to U+FFFD, 13 bytes, and then
    # SENT that. RFC 6455 §8.1/§5.6 UTF-8 validation is a standard WebSocket test, so those
    # bytes ARE the payload.
    #
    # A record rather than a bare tuple so the frame-shape fields could be added with
    # defaults without touching a caller — which is what `shape` now is (V7). Nothing here
    # validates the opcode or the shape: a store is not the place to decide which frame
    # shapes an operator may keep, and the illegal ones are the interesting ones.
    record WsOutMessage, opcode : Int32, payload : Bytes, shape : WsShape = WsShape::DEFAULT do
      # The common case: a line the operator typed into an editor or a JSON string.
      def self.text(s : String) : WsOutMessage
        new(1, s.to_slice)
      end

      def text? : Bool
        @opcode == 1
      end

      # As `Store::WsMessage#notice?`, for the surfaces that hold an already-converted seed —
      # the TUI takes its `Array(WsOutMessage)` from a caller — so the guard is reachable on
      # whichever side of the conversion a reader sits.
      def notice? : Bool
        Gori::Proxy::WS.notice?(@payload)
      end

      # The frame this message asks for, in the notation the CLI's `--message-frame` and the
      # TUI's seed notice use. Only the departures from the default are named, so an ordinary
      # TEXT frame reads as just its opcode.
      #
      # `to_server` names which side sent it. §5.1 fixes masking per direction — a
      # client→server frame MUST be masked, a server→client frame MUST NOT be — so only the
      # violation is worth a word. Labelling every inbound server frame "unmasked", as this
      # did, fires the §5.1 marker on the ordinary case and buries the anomaly it exists for.
      # `CLI::Output.ws_shape_note` already draws the distinction on the capture side.
      def shape_label(to_server : Bool = true) : String
        parts = [OPCODE_NAMES[@opcode]? || "op#{@opcode}"]
        parts << "fin=0" unless shape.fin
        parts << "rsv=#{shape.rsv}" if shape.rsv != 0
        if to_server
          parts << "unmasked" if shape.masked == false
        else
          parts << "masked" if shape.masked == true
          # RECEIVED-side only: a send writes one frame per message, so a `frames` above 1 can
          # only be something the origin did — and it is the one fact reassembly erases. See
          # `Proxy::WS::Shape#default?(to_server)`, which stops the plain `← AAABBB` line from
          # swallowing this.
          parts << "#{shape.frames} frames" if shape.frames > 1
        end
        shape.mask_key.try { |k| parts << "mask=#{k.hexstring}" }
        shape.declared_len.try { |l| parts << "len=#{l}" }
        parts.join(' ')
      end

      OPCODE_NAMES = {0 => "CONT", 1 => "TEXT", 2 => "BIN", 8 => "CLOSE", 9 => "PING", 10 => "PONG"}
    end

    # Severity of an issue (stored as the enum value).
    enum Severity
      Info
      Low
      Medium
      High
      Critical

      # A stored value read back. A foreign or hand-edited row can hold any integer, and an
      # out-of-range member raises in every exhaustive `case` over it; clamp to the scale.
      def self.stored(value : Int32) : self
        new(value.clamp(Info.value, Critical.value))
      end
    end
    lowercase_label Severity

    # Triage state of an issue, independent of severity (stored as the enum
    # value; V12). Open is the default for a freshly captured issue.
    enum Status
      Open
      Confirmed
      FalsePositive
      Resolved

      # A stored value read back; see `Severity.stored`. An unknown state reads as Open.
      def self.stored(value : Int32) : self
        from_value?(value) || Open
      end

      def label : String
        case self
        in .open?           then "open"
        in .confirmed?      then "confirmed"
        in .false_positive? then "false-positive"
        in .resolved?       then "resolved"
        end
      end

      # Every spelling an operator or an agent may type for a state, or nil. ONE table: the
      # Issues and Probe filter bars, `gori run issues update --status` and MCP `update_issue`
      # each kept their own, so `fp` filtered but did not set. `closed` is not here: it is a
      # filter lens over the three non-open states, never a state an issue can be set to.
      def self.from_name?(name : String) : self?
        from_lowercase?(name.strip.downcase)
      end

      # `from_name?` for a name already stripped and lowercased: the filter bars match per row
      # on every keystroke, over a term `build_term` normalised once.
      def self.from_lowercase?(name : String) : self?
        case name
        when "open"                                                    then Open
        when "confirmed", "conf"                                       then Confirmed
        when "false-positive", "false_positive", "falsepositive", "fp" then FalsePositive
        when "resolved", "done"                                        then Resolved
        end
      end
    end

    # Owner of a row in `entity_links`.
    enum LinkOwnerKind
      Issue
      Note
    end
    lowercase_label LinkOwnerKind, parse: parse

    # Target workbench entity referenced by an `entity_links` row.
    enum LinkRefKind
      Flow
      Repeater
      Fuzz
      Miner

      # Short tag for the TUI list (e.g. "[hist]").
      def tag : String
        return "hist" if flow?
        return "repeater" if repeater?
        return "fuzz" if fuzz?
        "miner"
      end
    end
    lowercase_label LinkRefKind, parse: parse

    # A link from an Issue or Note to a workbench entity (flow/repeater/fuzz/miner).
    record EntityLink, id : Int64, owner_kind : LinkOwnerKind, owner_id : Int64,
      ref_kind : LinkRefKind, ref_id : Int64, created_at : Int64

    # --- issue retest (V27, #1036) -------------------------------------------
    #
    # The three enums a retest PERSISTS. They live here beside `LinkRefKind` and `Severity`
    # rather than in `Gori::Retest` for the reason every stored vocabulary does: the store is
    # what reads them back off disk, and a spec that opens a project must not have to pull in
    # the send engine to name a row's role. `Gori::Retest` aliases them, so there is one
    # spelling in the source as well as one on disk.

    # What a retest step is FOR. Ordering is `position`, never this: a role is a claim about
    # MEANING, and deriving the run order from it would make "move this step up" silently
    # re-label the step.
    enum RetestRole
      Setup
      Baseline
      Variant
      Control
      Cleanup

      def self.parse?(s : String) : RetestRole?
        v = s.strip.downcase
        values.find { |r| r.label == v }
      end

      # Does a failure here invalidate the steps after it? A `Setup` establishes the
      # precondition everything downstream measures against; a failed variant or control IS
      # the result and stops nothing.
      def precondition? : Bool
        setup?
      end
    end
    lowercase_label RetestRole

    # What one step's result says. Six, not a bool: the four ways a step can fail to produce
    # an answer are acted on differently, and folding them into `fail` reports a finding the
    # run does not have — the split `Authorize::Target#unanswered?` exists to keep.
    enum RetestOutcome
      Pass
      Fail
      Inconclusive # sent, but the assertion could not be decided
      Error        # the send failed at the network
      Blocked      # gori REFUSED to send (scope, Sandbox, an exclude rule)
      Skipped      # never attempted

      def self.parse?(s : String) : RetestOutcome?
        v = s.strip.downcase
        values.find { |o| o.label == v }
      end
    end
    lowercase_label RetestOutcome

    # A run folded into one word — what a regression check exits on.
    enum RetestVerdict
      Pass
      Fail
      Inconclusive
      Blocked

      def self.parse?(s : String) : RetestVerdict?
        v = s.strip.downcase
        values.find { |x| x.label == v }
      end
    end
    lowercase_label RetestVerdict

    # One configured step of an issue's retest. `ref_kind`/`ref_id` reuse `LinkRefKind` so a
    # step and an entity link name the same workbench object the same way; only `Repeater` is
    # ever written today, and `Retest.plan` is the one place that says so.
    #
    # `assertion` is the TYPED spelling (`status:2xx`, `json:data.role=admin`, …), stored
    # verbatim and parsed by `Retest::Assertion`. Empty means "record the outcome, assert
    # nothing" — a legitimate step (a login, a cleanup) rather than a missing value.
    struct RetestStep
      getter id : Int64
      getter issue_id : Int64
      getter position : Int32
      getter role : RetestRole
      getter ref_kind : LinkRefKind
      getter ref_id : Int64
      getter assertion : String
      getter created_at : Int64
      getter updated_at : Int64

      def initialize(@id, @issue_id, @position, @role, @ref_kind, @ref_id, @assertion,
                     @created_at, @updated_at)
      end

      # Whether the object this step named was deleted (#1160). Stored as the NEGATED id —
      # no migration, and it fails closed: every resolver looks the raw `ref_id` up, finds no
      # row with a negative id, and reports the step missing, which is also all an older gori
      # reading this database can do with it. Before V40 a positive id could be taken again by
      # the next repeater (`repeaters.id` had no AUTOINCREMENT) and the step would re-bind to it.
      def detached? : Bool
        @ref_id < 0
      end

      # The id this step was created against, whether or not that object still exists — what
      # a person or an agent should be shown. Resolve with `ref_id`, never with this.
      def target_id : Int64
        @ref_id.abs
      end

      # `repeater #3` — how a step names its target before anything resolves it.
      def ref_label : String
        base = "#{@ref_kind.label} ##{target_id}"
        detached? ? "#{base} (deleted)" : base
      end
    end

    # One bounded record of a retest having been run. The counts are stored rather than
    # re-derived from the step rows so a summary listing costs one query, and so a run whose
    # steps were pruned still says what it found.
    struct RetestRun
      getter id : Int64
      getter issue_id : Int64
      getter started_at : Int64
      getter finished_at : Int64
      getter surface : String? # FlowSource::Surface token, or nil when none was set
      getter verdict : RetestVerdict
      getter total : Int32
      getter passed : Int32
      getter failed : Int32
      getter inconclusive : Int32
      getter errored : Int32
      getter blocked : Int32
      getter skipped : Int32
      getter note : String?

      def initialize(@id, @issue_id, @started_at, @finished_at, @surface, @verdict, @total,
                     @passed, @failed, @inconclusive, @errored, @blocked, @skipped, @note = nil)
      end

      def duration_us : Int64
        {@finished_at - @started_at, 0_i64}.max
      end
    end

    # One row of a run's result table.
    #
    # `label`/`method`/`url`/`assertion` are COPIES taken at run time, never a reference: a
    # run summary is read weeks later, by which time the Repeater tab may have been renamed,
    # edited or closed, and a row that re-resolved would describe a request that never ran.
    # Same argument `IssueEvidenceMeta` makes for its provenance fields.
    struct RetestRunStep
      getter id : Int64
      getter run_id : Int64
      getter position : Int32
      getter role : RetestRole
      getter ref_kind : LinkRefKind
      getter ref_id : Int64
      getter label : String
      getter method : String
      getter url : String
      getter assertion : String
      getter outcome : RetestOutcome
      getter detail : String
      getter status : Int32?
      getter duration_us : Int64?
      getter bytes : Int64
      getter flow_id : Int64? # the History row this send recorded, when it recorded one

      def initialize(@id, @run_id, @position, @role, @ref_kind, @ref_id, @label, @method,
                     @url, @assertion, @outcome, @detail, @status, @duration_us, @bytes,
                     @flow_id)
      end
    end

    # One frozen exchange's PROVENANCE, Issue membership and shape — everything the Issues
    # detail, the project-wide Evidence tab, exports and markers need, and none of the bytes
    # (V26, #1038/#1039). Issue links are mutable and many-to-many; the snapshot fields and
    # hashes are not. An empty `issue_ids` is a deliberately retained orphan.
    #
    # `source_kind` reuses `LinkRefKind` because a snapshot is taken FROM a linkable thing
    # and the two vocabularies must not drift; only Flow and Repeater are ever written (a
    # fuzz or miner session has no single exchange to freeze), and `Evidence.freezable?`
    # is the one place that says so.
    struct IssueEvidenceMeta
      getter id : Int64
      getter issue_ids : Array(Int64)
      getter created_at : Int64 # unix micros — when the copy was TAKEN, not when the source ran
      getter source_kind : LinkRefKind
      getter source_id : Int64
      getter method : String
      getter url : String
      getter protocol : String?
      getter status : Int32?
      getter duration_us : Int64?
      getter error : String?
      getter? request_truncated : Bool
      getter? response_truncated : Bool
      getter request_sha256 : String
      getter response_sha256 : String? # nil = no response was stored (an errored send)
      getter bytes : Int64             # what the row costs against the evidence quota

      def initialize(@id, @issue_ids, @created_at, @source_kind, @source_id, @method, @url,
                     @protocol, @status, @duration_us, @error, @request_truncated,
                     @response_truncated, @request_sha256, @response_sha256, @bytes)
      end

      def orphaned? : Bool
        @issue_ids.empty?
      end

      # Flow source ids are negated when History deletes their row. Preserve the original id
      # for provenance while making it impossible for a direct id lookup to reach a successor.
      def source_detached? : Bool
        @source_kind.flow? && @source_id < 0
      end

      # `hist #12` / `repeater #3` — the source as the RELATED row and the toasts name it.
      def source_label : String
        "#{@source_kind.tag} ##{@source_id.abs}#{source_detached? ? " (deleted)" : ""}"
      end
    end

    # The frozen exchange itself: its meta plus the stored bytes, for the read-only viewer and
    # the raw export. Mirrors `FlowDetail` over `FlowRow`.
    record IssueEvidence, meta : IssueEvidenceMeta, request_head : Bytes, request_body : Bytes?,
      response_head : Bytes?, response_body : Bytes?

    # What an issue is apart from its notes: the columns every reader shares, whether it holds
    # the whole issue or a row of a list.
    abstract struct IssueBase
      getter id : Int64
      getter created_at : Int64
      getter updated_at : Int64
      getter title : String
      getter severity : Severity
      getter host : String?
      getter flow_id : Int64?
      getter status : Status
      getter cvss : String?

      # Resolve once per row. The Issues list, filters and exports all use the same score.
      getter cvss_score : Float64?
      @cvss_vector : Bool = false

      def initialize(@id, @created_at, @updated_at, @title, @severity, @host, @flow_id,
                     @status = Status::Open, @cvss : String? = nil)
        if r = @cvss.try { |c| Cvss.read(c) }
          @cvss_score = r[0]
          @cvss_vector = r[3]
        end
      end

      # Whether the stored string is a VECTOR rather than a bare score — the one thing a
      # reader cannot recover from the score alone, and what Markdown export uses to decide
      # whether there is a vector worth printing beside the number.
      def cvss_vector? : Bool
        @cvss_vector
      end

      # Attaching the notes cannot change the score or vector spelling.
      protected def initialize(row : IssueBase)
        @id, @created_at, @updated_at = row.id, row.created_at, row.updated_at
        @title, @severity, @host = row.title, row.severity, row.host
        @flow_id, @status = row.flow_id, row.status
        @cvss, @cvss_score, @cvss_vector = row.cvss, row.cvss_score, row.cvss_vector?
      end

      def with_notes(notes : String) : Issue
        Issue.new(self, notes)
      end
    end

    # An issue as a list reads it (`Store#issue_rows`). Notes are a whole writeup each, so a
    # reader that shows none of them must not be able to mistake "not loaded" for "empty".
    struct IssueRow < IssueBase
    end

    # A human-confirmed issue (DESIGN.md §6: the final output). Optionally linked
    # to a captured flow. One per project DB.
    struct Issue < IssueBase
      getter notes : String

      def initialize(id, created_at, updated_at, title, severity, host, flow_id, @notes,
                     status = Status::Open, cvss : String? = nil)
        super(id, created_at, updated_at, title, severity, host, flow_id, status, cvss)
      end

      def initialize(row : IssueBase, @notes : String)
        super(row)
      end
    end

    # A grouped Probe scan issue (V20): one row per distinct (code, host). Machine-found
    # (by the passive/active analyzer), as opposed to the human-confirmed `Issue`. The
    # affected URLs accumulate in `affected` (capped) while `hit_count` counts every
    # observation; `severity` rises to the max seen. Reuses the shared Severity/Status
    # enums; `status` lets a group be triaged (confirmed / false-positive / resolved) or
    # promoted to an Issue. `category` drives the filter lens and the project tech summary.
    struct ProbeIssue
      getter id : Int64
      getter code : String
      getter category : String
      getter host : String
      getter title : String
      getter severity : Severity
      getter status : Status
      getter hit_count : Int64
      getter affected : Array(String) # distinct affected URLs (parsed from JSON, capped)
      getter sample_flow_id : Int64?  # a representative source flow (may be pruned → nil)
      getter evidence : String?       # short snippet/header value/param name — NEVER a secret value
      getter first_seen : Int64       # unix micros
      getter last_seen : Int64
      getter sample_repeater_id : Int64? # representative Repeater tab when the hit came from Repeater
      # The History flow holding the probe that proved an ACTIVE finding (`Probe::Proof`), as
      # against `sample_flow_id`, the ordinary flow it was built from. nil for a passive finding.
      getter proof_flow_id : Int64?

      def initialize(@id, @code, @category, @host, @title, @severity, @status, @hit_count,
                     @affected, @sample_flow_id, @evidence, @first_seen, @last_seen,
                     @sample_repeater_id = nil, @proof_flow_id = nil)
      end

      # The flow that best shows the finding: the proving probe, else the captured sample.
      def evidence_flow_id : Int64?
        @proof_flow_id || @sample_flow_id
      end
    end

    # The Probe tab's LIST projection of the same row (`Store#probe_issue_rows`): every
    # `ProbeIssue` field except the affected-URL list, which is replaced by its COUNT, taken in
    # SQL. A list draws `×N`; parsing up to PROBE_AFFECTED_CAP URLs per row to get N was most
    # of what a reload cost. A separate type rather than a `ProbeIssue` with an empty list, so
    # a caller that needs the URLs cannot compile against a row that does not carry them — it
    # fetches the full row (`get_probe_issue`) instead.
    struct ProbeIssueRow
      getter id : Int64
      getter code : String
      getter category : String
      getter host : String
      getter title : String
      getter severity : Severity
      getter status : Status
      getter hit_count : Int64
      getter affected_count : Int32
      getter sample_flow_id : Int64?
      getter evidence : String?
      getter first_seen : Int64
      getter last_seen : Int64
      getter sample_repeater_id : Int64?
      getter proof_flow_id : Int64?

      def initialize(@id, @code, @category, @host, @title, @severity, @status, @hit_count,
                     @affected_count, @sample_flow_id, @evidence, @first_seen, @last_seen,
                     @sample_repeater_id = nil, @proof_flow_id = nil)
      end

      # The flow that best shows the finding: the proving probe, else the captured sample.
      def evidence_flow_id : Int64?
        @proof_flow_id || @sample_flow_id
      end
    end

    # Either shape of a probe finding — what code that reads only the shared fields (the
    # Probe filter, the list's lenses) accepts.
    alias AnyProbeIssue = ProbeIssue | ProbeIssueRow

    # Which side of a flow a Match&Replace rule rewrites. Stored as the lowercase
    # member name ("request"/"response").
    enum RuleTarget
      Request
      Response

      # TOTAL, like `RuleOp.from_label` and `MatchKind.from_label` beside it: an unrecognised
      # label reads as the CLI's own default rather than raising. `Enum.parse` is what this
      # was, and `Store#match_rules` reads the column straight into it — so one `match_rules`
      # row whose `target` had drifted (a hand-edited DB, a project file from a build whose
      # label set differs; the table carries no CHECK constraint) took `gori run rewriter
      # list` down with an `ArgumentError` backtrace, through `Rules.merged`. Two of the four
      # enum fields on that row were already total and two were not, which is the whole bug.
      #
      # This is not a hole in input validation: CLI and MCP writes still refuse a bad label.
      # Settings intentionally retains an unknown string for forward-compatible round trips.
      # `from_label` is only the total enum projection; `Store#match_rules` carries the raw
      # value into `MatchRule`, whose `inert?` guard prevents the projection from running.
      def self.from_label(s : String) : RuleTarget
        from_label?(s) || Request
      end
    end
    lowercase_label RuleTarget

    # Which PART of a message a Match&Replace rule rewrites: the HEAD (request/
    # status line + headers), the BODY (the entity — de-chunked, but not
    # decompressed), or `Ws` — a WebSocket MESSAGE carried by an upgraded (101) flow,
    # reassembled to FIN. Stored as the lowercase member name ("head"/"body"/"ws");
    # pre-body rules migrate to `head` (V30 default), so old rows keep their exact meaning.
    #
    # `Ws` is deliberately its OWN member rather than a reuse of `Body` (#500): a WS
    # message is neither a head nor an entity body, and folding it into `Body` would make
    # every existing `reqbody:` rule start rewriting WebSocket frames — a silent behaviour
    # change on live operator config. Direction comes from `RuleTarget` the same way it
    # does for the other parts: Request ⇒ client→server ("out"), Response ⇒ server→client
    # ("in").
    enum RulePart
      Head
      Body
      Ws

      # Total for the reason `RuleTarget.from_label` gives: a stored row must not raise on the
      # way out of the store. `head` remains the legacy enum projection, and the raw database
      # label is preserved beside it so this fallback cannot make the row executable.
      def self.from_label(s : String) : RulePart
        from_label?(s) || Head
      end

      # One-letter tag for a rule row (the TUI Rewriter list and `gori run rewriter`).
      # Exhaustive on purpose — a future member must not silently render as an existing
      # one, which is exactly how the two-way `part.body? ? 'B' : 'H'` ternary this
      # replaced would have shown a WS rule as a head rule.
      def badge : Char
        case self
        in Head then 'H'
        in Body then 'B'
        in Ws   then 'W'
        end
      end
    end
    lowercase_label RulePart

    # What a Match&Replace rule DOES. `Replace` is the classic find/replace over the
    # selected PART (head or body). The three header ops act on the HEAD by header NAME
    # (case-insensitive), so a user never has to hand-craft a substring that spans the
    # exact header text: `AddHeader` appends a `Name: value` line, `SetHeader` replaces
    # an existing header's value (or appends when absent), `RemoveHeader` drops every
    # matching header line. Header ops carry the header NAME in `pattern` and the value
    # in `replacement` (empty for `RemoveHeader`). Stored lowercase; default `replace`
    # so every pre-op rule keeps its exact meaning.
    #
    # `Pipe` (#818) is the second odd one: it does not carry its replacement, it COMPUTES it.
    # `pattern` selects the region exactly as `Replace` does (literal or regex, per
    # `match_kind`), and `replacement` holds an ARGV — the operator's own command, exec'd with
    # no shell, fed the matched bytes on stdin, its stdout taken as the replacement
    # (`Gori::ProcessHook`). It is the one op whose effect is not derivable from the row, which
    # is why every surface renders it as `pipe` rather than as a replacement string, and why a
    # peer creating one gets a louder announcement than a peer creating any other rule
    # (`PeerNotices`).
    #
    # `ShortCircuit` (#511) is the odd one out and deliberately so: the other four REWRITE a
    # message that already exists, this one ANSWERS the request and `Upstream.dial` is never
    # reached. It carries the request match in `pattern` (literal or regex, like `Replace`)
    # and the canned response in `replacement` — a raw response head, optionally a blank line
    # and an inline body — with `body_file` as the alternative body source. It is always
    # request-side and head-matched; `Rules`/the surfaces force that, the way header ops are
    # forced head-only.
    enum RuleOp
      Replace
      AddHeader
      SetHeader
      RemoveHeader
      ShortCircuit
      Pipe
      # Edit a JSON body or WebSocket message by path (#1599): `pattern` is a `JsonPath`,
      # `replacement` the new value as JSON TEXT. `JsonRemove` ignores `replacement`, the way
      # `RemoveHeader` does. Both splice bytes (`JsonSpans.edit`) and never re-serialize.
      JsonSet
      JsonRemove

      def label : String
        case self
        in RuleOp::Replace      then "replace"
        in RuleOp::AddHeader    then "add_header"
        in RuleOp::SetHeader    then "set_header"
        in RuleOp::RemoveHeader then "remove_header"
        in RuleOp::ShortCircuit then "short_circuit"
        in RuleOp::Pipe         then "pipe"
        in RuleOp::JsonSet      then "json_set"
        in RuleOp::JsonRemove   then "json_remove"
        end
      end

      def self.from_label?(s : String) : RuleOp?
        values.find { |v| v.label == s }
      end

      def self.from_label(s : String) : RuleOp
        from_label?(s) || Replace
      end

      # A header-name-keyed op (mutates the HEAD by name, not a substring gsub). Header
      # ops are head-only regardless of a rule's `part`.
      #
      # An explicit list, not `!replace? && !short_circuit?`. That negation read "everything
      # that is not one of the two ops I know about", so ADDING `Pipe` silently made it a
      # header op: `normalize_shape` would have forced every pipe rule onto the head, the
      # `ws`/`body` refusals in the CLI and MCP would have fired on shapes that are legal, and
      # `apply` would have routed its bytes into `head_set_header`. A predicate that decides
      # what an op DOES has to name the ops it is true for.
      def header? : Bool
        add_header? || set_header? || remove_header?
      end

      # A JSON-path op: body or ws only, `pattern` read by `JsonPath`. An explicit list for the
      # reason `header?` gives.
      def json? : Bool
        json_set? || json_remove?
      end

      # Does this op run an EXTERNAL COMMAND when it fires? True only for `Pipe`. The trust
      # boundary the surfaces mark and `PeerNotices` raises its voice about — see the enum's
      # own comment and `Gori::ProcessHook`.
      def executes? : Bool
        pipe?
      end

      # Does this op REWRITE bytes in flight? False only for `ShortCircuit`, which produces
      # a response instead. The rewrite hot path counts and selects on this, so a stub rule
      # never costs a head/body rewrite its mutex + select — and, more importantly, its
      # `replacement` (a whole HTTP response) is never gsub'd into live traffic.
      def rewrite? : Bool
        !short_circuit?
      end

      # Does `Rules#substitute` resolve `$NAME` tokens in this op's `replacement`? False only
      # for `ShortCircuit`: a stub is a whole response the operator authored, sent exactly as
      # written (`Rules#stub_for` never expands it), so a `$token` in it is literal body text.
      # The env-grammar migration keys on this — re-spelling a stub's bytes would change what
      # gori answers with, not how a reference resolves (P7).
      def expands_tokens? : Bool
        !short_circuit?
      end
    end

    # How a `Replace` rule matches: a `Literal` substring or a `Regex` (with $1/\1
    # capture-group interpolation in the replacement). Stored lowercase; default
    # `literal` so pre-regex rules keep their exact meaning. Ignored by header ops.
    enum MatchKind
      Literal
      Regex

      def self.from_label(s : String) : MatchKind
        from_label?(s) || Literal
      end
    end
    lowercase_label MatchKind

    # WHERE a `ShortCircuit` rule's answer comes from (#1237). Every other op ignores it.
    #
    #   - `Inline` / `File`: the stub in `replacement`, its body from `body_file` when that is
    #     set. The two behave the same at request time (a legacy row carries only `body_file`),
    #     and differ only in what a surface lets the operator edit.
    #   - `Dir`: map-local. `body_file` names a DIRECTORY and the request path picks a file in
    #     it (`RuleStub::MapLocal`); `replacement` is an optional head template.
    #   - `Fault`: no response at all — the connection is closed, reset or held
    #     (`RespondArgs#fault`); `replacement` stays EMPTY, so an older binary, which reads this
    #     row as an inline stub, fails its head parse and answers the 502 stub.
    #
    # A sub-kind rather than new `RuleOp` members, on purpose: see `Schema::V33`.
    enum RespondKind
      Inline
      File
      Dir
      Fault

      # The sub-kind a row written before `respond` existed means: a `body_file` made it a file
      # stub. Used where the column (or the settings key) is absent, never over a stored label.
      def self.implied(body_file : String) : RespondKind
        body_file.empty? ? Inline : File
      end
    end
    lowercase_label RespondKind

    # What a `Fault` rule does to the connection instead of answering (#1237).
    #
    #   - `Close`: FIN with no response bytes.
    #   - `Reset`: `SO_LINGER 0` then close — a TCP RST on the client socket.
    #   - `Hang`: hold without answering until the client gives up, bounded by
    #     `RespondArgs#hang_ms` so it cannot pin a connection slot forever (P6).
    enum FaultKind
      Close
      Reset
      Hang
    end
    lowercase_label FaultKind

    # The parameters of a short-circuit sub-kind, stored as a small JSON object in
    # `match_rules.respond_args` (and the `respond_args` key of a global rule). `""` is `{}`.
    #
    # `parse` never raises and never guesses: a key this binary does not know, a value of the
    # wrong type or out of range, or an unknown fault kind comes back as an error STRING, and
    # `MatchRule` turns that into `inert?` — the #1242 contract, applied to this field. A future
    # gori's `"throttle"` must not run here as a rule that merely lost its throttle.
    struct RespondArgs
      # Ceiling on `delay_ms` and `hang_ms`. Each held connection pins a fiber, an fd and one of
      # `Server::MAX_CONNECTIONS` slots for the whole wait (P6).
      MAX_WAIT_MS = 120_000
      # A `hang` without its own bound holds for the client read timeout
      # (`Proxy::SocketTuning::CLIENT_IO_TIMEOUT`, 30 s) — the wait a client would have met from
      # gori itself.
      DEFAULT_HANG_MS = 30_000
      KEYS            = %w[strip_prefix fallthrough fault delay_ms hang_ms]

      getter strip_prefix : String
      getter? fallthrough : Bool
      getter fault : FaultKind?
      getter delay_ms : Int32
      getter hang_ms : Int32

      def initialize(@strip_prefix = "", @fallthrough = false, @fault = nil,
                     @delay_ms = 0, @hang_ms = DEFAULT_HANG_MS)
      end

      def self.parse(raw : String) : RespondArgs | String
        return new if raw.strip.empty?
        obj = begin
          JSON.parse(raw).as_h?
        rescue JSON::ParseException
          nil
        end
        return "respond_args is not a JSON object" unless obj
        obj.each { |key, val| key_error(key, val).try { |e| return e } }
        # Every key present is known and well-typed by now (`key_error`).
        new(obj["strip_prefix"]?.try(&.as_s) || "",
          obj["fallthrough"]?.try(&.as_bool) || false,
          obj["fault"]?.try { |f| f.as_s?.try { |l| FaultKind.from_label?(l) } },
          obj["delay_ms"]?.try { |v| wait_ms(v) } || 0,
          obj["hang_ms"]?.try { |v| wait_ms(v) } || DEFAULT_HANG_MS)
      end

      # Why one key cannot be read, or nil when it can.
      private def self.key_error(key : String, val : JSON::Any) : String?
        case key
        when "strip_prefix" then "respond_args.strip_prefix is not a string" unless val.as_s?
        when "fallthrough"  then "respond_args.fallthrough is not a boolean" if val.as_bool?.nil?
        when "fault"
          return nil if val.raw.nil? # the listing's own `"fault": null` reads back as no fault
          label = val.as_s?
          return "respond_args.fault is not a string" unless label
          "unknown fault #{label.inspect}" unless FaultKind.from_label?(label)
        when "delay_ms", "hang_ms"
          "respond_args.#{key} is not 0..#{MAX_WAIT_MS}" unless wait_ms(val)
        else
          "unknown respond_args key #{key.inspect}"
        end
      end

      private def self.wait_ms(val : JSON::Any) : Int32?
        n = val.as_i64?
        n && 0 <= n <= MAX_WAIT_MS ? n.to_i32 : nil
      end

      # These args with only what `respond` (and, for a fault, `fault`) reads: the rest go back to
      # their defaults. What a surface applies when the operator switches a rule to a different
      # answer, so a setting the new one ignores is not carried over for `respond_error` to refuse.
      def for(respond : RespondKind, fault : FaultKind?) : RespondArgs
        dir = respond.dir?
        f = respond.fault? ? fault : nil
        RespondArgs.new(dir ? @strip_prefix : "", dir && @fallthrough, f, @delay_ms,
          f == FaultKind::Hang ? @hang_ms : DEFAULT_HANG_MS)
      end

      # The stored spelling: only the keys that differ from the defaults, in `KEYS` order, and
      # `""` when none do — so a plain stub's row keeps an empty column.
      def to_stored : String
        return "" if self == RespondArgs.new
        JSON.build { |j| j.object { write_fields(j, all: false) } }
      end

      # Every field, for a listing (`gori run rewriter list --json`, MCP `list_rules`).
      def to_json(j : JSON::Builder) : Nil
        j.object { write_fields(j, all: true) }
      end

      private def write_fields(j : JSON::Builder, all : Bool) : Nil
        j.field "strip_prefix", @strip_prefix if all || !@strip_prefix.empty?
        j.field "fallthrough", @fallthrough if all || @fallthrough
        if f = @fault
          j.field "fault", f.label
        elsif all
          j.field "fault", nil
        end
        j.field "delay_ms", @delay_ms if all || @delay_ms != 0
        j.field "hang_ms", @hang_ms if all || @hang_ms != DEFAULT_HANG_MS
      end
    end

    # WHERE a Match & Replace rule lives, which is also WHO it applies to. A `Project` rule is a
    # row in this project's `match_rules` table; a `Global` rule lives in settings.json
    # (`rewriter.rules`) and applies in EVERY project, so a standing policy ("strip CSP on
    # *.corp.internal") outlives the engagement it was written during. The same global-base /
    # project-layer split `Probe.custom_rules` and `Env.effective_vars` already rest on.
    #
    # The scope is part of a rule's IDENTITY, not just a property of it: the two stores number
    # their rules independently (SQLite rowids on one side, a settings counter on the other), so
    # `id` alone does not name a rule. Every mutator on `Rules` takes the PAIR, and every surface
    # that addresses a rule by id (`gori run rewriter`, the MCP rule tools) carries a `scope`
    # alongside it.
    enum RuleScope
      Project
      Global

      # Unknown → Project. Same tolerant shape `MatchKind.from_label` has, and the safe
      # direction: a mistyped scope addresses THIS project rather than every future one.
      def self.from_label(s : String) : RuleScope
        s.downcase == "global" ? Global : Project
      end

      # The one-letter column the Rewriter list and `gori run rewriter` print.
      def badge : String
        global? ? "G" : "P"
      end
    end
    lowercase_label RuleScope

    # A Match&Replace rule by its identity (#1589): `id` alone names two rules (see `RuleScope`).
    # Spelled `project/4` / `global/3` everywhere a surface prints or parses one.
    record RuleRef, scope : RuleScope, id : Int64 do
      # The `rewritten_by` of a flow no rule changed — `[]` on every surface, not `null`.
      NONE = [] of RuleRef

      def to_s(io : IO) : Nil
        io << scope.label << '/' << id
      end

      # `{"scope": "project", "id": 4}` — MCP and `gori run` alike.
      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "scope", scope.label
          json.field "id", id
        end
      end

      def self.parse?(text : String) : RuleRef?
        scope, _, id = text.partition('/')
        s = RuleScope.from_label?(scope.downcase)
        n = id.to_i64?
        s && n && n > 0 ? new(s, n) : nil
      end
    end

    # What Match&Replace did to one side of a flow (#1589): the rules that changed its bytes, and
    # the bytes they replaced (`head` nil keeps hits only). `body` nil means the stored body is
    # the original.
    record Rewrite, hits : Array(RuleRef), head : Bytes? = nil, body : Bytes? = nil

    # A Match&Replace rule (the "Rewriter" tab): rewrites a request/response HEAD
    # (request line + headers) or BODY (the entity body) in flight. Human-authored (P4),
    # persisted per project. `op` selects the action (replace / add-set-remove header);
    # for `Replace`, `match_kind` picks literal vs regex and `part` picks head vs body.
    # `replacement` may be empty (delete `pattern` / remove header). `name` is an optional
    # label; `host` is an optional glob that scopes the rule to matching hosts ("" = all).
    # A body rule buffers + re-frames the message in flight (Content-Length synced); a
    # head rule streams the body untouched (P6). See `Rules` / `ClientConn`.
    #
    # `body_file` belongs to `ShortCircuit` alone: a path whose bytes become the stub body,
    # instead of the inline body in `replacement`. Empty = inline (and every other op ignores
    # it entirely). For a `respond: dir` rule it names the DIRECTORY the request path is mapped
    # into instead (`RespondKind`).
    #
    # `scope` says which store the rule came out of (see `RuleScope`) and `enabled` is always
    # the EFFECTIVE state in THIS project — for a global rule that is its own default unless
    # this project overrides it, which is what `overridden?` reports. The proxy path reads
    # `enabled?` and nothing else, so a per-project override needs no second gate anywhere
    # below `Rules.merged`.
    struct MatchRule
      getter id : Int64
      getter? enabled : Bool
      getter target : RuleTarget
      getter part : RulePart
      getter pattern : String
      getter replacement : String
      getter op : RuleOp
      getter match_kind : MatchKind
      getter name : String
      getter host : String
      getter body_file : String
      getter scope : RuleScope
      # Whether THIS project overrides the global default of `enabled`. Always false for a
      # project rule — there is no default to disagree with. See `Store#rewriter_overrides`.
      getter? overridden : Bool
      # The enum fallbacks above keep a drifted row readable by older callers. Carry its raw
      # spelling beside those projections so the row stays visible and, via `inert?`, cannot
      # accidentally run as one of those defaults. Settings rows already store these labels as
      # strings; project rows need the same provenance after the SQLite read.
      getter unknown_target : String?
      getter unknown_part : String?
      getter unknown_op : String?
      getter unknown_match_kind : String?
      getter unknown_keys : Array(String)?
      # A `ShortCircuit` rule's sub-kind and its raw parameters (#1237) — see `RespondKind` and
      # `RespondArgs`. `respond_args` is kept RAW so a row this binary cannot read is written
      # back unchanged; `args` is its parse, done once here rather than per request.
      getter respond : RespondKind
      getter respond_args : String
      getter unknown_respond : String?
      getter args : RespondArgs
      # Why `respond_args` did not parse, or nil. Only a short-circuit rule is made inert by it:
      # no other op reads the field.
      getter respond_args_error : String?

      def initialize(@id, @enabled, @target, @part, @pattern, @replacement,
                     @op = RuleOp::Replace, @match_kind = MatchKind::Literal,
                     @name = "", @host = "", @body_file = "",
                     @scope = RuleScope::Project, @overridden = false,
                     @unknown_target = nil, @unknown_part = nil,
                     @unknown_op = nil, @unknown_match_kind = nil,
                     @unknown_keys = nil,
                     @respond = RespondKind::Inline, @respond_args = "",
                     @unknown_respond = nil)
        parsed = RespondArgs.parse(@respond_args)
        if parsed.is_a?(String)
          @args = RespondArgs.new
          @respond_args_error = parsed
        else
          @args = parsed
          @respond_args_error = nil
        end
      end

      def global? : Bool
        @scope.global?
      end

      # Unknown labels are preserved for display and deletion, but never interpreted as the
      # defaults returned by `from_label`. One shared predicate guards both rewrite and stub
      # selection, as well as every surface that wants to describe the row as usable.
      #
      # The respond fields count only on a short-circuit rule, the one op that reads them.
      def inert? : Bool
        !@unknown_target.nil? || !@unknown_part.nil? || !@unknown_op.nil? || !@unknown_match_kind.nil? ||
          !@unknown_keys.nil? || (@op.short_circuit? && (!@unknown_respond.nil? || !@respond_args_error.nil?))
      end

      def active? : Bool
        enabled? && !inert?
      end

      def target_label : String
        @unknown_target || @target.label
      end

      def part_label : String
        @unknown_part || @part.label
      end

      def op_label : String
        @unknown_op || @op.label
      end

      def match_kind_label : String
        @unknown_match_kind || @match_kind.label
      end

      def respond_label : String
        @unknown_respond || @respond.label
      end

      def inert_reason : String?
        labels = [] of String
        labels << "op #{@unknown_op.inspect}" if @unknown_op
        labels << "target #{@unknown_target.inspect}" if @unknown_target
        labels << "part #{@unknown_part.inspect}" if @unknown_part
        labels << "match_kind #{@unknown_match_kind.inspect}" if @unknown_match_kind
        if keys = @unknown_keys
          labels << (keys.size == 1 ? "key #{keys.first.inspect}" : "keys #{keys.map(&.inspect).join(", ")}")
        end
        if @op.short_circuit?
          labels << "respond #{@unknown_respond.inspect}" if @unknown_respond
          if (err = @respond_args_error) && labels.empty?
            return "#{err} (newer gori?)"
          end
        end
        labels.empty? ? nil : "unknown #{labels.join(", ")} (newer gori?)"
      end
    end

    # An extract rule (#501): the READ half of a session binding. It observes a response
    # and writes ONE named value into the in-memory binding table; the WRITE half is an
    # ordinary `MatchRule` whose `replacement` says `$NAME`.
    #
    # The RULE persists here. The VALUE never does — not in this table, not in settings.json,
    # not anywhere on disk. A restored token is stale by construction (minutes to days old on
    # reopen) and would produce exactly the 401s this feature exists to remove; re-extracting
    # costs one request, so there is nothing to save.
    #
    # No `position` column, unlike `match_rules`: ordering is only meaningful among
    # transformations that compose on the same bytes, and an extract rule produces no bytes.
    # Two extract rules can never contend either — `name` is UNIQUE, which is the
    # one-name-one-writer invariant the design rests on, enforced by the storage layer as
    # well as by `Bindings#validate`.
    #
    # `match_filter` is an `InterceptFilter` source string (the same boolean grammar the
    # conditional-intercept bar uses, evaluated against a live in-flight message), NOT a
    # sixth dialect. `host` is the same glob dialect `match_rules.host` uses.
    struct ExtractRule
      getter id : Int64
      getter? enabled : Bool
      # The binding name, WITHOUT the `$` prefix. Always a valid `Env` key.
      getter name : String
      getter match_filter : String
      getter kind : Gori::ExtractKind
      getter selector : String
      getter pos_start : Int32
      getter pos_end : Int32
      getter host : String

      def initialize(@id, @enabled, @name, @match_filter, @kind,
                     @selector = "", @pos_start = 0, @pos_end = 0, @host = "")
      end

      def token_loc : Gori::TokenLoc
        Gori::TokenLoc.new(@kind, @selector, @pos_start, @pos_end)
      end

      # Body-scoped kinds need the response entity; head-scoped ones read parsed headers
      # alone. Slice 1 extracts only from `Repeater::Sender` results, which always carry a
      # full body, so nothing gates on this yet — it is what Slice 2's proxy-side observer
      # will count to decide whether a response has to be buffered at all.
      def body_scoped? : Bool
        !(@kind.cookie? || @kind.header?)
      end
    end

    # --- user-defined History column (#819) ------------------------------------------------
    #
    # An extract descriptor the LIST draws. Shaped like `ExtractRule` above and reading through
    # the same `Gori::TokenExtract` engine (P1/P3 — there is no second value-extraction
    # grammar), with the two axes a displayed value needs and a bound one does not: `position`,
    # because columns are read left to right, and `side`, because the value an operator wants in
    # the list is as often on the request as on the response.
    #
    # No `enabled` flag: a column the operator does not want takes cells from HOST and PATH, so
    # the honest off switch is deleting it — and unlike a colour rule there is no state (a
    # matched filter, a bound name) that a disabled row would preserve.
    struct DisplayColumn
      getter id : Int64
      # 0-based order, left to right. Ties broken by id so the order is total.
      getter position : Int32
      # What the column head says. Drawn UPPERCASED and truncated to the cell.
      getter label : String
      getter side : Gori::MessageSide
      getter kind : Gori::ExtractKind
      getter selector : String
      getter pos_start : Int32
      getter pos_end : Int32
      # Cell width in terminal cells; 0 means "auto" — `DisplayColumns::DEFAULT_WIDTH`.
      getter width : Int32

      def initialize(@id, @position, @label, @side, @kind,
                     @selector = "", @pos_start = 0, @pos_end = 0, @width = 0)
      end

      def token_loc : Gori::TokenLoc
        Gori::TokenLoc.new(@kind, @selector, @pos_start, @pos_end)
      end

      # Head-scoped kinds read the parsed header block alone; the other three need the decoded
      # entity, which is what makes a column expensive enough to want the body read capped.
      def body_scoped? : Bool
        !(@kind.cookie? || @kind.header?)
      end

      # The descriptor as `gori run ls --column` spells it, and as the editor's detail line reads
      # it back: `[LABEL=]side:kind:selector`.
      #
      # The `LABEL=` prefix is emitted only when the label is not the one the grammar would have
      # derived anyway — and emitting it at all is the point: the editor card renders this line
      # under a comment promising it is typeable into the CLI, and without the prefix a column
      # the operator named `RID` came back as one named `x-request-id`.
      def spec : String
        tail = @kind.position? ? "#{@pos_start}:#{@pos_end}" : @selector
        body = "#{@side.label}:#{@kind.label}:#{tail}"
        derived = Gori::DisplayColumns.default_label(@kind, @selector, @pos_start, @pos_end)
        @label == derived ? body : "#{@label}=#{body}"
      end
    end

    # The six BUILT-IN colours a Colormarker rule can name — a VOCABULARY, and nothing else.
    #
    # It is not the type of `ColorRule#color` (that is a plain label string, so a user-defined
    # custom colour's name can flow through it too) and it PARSES nothing: `Tui::Theme.mark_color`
    # takes the label directly and is the one resolver. What this enum still supplies is the list
    # of words — the ones the pickers offer and the CLI/MCP validate an argument against, via
    # `Settings::COLORMARKER_COLORS`.
    #
    # NOT an arbitrary set: they are exactly the ones `Tui::Theme.marker_hue` already vets as
    # "maximally separated and present in every palette" (built-in and custom themes, which
    # inherit a base), so a built-in rule reads the same on a dark theme and a light one without
    # storing a single hex value. A CUSTOM colour, by contrast, carries an absolute hex
    # (`Settings::ColormarkerColor`) and does not track the theme — that is the trade an operator
    # makes by defining their own.
    #
    # No grey: a `Theme.muted` block on the canvas reads as chrome, not as a mark.
    enum MarkerColor
      Red
      Orange
      Yellow
      Green
      Blue
      Purple
    end
    lowercase_label MarkerColor

    # HOW a Colormarker rule paints its row. `Full` tints the whole row's background; `Strip`
    # paints one saturated cell in a narrow column History reserves ahead of TIME.
    #
    # The two defaults are deliberately different and that asymmetry is the point: parsing an
    # unknown label yields `Strip`, while every surface that CREATES a rule offers `Full`. A
    # mis-parsed strip rule paints one cell and cannot hide the cursor band; a mis-parsed full
    # rule repaints an entire row. But an operator typing `colormarker add --color=red` means
    # "make the row red", so the ask, not the fallback, is what creation follows.
    enum MarkerStyle
      Full
      Strip

      def self.from_label(s : String) : MarkerStyle
        s.downcase == "full" ? Full : Strip
      end
    end
    lowercase_label MarkerStyle

    # A Colormarker rule: paint the History rows whose flow matches `match_filter` in `color`,
    # using `style`. DISPLAY ONLY — nothing here reaches the proxy. A rule paints a row that
    # has already been captured, so unlike a `MatchRule` an over-broad one costs an operator a
    # misleading list, never a modified message.
    #
    # `match_filter` is a HISTORY QL string — the same grammar, the same field set and the same
    # answers as the filter bar above the list it paints. It is still the grammar `ExtractRule`
    # uses and the conditional-intercept bar speaks (they share `FilterAst`, and `InterceptFilter`
    # is a subset of QL's vocabulary, not a dialect of it).
    #
    # This used to say "NOT QL: QL compiles to SQL against the flows table, and there is no query
    # to run when the row is already in hand on the render path". That is still true of every
    # field a `FlowRow` can answer, and `Colormarker` still answers those in memory with no query
    # at all. It was wrong about the rest: for `body:`/`header:`/`size:`/`dur:` there IS a query
    # to run, it is bounded by the screenful of ids being painted, and the price of not running
    # it was `body:` parsing fine and painting nothing. See `Colormarker`'s class header for the
    # tier split.
    #
    # No `host` field, unlike `MatchRule` and `ExtractRule`: `host:` inside the filter is the
    # same statement, and a second host axis would make "which one wins" a question with no
    # good answer. The cost is that the filter's `host:` is a plain lowercase SUBSTRING rather
    # than the DNS-label-boundary glob `Rules.host_matches?` implements — so `host:alpha.test`
    # also paints `xalpha.test`. Every surface that accepts a condition says so in those words.
    #
    # Colour rules RESOLVE where rewrite rules COMPOSE: the first enabled match wins and the
    # rest are never consulted. Order is therefore the operator's precedence statement ("red
    # 5xx above yellow 4xx"), which is why every surface that can create a rule can reorder one.
    #
    # `scope` says which store the rule came out of (see `RuleScope`) and `enabled` is always
    # the EFFECTIVE state in THIS project, exactly as on `MatchRule`.
    struct ColorRule
      getter id : Int64
      getter? enabled : Bool
      getter name : String
      getter match_filter : String
      # The colour LABEL, not the `MarkerColor` enum: it is one of the six built-in words
      # (which resolve through the active theme, `Tui::Theme.mark_color`) OR the name of a
      # user-defined custom colour (which carries an absolute hex in `Settings::ColormarkerColor`).
      # Stored as a string on both sides of the scope boundary already — settings.json `color`
      # and the `color_rules.color` TEXT column — so the in-memory type now matches the wire type,
      # and a name the built-in enum could not hold (a custom's) survives a round trip.
      getter color : String
      getter style : MarkerStyle
      getter scope : RuleScope
      # Whether THIS project overrides the global default of `enabled`. Always false for a
      # project rule. See `Store#colormarker_overrides`.
      getter? overridden : Bool

      def initialize(@id, @enabled, @match_filter, @color = "yellow",
                     @style = MarkerStyle::Full, @name = "",
                     @scope = RuleScope::Project, @overridden = false)
      end

      def global? : Bool
        @scope.global?
      end
    end

    # One row of this project's saved-History-view library (`saved_views`, V18). The global
    # counterpart lives in settings.json (`Settings::SavedView`); both fold into the runtime
    # `SavedViews::View` list through `SavedViews.merged`.
    #
    # A record rather than a struct with a scope field: unlike `ColorRule`, the scope is not
    # carried here — `SavedViews::View` is the type every surface handles, and this one exists
    # only to name the three columns the read projection produces.
    record SavedViewRow,
      id : Int64,
      name : String,
      query : String

    # A per-project user-defined Probe match rule (probe_custom_rules, V38). String/regex match
    # over one region of a captured flow (side × region); `severity` stamps the emitted finding.
    # The global-scope counterpart lives in settings.json (Settings::ScanRule); both fold into the
    # runtime Probe::CustomRule via Probe.custom_rules.
    struct ProbeCustomRule
      getter id : Int64
      getter title : String
      getter description : String
      getter side : String   # "request" | "response"
      getter region : String # "whole" | "header" | "body"
      getter kind : String   # "string" | "regex"
      getter pattern : String
      getter severity : Severity
      getter? enabled : Bool

      def initialize(@id, @title, @description, @side, @region, @kind, @pattern, @severity, @enabled)
      end
    end

    # A persisted Repeater workbench tab: the editable request plus the LAST send
    # response (V11 — head/body/error/duration; all nil until the first send).
    # Shared across sessions on the same project — the TUI reconciles local tabs
    # against these rows by `id` on the data_version poll.
    struct RepeaterRecord
      getter id : Int64
      getter target : String
      getter request : Bytes
      getter? http2 : Bool
      getter? auto_content_length : Bool
      # The source flow; nil for a draft, and for a capture that names no flow here (`captured?`).
      getter flow_id : Int64?
      # Whether these bytes came from a capture. The provenance question is this one, never
      # `flow_id`: see `Store::CAPTURED`.
      getter? captured : Bool
      getter position : Int32
      getter response_head : Bytes?
      getter response_body : Bytes?
      getter response_error : String?
      getter response_duration_us : Int64?
      # nil when an older project did not record whether the body was cut.
      getter response_incomplete : Bool?
      getter name : String? # custom sub-tab label (nil = derive from the request)
      getter sni : String?  # custom TLS SNI host (nil = present the target host)
      getter tags : String? # V31: space-joined flat tags (nil = untagged)
      # Send the operator's own `Sec-WebSocket-Key` instead of a fresh one (Schema V7).
      # Off by default — regeneration stays what every existing session does. See
      # `WsEngine.build_handshake` for why this is opt-in and not simply fixed.
      getter? ws_keep_key : Bool
      # The operator overrode WebSocket auto-detection: send this handshake as a plain HTTP
      # request and read the response as a response (Schema V11). Off by default — auto-detect
      # stays what every existing session does. The request bytes are untouched either way, and
      # the tab's `ws_messages` rows survive the override, so it is reversible without loss.
      getter? ws_http_only : Bool
      # The TLS fingerprint preset this tab sends with (Schema V22), or nil for "use the
      # destination's outbound-TLS policy" — which is what every tab meant before #844 and
      # still means today. PER TAB, so two tabs against one host can dial two different
      # ClientHellos; a reopened tab sends the one it was saved with.
      getter tls_preset : String?
      # SHA-256 of the request that was SENT to get `response_head` (Schema V28) — the saved
      # request bytes as this row held them at that moment, hashed the way
      # `Evidence::Snapshot#request_sha256` hashes them.
      #
      # The row's request is mutable and its response is not rewritten with it, so this is the
      # only thing that can say whether the pair still describes one exchange. nil = NOT
      # RECORDED (a response persisted before V28, or by a projection that does not select the
      # column), which is an unknown rather than a verdict — see `Evidence.from_repeater`.
      getter response_request_sha256 : String?
      # Byte length of the stored (wire, undecoded) response body, read without the BLOB
      # (`repeaters_mcp`). nil from the projections that do not select it, and for a row with
      # no stored response.
      getter response_body_size : Int64?

      # The columns `Store#update_repeater` writes, for telling whether a row still holds what
      # its reader saw. Neither the label nor the answer: those have writes of their own.
      def request_side
        {@target, @request, @http2, @auto_content_length, @sni, @ws_keep_key, @ws_http_only, @tls_preset, @http3}
      end

      # The record without the answer's bytes, for a holder that compares the request side and
      # must not keep a response alive after the tab has a newer one.
      def without_answer : RepeaterRecord
        copy = self
        copy.drop_answer
        copy
      end

      protected def drop_answer : Nil
        @response_head = @response_body = nil
      end

      def initialize(@id, @target, @request, @http2, @auto_content_length, flow_id : Int64?, @position,
                     @response_head = nil, @response_body = nil, @response_error = nil,
                     @response_duration_us = nil, @name = nil, @sni = nil,
                     @tags = nil, @ws_keep_key = false, @ws_http_only = false,
                     @tls_preset = nil, @response_request_sha256 = nil, @response_body_size = nil,
                     @http3 = false, @response_incomplete = nil)
        @captured = !flow_id.nil?
        @flow_id = flow_id unless flow_id == CAPTURED
      end

      # V56: sends over HTTP/3. Wins over `http2?`, which the toggle leaves false beside it.
      getter? http3 : Bool
    end

    # A persisted Fuzzer/Intruder session: the marked template (with §…§ positions)
    # plus `Fuzz::SessionConfig` JSON (mode / payload sets / matchers /
    # engine opts). Mirrors RepeaterRecord — survives reopen and syncs across sessions.
    struct FuzzSessionRecord
      getter id : Int64
      getter target : String
      getter template : String
      getter? http2 : Bool
      getter sni : String?
      getter config : String # Fuzz::SessionConfig JSON
      getter flow_id : Int64?
      getter? captured : Bool # see `RepeaterRecord#captured?`
      getter position : Int32
      getter name : String? # custom sub-tab label (nil = derive from the request line)

      def initialize(@id, @target, @template, @http2, @sni, @config, flow_id : Int64?, @position, @name = nil,
                     @http3 = false)
        @captured = !flow_id.nil?
        @flow_id = flow_id unless flow_id == CAPTURED
      end

      getter? http3 : Bool # V56
    end

    # One persisted Miner or Sequencer session (a sub-tab under that tab). Stores the
    # byte-exact `request` to re-run, plus opaque `config` JSON managed by the frontend (Miner:
    # locations, bucket sizes, concurrency; Sequencer: mode, token location, goal, pacing).
    # Results are NOT persisted: Miner's stay in memory per session, like Repeater responses
    # before V11, and Sequencer's collected tokens are live secrets.
    struct RequestSessionRecord
      getter id : Int64
      getter target : String
      getter request : Bytes
      getter? http2 : Bool
      getter sni : String?
      getter config : String # opaque JSON managed by the frontend
      getter flow_id : Int64?
      getter? captured : Bool # see `RepeaterRecord#captured?`
      getter position : Int32
      getter name : String? # custom sub-tab label (nil = derive from the request line)

      def initialize(@id, @target, @request, @http2, @sni, @config, flow_id : Int64?, @position, @name = nil,
                     @http3 = false)
        @captured = !flow_id.nil?
        @flow_id = flow_id unless flow_id == CAPTURED
      end

      getter? http3 : Bool # V56
    end

    alias MinerSessionRecord = RequestSessionRecord
    alias SequencerSessionRecord = RequestSessionRecord

    # A configured OAST provider (the Providers sub-tab). `kind` is the ProviderKind label.
    struct OastProviderRecord
      getter id : Int64
      getter name : String
      getter kind : String
      getter host : String
      getter token : String?
      getter? enabled : Bool
      getter position : Int32

      def initialize(@id, @name, @kind, @host, @token, @enabled, @position)
      end
    end

    # A listening session: the secrets to poll + decrypt. `private_key_pem` is the
    # interactsh RSA private key (nil for other providers).
    struct OastSessionRecord
      getter id : Int64
      # Microseconds, the column the table has always written and nothing ever read back.
      # The resume picker is the first reader: "which listener is this" is answered by WHEN
      # it was started far better than by its correlation id.
      getter created_at : Int64
      getter provider_id : Int64?
      getter kind : String
      getter server_url : String
      getter correlation_id : String
      getter secret : String
      getter private_key_pem : String?
      getter token : String?
      getter last_poll_at : Int64?
      # The GLOBAL provider it was registered with (`g_<id>`), "" for none, nil when not
      # recorded — see schema V29.
      getter provider_key : String?

      def initialize(@id, @created_at, @provider_id, @kind, @server_url, @correlation_id,
                     @secret, @private_key_pem, @token, @last_poll_at, @provider_key = nil)
      end
    end

    # One received callback (immutable). `provider_uid` is the dedup key.
    struct OastCallbackRecord
      getter id : Int64
      getter session_id : Int64
      getter created_at : Int64
      getter provider_uid : String
      getter protocol : String
      getter method : String?
      getter source_ip : String?
      getter full_id : String
      getter raw_request : Bytes
      getter raw_response : Bytes?

      def initialize(@id, @session_id, @created_at, @provider_uid, @protocol, @method,
                     @source_ip, @full_id, @raw_request, @raw_response)
      end
    end

    # The same callback without its two raw sides, which are as large as whoever reached the
    # listener chose: what a LIST of callbacks holds. `Store#oast_callback_raw` reads the rest.
    struct OastCallbackRow
      getter id : Int64
      getter session_id : Int64
      getter created_at : Int64
      getter provider_uid : String
      getter protocol : String
      getter method : String?
      getter source_ip : String?
      getter full_id : String

      def initialize(@id, @session_id, @created_at, @provider_uid, @protocol, @method,
                     @source_ip, @full_id)
      end
    end

    enum FuzzRunDeleteStatus
      Deleted
      NotFound
      Active
      WriteFailed
    end

    # Atomic run-deletion outcome. `deleted_results` is counted inside the same writer
    # transaction and is exposed only after that transaction commits.
    record FuzzRunDeleteResult,
      status : FuzzRunDeleteStatus,
      deleted_results : Int64 = 0_i64 do
      def deleted? : Bool
        status == FuzzRunDeleteStatus::Deleted
      end
    end

    # Internal bounded cleanup progress used by the private temporary spool. `done` means the
    # parent is gone (or was already absent); false leaves it terminal and retryable.
    record FuzzRunCleanupBatch,
      ok : Bool,
      done : Bool,
      deleted_results : Int64 = 0_i64

    # One persisted fuzz sweep. `status` is running/saving while rows are arriving, then
    # done | budget_exhausted | stopped | error; save_failed marks an incomplete snapshot.
    struct FuzzRunRecord
      getter id : Int64
      getter session_id : Int64?
      getter created_at : Int64
      getter finished_at : Int64?
      getter target : String
      getter mode : String
      getter total : Int64?
      getter sent : Int64
      getter matched : Int64
      getter errors : Int64
      getter status : String
      getter? http2 : Bool
      getter sni : String?
      getter tls_preset : String?
      getter? websocket : Bool
      getter surface : String?
      getter source_ref : String?
      getter snapshot_version : Int32
      # The result-capture policy this run was archived under (issue #1240): "all" or
      # "interesting". DEFAULTED so every construction site that predates the column keeps
      # compiling, and a run written before it reads "all" — which is what it was.
      getter keep : String
      # The `idx` of the result this run's `stop_on` tripped on (issue #1270), or nil. Only a
      # `condition_met` run carries one, and a `condition_met` run from before the column reads
      # nil too: nil is "not recorded", never "no stop row". Defaulted like `keep`.
      getter stop_idx : Int64?
      # The run's named extractors (V48, #1592): a JSON array of `--extractor` specs, in
      # column order. NULL on a run saved before them, or with none.
      getter extractors : String?

      def initialize(@id, @session_id, @created_at, @finished_at, @target, @mode,
                     @total, @sent, @matched, @errors, @status, @http2 = false,
                     @sni = nil, @tls_preset = nil, @websocket = false,
                     @surface = nil, @source_ref = nil, @snapshot_version = 0,
                     @keep = "all", @stop_idx = nil, @extractors = nil, @http3 = false,
                     @match_rules = nil)
      end

      getter? http3 : Bool # V56

      # Did the run carry a match/filter rule or calibration (V60)? nil is "not recorded", a run
      # saved before the column, and keeps reading `matched` as hits. `false` means every
      # response passed because nothing judged it.
      getter match_rules : Bool?

      # What the listings say was found: the hits, or that there was no rule to count them.
      def hit_label : String
        @match_rules == false ? "#{@sent} sent, no match rule" : "#{@matched}/#{@sent} hit"
      end

      # Was this run's archive filtered — i.e. not every row was kept? Read by the listings to
      # add a "N of M kept" note rather than let a filtered run read as a lost one.
      def filtered? : Bool
        @keep != "all"
      end

      # This run predates the V24 snapshot columns, so `http2` / `websocket` / `sni` /
      # `tls_preset` are the migration's DEFAULTS and not observations: they say "never
      # recorded", not "HTTP/1.1". The TUI picker and the CLI listing both render a
      # one-word transport chip off exactly those columns, and only the picker checked
      # this — the CLI printed `[H1]`, asserting a protocol the row never carried, on the
      # very command the picker's own refusal ("inspect it with `gori run fuzz show`")
      # points the operator at. One definition on the record, so the two cannot drift again.
      def legacy_snapshot? : Bool
        @snapshot_version == 0
      end

      # The transport chip every listing surface draws for this run.
      def proto_label : String
        return "LEGACY" if legacy_snapshot?
        return "WS" if websocket?
        return "H3" if http3?
        http2? ? "H2" : "H1"
      end
    end

    # Input row for a bounded bulk insert. It deliberately mirrors Fuzz::Result without
    # depending on the engine namespace: Store loads before Fuzz and remains a persistence
    # layer, while Fuzz::Persistence owns the conversion.
    struct FuzzResultWrite
      getter idx : Int64
      getter payloads : String
      getter position : Int32?
      getter status : Int32?
      getter length : Int64
      getter words : Int32
      getter lines : Int32
      getter duration_us : Int64
      getter error : String?
      getter? matched : Bool
      getter? incomplete : Bool
      getter extracted : String?
      getter request : Bytes?
      getter response_head : Bytes?
      getter response_body : Bytes?
      getter? retried : Bool
      getter chain_error : String?
      getter grpc_status : Int32?
      getter grpc_message : String?
      getter? timed_out : Bool
      getter resent_count : Int32
      getter wire : Bytes?
      getter ws_close_code : Int32?
      getter ws_frames_in : Int32?
      # `Fuzz::Result#shape` (#1351); nil only on a row copied from a pre-V42 record.
      getter shape : Int64?
      # Every extractor's value as a JSON array (V48, #1592); nil when the run had none.
      getter extracts : String?
      # `Fuzz::Result#bounded` (V67): what stopped the read when it was gori.
      getter stopped_by : String?

      def initialize(@idx, @payloads, @position, @status, @length, @words, @lines,
                     @duration_us, @error, @matched, @incomplete, @extracted,
                     @request = nil, @response_head = nil, @response_body = nil,
                     @retried = false, @chain_error = nil, @grpc_status = nil,
                     @grpc_message = nil, @timed_out = false, @resent_count = 0,
                     @wire = nil, @ws_close_code = nil, @ws_frames_in = nil,
                     @shape = nil, @extracts = nil, @stopped_by = nil)
      end
    end

    # One persisted fuzz result row. `payloads` is a JSON array (valid strings, or base64
    # envelopes for malformed bytes); byte columns are BLOBs and round-trip operator-authored
    # requests without text normalization.
    struct FuzzResultRecord
      getter id : Int64
      getter run_id : Int64
      getter idx : Int64
      getter payloads : String
      getter position : Int32?
      getter status : Int32?
      getter length : Int64
      getter words : Int32
      getter lines : Int32
      getter duration_us : Int64
      getter error : String?
      getter? matched : Bool
      getter? incomplete : Bool
      getter extracted : String?
      getter request : Bytes?
      getter response_head : Bytes?
      getter response_body : Bytes?
      getter? retried : Bool
      getter chain_error : String?
      getter grpc_status : Int32?
      getter grpc_message : String?
      getter? timed_out : Bool
      getter resent_count : Int32
      getter wire : Bytes?
      getter ws_close_code : Int32?
      getter ws_frames_in : Int32?
      # The response-shape fingerprint (V42, #1351). NULL on a row saved before it existed.
      getter shape : Int64?
      # Every extractor's value as a JSON array (V48, #1592). NULL on a row saved before it.
      getter extracts : String?
      # What stopped the read when it was gori (V67). NULL on a row saved before it.
      getter stopped_by : String?

      def initialize(@id, @run_id, @idx, @payloads, @status, @length, @words, @lines,
                     @duration_us, @error, @matched, @extracted,
                     @request = nil, @response_head = nil, @response_body = nil,
                     @position = nil, @incomplete = false, @retried = false,
                     @chain_error = nil, @grpc_status = nil, @grpc_message = nil,
                     @timed_out = false, @resent_count = 0, @wire = nil,
                     @ws_close_code = nil, @ws_frames_in = nil, @shape = nil,
                     @extracts = nil, @stopped_by = nil)
      end
    end

    # A bounded saved-result content projection. `row` carries capped prefixes in its four
    # nullable BLOB fields; the matching full sizes preserve SQL NULL versus X'' and let a
    # serializer say exactly which prefixes were cut without ever fetching the remainder.
    struct FuzzResultPreview
      getter row : FuzzResultRecord
      getter request_size : Int64?
      getter response_head_size : Int64?
      getter response_body_size : Int64?
      getter wire_size : Int64?

      def initialize(@row, @request_size, @response_head_size, @response_body_size, @wire_size)
      end

      def request_truncated? : Bool
        prefix_truncated?(@row.request, @request_size)
      end

      def response_body_truncated? : Bool
        prefix_truncated?(@row.response_body, @response_body_size)
      end

      private def prefix_truncated?(prefix : Bytes?, full_size : Int64?) : Bool
        return false unless full_size
        prefix.nil? || prefix.size.to_i64 < full_size
      end
    end

    # One raw HTTP/2 frame as it crossed the wire. `direction` is "out"
    # (client→server) or "in" (server→client); `payload` excludes the 9-octet
    # frame header (kept byte-exact).
    # `type` is 64-bit because the log also holds HTTP/3 frames (#825), whose type is a varint.
    record H2Frame, id : Int64, conn_id : Int64, created_at : Int64, direction : String,
      stream_id : Int64, type : Int64, flags : Int32, length : Int32, payload : Bytes

    # Best-effort notification that a flow row changed or an upgraded tunnel closed. Row
    # changes publish AFTER commit; tunnel completion is a non-blocking wakeup after transcript writes.
    record FlowEvent, id : Int64, kind : Symbol # :inserted | :updated | :tunnel_completed

    # One row of the #124 append-only event feed (the AI firehose the MCP process tails).
    # `id` is the forward cursor key (monotonic AUTOINCREMENT); `created_at` is unix micros
    # for display. `goto_tab`/`goto_session_id` mirror Jobs::Goto so a promoted event can
    # jump to its result; `flow_id` is an optional cross-ref to a captured flow.
    struct EventRow
      getter id : Int64
      getter created_at : Int64
      getter source : String
      getter kind : String
      getter level : String
      getter message : String
      getter goto_tab : String?
      getter goto_session_id : Int64?
      getter flow_id : Int64?
      getter payload : String?
      # Which SURFACE acted — a `FlowSource::Surface` token (`tui`/`cli`/`mcp`), the same three
      # words `flows.source_surface` uses. nil on a row written before the column existed, and
      # on anything a background engine produced on no surface's behalf.
      getter actor : String?
      # WHICH client, when `actor` is `mcp`: `"<client> pid <pid>"`, so two agents on one project
      # read apart. Only agent actions and denials carry it; nil elsewhere and on older rows.
      getter actor_label : String?

      def initialize(@id, @created_at, @source, @kind, @level, @message,
                     @goto_tab = nil, @goto_session_id = nil, @flow_id = nil, @payload = nil,
                     @actor = nil, @actor_label = nil)
      end
    end

    # One currently-held intercept item, MIRRORED into intercept_held by the capturing
    # process so the MCP process can list/get it (#123). `item_id` is the Interceptor's
    # per-session id; `held_at_ms` is a WALL-CLOCK stamp captured once at hold time (the
    # in-memory Item.held_at is a monotonic Instant, meaningless across processes).
    struct HeldRow
      getter session_token : String
      getter item_id : Int64
      getter kind : String
      getter method : String
      getter host : String
      getter port : Int32
      getter scheme : String
      getter target : String
      getter flow_id : Int64?
      getter raw : Bytes
      getter held_at_ms : Int64
      getter edited : Bool
      # Wall-clock of the last MCP intercept_list/get that returned this item — the agent's
      # "I'm still watching" signal for the auto-forward reaper (0 = never viewed by an agent).
      getter viewed_ms : Int64
      # Mirrors `Interceptor::Item#edit_refusal` / `#head_only?` across the process boundary.
      #
      # Both are known the moment the message is HELD (on HTTP/2 the answer is
      # `HeadCodec.h1_unfaithful_reason`, a pure function of the block's decoded fields), and
      # without them on this row `gori run intercept get`/`list` and MCP `intercept_get`
      # showed an ordinary editable message. An operator — or an agent — then composed an
      # edit, submitted it, and only THEN learned it could never be applied. That is the
      # state a CRLF-injection probe INDUCES: reflect `%0d%0a` into one header value and
      # every later message on that stream is in it.
      getter edit_refusal : String?
      getter? head_only : Bool
      # Mirrors `Interceptor::Item#binary?` (opcode == OP_BIN) across the bridge — the same
      # fact the TUI's editor gates its hex-vs-text choice on. Without it here, MCP
      # `intercept_forward_edit`/CLI `intercept edit` had no way to tell a text WS message from
      # a binary one before choosing whether the `raw` (JSON-string / argv-string) channel can
      # carry it byte-exact at all.
      getter? binary : Bool
      # Mirrors `Interceptor::Item#client_gone?`: the client left while this was held.
      getter? client_gone : Bool

      def initialize(@session_token, @item_id, @kind, @method, @host, @port, @scheme,
                     @target, @raw, @held_at_ms, @flow_id = nil, @edited = false, @viewed_ms = 0_i64,
                     @edit_refusal = nil, @head_only = false, @binary = false, @client_gone = false)
      end

      # What a forward still does once the client is gone, or nil while it waits.
      def client_gone_note : String?
        return nil unless client_gone?
        return "the client has left, so nobody is there to read this response" if kind == "response"
        "the client has left. Forwarding still sends this request to the origin, but nobody is " \
        "there to read the answer"
      end

      # This row is a WebSocket message (either direction) — no start line, no headers, no
      # head/body split. The kind-check `intercept_forward_edit`/`cmd_intercept_edit` need
      # before deciding whether an HTTP-head-shaped CRLF-normalize even applies.
      def ws? : Bool
        kind == "wsout" || kind == "wsin"
      end

      # The head-only CAVEAT, and deliberately NOT folded into `edit_refusal`.
      #
      # Treating it as a refusal would mark the message uneditable — and head edits DO apply.
      # Only a body has nowhere to go. Two different statements, so two accessors: a surface
      # that chips "cannot be edited" must key on `edit_refusal` alone. nil when the hold covers
      # head+body — every h1 hold, and since PR #6 the h2 holds whose body `H2::StreamGate`
      # could buffer — where an edit is forwarded with its body.
      def head_only_note : String?
        return nil unless @head_only
        "this HTTP/2 hold covers the HEAD only — an edit that ADDS A BODY will be refused. " \
        "gori buffers a held h2 body only when the message declares a content-length it can " \
        "hold; this one does not, so its DATA frames stream past the intercept gate untouched " \
        "and a head edit is the only one that applies"
      end
    end

    # One row of the intercept_commands queue (MCP -> TUI). Drained forward-cursored and
    # applied by the lock-holding TUI (#123).
    #
    # `created_at` is when the sender enqueued it (unix µs): `ws_inject` reads its ack deadline
    # off it. No default: a 0 would put every inject's ack deadline in the past.
    record CommandRow, id : Int64, session_token : String?, verb : String, item_id : Int64?,
      bytes : Bytes?, arg : String?, created_at : Int64
  end
end
