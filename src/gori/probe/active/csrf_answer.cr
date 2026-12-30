require "json"
require "./types"
require "./differential"
require "../passive/cacheable_api"
require "../passive/json_objects"
require "../../proxy/codec/http1"
require "../../utf8"

module Gori
  module Probe
    module Active
      # An answer to a request with an anti-CSRF token, read more strictly than `Differential` reads one.
      # That measure folds every number, the values in the query of a redirect and the cookies, since a
      # page that answers itself varies in them. Here a refusal may be told from the other answer by
      # nothing else: `{"code":0}` beside `{"code":403}`, `?msg=saved` beside `?msg=error`, a cookie with a
      # message. So a short answer has to be the same text, but for ids, times and generated values.
      class CsrfAnswer
        # Longer than this, a page has numbers of its own, and texts it only shows when needed.
        SHORT = 8192

        # As much as is compared by the word of a page that repeats itself.
        LONG = 256 * 1024

        # A short answer that turns the request down for its token or its session, whatever its status.
        REFUSAL = begin
          token = "(?:csrf|xsrf|forgery|token|nonce|session)"
          wrong = "(?:invalid|mismatch(?:ed)?|missing|expired|fail(?:ed|ure)?|incorrect|required|not (?:valid|match)|wrong|bad)"
          Utf8.tolerant(/\b#{token}\b[^.<>{}"]{0,60}?\b#{wrong}\b|\b#{wrong}\b[^.<>{}"]{0,40}?\b#{token}\b/i)
        end

        # Members of a JSON answer that say whether it worked. An outcome of 0 is a success to some.
        WORKED  = Set{"success", "successful", "succeeded", "ok", "valid"}
        OUTCOME = Set{"status", "result", "state"}
        FAILED  = Set{"error", "fail", "failed", "failure", "ko", "invalid", "denied"}
        ERRORS  = Set{"error", "errors", "err", "errno", "errcode", "errorcode", "error_code"}
        NONE    = Set{"", "0", "null", "false", "none", "ok", "success", "[]", "{}"}

        # A member of a JSON answer that is another one each time, unless it is 0 or empty.
        VARIES = begin
          name = "(?i:id|uuid|guid|at|time|timestamp|date|ts|seq|sequence|version|elapsed|duration|took|token|hash|etag|nonce)"
          Utf8.tolerant(/("(?![\w\-.]*(?i:err|csrf_))(?:[\w\-.]{0,64}(?:[_\-.]|(?<=[a-z\d])(?=[A-Z])))?#{name}"\s{0,8}:\s{0,8})(?:[1-9]\d*(?:\.\d+)?|"[^"]+")/)
        end
        # Clocks, dates, epochs and fractions of a second.
        TIMES = /\b\d{1,2}:\d{2}(?::\d{2}(?:[.,]\d+)?)?\b|\b\d{4}([\-\/.])\d{1,2}\1\d{1,2}(?=\b|T)|\b\d{10,}\b|\b\d+\.\d{3,}/
        RUN   = /[\w\-.+=~]{16,}+/

        # A cookie or a header with a message for the next page.
        NOTICE = /flash|messages?|\bmsg|notice|alert|toast|error|warning|\bstatus|\bresult/i
        TOLD   = /\A(?:hx-(?:trigger|redirect|location|retarget)|refresh\z|x-(?:[\w\-]{1,30}-)?(?:flash|messages?|msg|notice|alert|toast|error))/i

        getter status : Int32

        def initialize(@status : Int32, @head : Bytes, text : String)
          @text = text.lchop('\uFEFF')
        end

        # The server did what it did for the capture.
        def as_captured?(captured : CsrfAnswer) : Bool
          same?(captured) && told_as?(captured)
        end

        # `self`, to a request without a session, is what the one with a session got as well. A page may
        # greet its user on top.
        def anyones?(answer : CsrfAnswer) : Bool
          same?(answer) || (page? && measured.near?(answer.measured))
        end

        # An HTML page rather than a redirect, JSON or a word.
        def page? : Bool
          (200..299).includes?(status) && @text.lstrip.starts_with?('<')
        end

        # A refusal, or a request that failed for another reason.
        def refusal? : Bool
          return false if @text.bytesize > SHORT
          REFUSAL.matches?(@text) || (json.try(&.as_h?).try(&.any? { |name, value| failure?(name.downcase, value) }) || false)
        end

        # A short answer that served nothing whatever its status: `{"success":false}`, `{"code":403}`,
        # and with `empty` a `null` or an empty list. One that says anything besides is an object that has
        # such a member: `{"requests":912,"errors":3}`.
        def failed?(empty : Bool = false) : Bool
          return false if @text.bytesize > SHORT
          return true if empty && BLANK.includes?(@text.strip)
          members = json.try(&.as_h?) || return false
          said, besides = members.partition { |name, value| failure?(name.downcase, value) || refusal_code?(name.downcase, value) }
          return false if said.empty? || said.any? { |_, value| records?(value) }
          plain = said.any? { |name, _| name.downcase.in?("success", "ok") }
          besides.all? { |name, value| envelope?(name, value) || (plain && KINDS.includes?(name.downcase)) }
        end

        # Whether it holds something besides how the request went: what a request that reads gets.
        def data? : Bool
          json.try { |value| holds?(value) } || false
        end

        # Whether one of `values` stands in it, in any spelling that JSON has for a letter.
        def says_any?(values : Array(String)) : Bool
          return true if values.any? { |value| @text.includes?(value) }
          text = json.try(&.to_json) || return false
          values.any? { |value| text.includes?(value.to_json[1...-1]) }
        end

        # `{"success":true,"data":{"message":"Saved"}}`, `{"updated":1}` and a flag are no data.
        private def holds?(value : JSON::Any) : Bool
          return !value.as_a.empty? if value.as_a?
          value.as_h?.try(&.any? { |name, held| data_member?(name.downcase.delete("-_"), held) }) || false
        end

        private def data_member?(name : String, held : JSON::Any) : Bool
          return false if held.raw.nil? || held.raw == "" || !held.as_bool?.nil?
          return holds?(held) if held.as_h?
          if list = held.as_a?
            return list.any? { |item| item.as_h? || item.as_a? } || !(list.empty? || ENVELOPE.includes?(name))
          end
          return false if {ENVELOPE, OUTCOME, ANSWERS}.any?(&.includes?(name))
          !held.as_s?.nil? || !DONE.matches?(name)
        end

        # What an answer about a success holds besides.
        ANSWERS = Set{"redirect", "redirecturl", "redirecturi", "redirectto", "returnurl", "next", "nexturl", "location", "resultcode",
                      "resultmsg", "resultmessage", "rescode", "resmsg", "respcode", "respmsg", "rspcode", "rspmsg", "returncode", "returnmsg",
                      "retmsg", "rc", "toast", "flash", "notice", "notification", "alert", "refresh", "reload", "id", "uuid"}
        DONE = Utf8.tolerant(/\A(?:rows)?(?:saved|updated|deleted|created|modified|affected|changed|inserted|removed|added|sent)(?:count|rows)?\z/)

        # A list of what went wrong elsewhere, which an administrator reads: `{"errors":[{"id":1,"stack":"…"}]}`.
        # The entries of a log have a time each, and another one or a level. What is wrong with this request
        # may have a time as well.
        private def records?(value : JSON::Any) : Bool
          entries = value.as_a?.try(&.compact_map(&.as_h?)) || return false
          return true if entries.any?(&.any? { |name, held| !DETAILS.includes?(name.downcase.delete("-_")) && !envelope?(name, held) })
          timed = entries.compact_map { |entry| said_in(entry, WHEN).try { |time| {time, !said_in(entry, LEVEL).nil?} } }
          timed.any?(&.[1]) || timed.uniq(&.[0]).size > 1
        end

        # What the first member of `names` says that is not empty.
        private def said_in(entry : Hash(String, JSON::Any), names : Set(String)) : String?
          entry.each do |name, held|
            said = held.to_json
            return said if names.includes?(name.downcase) && !BLANK.includes?(said)
          end
        end

        # RFC 9457 has a `type` that is a URL.
        private def envelope?(name : String, value : JSON::Any) : Bool
          return true if BLANK.includes?(value.to_json)
          key = name.downcase.delete("-_")
          return value.as_s?.try(&.matches?(/:|error|exception/i)) || false if key == "type"
          ENVELOPE.includes?(key)
        end

        # Whether an answer is `other` to the word, but for times and generated values. Nil where one of them
        # is longer than `within`. A page has numbers of its own then, so more than `SHORT` is for one that
        # was the same twice.
        def same_words?(other : CsrfAnswer, within : Int32 = SHORT) : Bool?
          mine, theirs = words(within), other.words(within)
          status == other.status && mine == theirs if mine && theirs
        end

        BLANK = Set{"null", "false", "[]", "{}", "\"\""}

        # What an answer about a failure holds besides, without `-` and `_`.
        ENVELOPE = Set{"code", "status", "statuscode", "statustext", "errcode", "errorcode", "errno", "ret", "retcode", "success",
                       "ok", "error", "errors", "errmsg", "errormessage", "errordescription", "errortype", "message", "messages", "msg", "usermessage",
                       "detail", "details", "description", "reason", "title", "instance", "hint", "help", "info",
                       "path", "url", "uri", "method", "timestamp", "time", "date", "datetime", "ts", "servertime",
                       "trace", "traceid", "requestid", "reqid", "correlationid", "documentationurl", "docs", "moreinfo", "version", "apiversion"}
        WHEN  = Set{"timestamp", "time", "date", "datetime", "ts"}
        LEVEL = Set{"level", "severity"}
        # Besides `{"success":false}`, what kind of failure it is. Without that, an invoice, a licence
        # (`{"valid":false}`) or a log line has one.
        KINDS = Set{"type", "level", "severity", "category", "kind"}
        # And what one error of a list says besides (JSON:API, GraphQL, Spring, validators).
        DETAILS = Set{"type", "level", "severity", "category", "kind", "context", "expected", "received", "keys", "objectname",
                      "rejectedvalue", "defaultmessage", "codes", "arguments", "bindingfailure", "id", "extensions", "locations", "location", "loc", "source", "domain", "field", "param", "parameter", "property", "value",
                      "rule", "constraints", "meta", "links", "key", "name"}
        CODES = Set{"code", "status", "statuscode", "status_code", "errcode", "ret", "retcode"}

        private def refusal_code?(name : String, value : JSON::Any) : Bool
          CODES.includes?(name) && ((value.as_i64? || value.as_s?.try(&.to_i64?)).try { |code| (400..599).includes?(code) } || false)
        end

        protected def measured : Differential::Page
          Differential.answer(status, @head, @text)
        end

        private def json : JSON::Any?
          text = @text.sub(Passive::JsonObjects.guard, "").lstrip
          JSON.parse(text) if text.starts_with?('{') || text.starts_with?('[')
        rescue JSON::ParseException
          nil
        end

        protected getter headers : Proxy::Codec::HeaderList do
          Proxy::Codec::Http1.parse_response_head(@head).headers
        end

        # Where a redirect leads, but for the id of the record it made.
        protected def place : String
          path, mark, rest = (headers.get?("Location") || "").scrub.partition(/[?#]/)
          folded(path.gsub(/(?<=\/)[1-9]\d*(?=\/|\z)/, "*") + mark + rest.gsub(/\b((?:\w+[_\-])?id=)[1-9]\d*/i, "\\1*"))
        end

        # The text of a short answer, and nil for a long one. A page prints ids anywhere.
        protected def words(within : Int32 = SHORT) : String?
          return nil if @text.bytesize > within
          text = folded(@text.gsub(VARIES, "\\1*"))
          page? ? text.gsub(/\d{4,}/, "*") : text
        end

        # What headers and cookies tell the page: `HX-Trigger: saved`, `flash=error`.
        protected def told : Array(String)
          said = headers.select { |header| TOLD.matches?(header.name.scrub) }.map { |header| "#{header.name.scrub.downcase}: #{folded(header.value.scrub)}" }.to_a
          cookies.each { |name, (value, _)| said << "#{name}=#{folded(value)}" if NOTICE.matches?(name) }
          said.sort!
        end

        protected def whole? : Bool
          @text.bytesize < ANSWER_CAP
        end

        # The cookies it sets, with whether it takes them away. Not those of the edge and the trackers.
        protected getter cookies : Hash(String, {String, Bool}) do
          headers.get_all("Set-Cookie").compact_map do |line|
            next if Passive::CacheableApi.app_cookie?(line.to_slice, first_only: true) == false
            pair, _, attributes = line.scrub.partition(';')
            name, _, value = pair.partition('=')
            {name.strip, {value.strip, value.strip.empty? || attributes.matches?(/max-age\s*=\s*(?:0|-\d+)\s*(?:;|\z)|expires\s*=[^;]*\b19[67]\d\b/i)}}
          end.to_h
        end

        private def same?(other : CsrfAnswer) : Bool
          return false unless status == other.status && whole? && other.whole? && place == other.place
          mine, theirs = words, other.words
          mine && theirs ? mine == theirs : measured.same_shape?(other.measured)
        end

        # The same message, no cookie that the capture did not get and none taken away.
        private def told_as?(captured : CsrfAnswer) : Bool
          told == captured.told && cookies.all? { |name, (_, gone)| captured.cookies[name]?.try(&.[1]) == gone }
        end

        # `text` without its times and generated values. Those change between letters and digits more
        # often than a code with a number in it does (`BIZ-40301-INVALID-TOKEN`).
        private def folded(text : String) : String
          text.gsub(RUN) { |run| CsrfAnswer.generated?(run) ? "*" : run }.gsub(TIMES, "*")
        end

        # Whether `run` is one that nobody made up.
        def self.generated?(run : String) : Bool
          turns, last = 0, nil
          run.each_byte do |byte|
            char = byte.unsafe_chr
            next unless char.ascii_alphanumeric?
            turns += 1 if !last.nil? && last != char.ascii_number?
            last = char.ascii_number?
          end
          turns >= 3
        end

        private def failure?(name : String, value : JSON::Any) : Bool
          said = (value.as_s? || value.to_json).downcase
          return FAILED.includes?(said) || said.in?("false", "0") if WORKED.includes?(name)
          return FAILED.includes?(said) if OUTCOME.includes?(name)
          ERRORS.includes?(name) && !NONE.includes?(said)
        end
      end
    end
  end
end
