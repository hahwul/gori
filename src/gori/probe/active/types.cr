require "../issue"
require "../out_of_band"
require "../secret_params"
require "../../sitemap"
require "../../store"
require "../../repeater/engine"
require "../../repeater/flow_request"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"
require "../../miner/inject"
require "../../fuzz/content_length"
require "./echoes"
require "./insertion_points"
require "./recent"
require "./route"
require "../../json_spans"
require "../../utf8"

module Gori
  module Probe
    # The lightweight active scan: each rule builds ONE probe per in-scope flow, the analyzer
    # sends it, and the rule interprets the response. Pure: rules depend only on the codec, the
    # body decoder, and the Fuzz sender — no Store/TUI. One rule per file under `active/`;
    # register new ones in `Active::RULES` (active.cr).
    module Active
      # The largest request body a probe is built from.
      BODY_CAP = 64 * 1024

      # How much of a decoded answer the rules read. A page with a long menu or an inline script
      # shows its error text, its reflection or its missing row well past the first 64 KiB.
      ANSWER_CAP = 256 * 1024

      # Per-flow param budget. The default keeps the automatic scan light (request-size / canary
      # budget); AGGRESSIVE (opts.aggressive) probes wider param sets on an authorized target.
      MAX_PARAMS            =  50 # don't probe pathological param sets
      MAX_PARAMS_AGGRESSIVE = 150 # AGGRESSIVE mode: cover wide queries/forms too

      # Methods WITHOUT side effects — probed by default. The active scan normally runs
      # automatically over captured traffic, so re-sending a POST/PUT/PATCH/DELETE with canary
      # values would cause real server-side mutations (duplicate records, messages, deletions).
      # Reflected-XSS via query parameters — the common case — is fully covered by GET/HEAD.
      # Unsafe methods are probed ONLY when the caller opts in (Options#allow_unsafe): the manual
      # per-flow "Run active scan" or AGGRESSIVE mode over in-scope traffic.
      SAFE_METHODS = Set{"GET", "HEAD"}

      # Per-scan knobs threaded into every rule's `plan`/`dedup_key`, so a rule stays a pure
      # function of (flow, opts). The DEFAULT (both false) reproduces the historic safe-method,
      # base-cap behaviour, so any 1-arg caller is unchanged.
      #   allow_unsafe — widen the method gate beyond SAFE_METHODS (re-sends POST/PUT/PATCH/DELETE).
      #   aggressive   — raise per-rule caps (MAX_PARAMS_AGGRESSIVE, MAX_PROBE_PARAMS_AGGRESSIVE)
      #                  and use the wider bypass-header set.
      #   oob          — the out-of-band payload minter, present only when this project has a
      #                  registered OAST session. This is what GATES the OAST rules: they are
      #                  ordinary default-ON entries in the Rules sub-tab, but with no listener
      #                  to mint from they `plan` nothing, so nothing is sent and no row appears.
      #                  A capability, not a switch — an operator who never set up an interaction
      #                  server never pays for the checks that need one.
      record Options, allow_unsafe : Bool = false, aggressive : Bool = false,
        oob : OutOfBand::Minter? = nil do
        DEFAULT = new

        # The param budget for this scan (aggressive raises it).
        def max_params : Int32
          aggressive ? MAX_PARAMS_AGGRESSIVE : MAX_PARAMS
        end
      end

      # `minted`: `canary` is a marker this plan generated and put on the wire, as distinct from
      # a captured value or a label a rule only carries to `detections`. It is what
      # `Probe::Planted` records: a captured value shaped like a canary (a Miner flow's own)
      # was never planted by this probe.
      #
      # `was`: the captured value, for a rule that asks again without the values which were refused
      # (`Rule#turned_down?`).
      record Param, location : String, name : String, canary : String, minted : Bool = false, was : String? = nil

      # A built probe: the (primary) request bytes, the canary↔param map, the dedup key the analyzer
      # uses to probe each (rule, host, method, path, param-set) only once, and — for a differential
      # rule — any FOLLOW-UP requests. The analyzer sends `request` first, then each entry of
      # `followups` in order, and hands every response to `detections_all` (primary first). Single-
      # probe rules leave `followups` empty, so exactly one request is sent (the historic behaviour).
      #
      # `pipeline` is a SAME-CONNECTION request GROUP: the analyzer sends it AFTER `request` +
      # `followups` on ONE dedicated socket, back-to-back and in order, via `Fuzz::Backend#send_pipeline`
      # (`Repeater::Engine.send_pipeline` underneath), and appends its results in order — so
      # `detections_all` sees `[primary, followups…, pipeline…]`. This is the ONE thing a fresh
      # connection per send can never reveal: a desync induced by pipeline member N surfaces only as a
      # corrupted/misaligned response to member N+1 on the same socket. The active request-smuggling /
      # desync rule is the only one that uses it (a CL.TE/TE.CL/TE.TE probe sequence); `probe_timeout`
      # bounds those sends tighter than the analyzer's ACTIVE_TIMEOUT so an INCOMPLETE timing probe
      # returns (via a read timeout) well inside the per-probe budget. An EMPTY `pipeline` (every other
      # rule) is a strict no-op — the branch is skipped and behaviour is byte-for-byte unchanged. Both
      # tail-default so all existing `Plan.new` sites (≤4 positional args) keep compiling untouched.
      #
      # `oob` carries the OUT-OF-BAND half of the probe: payloads this plan planted whose proof
      # can only arrive later, through an OAST callback rather than through any response the
      # analyzer is about to read. The analyzer records them AFTER a successful primary send
      # (a payload that never left is not outstanding) and never interprets them; promotion is
      # `Probe::OutOfBand.sweep`'s job. Empty for every in-band rule.
      #
      # `standby` holds the indexes of follow-ups that are sent only when the server refused an earlier
      # request (`Evidence.refused?`), each with the index of that one's result, see `Rule#marked`.
      #
      # `shared` counts the requests from the first on that another check of the same flow may have
      # asked already (`Answers`), and `again` is the index of the captured request where it goes out only
      # to be compared with the first time.
      #
      # `timed`: the rule reads how long an answer took (`Breaker::Turn#send`).
      #
      # `changes` is what each of `params` puts in place of which value, for a rule that makes up its
      # follow-ups as the answers come in (`PayloadRounds`).
      record Plan, request : Bytes, params : Array(Param), dedup_key : String,
        followups : Array(Bytes) = [] of Bytes,
        pipeline : Array(Bytes) = [] of Bytes,
        probe_timeout : Time::Span? = nil,
        oob : Array(OutOfBand::Candidate) = [] of OutOfBand::Candidate,
        standby : Hash(Int32, Int32) = {} of Int32 => Int32,
        shared : Int32 = 0,
        again : Int32? = nil,
        timed : Bool = false,
        changes : Array({InsertionPoints::Slot, String}) = [] of {InsertionPoints::Slot, String}

      # Strip a scheme://authority prefix so an absolute-form (forward-proxy) target becomes
      # origin-form; an already-origin-form target passes through unchanged. The authority
      # ends at the FIRST '/', '?', or '#', so a pathless absolute-URI carrying a query
      # ("http://h?q=v") normalizes to "/?q=v" — the query (and its reflectable params) is
      # preserved, not silently dropped to "/" — and a '/' that appears only INSIDE the query
      # ("http://h?next=/x") is never mistaken for the start of the path.
      def self.origin_form(target : String) : String
        return target unless target.starts_with?("http://") || target.starts_with?("https://")
        scheme_end = target.index("://") || return target
        rest = target[(scheme_end + 3)..]
        # Find the authority terminator with Char index, not a regex: `target` derives from a
        # captured request and can be invalid UTF-8, which would make a PCRE `index(/[\/?#]/)`
        # raise on the active-probe planning path (only partly rescued). index(Char) is byte-safe
        # and preserves the target's bytes for the re-sent probe. Mirrors from_repeater.cr's idiom.
        cut = [rest.index('/'), rest.index('?'), rest.index('#')].compact.min? || return "/"
        seg = rest[cut..]
        seg.starts_with?('/') ? seg : "/#{seg}"
      end

      # The true authority HOST (lower-cased) and optional port of an absolute
      # (`scheme://[user@]host[:port]/…`) or scheme-relative (`//host[:port]/…`) URL — nil for a
      # relative path, an unparseable value, or an empty authority. This is the SECURITY-CRITICAL
      # guard the open-redirect / host-header rules confirm against: it must return the host AFTER
      # any `user@` userinfo, so `https://gori-probe.example@evil.test/` reports `evil.test` (the
      # real redirect target) — NOT our probe host — and the rule does not false-fire.
      #
      # Two subtleties, both deliberate:
      #   * `://` is honored ONLY when the text before it is a valid scheme (letter, then
      #     letter/digit/+/-/.), so a RELATIVE `Location: /go?next=https://x` — where `://` sits in
      #     the query — is correctly read as relative (nil), not as a redirect to `x`.
      #   * `String#scrub` first: a captured Location/body value can carry a non-UTF-8 byte, which
      #     would make the Char scans raise; scrub keeps this total (the byte-safety convention).
      def self.url_authority(s : String) : {String, Int32?}?
        str = s.scrub.strip
        authority =
          if (se = str.index("://")) && valid_scheme?(str[0...se])
            str[(se + 3)..]
          elsif str.starts_with?("//")
            str[2..]
          else
            return nil
          end
        # Authority ends at the first '/', '?' or '#'.
        cut = [authority.index('/'), authority.index('?'), authority.index('#')].compact.min?
        authority = authority[0...cut] if cut
        # Drop userinfo up to and including the LAST '@' — the host is what follows.
        if at = authority.rindex('@')
          authority = authority[(at + 1)..]
        end
        return nil if authority.empty?
        host, port = split_host_port(authority)
        return nil if host.empty?
        {host.downcase, port}
      end

      # A valid URI scheme: a leading letter then letter/digit/'+'/'-'/'.' (RFC 3986). Empty or a
      # value carrying '/','?','#',… (i.e. text before a `://` that sits inside a path/query) fails.
      private def self.valid_scheme?(s : String) : Bool
        return false if s.empty?
        s.each_char_with_index do |c, i|
          if i == 0
            return false unless c.ascii_letter?
          else
            return false unless c.ascii_alphanumeric? || c == '+' || c == '-' || c == '.'
          end
        end
        true
      end

      # Split "host[:port]" (host may be a "[::1]" IPv6 literal) into {host, port?}.
      private def self.split_host_port(authority : String) : {String, Int32?}
        if authority.starts_with?('[')
          close = authority.index(']') || return {authority, nil}
          host = authority[1...close]
          rest = authority[(close + 1)..]
          return {host, rest.starts_with?(':') ? rest[1..].to_i? : nil}
        end
        # An UNBRACKETED authority is a whole IPv6 host when it is a valid v6 literal — a
        # port cannot be told apart from the address colons without brackets. Shared with
        # `Upstream.split_host_port`, whose comment states the rule; this copy omitted it, so
        # "::1" split on the last colon into host ":" port 1 and "2001:db8::1" into
        # "2001:db8:". `url_authority` only rejects an EMPTY host, so that garbage reached
        # the open-redirect and host-header rules, where it can only fail to match
        # PROBE_HOST — a missed detection rather than a false one, but silent either way.
        return {authority, nil} if Gori::Proxy::Upstream.valid_ipv6?(authority)
        if (colon = authority.rindex(':')) && (p = authority[(colon + 1)..].to_i?)
          return {authority[0...colon], p}
        end
        {authority, nil}
      end

      # An active rule: build a probe for one flow (nil if nothing to test), then turn the
      # probe's response into Detections. The analyzer owns the send between the two calls.
      abstract class Rule
        # The probe's dedup key WITHOUT building the probe — same value as `plan(detail).dedup_key`
        # (nil exactly when `plan` returns nil). The analyzer checks this against the seen-set
        # BEFORE calling `plan`, so a repeat surface (the common case in steady browsing) skips
        # the expensive canary generation + request rebuild that `plan` does. MUST stay identical
        # to the key `plan` produces or the seen-set would re-probe / skip (see the equivalence spec).
        abstract def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
        abstract def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
        abstract def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)

        # Whether METHOD (already upcased) is eligible for a rule gated to SAFE_METHODS. Unsafe
        # methods pass only under an explicit opt-in (manual per-flow scan / AGGRESSIVE mode).
        protected def method_allowed?(method_upcase : String, opts : Options) : Bool
          opts.allow_unsafe || SAFE_METHODS.includes?(method_upcase)
        end

        # Whether a control for a random `path` was redirected to the same path elsewhere (http to
        # https, a bare name to `www.`). The origin does that to every path, so none is served here. A
        # sign-in or a locale redirect names the path as well, but often behind the files that exist.
        protected def sent_along?(control : Repeater::Result, path : String) : Bool
          resp = Proxy::Codec::Http1.parse_response_head(control.head)
          return false unless (300..399).includes?(resp.status)
          authority, slash, rest = resp.headers.get?("Location").to_s.partition("//")[2].partition('/')
          !authority.empty? && "#{slash}#{rest}" == path
        end

        # Whether METHOD (already upcased) is eligible for a BODY-DIFFERENTIAL rule (compares
        # response bodies, so HEAD is always out). By default GET only; opts.allow_unsafe widens
        # to any body-bearing method (POST/PUT/PATCH/DELETE) but never HEAD.
        protected def diff_method_allowed?(method_upcase : String, opts : Options) : Bool
          return false if method_upcase == "HEAD"
          opts.allow_unsafe || method_upcase == "GET"
        end

        # Shared gate for plan + dedup_key so the two can't drift (equivalence-spec invariant).
        # Returns {surface, the first ≤cap injectable slots} for an eligible flow, else nil. The cap
        # spans ALL enumerated locations at once, so a wide param set can't blow up the request count.
        # With `path` the ids in the path follow (`InsertionPoints.path_slots`), and take no parameter's
        # place.
        protected def injectables(detail : Store::FlowDetail, opts : Options, max_params : Int32,
                                  max_params_aggressive : Int32, path : Bool = false) : {InsertionPoints::Surface, Array(InsertionPoints::Slot)}?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          cap = opts.aggressive ? max_params_aggressive : max_params
          slots = single_slots(s, detail, opts)
          # Stable, so the enumeration order still decides among the rest.
          slots = by_rank(slots) if slots.size > cap
          slots = slots.first(cap)
          slots += InsertionPoints.path_slots(detail, s.path, opts.aggressive) if path
          slots.empty? ? nil : {s, slots}
        end

        # The names of the parameters, without the segments of the path, which are no fields of a form.
        protected def fields(plan : Plan) : Array(String)
          plan.params.reject(&.location.==(InsertionPoints::PATH)).map(&.name)
        end

        # `param` as the evidence names it.
        protected def named(param : Param) : String
          "#{param.location == InsertionPoints::PATH ? "path segment" : "param"} `#{param.name.scrub}`"
        end

        # A field sent empty, a boolean and the further values of a repeated name (`ids[]=1&ids[]=2`,
        # `items[1].id`) give way as well: a filter form submits every one it has.
        private def by_rank(slots : Array(InsertionPoints::Slot)) : Array(InsertionPoints::Slot)
          seen = Set(String).new
          ranks = slots.map do |slot|
            first = seen.add?("#{slot.loc} #{slot.name.scrub.gsub(/\[\d*\]/, "[]")}")
            rank = probe_rank(slot.key)
            idle = !first || BOOLEAN.matches?(slot.value.scrub) ||
                   (slot.value.empty? && !LfiParamTraversal.search?(slot.key, slot.name))
            rank == 0 && idle ? 1 : rank
          end
          (0..2).flat_map { |rank| slots.each_with_index.select { |(_, i)| ranks[i] == rank }.map(&.[0]).to_a }
        end

        BOOLEAN = /\A(?:true|false|on|off)\z/i

        # Every slot a rule that sends one request per parameter may use: JSON numbers as well, and
        # the values below the root after the root's own.
        private def single_slots(surface : InsertionPoints::Surface, detail : Store::FlowDetail,
                                 opts : Options) : Array(InsertionPoints::Slot)
          nested, flat = InsertionPoints.application_slots(surface.slots + surface.numbers).partition(&.nested)
          probe_slots(flat + nested, detail, opts)
        end

        # The slots a probe may change. An anti-CSRF token stays as captured: the server refuses a
        # changed one before the handler runs, so a batch probe that rewrote it along with the rest
        # tested nothing, and a per-parameter rule spent one of its few legs on it.
        #
        # Nor does the cache buster of a file (`/app.js?v=3`): the web server that hands the file
        # out reads no parameter, and a page load brings dozens of them. AGGRESSIVE probes those too.
        protected def probe_slots(slots : Array(InsertionPoints::Slot), detail : Store::FlowDetail,
                                  opts : Options) : Array(InsertionPoints::Slot)
          slots = slots.reject do |slot|
            SecretParams.anti_csrf?(slot.name) || SecretParams.anti_csrf?(slot.key) || PAGE_STATE.includes?(slot.key.downcase)
          end
          slots = slots.reject { |slot| slot.key.downcase == "user_token" } if slots.size > 1
          return slots if opts.aggressive || slots.none? { |slot| inert_name?(slot.name) } || !static_file?(detail)
          slots.reject { |slot| slot.loc.query? && inert_name?(slot.name) }
        end

        # Fields ASP.NET Web Forms writes into every form itself (they come first, and it refuses the
        # whole request when one of them was changed). `user_token` is an anti-CSRF token too, where it
        # comes with the fields of a form.
        PAGE_STATE = Set{"__eventtarget", "__eventargument", "__lastfocus", "__previouspage", "__viewstateencrypted",
                         "__scrollpositionx", "__scrollpositiony"}

        # Script and stylesheet extensions with what their Content-Type must contain. `StaticAsset`
        # leaves these out on purpose (their CONTENT is worth reading); here the question is only
        # whether a handler produced the response.
        TEXT_ASSETS = {"js" => "javascript", "mjs" => "javascript", "css" => "text/css", "svg" => "image/svg"}

        # Is this flow a file fetched by its own name? Both the extension and the media type have to
        # say so: `/image?v=3` and `/report.png` answering HTML are handlers.
        protected def static_file?(detail : Store::FlowDetail) : Bool
          row = detail.row
          ext = StaticAsset.extension(row.target) || return false
          type = row.content_type || return false
          if wanted = TEXT_ASSETS[ext]?
            return row.status == 200 && type.downcase.includes?(wanted)
          end
          StaticAsset::MEDIA_EXT.includes?(ext) && StaticAsset.static?(type, row.target, row.status, row.method)
        end

        # `probe_slots` for a rule that changes every parameter in one request, nil when there are
        # none or more than it may touch. One group per request: the JSON values below the root go
        # in a second one, since a validator that refuses one of them (an enum, a date) answers for
        # the whole request, and would hide what the first group shows on its own. The parameters
        # that hold a JSON document make a third when `documents`, for what an application prints of
        # one that it could not parse.
        protected def batch_groups(surface : InsertionPoints::Surface, detail : Store::FlowDetail, opts : Options,
                                   documents : Bool = false) : Array(Array(InsertionPoints::Slot))?
          slots = probe_slots(InsertionPoints.application_slots(surface.slots), detail, opts)
          nested, flat = slots.partition(&.nested)
          return nil if slots.empty? || flat.size > opts.max_params
          whole = documents ? nested.compact_map(&.carrier.try(&.slot)).uniq! : [] of InsertionPoints::Slot
          [flat, nested.first(opts.max_params), whole.first(opts.max_params)].reject(&.empty?)
        end

        # `groups` of a batch rule with a canary for each slot, and what its plan needs of them.
        # The groups from `spares` on repeat some of the first (`marked`); with `joint` the first of
        # them holds several slots.
        record Marked, params : Array(Param), groups : Array(Array({InsertionPoints::Slot, String})),
          spares : Int32, joint : Bool do
          # `Plan#standby` of a rule that sends every group once per round.
          def standby(rounds : Int32 = 1) : Hash(Int32, Int32)
            waits = {} of Int32 => Int32
            rounds.times do |round|
              (spares...groups.size).each { |i| waits[round * groups.size + i - 1] = joint && i > spares ? spares : 0 }
            end
            waits
          end
        end

        # One parameter that takes only what it knows (a category, a sort order) has the server refuse
        # every request that changes it, so the last tries change one parameter each.
        ALONE = 3

        # Flat values, nested ones, and what `marked` may add.
        MAX_GROUPS = 3 + ALONE

        # The same validator refuses a query or form value that has to be a number, and a server that
        # reads no line that long refuses them all. So a batch rule asks once more when its first
        # group was refused, with those of its slots alone that take any text, and no more of them
        # than ROOM holds `payload` bytes each. Refused again, it asks about up to ALONE of them one by
        # one, and then about the typed ones: only one of those need be the strict one. A typed one
        # that stands alone gets a second try only from a rule that spells it otherwise (`in_place`).
        protected def marked(groups : Array(Array(InsertionPoints::Slot)), payload : Int32, respelled : Bool = false) : Marked
          marks = groups.map(&.map { |slot| {slot, Miner::Canary.fresh} })
          params = marks.flat_map(&.map { |(slot, canary)| Param.new(slot.loc.label, slot.name, canary, minted: true, was: slot.value) })
          own, rest = marks.first.partition { |(slot, _)| probe_rank(slot.key) == 0 }
          typed, free = own.partition { |(slot, _)| typed?(slot) }
          # An empty field may be of any type (`min=&max=`).
          filled = free.reject { |(slot, _)| slot.value.empty? }
          free = (filled.empty? ? free : filled).first({ROOM // payload, 1}.max)
          spares = marks.size
          joint = !free.empty? && free.size < marks.first.size
          marks << free if joint
          # Last a language or a theme, which a page prints too. Not a campaign tag.
          shown = rest.select { |(slot, _)| probe_rank(slot.key) == 1 && !slot.value.empty? && !typed?(slot) }
          alone = (joint && free.size == 1 ? typed : free + typed) + shown
          alone.first(ALONE).each { |mark| marks << [mark] } if marks.first.size > 1 || (respelled && !typed.empty?)
          Marked.new(params, marks, spares, joint)
        end

        # Whether the server turned the values of `result`'s request down, so that the same question goes out
        # with fewer of them: by status, or with a page that says 200 and shows none of them while a captured
        # value that the captured page showed is gone. `index.php?page=search&q=…` sends a page it does not
        # know to the home page.
        def turned_down?(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Bool
          captured = detail.row.status
          return true if Evidence.refused?(result, captured)
          return false unless captured.try { |status| (200..299).includes?(status) } && plan.params.any?(&.was)
          return false unless Evidence.complete?(result) && (200..299).includes?(probe_status(result))
          GONE.fetch({result.head.to_unsafe, (result.body || Bytes.empty).to_unsafe, plan.request.to_unsafe}) { gone?(plan, result, detail) }
        end

        private GONE = Recent({Pointer(UInt8), Pointer(UInt8), Pointer(UInt8)}, Bool).new(4)

        private def gone?(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Bool
          head = detail.response_head || return false
          answer = {Utf8.text(result.head), decoded_text(result)}
          canaries = plan.params.map(&.canary).to_set
          answer.each do |text|
            Miner::Canary.each_token(text.to_slice) { |at| return false if canaries.includes?(text.byte_slice(at, Miner::Canary::LEN)) }
          end
          captured = {Utf8.text(head), decoded_text(head, detail.response_body)}
          plan.params.compact_map(&.was).uniq!.any? { |value| !shows?(answer, value) && shows?(captured, value) }
        end

        private def shows?(answer : {String, String}, value : String) : Bool
          answer.any? { |text| !Echoes.of(text, value, 1).empty? }
        end

        # What a query string may be long behind IIS, less the captured one.
        ROOM = 1600

        # `payload` in place of the value. Asked `again` after a refusal, a typed value keeps its
        # start: `/^\d+/` looks no further than that and hands the rest on. Not the first time,
        # since the page about a value that is no number (`parseInt(id)` is NaN) prints it too.
        protected def in_place(slot : InsertionPoints::Slot, payload : String, again : Bool) : InsertionPoints::Change
          InsertionPoints::Change.new(replace: again && typed?(slot) ? "#{slot.value}#{payload}" : payload)
        end

        private def typed?(slot : InsertionPoints::Slot) : Bool
          TYPED_VALUE.matches?(slot.value.scrub)
        end

        # A number, a list of them, a boolean, a date or a UUID.
        TYPED_VALUE = /\A(?:-?\d+(?:[.:,-]\d+)*(?:[T ][\d:.]+(?:Z|[+-]\d\d:?\d\d)?)?|true|false|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\z/i

        # The finding of a one-probe rule whose plan carries a second group (`batch_groups`): each
        # answer is read on its own, and the strongest one is reported with the request behind it.
        protected def strongest(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          strongest(results) { |result| detections(plan, result, detail) }
        end

        protected def strongest(results : Array(Repeater::Result), & : Repeater::Result -> Array(Detection)) : Array(Detection)
          found = [] of Detection
          results.each_with_index { |result, i| (yield result).each { |detection| found << detection.copy_with(leg: i) } }
          best = found.max_by?(&.severity.value)
          best ? [best] : found
        end

        # Which parameters give way when there are more than the cap: the application's own first,
        # then paging and display settings, then the names it never reads.
        private def probe_rank(name : String) : Int32
          return 2 if inert_name?(name)
          DISPLAY_NAMES.includes?(name.downcase) ? 1 : 0
        end

        # `sort` and `order` are not here: a column name cannot be a bound parameter, so they are
        # concatenated more often than most.
        DISPLAY_NAMES = Set{"page", "page_no", "pageno", "pagenumber", "page_number", "pageindex", "page_index",
                            "per_page", "perpage", "page_size", "pagesize", "size", "limit", "offset", "start",
                            "rows", "draw", "length", "lang", "language", "locale", "hl", "tz", "timezone", "format", "theme", "currency"}

        # Names the application itself never reads: campaign tags, click ids and cache busters.
        # Probed last, so three of them in front of `id` no longer use up the per-flow cap.
        INERT_NAMES = Set{"gclid", "fbclid", "msclkid", "dclid", "yclid", "_ga", "_gl", "mc_cid",
                          "mc_eid", "_", "v", "ver", "cb", "cachebuster", "_t"}

        private def inert_name?(name : String) : Bool
          n = name.downcase
          n.starts_with?("utm_") || INERT_NAMES.includes?(n)
        end

        protected def split_target(target : String) : {String, String}
          qi = target.index('?')
          return {target, ""} unless qi
          {target[0...qi], target[(qi + 1)..]}
        end

        protected def path_only(origin_target : String) : String
          qi = origin_target.index('?')
          qi ? origin_target[0...qi] : origin_target
        end

        # `path` with each segment that is an id as its kind, for the key of a rule that asks how the
        # route is guarded, not what its handler does with a parameter: `Route.key` for that.
        protected def fold_ids(path : String) : String
          Route.fold(path)
        end

        # `result`'s page without the paths that were asked for, as sent and as the server decoded them:
        # a not-found page prints its own, so on a short one no two requests would get the same page.
        # The longest first, since it may hold another. Nor has it the cache buster of `uncached`, and what
        # `added` matches, which a rule put into the path.
        protected def page_without(result : Repeater::Result, paths : Enumerable(String), added : Regex? = nil) : Differential::Page
          paths = spelled(paths)
          page_of(result, added ? paths + [added.source] : paths) do |body|
            text = String.new(Differential.without_buster(Differential.steady(body)))
            text = text.gsub(added, "") if added
            Differential.without_paths(text, paths).to_slice
          end
        end

        private def spelled(paths : Enumerable(String)) : Array(String)
          paths.flat_map { |path| [path, URI.decode(path)] }.uniq!.sort_by! { |path| -path.bytesize }
        end

        # Whether `other` is other data than `result` by a word or a number, which a page's shape leaves out:
        # `{"views":912}` beside `{"views":0}`. Only of JSON, since an HTML page for every path says something
        # about each (its length, a queue number), and only where `again`, the answer to the same request, is
        # that of `result` to the word. Nil where it is not, or where one is too long.
        protected def reworded?(other : Repeater::Result, result : Repeater::Result, again : Repeater::Result,
                                paths : Enumerable(String)) : Bool?
          answers = {other, result, again}
          return nil unless answers.all? { |answer| json?(answer) }
          paths = spelled(paths)
          other, result, again = answers.map do |answer|
            text = Differential.without_paths(decoded_text(answer), paths)
            CsrfAnswer.new(probe_status(answer), answer.head, text)
          end
          return nil unless result.same_words?(again, CsrfAnswer::LONG)
          other.same_words?(result, CsrfAnswer::LONG).try { |same| !same }
        end

        # With a byte order mark, or the prefix that keeps another origin from running it, as well.
        private def json?(answer : Repeater::Result) : Bool
          text = decoded_text(answer).lchop('\uFEFF').sub(Passive::JsonObjects.guard, "").lstrip
          text.starts_with?('{') || text.starts_with?('[')
        end

        # `result`'s page, of what the block makes of its decoded body. A rule reads one answer again at
        # every step, so the last ones are kept, by the identity of their bytes as in `decoded_text`.
        # `way` names what the block does.
        protected def page_of(result : Repeater::Result, way : Array(String), & : Bytes -> Bytes) : Differential::Page
          body = result.body || Bytes.empty
          if body.size > TEXT_MEMO_BODY
            return Differential.page(probe_status(result), yield decoded_body(result.head, body) || Bytes.empty)
          end
          PAGES.fetch({result.head.to_unsafe, body.to_unsafe, body.size, way}) do
            Differential.page(probe_status(result), yield decoded_body(result.head, body) || Bytes.empty)
          end
        end

        private PAGES = Recent({Pointer(UInt8), Pointer(UInt8), Int32, Array(String)}, Differential::Page).new(16)

        # Whether an answer says itself that it served nothing (`CsrfAnswer#failed?`).
        private def failed?(result : Repeater::Result, empty : Bool = false) : Bool
          CsrfAnswer.new(probe_status(result), result.head, decoded_text(result)).failed?(empty)
        end

        # The path in a request's first line.
        protected def path_of(request : Bytes) : String
          path_only(Proxy::Codec::Http1.parse_request_line(request)[1])
        end

        # The per-endpoint dedup key a rule stamps on its detections: `id|host:port|METHOD|path`,
        # with an optional trailing `|tag` (an aggressive/unsafe mode, an injected param, an action
        # id). `id` is `info.id`, so a rule whose key literal and `info.id` differ keeps its own
        # `key_string`. Was hand-formatted identically in a dozen rules.
        protected def endpoint_key(detail : Store::FlowDetail, method : String, path : String,
                                   tag : String? = nil) : String
          base = "#{info.id}|#{detail.row.host}:#{detail.row.port}|#{method}|#{path}"
          tag ? "#{base}|#{tag}" : base
        end

        # A copy of the query pairs with pair `idx`'s value replaced (name kept verbatim).
        protected def with_replaced(pairs : Array(String), idx : Int32, value : String) : String
          dup = pairs.dup
          pair = dup[idx]
          if eq = pair.index('=')
            dup[idx] = "#{pair[0...eq]}=#{value}"
          end
          dup.join('&')
        end

        # Rebuild the request with a new request-line target; headers and body are untouched (no
        # Content-Length change), so no resync is needed.
        protected def rebuild_target(head : Bytes, body : Bytes?, new_target : String) : Bytes
          rebuild(head, body) do |lines|
            parts = lines[0].split(' ')
            lines[0] = "#{parts[0]} #{new_target} #{parts[2]}" if parts.size == 3
          end
        end

        # `target` with a cache buster as its last query parameter, ahead of any raw fragment.
        protected def cache_busted(target : String) : String
          target, hash, fragment = target.partition('#')
          separator = target.includes?('?') ? "&" : "?"
          "#{target}#{separator}#{Repeater::FlowRequest.cache_buster}#{hash}#{fragment}"
        end

        # A built GET under a URL no cache has seen; any other request is returned as it is.
        protected def uncached(request : Bytes) : Bytes
          return request unless request.size > 4 && request[0, 4] == "GET ".to_slice
          rebuild(request, nil) do |lines|
            parts = lines[0].split(' ')
            lines[0] = "#{parts[0]} #{cache_busted(parts[1])} #{parts[2]}" if parts.size == 3
          end
        end

        # Split head+body at the blank line, yield the head lines (request line first, never
        # empty) for in-place editing, and rejoin them with the request's own line ending. The
        # body bytes are appended untouched.
        protected def rebuild(head : Bytes, body : Bytes?, &) : Bytes
          combined = if body && !body.empty?
                       io = IO::Memory.new(head.size + body.size)
                       io.write(head)
                       io.write(body)
                       io.to_slice
                     else
                       head
                     end
          hbytes, bbytes, eol = Miner::Inject.split(combined)
          lines = String.new(hbytes).split(eol)
          yield lines unless lines.empty?
          io = IO::Memory.new
          io << lines.join(eol) << eol << eol
          io.write(bbytes) unless bbytes.empty?
          io.to_slice
        end

        # A head line's header name, downcased; nil for a line with no colon.
        protected def header_name(line : String) : String?
          (c = line.index(':')) ? line[0...c].strip.downcase : nil
        end

        # Drop every header line (never the request line, `lines[0]`) whose name is in `names`.
        protected def drop_headers!(lines : Array(String), names : Set(String)) : Nil
          i = -1
          lines.reject! { |l| (i += 1) > 0 && (n = header_name(l)) && names.includes?(n) }
        end

        # Normalize an absolute-form (forward-proxy) request line to origin-form: active probes are
        # sent DIRECT to the origin (no proxy rewrite), and some origins reject an absolute-form
        # target on a non-proxied request, which would make a probe silently miss a real finding.
        # Origin-form passes through.
        protected def origin_form_request_line!(lines : Array(String)) : Nil
          rl = lines[0].split(' ')
          lines[0] = "#{rl[0]} #{Active.origin_form(rl[1])} #{rl[2]}" if rl.size == 3
        end

        # Rebuild with exactly one authoritative copy of each forged header: drop the `drop` headers
        # the browser sent, normalize the request line to origin-form, then insert `insert` right
        # after it. The body is untouched (no inserted name is Content-Length), so no resync.
        protected def rebuild_with_headers(head : Bytes, body : Bytes?, drop : Set(String),
                                           insert : Array(String)) : Bytes
          rebuild(head, body) do |lines|
            drop_headers!(lines, drop)
            origin_form_request_line!(lines)
            insert.each_with_index { |l, i| lines.insert(1 + i, l) }
          end
        end

        # Reassemble the request with a new query on the request line, preserving the body and
        # re-syncing Content-Length.
        protected def rebuild_query(orig_head : Bytes, body : Bytes?, path : String, new_query : String) : Bytes
          head, _, eol = Miner::Inject.split(orig_head)
          lines = String.new(head).split(eol)
          unless lines.empty?
            parts = lines[0].split(' ')
            if parts.size == 3
              target = new_query.empty? ? path : "#{path}?#{new_query}"
              lines[0] = "#{parts[0]} #{target} #{parts[2]}"
            end
          end
          io = IO::Memory.new
          io << lines.join(eol) << eol << eol
          b = body || Bytes.empty
          io.write(b) unless b.empty?
          Fuzz::ContentLength.sync(io.to_slice, false)
        end

        # A fresh, anonymous GET for a path the capture never asked for keeps only routing and a
        # plausible client identity. An allowlist, not a blocklist: a blocklist cannot name every
        # credential header (`X-Api-Key`, `X-Auth-Token`, …), so a hit would not be "readable
        # without credentials", and it would leak the capture's framing, conditional and `Upgrade`
        # headers into a request for a different path. Accept is `*/*`, never the capture's: an
        # `text/event-stream` or a vendor type there gets a 406 from a negotiating server (Spring)
        # for every path, and the origin is never asked again.
        ANONYMOUS_KEEP = Set{"host", "user-agent"}

        protected def anonymous_get(head : Bytes, path : String) : Bytes
          rebuild(head, nil) do |lines|
            (lines.size - 1).downto(1) do |i|
              name = header_name(lines[i])
              lines.delete_at(i) unless name && ANONYMOUS_KEEP.includes?(name)
            end
            lines << "Accept: */*"
            rl = lines[0].split(' ')
            lines[0] = "GET #{path} #{rl[2]}" if rl.size == 3
          end
        end

        # A capture that can seed a once-per-origin anonymous GET: any method, since the probe
        # never re-sends it, but not a request line or header block a lenient parser would read
        # differently.
        protected def origin_seed?(detail : Store::FlowDetail) : Bool
          head = detail.request_head
          return false if Proxy::Codec::Http1.obfuscated_header?(head)
          _, _, malformed = Proxy::Codec::Http1.parse_request_line(head)
          !malformed
        end

        # `scheme://authority` of a captured absolute URL.
        protected def origin_url(url : String) : String
          start = (url.index("://") || return url) + 3
          (cut = url.index('/', start)) ? url[0...cut] : url
        end

        # The request with the given slots' shape changed and every other byte verbatim: each query,
        # form or multipart key gains `key_suffix` (wire-ready, e.g. `%5B%5D`), and when a JSON slot is among
        # them every top-level member the block accepts is wrapped in `json_open`…`json_close`, or every
        # one of the object that the root holds as `json_at`.
        # Content-Length re-synced for a body change.
        protected def reshaped(detail : Store::FlowDetail, path : String, slots : Array(InsertionPoints::Slot),
                               key_suffix : String, json_open : String, json_close : String, json_at : String = "",
                               & : JsonSpans::Member, Bytes -> Bool) : Bytes
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          query = Active.origin_form(target).partition('?')[2]
          body = detail.request_body || Bytes.empty
          in_query = slots.select(&.loc.query?)
          in_form = slots.select(&.loc.form?)
          query = renamed_pairs(query, in_query, key_suffix) unless in_query.empty?
          body = renamed_pairs(String.new(body), in_form, key_suffix).to_slice unless in_form.empty?
          in_parts = slots.select(&.loc.multipart?)
          body = InsertionPoints.rename_parts(detail.request_head, body, in_parts, URI.decode(key_suffix)) unless in_parts.empty?
          json = slots.any?(&.loc.json?)
          if json
            original = body
            from, to = json_at.empty? ? {0, body.size} : (member_span(body, json_at) || {0, 0})
            part = original[from, to - from]
            io = IO::Memory.new(body.size + 32)
            io.write(original[0, from])
            io.write(wrapped_json(part, json_open, json_close) { |m| yield m, part })
            io.write(original[to, original.size - to])
            body = io.to_slice
          end
          bytes = rebuild_query(detail.request_head, body, path, query)
          in_form.empty? && in_parts.empty? && !json ? bytes : Fuzz::ContentLength.sync(bytes, true)
        end

        private def renamed_pairs(pairs : String, slots : Array(InsertionPoints::Slot), key_suffix : String) : String
          list = pairs.split('&')
          slots.each { |slot| list[slot.index] = "#{slot.raw_name}#{key_suffix}=#{slot.raw_value}" }
          list.join('&')
        end

        # Where the value of the root's member `key` lies, the last one of that name.
        private def member_span(body : Bytes, key : String) : {Int32, Int32}?
          JsonSpans.root_object(body).try &.members.reverse_each.find { |m| m.key == key }
            .try { |m| {m.value_start, m.value_end} }
        end

        # Every top-level member the block accepts is wrapped; a duplicated key is wrapped at every
        # occurrence, so a first-wins and a last-wins parser both read the new shape.
        private def wrapped_json(body : Bytes, open : String, close : String, & : JsonSpans::Member -> Bool) : Bytes
          root = JsonSpans.root_object(body) || return body
          io = IO::Memory.new(body.size + 32)
          pos = 0
          root.members.each do |m|
            next unless yield m
            io.write(body[pos, m.value_start - pos])
            io << open
            io.write(body[m.value_start, m.value_end - m.value_start])
            io << close
            pos = m.value_end
          end
          io.write(body[pos, body.size - pos])
          io.to_slice
        end

        # The probe response's status, 0 when its head does not parse.
        protected def probe_status(result : Repeater::Result) : Int32
          if r = result.response
            return r.status
          end
          Proxy::Codec::Http1.parse_response_head(result.head).status
        rescue
          0
        end

        # The probe response's Content-Type, downcased; "" when absent or unparseable.
        protected def response_content_type(result : Repeater::Result) : String
          if r = result.response
            return (r.headers.get?("Content-Type") || "").downcase
          end
          (Proxy::Codec::Http1.parse_response_head(result.head).headers.get?("Content-Type") || "").downcase
        rescue
          ""
        end

        # Inflate (Content-Encoding) and cap at ANSWER_CAP for a byte-comparable buffer. Capping BOTH
        # sides at the same bound sidesteps capture-truncation skew: only the first ANSWER_CAP bytes
        # are ever compared. nil when there is no body.
        protected def decoded_body(head : Bytes?, body : Bytes?) : Bytes?
          return nil if body.nil? || body.empty?
          decoded, _ = Proxy::Codec::ContentDecode.decode(head, body, ANSWER_CAP)
          b = decoded || body
          b[0, {b.size, ANSWER_CAP}.min]
        end

        # Decode + scrub the response body to text, capped at ANSWER_CAP. Scrubbing makes the
        # substring and PCRE scans byte-safe on an invalid-UTF-8 origin.
        protected def decoded_text(result : Repeater::Result) : String
          decoded_text(result.head, result.body)
        end

        protected def decoded_text(head : Bytes, body : Bytes?) : String
          return "" if body.nil? || body.empty?
          return text_of(head, body) if body.size > TEXT_MEMO_BODY
          TEXTS.fetch({head.to_unsafe, body.to_unsafe, body.size}) { text_of(head, body) }
        end

        # By the identity of bytes that are never written in place; the pointers keep them alive.
        # A larger body is decoded each time rather than kept.
        private TEXTS          = Recent({Pointer(UInt8), Pointer(UInt8), Int32}, String).new(8)
        private TEXT_MEMO_BODY = 512 * 1024

        private def text_of(head : Bytes, body : Bytes) : String
          decoded, _ = Proxy::Codec::ContentDecode.decode(head, body, ANSWER_CAP)
          bytes = (decoded || body)[0, {(decoded || body).size, ANSWER_CAP}.min]
          # An endpoint that ignores a parameter sends one page again and again. The same String, so that what
          # else is kept about it is found by identity.
          TEXTS.find { |text| text.to_slice == bytes } || Utf8.text(bytes)
        rescue
          ""
        end

        # Interpret ALL of a plan's probe responses at once: the primary (`plan.request`) first,
        # then one per `plan.followups` entry, in the SAME order they were built. The analyzer calls
        # this after sending them all. The default ignores follow-ups and interprets only the primary
        # via `detections`, so a single-probe rule (no follow-ups) implements just `detections` and
        # behaves exactly as before. A DIFFERENTIAL rule (non-empty `plan.followups`) overrides this
        # to compare the responses (e.g. baseline vs `\` vs `\\`); its `detections` stays a thin
        # single-response fallback. `results` is never empty when the primary send succeeded.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          first = results.first?
          first ? detections(plan, first, detail) : [] of Detection
        end

        # Asked before each followup with the results so far (primary first): true sends no more.
        # A rule whose later legs matter only when the earlier ones were negative overrides it, so
        # a hit or a definite answer costs no further request. Every other rule sends them all.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          false
        end

        # Asked before each followup that `stop_after?` lets through: true leaves this one out
        # (`Evidence::UNSENT` takes its place) and goes on with the next. For a leg whose answer
        # could not change the verdict any more.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          false
        end

        # The request that goes out as followup `index`, once `needless?` let it through: the planned one,
        # unless an earlier answer decides what to ask (a key the server publishes, the way that
        # worked). nil leaves it out.
        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          plan.followups[index]
        end

        # Whether the rule applies to `detail` but asks its question there only in an AGGRESSIVE scan.
        # Reported by `Coverage`, so the unsafe opt-in alone is not read as having covered it.
        def aggressive_only?(detail : Store::FlowDetail) : Bool
          false
        end

        # What this rule will NOT test on `detail` under `opts` although it runs there, as one
        # sentence, or nil. Reported by `Coverage`, so a clean answer is not read as wider than
        # it is. Asked only for a flow the rule applies to.
        def limits(detail : Store::FlowDetail, opts : Options) : String?
          nil
        end

        # The `limits` sentence of an `injectables` rule whose cap leaves parameters unprobed.
        protected def param_cap_limit(detail : Store::FlowDetail, opts : Options, max_params : Int32,
                                      max_params_aggressive : Int32) : String?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          cap = opts.aggressive ? max_params_aggressive : max_params
          return nil if single_slots(s, detail, opts).size <= cap
          more = opts.aggressive ? "" : "; aggressive raises that to #{max_params_aggressive}"
          "only the first #{cap} parameters were probed#{more}"
        end

        # Static identity for the Rules sub-tab (list + per-rule enable/disable). One RuleInfo
        # per class; the analyzer skips a rule when its `info.id` is in the project disabled set.
        abstract def info : RuleInfo

        # Whether what it asks is about the origin and not about the captured request: every flow of the
        # origin asks the same.
        def origin_wide? : Bool
          false
        end

        # How many probe requests this rule sends for ONE qualifying flow — drives the manual
        # "Run active scan" estimate and the Rules sub-tab annotation. Every rule today sends
        # exactly one (a rule that tests many params stuffs them all into a single request); a
        # future multi-probe rule overrides this with its own (possibly wider) range.
        def requests_per_flow : Range(Int32, Int32)
          1..1
        end
      end
    end
  end
end
