require "uri"
require "../../raw_json"
require "./rule"
require "./cacheable_api"

module Gori
  module Probe
    module Passive
      # A JSONP endpoint answering a cookie-bearing request (category "cors"). JSONP wraps JSON
      # in a call to a function the REQUEST names, so any page can load it with
      # `<script src=…?callback=steal>` and read the data. The browser attaches the user's cookies
      # to that script load, which is the whole exposure: a cross-origin read with no CORS check.
      #
      # Three signals, all required:
      #   * a GET with a known callback parameter and a cookie that is not a tracker's or a CDN's. `Authorization` does not count: a `<script>` tag never sends it, so
      #     a Bearer-authenticated JSONP response is not readable by another origin.
      #   * a response the browser runs as a script (`runs_as_script?`) whose body is exactly that call: `cb(…)`, optionally behind the
      #     `/**/` prefix, a `;`, a `window.`, a `try{` and the `typeof cb === 'function' &&` guard Express and Rails emit. The
      #     callee must equal the parameter value, so a reflected `alert(1)//` never matches.
      #   * the argument parses as a non-empty JSON object or array that is not an error envelope.
      #
      # Refused look-alikes: an ordinary script that happens to share the parameter name, a JSON
      # body served as application/json (the browser will not run it as a script), a public widget
      # loaded without cookies, an error payload (`cb({"error":…})`), and a truncated body whose
      # closing `)` was not captured.
      class Jsonp < Rule
        def info : RuleInfo
          RuleInfo.new("jsonp", "JSONP data exposure",
            "Flags a JSONP response to a cookie-bearing request: any site can load it as a script and read the data.",
            Category::CORS)
        end

        CALLBACK_PARAMS = Set{"callback", "cb", "jsonp", "jsonpcallback", "jsoncallback",
                              "jsonp_callback", "json_callback", "_callback"}

        # Anchored at the start of the body, so a body that is not a JSONP call fails at once.
        class_getter call_head : Regex do
          Utf8.tolerant(/\A\s*(?:\/\*\*\/\s*)?;?\s*(?:try\s*\{\s*)?(?:typeof\s+([\w$.]{1,256})\s*===?\s*(['"])function\2\s*&&\s*)?(?:window\.)?([\w$.]{1,256})\s*\(/)
        end

        # What follows the call inside a `try{`.
        class_getter catch_tail : Regex { Utf8.tolerant(/;?\s*\}\s*catch\s*\(\s*[\w$]{1,32}\s*\)\s*\{\s*\}\s*\z/) }
        private MAX_CATCH = 80

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && runs_as_script?(ctx, resp)
          params = credentialed_callbacks(ctx)
          return if params.empty?
          # The CLIENT_BODY_CAP text, the cap `body_capped?` measures for a JS flow, so a payload
          # past 64 KiB is still read to its closing `)`.
          return if ctx.body_capped?
          return unless (text = ctx.client_body_text || ctx.body_text) && (m = Jsonp.call_head.match(text))
          # The parameter the body calls, not the first one with a callback-ish name: `cb` is
          # also a common cache-buster and can precede the real `callback`.
          return unless param = params.find { |(_, v)| v.lchop("window.") == m[3] }
          name, value = param
          return unless (m[1]? || value).lchop("window.") == m[3] && Jsonp.data_payload?(text.byte_slice(m.byte_end(0)))
          acc << Detection.new("jsonp_credentialed", Category::CORS, ctx.host, ctx.url,
            "JSONP response readable by any origin", Store::Severity::Low,
            "#{name} parameter, Cookie sent", ctx.fid)
        end

        # The data in `text` where that is a call of `name`, for the active twin.
        def self.called(text : String, name : String) : JSON::Any?
          m = call_head.match(text) || return nil
          payload(text.byte_slice(m.byte_end(0))) if m[3] == name && (m[1]? || name) == name
        end

        # What a browser runs from a `<script>` tag: a successful answer in a JavaScript type, and
        # without `nosniff` a type that says nothing (an old handler that prints the call as
        # `text/html` or JSON, or names no type). Chrome's response blocking withholds a JSON type only
        # with `nosniff`, or when the body reads as JSON, which a call does not.
        private def runs_as_script?(ctx : Context, resp) : Bool
          (200..299).includes?(resp.status) && (ctx.js? || Jsonp.runs_as_script?(ctx.content_type, resp.headers))
        end

        # The same of a type that is no script's.
        def self.runs_as_script?(type : String?, headers : Proxy::Codec::HeaderList) : Bool
          return false unless type.nil? || Gori::MediaType.html_document?(type) || Gori::MediaType.json_document?(type) ||
                              Gori::MediaType.essence(type.downcase) == "text/plain"
          headers.get?("X-Content-Type-Options").try(&.strip.downcase) != "nosniff"
        end

        NO_CALLBACKS = [] of {String, String}

        # Every callback-named parameter of a cookie-bearing GET, as {name, value}.
        private def credentialed_callbacks(ctx : Context) : Array({String, String})
          return NO_CALLBACKS unless ctx.req.method == "GET"
          target = ctx.req.target
          return NO_CALLBACKS unless qi = target.byte_index('?')
          return NO_CALLBACKS unless ctx.req.headers.get_all("Cookie").any? { |line| CacheableApi.app_cookie?(line.to_slice) }
          found = NO_CALLBACKS
          URI::Params.parse(target.byte_slice(qi + 1).gsub(';', "%3B")) do |name, value|
            next unless CALLBACK_PARAMS.includes?(name.downcase)
            found = [] of {String, String} if found.same?(NO_CALLBACKS)
            found << {name, value}
          end
          found
        end

        def self.data_payload?(rest : String) : Bool
          !payload(rest).nil?
        end

        # The text after `cb(`: everything up to the closing `)` must be a JSON object or array
        # with content. A trailing `;` and whitespace are allowed after the call.
        private def self.payload(rest : String) : JSON::Any?
          tail = rest.rstrip.rchop(';').rstrip
          if tail.ends_with?('}') && (m = Jsonp.catch_tail.match(tail.byte_slice({tail.bytesize - MAX_CATCH, 0}.max)))
            tail = tail.byte_slice(0, tail.bytesize - m[0].bytesize)
          end
          return nil unless tail.ends_with?(')')
          inner = tail.rchop(')').strip
          return nil unless inner.starts_with?('{') || inner.starts_with?('[')
          json = RawJson.parse(inner)
          data = if h = json.as_h?
                   !h.empty? && !reports?(h["error"]?) && !reports?(h["errors"]?)
                 else
                   !json.as_a.empty?
                 end
          json if data
        rescue JSON::ParseException
          nil
        end

        # An `error` member that says something went wrong. Many an API sends `"error":null`,
        # `"error":0` or `"errors":[]` next to the data.
        private def self.reports?(error : JSON::Any?) : Bool
          case value = error.try(&.raw)
          when Nil, false, 0, "" then false
          when Array, Hash       then !value.empty?
          else                        true
          end
        end
      end
    end
  end
end
