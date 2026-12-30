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

        # What an answer says of itself, `{"httpStatus":200,"ret":["FAIL_SYS::expired"],"v":"1.0"}`.
        ENVELOPE = Set{"status", "httpstatus", "statuscode", "code", "ret", "v", "version", "api", "message", "msg", "success", "ok",
                       "created", "result", "resultcode", "errno", "errcode", "errorcode", "errmsg", "errormessage", "traceid", "requestid",
                       "timestamp", "servertime"}

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && runs_as_script?(ctx, resp) && credentialed?(ctx)
          # The CLIENT_BODY_CAP text, the cap `body_capped?` measures for a JS flow, so a payload
          # past 64 KiB is still read to its closing `)`.
          return if ctx.body_capped?
          return unless (text = ctx.client_body_text || ctx.body_text) && (m = Jsonp.call_head.match(text))
          called = m[4]
          return unless (m[1]? || called).lchop("window.") == called
          # Whatever the parameter is called (`callback`, `j`, `json.wrf`), its value is what the body calls.
          return unless (name = parameter_of(ctx.req.target, called)) && data_payload?(text.byte_slice(m.byte_end(0)))
          acc << Detection.new("jsonp_credentialed", Category::CORS, ctx.host, ctx.url,
            "JSONP response readable by any origin", Store::Severity::Low,
            "#{evidence_text(name)} parameter, Cookie sent", ctx.fid)
        end

        # What a browser runs from the `<script>` tag of another site: a successful answer in a JavaScript type, and
        # without `nosniff` a type that says nothing (an old handler that prints the call as
        # `text/html` or JSON, or names no type). Chrome's response blocking withholds a JSON type only
        # with `nosniff`, or when the body reads as JSON, which a call does not.
        private def runs_as_script?(ctx : Context, resp) : Bool
          return false unless (200..299).includes?(resp.status)
          # The browser withholds it from another site then, script or not.
          return false if resp.headers.get?("Cross-Origin-Resource-Policy").try(&.strip.downcase).in?("same-origin", "same-site")
          return true if ctx.js?
          return false unless ctx.html? || ctx.content_type.nil? || Gori::MediaType.json_document?(ctx.content_type) ||
                              Gori::MediaType.essence(ctx.ct_low || "") == "text/plain"
          resp.headers.get?("X-Content-Type-Options").try(&.strip.downcase) != "nosniff"
        end

        private def credentialed?(ctx : Context) : Bool
          ctx.req.method == "GET" && ctx.req.target.includes?('=') &&
            ctx.req.headers.get_all("Cookie").any? { |line| CacheableApi.app_cookie?(line.to_slice) }
        end

        # The name of the parameter of `target` whose value is the function `called`.
        private def parameter_of(target : String, called : String) : String?
          return unless qi = target.byte_index('?')
          URI::Params.parse(target.byte_slice(qi + 1).gsub(';', "%3B")) do |name, value|
            return name if value.lchop("window.") == called
          end
        end

        # The text after `cb(`: everything up to the closing `)` must be a JSON object or array
        # with content, or a string of one. A trailing `;`, a comment and whitespace are allowed after the call.
        private def data_payload?(rest : String) : Bool
          tail = rest.rstrip
          if tail.ends_with?("*/") && (m = Jsonp.comment_tail.match(tail.byte_slice({tail.bytesize - MAX_COMMENT, 0}.max).scrub))
            tail = tail.byte_slice(0, tail.bytesize - m[0].bytesize)
          end
          tail = tail.rchop(';').rstrip
          if tail.ends_with?('}') && (m = Jsonp.catch_tail.match(tail.byte_slice({tail.bytesize - MAX_CATCH, 0}.max)))
            tail = tail.byte_slice(0, tail.bytesize - m[0].bytesize)
          end
          return false unless tail.ends_with?(')')
          inner = unquoted(tail.rchop(')').strip)
          return false unless inner.starts_with?('{') || inner.starts_with?('[')
          json = RawJson.parse(inner)
          if h = json.as_h?
            !reports?(h["error"]?) && !reports?(h["errors"]?) && tells?(json)
          else
            tells?(json)
          end
        rescue JSON::ParseException
          false
        end

        # `cb('{"id":7}')`: the JSON in the string.
        private def unquoted(inner : String) : String
          case inner[0]?
          when '\'' then inner.size > 1 && inner.ends_with?('\'') ? inner[1..-2].gsub("\\'", "'").gsub("\\\"", "\"") : inner
          when '"'  then JSON.parse(inner).as_s? || inner
          else           inner
          end
        end

        # Does `json` hold a value that is not only about the answer?
        private def tells?(json : JSON::Any) : Bool
          case value = json.raw
          when Hash   then value.any? { |name, member| (!ENVELOPE.includes?(name.downcase.delete("_-")) || holds_record?(member)) && tells?(member) }
          when Array  then value.any? { |member| tells?(member) }
          when String then !value.empty?
          else             !value.nil?
          end
        end

        private def holds_record?(json : JSON::Any) : Bool
          !json.as_h?.nil? || json.as_a?.try(&.any?(&.as_h?)) || false
        end

        # An `error` member that says something went wrong. Many an API sends `"error":null`,
        # `"error":0` or `"errors":[]` next to the data.
        private def reports?(error : JSON::Any?) : Bool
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
