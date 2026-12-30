require "json"
require "uri"
require "./csrf_answer"
require "../passive/json_objects"
require "../../sign_in"
require "../../utf8"

module Gori
  module Probe
    module Active
      # Whether the page of a 2xx holds data. Many an API answers a refusal with a 200 as well
      # (`{"code":401,"message":"…"}`, `{"resultCode":"E401",…}`, a sign-in form), and one that has nothing for
      # its caller sends an empty list with everything about its pages around it.
      #
      # Read from the names of the members, since the messages come in every language. Where a name says
      # neither (a version, a title, a flag), this says no: a finding needs data.
      module ServedData
        # A longer one is no message.
        SHORT = 8192
        # As text.
        SHORT_TEXT = 2048

        def self.held?(page : String) : Bool
          page = page.scrub unless page.valid_encoding?
          text = page.lchop('\uFEFF').sub(Passive::JsonObjects.guard, "").strip
          return false if text.empty? || SignIn.password_field.matches?(text)
          return true if text.bytesize > SHORT
          if json = json_of(text)
            return structure?(json) && holds?(json)
          end
          text.bytesize > SHORT_TEXT || !(text.starts_with?('<') ? turned_away?(text) : REFUSAL.matches?(heading(text)))
        end

        private def self.turned_away?(markup : String) : Bool
          REFUSAL.matches?(markup) || FAULT.matches?(markup) || sends_to_sign_in?(markup) || only_script?(markup)
        end

        # A table says what its columns are first, and may hold any words below.
        private def self.heading(text : String) : String
          TABLE.matches?(text) ? text.each_line.first : text
        end

        TABLE = Utf8.tolerant(/\A[^\n]*[,;|\t][^\n]*\n/)

        private def self.json_of(text : String) : JSON::Any?
          JSON.parse(text)
        rescue JSON::ParseException
          nil
        end

        private def self.holds?(json : JSON::Any) : Bool
          if list = json.as_a?
            list.any? { |item| holds?(item) }
          elsif members = json.as_h?
            return false if empty_list?(members)
            said = members.compact_map { |name, value| plain(name) if member?(name, value, members) }
            !(said.empty? || (failed?(members) && refusal?(said, members)))
          else
            !json.raw.in?(nil, true, false, 0_i64) && !json.as_s?.try(&.blank?)
          end
        end

        private def self.member?(name : String, value : JSON::Any, members : Hash(String, JSON::Any)) : Bool
          key = plain(name)
          return false if name.starts_with?('@') || AROUND.includes?(key) || !holds?(value)
          return structure?(key, value, members) if structure?(value)
          return !told?(members) && members.each_value.none?(&.as_a?) if TOTALS.includes?(key) # `{"total":5120}`, no list beside it
          value.as_s?.try { |text| sign_in?(text) } ? false : said?(key, value, members)
        end

        private def self.structure?(value : JSON::Any) : Bool
          !(value.as_a? || value.as_h?).nil?
        end

        # A list or an object with something in it. It may be about what went wrong.
        private def self.structure?(key : String, value : JSON::Any, members : Hash(String, JSON::Any)) : Bool
          return log?(value) && !told?(members, besides: ERRORS) if ERRORS.includes?(key)
          !(DETAILS.includes?(key) && went_wrong?(members))
        end

        # A list of errors that others had (`{"errors":[{"id":1,"user":"kim","stack":"…"}]}`).
        private def self.log?(value : JSON::Any) : Bool
          value.as_a?.try(&.any? do |item|
            item.as_h?.try(&.each_key.any? do |name|
              key = plain(name)
              !(CsrfAnswer::DETAILS.includes?(key) || CsrfAnswer::ENVELOPE.includes?(key) || OUTCOME.matches?(key))
            end)
          end) || false
        end

        # A string or a number.
        private def self.said?(key : String, value : JSON::Any, members : Hash(String, JSON::Any)) : Bool
          if ADDRESS.includes?(key)
            # The front page is where a visitor is sent.
            return !told?(members) && !went_wrong?(members, states: true) && (value.as_s?.try(&.matches?(DEEP)) || false)
          end
          # `"NOT_LOGIN"`
          return !(value.raw == 1_i64 || value.as_s?.try(&.matches?(/\A[A-Za-z_-]{1,32}\z/))) if key == "result"
          return false if PLACES.includes?(key) && !value.as_s?
          !(PAGING.includes?(key) || CsrfAnswer::ENVELOPE.includes?(key) || OUTCOME.matches?(key))
        end

        DEEP = /\A(?:(?:https?:)?\/\/[^\/?#]+\/[^\/?#]|\/[^\/?#]+\/[^\/?#]|\/[^\/?#]*\?.)/i

        # Whether the outcome is a failure, by `"success":false` or a word.
        private def self.failed?(members : Hash(String, JSON::Any)) : Bool
          members.any? do |name, value|
            key = plain(name)
            next true if SUCCESS.includes?(key) && value.raw.in?(false, 0_i64, "false")
            (key == "result" || OUTCOME.matches?(key)) && (value.as_s?.try(&.matches?(FAILED)) || false)
          end
        end

        # Whether an answer that failed holds nothing besides: `said` is what went wrong, or one more word next
        # to a message. An order, a job or a login of someone's may have failed, and has more to say.
        private def self.refusal?(said : Array(String), members : Hash(String, JSON::Any)) : Bool
          rest = said.reject { |key| key.in?("data", "result") || ERRORS.includes?(key) }
          rest.empty? || (rest.size == 1 && told?(members) && !identified?(members))
        end

        # Whether there is a message, and not that all is well.
        private def self.told?(members : Hash(String, JSON::Any), besides : Set(String)? = nil) : Bool
          members.any? do |name, value|
            key = plain(name)
            TELLS.matches?(key) && !besides.try(&.includes?(key)) && !value.raw.nil? && !well?(value)
          end
        end

        # Whether a code (with `states` a state as well), an error or a message says that something is wrong.
        private def self.went_wrong?(members : Hash(String, JSON::Any), states : Bool = false) : Bool
          failed?(members) || members.any? do |name, value|
            key = plain(name)
            next !(nothing?(value) || well?(value)) if key.in?("error", "errors")
            next false if structure?(value) || value.raw.nil?
            next REFUSAL.matches?(value.raw.to_s) if TELLS.matches?(key)
            outcome?(key, states) && !well?(value)
          end
        end

        private def self.outcome?(key : String, states : Bool) : Bool
          return OUTCOME.matches?(key) || key == "result" if states
          OUTCOME.matches?(key) && CODE.matches?(key)
        end

        private def self.well?(value : JSON::Any) : Bool
          !structure?(value) && GOOD.matches?(value.raw.to_s)
        end

        # A page of a list with nothing on it: whatever stands beside the list is about the pages. A record
        # has an empty list of its own (`{"id":7,"items":[]}`).
        private def self.empty_list?(members : Hash(String, JSON::Any)) : Bool
          lists = members.select { |name, value| (key = plain(name)) && LISTS.includes?(key) && (structure?(value) || !TEXTS.includes?(key)) }
          return false if lists.empty? || !lists.each_value.all? { |value| empty?(value) }
          !(members.has_key?("id") || members.has_key?("_id") || another_list?(members) ||
            (identified?(members) && members.count { |name, value| !structure?(value) && member?(name, value, members) } > 1))
        end

        private def self.empty?(value : JSON::Any) : Bool
          return true if nothing?(value)
          members = value.as_h? || return false
          empty_list?(members) || members.each_value.all? { |held| held.as_a?.try(&.empty?) || false }
        end

        private def self.nothing?(value : JSON::Any) : Bool
          value.raw.in?(nil, false) || value.as_a?.try(&.empty?) || value.as_h?.try(&.empty?) || value.as_s?.try(&.empty?) || false
        end

        private def self.another_list?(members : Hash(String, JSON::Any)) : Bool
          members.any? do |name, value|
            key = plain(name)
            next false if {LISTS, AROUND, ERRORS, DETAILS, SHAPE, CsrfAnswer::ENVELOPE}.any?(&.includes?(key))
            value.as_a?.try { |list| !list.empty? } || false
          end
        end

        # Whether something here has a number or a name of its own.
        private def self.identified?(members : Hash(String, JSON::Any)) : Bool
          members.any? { |name, value| IDENTITY.matches?(name) && !OF_THE_CALL.matches?(plain(name)) && !structure?(value) && holds?(value) }
        end

        private def self.sends_to_sign_in?(text : String) : Bool
          !ROWS.matches?(text) && (JUMP.match(text).try { |m| sign_in?(m[1]) } || false)
        end

        # A page that shows nothing: `<script>alert('…');history.back()</script>`, the shell of an application.
        private def self.only_script?(text : String) : Bool
          SCRIPT.matches?(text) && text.gsub(SCRIPT, "").gsub(/<[^<>]*>/, "").blank?
        end

        SCRIPT = Utf8.tolerant(/<script\b(?:[^<]++|<(?!\/script))*+<\/script\s*>/i)

        # Whether `text` is the address of a sign-in page.
        private def self.sign_in?(text : String) : Bool
          path = text[/\A(?:https?:\/\/[^\/?#\s]{1,255})?(\/[^?#\s]*)/i, 1]? || return false
          SignIn.page?(path)
        end

        private def self.plain(name : String) : String
          name.downcase.delete("-_.$")
        end

        # What an outcome is called: `code`, `errMsg`, `rt_cd`, `resultMessage`, `returnReasonCode`, `rspno`. Not
        # a word of its own in front (`zipCode`), but for a message.
        OUTCOME = begin
          of = "(?:errors?|result|response|resp|rsp|res|return|rtn|ret|rt|status|sub|biz|api|app|sys|service|svc|cmm|http|msg|reason)"
          /\A(?:#{of}{0,3}(?:code|cd|msg\d?|message|stat|status|reason|desc|description|text|txt)|#{of}{1,3}(?:no|num|type)|\w{1,40}(?:msg|message))\z/
        end
        FAILED  = /\A(?:fail|failure|failed|error|err|fault|ng|nok|denied|unauthori[sz]ed|forbidden|not[ _-]?(?:login|logged|auth)\w*)\z/i
        SUCCESS = Set{"success", "successful", "succeeded", "issuccess", "ok"}
        TELLS   = /msg|message|error|reason|detail|desc/
        # Of the outcomes, those that are codes.
        CODE = /(?:code|cd|no|num)\z/
        GOOD = /\A(?:0+|2\d\d|ok(?:ay)?|succ\w*|normal\b.*|정상.{0,20}|성공.{0,20}|.{0,8}成功|正常.{0,10}|[sy]0*|true|yes|none|no[ _-]?error|completed?|done)\z/i
        # Lists and objects about what went wrong, where something else tells of it.
        ERRORS = Set{"error", "errors", "validationerrors", "fielderrors", "extensions"}
        # The same where a code or a message says that something did.
        DETAILS = Set{"details", "detail", "messages", "metadata"}
        # What a record is known by, and not one call of the API.
        IDENTITY    = /\A(?:_?id|ID|uuid|key|email|name|user|user_?[nN]ame|login)\z|[a-z](?:Id|ID|No|Seq|Idx|Uuid)\z|[_-](?:id|no|seq|idx|uuid)\z/
        OF_THE_CALL = /\A(?:trace|span|request|req|correlation|log|message|msg|event|session|transaction|tx|tenant|client|app|page|err|error|result|res|return|ret)(?:id|no|seq|uuid)\z/
        # About the answer, not in it.
        AROUND = Set{"links", "meta", "pageable", "sort", "pagination", "paging", "pageinfo", "shards", "abp", "ttl", "redirect", "redirecturl",
                     "redirecturi", "loginurl", "jsonrpc", "object", "openapi", "warning", "deprecated"}
        LISTS = Set{"data", "items", "item", "results", "result", "records", "list", "rows", "content", "contents", "values", "value", "hits",
                    "docs", "entries", "elements", "objects", "nodes", "edges", "embedded", "body", "payload"}
        # Those that are a text as well: null and "" say nothing about the rest.
        TEXTS = Set{"content", "contents", "value", "values", "body", "item"}
        # Lists about the columns and filters of another one.
        SHAPE  = Set{"columns", "fields", "headers", "filters", "facets", "aggregations", "sorts", "orders", "tabs", "breadcrumbs"}
        TOTALS = Set{"total", "count", "totalcount", "totalelements", "totalitems", "totalresults", "totalrecords"}
        # The same as numbers. A message is from someone.
        PLACES = Set{"from", "to", "first", "last", "current", "size", "number"}
        PAGING = Set{"page", "pages", "limit", "offset", "perpage", "pagesize", "pageno", "pagenum", "pagenumber", "numofrows", "totalpages",
                     "totalpage", "currentpage", "lastpage", "nextpage", "prevpage", "hasmore", "hasnext",
                     "numberofelements", "took", "nextpagetoken", "nextcursor", "cursor"}
        ADDRESS = Set{"url", "uri", "path"}

        # An element that says what went wrong, and not that nothing did.
        FAULT = /<(?:\w+:)?(?:error|fault|err(?:or)?(?:msg|message)|(?:result|return|res|err(?:or)?)_?(?:code|cd))>\s*+(?!<\/|(?:0+|2\d\d|false|none|ok|success|normal)\b)/i

        # A page with content may have a way out in a script of its own.
        ROWS = Utf8.tolerant(/<(?:td|li|dd|input)\b/i)

        # A page that only goes on to another address.
        JUMP = Utf8.tolerant(/(?:\blocation(?:\.href)?\s*=\s*|\blocation\.(?:assign|replace)\(\s*|http-equiv=["']?refresh["']?[^<>]{0,80}\burl=)["']?([^"'\s<>]{1,300})/i)

        # In words, for an answer that is no JSON.
        REFUSAL = Utf8.tolerant(/\b(?:un-?authori[sz]ed|not authori[sz]ed|forbidden|(?:access|permission) denied|(?:log|sign)[ -]?in (?:is )?required|please (?:log|sign)[ -]?in|(?:not|must be) logged in|authentication (?:is )?required|unauthenticated|(?:session|token) (?:has |is )?(?:expired|invalid)|invalid (?:access )?token|no (?:api key|token|credentials)|deprecated|retired|no longer (?:supported|available)|not found|unsupported)\b|로그인(?:이|을|후|해| 후| 필요)|인증(?:이 ?(?:필요|만료|되지|유효|실패|안)|에 ?실패|되지| ?실패| ?필요| ?키)|권한(?:이|은)? ?(?:없|부족|필요)|접근.{0,6}(?:거부|제한|불가)|만료(?:되|된)|ログイン(?:し|が)|認証(?:が(?:必要|切れ|失敗|され)|に失敗|エラー)|権限が(?:な|ありませ|必要)|请先?登[录陆]|未登[录陆]|登[录陆](?:已|超时|失效)|(?:请先|請先)登入|未授[权權]|[无無][权權]|没有权限/i)
      end
    end
  end
end
