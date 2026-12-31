require "json"
require "uri"
require "../../ascii_bytes"
require "../../store"
require "../../media_type"
require "../../params"
require "../../multipart"
require "../../entity"
require "../../utf8"
require "../../form_data"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"
require "./cache_control"
require "./cookie_date"
require "./js_scan"
require "./text_sieve"

module Gori
  module Probe
    module Passive
      # Everything a passive rule needs about one captured flow, parsed/decoded ONCE and
      # shared across rules (the request/response heads, the URL, and a lazily-decoded body
      # text). Passing this to every rule keeps each rule self-contained and avoids re-parsing.
      # Optional `ws_messages` feeds the WebSocket payload rule (empty for plain HTTP).
      class Context
        BODY_CAP = 64 * 1024 # per-side ceiling on body text fed to the string scans
        # A larger ceiling used ONLY by the client-side rules: DOM sinks in real minified SPA
        # bundles routinely sit past the 64 KiB body_text prefix, so those rules decode more.
        CLIENT_BODY_CAP = 256 * 1024
        # Structured JSON evidence gets the same bounded ceiling, but only when a rule asks for
        # it after the ordinary prefix was inconclusive. This keeps the common body scan at
        # BODY_CAP while allowing an OpenAPI `paths` object to sit after a large `components` block.
        STRUCTURED_BODY_CAP = 256 * 1024
        # What a script is decoded to, for `long_script`, and how much of that `long_script_text` hands
        # to a scan.
        SCRIPT_BODY_CAP = 8 * 1024 * 1024
        LONG_SCRIPT_CAP = 2 * 1024 * 1024

        getter detail : Store::FlowDetail
        getter ws_messages : Array(Store::WsMessage)
        # The planted-token ledger read (`Probe::Planted::Lookup`), nil for a caller with no
        # store. Spelled out rather than aliased so this file does not pull in the active types.
        getter planted : Proc(Array(String), Array(Store::PlantedToken))?

        @req : Proxy::Codec::RawRequest?
        @resp : Proxy::Codec::RawResponse?
        @resp_done = false
        @url : String?
        @decoded_body : Bytes?
        @whole_body : Bytes?
        @decoded_body_done = false
        @body_text : String?
        @body_text_done = false
        @body_text_cut = false
        @operator_body_text : String?
        @operator_body_text_done = false
        @operator_whole_text : String?
        @operator_whole_text_done = false
        @client_body_text : String?
        @client_body_text_done = false
        @long_script_text : String?
        @long_script_text_done = false
        @structured_body_text : String?
        @structured_body_text_done = false
        @client_scripts : Array(String)?
        @client_scripts_nocomment : Array(String)?
        @client_code : Array(String)?
        @client_source_index : Array(JsScan::SourceIndex)?
        @client_taint_index : Array(JsScan::SourceIndex)?
        @subresource_tags : Array({Int32, String})?
        @ct_low : String?
        @ct_low_done = false
        @cache_control : Array(String)?
        @oauth_token_grant : String?
        @oauth_token_grant_done = false
        @sieve : TextSieve::Sieve?
        @html : Bool?
        @js : Bool?
        @binary_media : Bool?
        @websocket : Bool?

        def initialize(@detail : Store::FlowDetail, @ws_messages = [] of Store::WsMessage,
                       @planted : Proc(Array(String), Array(Store::PlantedToken))? = nil)
        end

        # Request head parsed lazily + memoized. The HTTP analyze() path reaches this on its
        # first rule (Tech), so total work is unchanged there; but the WS-rescan path
        # (analyze_ws → only WsPayloads, which never reads req/response) then no longer parses
        # the handshake heads on every frame batch of a chatty 101 socket. parse_request_head
        # is pure and total (never raises), so lazy is behavior-identical.
        def req : Proxy::Codec::RawRequest
          @req ||= Proxy::Codec::Http1.parse_request_head(@detail.request_head)
        end

        # Does a head hold the `eyJ` that opens a JWT? Two rules read every cookie and token header
        # for one, and on a flow without any that was half of what its passive scan cost.
        getter? jwt_in_head : Bool { in_head?("eyJ") }

        def in_head?(text : String) : Bool
          !AsciiBytes.index(@detail.request_head, text.to_slice).nil? ||
            @detail.response_head.try { |head| AsciiBytes.index(head, text.to_slice) } != nil
        end

        # Source URL, built lazily (a WS frame batch that emits no detection never touches it).
        def url : String
          @url ||= @detail.row.url
        end

        def row : Store::FlowRow
          @detail.row
        end

        def host : String
          row.host
        end

        # Source flow id for Detection.flow_id. Synthetic Repeater details use id 0 when there
        # is no parent History flow — treat that as nil so we never link to a non-existent row.
        def fid : Int64?
          id = row.id
          id > 0 ? id : nil
        end

        # This flow with the request as the application sent it, nil when the request is not the
        # application's own. For the rules whose evidence is what the application sends (`sql_in_param`):
        # an internal address or a role that the tester typed says nothing about it. Left out are the sends
        # of gori's own tools, a request edited at Intercept, an address typed into the browser and the
        # command-line tools that say who they are. What a Match&Replace rule changed is read as it was
        # before, since a header added to every request must not silence these rules. A tool behind the proxy
        # that gives itself out for a browser cannot be told from one.
        def app : Context?
          return @app if @app_done
          @app_done = true
          return if row.source.try(&.sent_by_gori?) || row.intercept_edited_request?
          client = self
          if @detail.client_request
            client = Context.new(@detail.with_client_request, @ws_messages, @planted)
            # Only the stored head of a socket over HTTP/2 says that it is one.
            client.websocket = websocket?
          end
          @app = client if client.application?
        end

        @app : Context?
        @app_done = false

        protected setter websocket

        # What the head says of who sent it. A row with no source, from an older gori, is judged by this alone.
        protected def application? : Bool
          return false if typed?
          req.headers.get?("User-Agent").try { |agent| Context.tool.matches?(Utf8.subject(agent)) } != true
        end

        # An address typed into the browser. An extension's request has the same `Sec-Fetch-Site`, and is no
        # navigation. Browsers send none of these headers over plain HTTP, where a link has a `Referer`.
        private def typed? : Bool
          headers = req.headers
          if site = headers.get?("Sec-Fetch-Site")
            return site.strip == "none" && headers.get?("Sec-Fetch-Mode").try(&.strip).in?(nil, "navigate")
          end
          scheme == "http" && req.method == "GET" && !headers.get?("Upgrade-Insecure-Requests").nil? && headers.get?("Referer").nil?
        end

        class_getter tool : Regex { /\A(?:curl|Wget|HTTPie|xh|hurl|python-(?:requests|httpx)|httpx|PostmanRuntime|insomnia|bruno-runtime|Thunder Client|gobuster|feroxbuster|DirBuster|Wfuzz|Fuzz Faster|ffuf|katana|Arjun|dalfox|commix|WPScan|WhatWeb|Burp)\b|sqlmap|Nikto|Nuclei|PowerShell\//i }

        def scheme : String
          row.scheme
        end

        def content_type : String?
          row.content_type
        end

        # A finding hangs on more than this exchange: the time, or what was sent before. So the next one like it
        # is scanned again (`Repeats`).
        def once! : Nil
          @once = true
        end

        getter? once = false

        # The response Content-Type, downcased ONCE per flow. html?/js? are each called from
        # several rules plus the body getters (~12 calls per flow between them), and every call
        # used to allocate its own throwaway downcased copy of the same header value. Rules that
        # need to run their own substring tests should read this rather than downcase again.
        # Safe for a pattern: a download's `name="한글.pdf"` stands there in EUC-KR as often as not.
        def ct_low : String?
          return @ct_low if @ct_low_done
          @ct_low_done = true
          @ct_low = content_type.try { |type| Utf8.subject(type).downcase }
        end

        # Cache-Control directives combined across every physical response field, parsed lazily
        # and once per flow. CacheableApi and SharedCache both ask several questions of the same
        # list; without this memo they independently tokenized the header on authenticated JSON
        # responses. An empty list is a real cached value (no response/header), not a retry signal.
        def cache_control : Array(String)
          if parts = @cache_control
            return parts
          end
          resp = response
          @cache_control = resp ? CacheControl.parse(resp.headers) : [] of String
        end

        # What a shared cache in front of the site goes by.
        getter shared_cache_control : Array(String) do
          response.try { |resp| CacheControl.targeted(resp.headers) } || cache_control
        end

        # When the response was sent: its own `Date`, or the time of the capture. A date in one of its
        # headers is judged by this and not by the clock, which has moved on when a HAR is imported or a
        # project scanned again. The clock is all there is for a saved Repeater tab (`dated?`).
        getter answered_at : Time do
          once!
          response.try(&.headers.get?("Date")).try { |date| CookieDate.parse(date) } ||
            (row.created_at > 0 ? Time.unix_ms(row.created_at // 1000) : Time.utc)
        end

        # Is `answered_at` known? A saved Repeater tab keeps no time, so its answer has only a `Date`.
        def dated? : Bool
          once!
          row.created_at > 0 || !response.try(&.headers.get?("Date")).try { |date| CookieDate.parse(date) }.nil?
        end

        # Both OAuth and CacheableApi need evidence that a token was actually issued.
        def oauth_token_grant : String?
          return @oauth_token_grant if @oauth_token_grant_done
          @oauth_token_grant_done = true
          @oauth_token_grant = read_oauth_token_grant
        end

        private def read_oauth_token_grant : String?
          return unless req.method == "POST" && response.try(&.status) == 200
          # RFC 6749 names the form; Auth0, Laravel Passport and Doorkeeper take the same request as
          # JSON.
          form = MediaType.essence(req.headers.get?("Content-Type")) == "application/x-www-form-urlencoded"
          return unless form || MediaType.json_document?(req.headers.get?("Content-Type"))
          return unless MediaType.essence(content_type) == "application/json"
          return if detail.request_body_truncated? || detail.response_body_truncated?
          return unless grant = form ? oauth_form_grant : oauth_json_grant
          grant if oauth_token_json?
        end

        # Any API call can be a JSON POST, so the answer is asked first: it is small as a rule, and
        # read by other rules anyway.
        private def oauth_json_grant : String?
          return unless (answer = body_text) && Context.access_token.matches?(answer)
          return unless (body = request_body_text) && body.bytesize < BODY_CAP && body.includes?("grant_type")
          JSON.parse(body).as_h?.try(&.["grant_type"]?).try(&.as_s?).try(&.presence)
        rescue JSON::ParseException
          nil
        end

        class_getter access_token : Regex { Utf8.tolerant(/access_token"/) }

        private def oauth_form_grant : String?
          return unless (body = request_body_text) && body.bytesize < BODY_CAP
          return unless body.includes?("grant_type") || body.includes?('%')

          grant = nil
          # Crystal also splits on semicolons, which are data in OAuth form values.
          URI::Params.parse(body.gsub(';', "%3B")) do |name, value|
            next unless name == "grant_type"
            return if grant
            grant = value
          end
          grant.try(&.presence)
        end

        private def oauth_token_json? : Bool
          return false if body_capped?
          return false unless body = body_text
          # RFC 6749 §5.1 puts both required fields at the root of a successful response.
          return false unless object = JSON.parse(body).as_h?
          return false if object.has_key?("error")
          {"access_token", "token_type"}.all? { |key| object[key]?.try(&.as_s?).try(&.presence) }
        rescue JSON::ParseException
          false
        end

        # Memoised: the answer cannot change for a given flow, and both getters sit on the
        # per-flow path that the passive fiber shares with the proxy.
        def html? : Bool
          h = @html
          return h unless h.nil?
          @html = MediaType.html_document?(content_type)
        end

        # Media types whose body is binary by design: raster images, audio, video, fonts, wasm,
        # archives. `image/svg+xml` is XML text (and an XSS carrier), so it is not one of them.
        # `application/octet-stream` is deliberately absent: it is the sniffable type
        # `MimeConfusion` and `ExposedConfig` read, and it labels served text files routinely.
        BINARY_MEDIA_PREFIXES = {"image/", "audio/", "video/", "font/", "application/vnd.openxmlformats-", "application/vnd.oasis.opendocument."}
        BINARY_MEDIA_TYPES    = {"application/wasm", "application/font-woff", "application/x-font-woff",
                                 "application/x-font-ttf", "application/x-font-otf",
                                 "application/vnd.ms-fontobject", "application/zip",
                                 "application/gzip", "application/x-gzip"}

        # The response DECLARES a binary media type. Only half of `body_text`'s skip: the body
        # must also fail UTF-8 validation, so a text error page mislabelled `image/png` is still
        # read.
        def binary_media? : Bool
          b = @binary_media
          return b unless b.nil?
          @binary_media = binary_media_type?(ct_low)
        end

        private def binary_media_type?(low : String?) : Bool
          return false unless low
          semi = low.index(';')
          media = (semi ? low[0, semi] : low).strip
          return false if media.includes?("svg")
          BINARY_MEDIA_PREFIXES.any? { |p| media.starts_with?(p) } || BINARY_MEDIA_TYPES.includes?(media)
        end

        # A JavaScript response (external bundle / module), distinct from an HTML document with
        # inline scripts. Used to gate the client-side rules alongside html?.
        def js? : Bool
          j = @js
          return j unless j.nil?
          @js = MediaType.javascript?(content_type)
        end

        # {name, value} of each pair in the request's query, still percent-encoded; a bare flag has an
        # empty value. Split once for the rules that read every parameter: a page's analytics call
        # has sixty of them.
        getter query_pairs : Array({String, String}) { split_query(req.target) }

        # The fields of a `multipart/form-data` request, without its files. A larger one is an upload.
        getter multipart_fields : Array({String, String}) { read_multipart }

        private def read_multipart : Array({String, String})
          return [] of {String, String} unless MediaType.multipart?(req.headers.get?("Content-Type"))
          fields = FormData.from_flow("", @detail.request_head, @detail.request_body, MULTIPART_CAP) || [] of FormData::Field
          fields.compact_map { |field| {field.name, field.value} if field.note.nil? && !field.value.empty? }
        end

        MULTIPART_CAP = 1024 * 1024

        # The JSON that a page gives its script in attributes (`<div id="app" data-config="{&quot;…}">`), one
        # to a line. What a button copies is a sample.
        getter attribute_json : String? { read_attribute_json }

        class_getter json_attribute : Regex { Utf8.tolerant(/="\{&quot;[^"]*+(?<=\})"|='\{"[^']*+(?<=\})'/) }
        class_getter sample_attribute : Regex { Utf8.tolerant(/(?:copy|clipboard|code|snippet|example|sample|placeholder|title|request|response|body|data-content)[\w\-]*\s?\z/i) }

        private def read_attribute_json : String?
          return unless html? && sieve.may?(Context.json_attribute) && (text = client_body_text)
          found = String.build do |io|
            text.scan(Context.json_attribute) do |m|
              at = m.byte_begin(0)
              from = {at - 40, 0}.max
              next if Context.sample_attribute.matches?(Utf8.text(text.to_slice[from, at - from]))
              io << m[0].byte_slice(2, m[0].bytesize - 3).gsub("&quot;", "\"").gsub("&amp;", "&") << '\n'
              break if io.bytesize > ATTRIBUTES_CAP
            end
          end
          found.presence
        end

        ATTRIBUTES_CAP = 512 * 1024

        # JSON by its label, or by how it opens under a label that says nothing of it: PHP sends
        # `echo json_encode(…)` as a page, others as text or with no type at all.
        getter? json_answer : Bool { opens_json? }

        private def opens_json? : Bool
          return true if MediaType.json_document?(content_type)
          return false unless content_type.nil? || html? || MediaType.essence(content_type).in?("", "text/plain")
          return false unless (text = body_text) && Context.json_opening.matches?(text)
          !html? || !page_behind?(text)
        end

        # A page behind what a script printed in front of it (`[]<!DOCTYPE html>…`). What stands in the JSON itself
        # is a mail or a template of it, and `0` or a warning may follow it.
        private def page_behind?(text : String) : Bool
          bytes = text.to_slice
          from = Context.json_end(bytes) || 0
          Context.page_opening.matches?(Utf8.text(bytes[from, {PAGE_WINDOW, bytes.size - from}.min])) && (from > 0 || bytes.size < BODY_CAP)
        end

        PAGE_WINDOW = 4096

        # Where the object or the list that `bytes` opens with ends.
        def self.json_end(bytes : Bytes) : Int32?
          depth = 0
          quoted = escaped = false
          bytes.each_with_index do |c, i|
            if quoted
              quoted = escaped || c != '"'.ord
              escaped = !escaped && c == '\\'.ord
            else
              case c
              when '"'.ord          then quoted = true
              when '{'.ord, '['.ord then depth += 1
              when '}'.ord, ']'.ord then return i + 1 if (depth -= 1) <= 0
              end
            end
          end
        end

        class_getter page_opening : Regex { Utf8.tolerant(/<(?:!doctype|html|head|body)\b/i) }

        class_getter json_opening : Regex { Utf8.tolerant(/\A\x{FEFF}?\s*+(?:\{\s*+["}]|\[\s*+(?:\{\s*+"|[\["\]]))/) }

        private def split_query(target : String) : Array({String, String})
          # '?' (0x3f) is < 0x80, so in UTF-8 it is ALWAYS a standalone '?' char, and most flows have
          # none.
          return [] of {String, String} unless qi = target.byte_index('?')
          # The target comes from parse_request_head unscrubbed, so it can carry invalid
          # UTF-8 (legacy Shift-JIS/Latin-1 GET forms, binary tokens, mojibake). PCRE
          # raises on the first illegal byte, which would propagate up and make the whole
          # flow's passive+active scan silently skip. Scrub once here (a JWT/secret is
          # ASCII, so dropping non-UTF-8 bytes elsewhere can't hide a real match).
          pairs = [] of {String, String}
          Utf8.subject(target.byte_slice(qi + 1)).split('&') do |pair|
            next if pair.empty?
            name, _, value = pair.partition('=')
            pairs << {name, value}
          end
          pairs
        end

        # A named value of the request: `name` is its own (`resetUrl` of `user.resetUrl` and
        # `user[resetUrl]`), `path` the whole one, `where` one of `query`, `form`, `multipart`, `JSON`.
        record Input, name : String, path : String, value : String, where : String

        # Every named value of `input_text`. Reading them parses the body, so a rule asks for them once its
        # own pattern has matched that text.
        getter inputs : Array(Input) { read_inputs }

        private def read_inputs : Array(Input)
          found = [] of Input
          text = input_body
          body = @detail.request_body unless text.nil? || untyped_json?
          body = nil if body && body.size > CLIENT_BODY_CAP
          Gori::Params.each(@detail.request_head, body) do |param|
            next if param.note || param.name.bytesize > 512
            next unless where = Context.place(param.loc)
            path = Utf8.subject(param.name)
            found << Input.new(where == "JSON" ? json_name(path) : inner_name(path), path, Context.json_text(param.value, param.literal), where)
          end
          read_rest(text, body, found) if text
          read_packed(found)
          found
        end

        # The JSON that `Params` takes for a file, or for no parameters at all.
        private def read_rest(text : String, body : Bytes?, found : Array(Input)) : Nil
          if untyped_json?
            read_json(text.to_slice, "", "JSON", found)
          elsif body && Context.blob.matches?(text)
            read_blobs(body, found)
          end
        end

        # nil for a header or a cookie.
        protected def self.place(location : Miner::Location) : String?
          case location
          when .query?     then "query"
          when .form?      then "form"
          when .multipart? then "multipart"
          when .json?      then "JSON"
          end
        end

        private def json_name(path : String) : String
          Gori::Params.json_segments(path).compact.last? || path
        end

        # A `null` is a field that was left empty.
        protected def self.json_text(value : String, literal : Bool) : String
          literal && value == "null" ? "" : Utf8.subject(value)
        end

        private def read_json(json : Bytes, under : String, where : String, found : Array(Input)) : Nil
          Gori::Params.each_json_leaf(json) do |path, value, literal|
            next if path.bytesize > 512
            path = Utf8.subject(path)
            found << Input.new(json_name(path), "#{under}#{path}", Context.json_text(value, literal), where)
          end
        end

        # A part of JSON that a page made of a `Blob`, as Spring's `@RequestPart` wants it. The browser calls
        # the file `blob`; one with a name of its own is somebody's file.
        class_getter blob : Regex { Utf8.tolerant(/^content-disposition:[^\r\n]{0,256};\s{0,8}filename="?blob"?/im) }
        class_getter part_name : Regex { /;\s{0,8}name="([^"]{1,64})"/i }

        private def read_blobs(body : Bytes, found : Array(Input)) : Nil
          boundary = req.headers.get?("Content-Type").try { |type| MIME::Multipart.parse_boundary(type) }
          return if boundary.nil? || boundary.empty?
          return unless entity = Entity.bytes(@detail.request_head, body, CLIENT_BODY_CAP)
          Gori::Multipart.each_part(entity, boundary) do |headers, content|
            break if found.size >= MAX_INPUTS
            next unless content.size <= INPUT_CAP && MediaType.json?(headers["Content-Type"]?)
            place = Utf8.subject("Content-Disposition: #{headers["Content-Disposition"]?}")
            next unless Context.blob.matches?(place) && (m = Context.part_name.match(place))
            read_json(content, "#{m[1]}.", "multipart", found)
          end
        rescue
          # A malformed part: what stood in front of it has been read.
        end

        MAX_PACKED =    8
        MAX_INPUTS = 2000

        # The values inside a value that is JSON itself (`data={"src":"…"}`).
        private def read_packed(found : Array(Input)) : Nil
          packed = found.select { |input| input.path.bytesize <= 64 && (4..INPUT_CAP).includes?(input.value.bytesize) && input.value.starts_with?(/[{\[]/) }
          packed.first(MAX_PACKED).each do |input|
            break if found.size >= MAX_INPUTS
            read_json(input.value.to_slice, "#{input.path}.", input.where, found)
          end
          found.truncate(0, MAX_INPUTS) if found.size > MAX_INPUTS
        end

        # JSON under no type or `text/plain`: a server action of Next.js, a client that avoids the preflight.
        private def untyped_json? : Bool
          type = req.headers.get?("Content-Type")
          return false unless type.nil? || type.lstrip.compare("text/plain", case_insensitive: true) == 0 || type.lstrip.downcase.starts_with?("text/plain;")
          @detail.request_body.try(&.first?).in?('{'.ord.to_u8, '['.ord.to_u8)
        end

        # A server action of Next.js numbers the fields of its form: `1_email`.
        class_getter numbered : Regex { /\A_?\d{1,3}_(?=[A-Za-z])/ }

        private def inner_name(path : String) : String
          path = path.sub(Context.numbered, "") if req.headers.get?("Next-Action")
          return path unless path.ends_with?(']') && (open = path.rindex('['))
          open + 2 < path.size ? path[open + 1...-1] : path[0...open].rpartition('[')[2].rchop(']')
        end

        # The query and the body that `inputs` are read from, as they were sent (a form is still encoded):
        # nil when there is neither. A longer body is data to store and not a question, and is not read.
        getter input_text : String? { read_input_text }

        INPUT_CAP = 16 * 1024
        # An upload's fields stand in front of its file as a rule.
        MULTIPART_TEXT = 8 * 1024

        private def read_input_text : String?
          query = req.target.partition('?')[2]
          body = input_body
          return query.empty? ? nil : Utf8.subject(query) unless body
          query.empty? ? body : "#{Utf8.subject(query)}\n#{body}"
        end

        private def input_body : String?
          return if (body = @detail.request_body).nil? || body.empty?
          type = req.headers.get?("Content-Type")
          return Utf8.text(body[0, {body.size, MULTIPART_TEXT}.min]) if MediaType.multipart?(type)
          return if body.size > INPUT_CAP
          return unless MediaType.json?(type) || MediaType.form_urlencoded?(type) || MediaType.ndjson?(type) || untyped_json?
          request_body_text.try { |text| text if text.bytesize <= INPUT_CAP }
        end

        def request_origin : String?
          req.headers.get?("Origin")
        end

        # A browser's page made this request (`fetch`, a form, a navigation), so everything in it is in
        # the hands of whoever opens the page. A mobile app, an SDK or a server's own call is not one.
        getter? sent_by_page : Bool do
          headers = req.headers
          agent = headers.get?("User-Agent")
          !agent.nil? && agent.includes?("Mozilla/") &&
            {"Origin", "Sec-Fetch-Site", "Sec-Fetch-Mode"}.any? { |name| headers.has?(name) }
        end

        # A header that says who is asking, by its name: `X-Api-Key`, `X-Auth-Token`, `PRIVATE-TOKEN`.
        # An anti-forgery token says nothing of the kind, nor does a captcha's, nor Google's key, which
        # names a project.
        class_getter credential_header : Regex { /\A(?!.*(?:csrf|xsrf|verificationtoken|captcha|turnstile)|x-goog-api-key\z)(?:.*(?:auth|token|jwt|(?:api|access|functions|subscription|client)-?key|secret|credential|signature|password)|(?:x-)?session)/i }

        # What a script sends when nobody is signed in: `Bearer null`, or the scheme alone.
        class_getter no_credential : Regex { /\A\s*+(?:(?:bearer|token|basic|jwt)(?:\s++|\z))?(?:null|undefined|none|false|\[object object\])?\s*+\z/i }

        # A header of the request names its caller.
        getter? credentialed : Bool do
          req.headers.any? { |h| Context.credential_header.matches?(Utf8.subject(h.name)) && !Context.no_credential.matches?(Utf8.subject(h.value)) }
        end

        # Did the browser send a cookie that is somebody's login? Asked for every credential in a URL.
        getter? session_sent : Bool do
          req.headers.get_all("Cookie").any?(&.split(';').any? { |pair| CacheableApi.session_cookie?(pair) })
        end

        # Does a cookie of the request hold `value` too? The first few are looked for: the cookies are read
        # again for each.
        def cookie_holds?(value : String) : Bool
          return false if (@cookies_read += 1) > MAX_COOKIE_READS
          req.headers.get_all("Cookie").any?(&.includes?(value))
        end

        @cookies_read = 0
        MAX_COOKIE_READS = 64

        # Nothing in the request names a caller: no credential header, and no cookie but those every
        # visitor gets. The query is the rule's to read.
        getter? anonymous : Bool do
          !credentialed? && req.headers.get_all("Cookie").none? { |line| CacheableApi.app_cookie?(line.to_slice) }
        end

        # The parsed response head if one exists (including a 101 upgrade) — used by the tech
        # fingerprints, which inspect upgrade/server headers regardless of status. Parsed lazily
        # + memoized with a done-flag so a genuine nil (no response head) is not re-tested.
        def raw_response : Proxy::Codec::RawResponse?
          return @resp if @resp_done
          @resp_done = true
          @resp = @detail.response_head.try { |h| Proxy::Codec::Http1.parse_response_head(h) }
        end

        # Did this flow OPEN a WebSocket? Delegates to `Store::FlowDetail#websocket?`, the ONE
        # predicate that knows both transports gori captures a socket over — RFC 6455's
        # `Upgrade:`/101 handshake AND RFC 8441's extended CONNECT over HTTP/2, whose handshake
        # is answered `200` and carries no `Upgrade` header at all (#742).
        #
        # Every probe reader used to ask `row.status == 101` instead, which is the h1 spelling
        # only. That cost the engine an h2 socket three different ways: its frames were never
        # handed to `WsPayloads` (a token in a frame of a WebSocket-over-h2 app went unreported),
        # `Tech` did not fingerprint it as a WebSocket endpoint, and — the FP half — `response`
        # below scored the handshake as an ordinary document, so a socket answered `200` collected
        # `missing_hsts`/`missing_csp` for headers a WebSocket handshake has no reason to carry.
        # Memoised: it re-reads the stored request head, and several rules ask.
        def websocket? : Bool
          w = @websocket
          return w unless w.nil?
          @websocket = @detail.websocket?
        end

        # A real, scorable HTTP response: excludes a protocol upgrade (either WebSocket
        # transport, and any other 101) and the synthetic status 0 (no response captured).
        # The header/cookie/CORS/body rules gate on this.
        def response : Proxy::Codec::RawResponse?
          r = raw_response
          return nil if r.nil? || row.status == 101 || row.status == 0 || websocket?
          r
        end

        # Response body inflated ONCE at the largest cap any rule needs, then shared by
        # body_text (a BODY_CAP prefix), client_body_text (a CLIENT_BODY_CAP prefix) and, for a
        # script, long_script (all of it). The deterministic first bytes of the larger inflate are
        # byte-identical to a smaller-capped one, so each getter reads what it would have decoded
        # itself. A non-document flow needs only BODY_CAP, so it caps there and never over-inflates.
        # An unencoded body returns its raw bytes verbatim (the per-getter slice caps it).
        private def decoded_body : Bytes?
          return @decoded_body if @decoded_body_done
          @decoded_body_done = true
          cap = js? ? SCRIPT_BODY_CAP : (html? ? CLIENT_BODY_CAP : BODY_CAP)
          scratch = @scratch = Context.take_scratch
          decoded, _ = scratch.use { Proxy::Codec::ContentDecode.decode(@detail.response_head, @detail.response_body, cap) }
          bytes = @whole_body = decoded || @detail.response_body
          # Browsers and JSON clients drop the byte order mark PHP and .NET put in front of an answer, and
          # a rule that reads the body from its first character would find no JSON behind it.
          @decoded_body = bytes && bytes[0, {bytes.size, 3}.min] == BYTE_ORDER_MARK ? bytes[3..] : bytes
        end

        BYTE_ORDER_MARK = "\u{FEFF}".to_slice

        # The buffer that the last scan decoded its body into, for the next one. A scan may be under way in
        # another fiber, so it is taken out for as long as one runs.
        @@spare : Proxy::Codec::Scratch?
        @scratch : Proxy::Codec::Scratch?
        # One script in a hundred is longer than a megabyte, and they are a third of all that is decoded.
        SCRATCH_KEPT = 4 * 1024 * 1024

        protected def self.take_scratch : Proxy::Codec::Scratch
          scratch, @@spare = @@spare, nil
          scratch || Proxy::Codec::Scratch.new(SCRATCH_KEPT)
        end

        # The scan is over. What it reported holds copies; the body's bytes are gone from here.
        def release : Nil
          @app.try { |app| app.release unless app.same?(self) }
          return unless scratch = @scratch
          @scratch = @decoded_body = @whole_body = nil
          @@spare = scratch.trim
        end

        # The first `size` bytes of the body, or fewer.
        def body_start(size : Int32) : Bytes?
          decoded_body.try { |bytes| bytes[0, {bytes.size, size}.min] }
        end

        # True when the shared decode filled its cap, i.e. `body_text` / `client_body_text` are a
        # TRUNCATED prefix of the real body. A rule whose signal can only sit at the END of a
        # large body (the source-map comment a bundler appends) uses this to decide whether it is
        # worth decoding again to look at the tail — the raw stored size can't answer that,
        # because a well-compressing bundle stores small and inflates past the cap. Reads the
        # already-memoized buffer, so asking costs nothing.
        def body_capped? : Bool
          return false if decoded_body.nil? || (bytes = @whole_body).nil?
          bytes.size >= ((html? || js?) ? CLIENT_BODY_CAP : BODY_CAP)
        end

        # Decoded, capped, scrubbed response body text — computed once and shared by the rules
        # that scan the body. nil when there is no body. Slices the shared `decoded_body` buffer
        # to its first BODY_CAP bytes.
        #
        # Every text getter here repairs through `Utf8.text`, not a bare `String#scrub`: scrub
        # walks the body a CHARACTER at a time and returns `self` when there was nothing to fix,
        # so a valid body — nearly all of them — pays a full decode to be told so, while
        # `valid_encoding?` answers the same question with a byte DFA. Measured over this file's
        # own worst case (bench/probe_passive_bench's 256 KiB JS bundle): 0.90ms → 0.10ms, and
        # 0.69ms → 0.08ms over the 200 KiB HTML page. The repair itself is unchanged — an
        # invalid body still ends up scrubbed, at ~5% for the second walk. See `Gori::Utf8`.
        #
        # A body that is binary by declaration AND by content (`binary_media?` plus invalid
        # UTF-8) has no text: nil, as if empty. Scrubbing one turned every stray byte into a
        # 3-byte U+FFFD, so a 64 KiB image became ~100-190 KiB of replacement characters that
        # every body regex then walked — ~600µs per image, on the same fiber as the rest of
        # capture, to scan a PNG for stack traces and API keys. Nothing a body rule matches
        # survives in compressed pixel data; a mislabelled TEXT body is still valid UTF-8 and
        # is still read.
        def body_text : String?
          return @body_text if @body_text_done
          @body_text_done = true
          bytes = decoded_body
          return @body_text = nil if bytes.nil? || bytes.empty?
          slice = bytes[0, {bytes.size, BODY_CAP}.min]
          # Validated on the slice, before any copy: a real image fails within its first bytes.
          # A cap can split the last character of a mislabelled text body, so that tail is not
          # held against it.
          return @body_text = nil if binary_media? && !Unicode.valid?(Context.whole_chars(slice))
          if slice.size > BINARY_CAP && unnamed_binary?(slice)
            slice = slice[0, BINARY_CAP]
            @body_text_cut = true
          end
          @body_text = Utf8.text(slice)
        end

        # What is read of a binary body whose type does not say that it is one (Protobuf, map tiles, a stream
        # of video): 64 KB of one took longer to repair than a page takes to scan.
        BINARY_CAP = 16 * 1024

        # A dump that a server calls text, or gives no type, is read like a text.
        class_getter text_type : Regex { /\A[^;]*(?:text|json|xml|script|html)/ }

        # What holds texts of an application between its bytes: databases, and memory.
        STORES = {"SQLite format 3", "JAVA PROFILE", "PGDMP", "REDIS0", "\u{7f}ELF"}

        private def unnamed_binary?(slice : Bytes) : Bool
          return false unless type = ct_low.presence
          return false if type.matches?(Context.text_type) || !slice[0, 1024].includes?(0_u8)
          STORES.none? { |opening| slice[0, opening.bytesize] == opening.to_slice } && !Utf8.valid?(Context.whole_chars(slice))
        end

        # `body_text` of a response whose type says nothing about its content: nil when the bytes are
        # not text, judged on them before anything is copied.
        def text_file_body : String?
          return if (bytes = decoded_body).nil? || bytes.empty?
          slice = bytes[0, {bytes.size, BODY_CAP}.min]
          return if slice[0, {slice.size, 1024}.min].includes?(0_u8) || !Unicode.valid?(Context.whole_chars(slice))
          body_text
        end

        # `body_text` WITHOUT the binary skip, for the operator's custom rules. The skip was
        # measured against the built-ins, which match nothing in pixel data; an operator's rule
        # can be looking for exactly what hides there (`<?php` in a GIF polyglot served as
        # `image/gif`), and it used to see the scrubbed text. A byte order mark is there too.
        def operator_body_text : String?
          return @operator_body_text if @operator_body_text_done
          @operator_body_text_done = true
          text = body_text
          bytes = @whole_body
          return @operator_body_text = text if bytes.nil? || bytes.empty? || (text && !@body_text_cut && bytes.size == decoded_body.try(&.size))
          @operator_body_text = Utf8.text(bytes[0, {bytes.size, BODY_CAP}.min])
        end

        # `response_whole_text` over `operator_body_text`.
        def operator_whole_text : String?
          return @operator_whole_text if @operator_whole_text_done
          @operator_whole_text_done = true
          @operator_whole_text = operator_body_text.same?(body_text) ? response_whole_text : join_region(response_head_text, operator_body_text)
        end

        # `s` without a trailing sequence the slice cut short — at most three continuation
        # bytes and the lead byte they belong to.
        protected def self.whole_chars(s : Bytes) : Bytes
          i = s.size
          back = 0
          while i > 0 && back < 3 && s[i - 1] & 0xC0 == 0x80
            i -= 1
            back += 1
          end
          return s unless i > 0 && s[i - 1] >= 0xC0
          lead = s[i - 1]
          need = lead >= 0xF0 ? 4 : (lead >= 0xE0 ? 3 : 2)
          s.size - (i - 1) < need ? s[0, i - 1] : s
        end

        # Decoded, larger-capped (CLIENT_BODY_CAP), scrubbed body — computed once and shared by
        # the client-side rules. Only materialised for an HTML or JS response (a non-document
        # flow pays nothing); slices the same shared `decoded_body` buffer as body_text.
        def client_body_text : String?
          return @client_body_text if @client_body_text_done
          @client_body_text_done = true
          return @client_body_text = nil unless html? || js?
          bytes = decoded_body
          return @client_body_text = nil if bytes.nil? || bytes.empty?
          # A body within BODY_CAP is the very slice `body_text` repairs, so share that string
          # instead of a second copy of the document (bench/probe_passive_bench, `HTML document
          # flow`). Not when `body_text` may have skipped the body as binary.
          return @client_body_text = body_text if bytes.size <= BODY_CAP && !binary_media?
          @client_body_text = Utf8.text(bytes[0, {bytes.size, CLIENT_BODY_CAP}.min])
        end

        # `TextSieve` over the longest text of the body that a rule scans. Each shorter one is the front of
        # it, and `client_code` and its like have only blanks in place of some of it, so a pattern that
        # this turns down is in none of them.
        def sieve : TextSieve::Sieve
          kept = @sieve
          return kept if kept && kept.fresh?
          @sieve = TextSieve.read(long_script_text || client_body_text || body_text || "")
        end

        # Every byte, up to `SCRIPT_BODY_CAP`, of a script that goes on past `client_body_text`; nil for
        # one that does not. A bundler writes the source map's name at the very end, and a key can be
        # anywhere.
        def long_script : Bytes?
          bytes = decoded_body if js?
          bytes if bytes && bytes.size > CLIENT_BODY_CAP
        end

        # The first `LONG_SCRIPT_CAP` of it as text: a scan of a megabyte takes about one millisecond.
        def long_script_text : String?
          return @long_script_text if @long_script_text_done
          @long_script_text_done = true
          @long_script_text = long_script.try { |bytes| Utf8.text(bytes[0, {bytes.size, LONG_SCRIPT_CAP}.min]) }
        end

        # A bounded, lazy extension for structured JSON rules. It deliberately re-decodes rather
        # than widening `decoded_body` for every rule: BodyLeaks and the other broad scans retain
        # their measured 64 KiB hot path, while a gated API-spec check can recover a marker that
        # is legitimately late in a large document.
        def structured_body_text : String?
          return @structured_body_text if @structured_body_text_done
          @structured_body_text_done = true
          return @structured_body_text = nil unless MediaType.json_document?(content_type)
          decoded, _ = Proxy::Codec::ContentDecode.decode(
            @detail.response_head, @detail.response_body, STRUCTURED_BODY_CAP)
          bytes = decoded || @detail.response_body
          @structured_body_text = (bytes && !bytes.empty?) ? Utf8.text(bytes[0, {bytes.size, STRUCTURED_BODY_CAP}.min]) : nil
        end

        # Both tag types in ONE pattern: scanning for them separately walked the same (up to
        # 256 KiB) document twice.
        class_getter subresource_tag : Regex { Utf8.tolerant(/<(?:script|link)(?=[\t\n\f\r \/>])(?:[^"'<>]++|"[^"]*+"|'[^']*+')*+>/i) }

        # Every `<script>` and `<link>` start tag of an HTML page, with its byte offset in
        # `client_body_text`. Scanned once for Sri and VulnerableJsLibrary: the scan is most of
        # either rule's cost on a large page (~60µs over 200 KiB, bench/probe_passive_bench).
        def subresource_tags : Array({Int32, String})
          @subresource_tags ||= begin
            tags = [] of {Int32, String}
            if html? && (text = client_body_text)
              text.scan(Context.subresource_tag) { |m| tags << {m.byte_begin(0), m[0]} }
            end
            tags
          end
        end

        # RAW executable JS fragments (inline <script> bodies for HTML, whole body for JS),
        # extracted once and shared. The string-literal-driven client rules (postMessage,
        # prototype pollution) scan these so a "message"/"__proto__" string is still visible.
        def client_scripts : Array(String)
          @client_scripts ||= JsScan.scripts(client_body_text, html?, js?)
        end

        # The same fragments with comments and string/template literals blanked (JsScan.strip),
        # so the DOM-XSS source->sink correlation never matches a sink or source that lived in a
        # string or comment. Memoised so the lex runs at most once per flow.
        def client_code : Array(String)
          if c = @client_code
            return c
          end
          build_client_views
          @client_code || [] of String
        end

        # `JsScan.source_spans` of each `client_code` fragment, built once per flow and shared by
        # DomXss and Cspt: it is the costliest part of either pass (~0.5ms on a 256 KiB bundle).
        def client_source_index : Array(JsScan::SourceIndex)
          @client_source_index ||= client_code.map { |c| JsScan.source_spans(c, sieve) }
        end

        # `client_source_index`, with `e.data` in it only for a script that listens for messages, and with
        # the variables that a script keeps a source in.
        def client_taint_index : Array(JsScan::SourceIndex)
          budget = JsScan::Budget.new
          @client_taint_index ||= client_source_index.map_with_index do |index, i|
            index = JsScan.with_location(client_code[i], client_scripts_nocomment[i], index, budget) if sieve.may?(JsScan.location_kept)
            next index if index.empty?
            index = index.reject { |(_, label)| label == JsScan::MESSAGE_DATA } unless Cspt.messages?(index, self, i)
            JsScan.with_names(client_code[i], client_scripts_nocomment[i], index, budget)
          end
        end

        # `client_taint_index` of one script, with the values of the request that the page has in it.
        def answered_taint_index(i : Int32) : JsScan::SourceIndex
          index = client_taint_index[i]
          return index if !html? || asked_values.empty?
          code, kept = client_code[i], client_scripts_nocomment[i]
          spans = JsScan.answered_spans(code, kept, asked_values)
          return index if spans.empty?
          index + JsScan.with_names(code, kept, [{spans, JsScan::ANSWERED}], asked_budget)
        end

        private getter asked_budget : JsScan::Budget { JsScan::Budget.new }

        MAX_ASKED = 24
        # Not a number, a date, a word, a short code, a media type, a time zone, a path or a selector, which a page has in
        # its scripts on its own.
        class_getter telling_value : Regex { /\A(?![\/#.\\]|(?:https?:)?\/\/[^\/?#]*+\/?\z|[\w.+\-]++\/[\w.+\-]++\z|javascript:(?:void|;))(?=.*[A-Za-z\x{80}-\x{10ffff}])(?=.*[^\w.\-]|(?=.*\d).{8}|[A-Za-z]{16}).{6,2000}\z/ }

        private getter asked_values : Array(String) do
          own = @detail.row.host.downcase.lchop("www.")
          query_pairs.first(MAX_ASKED).flat_map do |(_, raw)|
            next [] of String if raw.size < 6
            value = Utf8.text(URI.decode(raw, plus_to_space: true).to_slice)
            next [] of String if !Context.telling_value.matches?(value) || (value.starts_with?("http") && value.downcase.includes?(own))
            [value, value.gsub('/', "\\/")].uniq!
          end
        end

        # The fragments with ONLY comments blanked (string/template CONTENTS kept). The
        # string-literal-keyed rules (postMessage, prototype pollution) scan these so a
        # "message"/"__proto__" inside a live string is still seen, but the same keyword in a
        # commented-out example/debug line no longer false-matches. Memoised per flow.
        def client_scripts_nocomment : Array(String)
          if c = @client_scripts_nocomment
            return c
          end
          build_client_views
          @client_scripts_nocomment || [] of String
        end

        # Both client views from ONE lex of each fragment (`JsScan.strip_both`), because on an
        # HTML or JS flow both are live: DomXss/DomClobbering read client_code, PostMessage/
        # PrototypePollution read client_scripts_nocomment. Two `map`s meant two full walks of
        # the same scripts (bench/probe_passive_bench's 256 KiB bundle: 1.75ms for the pair,
        # 2.92ms for its non-ASCII variant — see `JsScan.strip_both` for what fusing them buys).
        # Whichever getter is asked first fills both, so the memos still make this at most once
        # per flow; an operator who has disabled one of the two rule pairs pays the other view's
        # emission (~8% of one walk), not a second walk.
        private def build_client_views : Nil
          scripts = client_scripts
          code = Array(String).new(scripts.size)
          kept = Array(String).new(scripts.size)
          scripts.each do |s|
            stripped, nocomment = JsScan.strip_both(s)
            code << stripped
            kept << nocomment
          end
          @client_code = code
          @client_scripts_nocomment = kept
        end

        # --- region text for user-defined custom match rules ---------------------------------
        # Scrubbed views of each message region so a custom rule can match string/regex against
        # request/response × header/body/whole. Lazy + memoized; a rule that never asks pays
        # nothing. body_text (above) already covers the response body region.
        @req_head_text : String?
        @req_body_text : String?
        @req_body_text_done = false
        @resp_head_text : String?
        @resp_head_text_done = false
        @req_whole_text : String?
        @req_whole_text_done = false
        @resp_whole_text : String?
        @resp_whole_text_done = false

        # Raw request head (request line + headers) as scrubbed text.
        def request_head_text : String
          @req_head_text ||= Utf8.text(@detail.request_head)
        end

        # Decoded, capped, scrubbed request body text (nil when there is no body). A request body
        # is rarely content-encoded, but decode through the request head anyway so a gzip'd upload
        # still matches on its plaintext.
        def request_body_text : String?
          return @req_body_text if @req_body_text_done
          @req_body_text_done = true
          body = @detail.request_body
          if body && !body.empty?
            decoded, _ = Proxy::Codec::ContentDecode.decode(@detail.request_head, body, BODY_CAP)
            bytes = decoded || body
            @req_body_text = Utf8.text(bytes[0, {bytes.size, BODY_CAP}.min])
          end
          @req_body_text
        end

        # Scrubbed response head (status line + headers); nil when no response head was captured.
        def response_head_text : String?
          return @resp_head_text if @resp_head_text_done
          @resp_head_text_done = true
          @resp_head_text = @detail.response_head.try { |h| Utf8.text(h) }
        end

        # The "whole" region — head and body joined — memoized like every other region getter.
        # It was built inside CustomRule instead, which meant a fresh head+body concatenation PER
        # RULE per flow: an operator with ten whole-region rules copied a 64 KiB body ten times
        # for one page. Nothing here changes what a rule sees; the join is byte-identical.
        # Memoized separately per side because most rules ask for only one of them.
        def request_whole_text : String?
          return @req_whole_text if @req_whole_text_done
          @req_whole_text_done = true
          @req_whole_text = join_region(request_head_text, request_body_text)
        end

        def response_whole_text : String?
          return @resp_whole_text if @resp_whole_text_done
          @resp_whole_text_done = true
          @resp_whole_text = join_region(response_head_text, body_text)
        end

        private def join_region(head : String?, body : String?) : String?
          return body if head.nil?
          return head if body.nil?
          "#{head}\r\n#{body}"
        end
      end
    end
  end
end
