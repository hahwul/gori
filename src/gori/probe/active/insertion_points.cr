require "uri"
require "json"
require "mime/multipart"
require "./types"
require "./recent"
require "./route"
require "../../static_asset"
require "../../miner/types"
require "../../miner/inject"
require "../../json_spans"
require "../../ascii_bytes"
require "../../fuzz/content_length"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # The shared INSERTION-POINT model for the active value-injection rules. Before this, each
      # rule (reflected_param, ssti, error_based_sqli, backslash_powered, lfi_param_traversal)
      # re-implemented the same query parsing, value mutation, request rebuild, and dedup-key
      # construction — and most only ever touched query parameters. This module owns that logic
      # once, across query / form / JSON / header / cookie, so a rule declares WHICH locations it
      # cares about and WHAT it does to a value, and nothing else.
      #
      # Two design constraints shape every method here:
      #   * PURITY / equivalence. `enumerate` is a pure function of (detail, opts, locations); a
      #     rule feeds the SAME enumeration into both `dedup_key` and `plan`, so the analyzer's
      #     cheap pre-plan dedup key can never drift from the built plan's (the per-rule
      #     equivalence spec). `enumerate` therefore applies only STRUCTURAL/location gates — the
      #     method gate and the per-rule param cap stay in the rule, applied identically on both
      #     paths.
      #   * BYTE PRESERVATION. Captured bytes may be invalid UTF-8, and a probe must re-send an
      #     operator's untouched fields verbatim (never as U+FFFD). So query/form parsing slices on
      #     byte offsets found by scanning (never scrubs what is re-sent), JSON splices the injected
      #     values into the captured bytes (`JsonSpans`), and header/cookie walking is byte-safe. The
      #     ONE decoded value a rule inspects (`Slot#value`) is exposed UNSCRUBBED; a rule that runs
      #     a PCRE over it scrubs at the point of use (only lfi does).
      module InsertionPoints
        # One injectable EXISTING value in a captured request. `index`/`raw_name`/`raw_value` are
        # the addressing + on-wire bytes `build` needs to splice a new value back and leave every
        # other byte untouched; `name`/`value` are the decoded views a rule reads.
        #
        #   loc       — the insertion surface (query/form/json/headers/cookies).
        #   index     — position in that surface's ORDERED member list: the index into the FULL
        #               `split('&')` list for query/form (so non-slot pairs pass through verbatim),
        #               the place among ALL parts for multipart
        #               and the head-line index for headers; -1 for json/cookies, which `build`
        #               re-addresses by `raw_name` (JSON pointer / cookie crumb name).
        #   name      — DECODED name. Becomes `Param.name` and the dedup token. UNSCRUBBED. A JSON
        #               value below the root is named by its path (`filter.ids[0]`).
        #   raw_name  — on-wire name, spliced back verbatim; the JSON pointer for a json slot.
        #   value     — DECODED current value. UNSCRUBBED — inspection/gating only, never re-sent.
        #   raw_value — on-wire value substring, for byte-preserving RAW prefix/suffix.
        #   key       — what the application calls the field: `name`, or the last member name of a
        #               JSON path. A rule that judges a parameter by its name reads this one.
        #   nested    — a JSON value below the root object.
        #   carrier   — the query or form parameter a JSON value was read out of
        #               (`filter={"q":"lamp"}`), nil for one of a JSON body. Such a value is `nested`.
        #   segment   — the value is a segment of the path, `index` its place among them. Only
        #               `path_slots` makes these, for a rule that asks for them; `loc` says nothing then.
        record Slot,
          loc : Miner::Location,
          index : Int32,
          name : String,
          raw_name : String,
          value : String,
          raw_value : String,
          key : String = name,
          nested : Bool = false,
          carrier : Carrier? = nil,
          segment : Bool = false do
          # Where the value stands, as a finding names it.
          def place : String
            segment ? PATH : loc.label
          end
        end

        # `Slot#place` of a path segment.
        PATH = "path"

        # A class, since a slot cannot hold another one by value.
        class Carrier
          getter slot : Slot

          def initialize(@slot : Slot)
          end
        end

        # What a rule does to ONE slot's value. Exactly one strategy per change:
        #   REPLACE — `replace` is a DECODED value; `build` encodes it for the slot's location
        #             (URL-encode for query/form, JSON string for json, sanitized literal for
        #             header/cookie). Used by reflected_param (canary+marker) and ssti (polyglot).
        #   RAW     — `prefix`/`suffix` are WIRE-READY text wrapped around the slot's raw_value with
        #             NO decode/re-encode, so bytes are preserved exactly (`42` + `%27%22` stays
        #             `42%27%22`, never double-encoded). Used by error_based_sqli / backslash_powered
        #             (suffix) and lfi_param_traversal (prefix).
        #   WRAP    — JSON only: `wrap` is {text before, text after} the value as it is spelled, so
        #             `3` becomes `{"$ne":3}`. Used by nosql_operator_injection.
        #   RENAME  — multipart only: `rename` is added to the field's name (`q` → `q[]`).
        # A JSON number that RAW adds anything to is sent as a string, which is what a server that
        # builds its query from the value concatenates.
        record Change, replace : String? = nil, prefix : String = "", suffix : String = "",
          wrap : {String, String}? = nil, rename : String = ""

        # The insertion surfaces the value-injection rules inject by default: the query and the
        # parameter-bearing bodies. Headers/Cookies are NOT here — mutating an existing header/cookie value in the
        # single batched request a rule builds today can clobber Authorization/Content-Type/session
        # and break every OTHER param's probe, so header/cookie injection needs a per-slot multi-probe
        # rule model (a future rule passes an explicit `[..., Headers, Cookies]` list).
        DEFAULT_LOCATIONS = [Miner::Location::Query, Miner::Location::Form, Miner::Location::Multipart,
                             Miner::Location::Json]

        # The empty change-set: `build(detail, NO_CHANGES)` reproduces the original request (a
        # differential rule's baseline). A shared constant so the differential rules don't each
        # re-declare the typed empty array.
        NO_CHANGES = [] of {Slot, Change}

        # Request-semantics-critical headers never offered as injection slots even under aggressive:
        # replacing Authorization breaks auth (the response is an error page, not a reflection) and
        # replacing Content-Type changes how the body is parsed. `valid_header_name?` already drops
        # the hop-by-hop/framing set; this adds the two whose VALUE carries request meaning, not data.
        HEADER_INJECT_SKIP = Set{"authorization", "content-type"}

        # The enumerated request: its method (upcased), origin-form path (no query), and the
        # ordered injectable slots. Slot order is stable — query, then form/json body, then
        # headers, then cookies — so a rule's `.first(cap)` is deterministic and identical between
        # dedup_key and plan.
        #
        # `numbers` are the JSON body's numeric values, apart from `slots` because a rule that
        # changes every slot in ONE request must leave them alone: a string where a typed API wants
        # a number refuses the whole request, and every other parameter's probe with it. A rule
        # that sends one request per parameter takes them too (`Rule#injectables`).
        record Surface, method : String, path : String, slots : Array(Slot), numbers : Array(Slot) = [] of Slot

        # Past this a JSON body gives its root's own values only: the tree below is not built.
        NESTED_JSON_CAP = 64 * 1024
        # Values read out of one JSON body.
        MAX_JSON_VALUES = 256

        # Enumerate the injectable slots of `detail` across the requested `locations`. Returns nil
        # ONLY when the request line is malformed (the single case every rule declines on). Applies
        # location gates ONLY: Content-Type for form/json, `opts.aggressive` for headers/cookies,
        # and Inject's forbidden/hop-by-hop filter for headers. The method gate and the param cap
        # are the rule's to apply, on both the dedup_key and plan paths.
        #
        # The returned Surface is shared by every caller that asks about the same flow, so its
        # `slots` are read-only. Six insertion-point rules (and their plans) enumerate each flow
        # in turn, and every one parsed a JSON body again: 8 × 51 µs of the 423 µs the active
        # gate cost a 27 KiB JSON POST (bench/probe_passive_bench --active). So the last flow's
        # answer is kept, per location set. The key is the IDENTITY of the bytes `enumerate`
        # reads, held so their address cannot be reused while they are the key, and safe because
        # captured bytes are never written in place (P7). A content compare would walk a
        # multi-megabyte upload once per rule. Nothing below yields, so a fiber switch cannot
        # interleave a fill.
        def self.enumerate(detail : Store::FlowDetail, opts : Options,
                           locations : Array(Miner::Location)) : Surface?
          head = detail.request_head
          body = detail.request_body
          unless same_bytes?(head, @@memo_head) && same_bytes?(body, @@memo_body) &&
                 opts.aggressive == @@memo_aggressive && opts.allow_unsafe == @@memo_unsafe && detail.request_body_truncated? == @@memo_truncated
            @@memo_head = head
            @@memo_body = body
            @@memo_aggressive = opts.aggressive
            @@memo_unsafe = opts.allow_unsafe
            @@memo_truncated = detail.request_body_truncated?
            @@memo.clear
          end
          return @@memo[locations] if @@memo.has_key?(locations)
          @@memo[locations] = enumerate_uncached(detail, opts, locations)
        end

        @@memo_head : Bytes? = nil
        @@memo_body : Bytes? = nil
        @@memo_aggressive = false
        @@memo_unsafe = false
        @@memo_truncated = false
        @@memo = {} of Array(Miner::Location) => Surface?

        private def self.same_bytes?(a : Bytes?, b : Bytes?) : Bool
          return a.nil? && b.nil? if a.nil? || b.nil?
          a.to_unsafe == b.to_unsafe && a.size == b.size
        end

        private def self.enumerate_uncached(detail : Store::FlowDetail, opts : Options,
                                            locations : Array(Miner::Location)) : Surface?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          # Every caller refuses an unsafe method without the opt-in, so its body is not parsed: that
          # was most of the gate's time on a captured JSON POST, which a default scan never probes.
          return nil unless opts.allow_unsafe || SAFE_METHODS.includes?(method_up)
          path, query = split_target(Active.origin_form(target))
          slots = [] of Slot
          numbers = [] of Slot

          want_form = locations.includes?(Miner::Location::Form)
          want_json = locations.includes?(Miner::Location::Json)
          if locations.includes?(Miner::Location::Query)
            add_pairs(Miner::Location::Query, query, want_json, slots, numbers)
          end
          want_parts = locations.includes?(Miner::Location::Multipart)
          body = detail.request_body
          if (want_form || want_json || want_parts) && body && body_rebuildable?(detail)
            # Full head parse ONLY when a body exists — reuse HeaderList#get? so the Content-Type
            # last-match / case-insensitive semantics stay identical to the old per-rule reads. A
            # bodyless query-only GET/HEAD never reaches here, so its dedup key never allocates the
            # header block (the reflected_param fast path).
            ct = content_type(detail.request_head)
            # A JSON document is one whatever it is called: `fetch` with a string body says
            # `text/plain`, a Next.js action too, and curl's `-d` says it is a form.
            json = want_json && json_text?(body) &&
                   each_json_value(body) { |slot, number| (number ? numbers : slots) << slot }
            if !json && want_form && ct.includes?("x-www-form-urlencoded")
              # Not `.scrub`: this is the body the probe re-sends. `each_pair` slices on scanned
              # byte offsets, so an untouched field carrying a raw non-UTF-8 byte survives verbatim.
              add_pairs(Miner::Location::Form, String.new(body), want_json, slots, numbers)
            elsif !json && want_parts && ct.starts_with?("multipart/form-data")
              each_part(detail.request_head, body) { |part| slots << part.slot unless part.file }
            end
          end

          if opts.aggressive
            want_headers = locations.includes?(Miner::Location::Headers)
            want_cookies = locations.includes?(Miner::Location::Cookies)
            if want_headers || want_cookies
              enumerate_head(detail.request_head, want_headers, want_cookies) { |s| slots << s }
            end
          end

          Surface.new(method_up, path, slots, numbers)
        end

        # The parameters of a query or a form, with the values of a JSON document in place of the
        # parameter that holds it when `inside`.
        private def self.add_pairs(loc : Miner::Location, text : String, inside : Bool,
                                   slots : Array(Slot), numbers : Array(Slot)) : Nil
          each_pair(text) do |idx, raw_name, raw_value|
            slot = Slot.new(loc, idx, decode(raw_name), raw_name, decode(raw_value), raw_value)
            slots << slot unless inside && add_embedded(slot, slots, numbers)
          end
        end

        # The values of the JSON document `slot` holds (a tRPC `input`, react-admin's `filter`): text
        # behind the closing brace only breaks the document. False when it holds no string, so that
        # the parameter itself still stands for `ids=[1,2]`.
        private def self.add_embedded(slot : Slot, slots : Array(Slot), numbers : Array(Slot)) : Bool
          document = slot.value.to_slice
          return false unless document.size <= NESTED_JSON_CAP && json_text?(document)
          carrier = Carrier.new(slot)
          text = false
          each_json_value(document) do |value, number|
            text ||= !number
            (number ? numbers : slots) << value.copy_with(nested: true, carrier: carrier,
              name: value.name.starts_with?('[') ? "#{slot.name}#{value.name}" : "#{slot.name}.#{value.name}",
              key: value.key.empty? ? slot.name : value.key)
          end
          text
        end

        # How many ids of one path are asked about.
        MAX_SEGMENTS = 2

        # The ids in the path of an answer that was served, the last ones: a REST route has its record
        # there (`/users/17/orders/42`) where others have it in a parameter. With `names`, which an AGGRESSIVE
        # scan asks for, the last segment as well when it is a name behind another (`/tags/lamps`). None in
        # the path of a file.
        def self.path_slots(detail : Store::FlowDetail, path : String, names : Bool) : Array(Slot)
          none = [] of Slot
          return none unless (200..299).includes?(detail.row.status || 0) && path.valid_encoding?
          segments = path.split('/')
          last = segments.rindex { |text| !text.empty? } || return none
          return none if StaticAsset.extension(segments[last]).try { |ext| StaticAsset::MEDIA_EXT.includes?(ext) || TEXT_FILES.includes?(ext) }
          picked = segments.each_index.select { |i| id?(segments[i]) }.to_a.last(MAX_SEGMENTS)
          picked << last if names && !picked.includes?(last) && segments.first(last).any? { |text| !text.empty? }
          picked.map do |i|
            Slot.new(Miner::Location::Query, i, decode(segments[i]), segments[i], decode(segments[i]), segments[i], segment: true)
          end
        end

        private TEXT_FILES = {"js", "mjs", "css", "svg", "map"}

        private def self.id?(segment : String) : Bool
          !segment.empty? && Route.fold(segment) != segment
        end

        private def self.json_text?(bytes : Bytes) : Bool
          first = bytes.find { |b| !b.unsafe_chr.ascii_whitespace? }
          first == '{'.ord || first == '['.ord
        end

        # `slots` without the members a GraphQL or JSON-RPC envelope is read by. Changing `query`,
        # `operationName`, `jsonrpc` or `method` breaks the call before any resolver or handler
        # runs, so a batch probe that touched them tested none of the real arguments beside them.
        def self.application_slots(slots : Array(Slot)) : Array(Slot)
          protocol = [] of String
          slots.each do |slot|
            next unless slot.loc.json?
            at = slot.raw_name.rpartition('/')[0]
            if slot.key == "query" && GRAPHQL_DOCUMENT.matches?(slot.value.scrub)
              protocol << slot.raw_name << "#{at}/operationName" << "#{at}/extensions/"
            elsif slot.key == "jsonrpc"
              protocol << slot.raw_name << "#{at}/method" << "#{at}/id"
            end
          end
          return slots if protocol.empty?
          slots.reject { |s| s.loc.json? && protocol.any? { |p| p.ends_with?('/') ? s.raw_name.starts_with?(p) : s.raw_name == p } }
        end

        GRAPHQL_DOCUMENT = /\A[\s,]*+(?:#[^\n]*+\n[\s,]*+)*+(?:\{|(?:query|mutation|subscription|fragment)\b[^{]*+\{)/

        # The dedup key for `slots` — rule + host:PORT + METHOD + path + sorted, length-prefixed
        # `name@location` tokens. Length-prefixing stops a name containing '@'/','/':' from
        # colliding with a different set; sorting makes a reordered query dedup to one probe. This
        # is exactly reflected_param's historic format, now shared so every rule keys the same way.
        # A list is one surface whatever its length (`ids=["a","b"]`), and a route whatever its record. Where
        # segments of the path are all there is to ask about, that takes no look at the page: every article of
        # a site has another one, and none has a parameter that would tell them apart.
        def self.dedup_key(rule_id : String, detail : Store::FlowDetail, method_upcase : String,
                           path : String, slots : Array(Slot)) : String
          sig = slots.map do |s|
            next "#{s.index}@#{PATH}" if s.segment
            name = s.name.includes?('[') ? s.name.scrub.gsub(LIST_INDEX, "[]") : s.name
            "#{name.bytesize}:#{name}@#{s.loc.label}"
          end.uniq!.sort!.join(",")
          route = slots.all?(&.segment) ? "#{Route.titles(detail, path)}~#{Route.sample(path)}" : Route.key(detail, path)
          "#{rule_id}|#{detail.row.host}:#{detail.row.port}|#{method_upcase}|#{route}|#{sig}#{Route.handler(detail, slots.map { |slot| {slot.name, slot.value} })}"
        end

        private LIST_INDEX = /\[\d+\]/

        # Rebuild `detail`'s request with each (slot ⇒ change) applied and every other byte
        # verbatim, the request line normalized to origin-form, per-location encoding, and
        # Content-Length re-synced once. An EMPTY `changes` reproduces the original request
        # (re-normalized + CL-synced) — the baseline the differential rules send.
        def self.build(detail : Store::FlowDetail, changes : Array({Slot, Change})) : Bytes
          head_bytes, _, eol = Miner::Inject.split(detail.request_head)
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          path, query = split_target(Active.origin_form(target))
          body = detail.request_body
          new_body = body
          in_path, changes = changes.partition { |(s, _)| s.segment }
          path = with_segments(path, in_path) unless in_path.empty?
          changes = with_carriers(changes)

          # Query: rebuild from the FULL split list so bare flags / empty / no-'=' segments pass
          # through verbatim; splitting-then-joining an unchanged query is the identity.
          q_changes = changes.select { |(s, _)| s.loc.query? }
          unless q_changes.empty?
            pairs = query.split('&')
            q_changes.each { |(s, c)| pairs[s.index] = render_pair(s.raw_name, s.raw_value, c) if s.index < pairs.size }
            query = pairs.join('&')
          end

          # Form body: same pair rewrite over the urlencoded body.
          f_changes = changes.select { |(s, _)| s.loc.form? }
          if !f_changes.empty? && body && !body.empty?
            pairs = String.new(body).split('&')
            f_changes.each { |(s, c)| pairs[s.index] = render_pair(s.raw_name, s.raw_value, c) if s.index < pairs.size }
            new_body = pairs.join('&').to_slice
          end

          p_changes = changes.select { |(s, _)| s.loc.multipart? }
          new_body = rebuild_parts(detail.request_head, body, p_changes) if !p_changes.empty? && body

          # JSON body: the chosen values spliced, every other byte kept.
          j_changes = changes.select { |(s, _)| s.loc.json? }
          if !j_changes.empty? && body && !body.empty?
            rebuilt = rebuild_json(body, j_changes)
            new_body = rebuilt if rebuilt
          end

          b = new_body || Bytes.empty
          io = IO::Memory.new(detail.request_head.size + b.size + 256)
          first_end = AsciiBytes.index(head_bytes, eol.to_slice) || head_bytes.size
          first = String.new(head_bytes[0, first_end])
          parts = first.split(' ')
          first = "#{parts[0]} #{query.empty? ? path : "#{path}?#{query}"} #{parts[2]}" if parts.size == 3
          io << first
          rest = head_bytes[first_end..]
          # Header / cookie value rewrites (aggressive-only surfaces).
          if changes.any? { |(s, _)| s.loc.headers? || s.loc.cookies? }
            lines = String.new(rest).split(eol)
            h_changes = changes.select { |(s, _)| s.loc.headers? }
            apply_header_changes(lines, h_changes) unless h_changes.empty?
            c_changes = changes.select { |(s, _)| s.loc.cookies? }
            apply_cookie_changes(lines, c_changes) unless c_changes.empty?
            io << lines.join(eol)
          else
            io.write(rest)
          end
          io << eol << eol
          io.write(b) unless b.empty?
          Fuzz::ContentLength.sync(io.to_slice, false)
        end

        private def self.with_segments(path : String, changes : Array({Slot, Change})) : String
          segments = path.split('/')
          changes.each do |(s, c)|
            segments[s.index] = c.replace.try { |r| URI.encode_path_segment(r) } || "#{c.prefix}#{s.raw_value}#{c.suffix}"
          end
          segments.join('/')
        end

        # `changes` with those to values inside a parameter's JSON document made one change of that
        # parameter.
        private def self.with_carriers(changes : Array({Slot, Change})) : Array({Slot, Change})
          inside = {} of Slot => Array({Slot, Change})
          plain = changes.reject do |edit|
            carrier = edit[0].carrier || next false
            (inside[carrier.slot] ||= [] of {Slot, Change}) << edit
          end
          return changes if inside.empty?
          inside.each do |outer, edits|
            document = rebuild_json(outer.value.to_slice, edits) || next
            plain << {outer, Change.new(replace: String.new(document))}
          end
          plain
        end

        # ── internals ────────────────────────────────────────────────────────────────

        # "#{name}=#{value}" for one slot, encoded by strategy. REPLACE URL-encodes the decoded
        # value (space_to_plus:false — a `+` is not universally decoded back to a space, and the
        # markers/polyglots carry chars that must not sit raw on the request line). RAW wraps the
        # ON-WIRE value with no re-encode, so an already-encoded payload stays single-encoded.
        private def self.render_pair(raw_name : String, raw_value : String, change : Change) : String
          if r = change.replace
            "#{raw_name}=#{URI.encode_www_form(r, space_to_plus: false)}"
          else
            "#{raw_name}=#{change.prefix}#{raw_value}#{change.suffix}"
          end
        end

        # One part of a multipart body: its slot, whether it is a file, the byte spans of its name and
        # content, and where its delimiter starts.
        private record Part, slot : Slot, file : Bool, name_at : {Int32, Int32}, content_at : {Int32, Int32}, from : Int32 = 0

        # A body past this is an upload; its fields are not read.
        MULTIPART_CAP = 1024 * 1024
        # Parts read out of one body.
        MAX_PARTS = 128

        # Every named part of a multipart/form-data body, files included. Only CRLF-framed parts
        # count, which is what RFC 7578 asks for and every client writes. Walked as bytes: a file
        # part is rarely text.
        private def self.each_part(head : Bytes, body : Bytes, & : Part ->) : Nil
          return if body.size > MULTIPART_CAP
          type = Proxy::Codec::Http1.parse_request_head(head).headers.get?("Content-Type") || return
          boundary = MIME::Multipart.parse_boundary(type).presence || return
          text = String.new(body)
          delimiter = "--#{boundary}"
          at = text.starts_with?(delimiter) ? 0 : (AsciiBytes.index(body, "\r\n#{delimiter}".to_slice).try(&.+(2)) || return)
          MAX_PARTS.times do |index|
            open = at + delimiter.bytesize
            return unless text.byte_slice?(open, 2) == "\r\n"
            blank = AsciiBytes.index(body, "\r\n\r\n".to_slice, open) || return
            close = AsciiBytes.index(body, "\r\n#{delimiter}".to_slice, blank + 2) || return
            if close >= blank + 4 && (part = part_at(body, index, open + 2, blank, blank + 4, close))
              yield part.copy_with(from: at)
            end
            at = close + 2
          end
        end

        # `name="…"` as an attribute of its own, so `filename="…"` is not read as one.
        PART_NAME = /^Content-Disposition:[^\r\n]*?[;\s]name="([^"\r\n]*)"/im
        PART_FILE = /^Content-Disposition:[^\r\n]*?[;\s]filename\*?=/im

        private def self.part_at(body : Bytes, index : Int32, from : Int32, to : Int32, content : Int32, close : Int32) : Part?
          headers = String.new(body[from, to - from])
          return nil unless headers.valid_encoding? && (m = PART_NAME.match(headers)) && !m[1].empty?
          name_at = from + m.byte_begin(1)
          value = String.new(body[content, close - content])
          Part.new(Slot.new(Miner::Location::Multipart, index, m[1], m[1], value, value),
            PART_FILE.matches?(headers), {name_at, name_at + m[1].bytesize}, {content, close})
        end

        # `body` with `suffix` added to the names of the given multipart slots.
        def self.rename_parts(head : Bytes, body : Bytes, slots : Array(Slot), suffix : String) : Bytes
          rebuild_parts(head, body, slots.map { |slot| {slot, Change.new(rename: suffix)} })
        end

        # `body` without the given multipart slots.
        def self.drop_parts(head : Bytes, body : Bytes, slots : Array(Slot)) : Bytes
          gone = slots.map(&.index).to_set
          io = IO::Memory.new(body.size)
          pos = 0
          each_part(head, body) do |part|
            next unless gone.includes?(part.slot.index)
            io.write(body[pos, part.from - pos])
            pos = part.content_at[1] + 2
          end
          io.write(body[pos, body.size - pos])
          io.to_slice
        end

        # The multipart body with the chosen parts' names or values changed, every other byte kept.
        # A part's content is the value as it is, so a RAW payload is percent-decoded first.
        private def self.rebuild_parts(head : Bytes, body : Bytes, changes : Array({Slot, Change})) : Bytes
          by_index = {} of Int32 => Change
          changes.each { |(s, c)| by_index[s.index] = c }
          io = IO::Memory.new(body.size + 256)
          pos = 0
          each_part(head, body) do |part|
            next unless c = by_index[part.slot.index]?
            io.write(body[pos, part.name_at[1] - pos])
            io << c.rename
            pos = part.name_at[1]
            from, to = part.content_at
            io.write(body[pos, from - pos])
            if r = c.replace
              io << r
            else
              io << decode(c.prefix)
              io.write(body[from, to - from])
              io << decode(c.suffix)
            end
            pos = to
          end
          io.write(body[pos, body.size - pos])
          io.to_slice
        end

        # The JSON body with the chosen values mutated IN PLACE, every other byte the captured one.
        # nil when the body has none of them. REPLACE substitutes the decoded value; RAW wraps the
        # value with the payload URL-DECODED first — the rules' RAW payloads are URL-wire form
        # (`%27%22`, `%5C`) for the query/form layer, so in a JSON string the decoded character
        # (`'"`, `\`) is what a server actually concatenates into its SQL/template. In a string the
        # wrap goes inside the value's own quotes, so its original escapes are kept as spelled.
        #
        # Spliced, not re-serialized (#1183): `JSON.parse` + `to_json` folded a duplicated member
        # to its last value and re-spelled every number and escape in the body. A duplicated key
        # is mutated at EVERY occurrence, so the payload reaches a first-wins and a last-wins
        # parser alike.
        private def self.rebuild_json(body : Bytes, changes : Array({Slot, Change})) : Bytes?
          by_pointer = {} of String => Change
          changes.each { |(s, c)| by_pointer[s.raw_name] = c }
          edits = [] of {Int32, Int32, String}
          (json_leaves(body) || return nil).each do |leaf|
            next unless c = by_pointer[leaf.pointer]?
            from, to = leaf.value_start, leaf.value_end
            if w = c.wrap
              edits << {from, from, w[0]} << {to, to, w[1]}
            elsif r = c.replace
              edits << {from, to, r.to_json}
            elsif body[from] == '"'.ord
              edits << {from + 1, from + 1, json_inner(decode(c.prefix))}
              edits << {to - 1, to - 1, json_inner(decode(c.suffix))}
            elsif !(c.prefix.empty? && c.suffix.empty?)
              edits << {from, to, "#{decode(c.prefix)}#{String.new(body[from, to - from])}#{decode(c.suffix)}".to_json}
            end
          end
          # Leaves come level by level, the splice below runs front to back.
          edits.sort_by!(&.[0])
          io = IO::Memory.new(body.size + edits.sum(&.[2].bytesize))
          pos = 0
          edits.each do |(a, b, text)|
            io.write(body[pos, a - pos])
            io << text
            pos = b
          end
          io.write(body[pos, body.size - pos])
          io.to_slice
        end

        # `s` as the inside of a JSON string literal — its `to_json` without the quotes.
        private def self.json_inner(s : String) : String
          s.to_json[1...-1]
        end

        # Yield {full-list index, raw name, raw value} for each valid k=v of an &-joined string.
        # Same skip rules every rule used (empty pair / no '=' / empty name are skipped) — the
        # index counts ALL segments so a rebuilder can pass the skipped ones through untouched.
        private def self.each_pair(text : String, & : Int32, String, String ->)
          return if text.empty?
          text.split('&').each_with_index do |pair, i|
            next if pair.empty?
            eq = pair.index('=')
            next unless eq
            name = pair[0...eq]
            next if name.empty?
            yield i, name, pair[(eq + 1)..]
          end
        end

        # The body's scalar values: all of them, or past NESTED_JSON_CAP the root object's own.
        private def self.json_leaves(body : Bytes) : Array(JsonSpans::Leaf)?
          LEAVES.fetch({body.to_unsafe, body.size}) { read_leaves(body) }
        end

        # Every rule asks for the leaves of the same captured body, once per request it builds. By the
        # identity of bytes that are never written in place.
        private LEAVES = Recent({Pointer(UInt8), Int32}, Array(JsonSpans::Leaf)?).new(2)

        private def self.read_leaves(body : Bytes) : Array(JsonSpans::Leaf)?
          return JsonSpans.leaves(body, MAX_JSON_VALUES) if body.size <= NESTED_JSON_CAP
          JsonSpans.root_object(body).try &.members.compact_map do |m|
            next if body[m.value_start] == '{'.ord || body[m.value_start] == '['.ord
            JsonSpans::Leaf.new("/#{m.key.gsub('~', "~0").gsub('/', "~1")}", m.key, m.key, 1, m.value_start, m.value_end)
          end
        end

        # Yield {slot, is a number} for every string and number of a JSON document, the root's own
        # first, or false when it is none. Once per address, in first-appearance order, reading the
        # LAST occurrence's value: what `JSON.parse(..)` reports, minus its failure on a number past
        # Int64/Float64. Not `.scrub`: must read the same bytes build splices into, and a string
        # value may carry non-UTF-8 bytes. `true`, `false` and `null` are no slots.
        private def self.each_json_value(body : Bytes, & : Slot, Bool ->) : Bool
          last = {} of String => JsonSpans::Leaf
          (json_leaves(body) || return false).each { |leaf| last[leaf.pointer] = leaf }
          last.each_value do |leaf|
            raw = String.new(body[leaf.value_start, leaf.value_end - leaf.value_start])
            string = raw.starts_with?('"')
            next unless string || raw.starts_with?('-') || raw[0]?.try(&.ascii_number?)
            value = string ? JsonSpans.decode_string(raw) : raw
            yield Slot.new(Miner::Location::Json, -1, leaf.label, leaf.pointer, value, value,
              leaf.key, nested: leaf.depth > 1), !string
          end
          true
        end

        # Where the application's own arguments sit in the JSON body `slots` came from: `variables` of
        # a GraphQL request and `params` of a JSON-RPC call when they hold any value, else the root ("").
        def self.arguments_at(slots : Array(Slot)) : String
          slots.each do |slot|
            next unless slot.loc.json? && slot.carrier.nil?
            at = case slot.raw_name
                 when "/query"   then "/variables" if GRAPHQL_DOCUMENT.matches?(slot.value.scrub)
                 when "/jsonrpc" then "/params"
                 end
            return at if at && slots.any? { |s| s.loc.json? && s.raw_name.rpartition('/')[0] == at }
          end
          ""
        end

        # Enumerate header / cookie slots from the head bytes. Byte-safe line walk (skips a line
        # that is not valid UTF-8, via the shared Miner::Inject.each_ascii_line) so a binary/garbled
        # header can never make this raise. BOTH headers and cookie crumbs are addressed by NAME
        # (index -1), so `build` locates the target line by matching — a non-UTF-8 line the walk
        # skipped can never desync a positional index. Only names Inject deems injectable qualify
        # (forbidden/hop-by-hop headers excluded), minus the request-semantics-critical HEADER_INJECT_SKIP.
        private def self.enumerate_head(head : Bytes, want_headers : Bool, want_cookies : Bool,
                                        & : Slot ->)
          first = true
          Miner::Inject.each_ascii_line(head) do |line|
            if first
              first = false
              next # request line
            end
            colon = line.index(':')
            next unless colon
            name = line[0...colon].strip
            value = line[(colon + 1)..].strip
            if want_cookies && name.downcase == "cookie"
              value.split(';').each do |crumb|
                eq = crumb.index('=') || next
                cname = crumb[0...eq].strip
                next unless Miner::Inject.valid_cookie_name?(cname)
                cval = crumb[(eq + 1)..].strip
                yield Slot.new(Miner::Location::Cookies, -1, cname, cname, cval, cval)
              end
            elsif want_headers && Miner::Inject.valid_header_name?(name) &&
                  !HEADER_INJECT_SKIP.includes?(name.downcase)
              yield Slot.new(Miner::Location::Headers, -1, name, name, value, value)
            end
          end
        end

        # Rewrite the value of each targeted header, matched by NAME (first case-insensitive match).
        # REPLACE sanitizes CR/LF out of the injected value (header-smuggling guard); RAW wraps the
        # existing value. The name portion (original case + spacing before the colon) is preserved.
        private def self.apply_header_changes(lines : Array(String), changes : Array({Slot, Change}))
          changes.each do |(s, c)|
            target = s.raw_name.downcase
            lines.each_with_index do |line, i|
              next if i == 0
              colon = line.index(':') || next
              next unless line[0...colon].strip.downcase == target
              name_part = line[0...colon]
              newval = c.replace ? Miner::Inject.sanitize_value(c.replace.not_nil!) : "#{c.prefix}#{s.raw_value}#{c.suffix}"
              lines[i] = "#{name_part}: #{newval}"
              break
            end
          end
        end

        # Rewrite the targeted crumb(s) inside the (first) Cookie: header line, matched by name.
        private def self.apply_cookie_changes(lines : Array(String), changes : Array({Slot, Change}))
          by_name = {} of String => Change
          changes.each { |(s, c)| by_name[s.name] = c }
          lines.each_with_index do |line, i|
            colon = line.index(':') || next
            next unless line[0...colon].strip.downcase == "cookie"
            crumbs = line[(colon + 1)..].split(';').map do |crumb|
              eq = crumb.index('=')
              next crumb unless eq
              cname = crumb[0...eq].strip
              c = by_name[cname]? || next crumb
              lead = crumb[0...eq] # preserve any leading space before the name
              newval = c.replace ? Miner::Inject.sanitize_value(c.replace.not_nil!) : "#{c.prefix}#{crumb[(eq + 1)..].strip}#{c.suffix}"
              "#{lead}=#{newval}"
            end
            lines[i] = "#{line[0...colon]}:#{crumbs.join(';')}"
            break
          end
        end

        # Whether the captured request body is one a probe can rebuild: present, whole,
        # unobfuscated, unframed by Transfer-Encoding and unencoded. Asked here, where body slots
        # are made, so no rule that takes slots from `enumerate` can splice into a chunk or a gzip
        # stream. Which media types hold slots stays `enumerate`'s question (`text/json` counts).
        def self.body_rebuildable?(detail : Store::FlowDetail) : Bool
          body = detail.request_body || return false
          return false if body.empty? || detail.request_body_truncated?
          return false if Proxy::Codec::Http1.obfuscated_header?(detail.request_head)
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          return false if req.malformed? || req.headers.get?("Transfer-Encoding")
          req.headers.get_all("Content-Encoding").all? { |v| v.strip.downcase == "identity" }
        end

        # The stricter gate the out-of-band rules keep for a body they plant a URL in: also
        # within BODY_CAP, with exactly one Content-Type that is a form or JSON media type, or a text one
        # over JSON (`fetch` sends a string as text/plain), or with `multipart` a multipart form. True
        # without a body as well, since the query may hold a JSON document.
        def self.body_eligible?(detail : Store::FlowDetail, multipart : Bool = false) : Bool
          body = detail.request_body
          return true if body.nil? || body.empty?
          return false unless body.size <= BODY_CAP && body_rebuildable?(detail)
          types = Proxy::Codec::Http1.parse_request_head(detail.request_head).headers.get_all("Content-Type")
          return false unless types.size == 1
          media = types.first.split(';', 2).first.strip.downcase
          injectable_type?(media) || (media.in?("text/plain", "text/json") && json_text?(body)) ||
            (multipart && media == "multipart/form-data")
        end

        private def self.injectable_type?(media : String) : Bool
          media == "application/x-www-form-urlencoded" || media == "application/json" ||
            (media.starts_with?("application/") && media.ends_with?("+json"))
        end

        # The request's Content-Type (last match, case-insensitive, lower-cased), or "".
        private def self.content_type(head : Bytes) : String
          req = Proxy::Codec::Http1.parse_request_head(head)
          (req.headers.get?("Content-Type") || "").downcase
        rescue
          ""
        end

        # {path, query-without-'?'} — query is "" when the target has none.
        private def self.split_target(target : String) : {String, String}
          qi = target.index('?')
          return {target, ""} unless qi
          {target[0...qi], target[(qi + 1)..]}
        end

        # Percent-decoded name/value. UNSCRUBBED (a rule that PCREs it scrubs at the point of use).
        private def self.decode(s : String) : String
          URI.decode_www_form(s)
        rescue
          s
        end
      end
    end
  end
end
