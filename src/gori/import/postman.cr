require "json"
require "uri"
require "base64"
require "./builder"
require "./vars"

module Gori
  module Import
    # Postman Collection v2.0 / v2.1 (the JSON a collection's "Export" button writes). Like
    # OpenAPI this is a description of requests, not captured traffic, so every entry lands
    # as a response-less template via `Builder.pending_request`.
    #
    # Bounded on purpose, in the same spirit as `Oas.api_key_header_schemes`:
    #   * auth seeds only `bearer`, `basic` and `apikey`-in-header. oauth1/oauth2, awsv4,
    #     ntlm, digest, hawk and edgegrid need a live token exchange or a signing step, so a
    #     fabricated header would be worse than none.
    #   * body modes `raw`, `urlencoded`, `graphql` and `formdata` (text parts) are built.
    #     `file` mode names a path on the exporter's disk — an import never reads it.
    #   * saved `response` examples are ignored. They are Postman's own mock data, not a
    #     response the operator observed, and History would present them as if they were.
    module Postman
      # Folders nest arbitrarily; a flat read of `collection.item` imports almost nothing
      # from a real export. The cap is a runaway guard, not a real limit — no human-authored
      # collection is 32 folders deep.
      MAX_DEPTH = 32

      # What every node of one collection is read with, and what it is read into.
      private record Run, now : Int64, prov : Provenance, budget : Budget, pace : Pace,
        pairs : Array(Builder::FlowPair), missing : Set(String), skips : Skips

      # A node's `auth`, its parameters read once: every request under a folder signs with them.
      private record Auth, type : String, params : Vars::Table

      def self.parse_file(path : String, prov : Provenance = Provenance.none, pace : Pace = Pace.new) : ParseResult
        raw = File.read(path).lchop('\u{FEFF}')
        doc = begin
          pace.collection(raw, "item", %w[item name request variable auth], %w[requests variable auth])
        rescue ex : JSON::ParseException
          raise Gori::Error.new("Postman collection is not valid JSON: #{ex.message}")
        end
        root = doc.as_h? || raise Gori::Error.new("Postman collection is not a JSON object")
        if root["item"]?.nil? && root["requests"]?
          raise Gori::Error.new("this is a Postman v1 collection — re-export it as Collection v2.1 (Export → Collection v2.1)")
        end
        items = root["item"]?.try(&.as_a?)
        raise Gori::Error.new("Postman collection has no `item` array") unless items

        now = Time.utc.to_unix * 1_000_000
        pairs = [] of Builder::FlowPair
        missing = Set(String).new
        skips = Skips.new
        run = Run.new(now, prov, Budget.new(raw.bytesize), pace, pairs, missing, skips)
        walk(items, Vars::Scope.new(Vars.merge!(Vars::Table.new, root["variable"]?)), own_auth(root), 0, run)

        # A collection whose `{{baseUrl}}` lives in a separate ENVIRONMENT file resolves to
        # nothing, and the generic "all N entries were skipped as malformed" would blame the
        # file. Name the variables instead — the collection is fine, it just isn't self-contained.
        if pairs.empty? && !missing.empty?
          raise Gori::Error.new(unresolved_message(skips.count, missing))
        end
        skips.result(pairs)
      end

      # Depth-first over the item tree. Folders (an `item` array) may scope their own
      # `variable`/`auth`, both of which the nearest ancestor loses to.
      private def self.walk(items : Array(JSON::Any), vars : Vars::Scope, auth : Auth?,
                            depth : Int32, run : Run) : Nil
        return if depth > MAX_DEPTH
        items.each do |node|
          run.pace.tick
          h = node.as_h?
          next unless h
          own = Vars.merge!(Vars::Table.new, h["variable"]?)
          scoped = own.empty? ? vars : Vars::Scope.new(own, vars)
          scoped_auth = own_auth(h) || auth
          if kids = h["item"]?.try(&.as_a?)
            walk(kids, scoped, scoped_auth, depth + 1, run)
            next
          end
          req = h["request"]?
          next unless req
          # One bad request (unresolved variable, non-http scheme, host-less URL) skips
          # rather than aborting the collection — the contract every import parser shares.
          begin
            notes = [] of String
            pair = Vars.per_entry(run.budget) { request_to_flow(run.now, req, scoped, scoped_auth, run.missing, run.prov, notes) }
            run.budget.spend(pair)
            run.pairs << pair
            notes.each { |n| run.skips.note("request #{h["name"]?.try(&.as_s?).to_s.inspect}: #{n}") }
          rescue ex : Budget::Exceeded | Pace::Cancelled
            raise ex
          rescue ex
            run.skips.add("request #{h["name"]?.try(&.as_s?).to_s.inspect}", ex)
          end
        end
      end

      # A node's own `auth`, nil when absent OR `null`: Postman reads `"auth": null` as
      # inherit, and a JSON null is a truthy `JSON::Any` that shadowed the ancestor's auth.
      private def self.own_auth(h : Hash(String, JSON::Any)) : Auth?
        node = h["auth"]?
        return nil if node.nil? || node.raw.nil?
        fields = node.as_h?
        type = fields.try(&.["type"]?).to_s
        Auth.new(type, auth_params(fields.try(&.[type]?)))
      end

      private def self.request_to_flow(now : Int64, req : JSON::Any, vars : Vars::Scope,
                                       auth : Auth?, missing : Set(String),
                                       prov : Provenance, notes : Array(String)) : Builder::FlowPair
        # `"request": "https://example.com/x"` is legal shorthand for a bare GET.
        if s = req.as_s?
          return Builder.pending_request(now, resolve_url(s, vars, missing),
            source_surface: prov.surface, source_ref: prov.ref)
        end
        h = req.as_h? || raise Gori::Error.new("request is neither a URL string nor an object")
        method = h["method"]?.to_s.presence || "GET"
        url = url_of(h["url"]?, vars, missing)
        headers = header_list(h["header"]?, vars)
        body, content_type = body_of(h["body"]?, vars, notes)
        # An explicit Content-Type header always wins over the one the body mode implies.
        if content_type && !headers.any? { |(k, _)| k.compare("content-type", case_insensitive: true) == 0 }
          headers << {"Content-Type", content_type}
        end
        signed = auth_headers(own_auth(h) || auth, vars)
        # Postman's auth signers REPLACE a same-named header (removeHeader, ignoring case)
        # rather than add a second one beside the request's own.
        signed.each { |(name, _)| headers.reject! { |(k, _)| k.compare(name, case_insensitive: true) == 0 } }
        headers.concat(signed)
        Builder.pending_request(now, url, method, headers, body,
          source_surface: prov.surface, source_ref: prov.ref)
      end

      # --- URL -----------------------------------------------------------------

      private def self.url_of(node : JSON::Any?, vars : Vars::Scope, missing : Set(String)) : String
        raise Gori::Error.new("request has no url") unless node
        if s = node.as_s?
          return resolve_url(s, vars, missing)
        end
        h = node.as_h? || raise Gori::Error.new("url is neither a string nor an object")
        # `raw` is the canonical form Postman exports; the component fields are a parallel
        # projection of it. Only compose when `raw` is absent (hand-assembled collections).
        raw = h["raw"]?.try(&.as_s?).presence || compose(h)
        fill_path_params(resolve_url(raw, vars, missing), h["variable"]?, vars)
      end

      private def self.resolve_url(raw : String, vars : Vars::Scope, missing : Set(String)) : String
        # `https://{{baseUrl}}/x` would otherwise be STORED with a literal host of
        # `{{baseUrl}}` — a flow that can never be sent, indistinguishable in History from a
        # real one. `Builder::HOST_VALID` now refuses that host as well, but this branch is
        # what records WHICH variables were missing, so keep skipping here. Record and skip.
        # (Only the host: a leftover in the path or query is kept verbatim — `Vars.checked_url`.)
        Vars.checked_url(Vars.expand(raw.strip, vars), missing)
      end

      # `url` as an object: {protocol, host: [...], port, path: [...], query: [{key,value}]}.
      # Only reached when `raw` is absent — Postman writes `raw` for everything it exports,
      # but a hand-assembled or API-generated collection may omit it.
      private def self.compose(h : Hash(String, JSON::Any)) : String
        proto = h["protocol"]?.to_s.presence || "https"
        host = join_parts(h["host"]?, '.')
        return "" if host.empty?
        port = h["port"]?.to_s.presence
        path = join_parts(h["path"]?, '/')
        query = (h["query"]?.try(&.as_a?) || [] of JSON::Any).compact_map do |q|
          qh = q.as_h?
          next unless qh
          next if qh["disabled"]?.try(&.as_bool?) == true
          key = qh["key"]?.to_s
          next if key.empty?
          "#{key}=#{Vars.value_to_s(qh["value"]?)}"
        end.join('&')
        url = String.build do |b|
          b << proto << "://" << host
          b << ':' << port if port
          b << '/' << path unless path.empty?
        end
        Builder.append_query(url, query)
      end

      # `host`/`path` are arrays of segments ("api", "example", "com"), but both are
      # sometimes a plain string in hand-written collections.
      private def self.join_parts(node : JSON::Any?, sep : Char) : String
        return "" unless node
        if s = node.as_s?
          return s.strip(sep)
        end
        arr = node.as_a?
        return "" unless arr
        arr.map(&.to_s).reject(&.empty?).join(sep)
      end

      # `/users/:id` + `url.variable: [{key: "id", value: "1"}]` -> `/users/1`, mirroring
      # `Oas.fill_path_params`. `:name` only matches a word after a colon, so neither
      # the URL authority, query, or fragment is changed; an undeclared `:token` also passes through.
      PATH_PARAM  = /:([A-Za-z_][A-Za-z0-9_-]*)/
      SCHEME_NAME = /\A[a-z][a-z0-9+.-]*\z/i

      private def self.fill_path_params(url : String, node : JSON::Any?, vars : Vars::Table | Vars::Scope) : String
        table = Vars.merge!(Vars::Table.new, node)
        return url if table.empty?

        bounds = path_bounds(url)
        return url unless bounds

        # BYTE offsets, each at an ASCII `/`, `?` or `#`, so every slice lands on a
        # character boundary — a character slice would shift after a non-ASCII segment.
        start, path_end = bounds
        path = url.byte_slice(start, path_end - start)
        replaced = path.gsub(PATH_PARAM) do |full, m|
          next full unless value = table[m[1]]?
          Vars.charge(value.bytesize, full.bytesize)
          Vars.expand(value, vars)
        end
        "#{url.byte_slice(0, start)}#{replaced}#{url.byte_slice(path_end)}"
      end

      private def self.path_bounds(url : String) : {Int32, Int32}?
        bytes = url.to_slice
        i = authority_end(url)
        while i < bytes.size
          case bytes[i]
          when 0x2f_u8 # '/'
            path_end = i
            while path_end < bytes.size && bytes[path_end] != 0x3f_u8 && bytes[path_end] != 0x23_u8
              path_end += 1
            end
            return {i, path_end}
          when 0x3f_u8, 0x23_u8 # '?' or '#', before any path
            return nil
          end
          i += 1
        end
        nil
      end

      private def self.authority_end(url : String) : Int32
        if scheme_sep = url.byte_index("://")
          return scheme_sep + 3 if url.byte_slice(0, scheme_sep).matches?(SCHEME_NAME)
        end
        url.starts_with?("//") ? 2 : 0
      end

      # --- headers / body / auth ------------------------------------------------

      private def self.header_list(node : JSON::Any?, vars : Vars::Scope) : Builder::Headers
        list = Builder::Headers.new
        return list unless node
        # v2.0 permits one raw "Name: value\n…" blob instead of the array.
        if blob = node.as_s?
          blob.each_line do |line|
            name, sep, value = line.partition(':')
            next if sep.empty? || name.strip.empty?
            list << {Vars.expand(name.strip, vars), Vars.expand(value.strip, vars)}
          end
          return list
        end
        arr = node.as_a?
        return list unless arr
        arr.each do |item|
          h = item.as_h?
          next unless h
          next if h["disabled"]?.try(&.as_bool?) == true
          key = h["key"]?.to_s
          next if key.empty?
          list << {Vars.expand(key, vars), Vars.expand(Vars.value_to_s(h["value"]?), vars)}
        end
        list
      end

      private def self.body_of(node : JSON::Any?, vars : Vars::Scope, notes : Array(String)) : {Bytes?, String?}
        h = node.try(&.as_h?)
        return {nil, nil} unless h
        return {nil, nil} if h["disabled"]?.try(&.as_bool?) == true
        case h["mode"]?.to_s
        when "raw"
          text = Vars.expand(Vars.value_to_s(h["raw"]?), vars)
          text.empty? ? {nil, nil} : {text.to_slice, raw_content_type(h)}
        when "urlencoded"
          pairs = kv_pairs(h["urlencoded"]?, vars)
          return {nil, nil} if pairs.empty?
          {URI::Params.build { |f| pairs.each { |(k, v)| f.add(k, v) } }.to_slice, "application/x-www-form-urlencoded"}
        when "formdata"
          Vars.form_data(h["formdata"]?, notes) { |rows| kv_pairs(rows, vars) }
        when "graphql"
          graphql(h["graphql"]?, vars)
        else
          {nil, nil} # "file" (a path on the exporter's disk) and anything unrecognised
        end
      end

      # `options.raw.language` is Postman's editor hint; it is the only Content-Type signal a
      # raw body carries when the request declares no explicit header.
      private def self.raw_content_type(h : Hash(String, JSON::Any)) : String?
        # Every hop guards with as_h? — JSON::Any#[]? RAISES on a non-Hash, and an options
        # block shaped as an array/scalar would otherwise skip an otherwise-valid request.
        opts = h["options"]?.try(&.as_h?).try(&.["raw"]?).try(&.as_h?)
        lang = opts.try(&.["language"]?).to_s
        case lang
        when "json"       then "application/json"
        when "xml"        then "application/xml"
        when "html"       then "text/html"
        when "javascript" then "application/javascript"
        when "text"       then "text/plain"
        end
      end

      private def self.kv_pairs(node : JSON::Any?, vars : Vars::Scope) : Array({String, String})
        arr = node.try(&.as_a?)
        return [] of {String, String} unless arr
        arr.compact_map do |item|
          h = item.as_h?
          next unless h
          next if h["disabled"]?.try(&.as_bool?) == true
          key = h["key"]?.to_s
          next if key.empty?
          {Vars.expand(key, vars), Vars.expand(Vars.value_to_s(h["value"]?), vars)}
        end
      end

      private def self.graphql(node : JSON::Any?, vars : Vars::Scope) : {Bytes?, String?}
        h = node.try(&.as_h?)
        return {nil, nil} unless h
        query = Vars.expand(Vars.value_to_s(h["query"]?), vars)
        return {nil, nil} if query.empty?
        variables = Vars.expand(Vars.value_to_s(h["variables"]?), vars).strip
        body = String.build do |b|
          b << %({"query":) << query.to_json
          unless variables.empty?
            # Postman stores `variables` as a STRING of JSON. Embed it as an object when it
            # parses, else as a string, so the body is always valid JSON either way.
            valid = begin
              JSON.parse(variables)
              true
            rescue JSON::ParseException
              false
            end
            b << %(,"variables":) << (valid ? variables : variables.to_json)
          end
          b << '}'
        end
        {body.to_slice, "application/json"}
      end

      # The parameters `auth_headers` reads, whatever else the list holds.
      AUTH_PARAMS = {"token", "username", "password", "in", "key", "value"}

      # v2.1 stores auth params as `[{key, value, type}]`; v2.0 as a plain object.
      private def self.auth_params(node : JSON::Any?) : Vars::Table
        table = Vars::Table.new
        return table unless node
        if node.as_a?
          Vars.merge!(table, node)
        elsif h = node.as_h?
          h.each { |k, v| table[k] = Vars.value_to_s(v) }
        end
        table.select(AUTH_PARAMS) # a new table: `select!` keeps room for every field it dropped
      end

      private def self.auth_headers(auth : Auth?, vars : Vars::Scope) : Builder::Headers
        list = Builder::Headers.new
        return list unless auth
        p = auth.params.transform_values { |v| Vars.expand(v, vars) }
        case auth.type
        when "bearer"
          # An empty token signs nothing in Postman, rather than sending `Bearer `.
          token = p["token"]?.presence
          list << {"Authorization", "Bearer #{token}"} if token
        when "basic"
          list << {"Authorization", "Basic #{Base64.strict_encode("#{p["username"]? || ""}:#{p["password"]? || ""}")}"}
        when "apikey"
          # apikey-in-query would have to be spliced into the URL, which is built and
          # validated before auth is resolved; header is the common case and the only one seeded.
          if (p["in"]? || "header") == "header"
            list << {p["key"]?.presence || "X-API-Key", p["value"]? || ""}
          end
        end
        list
      end

      private def self.unresolved_message(skipped : Int32, missing : Set(String)) : String
        shown = missing.to_a.sort!
        names = shown.first(8).map { |n| "{{#{n}}}" }.join(", ")
        names += ", …" if shown.size > 8
        "no flows imported: #{skipped} #{skipped == 1 ? "entry references" : "entries reference"} " \
        "variables not defined in the collection (#{names}) — define them in the collection's " \
        "\"variable\" list, or re-export with the environment merged in"
      end
    end
  end
end
