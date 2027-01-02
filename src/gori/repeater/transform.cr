require "json"
require "uri"
require "mime/multipart"
require "random/secure"
require "../ascii_bytes"
require "../env"
require "../form_data"
require "../media_type"
require "../multipart"
require "../raw_json"
require "../import/xml_mini"
require "../proxy/codec/http1"
require "./flow_request"

module Gori::Repeater
  # An OPERATOR-INVOKED rewrite of a request draft (DESIGN.md §7, 2026-11-29): change its method
  # (GET/HEAD → POST moves the query into a form body, anything else → GET moves a form body into
  # the query), or convert its body between form-urlencoded, JSON, multipart and XML.
  #
  # It changes bytes because the operator asked, never implicitly, so it is the opposite of the
  # sanitizing P7 forbids — and it holds to P7 everywhere the meaning does not change: bytes that
  # only MOVE (a query becoming a body) move verbatim, a malformed `%zz` included; every header
  # line it does not have to touch keeps its spelling, position and terminator; a header it
  # replaces keeps its line and its name's spelling. Where it cannot convert faithfully it
  # REFUSES with a reason a surface shows verbatim (`Refused`), rather than producing something
  # subtly different: a file part, an attribute, a nested array XML cannot name, a value JSON
  # cannot carry, a chunked or compressed body.
  #
  # Pure: text in, text res, no IO and no surface. One implementation for the Repeater tab's
  # palette verbs and, through `Plan.build` (`PlanOptions#transform`), for `gori run send` and
  # MCP `send_request`.
  #
  # Operator tokens (`$ENV.X`, `$BIND.X`, `$GEN.…`, `§…§` markers) are ordinary text here: they
  # survive every conversion unchanged — the form encoder and decoder copy them through rather
  # than percent-coding them — so they still expand at send.
  module Transform
    extend self

    # A body encoding the transform reads and writes.
    enum Encoding
      Form
      Json
      Multipart
      Xml

      def label : String
        case self
        in Form      then "form-urlencoded"
        in Json      then "JSON"
        in Multipart then "multipart"
        in Xml       then "XML"
        end
      end

      # The `Content-Type` value a converted body is declared with (multipart adds its boundary).
      def content_type : String
        case self
        in Form      then "application/x-www-form-urlencoded"
        in Json      then "application/json"
        in Multipart then "multipart/form-data"
        in Xml       then "application/xml"
        end
      end
    end

    # The spellings `--body-as` and MCP `body_as` accept, in the order their help lists them.
    ENCODING_NAMES = {"form" => Encoding::Form, "json" => Encoding::Json,
                      "multipart" => Encoding::Multipart, "xml" => Encoding::Xml}

    def parse_encoding(name : String) : Encoding?
      ENCODING_NAMES[name.strip.downcase]?
    end

    # A surface's request for a transform. With both asked, a request that HAS a body is converted
    # first and then changes method (`body_as: form` + `change_method` turns a JSON POST into a
    # GET with a query); one with NO body changes method first, so a GET can become a JSON POST.
    # `sync_length` decides whether gori manages Content-Length for either rewrite (the tab's
    # auto-Content-Length toggle; headless sends always do). `markers_live` is PROVENANCE: whether
    # the send will read `§…§` as payload markers (a Repeater draft) or as the bytes they are (an
    # evidence tab with undeclared markers, and every headless send, which renders no markers).
    # `tokens_live` is the same fact for tokens: false when the send expands nothing (an evidence
    # replay), so a `$name` decoded out of an escape is only text there and is not refused.
    record Spec, change_method : Bool = false, body_as : Encoding? = nil, sync_length : Bool = true,
      markers_live : Bool = false, tokens_live : Bool = true do
      def requested? : Bool
        change_method || !body_as.nil?
      end
    end

    # The rewritten request and what was done (or, for a no-op, why nothing was), one short
    # sentence each, for a status line, a stderr line or a JSON `transformed` list.
    # `moved` is the body text a method change appended to the request-target, for a caller that
    # has to judge it again once its tokens expand (`Plan.build`); nil when nothing moved there.
    record Outcome, text : String, notes : Array(String), moved : String? = nil

    # A conversion gori will not do, with the reason in words a surface shows as written.
    class Refused < Gori::Error
    end

    # Above this a body is refused rather than walked (the PARAMS pane's ceiling).
    MAX_BODY = FormData::MAX_BODY
    # JSON / XML nesting the walk follows before refusing (well past any real request body).
    MAX_DEPTH = 64

    # The most bytes of field names a flattened JSON body may spell. Each field repeats the names
    # of everything that holds it, so one long name over a large array is the product of the two.
    MAX_FLAT_NAMES = 32 * 1024 * 1024

    def apply(text : String, spec : Spec) : Outcome
      apply(text, change_method: spec.change_method, body_as: spec.body_as, sync_length: spec.sync_length,
        markers_live: spec.markers_live, tokens_live: spec.tokens_live)
    end

    def apply(text : String, *, change_method : Bool = false, body_as : Encoding? = nil,
              sync_length : Bool = true, markers_live : Bool = false, tokens_live : Bool = true) : Outcome
      notes = [] of String
      moved = nil
      # A bodyless request has nothing to convert until the method change gives it one.
      method_first = change_method && !body_as.nil? && Request.parse(text).body.empty?
      if method_first
        res = Transform.change_method(text, sync_length)
        text = res.text
        notes.concat(res.notes)
        moved = res.moved
      end
      if to = body_as
        res = convert_body(text, to, sync_length, markers_live, tokens_live)
        text = res.text
        notes.concat(res.notes)
      end
      if change_method && !method_first
        res = Transform.change_method(text, sync_length)
        text = res.text
        notes.concat(res.notes)
        moved = res.moved
      end
      Outcome.new(text, notes, moved)
    end

    # Whether `text` holds a token the SEND SEAM will expand — a `$BIND.X` / `$GEN.X` reference,
    # or, under the bare grammar, a `$NAME` that names a declared session binding — read with the
    # seam's own token reader. A bare `$5` or an unknown `$name` is text there and not counted.
    def seam_token?(text : String) : Bool
      bytes = text.to_slice
      prefix = Settings.env_prefix
      return false if prefix.empty?
      return false unless bytes.index(prefix.to_slice[0])
      bindings = Literals.binding_names # once per call, not per token
      i = 0
      while i < bytes.size
        if Env.prefix_at?(bytes, prefix, i) && (found = Env.read_token_at(bytes, i, bytes.size))
          return true if found.kind.token? && Literals.seam_ref?(found, bindings)
          i += found.width
        else
          i += 1
        end
      end
      false
    end

    # GET/HEAD → POST: the raw query (the bytes between the target's first `?` and any
    # `#fragment`, which stays on the target) becomes the body, declared form-urlencoded and
    # framed with a Content-Length (`Content-Length: 0` when there was no query). Any other
    # method → GET: a form-urlencoded (or empty) body is appended to the query with `?` or `&`,
    # and Content-Type/Content-Length go. Moved bytes are never re-encoded. With `sync_length`
    # false (auto-Content-Length off in the tab) Content-Length is left exactly as the operator
    # has it, in both directions, and the notice says so.
    def change_method(text : String, sync_length : Bool = true) : Outcome
      req = Request.parse(text)
      refuse_chunked(req)
      method, target = FlowRequest.method_and_target(req.request_line.to_slice) ||
                       raise Refused.new("the request line is not METHOD TARGET VERSION — fix it and try again")
      if method.upcase.in?("GET", "HEAD")
        to_post(req, method, target, sync_length)
      else
        to_get(req, method, target, sync_length)
      end
    end

    # The body re-encoded as `to`. The source encoding is the one `Content-Type` names, read the
    # way pretty-print reads it (`MediaType.json?`, `form_urlencoded?`, `multipart?`, an `xml`
    # type); a body with no such type is refused rather than guessed at. Content-Type is replaced
    # in place (or added); `sync_length` updates an existing Content-Length in place, or adds one,
    # and leaves it alone when false. Converting to the encoding the body already has is a no-op.
    # `markers_live` and `tokens_live` are `Spec`'s: false makes `§`, or a token, ordinary text.
    def convert_body(text : String, to : Encoding, sync_length : Bool = true, markers_live : Bool = false,
                     tokens_live : Bool = true) : Outcome
      req = Request.parse(text)
      refuse_chunked(req)
      raise Refused.new("the request has no body to convert") if req.body.empty?
      if req.body.bytesize > MAX_BODY
        raise Refused.new("the body is over #{MAX_BODY // (1024 * 1024)} MiB — too large to convert")
      end
      refuse_encoded(req)
      from, ct = source_encoding(content_type_of(req))
      return Outcome.new(text, ["the body is already #{to.label} — nothing to convert"]) if from == to

      lit = Literals.new(markers_live, tokens_live)
      members = decode(from, req.body, ct, lit)
      body, content_type = encode(to, members, lit)
      req.set_header("content-type", "Content-Type", content_type)
      notes = ["converted the body from #{from.label} to #{to.label}"]
      frame_length(req, body.bytesize, notes) if sync_length
      req.body = body
      Outcome.new(req.render, notes)
    end

    # A boundary that occurs in none of `texts`: the multipart encoder's, exposed so its one
    # promise is spec-able with a candidate that collides first.
    def fresh_boundary(texts : Enumerable(String),
                       candidate : Proc(String) = -> { "----goriBoundary#{Random::Secure.hex(12)}" }) : String
      loop do
        b = candidate.call
        return b unless texts.any?(&.includes?(b))
      end
    end

    # --- method change --------------------------------------------------------

    private def to_post(req : Request, method : String, target : String, sync_length : Bool) : Outcome
      unless req.body.empty?
        raise Refused.new("this #{method} already carries a body — clear it before moving the query into one")
      end
      content_type_of(req) # two Content-Type headers are refused here as for a conversion
      base, hash, fragment = target.partition('#')
      path, sep, query = base.partition('?')
      raise Refused.new("the request target has nothing before its `?`") if sep.size > 0 && path.empty?
      rewrite_request_line(req, "POST", sep.empty? ? nil : "#{path}#{hash}#{fragment}")
      req.set_header("content-type", "Content-Type", Encoding::Form.content_type)
      notes = [sep.empty? ? "changed the method from #{method} to POST (no query, so the body is empty)" : "changed the method from #{method} to POST and moved the query into the body"]
      if sync_length
        frame_length(req, query.bytesize, notes, add_empty: true)
      else
        notes << LENGTH_LEFT
      end
      req.body = query
      Outcome.new(req.render, notes)
    end

    private def to_get(req : Request, method : String, target : String, sync_length : Bool) : Outcome
      body = req.body
      unless body.empty?
        refuse_encoded(req)
        unless form_type?(content_type_of(req))
          raise Refused.new("the body is not form-urlencoded; convert it first")
        end
        unless Proxy::Codec::Http1.request_token_safe?(body)
          raise Refused.new("the body holds whitespace or control bytes, which cannot ride the request line")
        end
        # In a target everything after `#` is a fragment the client never sends, so the fields
        # after a raw `#` would silently leave the request.
        if body.includes?('#')
          raise Refused.new("the body holds a raw `#`, which would cut the query into a fragment — percent-encode it as %23 first")
        end
      end
      new_target = body.empty? ? target : append_query(target, body)
      rewrite_request_line(req, "GET", body.empty? ? nil : new_target)
      req.remove_header("content-type")
      req.body = ""
      notes = [body.empty? ? "changed the method from #{method} to GET" : "changed the method from #{method} to GET and moved the body into the query"]
      if sync_length
        drop_length(req, notes)
      else
        notes << LENGTH_LEFT
      end
      Outcome.new(req.render, notes, body.empty? ? nil : body)
    end

    # The Content-Length a bodyless GET no longer needs: a single plain one goes; a duplicated or
    # non-numeric one is a framing probe and stays, said the way `frame_length` says it.
    private def drop_length(req : Request, notes : Array(String)) : Nil
      at = req.header_indices("content-length")
      return if at.empty?
      if at.size == 1 && Proxy::Codec::Http1.rewritable_length_header?(req.lines[at.first][0])
        req.remove_header("content-length")
      else
        notes << LENGTH_AS_WRITTEN
      end
    end

    LENGTH_AS_WRITTEN = "Content-Length left as written (it is duplicated or not a plain number)"

    # The notice for a method change under auto-Content-Length off.
    LENGTH_LEFT = "Content-Length left as you have it (auto Content-Length is off)"

    # `target` with `query` appended to its query string, ahead of any `#fragment`.
    private def append_query(target : String, query : String) : String
      base, hash, fragment = target.partition('#')
      joiner =
        if !base.includes?('?')
          "?"
        elsif base.ends_with?('?') || base.ends_with?('&')
          ""
        else
          "&"
        end
      "#{base}#{joiner}#{query}#{hash}#{fragment}"
    end

    # --- shared request checks --------------------------------------------------

    private def refuse_chunked(req : Request) : Nil
      return unless req.any_header?("transfer-encoding")
      raise Refused.new("the request is chunked (Transfer-Encoding) — remove the header and send a plain body first")
    end

    private def refuse_encoded(req : Request) : Nil
      return unless req.any_header?("content-encoding")
      raise Refused.new("the body is compressed (Content-Encoding) — send it decoded first")
    end

    # The one Content-Type value, or nil. Two are refused: which one describes the body is the
    # question a parser-differential probe is asking, and the transform cannot answer it.
    private def content_type_of(req : Request) : String?
      values = req.header_values("content-type")
      if values.size > 1
        raise Refused.new("the request has #{values.size} Content-Type headers — keep the one that describes the body")
      end
      values.first?
    end

    # The body's encoding and the Content-Type value that named it.
    private def source_encoding(ct : String?) : {Encoding, String}
      unless ct
        raise Refused.new("the request has no Content-Type, so the body's encoding is unknown — add one naming form, JSON, multipart or XML")
      end
      if MediaType.binary_document?(ct)
        raise Refused.new("the body is a binary document (#{MediaType.essence(ct)}), not form, JSON, multipart or XML")
      end
      # Pretty-print's families, asked of the media type's ESSENCE (`MediaType.essence`) and not
      # the whole value: pretty-print's substring tests are a "worth trying" gate, and a rewrite
      # that acted on one would read `application/json; x=x-www-form-urlencoded` as a form, or a
      # boundary that spells `json` as JSON. This is a dispatch, so it is precise.
      essence = MediaType.essence(ct) || ""
      encoding =
        if MediaType.multipart?(ct)
          Encoding::Multipart
        elsif MediaType.json?(essence)
          Encoding::Json
        elsif form_type?(ct)
          Encoding::Form
        elsif essence.includes?("xml")
          Encoding::Xml
        else
          raise Refused.new("Content-Type #{ct.inspect} is not form, JSON, multipart or XML")
        end
      {encoding, ct}
    end

    # A Content-Type whose media type is exactly form-urlencoded.
    private def form_type?(ct : String?) : Bool
      MediaType.essence(ct) == Encoding::Form.content_type
    end

    # The request line with `method` in place of its method and, when given, `target` in place
    # of its target (`FlowRequest`'s splices, which keep every other byte of the line).
    private def rewrite_request_line(req : Request, method : String, target : String?) : Nil
      line = FlowRequest.replace_method(req.request_line.to_slice, method)
      line = FlowRequest.replace_request_target(line, target) if line && target
      raise Refused.new("the request line is not METHOD TARGET VERSION — fix it and try again") unless line
      req.request_line = String.new(line)
    end

    # Content-Length after a new body: an existing plain one is rewritten in place (its name
    # spelled as it was), one is added when there was none (`add_empty`: even for an empty
    # body), and a duplicated or non-numeric one — a deliberate framing probe — is left as written
    # and said, as `FlowRequest.resync_content_length` leaves it.
    private def frame_length(req : Request, size : Int32, notes : Array(String), add_empty : Bool = false) : Nil
      at = req.header_indices("content-length")
      if at.empty?
        req.set_header("content-length", "Content-Length", size.to_s) if size > 0 || add_empty
      elsif at.size == 1 && Proxy::Codec::Http1.rewritable_length_header?(req.lines[at.first][0])
        req.set_header("content-length", "Content-Length", size.to_s)
      else
        notes << LENGTH_AS_WRITTEN
      end
    end

    # --- the value tree ---------------------------------------------------------

    # One value of the body being converted: a string, a JSON literal (number, boolean, null —
    # kept as the text it was spelled with, so a 20-digit id keeps its digits), an object (its
    # members in order, a repeated name kept) or an array.
    private class Value
      enum Kind
        Text
        Literal
        Object
        Array
      end

      getter kind : Kind
      getter text : String
      getter members : ::Array({String, Value})
      getter items : ::Array(Value)

      def initialize(@kind : Kind, @text : String = "")
        @members = [] of {String, Value}
        @items = [] of Value
      end

      def self.text(s : String) : Value
        new(Kind::Text, s)
      end

      def self.literal(s : String) : Value
        new(Kind::Literal, s)
      end

      def scalar? : Bool
        kind.text? || kind.literal?
      end
    end

    private def decode(from : Encoding, body : String, ct : String, lit : Literals) : Array({String, Value})
      members =
        case from
        in Encoding::Form      then decode_form(body, lit)
        in Encoding::Json      then decode_json(body, lit)
        in Encoding::Multipart then decode_multipart(body, ct)
        in Encoding::Xml       then decode_xml(body, lit)
        end
      raise Refused.new("the body has no fields to convert") if members.empty?
      members
    end

    private def encode(to : Encoding, members : Array({String, Value}), lit : Literals) : {String, String}
      case to
      in Encoding::Form then {encode_form(members, lit), to.content_type}
      in Encoding::Json then {encode_json(members), to.content_type}
      in Encoding::Multipart
        body, boundary = encode_multipart(members, lit)
        {body, "#{to.content_type}; boundary=#{boundary}"}
      in Encoding::Xml then {encode_xml(members), to.content_type}
      end
    end

    # --- form-urlencoded --------------------------------------------------------

    # Pairs split at `&` and `=`, neither of which ends a field inside an operator token or a
    # LIVE `§…§` marker: a marker is one payload position (`a=§x&y§`), so it is opaque to the
    # splitter and to the %-escape check (`Literals#each_run`), the way the form encoder copies it
    # through. A `§` that is not live is an ordinary byte.
    private def decode_form(body : String, lit : Literals) : Array({String, Value})
      split_outside_literals(body.to_slice, 0x26_u8, lit).compact_map do |pair_bytes|
        next if pair_bytes.empty?
        pair = String.new(pair_bytes)
        parts = split_outside_literals(pair_bytes, 0x3d_u8, lit, limit: 2)
        name = form_decode(parts[0], pair, lit)
        {name, Value.text(parts[1]?.try { |v| form_decode(v, pair, lit) } || "")}
      end
    end

    # `bytes` cut at every `sep` that lies outside an operator token or live marker, into at most
    # `limit` pieces (the last keeps the rest).
    private def split_outside_literals(bytes : Bytes, sep : UInt8, lit : Literals, limit : Int32? = nil) : Array(Bytes)
      pieces = [] of Bytes
      start = 0
      i = 0
      while i < bytes.size
        width = lit.width(bytes, i)
        if width > 0
          i += width
        elsif bytes[i] == sep && (limit.nil? || pieces.size < limit - 1)
          pieces << bytes[start, i - start]
          i += 1
          start = i
        else
          i += 1
        end
      end
      pieces << bytes[start, bytes.size - start]
      pieces
    end

    # `s` percent- and `+`-decoded, with every operator token and `§…§` marker copied through as
    # written (`each_run`). A `%` outside them that does not open two hex digits is refused,
    # naming the pair: decoding it would leave a value that re-encodes to different bytes. So is
    # an escape that DECODES into a token (`%24ENV.X`, `$%45NV.X`, `%C2%A7`): the source said the
    # sigil was data, and written raw into the new body it would expand at send.
    private def form_decode(s : Bytes, pair : String, lit : Literals) : String
      decoded = String.build do |io|
        lit.each_run(s) do |run, literal|
          if literal
            io.write(run)
          else
            run.each_with_index do |b, i|
              next unless b == 0x25_u8
              unless hex?(run[i + 1]?) && hex?(run[i + 2]?)
                raise Refused.new("the form field #{pair.inspect} has a malformed %-escape")
              end
            end
            io << URI.decode_www_form(String.new(run))
          end
        end
      end
      refuse_escaped_token(s, decoded, "the form field #{pair.inspect}", lit)
      decoded
    end

    # Refuse when decoding `source` into `decoded` made or changed something the send would act
    # on — a token that resolves, an escape, a live `§` marker (`Literals#live_texts`): those
    # spans must be exactly the ones the source spelled. A `$` that opens nothing (`price=%245`,
    # `P%24ss` under a grammar where `$ss` names nothing) is data either way and is not counted.
    # A `$$` escape is not written instead, because on a path with no later expansion (a capture
    # sent as evidence) it would go out as two bytes.
    private def refuse_escaped_token(source : Bytes, decoded : String, what : String, lit : Literals) : Nil
      return if lit.live_texts(source) == lit.live_texts(decoded.to_slice)
      raise Refused.new("#{what} spells a token or § marker with an escape, which would read as a live " \
                        "token after the conversion — convert it by hand")
    end

    private def hex?(b : UInt8?) : Bool
      !b.nil? && b.unsafe_chr.hex?
    end

    private def encode_form(members : Array({String, Value}), lit : Literals) : String
      flatten(members).join('&') { |(name, value)| "#{form_encode(name, lit, name: true)}=#{form_encode(value, lit)}" }
    end

    # `s` form-encoded (space as `+`), tokens and live markers copied through. A NAME keeps its
    # `[`/`]`, the bracket spelling the flattening writes (`user[name]`, `ids[]`).
    private def form_encode(s : String, lit : Literals, name : Bool = false) : String
      String.build do |io|
        lit.each_run(s.to_slice) do |run, literal|
          if literal
            io.write(run)
          else
            encoded = URI.encode_www_form(String.new(run))
            io << (name ? encoded.gsub("%5B", "[").gsub("%5D", "]") : encoded)
          end
        end
      end
    end

    # Which spans of request text the send reads as an operator token or a `§…§` marker, and so
    # are copied through as written: a token or escape (`Env.read_token_at`, the reader the send
    # seam itself uses) and, only when `markers` is set, a marker (a doubled `§§` is the escaped
    # literal). A sigil that opens nothing (`Env::Kind::Literal`, the `$` of `$5`) is an ordinary
    # byte. `live_texts` narrows to what the send would ACT on: a bare `$name` that resolves to
    # nothing ships as its own bytes, so it is counted only when it names a value.
    #
    # `tokens` is the token half of the provenance: false on a send that expands nothing (an
    # evidence replay), where a decoded `$name` would go out as its own bytes, so no token span
    # is live there. Liveness is worked out only by `live_texts`, the one caller that needs it,
    # and the binding names are read once per instance (`Env` builds them under a lock).
    private class Literals
      @vars : Hash(String, String)?
      @bindings : Set(String)?
      @prefix : String

      def initialize(@markers : Bool, @tokens : Bool = true)
        @prefix = Settings.env_prefix
      end

      # {width of the span at `i` (0 for none), the token found there (nil for a marker)}.
      private def span(bytes : Bytes, i : Int32) : {Int32, Env::Found?}
        return {marker_width(bytes, i), nil} if @markers && Literals.marker_at?(bytes, i)
        return {0, nil} if @prefix.empty? || !Env.prefix_at?(bytes, @prefix, i)
        found = Env.read_token_at(bytes, i, bytes.size) || return {0, nil}
        found.kind.literal? ? {0, nil} : {found.width, found}
      end

      def width(bytes : Bytes, i : Int32) : Int32
        span(bytes, i)[0]
      end

      # `bytes` as runs, each with whether it is a token or marker span.
      def each_run(bytes : Bytes, & : Bytes, Bool ->) : Nil
        each_span(bytes) { |run, literal, _| yield run, literal }
      end

      # The spans the send would act on, in order: a live marker, and — when tokens expand on
      # this send — an escape or a token that resolves (`live?`).
      def live_texts(bytes : Bytes) : Array(String)
        texts = [] of String
        each_span(bytes) do |run, literal, found|
          next unless literal
          live = found.nil? || (@tokens && (found.kind.escape? || live?(found)))
          texts << String.new(run) if live
        end
        texts
      end

      private def each_span(bytes : Bytes, & : Bytes, Bool, Env::Found? ->) : Nil
        start = 0
        i = 0
        while i < bytes.size
          width, found = span(bytes, i)
          if width > 0
            yield bytes[start, i - start], false, nil if i > start
            yield bytes[i, width], true, found
            i += width
            start = i
          else
            i += 1
          end
        end
        yield bytes[start, bytes.size - start], false, nil if bytes.size > start
      end

      # A namespaced reference always acts (an unset `$ENV.X` is refused at send). A bare one only
      # when its name is a value gori holds: an env var, or a declared or bound session binding.
      private def live?(found : Env::Found) : Bool
        return true if found.ns
        name = found.name
        (@vars ||= Env.effective_vars).has_key?(name) || (@bindings ||= Literals.binding_names).includes?(name)
      end

      # A token the send SEAM resolves (`Transform.seam_token?`): a binding or a generator.
      # `bindings` is `binding_names`, read once by the caller.
      def self.seam_ref?(found : Env::Found, bindings : Set(String)) : Bool
        if ns = found.ns
          return ns.bind? || ns.gen?
        end
        bindings.includes?(found.name)
      end

      # Every declared or bound session binding's name.
      def self.binding_names : Set(String)
        names = Env.declared_bindings.to_set
        Env.binding_values.each_key { |k| names << k }
        names
      end

      private def marker_width(bytes : Bytes, i : Int32) : Int32
        return 4 if Literals.marker_at?(bytes, i + 2)
        j = i + 2
        while j < bytes.size
          if Literals.marker_at?(bytes, j)
            return j + 2 - i unless Literals.marker_at?(bytes, j + 2)
            j += 4
          else
            j += 1
          end
        end
        2 # an unclosed `§` stays as written
      end

      def self.marker_at?(bytes : Bytes, at : Int32) : Bool
        at + 1 < bytes.size && bytes[at] == 0xc2_u8 && bytes[at + 1] == 0xa7_u8
      end
    end

    # The members as flat name/value pairs, nested names in brackets: `user[name]`, an array of
    # scalars as `ids[]`, an array of objects or arrays as `items[0][id]`. An empty object or array
    # has no spelling as a pair and is refused, naming it.
    private def flatten(members : Array({String, Value})) : Array({String, String})
      pairs = [] of {String, String}
      spelled = 0_i64
      members.each do |(name, value)|
        flatten_into(name, value) do |field, text|
          spelled += field.bytesize
          if spelled > MAX_FLAT_NAMES
            raise Refused.new("its field names would take over #{MAX_FLAT_NAMES // (1024 * 1024)} MiB as a form: a long name holds too many values")
          end
          pairs << {field, text}
          nil
        end
      end
      pairs
    end

    private def flatten_into(name : String, value : Value, &add : String, String -> Nil) : Nil
      case value.kind
      in Value::Kind::Text, Value::Kind::Literal
        add.call(name, value.text)
      in Value::Kind::Object
        raise Refused.new("#{name.inspect} is an empty object, which has no spelling as a field") if value.members.empty?
        value.members.each { |(k, v)| flatten_into("#{name}[#{k}]", v, &add) }
      in Value::Kind::Array
        raise Refused.new("#{name.inspect} is an empty array, which has no spelling as a field") if value.items.empty?
        value.items.each_with_index do |item, i|
          flatten_into(item.scalar? ? "#{name}[]" : "#{name}[#{i}]", item, &add)
        end
      end
    end

    # --- JSON -------------------------------------------------------------------

    private def decode_json(body : String, lit : Literals) : Array({String, Value})
      raise Refused.new("the body is not valid JSON") unless RawJson.valid?(body)
      refuse_escaped_json_tokens(body, lit)
      pull = JSON::PullParser.new(body)
      raise Refused.new("the JSON body is not an object at its top level") unless pull.kind.begin_object?
      read_json(pull, 0).members
    rescue ex : JSON::ParseException
      raise Refused.new("the body is not valid JSON (#{ex.message})")
    end

    # `refuse_escaped_token` for every JSON string, key or value, that carries an escape
    # (`"\u0024ENV.X"` decodes to a live `$ENV.X`). One pass over the raw text, which is valid
    # JSON by now, so a `"` outside a string always opens one; a string with no backslash
    # decodes to its own bytes and is skipped.
    private def refuse_escaped_json_tokens(body : String, lit : Literals) : Nil
      bytes = body.to_slice
      i = 0
      while start = bytes.index(0x22_u8, i)
        j = start + 1
        escaped = false
        while j < bytes.size && bytes[j] != 0x22_u8
          if bytes[j] == 0x5c_u8
            escaped = true
            j += 1
          end
          j += 1
        end
        if escaped
          literal = String.new(bytes[start, j + 1 - start])
          decoded = String.from_json(literal) rescue nil
          if decoded
            refuse_escaped_token(bytes[start + 1, j - start - 1], decoded, "the JSON string #{decoded.inspect}", lit)
          end
        end
        i = j + 1
      end
    end

    # The pull parser keeps a number as the digits it arrived as (`RawJson`'s reason), so a
    # literal is its raw text, and an object keeps a repeated key.
    private def read_json(pull : JSON::PullParser, depth : Int32) : Value
      raise Refused.new("the JSON body nests deeper than #{MAX_DEPTH} levels") if depth > MAX_DEPTH
      case pull.kind
      when .begin_object?
        v = Value.new(Value::Kind::Object)
        pull.read_object { |key| v.members << {key, read_json(pull, depth + 1)} }
        v
      when .begin_array?
        v = Value.new(Value::Kind::Array)
        pull.read_array { v.items << read_json(pull, depth + 1) }
        v
      when .string?
        Value.text(pull.read_string)
      else
        Value.literal(pull.read_raw)
      end
    end

    # Compact JSON. A name repeated among siblings (a form's `a=1&a=2`, XML's repeated element)
    # becomes one member holding an array, at the place the name first appeared.
    private def encode_json(members : Array({String, Value})) : String
      String.build { |io| write_json_object(io, members) }
    end

    private def write_json_object(io : IO, members : Array({String, Value})) : Nil
      grouped = {} of String => Array(Value)
      members.each { |(k, v)| (grouped[k] ||= [] of Value) << v }
      io << '{'
      grouped.each_with_index do |(name, values), i|
        io << ',' if i > 0
        refuse_non_utf8(name, "the name #{name.inspect}", "JSON")
        io << name.to_json << ':'
        if values.size == 1
          write_json(io, values.first, name)
        else
          io << '['
          values.each_with_index do |v, j|
            io << ',' if j > 0
            write_json(io, v, name)
          end
          io << ']'
        end
      end
      io << '}'
    end

    private def write_json(io : IO, value : Value, name : String) : Nil
      case value.kind
      in Value::Kind::Text
        refuse_non_utf8(value.text, "the value of #{name.inspect}", "JSON")
        io << value.text.to_json
      in Value::Kind::Literal
        io << value.text
      in Value::Kind::Object
        write_json_object(io, value.members)
      in Value::Kind::Array
        io << '['
        value.items.each_with_index do |item, i|
          io << ',' if i > 0
          write_json(io, item, name)
        end
        io << ']'
      end
    end

    private def refuse_non_utf8(s : String, what : String, target : String) : Nil
      return if s.valid_encoding?
      raise Refused.new("#{what} is not valid UTF-8, which #{target} cannot carry")
    end

    # --- multipart --------------------------------------------------------------

    # Text parts only: a part with `filename=`, one whose value is not UTF-8 text, or one with a
    # header other than its Content-Disposition and a `text/plain` Content-Type is refused, named.
    private def decode_multipart(body : String, ct : String) : Array({String, Value})
      unless MediaType.essence(ct) == "multipart/form-data"
        raise Refused.new("only multipart/form-data converts, not #{MediaType.essence(ct)}")
      end
      boundary = MediaType.boundary(ct) || raise Refused.new("the multipart Content-Type has no boundary")
      raise Refused.new("the multipart boundary is too long") if boundary.bytesize > Multipart::MAX_BOUNDARY
      # A typed body ends its lines in LF; the parser needs the CRLF a sent body will have
      # (`FlowRequest.normalize_multipart_body`, the send path's own rule for such a draft).
      data = body.includes?("\r\n") ? body.to_slice : Env.normalize_crlf(body.to_slice)
      refuse_multipart_framing(data, boundary)
      members = [] of {String, Value}
      count = 0
      begin
        Multipart.each_part(data, boundary) do |headers, content|
          count += 1
          raise Refused.new("the body has more than #{FormData::MAX_PARTS} parts") if count > FormData::MAX_PARTS
          members << multipart_part(headers, String.new(content), count)
        end
      rescue ex : Refused
        raise ex
      rescue ex
        raise Refused.new("the body does not parse as multipart (#{ex.message})")
      end
      members
    end

    # The stdlib parser DISCARDS a preamble (bytes before the first boundary) and an epilogue
    # (bytes after the closing one), so a body carrying either is refused here rather than
    # converted without them; so is one that never closes.
    private def refuse_multipart_framing(data : Bytes, boundary : String) : Nil
      first = AsciiBytes.index(data, "--#{boundary}".to_slice) ||
              raise Refused.new("the multipart body has no part under its boundary")
      unless blank?(data[0, first])
        raise Refused.new("the multipart body has text before its first boundary (a preamble), which the converted body has no place for")
      end
      close = "--#{boundary}--".to_slice
      last = nil.as(Int32?)
      at = first
      while found = AsciiBytes.index(data, close, at)
        last = found
        at = found + 1
      end
      raise Refused.new("the multipart body has no closing boundary") unless last
      unless blank?(data[(last + close.size)..])
        raise Refused.new("the multipart body has text after its closing boundary (an epilogue), which the converted body has no place for")
      end
    end

    private def blank?(bytes : Bytes) : Bool
      bytes.all?(&.unsafe_chr.ascii_whitespace?)
    end

    private def multipart_part(headers : HTTP::Headers, content : String, index : Int32) : {String, Value}
      if (headers.get?("Content-Disposition").try(&.size) || 0) > 1
        raise Refused.new("part #{index} has two Content-Disposition headers — keep the one that names it")
      end
      cd = headers["Content-Disposition"]? || raise Refused.new("part #{index} has no Content-Disposition")
      name = disposition_name(cd, index)
      headers.each do |key, values|
        next if key.compare("Content-Disposition", case_insensitive: true) == 0
        if key.compare("Content-Type", case_insensitive: true) == 0 &&
           values.all? { |v| MediaType.essence(v) == "text/plain" }
          next
        end
        raise Refused.new("part #{name.inspect} carries a #{key} header, which the converted body has no place for")
      end
      raise Refused.new("part #{name.inspect} is not UTF-8 text") unless content.valid_encoding?
      {name, Value.text(content)}
    end

    # The part's name, from a Content-Disposition that is exactly `form-data` plus one plain
    # `name` (a token, or a quoted string with no backslash escape in it). Anything else — a
    # `filename` or `filename*` (a file part), a `name*`, a backslash escape the converted body
    # would spell differently, any other parameter — names something the converted body cannot
    # carry, so the part is refused, named, rather than read for its `name` alone.
    #
    # Read as BYTES and returned unscrubbed, as `FormData` reads it: a browser on a Latin-1 or
    # EUC-KR page sends the field name in the page's charset, and a `Char` walk would turn every
    # such byte into U+FFFD — a different name, sent without a word. Kept byte-exact, the name
    # percent-encodes as it was for a form, and JSON/XML refuse it as not UTF-8.
    private def disposition_name(cd : String, index : Int32) : String
      params = disposition_params(cd.to_slice, index)
      kind = String.new(params.shift? || Bytes.empty).strip
      unless kind.compare("form-data", case_insensitive: true) == 0
        raise Refused.new("part #{index} is #{kind.inspect}, not form-data")
      end
      pairs = params.compact_map do |param|
        eq = param.index('='.ord.to_u8)
        key = String.new(eq ? param[0, eq] : param).strip
        next if key.empty? && eq.nil?
        {key, eq ? trim(param[(eq + 1)..]) : nil}
      end
      refuse_file_part(pairs, index)
      name = nil.as(String?)
      pairs.each do |(key, value)|
        unless key.compare("name", case_insensitive: true) == 0 && value && name.nil?
          raise Refused.new("part #{(name || index).inspect} has a Content-Disposition parameter #{key.inspect}, " \
                            "which the converted body has no place for")
        end
        name = disposition_value(value, index)
      end
      name || raise Refused.new("part #{index} has no name")
    end

    # A file part is refused first, whatever the order of its parameters: its reason is the one
    # that names what it is (a Windows `filename="C:` + backslash + `fakepath…"` is a file, not a
    # malformed name).
    private def refuse_file_part(pairs : Array({String, Bytes?}), index : Int32) : Nil
      file = pairs.find { |(key, _)| key.downcase.starts_with?("filename") } || return
      named = pairs.find { |(key, _)| key.compare("name", case_insensitive: true) == 0 }.try(&.[1])
      raise Refused.new("part #{(named.try { |v| String.new(unquote(v)) } || index).inspect} is a file " \
                        "(#{file[0]}=…) — only text parts convert")
    end

    # `cd` split at every `;` outside a quoted string, over bytes. A backslash inside quotes
    # skips the byte after it (so `\"` does not close the string); whether that is allowed is
    # the caller's question.
    private def disposition_params(cd : Bytes, index : Int32) : Array(Bytes)
      params = [] of Bytes
      quoted = false
      start = 0
      i = 0
      while i < cd.size
        b = cd[i]
        if quoted && b == 0x5c_u8
          i += 2
          next
        elsif b == 0x22_u8
          quoted = !quoted
        elsif b == 0x3b_u8 && !quoted
          params << cd[start, i - start]
          start = i + 1
        end
        i += 1
      end
      raise Refused.new("part #{index} has an unterminated quoted Content-Disposition value") if quoted
      params << cd[start, {cd.size - start, 0}.max]
      params
    end

    # The `name` value, quoted or a token. A backslash in it is an escape the converted body
    # would spell differently, so it is refused for the name alone.
    private def disposition_value(value : Bytes, index : Int32) : String
      if quoted?(value)
        inner = unquote(value)
        raise Refused.new("part #{index}'s name holds a backslash escape — convert it by hand") if inner.includes?(0x5c_u8)
        return String.new(inner)
      end
      raise Refused.new("part #{index} has a malformed name in its Content-Disposition") if value.empty? || value.includes?(0x22_u8)
      String.new(value)
    end

    # The bytes inside `"…"`, or `value` itself when it is not one quoted string.
    private def unquote(value : Bytes) : Bytes
      quoted?(value) ? value[1, value.size - 2] : value
    end

    private def quoted?(value : Bytes) : Bool
      value.size >= 2 && value[0] == 0x22_u8 && value[-1] == 0x22_u8
    end

    private def trim(bytes : Bytes) : Bytes
      from = 0
      to = bytes.size
      while from < to && bytes[from].unsafe_chr.ascii_whitespace?
        from += 1
      end
      while to > from && bytes[to - 1].unsafe_chr.ascii_whitespace?
        to -= 1
      end
      bytes[from, to - from]
    end

    # One `form-data` part per flattened pair, under a boundary that occurs in no name or value.
    private def encode_multipart(members : Array({String, Value}), lit : Literals) : {String, String}
      pairs = flatten(members)
      pairs.each do |(name, _)|
        if name.includes?('"') || name.includes?('\r') || name.includes?('\n')
          raise Refused.new("the name #{name.inspect} has a quote or line break, which a multipart part name cannot carry")
        end
        # A part name is STRUCTURE, inside a quoted string: a token's value, or a marker's payload,
        # could close the quote. Values may hold them; a name may not.
        unless lit.live_texts(name.to_slice).empty?
          raise Refused.new("the name #{name.inspect} holds a token or § marker, which would expand inside the part's quoted name")
        end
      end
      boundary = fresh_boundary(pairs.flat_map { |(n, v)| [n, v] })
      body = String.build do |io|
        pairs.each do |(name, value)|
          io << "--" << boundary << "\r\n"
          io << "Content-Disposition: form-data; name=\"" << name << "\"\r\n\r\n"
          io << value << "\r\n"
        end
        io << "--" << boundary << "--\r\n"
      end
      {body, boundary}
    end

    # --- XML --------------------------------------------------------------------

    # A plain element tree only (`Import::XmlMini`): text-only leaves, nested elements, repeated
    # siblings kept as repeated names. An attribute, a namespace, mixed content, a comment or a
    # processing instruction is refused rather than dropped.
    private def decode_xml(body : String, lit : Literals) : Array({String, Value})
      raise Refused.new("the XML body is not valid UTF-8") unless body.valid_encoding?
      # `XmlMini` skips comments and processing instructions without a trace, so they are found
      # here, in the markup only: inside a CDATA section `<!--` and `<?` are text the leaf keeps.
      markup = outside_cdata(body)
      raise Refused.new("the XML body has a comment, which the converted body has no place for") if markup.includes?("<!--")
      # The one `<?…?>` allowed is the `<?xml …?>` declaration, ahead of every element.
      if pi = markup.index("<?")
        declaration = pi == markup.index('<') && pi == markup.index("<?xml")
        if !declaration || markup.index("<?", pi + 2)
          raise Refused.new("the XML body has a processing instruction, which the converted body has no place for")
        end
      end
      root = begin
        Import::XmlMini.parse(body, Import::XmlMini::Limits.new(max_bytes: MAX_BODY, max_depth: MAX_DEPTH))
      rescue ex : Gori::Error
        raise Refused.new("the body does not parse as XML (#{ex.message})")
      end
      plain_element!(root)
      if root.children.empty?
        raise Refused.new("the XML root <#{root.display_name}> holds text, not elements")
      end
      members = xml_value(root).members
      refuse_escaped_xml_tokens(body, members, lit)
      members
    end

    # `refuse_escaped_token` for the document: an entity (`&#36;ENV.X`, `&#167;`) is the only way
    # its text can decode differently from its bytes, so with no `&` there is nothing to check.
    # Attributes are refused and names cannot hold a sigil, so the source's tokens are exactly the
    # ones in its text, in document order, which is the order the leaves are read back in.
    private def refuse_escaped_xml_tokens(body : String, members : Array({String, Value}), lit : Literals) : Nil
      return unless body.includes?('&')
      leaves = [] of String
      collect_leaves(members, leaves)
      decoded = leaves.flat_map { |text| lit.live_texts(text.to_slice) }
      return if lit.live_texts(body.to_slice) == decoded
      raise Refused.new("the XML body spells a token or § marker with an entity, which would read as a live " \
                        "token after the conversion — convert it by hand")
    end

    # `body` with the contents of every CDATA section cut out (an unterminated one runs to the
    # end; the parser refuses it anyway). By byte offset: a character offset into a body that is
    # not all ASCII is counted from its start again on every call, and 26k sections in 1 MB of
    # Korean text held the UI fiber for minutes.
    private def outside_cdata(body : String) : String
      return body unless body.includes?("<![CDATA[")
      bytes = body.to_slice
      String.build(body.bytesize) do |io|
        pos = 0
        while open = body.byte_index("<![CDATA[", pos)
          io.write(bytes[pos...open])
          close = body.byte_index("]]>", open + 9) || body.bytesize
          pos = {close + 3, body.bytesize}.min
        end
        io.write(bytes[pos..])
      end
    end

    private def collect_leaves(members : Array({String, Value}), acc : Array(String)) : Nil
      members.each do |(_, value)|
        value.kind.object? ? collect_leaves(value.members, acc) : acc << value.text
      end
    end

    private def xml_value(node : Import::XmlMini::Node) : Value
      plain_element!(node)
      return Value.text(node.text) if node.children.empty?
      unless node.text.strip.empty?
        raise Refused.new("<#{node.display_name}> mixes text and elements, which the converted body has no place for")
      end
      v = Value.new(Value::Kind::Object)
      node.children.each { |c| v.members << {c.local, xml_value(c)} }
      v
    end

    private def plain_element!(node : Import::XmlMini::Node) : Nil
      unless node.attrs.empty?
        raise Refused.new("<#{node.display_name}> has attributes, which the converted body has no place for")
      end
      unless node.prefix.empty? && node.uri.empty?
        raise Refused.new("<#{node.display_name}> is in an XML namespace, which the converted body has no place for")
      end
    end

    # An XML 1.0 element name, without the colon a namespace prefix would need.
    XML_NAME = /\A[\p{L}_][\p{L}\p{N}._\-]*\z/

    private def encode_xml(members : Array({String, Value})) : String
      String.build do |io|
        io << %(<?xml version="1.0" encoding="UTF-8"?>) << "<root>"
        members.each { |(name, value)| write_xml(io, name, value) }
        io << "</root>"
      end
    end

    private def write_xml(io : IO, name : String, value : Value) : Nil
      unless name.valid_encoding? && XML_NAME.matches?(name)
        raise Refused.new("#{name.inspect} is not a valid XML element name")
      end
      case value.kind
      in Value::Kind::Text, Value::Kind::Literal
        io << '<' << name << '>' << xml_text(value.text, name) << "</" << name << '>'
      in Value::Kind::Object
        raise Refused.new("#{name.inspect} is an empty object, which has no XML spelling") if value.members.empty?
        io << '<' << name << '>'
        value.members.each { |(k, v)| write_xml(io, k, v) }
        io << "</" << name << '>'
      in Value::Kind::Array
        raise Refused.new("#{name.inspect} is an empty array, which has no XML spelling") if value.items.empty?
        value.items.each do |item|
          if item.kind.array?
            raise Refused.new("#{name.inspect} holds an array inside an array, which has no XML element name")
          end
          write_xml(io, name, item)
        end
      end
    end

    # `s` escaped as element text. A CR is written `&#13;` so a parser's line-end normalization
    # cannot fold it; a character XML 1.0 forbids even escaped is refused, naming the element.
    private def xml_text(s : String, name : String) : String
      refuse_non_utf8(s, "the value of #{name.inspect}", "XML")
      String.build do |io|
        s.each_char do |c|
          case c
          when '&'  then io << "&amp;"
          when '<'  then io << "&lt;"
          when '>'  then io << "&gt;"
          when '\r' then io << "&#13;"
          else
            if (c.ord < 0x20 && !c.in?('\t', '\n')) || c.ord.in?(0xFFFE, 0xFFFF)
              raise Refused.new("the value of #{name.inspect} holds a control character XML cannot carry")
            end
            io << c
          end
        end
      end
    end

    # --- the request text -------------------------------------------------------

    # A request as head lines, each with its own terminator, and the body after the blank line —
    # the Repeater editor's wire form, where a line the operator typed ends in LF and a captured
    # one in CRLF. A line gori writes takes the request line's terminator. An obs-fold
    # continuation (a line opening with SP/HTAB) belongs to the header above it and goes where it
    # goes, so a replaced header cannot leave its folded tail behind.
    private class Request
      getter lines : Array({String, String})
      property body : String

      def initialize(@lines : Array({String, String}), @blank_eol : String?, @body : String)
      end

      def self.parse(text : String) : Request
        bytes = text.to_slice
        lines = [] of {String, String}
        pos = 0
        while pos < bytes.size
          line, eol, pos = read_line(bytes, pos)
          if line.empty? && !eol.empty?
            raise Refused.new("the request starts with a blank line — remove it first") if lines.empty?
            return new(lines, eol, String.new(bytes[pos..]))
          end
          lines << {line, eol}
        end
        raise Refused.new("there is no request line") if lines.empty?
        new(lines, nil, "")
      end

      # {the line at `pos` without its terminator, the terminator (`\r\n`, `\n`, or "" at the end
      # of the text), where the next line starts}.
      private def self.read_line(bytes : Bytes, pos : Int32) : {String, String, Int32}
        nl = bytes.index(0x0A_u8, pos)
        return {String.new(bytes[pos..]), "", bytes.size} unless nl
        raw = bytes[pos, nl - pos]
        if raw.size > 0 && raw[-1] == 0x0D_u8
          {String.new(raw[0, raw.size - 1]), "\r\n", nl + 1}
        else
          {String.new(raw), "\n", nl + 1}
        end
      end

      def request_line : String
        @lines[0][0]
      end

      def request_line=(line : String) : String
        @lines[0] = {line, @lines[0][1]}
        line
      end

      # The terminator a line gori writes takes: the request line's, LF when it has none.
      def eol : String
        e = @lines[0][1]
        e.empty? ? "\n" : e
      end

      # Header line indices naming `lower` (`Http1.header_line_named?`, so an obfuscated spelling
      # is seen too). Line 0 is the request line, never a header.
      def header_indices(lower : String) : Array(Int32)
        (1...@lines.size).select { |i| Proxy::Codec::Http1.header_line_named?(@lines[i][0], lower) }
      end

      def any_header?(lower : String) : Bool
        !header_indices(lower).empty?
      end

      def header_values(lower : String) : Array(String)
        header_indices(lower).map { |i| @lines[i][0].partition(':')[2].strip }
      end

      # Rewrite the first `lower` header's value in place, its name spelled as it was, or append
      # `canonical: value` when there is none.
      def set_header(lower : String, canonical : String, value : String) : Nil
        if i = header_indices(lower).first?
          name = @lines[i][0].partition(':')[0]
          @lines[i] = {"#{name}: #{value}", @lines[i][1]}
          drop_continuations(i + 1)
        else
          close_last_line
          @lines << {"#{canonical}: #{value}", eol}
        end
      end

      def remove_header(lower : String) : Nil
        header_indices(lower).reverse_each do |i|
          drop_continuations(i + 1)
          @lines.delete_at(i)
        end
      end

      def render : String
        close_last_line
        String.build do |io|
          @lines.each { |(line, e)| io << line << e }
          io << (@blank_eol || eol) << @body
        end
      end

      private def drop_continuations(from : Int32) : Nil
        while (l = @lines[from]?) && (l[0].starts_with?(' ') || l[0].starts_with?('\t'))
          @lines.delete_at(from)
        end
      end

      # A head that ended without a terminator gets one before a line is written after it.
      private def close_last_line : Nil
        last = @lines[-1]
        @lines[-1] = {last[0], eol} if last[1].empty?
      end
    end
  end
end
