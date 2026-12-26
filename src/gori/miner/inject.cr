require "uri"
require "json"
require "mime/multipart"
require "./types" # Location, which apply's own signature names
require "../fuzz/content_length"
require "../env"
require "../ascii_bytes"
require "../process_hook"
require "../json_spans"

module Gori::Miner
  # Adds candidate parameters to a request at a chosen location, keeping everything
  # else byte-exact. One uniform HTTP/1-form text path for h1 AND h2 (H2Engine re-frames
  # h1-form text to HPACK itself), preserving the request's existing EOL (captured/h2
  # requests are CRLF). Body locations re-sync Content-Length via Fuzz::ContentLength.
  module Inject
    # Query/form length guard — origins and intermediaries cap request-line/URL bytes.
    # The engine pre-splits buckets to respect this; this is the per-call ceiling.
    MAX_URL_BYTES = 8 * 1024

    # JSON candidate keys are injected into EVERY object node in the body (see
    # `json_slots`). The node set is capped (BFS shallow-first) and derived once from the
    # BASE body — a fixed count independent of the current bucket, so a name always hits the same
    # nodes across the initial bucket, its bisection halves, and confirmation (coverage invariance).
    MAX_JSON_NODES = 32

    # Hop-by-hop / framing headers a candidate name must never become.
    FORBIDDEN_HEADERS = Set{
      "host", "content-length", "connection", "transfer-encoding",
      "te", "upgrade", "keep-alive", "expect",
    }

    # The injection seam's LAST step (#818/#846): run the operator's per-request transform hook
    # over an ASSEMBLED request — candidate already injected, session bindings already resolved
    # — and return the bytes to actually send, or a failure reason when the hook could not run.
    #
    # This is what lets a signed API be mined at all: an app that requires every parameter to
    # carry an HMAC or a signed envelope rejects every raw candidate before the miner learns
    # anything, so the hook is the operator's chance to sign/wrap each probe as their engagement
    # requires. `ProcessHook.run` is the same primitive the Rewriter `pipe`, the Decoder `exec:`
    # step and the Probe `exec` rule use — no shell, argv exec'd directly (P1).
    #
    # FAILURE IS A SKIP, NEVER A CLEAN NEGATIVE. On a spawn failure, timeout, non-zero exit or
    # oversized output this returns `{nil, reason}` and the caller SKIPS the candidate with that
    # reason (`Miner::HookBackend` turns it into an errored send `Result`, which every miner send
    # site already refuses to read as a clean miss — #818 made this argument for Probe's `exec`
    # rule and it holds identically here: a hook that never ran must not make a candidate look
    # like a confirmed absence). A successful run returns `{stdout, nil}`.
    #
    # Note `ok?` excludes an `output_lost` result, so an empty `stdout` here is a hook that
    # deliberately produced an empty request, not a dropped one — the same guarantee the
    # Rewriter relies on to never splice "" onto the wire.
    def self.hook(request : Bytes, argv : Array(String), timeout : Time::Span,
                  env : Hash(String, String)? = nil) : {Bytes?, String?}
      res = ProcessHook.run(argv, request, timeout, env)
      if res.ok?
        {res.stdout, nil}
      else
        {nil, res.failure}
      end
    end

    # `request` carrying the parameter `name` with exactly `value`, as a pass over one value sends
    # it (`Seed#carrying`): a finding of such a pass has to be sent again the way it was found.
    def self.apply_value(request : Bytes, location : Location, name : String, value : String) : Bytes
      apply_with_spans(Seed.new(request).carrying(value), location, [{name, value}])[0]
    end

    # Add `params` ({name, value}) to `request` at `location`, byte-exact otherwise.
    def self.apply(request : Bytes, location : Location,
                   params : Array({String, String}),
                   add_cl_when_missing : Bool = false) : Bytes
      apply_with_spans(request, location, params, add_cl_when_missing)[0]
    end

    # `apply`, PLUS the byte spans in the RETURNED bytes that hold the injected candidate
    # names and values (final, post Content-Length sync offsets). A send seam marks those
    # `verbatim` so a `$NAME` an operator's wordlist carries — or any injected byte that
    # collides with a live session binding — is NOT expanded to the real credential on the
    # way to the target and reported back as a clean `0 errors` run. This is the same role
    # `Fuzz::Job#payload_spans` plays for the Fuzzer (the round-5 fix); the miner reaches the
    # send seam through here rather than through the fuzz Generator, so it needs its own spans.
    #
    # Only the INJECTED regions are protected: the seed's OWN `$BINDING` placeholders (the
    # operator's captured request) lie outside every span and still resolve at send. The
    # spans come out sorted and disjoint — what `Env.expand_bindings`' single-cursor walk
    # requires — and a location that injects nothing returns an empty list.
    def self.apply_with_spans(request : Bytes, location : Location,
                              params : Array({String, String}),
                              add_cl_when_missing : Bool = false) : {Bytes, Array({Int32, Int32})}
      apply_with_spans(Seed.new(request), location, params, add_cl_when_missing)
    end

    # The same over a request already taken apart — what a run uses, since every probe it sends
    # is the same request carrying different names.
    def self.apply_with_spans(seed : Seed, location : Location,
                              params : Array({String, String}),
                              add_cl_when_missing : Bool = false) : {Bytes, Array({Int32, Int32})}
      return {seed.request, [] of {Int32, Int32}} if params.empty?
      case value = seed.value
      in String       then params = params.map { |(name, _)| {name, value} }
      in LikelyValues then params = params.map_with_index { |(name, _), i| {name, value.for(name, i)} }
      in Nil
      end
      seed.inside[location]?.try do |container|
        params = params.map { |(name, sent)| {container.field(name), sent} }
      end
      case location
      in Location::Query     then inject_query(seed.request, params)
      in Location::Form      then inject_form(seed, params, add_cl_when_missing)
      in Location::Multipart then inject_multipart(seed, params, add_cl_when_missing)
      in Location::Json      then inject_json(seed, params, add_cl_when_missing)
      in Location::Headers   then inject_headers(seed, params)
      in Location::Cookies   then inject_cookies(seed, params)
      end
    end

    # Where a request keeps fields inside another: `user[` and `]` of `user[name]=bob`, `Input.` of
    # `Input.Email=x`.
    record Container, lead : String, tail : String do
      def field(name : String) : String
        "#{lead}#{name}#{tail}"
      end

      # What `field` is called in here: `role` for `user[role]`. nil for one that belongs elsewhere.
      def name_of(field : String) : String?
        return unless field.starts_with?(lead) && field.ends_with?(tail)
        name = field[lead.size...field.size - tail.size]? || ""
        name unless name.empty? || name.includes?('[') || name.includes?(']')
      end
    end

    # Each costs as many requests as the whole list does beside the parameters.
    CONTAINERS_MAX = 2

    # The containers `request` uses at `location`, the ones with the most fields first. A JSON body has
    # none here: a name goes into each of its objects as it is (`json_slots`).
    def self.containers(request : Bytes, location : Location) : Array(Container)
      return [] of Container unless nests?(location)
      fields = {} of Container => Set(String)
      # `items[0][id]` and `items[1][id]`: one item stands for the others.
      alike = {} of String => Container
      own_names(request, location, valued: true).each do |name|
        next unless found = container_of(name)
        container = alike[found[0].lead.gsub(/\d+/, "0")] ||= found[0]
        (fields[container] ||= Set(String).new) << found[1]
      end
      fields.keys.sort_by! { |container| -fields[container].size }.first(CONTAINERS_MAX)
    end

    # What a field inside another is called. A whole JSON body sent as a form is one name too, and so
    # is a URL behind a `?`: those hold dots and brackets that hold no fields.
    private HOLDS     = /\A[A-Za-z_][\w.\-\[\]:$]*[\[.]/
    private HOLDS_MAX = 128

    # What a framework reads for itself (`javax.faces.ViewState`).
    private RESERVED = /\A(?:javax?|jakarta|org|com|net)\./

    private def self.nests?(location : Location) : Bool
      location.query? || location.form? || location.multipart?
    end

    private def self.holds?(name : String) : Bool
      name.bytesize <= HOLDS_MAX && name.valid_encoding? && name.matches?(HOLDS)
    end

    # The container of the field `name`, and what the field is called in it. nil for a plain name, and
    # for the numbered or nameless one of a list (`ids[]`, `ids[0]`).
    private def self.container_of(name : String) : {Container, String}?
      return if !holds?(name) || name.matches?(RESERVED)
      name = name.rchop("[]")
      bracketed = name.ends_with?(']')
      return unless at = bracketed ? name.rindex('[') : name.rindex('.')
      field = bracketed ? name[at + 1...-1] : name[at + 1..]
      return if at == 0 || !field.matches?(/\A[A-Za-z_]/)
      {Container.new(name[0..at], bracketed ? "]" : ""), field}
    end

    # Where a BODY candidate goes: `lead` + the candidate text + `tail`, written at `at` (an
    # offset into the seed's body). Every body location is a list of these, because an injector
    # only ever adds to the captured bytes.
    record Slot, at : Int32, lead : String = "", tail : String = ""

    # The request a run mines, taken apart once.
    #
    # Everything here is a fact about the BASE request, and working it out per probe made a
    # large body expensive: parsing a 200 KB JSON one to find its objects allocated 3 MB for
    # every request sent.
    class Seed
      getter request : Bytes
      getter head : Bytes
      getter body : Bytes
      getter eol : String
      getter sep : Bytes
      # What the parameters added to it are sent with, whatever their pairs say: the one value a run
      # tries on all names (`Config#values`), or what each name suggests. nil: each its own.
      getter value : (String | LikelyValues)?
      # The container the parameters go into, by location. None: beside the ones the request has.
      getter inside = {} of Location => Container

      def initialize(@request : Bytes)
        @head, @body, @eol, @sep = Inject.split_sep(@request)
      end

      # The same request, whose added parameters carry `value`.
      def carrying(value : (String | LikelyValues)?) : Seed
        dup.tap(&.value=(value))
      end

      # The same request, whose added parameters go into these.
      def within(inside : Hash(Location, Container)) : Seed
        dup.tap(&.inside=(inside))
      end

      protected setter value, inside

      # The Content-Type as written: a multipart boundary is case-sensitive.
      getter content_type : String { Inject.header_value(@request, "content-type") || "" }

      # nil when there is no urlencoded body to append to — the test `Detect` offers Form by. A
      # bodyless or other-typed request has no body shape to preserve, so injecting would
      # fabricate one with no Content-Length and no Content-Type at all.
      getter form_slot : Slot? { find_form_slot }

      getter boundary : String? { MIME::Multipart.parse_boundary(content_type).presence }

      # Just before the LAST `--boundary--`, or a synthesised one when the body has none.
      getter multipart_slot : Slot? { find_multipart_slot }

      # One per object node of a JSON body, in document order — see `Inject.inject_json`.
      getter json_slots : Array(Slot) { Inject.json_slots(@body) }

      # The head and its separator, declaring a body of `body_len` bytes.
      def framing(body_len : Int32, add_cl_when_missing : Bool) : Bytes
        whole = @framing ||= join(@head, @sep)
        return whole unless at = Env.head_body_separator(whole)
        return whole unless edit = Fuzz::ContentLength.head_edit(whole, at[0], at[1], body_len, add_cl_when_missing)
        from, to, text = edit
        join(whole[0, from], text.to_slice, whole[to, whole.size - to])
      end

      @framing : Bytes?

      private def find_form_slot : Slot?
        return nil if @body.empty? || !content_type.downcase.includes?("x-www-form-urlencoded")
        Slot.new(@body.size, lead: @body[@body.size - 1] == 0x26_u8 ? "" : "&")
      end

      private def find_multipart_slot : Slot?
        return nil unless b = boundary
        close = "--#{b}--"
        if at = last_index_of(@body, close.to_slice)
          # A boundary delimiter must be preceded by CRLF; a well-formed body already ends the
          # prior part with it, but a synthesised/edited body might not.
          return Slot.new(at, lead: crlf_before?(at) ? "" : "\r\n")
        end
        Slot.new(@body.size, lead: @body.empty? || crlf_before?(@body.size) ? "" : "\r\n", tail: "#{close}\r\n")
      end

      private def join(*parts : Bytes) : Bytes
        io = IO::Memory.new(parts.sum(&.size))
        parts.each { |part| io.write(part) }
        io.to_slice
      end

      private def crlf_before?(at : Int32) : Bool
        at >= 2 && @body[at - 2] == 0x0d_u8 && @body[at - 1] == 0x0a_u8
      end

      # Last occurrence of `needle` in `haystack`, byte-wise (String#rindex would corrupt a
      # non-UTF-8 body). Taking the LAST match makes a boundary literal inside binary part data
      # harmless — only a trailing epilogue can follow the real close delimiter.
      private def last_index_of(haystack : Bytes, needle : Bytes) : Int32?
        i = haystack.size - needle.size
        while i >= 0
          return i if haystack[i, needle.size] == needle
          i -= 1
        end
        nil
      end
    end

    # The seed with `text` written into its body at each of `slots`, framed for the size it ends
    # up with, and the spans of `marks` (ranges of `text`) wherever it was written. One copy of
    # the body, whatever its size: the Content-Length is decided before a byte is written, not
    # corrected in a second pass over the finished request.
    private def self.insert(seed : Seed, slots : Array(Slot), text : String,
                            marks : Array({Int32, Int32}), add_cl : Bool) : {Bytes, Array({Int32, Int32})}
      grown = slots.sum(seed.body.size) { |slot| slot.lead.bytesize + text.bytesize + slot.tail.bytesize }
      framing = seed.framing(grown, add_cl)
      io = IO::Memory.new(framing.size + grown)
      io.write(framing)
      # Sorted and disjoint as they are built, which `Env.expand_bindings`' single-cursor walk
      # requires: slots come in body order and marks in text order.
      spans = Array({Int32, Int32}).new(slots.size * marks.size)
      from = 0
      slots.each do |slot|
        io.write(seed.body[from, slot.at - from])
        io << slot.lead
        start = io.pos.to_i32
        marks.each { |(a, b)| spans << {start + a, start + b} }
        io << text << slot.tail
        from = slot.at
      end
      io.write(seed.body[from, seed.body.size - from])
      {io.to_slice, spans}
    end

    # ── head/body split ──────────────────────────────────────────────────────────────

    # {head bytes (no trailing blank line), body bytes, line ending}. A request with no
    # blank line is treated as all-head with an empty body.
    def self.split(request : Bytes) : {Bytes, Bytes, String}
      head, body, eol, _ = split_sep(request)
      {head, body, eol}
    end

    # `split` plus the head/body separator bytes VERBATIM, for the injectors that rebuild the
    # request (`head + sep + body` is the input again). The boundary is `Env.head_body_separator`,
    # the rule `Fuzz::ContentLength.sync_at` and the send path use: a local LFLF/CRLFCRLF scan
    # missed a mixed `\n\r\n` terminator, read the whole request as head, and so put a Headers
    # candidate after the body and a Form candidate nowhere (the body read empty).
    def self.split_sep(request : Bytes) : {Bytes, Bytes, String, Bytes}
      unless found = Env.head_body_separator(request)
        # "no trailing blank line" is this method's stated contract, and the no-boundary
        # branch was breaking it: the whole request came back INCLUDING its last line
        # terminator, so `inject_headers`/`inject_cookies` (which append `head + eol + line`)
        # completed a blank line and wrote their header into the BODY. `inject_query` rewrites
        # the request line in place, which is why the three disagreed on the same input.
        return {chomp_eol(request), Bytes.empty, "\r\n", "\r\n\r\n".to_slice}
      end
      sep, sep_w = found
      # CRLF only for CRLFCRLF: LFLF and `\n\r\n` both end the last header line with a bare LF.
      eol = sep_w == 4 ? "\r\n" : "\n"
      body_start = sep + sep_w
      {request[0, sep], request[body_start, request.size - body_start], eol, request[sep, sep_w]}
    end

    # `bytes` without ONE trailing CRLF or LF. Byte-level and single: the head's own last line
    # terminator is what `split` must not hand back, and eating more would delete a header.
    private def self.chomp_eol(bytes : Bytes) : Bytes
      return bytes if bytes.empty? || bytes[bytes.size - 1] != 0x0a_u8
      drop = bytes.size >= 2 && bytes[bytes.size - 2] == 0x0d_u8 ? 2 : 1
      bytes[0, bytes.size - drop]
    end

    # The named header's value (case-insensitive), scanning only the head lines.
    def self.header_value(request : Bytes, name : String) : String?
      head, _, eol = split(request)
      String.new(head).split(eol).each do |line|
        if colon = line.index(':')
          return line[(colon + 1)..].strip if line[0...colon].strip.downcase == name.downcase
        end
      end
      nil
    end

    # ── query ───────────────────────────────────────────────────────────────────────

    private def self.inject_query(request : Bytes, params : Array({String, String})) : {Bytes, Array({Int32, Int32})}
      nl = request.index(0x0a_u8)
      return {request, [] of {Int32, Int32}} unless nl
      first = String.new(request[0, nl]).rstrip('\r')
      parts = first.split(' ')
      return {request, [] of {Int32, Int32}} unless parts.size == 3
      extra = encode_pairs(params)
      target = parts[1]
      sep = query_separator(target)
      eol = (nl > 0 && request[nl - 1] == 0x0d_u8) ? "\r\n" : "\n"
      io = IO::Memory.new(request.size + extra.bytesize + 8)
      io << parts[0] << ' ' << target << sep
      start = io.pos.to_i32
      io << extra
      span = {start, io.pos.to_i32}
      io << ' ' << parts[2] << eol
      rest_at = nl + 1
      io.write(request[rest_at, request.size - rest_at])
      {io.to_slice, [span]}
    end

    # The join byte that appends `extra` to the request target: `?` when there is no query
    # yet, nothing when the target already ends in `?`/`&`, `&` otherwise. Split out from the
    # old `append_query` so the injected span starts exactly AFTER this separator (the
    # separator is framing gori wrote, not an injected candidate byte).
    private def self.query_separator(target : String) : String
      if !target.includes?('?')
        "?"
      elsif target.ends_with?('?') || target.ends_with?('&')
        ""
      else
        "&"
      end
    end

    # Append a gori-authored cache-busting query parameter to the request line, returning the new
    # bytes plus the `{at, delta}` a caller carrying verbatim spans needs: `at` is the byte offset
    # the parameter was inserted at and `delta` how many bytes were added, so a span whose start is
    # `>= at` shifts by `delta`. Injected QUERY candidate spans live inside the request-target (before `at`) and so do
    # not move; a Headers/Cookies/body candidate's span lives past the request line (`>= at`) and
    # does. A request line that is not METHOD SP TARGET SP VERSION is returned unchanged with
    # `{0, 0}`, the same bail-out `inject_query` makes — there is nothing to append a query to.
    #
    # P7: this decorates gori's OWN probe, it does not rewrite operator bytes being replayed. The
    # name and value are ASCII-safe (a constant and lower-hex), carry no `$`, and are therefore
    # inert to the send seam's binding expansion whether or not a span protects them — so the
    # caller need only shift the EXISTING injected spans, never mark the cachebuster itself.
    def self.cachebuster(request : Bytes, name : String, value : String) : {Bytes, Int32, Int32}
      nl = request.index(0x0a_u8)
      return {request, 0, 0} unless nl
      first = String.new(request[0, nl]).rstrip('\r')
      parts = first.split(' ')
      return {request, 0, 0} unless parts.size == 3
      target = parts[1]
      sep = query_separator(target)
      extra = "#{sep}#{URI.encode_www_form(name)}=#{URI.encode_www_form(value)}"
      eol = (nl > 0 && request[nl - 1] == 0x0d_u8) ? "\r\n" : "\n"
      io = IO::Memory.new(request.size + extra.bytesize + 2)
      io << parts[0] << ' ' << target
      at = io.pos.to_i32
      io << extra << ' ' << parts[2] << eol
      rest_at = nl + 1
      io.write(request[rest_at, request.size - rest_at])
      {io.to_slice, at, extra.bytesize}
    end

    # ── form (application/x-www-form-urlencoded) ─────────────────────────────────────

    private def self.inject_form(seed : Seed, params : Array({String, String}), add_cl : Bool) : {Bytes, Array({Int32, Int32})}
      return {seed.request, [] of {Int32, Int32}} unless slot = seed.form_slot
      extra = encode_pairs(params)
      insert(seed, [slot], extra, [{0, extra.bytesize}], add_cl)
    end

    # `URI.encode_www_form(text).bytesize`, without building the String: the budgeting asks it
    # for every candidate of every probe. A space becomes `+` and any other byte outside the
    # unreserved set `%XX`.
    def self.encoded_size(text : String) : Int32
      text.to_slice.sum(0) { |b| b == 0x20_u8 || URI.unreserved?(b) ? 1 : 3 }
    end

    # Encoded straight into one builder. The map/join form allocated two encoded Strings plus an
    # interpolated third PER PAIR, plus the intermediate Array, before join copied them all again
    # — and a bucket is up to 256 pairs, rebuilt for every probe the bisection sends.
    private def self.encode_pairs(params : Array({String, String})) : String
      String.build do |io|
        params.each_with_index do |(n, v), i|
          io << '&' if i > 0
          URI.encode_www_form(n, io)
          io << '='
          URI.encode_www_form(v, io)
        end
      end
    end

    # ── multipart/form-data ──────────────────────────────────────────────────────────

    # Append candidate fields to a multipart body, byte-exact otherwise. We REUSE the
    # request's existing boundary and splice the new parts in just before the LAST
    # `--boundary--` close delimiter (not MIME::Multipart::Builder, which would mint a fresh
    # boundary and force a Content-Type rewrite + re-serialization that mangles binary parts).
    # Multipart is ALWAYS CRLF internally (RFC 7578), regardless of the head's EOL.
    #
    # The whole injected block is candidate content (Content-Disposition framing gori wrote plus
    # the injected names/values) — marked verbatim whole: no injected byte is ever scanned for a
    # `$NAME`, and the framing carries none.
    private def self.inject_multipart(seed : Seed, params : Array({String, String}), add_cl : Bool) : {Bytes, Array({Int32, Int32})}
      slot = seed.multipart_slot
      return {seed.request, [] of {Int32, Int32}} unless slot && (boundary = seed.boundary)
      additions = build_multipart_parts(seed, boundary, params) # each part already ends with CRLF
      return {seed.request, [] of {Int32, Int32}} if additions.empty?
      insert(seed, [slot], additions, [{0, additions.bytesize}], add_cl)
    end

    private def self.build_multipart_parts(seed : Seed, boundary : String, params : Array({String, String})) : String
      String.build do |sb|
        params.each do |(n, v)|
          next unless valid_multipart_name?(n)
          sb << "--" << boundary << "\r\n"
          sb << "Content-Disposition: form-data; name=\"" << n << "\"\r\n"
          sb << "\r\n"
          sb << line_value(seed, v) << "\r\n"
        end
      end
    end

    # ── json (object + nested objects + array roots) ─────────────────────────────────

    # Inject candidate keys into EVERY object node of the JSON body — the root object, objects
    # inside a root array, and nested objects — capped BFS shallow-first (MAX_JSON_NODES).
    #
    # SPLICED, never re-serialized (#1183). Each candidate member is appended after the last
    # member of its object and every other byte is the captured one. This used to be
    # `JSON.parse` + `node[n] = v` + `to_json`, and the hash folded a duplicated member away:
    # `{"dup":"first","dup":"second"}` went out as `{"dup":"second",…}` on every probe while
    # the baseline kept both, so a first-wins target was mined against a request it had never
    # been sent. The same round trip re-spelled numbers and escapes, and one number past
    # Int64/Float64 sent the whole body down the root-only fallback.
    private def self.inject_json(seed : Seed, params : Array({String, String}), add_cl : Bool) : {Bytes, Array({Int32, Int32})}
      return {seed.request, [] of {Int32, Int32}} if seed.json_slots.empty?
      # One mark per `"n":"v"` fragment; the commas between them are framing.
      marks = Array({Int32, Int32}).new(params.size)
      # A schema that takes a boolean turns the string "true" down.
      members = String.build do |io|
        params.each_with_index do |(n, v), i|
          io << ',' if i > 0
          start = io.bytesize
          n.to_json(io)
          io << ':'
          seed.value && json_literal?(v) ? (io << v) : v.to_json(io)
          marks << {start, io.bytesize}
        end
      end
      insert(seed, seed.json_slots, members, marks, add_cl)
    end

    private def self.json_literal?(value : String) : Bool
      value.valid_encoding? && JSON_LITERAL.matches?(value)
    end

    # A value that is itself JSON and no string.
    private JSON_LITERAL = /\A(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)\z/

    # Where members go in `body`: after the last member of each object node. Empty when it
    # carries none (array-of-scalars / scalar / bool / null root), which leaves the request
    # unchanged (Detect won't offer Json there; this only guards a hand-driven call).
    #
    # BYTE SAFETY — read before reaching for `String.new(body).scrub` here. `body` can be a
    # CAPTURE (the miner's `--flow` / MCP `flow_id` road) and may legitimately not be valid
    # UTF-8: a latin-1 form field, a binary blob a lax server accepts inside a JSON string.
    # `String#scrub` substitutes the three bytes of U+FFFD for every byte that is not valid
    # UTF-8, and the miner then SENT that. Measured, body `{"q":"hi","bin":"<ff fe 01 02>"}`:
    #
    #   before  … 62 69 6e 22 3a 22 ef bf bd ef bf bd 01 02 22 7d   4 captured bytes → 8
    #   after   … 62 69 6e 22 3a 22 ff fe 01 02 22 7d               intact
    #
    # A body that is not valid UTF-8, or not one JSON value, takes one slot right after its
    # first `{`. `json_object_node_count`, the gate `Detect` asks, reports 0 for the former, so
    # the Json location is not OFFERED for it and `gori run mine` names it skipped
    # (`warn_mine_locations`) instead of quietly mining a request it had rewritten.
    def self.json_slots(body : Bytes) : Array(Slot)
      nodes = String.new(body).valid_encoding? ? JsonSpans.objects(body, MAX_JSON_NODES) : nil
      return nodes.sort_by(&.tail).map { |n| Slot.new(n.tail, lead: n.empty? ? "" : ",") } if nodes
      return [] of Slot unless brace = body.index(0x7b_u8) # `{`
      [Slot.new(brace + 1, tail: closes_immediately?(body, brace + 1) ? "" : ",")]
    end

    # Whether the object just spliced into closes immediately (only JSON whitespace between
    # `from` and its `}`) — then the inserted pairs need no trailing comma.
    private def self.closes_immediately?(body : Bytes, from : Int32) : Bool
      i = from
      while i < body.size
        b = body[i]
        return b == 0x7d_u8 unless b == 0x20_u8 || b == 0x09_u8 || b == 0x0a_u8 || b == 0x0d_u8
        i += 1
      end
      false
    end

    # How many injectable object nodes the body carries (capped). Shared by Detect (is Json
    # applicable?) and the engine (per-name bucket byte-budget), so the two never drift.
    #
    # 0 for a body that is not valid UTF-8, and NOT via a `scrub`: `json_slots` does not
    # walk such a body's nodes, so there is no node set to count. The scrubbed
    # parse this used to do answered "yes, N nodes" about a body it had just rewritten — which
    # is how the Json location came to be auto-selected for `application/json` traffic the
    # miner could then only send corrupted. Reporting 0 makes `Detect` stop offering it, so a
    # surface that names it anyway gets the inapplicable-location warning it already has.
    def self.json_object_node_count(body : Bytes, cap : Int32) : Int32
      return 0 unless String.new(body).valid_encoding?
      JsonSpans.objects(body, cap).try(&.size) || 0
    end

    # ── headers ──────────────────────────────────────────────────────────────────────

    # Appending header lines needs no head parsing: the new lines go at the END, so the existing
    # head bytes are copied through verbatim. The old path took String.new(head) (a full copy),
    # split it into a String per line, then rebuild joined them back into another full copy
    # before writing — three passes over the head to append to it.
    private def self.inject_headers(seed : Seed, params : Array({String, String})) : {Bytes, Array({Int32, Int32})}
      head, body, eol, sep = seed.head, seed.body, seed.eol, seed.sep
      added = params.sum { |(n, v)| n.bytesize + v.bytesize + eol.bytesize + 2 }
      io = IO::Memory.new(head.size + added + sep.size + body.size)
      io.write(head)
      spans = [] of {Int32, Int32}
      params.each do |(n, v)|
        next unless valid_header_name?(n)
        io << eol
        start = io.pos.to_i32
        io << n << ": " << line_value(seed, v)
        spans << {start, io.pos.to_i32}
      end
      io.write(sep)
      io.write(body) unless body.empty?
      {io.to_slice, spans}
    end

    # ── cookies ──────────────────────────────────────────────────────────────────────

    private def self.inject_cookies(seed : Seed, params : Array({String, String})) : {Bytes, Array({Int32, Int32})}
      head, body, eol, sep = seed.head, seed.body, seed.eol, seed.sep
      lines = String.new(head).split(eol)
      additions = params.compact_map { |(n, v)| valid_cookie_name?(n) ? "#{n}=#{line_value(seed, v)}" : nil }
      return {seed.request, [] of {Int32, Int32}} if additions.empty?
      joined = additions.join("; ")
      idx = lines.index { |l| (c = l.index(':')) && c > 0 && l[0...c].strip.downcase == "cookie" }

      # Byte-identical to the old split/mutate/rebuild, but built through an IO so the injected
      # `joined` span (the added `name=value; …`) is recorded in final offsets. Appended to an
      # existing Cookie line, or added as a fresh one when there is none.
      io = IO::Memory.new(head.size + joined.bytesize + body.size + eol.bytesize * 4 + 16)
      start = 0
      stop = 0
      if idx
        lines.each_with_index do |line, i|
          io << eol if i > 0
          if i == idx
            # The line's own CR stays at its end: on a mixed `\n\r\n` head `eol` is `\n`, so a
            # CRLF Cookie line arrives here ending in `\r`, which `rstrip` used to eat.
            cr = line.ends_with?('\r') ? "\r" : ""
            io << line.rchop('\r').rstrip << "; "
            start = io.pos.to_i32
            io << joined
            stop = io.pos.to_i32
            io << cr
          else
            io << line
          end
        end
      else
        lines.each_with_index do |line, i|
          io << eol if i > 0
          io << line
        end
        io << eol << "Cookie: "
        start = io.pos.to_i32
        io << joined
        stop = io.pos.to_i32
      end
      io.write(sep)
      io.write(body) unless body.empty?
      {io.to_slice, [{start, stop}]}
    end

    # ── names the request ALREADY carries ────────────────────────────────────────────

    # The parameter names `request` already carries at `location` — the ones a mine must NOT
    # test, because a name that is visible in the request is by definition not a HIDDEN one.
    #
    # Testing them is not merely redundant, it is destructive at Json: the injector appends a
    # second `name` member after the operator's, and a last-wins parser — most of them — reads
    # that as OVERWRITING the operator's own value. Measured on
    # `{"user":"alice","q":"hi"}` with `user` in the wordlist — the miner sent
    # `{"user":"gq28707e5e","q":"hi"}`, the page changed because a REQUIRED parameter had been
    # replaced, and `user` came back as a CONFIRMED "hidden parameter" that was in the request
    # all along. When the clobbered value is what authorises the request, every other name
    # sharing that bucket rides the same altered response and pays a full bisection to be
    # cleared again. The other locations duplicate rather than replace (`?user=a&user=canary`,
    # a second `X-Api-Key:` line, a repeated cookie) — no corruption, but the same false
    # finding, decided by whichever copy the origin happens to prefer.
    #
    # Header names come back DOWN-CASED (field names are case-insensitive); query/form/
    # multipart/json/cookie names are byte-exact, because those namespaces are case-sensitive.
    # Best-effort by design: a body this cannot parse yields an empty set, which only means the
    # miner tests a name it might have skipped — never that it skips one it should have tested.
    #
    # `user[name]=bob` carries `user` as well: `user=x` beside it takes the place of what is in it.
    def self.existing_names(request : Bytes, location : Location) : Set(String)
      names = own_names(request, location)
      return names unless nests?(location)
      own_names(request, location, valued: true).each do |name|
        next unless holds?(name)
        name.each_char_with_index { |char, i| names << name[0...i] if i > 0 && (char == '[' || char == '.') }
      end
      names
    end

    # The names as `request` spells them; `valued`, only those with a `=` behind them: `?jquery.min.js`
    # is no field.
    private def self.own_names(request : Bytes, location : Location, valued : Bool = false) : Set(String)
      case location
      in Location::Query     then query_names(request, valued)
      in Location::Form      then form_names(request, valued)
      in Location::Multipart then multipart_names(request)
      in Location::Json      then json_names(request)
      in Location::Headers   then header_names(request)
      in Location::Cookies   then cookie_names(request)
      end
    end

    private def self.query_names(request : Bytes, valued : Bool) : Set(String)
      nl = request.index(0x0a_u8)
      return Set(String).new unless nl
      target = String.new(request[0, nl]).rstrip('\r').split(' ')[1]? || ""
      qi = target.index('?')
      return Set(String).new unless qi
      form_pair_names(target[(qi + 1)..], valued)
    end

    private def self.form_names(request : Bytes, valued : Bool) : Set(String)
      _, body, _ = split(request)
      return Set(String).new if body.empty?
      ct = (header_value(request, "content-type") || "").downcase
      return Set(String).new unless ct.includes?("x-www-form-urlencoded")
      text = String.new(body)
      return Set(String).new unless text.valid_encoding?
      form_pair_names(text, valued)
    end

    # `a=1&b=2` → {"a", "b"}, each key URL-DECODED so it is comparable to a raw wordlist name
    # (the injector encodes on the way out, so `v%2Fx` in the request IS the candidate `v/x`).
    private def self.form_pair_names(query : String, valued : Bool) : Set(String)
      found = Set(String).new
      query.split('&') do |pair|
        next if pair.empty?
        key, equals, _ = pair.partition('=')
        next if key.empty? || (valued && equals.empty?)
        found << (URI.decode_www_form(key) rescue key)
      end
      found
    end

    # Field names off each `Content-Disposition: form-data; name="…"` line. Walked as BYTES,
    # line by line: a multipart body routinely carries a binary file part, and both `String`
    # regexes (PCRE2 raises on a subject that is not valid UTF-8) and a naive `name="` scan
    # over the whole body (which would read a match out of the file's own bytes) are wrong here.
    #
    # Only lines inside a PART HEADER BLOCK count — after a `--boundary` delimiter, before the
    # blank line that opens the part's content. Scanning every line instead broke the one
    # invariant `existing_names` promises (it may test a name it could have skipped, never the
    # reverse): a part whose CONTENT is a pasted HTTP dump, a forwarded mail, an uploaded
    # capture — anything carrying its own `Content-Disposition: … name="admin"` line — would
    # contribute `admin` as a phantom, and a genuinely hidden `admin` would then go untested
    # while both surfaces reported it as already-in-request.
    private def self.multipart_names(request : Bytes) : Set(String)
      found = Set(String).new
      raw_ct = header_value(request, "content-type")
      return found unless raw_ct
      boundary = MIME::Multipart.parse_boundary(raw_ct)
      return found if boundary.nil? || boundary.empty?
      _, body, _ = split(request)
      delim = "--#{boundary}"
      in_headers = false
      each_ascii_line(body) do |line|
        if line.starts_with?(delim)
          in_headers = true # a delimiter opens the next part's headers (the close one ends the body)
        elsif in_headers
          if line.empty?
            in_headers = false # the blank line that ends this part's headers
          elsif (colon = line.index(':')) && line[0...colon].strip.downcase == "content-disposition"
            (name = quoted_param(line[(colon + 1)..], "name")) && (found << name)
          end
        end
      end
      found
    end

    # `…; name="q"; filename="a.txt"` → the value of `param`, or nil. Quoted form only — that is
    # what `build_multipart_parts` writes and what every real multipart client sends.
    private def self.quoted_param(attrs : String, param : String) : String?
      needle = "#{param}=\""
      i = 0
      while at = attrs.index(needle, i)
        # Only a real attribute boundary counts, so `filename="…"` is not read as `name`.
        before = at == 0 ? ';' : attrs[at - 1]
        if before == ';' || before == ' ' || before == '\t'
          rest = attrs[(at + needle.size)..]
          close = rest.index('"')
          return close ? rest[0, close] : nil
        end
        i = at + needle.size
      end
      nil
    end

    # Keys of every object node the Json injector would write into — the node set is the same
    # capped BFS `json_slots` walks, so this cannot disagree with what gets clobbered.
    # A body that does not parse takes the `{`-splice road, whose keys this cannot read, so it
    # reports none: best-effort, as above.
    private def self.json_names(request : Bytes) : Set(String)
      _, body, _ = split(request)
      found = Set(String).new
      return found if body.empty? || !String.new(body).valid_encoding?
      JsonSpans.objects(body, MAX_JSON_NODES).try &.each do |node|
        node.members.each { |m| found << m.key }
      end
      found
    end

    private def self.header_names(request : Bytes) : Set(String)
      head, _, _ = split(request)
      found = Set(String).new
      each_ascii_line(head) do |line|
        if (colon = line.index(':')) && colon > 0
          found << line[0...colon].strip.downcase
        end
      end
      found
    end

    private def self.cookie_names(request : Bytes) : Set(String)
      found = Set(String).new
      head, _, _ = split(request)
      each_ascii_line(head) do |line|
        next unless (colon = line.index(':')) && colon > 0 && line[0...colon].strip.downcase == "cookie"
        line[(colon + 1)..].split(';') do |pair|
          name = pair.partition('=')[0].strip
          found << name unless name.empty?
        end
      end
      found
    end

    # Yield each CRLF/LF-delimited line of `bytes` as a String, skipping any line that is not
    # valid UTF-8 (a binary multipart part) rather than scrubbing it into one. EMPTY lines are
    # yielded: `multipart_names` reads the blank line as the end of a part.'s header block, and
    # the head walkers ignore a line with no colon anyway. Public so Probe::Active::InsertionPoints
    # walks request-head lines with the SAME byte-safe (invalid-UTF-8-skipping) semantics.
    def self.each_ascii_line(bytes : Bytes, & : String ->) : Nil
      start = 0
      i = 0
      while i <= bytes.size
        if i == bytes.size || bytes[i] == 0x0a_u8
          stop = i
          stop -= 1 if stop > start && bytes[stop - 1] == 0x0d_u8
          line = String.new(bytes[start, stop - start])
          yield line if line.valid_encoding?
          start = i + 1
        end
        i += 1
      end
    end

    # ── name/value validity ──────────────────────────────────────────────────────────

    def self.valid_header_name?(name : String) : Bool
      return false if name.empty? || name.size > 64
      ln = name.downcase
      return false if FORBIDDEN_HEADERS.includes?(ln)
      return false if ln.starts_with?("proxy-")
      name.each_char { |c| return false unless token_char?(c) }
      true
    end

    # A cookie name: token chars minus the cookie separators ; = and space (already
    # excluded by token_char?). Same charset is safe for cookies.
    def self.valid_cookie_name?(name : String) : Bool
      return false if name.empty? || name.size > 64
      name.each_char { |c| return false unless token_char?(c) }
      true
    end

    # A multipart field name sits in a quoted `name="…"`, so it may contain far more than an HTTP
    # token (real params like `user[id]`, `a/b`, `x:y` are common) — token_char? is intentionally
    # NOT reused. Reject only what breaks the Content-Disposition line or smuggles frames: the
    # quote itself, a backslash escape (RFC 7578 discourages it; naive parsers mishandle), the CD
    # param separator `;`, and any control char (covers CR/LF).
    def self.valid_multipart_name?(name : String) : Bool
      return false if name.empty? || name.bytesize > 256
      name.each_char do |c|
        return false if c == '"' || c == '\\' || c == ';'
        return false if c.ord < 0x20 || c.ord == 0x7f
      end
      true
    end

    private def self.token_char?(c : Char) : Bool
      c.ascii_letter? || c.ascii_number? || "!#$%&'*+-.^_`|~".includes?(c)
    end

    # A value that goes on a line as it is: the operator's own (`Seed#value`) with every byte of it.
    # One that a name suggests can come from the target.
    private def self.line_value(seed : Seed, v : String) : String
      seed.value.is_a?(String) ? v : sanitize_value(v)
    end

    # Strip CR/LF from an injected header/cookie value (header smuggling guard). Public so
    # Probe::Active::InsertionPoints shares the one header-smuggling guard.
    def self.sanitize_value(v : String) : String
      v.delete("\r\n")
    end
  end
end
