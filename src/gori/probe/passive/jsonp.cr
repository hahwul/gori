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
      #   * a GET with a parameter that names the function and a cookie that is not a tracker's or a CDN's. `Authorization` does not count: a `<script>` tag never sends it, so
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

        # Anchored at the start of the body, so a body that is not a JSONP call fails at once.
        class_getter call_head : Regex do
          Utf8.tolerant(/\A\s*(?:\/\*\*\/\s*)?;?\s*(?:try\s*\{\s*)?(?:typeof\s+([\w$.]{1,256})\s*===?\s*(['"])function\2\s*&&\s*|(?:window\.)?([\w$.]{1,256}+)\s*&&\s*(?=(?:window\.)?\3\s*\())?(?:window\.)?([\w$.]{1,256})\s*\(/)
        end

        # What follows the call inside a `try{`.
        class_getter catch_tail : Regex { Utf8.tolerant(/;?\s*\}\s*catch\s*\(\s*[\w$]{1,32}\s*\)\s*\{\s*\}\s*\z/) }
        private MAX_CATCH = 80
        # `cb({…});/* 12ms */`
        class_getter comment_tail : Regex { Utf8.tolerant(/;?\s*\/\*[^*]{0,200}\*\/\s*\z/) }
        private MAX_COMMENT = 240

        # What an answer says of itself, `{"httpStatus":200,"ret":["FAIL_SYS::expired"],"v":"1.0"}`: whatever it
        # holds, and what only a word or a sentence in it says.
        ENVELOPE = Set{"httpstatus", "statuscode", "v", "version", "api", "success", "ok", "resultcode", "errno", "errcode",
                       "errorcode", "traceid", "requestid", "timestamp", "servertime"}
        SAYS_HOW = Set{"status", "code", "ret", "message", "msg", "created", "result", "errmsg", "errormessage"}
        # A code or an address in a sentence is someone's.
        class_getter own_text : Regex { Utf8.tolerant(/@|\d{5}|(?:\d[ \-.]?){7}|\A(?=\D*\d)(?=[^a-z]*[a-z])\S{10,}\z/) }
        class_getter result_code : Regex { Utf8.tolerant(/\A[A-Z][A-Z0-9_]{2,60}(?:::.{0,120})?\z/) }
        class_getter plain_result : Regex { /\A\s*(?:ok|okay|success(?:ful(?:ly)?)?|succeed(?:ed)?|done|fail(?:ed|ure)?|error|true|false|yes|no|none|null)?[.!]?\s*\z/i }
        MAX_SENTENCE = 200
        # A parameter that names a function, and a function that was made up for one call. `define({…})` with
        # `?module=define` is a file as any other.
        class_getter callback_name : Regex { /callback|jsonp?|func|handler|wrf|(?:\A|[_\-.])(?:cb|fn|j)\z/i }
        class_getter made_up_name : Regex { /callback|jsonp|jquery|\Acb|\A_|\d{3}/i }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && runs_as_script?(ctx, resp) && credentialed?(ctx)
          # The CLIENT_BODY_CAP text, the cap `body_capped?` measures for a JS flow, so a payload
          # past 64 KiB is still read to its closing `)`.
          return if ctx.body_capped?
          return unless (text = ctx.client_body_text || ctx.body_text) && (m = Jsonp.call_head.match(text))
          called = m[4]
          return unless (m[1]? || called).lchop("window.") == called
          # Whatever the parameter is called (`callback`, `j`, `json.wrf`), its value is what the body calls.
          return unless (name = parameter_of(ctx.req.target, called)) && Jsonp.data_payload?(text.byte_slice(m.byte_end(0)))
          acc << Detection.new("jsonp_credentialed", Category::CORS, ctx.host, ctx.url,
            "JSONP response readable by any origin", Store::Severity::Low,
            "#{evidence_text(name)} parameter, Cookie sent", ctx.fid)
        end

        # The data in `text` where that is a call of `name`, for the active twin.
        def self.called(text : String, name : String) : JSON::Any?
          m = call_head.match(text) || return nil
          payload(text.byte_slice(m.byte_end(0))) if m[4] == name && (m[1]? || name).lchop("window.") == name
        end

        # What a browser runs from the `<script>` tag of another site: a successful answer in a JavaScript type, and
        # without `nosniff` a type that says nothing (an old handler that prints the call as
        # `text/html` or JSON, or names no type). Chrome's response blocking withholds a JSON type only
        # with `nosniff`, or when the body reads as JSON, which a call does not.
        private def runs_as_script?(ctx : Context, resp) : Bool
          (200..299).includes?(resp.status) && Jsonp.runs_as_script?(ctx.content_type, resp.headers)
        end

        def self.runs_as_script?(type : String?, headers : Proxy::Codec::HeaderList) : Bool
          # The browser withholds it from another site then, script or not.
          return false if headers.get?("Cross-Origin-Resource-Policy").try(&.strip.downcase).in?("same-origin", "same-site")
          return true if Gori::MediaType.javascript?(type)
          return false unless type.nil? || Gori::MediaType.html_document?(type) || Gori::MediaType.json_document?(type) ||
                              Gori::MediaType.essence(type.downcase) == "text/plain"
          headers.get?("X-Content-Type-Options").try(&.strip.downcase) != "nosniff"
        end

        private def credentialed?(ctx : Context) : Bool
          ctx.req.method == "GET" && ctx.req.target.includes?('=') &&
            ctx.req.headers.get_all("Cookie").any? { |line| CacheableApi.app_cookie?(line.to_slice) }
        end

        # The name of the parameter of `target` whose value is the function `called`.
        private def parameter_of(target : String, called : String) : String?
          return unless qi = target.byte_index('?')
          URI::Params.parse(target.byte_slice(qi + 1).gsub(';', "%3B")) do |name, value|
            return name if value.lchop("window.") == called && (Jsonp.callback_name.matches?(Utf8.subject(name)) || Jsonp.made_up_name.matches?(Utf8.subject(called)))
          end
        end

        def self.data_payload?(rest : String) : Bool
          !payload(rest).nil?
        end

        # The text after `cb(`: everything up to the closing `)` must be a JSON object or array
        # with content, or a string of one. A trailing `;`, a comment and whitespace are allowed after the call.
        private def self.payload(rest : String) : JSON::Any?
          tail = rest.rstrip
          if tail.ends_with?("*/") && (m = Jsonp.comment_tail.match(tail.byte_slice({tail.bytesize - MAX_COMMENT, 0}.max).scrub))
            tail = tail.byte_slice(0, tail.bytesize - m[0].bytesize)
          end
          tail = tail.rchop(';').rstrip
          if tail.ends_with?('}') && (m = Jsonp.catch_tail.match(tail.byte_slice({tail.bytesize - MAX_CATCH, 0}.max)))
            tail = tail.byte_slice(0, tail.bytesize - m[0].bytesize)
          end
          return nil unless tail.ends_with?(')')
          inner = unquoted(tail.rchop(')').strip)
          return nil unless inner.starts_with?('{') || inner.starts_with?('[')
          json = RawJson.parse(inner)
          h = json.as_h?
          json if h ? record?(h) : tells?(json)
        rescue JSON::ParseException
          nil
        end

        # An answer that did not fail, and says more than that.
        private def self.record?(h : Hash(String, JSON::Any)) : Bool
          !reports?(h["error"]?) && !reports?(h["errors"]?) && h.any? { |name, member| !about_itself?(name, member) && tells?(member) }
        end

        # `cb('{"id":7}')`: the JSON in the string.
        private def self.unquoted(inner : String) : String
          case inner[0]?
          when '\'' then inner.size > 1 && inner.ends_with?('\'') ? inner[1..-2].gsub("\\'", "'").gsub("\\\"", "\"") : inner
          when '"'  then JSON.parse(inner).as_s? || inner
          else           inner
          end
        end

        # Does `json` hold a value?
        private def self.tells?(json : JSON::Any) : Bool
          case value = json.raw
          when Hash   then value.any? { |_, member| tells?(member) }
          when Array  then value.any? { |member| tells?(member) }
          when String then !value.empty?
          else             !value.nil?
          end
        end

        # Is the member `name` of the whole answer only about it?
        private def self.about_itself?(name : String, member : JSON::Any) : Bool
          name = name.downcase.delete("_-")
          value = member.raw
          return member.as_h?.nil? && member.as_a?.nil? if ENVELOPE.includes?(name)
          return false unless SAYS_HOW.includes?(name)
          case value
          when String then name == "result" ? Jsonp.plain_result.matches?(value) : sentence?(value)
          when Array  then value.empty? || (name == "ret" && value.all? { |part| part.as_s?.try { |text| Jsonp.result_code.matches?(text) } })
          when Hash   then false
          when Number then name == "result" ? value.in?(0, 1) : -100_000 < value < 100_000
          else             true
          end
        end

        private def self.sentence?(value : String) : Bool
          value.size <= MAX_SENTENCE && !Jsonp.own_text.matches?(value)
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
