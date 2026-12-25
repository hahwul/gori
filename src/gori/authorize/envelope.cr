require "json"
require "../ascii_bytes"
require "../sign_in"
require "./refusal"

module Gori
  module Authorize
    # A short JSON answer read as an envelope: whether there is any data in it, and whether it says
    # that the request failed. A 2xx says neither.
    #
    # Data is every value the envelope's own fields do not account for, so a field nobody listed
    # counts as data and the verdict stays where the bytes alone put it.
    struct Envelope
      # An error, a message, and what a gateway adds about the request.
      FIELDS = Set{"code", "status", "statuscode", "statusmessage", "error", "errors", "errorcode", "errorcd",
                   "errorno", "errno", "errcode", "errortype", "errormessage", "errormsg", "errmsg",
                   "errordescription", "success", "successful", "issuccess", "issuccessful", "ok", "result",
                   "resultcode", "resultcd", "resultmsg", "resultmessage", "returncode", "returnmsg", "retcode", "retmsg",
                   "responsecode", "responsemessage", "rescode", "resmsg", "rspcode", "rspmsg", "message",
                   "msg", "reason", "detail", "extensions", "timestamp", "ts", "time", "servertime",
                   "requestid", "traceid", "correlationid", "transactionid", "redirect", "redirecturl",
                   "redirectto", "loginurl"}
      # Where a list stands, which an empty one has as well.
      PAGING = Set{"page", "pages", "pageno", "pagenum", "pagenumber", "pageindex", "pagesize", "perpage", "size",
                   "limit", "offset", "total", "totalcount", "totalpages", "totalelements", "totalitems",
                   "totalresults", "count", "number", "numberofelements", "first", "last", "empty", "next",
                   "prev", "previous", "hasnext", "hasprev", "hasprevious", "hasmore", "nextpage", "cursor",
                   "nextcursor", "links", "sort", "pageable", "took"}
      # The ones that hold a sum rather than a position.
      COUNTS = Set{"total", "totalcount", "totalelements", "totalitems", "totalresults", "count", "numberofelements"}
      # Paging that is a string: a token, or `id,desc`.
      TOKENS = Set{"next", "prev", "previous", "nextpage", "cursor", "nextcursor", "sort"}
      # A problem document's (RFC 9457) and Spring's: a record can have them too, so they count
      # only beside an error.
      PROBLEM = Set{"type", "title", "path", "instance", "exception", "trace"}

      SUCCESS_KEYS = Set{"success", "successful", "issuccess", "issuccessful", "ok"}
      ERROR_KEYS   = Set{"error", "errors", "errormessage", "errormsg", "errmsg", "errordescription"}
      # Of those, the ones that are there when nothing went wrong: `"errMsg":"OK"`.
      ERROR_TEXTS = Set{"errormessage", "errormsg", "errmsg"}
      CODE_KEYS   = Set{"code", "status", "statuscode", "errorcode", "errcode", "resultcode", "returncode",
                        "retcode", "responsecode", "rescode", "rspcode"}
      RESULT_KEYS = Set{"result", "status", "resultcode", "code"}
      # One level down, where some put all of the above.
      HEADERS = Set{"meta", "header", "head", "status", "result", "response"}

      FAILED = Set{"fail", "failed", "failure", "error", "ng", "nok", "denied", "rejected"}
      # What a `status` can say of a record: a loan that was rejected, an import that failed.
      STATES = Set{"failed", "failure", "denied", "rejected"}
      FINE   = Set{"", "0", "ok", "none", "null", "false", "success", "no error", "n/a"}
      GOOD   = Set{"successful", "succeeded", "true", "y", "s", "done", "complete", "completed", "normal", "정상", "성공"}
      BUSY   = Set{"429", "503", "too_many_requests", "rate_limited", "rate_limit_exceeded",
                   "service_unavailable", "throttled"}

      # No value in it at all: `[]`, `null`, `{"items":[],"total":0}`.
      getter? blank : Bool
      # It says the request failed, and holds no data.
      getter? failed : Bool
      # The failure is a load limit's.
      getter? busy : Bool
      # The failure says that the requester was not let in: with which code, or in words.
      getter refusal : String?

      def initialize(@blank, @failed = false, @busy = false, @refusal = nil)
      end

      # nil for a body that is no JSON, or too long to be an envelope.
      def self.read(body : Bytes) : Envelope?
        return nil if body.size > Refusal::ENVELOPE_MAX
        return nil unless {0x7b_u8, 0x5b_u8, 0x6e_u8}.includes?(body.find { |b| !AsciiBytes.whitespace?(b) }) # { [ n
        value = JSON.parse(Utf8.text(body))
        doc = fields(value) || return new(empty?(value))
        code = Refusal.stated_code(doc)
        failed = !code.nil? || (failure?(doc) && !succeeded?(doc))
        return new(false) if code.nil? && data?(doc, failed)
        said = texts(value)
        refusal = code.try { |c| "with error code #{c}" } || denial(doc, said, failed)
        failed ||= !refusal.nil?
        new(hollow?(doc) && !speaks?(doc), failed, busy: failed && said.any? { |text| busy_text?(text) }, refusal: refusal)
      rescue JSON::ParseException
        nil
      end

      # The fields of an object. JSON-RPC's `id` is the call's.
      def self.fields(value : JSON::Any) : Hash(String, JSON::Any)?
        doc = value.as_h? || return nil
        doc.has_key?("jsonrpc") ? doc.reject("jsonrpc", "id") : doc
      end

      def self.key(name : String) : String
        name.downcase.delete("_-")
      end

      private def self.empty?(value : JSON::Any) : Bool
        case raw = value.raw
        when Nil          then true
        when String, Hash then raw.empty?
        when Array        then raw.all? { |v| empty?(v) }
        else                   false
        end
      end

      # Is there a value no field of the envelope accounts for? Its own fields stand at the top or in a
      # header of it. Under any other name they are a record's: an issue has a `title` and a `message`.
      private def self.data?(doc : Hash(String, JSON::Any), failed : Bool, header : Bool = true) : Bool
        doc.any? do |name, value|
          field = key(name)
          next false if empty?(value) || (PAGING.includes?(field) && paging?(field, value))
          next false if header && failed && (PROBLEM.includes?(field) || ERROR_KEYS.includes?(field))
          if nested = value.as_h?
            data?(nested, failed, header && HEADERS.includes?(field))
          else
            !header || !FIELDS.includes?(field) || !value.as_a?.nil?
          end
        end
      end

      # A number, a link or a token, and not a book's `page` or a person's `first`.
      def self.paging?(field : String, value : JSON::Any) : Bool
        case raw = value.raw
        when String then raw.starts_with?('/') || raw.starts_with?('?') || raw.starts_with?("http") || (TOKENS.includes?(field) && !raw.includes?(' '))
        when Hash   then raw.all? { |name, nested| empty?(nested) || paging?(key(name), nested) }
        when Array  then raw.all? { |link| link.as_h?.try { |h| h.has_key?("rel") || h.has_key?("active") } || false }
        else             true
        end
      end

      # Does a field of the envelope itself hold something: a sum, a record's state, a sentence with a
      # number in it?
      private def self.speaks?(doc : Hash(String, JSON::Any)) : Bool
        doc.any? do |name, value|
          field = key(name)
          case raw = value.raw
          when Hash   then speaks?(raw)
          when Int64  then COUNTS.includes?(field) && raw != 0
          when String then says?(field, raw)
          else             false
          end
        end
      end

      private def self.says?(field : String, text : String) : Bool
        return state?(text) if RESULT_KEYS.includes?(field)
        return text.includes?('?') && !SignIn.page?(text.partition('?')[0]) if field.starts_with?("redirect") # a signed URL
        text_key?(field) && text.matches?(/\d{3}/)
      end

      private def self.text_key?(field : String) : Bool
        FIELDS.includes?(field) && (field.ends_with?("message") || field.ends_with?("msg") || field.in?("detail", "reason"))
      end

      # `SHIPPED`, and neither `ok` nor a code like `E200`.
      def self.state?(text : String) : Bool
        word = text.strip.downcase
        !(FINE.includes?(word) || GOOD.includes?(word) || FAILED.includes?(word) || word.matches?(/\A[a-z]{0,3}\d+\z/))
      end

      # Not for a success with a denial's words in it: "Password changed. Please log in again."
      private def self.denial(doc : Hash(String, JSON::Any), said : Array(String), failed : Bool) : String?
        return nil unless said.any? { |text| Refusal.denies?(text) }
        "with a denial" if failed || !(succeeded?(doc) || said.any? { |text| Refusal.carried_out?(text) })
      end

      # Is there a place for data with nothing in it? `{"status":"UP"}` has none.
      private def self.hollow?(doc : Hash(String, JSON::Any)) : Bool
        doc.empty? || doc.any? do |name, value|
          field = key(name)
          next false if PAGING.includes?(field) || (FIELDS.includes?(field) && field != "result")
          empty?(value) || value.as_h?.try { |nested| hollow?(nested) } || false
        end
      end

      def self.failure?(doc : Hash(String, JSON::Any), deep : Bool = true) : Bool
        doc.any? do |name, value|
          field = key(name)
          if nested = value.as_h?
            next true if ERROR_KEYS.includes?(field) && !empty?(value)
            next deep && HEADERS.includes?(field) && failure?(nested, false)
          end
          # A lone `{"code":403}` may be a door's.
          states_failure?(field, value) && (doc.size > 1 || !CODE_KEYS.includes?(field))
        end
      end

      private def self.succeeded?(doc : Hash(String, JSON::Any)) : Bool
        doc.any? { |name, value| SUCCESS_KEYS.includes?(key(name)) && value.raw == true }
      end

      private def self.states_failure?(field : String, value : JSON::Any) : Bool
        case raw = value.raw
        when Bool   then raw ? ERROR_KEYS.includes?(field) : SUCCESS_KEYS.includes?(field)
        when Array  then ERROR_KEYS.includes?(field) && raw.any? { |error| about_a_failure?(error) }
        when Int64  then raw != 0 && (field.in?("errcode", "errno", "errorno") || (CODE_KEYS.includes?(field) && 400 <= raw <= 599))
        when String then states_failure?(field, raw.strip.downcase)
        else             false
        end
      end

      # An entry of `errors`. One that has nothing to say is a row: `{"row":7,"email":"kim@acme.test"}`.
      private def self.about_a_failure?(error : JSON::Any) : Bool
        doc = error.as_h? || return !empty?(error)
        doc.each_key.any? { |name| FIELDS.includes?(key(name)) || PROBLEM.includes?(key(name)) || name == "description" }
      end

      private def self.states_failure?(field : String, word : String) : Bool
        return true if ERROR_KEYS.includes?(field) && !ERROR_TEXTS.includes?(field) && !FINE.includes?(word)
        return true if RESULT_KEYS.includes?(field) && FAILED.includes?(word) && !(field == "status" && STATES.includes?(word))
        return true if SUCCESS_KEYS.includes?(field) && (word == "false" || FAILED.includes?(word))
        CODE_KEYS.includes?(field) && !!word.match(/\A[45]\d\d\z/)
      end

      # Every string and number of a document that holds no data: they are all about the failure.
      private def self.texts(value : JSON::Any, found = [] of String) : Array(String)
        case raw = value.raw
        when String, Int64 then found << raw.to_s
        when Array         then raw.each { |v| texts(v, found) }
        when Hash          then raw.each_value { |v| texts(v, found) }
        end
        found
      end

      BUSY_TEXT = /\btoo many requests\b|\brate[- ]limit|\btry again (?:later|in \d)|\btemporarily unavailable\b|잠시 후 다시/i

      private def self.busy_text?(text : String) : Bool
        BUSY.includes?(text.downcase.tr("- ", "__")) || text.matches?(BUSY_TEXT)
      end
    end
  end
end
