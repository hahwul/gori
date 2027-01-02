require "base64"
require "json"
require "uri"
require "./types"
require "./differential"
require "../passive/cacheable_api"
require "../passive/json_objects"
require "../passive/markup"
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
        NONE    = Set{"", "0", "null", "false", "none", "ok", "success", "[]", "{}", "no_error", "noerror"}
        # A code that says so: `"errorCode":"0000"`, `"errcode":200`, `S200`. A number under `errors` counts them.
        NO_ERROR   = /\A(?:s?_?0+|s?_?200)\z/
        WENT_WRONG = Utf8.tolerant(/(?<!no )(?<!without )(?:error|fail|invalid|denied|wrong)/i)
        ERROR_CODE = Set{"errno", "errcode", "errorcode", "error_code"}

        # A member of a JSON answer that is another one each time, unless it is 0 or empty.
        VARIES = begin
          name = "(?i:id|uuid|guid|at|time|timestamp|date|ts|seq|sequence|version|elapsed|duration|took|token|hash|etag|nonce|jti)"
          Utf8.tolerant(/("(?![\w\-.]*(?i:err|csrf_))(?:[\w\-.]{0,64}(?:[_\-.]|(?<=[a-z\d])(?=[A-Z])))?#{name}"\s{0,8}:\s{0,8})(?:[1-9]\d*(?:\.\d+)?|"[^"]+")/)
        end
        # Times as ISO 8601 writes them, clocks, dates, epochs and the numbers of orders, which are as long (with the
        # random number that follows one in the name of an upload), and fractions of a second.
        TIMES = /\b\d{4}-\d\d-\d\d[T ]\d\d:\d\d(?::\d\d(?:[.,]\d+)?)?(?:Z|[+\-]\d\d:?\d\d)?|\b\d{1,2}:\d{2}(?::\d{2}(?:[.,]\d+)?)?\b|\b\d{4}([\-\/.])\d{1,2}\1\d{1,2}(?=\b|T)|(?<!\d)\d{10,}(?:-\d{1,10})?(?!\d)|\b\d+\.\d{3,}/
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
          REFUSAL.matches?(shown) || (json.try(&.as_h?).try(&.any? { |name, value| failure?(name.downcase, value) }) || false)
        end

        # A page without its scripts, which may have the words for later, but with what they show:
        # `alert("Invalid token")`. A page that is nothing else speaks by its script.
        private def shown : String
          return @text unless page?
          text = Passive.without_scripts(@text)
          text.gsub(UNSEEN, "").blank? ? @text : "#{text} #{shown_by_scripts}"
        end

        private def shown_by_scripts : String
          @text.scan(SHOWS).first(MAX_SHOWN).compact_map do |call|
            front = call.pre_match
            (call[1]? || call[2]) unless LATER.matches?(around(front[(front.rindex("<script") || 0)..]))
          end.join(' ')
        end

        # As many messages of scripts as are looked at.
        MAX_SHOWN = 32

        # What the end of `script` stands in: its own statement, and those whose block is still open.
        private def around(script : String) : String
          open = [String::Builder.new]
          script.each_char do |char|
            case char
            when '{' then open << String::Builder.new
            when ';' then open[-1] = String::Builder.new
            when '}'
              open.pop if open.size > 1
              open[-1] = String::Builder.new
            else open[-1] << char
            end
          end
          open.join(' ', &.to_s)
        end

        private UNSEEN = Utf8.tolerant(/<(title|style|noscript)\b[^<>]*+>[^<]*+<\/\1>|<!--.*?-->|<[^<>]*+>|&nbsp;/mi)
        private SHOWS  = begin
          calls = "alert|(?:toastr|iziToast)\\.\\w{1,10}|M\\.toast|Toast\\.fire|\\$\\.notify|layer\\.msg|new\\s{1,4}Noty|swal(?:\\.fire)?|show(?:Error|Alert|Message|Toast)"
          holds = "\\bflash\\w{0,20}|\\.(?:innerHTML|innerText|textContent)|\"(?:error|errorMessage|flash)\""
          text = "\"[^\"]{1,300}|'[^']{1,300}|`[^`]{1,300}|\\{[^{}]{1,300}|\\[[^\\[\\]]{1,300}"
          Utf8.tolerant(/(?<![A-Za-z])(?:#{calls})\s{0,4}(\([^()]{1,300}+)|(?:#{holds})\s{0,4}[:=]\s{0,4}(#{text})/i)
        end

        # In front of a message that only shows when something happens.
        private LATER = Utf8.tolerant(/\bif\s{0,4}\((?!\s{0,4}typeof\b)|\belse\b|ajax|catch|\bfail|error\s{0,4}:|fetch|\.status|function\s{1,4}\w/i)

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

        # The same, read more strictly: `{"result":"OK","cnt":1}`, `{"icon":"success","text":"Order shipped"}` and
        # one that says what was done have none.
        def served? : Bool
          value = json || return false
          members = value.as_h? || return holds?(value)
          tells = members.any? { |name, held| TELLS.includes?(name.downcase) && held.as_s?.try { |text| DID.matches?(text) } }
          return false if tells && members.none? { |_, held| held.as_a?.try { |list| !list.empty? } }
          return holds?(value) unless members.any? { |name, held| worked?(name, held) }
          holds?(JSON::Any.new(members.reject { |name, held| acknowledged?(name, held) }))
        end

        # `"result":"OK"`, `"code":1`, `"icon":"success"`
        private def worked?(name : String, held : JSON::Any) : Bool
          said = held.as_s? || held.to_json
          said.matches?(/success/i) || (GOES.matches?(name) && said.matches?(/\A(?:ok|true|done|[sS]?\d{1,6})\z/i))
        end

        private def acknowledged?(name : String, held : JSON::Any) : Bool
          return false if held.as_h? || held.as_a?
          ACKNOWLEDGED.includes?(name.downcase.delete("-_")) || (held.as_s?.nil? && COUNTS.matches?(name))
        end

        GOES = Utf8.tolerant(/\A(?:succe\w*|ok|valid|status|result|state|\w*code|ret|rc|errno)\z/i)

        # Members that say how to show the answer, and how many rows it was.
        ACKNOWLEDGED = Set{"wait", "cnt", "count", "resultcnt", "rowcnt", "icon", "text", "class", "type", "kind", "level", "severity", "callbacktype",
                           "navtabid", "forwardurl", "rel", "confirmmsg", "duration", "position", "tone", "style", "action"}
        TELLS = Set{"message", "msg", "data", "text", "resultmsg", "resultmessage"}
        DID   = Utf8.tolerant(/\b(?:saved|updated|deleted|removed|added|created|sent|submitted|approved|changed|cancell?ed|shipped)\b|저장|삭제|수정|등록|변경|保存|删除|更新|添加|修改|登録|変更|削除/i)

        # Whether one of `values` stands in it, in any spelling that JSON has for a letter.
        def says_any?(values : Array(String)) : Bool
          return true if values.any? { |value| @text.includes?(value) }
          text = json.try(&.to_json) || return false
          values.any? { |value| text.includes?(value.to_json[1...-1]) }
        end

        # Whether it has a member `name` that says `value`, outside of its lists: `{"role":2}`.
        def member?(name : String, value : String) : Bool
          json.try { |parsed| member?(parsed, name.downcase.delete("-_"), value) } || false
        end

        private def member?(held : JSON::Any, name : String, value : String) : Bool
          members = held.as_h? || return false
          members.any? { |key, inner| (key.downcase.delete("-_") == name && (inner.as_s? || inner.to_json) == value) || member?(inner, name, value) }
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

        # The very same text as `other` before it, with no time in it that moved and no number but one that reading
        # moves (`"views":1201`).
        def unchanged?(other : CsrfAnswer) : Bool
          status == other.status && CsrfAnswer.moved(other.@text, @text).try(&.all?(Moved::Seen)) == true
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
          cookies.each { |name, (value, _)| said << "#{name}=#{folded(readable(value).gsub(VARIES, "\\1*"))}" if NOTICE.matches?(name) }
          said.sort!
        end

        # A message that a framework keeps as JSON in base64 (`flash=eyJlcnJvciI6…`), signed or not, would else be
        # folded like a generated value.
        private def readable(value : String) : String
          URI.decode(value).scrub.gsub(JSON_BASE64) do |run|
            text = Base64.decode_string(run)
            text.valid_encoding? ? text : run
          rescue Base64::Error
            run
          end
        end

        # `{"`, `["`, `[[` and `[{`, up to a signature.
        JSON_BASE64 = /(?<![\w+\/-])(?:ey[I-L]|Wy[I-L]|W1[s-v]|W3[s-v])(?:[\w+\/]++|-(?!-))*+/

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

        # `other` came before it.
        private def same?(other : CsrfAnswer) : Bool
          return false unless status == other.status && whole? && other.whole? && CsrfAnswer.alike?(other.place, place)
          mine, theirs = words, other.words
          mine && theirs ? CsrfAnswer.alike?(theirs, mine) : measured.same_shape?(other.measured)
        end

        # How far a number moves between two requests that do the same: a count, the number of a document.
        MAX_STEP = 20
        # And how many of them do.
        MAX_MOVED = 64

        # What a number that moved says: that somebody looked, that there is more of something, or a new record.
        enum Moved
          Seen
          Count
          Record
        end

        # The names of such numbers. All others may say how it went (`"data":1`).
        LOOKS   = "views?|hits?|visits?|visitors|online|active|queued?|pending|unread|downloads|members|subscribers|remaining|left|quota|usage|used"
        THINGS  = "#{LOOKS}|likes?|votes?|stock|points?|credits?|score|karma|followers|following|shares|comments|replies|items|balance|available"
        SEEN    = Utf8.tolerant(/(?:\A|[^A-Za-z]|(?<=[a-z])(?=[A-Z]))(?i:#{LOOKS}|total|size|ms|millis)\z|(?i:view|hit|visit|read|download)_?(?i:counts?|cnt|total)\z/)
        COUNTS  = Utf8.tolerant(/(?:\A|[^A-Za-z]|(?<=[a-z])(?=[A-Z]))(?i:counts?|cnt|total|qty|quantity|size|ms|millis|#{THINGS})\z/)
        NUMBERS = Utf8.tolerant(/(?:\A|[^A-Za-z]|(?<=[a-z])(?=[A-Z]))(?i:id|no|nr|num(?:ber)?|seq|order|invoice|ticket|ref(?:erence)?|post|article|thread|topic|comment|position|rank)\z/)
        # And those that go down as well.
        LEFT = Utf8.tolerant(/(?i:balance|stock|remaining|left|available|credits?|points?|quota)\z/)
        # Members and parameters whose value says how it went, whatever letters it has (`"resultCd":"M0001"`).
        OUTCOMES = begin
          result = "(?:ret(?:urn)?|res(?:ult|ponse|p)?|rtn|rslt)(?:_?(?:no|num|cd|status|value|val|msg))?"
          says = "(?:msg|message|alert|popup|notice|menu|page|tab|screen|step)\\w*|reason|success|ok|type|kind|level|info|warn(?:ing)?|flash|toast|flag|ack|outcome|[a-z]"
          Utf8.tolerant(/(?:\A|[^A-Za-z]|(?<=[a-z])(?=[A-Z]))(?i:err\w*|fail\w*|\w*codes?|\w*cd|status\w*|state|#{result}|rc|#{says})\z/)
        end
        # The name in front of a number, and what its value says before it.
        MEMBER = Utf8.tolerant(/"([^"\\]{1,64})"\s{0,8}:\s{0,8}("?[^"]*)\z|[?&]([\w\-\[\].]{1,64})=([^&]*)\z/)
        # A word that gives a number another meaning: `/signup/step2`, `e1s2`, `Error 1001`, `/msg/11`.
        NAMES_IT = Utf8.tolerant(/(?:(?i:step|stage|phase|error|code|status|result|response|state|message|alert|notice)|(?<![A-Za-z])(?i:page|part|err|e|msg|type|level|option|case|reason|attempt|v|version))(?i: ?(?:no|number|id)\.?)?[-_ #.\/:]{0,3}\z|(?<![a-z])e\d+s\z/)
        # `/posts/hello-2`, `/posts/7.json`
        ONE_DIGIT = Utf8.tolerant(/[a-z]-\z|[a-z]{2}s\/\z/)
        # A number inside a sentence, with what it counts or numbers in front of it or behind it.
        AFTER_WORD = begin
          records = "orders?|invoices?|tickets?|receipts?|bookings?|reservations?|requests?|payments?|documents?|records?|posts?|articles?|threads?|topics?|ref(?:erence)?|number|nr|no"
          cjk = "주문|접수|예약|번호|订单|訂單|单号|编号|注文|予約|番号|受付"
          Utf8.tolerant(/(?:(?<![A-Za-z])(?i:#{records}|total|count|#{THINGS})\.?(?:<[^<>]{1,80}>)?[ #:]{1,3}|(?:#{cjk})(?:<[^<>]{1,80}>)?[ #:]{0,3}|#)(?:<[^<>]{1,80}>)?\z/)
        end
        BEFORE_WORD = Utf8.tolerant(/\A(?:<\/?[^<>]{1,80}>)?(?: (?i:people|users?|rows?|records?|products?|files?|messages?|results?|orders?|posts?|#{THINGS})(?![A-Za-z])| ?(?:건|개|명|회|원|점|件|個|个|人|次|条|枚|円|元|点))/)

        # Whether two texts are one but for numbers that went up a little from `before` to `after` (`"likes":12`,
        # `/orders/ORD-1043`).
        def self.alike?(before : String, after : String) : Bool
          before == after || !moved(before, after).nil?
        end

        # What the numbers say that moved, nil where anything else differs. By bytes, as a long text has many numbers.
        def self.moved(before : String, after : String) : Set(Moved)?
          kinds = Set(Moved).new
          a, b = before.to_slice, after.to_slice
          i = j = 0
          MAX_MOVED.times do
            same = shared(a + i, b + j)
            i += same
            j += same
            return kinds if i == a.size && j == b.size
            return nil unless digit?(a[i]?) || digit?(b[j]?)
            # The digits in front of the first that differs are the same.
            digits = (0...i).index { |back| !digit?(a[i - 1 - back]) } || i
            i -= digits
            j -= digits
            from, to = number(a, i), number(b, j)
            # A short one with a zero in front is a name (`RC-01`).
            return nil if from.starts_with?('0') && from.bytesize < 4
            kinds << (up?(from, to).try { |up| kind(a, i, i + from.bytesize, up) } || return nil)
            i += from.bytesize
            j += to.bytesize
          end
        end

        # How many bytes the two have in common from the start.
        private def self.shared(a : Bytes, b : Bytes) : Int32
          size = {a.size, b.size}.min
          (0...size).find { |i| a[i] != b[i] } || size
        end

        # Whether a number went up, nil for one that went far.
        private def self.up?(from : String, to : String) : Bool?
          x, y = from.to_i64? || 0_i64, to.to_i64? || 0_i64
          y > x if x > 0 && y > 0 && (y - x).abs <= MAX_STEP
        end

        private def self.digit?(byte : UInt8?) : Bool
          byte.try(&.unsafe_chr.ascii_number?) || false
        end

        private def self.number(bytes : Bytes, at : Int32) : String
          stop = (at...bytes.size).find { |i| !digit?(bytes[i]) } || bytes.size
          String.new(bytes[at...stop])
        end

        # What the number at `at` says, by the name in front of it and the words around it.
        private def self.kind(text : Bytes, at : Int32, stop : Int32, up : Bool) : Moved?
          front = String.new(text[{at - 200, 0}.max...at]).scrub
          return nil if NAMES_IT.matches?(front)
          # Of a few records, the number may as well be a code, unless it stands where names have one.
          many = stop - at > 1 || ONE_DIGIT.matches?(front)
          name, said = member_of(front)
          if name && !said.includes?(' ')
            member_kind(name, said, many) if up || LEFT.matches?(name)
          elsif up
            Moved::Record if name.nil? && address?(text) ? many && IN_PATH.matches?(front) : in_sentence?(front, text + stop, many)
          end
        end

        # In an address, the query and the fragment are members or say how it went, and `w12.jsp` is a page.
        private IN_PATH = Utf8.tolerant(/\A[^?#]*(?<!\p{L})\z/)

        # The member or the parameter that the text behind `front` belongs to, with what its value has in `front`.
        private def self.member_of(front : String) : {String?, String}
          found = MEMBER.match(front) || return {nil, ""}
          {found[1]? || found[3]? || "", (found[2]? || found[4]? || "").lchop('"')}
        end

        private def self.in_sentence?(front : String, behind : Bytes, many : Bool) : Bool
          (many && AFTER_WORD.matches?(front)) || BEFORE_WORD.matches?(String.new(behind[0, {100, behind.size}.min]).scrub)
        end

        private def self.address?(text : Bytes) : Bool
          text.size <= 4096 && String.new(text).scrub.matches?(/\A(?:https?:\/)?\/[^\s<>]*\z/)
        end

        # `said` is what the value has in front of the number: `ORD-`, and not `SCR` of a screen.
        private def self.member_kind(name : String, said : String, many : Bool) : Moved?
          numbers = NUMBERS.matches?(name)
          if said.each_char.any?(&.letter?)
            return (Moved::Record if many && !OUTCOMES.matches?(name) && (numbers || !said[-1].letter?))
          end
          return Moved::Seen if SEEN.matches?(name)
          COUNTS.matches?(name) ? Moved::Count : (Moved::Record if many && numbers && !OUTCOMES.matches?(name))
        end

        # The same message, no cookie that the capture did not get and none taken away.
        private def told_as?(captured : CsrfAnswer) : Bool
          mine, theirs = told, captured.told
          return false unless mine.size == theirs.size && theirs.zip(mine).all? { |before, after| CsrfAnswer.alike?(before, after) }
          cookies.all? { |name, (_, gone)| captured.cookies[name]?.try(&.[1]) == gone }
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
          ERRORS.includes?(name) && !no_error?(name, value, said)
        end

        # `{"error":{"code":0,"message":"success"}}` has none either.
        private def no_error?(name : String, value : JSON::Any, said : String) : Bool
          return true if NONE.includes?(said) || (ERROR_CODE.includes?(name) && NO_ERROR.matches?(said))
          members = value.as_h? || return false
          code = members.find { |key, _| key.downcase.in?("code", "errcode", "errno") } || return false
          return false if members.any? { |_, text| text.as_s?.try { |words| WENT_WRONG.matches?(words) } }
          NO_ERROR.matches?((code[1].as_s? || code[1].to_json).downcase)
        end
      end
    end
  end
end
