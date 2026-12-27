require "json"
require "./json_skip"
require "./form_data"
require "./entity"
require "./media_type"
require "./miner/types"
require "./miner/inject"
require "./proxy/codec/http1"
require "./proxy/h2/head_codec"

module Gori
  # Every named INPUT a captured request carries — query, urlencoded form, multipart, JSON,
  # header and cookie — as a flat (location, name, value) stream. The read behind the
  # parameter inventory (`ParamInventory`, #1231), and deliberately a READ: nothing here is
  # ever spliced back onto the wire.
  #
  # Not a lift of `Probe::Active::InsertionPoints.enumerate` or `Miner::Inject.existing_names`,
  # although both walk the same surfaces. Each is shaped by the injector it serves, and
  # widening either would break the invariant it exists for: InsertionPoints yields only
  # TOP-LEVEL JSON strings (the members `build` can splice) with `index`/`raw_*` addressing
  # that the per-rule `dedup_key` equivalence pins, and `existing_names`' JSON set is on purpose
  # the same capped BFS `Miner::Inject.json_slots` writes into. An inventory needs the opposite of
  # both — every leaf at every depth, with its value — so it has its own walk, built on the
  # same primitives rather than a re-derivation of them:
  #
  #   * query / form / multipart → `FormData.from_flow`, the PARAMS pane's projection (it
  #     already reads the ENTITY, so a chunked or gzip'd form is not listed as garbage);
  #   * JSON → one pull-parser walk over `Entity.bytes`, gated by `MediaType.json?`, reading
  #     numbers as their TEXT (never converted, so a value past Int64 cannot raise);
  #   * headers / cookies → `Miner::Inject.each_ascii_line`, the byte-safe head walk.
  #
  # Values are DECODED and UNSCRUBBED — captured bytes may be invalid UTF-8, and a surface
  # scrubs at the point it prints (P7: the octets stay canonical here).
  module Params
    extend self

    # One named input. `note` is set where the value is not text worth sampling — a multipart
    # file or binary part — and then `value` is empty. `literal` marks a JSON number, bool or
    # null: its text (`true`, `3600`) is the SPELLING of a value, not text the client chose,
    # and it occurs in almost any JSON response — so neither kind is searched for reflection.
    record Param, loc : Miner::Location, name : String, value : String, note : String? = nil,
      literal : Bool = false do
      def reflectable? : Bool
        note.nil? && !literal
      end
    end

    # JSON walk bounds: a pathological body (a million-element array, a 10k-deep nest) must
    # cost a bounded amount per flow, since the inventory reads thousands of flows.
    # A leaf keeps its own copy of the path, so the path's length is bounded too: a 500 KB key
    # over a 2000-element array was 2000 copies of it, a gigabyte from one flow.
    JSON_MAX_DEPTH  =   32
    JSON_MAX_LEAVES = 2000
    JSON_MAX_PATH   = 4096

    # Most a compressed JSON body is inflated to. The inventory reads thousands of flows on
    # the proxy's own scheduler, and the decoder's default ceiling (a 32 MiB bomb guard) is
    # sized for ONE body an operator opened, not for a sweep.
    DECODE_MAX = 1024 * 1024

    # `FormData`'s label for a multipart part with no `name=` — right for the PARAMS pane,
    # which shows the part, and wrong here: it is not a name a request carried, and as a
    # wordlist entry or a Miner seed it would be a guess nobody made.
    UNNAMED_PART = "(unnamed)"

    # Request headers every browser (or HTTP client) sends on its own, which say nothing about
    # the APPLICATION's inputs. Excluded from the header location unless the caller asks for
    # all of them; a header an app actually reads (`X-Api-Key`, `X-Tenant`, `X-Forwarded-For`)
    # is not on this list. Prefix families (`sec-*`, `accept-*`, `if-*`) are matched in
    # `standard_header?`, and hop-by-hop/framing names come from Miner's list, not a copy.
    STANDARD_HEADERS = Set{
      "host", "user-agent", "accept", "content-type", "content-length", "content-encoding", "cache-control",
      "pragma", "origin", "referer", "upgrade-insecure-requests", "dnt", "priority", "range",
      "x-requested-with", "cookie",
    }
    STANDARD_HEADER_PREFIXES = {"sec-", "accept-", "if-", "proxy-", "access-control-request-"}

    def standard_header?(name : String) : Bool
      n = name.downcase
      STANDARD_HEADERS.includes?(n) || Miner::Inject::FORBIDDEN_HEADERS.includes?(n) ||
        n.starts_with?(':') || STANDARD_HEADER_PREFIXES.any? { |p| n.starts_with?(p) }
    end

    def internal_header?(name : String) : Bool
      n = name.downcase
      n == Proxy::H2::HeadCodec::PROTOCOL_MARKER.downcase ||
        n == Proxy::H2::HeadCodec::PUSHED_MARKER.downcase ||
        n == Proxy::H2::HeadCodec::TRAILER_MARKER.downcase
    end

    # Yield each input of one request, in a stable order: query, body (form, multipart or
    # JSON), headers, cookies. `head` is the stored request head (request line included),
    # `body` the stored wire body. A malformed request line still has its body and head read
    # — the query is the only part that needs the line, so it is the only part that is lost.
    def each(head : Bytes, body : Bytes?, all_headers : Bool = false, & : Param ->) : Nil
      _, target, malformed = Proxy::Codec::Http1.parse_request_line(head)
      form_target = malformed ? "" : target
      ctype = MediaType.of(head)
      json = MediaType.json?(ctype)
      # A JSON body is never a form, so FormData gets the query alone and the body is decoded
      # once, below, rather than once there and again here.
      if fields = FormData.from_flow(form_target, head, json ? nil : body, max_body: DECODE_MAX)
        multipart = MediaType.multipart?(ctype)
        fields.each do |f|
          next if f.name.empty?
          next if multipart && f.name == UNNAMED_PART
          loc = if f.source == :query
                  Miner::Location::Query
                elsif multipart
                  Miner::Location::Multipart
                else
                  Miner::Location::Form
                end
          yield Param.new(loc, f.name, f.value, f.note)
        end
      end

      if json && (entity = Entity.bytes(head, body, DECODE_MAX)) && !entity.empty?
        each_json_leaf(entity) do |path, value, literal|
          yield Param.new(Miner::Location::Json, path, value, literal: literal)
        end
      end

      each_head(head, all_headers) { |p| yield p }
    end

    # A response names a field in at most this many bytes; past it the key is data.
    RESPONSE_NAME_MAX = 64

    # The field names of one stored JSON response, first-seen order: what an endpoint RETURNS and
    # its requests may never send (`role`, `is_admin`). An array of scalars gives its own name.
    # The origin chose these strings, so only a field-shaped one is kept: an object keyed by id
    # (`{"8f14e45f…":{}}`, `{"42":{}}`) would otherwise fill a list with ids. A body that is not
    # JSON, or was cut short, yields nothing.
    def response_names(head : Bytes?, body : Bytes?) : Array(String)
      return [] of String unless head && MediaType.json?(MediaType.of(head))
      return [] of String unless entity = Entity.bytes(head, body, DECODE_MAX)
      json_names(entity)
    end

    # The same of a body that was decoded.
    def json_names(entity : Bytes) : Array(String)
      names = [] of String
      seen = Set(String).new
      each_json_leaf(entity) do |path, _value, _literal|
        next unless (name = json_segments(path).compact.last?) && field_name?(name)
        names << name if seen.add?(name)
      end
      names
    end

    # Whether an origin's string is shaped like a field's name, and not like data.
    def field_name?(name : String) : Bool
      return false if name.empty? || name.bytesize > RESPONSE_NAME_MAX
      first = name.byte_at(0).unsafe_chr
      return false unless first.ascii_letter? || first == '_'
      return false unless name.each_byte.all? { |b| (c = b.unsafe_chr).ascii_alphanumeric? || c.in?('_', '-', '.') }
      # A hash or a UUID that happens to start with a letter.
      !(name.bytesize >= 16 && name.each_char.all? { |c| c.hex? || c == '-' })
    end

    # The member name as it appears inside a path: bare when it is a plain identifier-ish
    # key, else the bracket-quoted form `JsonPath.parse` reads back (`["a.b"]`).
    def json_key(key : String) : String
      return %([#{key.to_json}]) if key.empty? || key.each_char.any? { |c| c == '.' || c == '[' || c == ']' || c == '"' }
      key
    end

    # The LEAF member name of a JSON path — `user.email` → `email`, `items[].id` → `id`,
    # `["a.b"]` → `a.b` — which is what Miner's Json location injects (a key into an object
    # node, not a path). nil when the path ends in an array (`tags[]`), which has no name.
    def json_leaf(path : String) : String?
      # Through `json_segments`, not a backwards search for `["`: that also matches INSIDE a
      # quoted key (`["x["]`), and the name dropped out of wordlists and Miner seeds.
      json_segments(path).last?
    end

    # Every step of a JSON path as `each_json_leaf` spells it, root first: a member's name, or
    # nil for an array element — `user.tags[].name` → `user`, `tags`, nil, `name`. The inverse
    # of the walk's naming (a bare key never holds `.`, `[`, `]` or `"`; any other key is
    # `["…"]`, JSON-quoted), so it needs no general JSONPath reader. `[]` for a path it did not
    # produce.
    def json_segments(path : String) : Array(String?)
      out = [] of String?
      b = path.to_slice # every delimiter is ASCII; bytes keep this linear on any key
      i = 0
      while i < b.size
        case b[i]
        when '.'.ord
          i += 1
        when '['.ord
          if b[i + 1]? == ']'.ord
            out << nil
            i += 2
          else
            key, i = quoted_segment(b, i) || return [] of String?
            out << key
          end
        else
          stop = i
          while stop < b.size && b[stop] != '.'.ord && b[stop] != '['.ord
            stop += 1
          end
          out << String.new(b[i...stop])
          i = stop
        end
      end
      out
    end

    # The `["…"]` step opening at `b[i]`: its key and the offset past its `]`, or nil when
    # the bytes there are not one.
    private def quoted_segment(b : Bytes, i : Int32) : {String, Int32}?
      return unless b[i + 1]? == '"'.ord
      close = i + 2 # the closing quote: the first `"` not escaped by a `\`
      while close < b.size && b[close] != '"'.ord
        close += b[close] == '\\'.ord ? 2 : 1
      end
      return unless b[close + 1]? == ']'.ord
      {String.from_json(String.new(b[(i + 1)..close])), close + 2}
    rescue JSON::ParseException
      nil
    end

    # The leaf member of a bracket-nested name: `user[password]` → `password`, `user[password][]` → `password`,
    # `a[b][c]` → `c`, `tags[]` → `tags`, `name` → `name`.
    def bracket_leaf(name : String) : String
      s = name
      while s.ends_with?("[]")
        s = s[0...-2]
      end
      if s.ends_with?(']') && (open = s.rindex('['))
        inside = s[(open + 1)...-1]
        return inside unless inside.empty?
      end
      s
    end

    # Yield {path, scalar text, literal?} for every scalar leaf of a JSON document: strings decoded,
    # numbers/bools/null as their literal text. Arrays collapse their index to `[]`, so every
    # element of `items` contributes to one `items[].id` — an inventory counts names, not
    # positions. A body that is not exactly one JSON value yields nothing.
    #
    # ONE lex of the body: the walk is the validity check. Leaves are collected first and
    # yielded only once the whole document has parsed (trailing data included), so an invalid
    # body yields nothing rather than the names before its first error. (The pull parser reads
    # a number as its text, so a value past Int64 is not an error here.)
    def each_json_leaf(bytes : Bytes, & : String, String, Bool ->) : Nil
      return if bytes.empty?
      acc = [] of {String, String, Bool}
      begin
        pull = JSON::PullParser.new(RawJson.tolerant(String.new(bytes)))
        walk_json(pull, "", 0, acc) # the parser raises on anything trailing the root value
      rescue ex : JSON::ParseException
        return unless ex.message.try(&.includes?("Nesting"))
      end
      acc.each { |(path, value, literal)| yield path, value, literal }
    end

    # Recursive descent collecting into `acc` (a yielding method cannot recurse into itself),
    # bounded by JSON_MAX_DEPTH, JSON_MAX_LEAVES and JSON_MAX_PATH — past any, the rest is skipped.
    private def walk_json(pull : JSON::PullParser, path : String, depth : Int32,
                          acc : Array({String, String, Bool})) : Nil
      return pull.skip if path.bytesize > JSON_MAX_PATH
      case pull.kind
      when .begin_object?
        return pull.skip if depth >= JSON_MAX_DEPTH
        pull.read_begin_object
        until pull.kind.end_object?
          child = member_path(path, json_key(pull.read_object_key))
          acc.size >= JSON_MAX_LEAVES ? pull.skip : walk_json(pull, child, depth + 1, acc)
        end
        pull.read_end_object
      when .begin_array?
        return pull.skip if depth >= JSON_MAX_DEPTH
        pull.read_begin_array
        child = "#{path}[]" # one string every element shares
        until pull.kind.end_array?
          acc.size >= JSON_MAX_LEAVES ? pull.skip : walk_json(pull, child, depth + 1, acc)
        end
        pull.read_end_array
      else
        literal = !pull.kind.string?
        value = scalar_text(pull)
        acc << {path, value, literal} unless path.empty? # a bare scalar document has no name to report
      end
    end

    private def member_path(path : String, key : String) : String
      return key if path.empty?
      key.starts_with?('[') ? "#{path}#{key}" : "#{path}.#{key}"
    end

    private def scalar_text(pull : JSON::PullParser) : String
      case pull.kind
      when .string?
        pull.read_string
      when .int?, .float?
        text = pull.raw_value # the literal, never converted
        pull.skip
        text
      when .bool?
        pull.read_bool.to_s
      else
        pull.read_null
        "null"
      end
    end

    # Header and cookie inputs off the head. Header names are DOWN-CASED (field names are
    # case-insensitive, so `X-Api-Key` and `x-api-key` are one input); cookie names are kept
    # verbatim, since that namespace is case-sensitive. An obs-fold continuation line (leading
    # SP/HTAB) belongs to the header above it and is skipped rather than read as a header
    # whose NAME is value bytes.
    #
    # The request line is cut off by BYTE (its first LF) before the walk. Lines are walked
    # by byte so an invalid-UTF-8 byte in a cookie does not drop valid pairs on the same line.
    private def each_head(head : Bytes, all_headers : Bool, & : Param ->) : Nil
      nl = head.index(0x0a_u8) || return
      bytes = head[(nl + 1)..]
      start = 0
      i = 0
      while i <= bytes.size
        if i == bytes.size || bytes[i] == 0x0a_u8
          stop = i
          stop -= 1 if stop > start && bytes[stop - 1] == 0x0d_u8
          line_bytes = bytes[start, stop - start]
          start = i + 1
          break if line_bytes.empty?
          parse_header_line(line_bytes, all_headers) { |p| yield p }
        end
        i += 1
      end
    end

    private def parse_header_line(line_bytes : Bytes, all_headers : Bool, & : Param ->) : Nil
      return if line_bytes[0]? == 0x20_u8 || line_bytes[0]? == 0x09_u8
      colon = line_bytes.index(0x3a_u8)
      return unless colon && colon > 0
      name = String.new(line_bytes[0, colon]).strip.downcase
      return unless name.valid_encoding?
      val_bytes = line_bytes[(colon + 1)..]
      if name == "cookie"
        each_cookie_pair(val_bytes) do |cname, cval|
          yield Param.new(Miner::Location::Cookies, cname, cval)
        end
      elsif !internal_header?(name) && (all_headers || !standard_header?(name))
        val = String.new(val_bytes).strip
        yield Param.new(Miner::Location::Headers, name, val) if val.valid_encoding?
      end
    end

    private def each_cookie_pair(bytes : Bytes, & : String, String ->) : Nil
      start = 0
      i = 0
      while i <= bytes.size
        if i == bytes.size || bytes[i] == 0x3b_u8 # ';'
          crumb = bytes[start, i - start]
          start = i + 1
          if eq = crumb.index(0x3d_u8) # '='
            cname = String.new(crumb[0, eq]).strip
            cval = String.new(crumb[(eq + 1)..]).strip
            if cname.valid_encoding? && cval.valid_encoding? && !cname.empty?
              yield cname, cval
            end
          end
        end
        i += 1
      end
    end
  end
end
