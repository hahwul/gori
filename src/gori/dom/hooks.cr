require "../media_type"
require "../proxy/codec/content_decode"
require "../proxy/codec/http1"
require "../proxy/page_hook"
require "../scope"
require "../store"
require "../url"
require "./csp"
require "./head"
require "./markup"
require "./report"
require "./script"

module Gori
  module Dom
    # The DOM hooks of one open project: whether they are on, which pages they take, and where
    # their reports go.
    #
    # Off whenever a project opens and never saved. They change what the browser is served, so
    # turning them on is the operator's act each time, and it needs an include rule: with none,
    # "in scope" would mean every site the browser visits.
    class Hooks < Proxy::PageHook
      # Reports taken and not stored yet, each up to `MAX_REPORT` bytes. A connection that brings
      # one more waits, so a page cannot fill memory with them.
      INBOX = 32

      private record Filed, scheme : String, host : String, port : Int32, body : Bytes

      getter script : Script

      def initialize(@scope : Scope, @store : Store, @script : Script = Script.new)
        @on = Atomic(Bool).new(false)
        @reports = Atomic(Int64).new(0_i64)
        @inbox = Channel(Filed).new(INBOX)
        @storing = false
        # Their pages were told they arrived, so a session that ends still stores them.
        @store.before_close { store_filed }
      end

      # Whether the operator turned the hooks on. `active?` also needs a scope to act in.
      def on? : Bool
        @on.get
      end

      # Turn the hooks on. False, and still off, when the scope includes nothing.
      def enable : Bool
        return false if @scope.include_count == 0
        @on.set(true)
        true
      end

      def disable : Nil
        @on.set(false)
      end

      # Reports stored since the project opened.
      def reports : Int64
        @reports.get
      end

      def active? : Bool
        @on.get && @scope.include_count > 0
      end

      def active_for_host?(host : String) : Bool
        active? && @scope.host_in_scope?(host)
      end

      def page(head : Bytes, scheme : String, host : String, port : Int32) : Proxy::PageHook::Page?
        return nil unless active_for_host?(host)
        # A folded or misspelled field is a test of its own, and an edit could change what it tests.
        return nil if Proxy::Codec::Http1.obfuscated_header?(head)
        request = Proxy::Codec::Http1.parse_request_head(head)
        return nil if request.malformed? || !request.method.in?("GET", "POST") || !navigation?(request)
        target = Url.origin_path(request.target)
        return nil unless @scope.matches_url?(Url.gate_url(scheme, host, target), host)
        Page.new(@script, Hooks.report_source(request.headers.get?("Host"), @script.path))
      end

      def report?(target : String) : Bool
        return false unless target.includes?(Script::PREFIX) # asked of every request (P6)
        Script.report_path?(Url.origin_path(target))
      end

      def report(target : String, scheme : String, host : String, port : Int32, body : Bytes) : Nil
        # Another session's token: the page was hooked before this project opened.
        return unless Url.origin_path(target) == @script.path && active_for_host?(host)
        @inbox.send(Filed.new(scheme, host, port, body))
        return if @storing
        @storing = true
        spawn(name: "gori-dom-reports") { store_filed }
      end

      # Store what the inbox holds, in order, and end. On a fiber of its own because a commit waits
      # for the captures queued before it, and over HTTP/2 the caller is the one fiber that reads
      # every stream of the connection (P6).
      private def store_filed : Nil
        loop do
          select
          when filed = @inbox.receive
            store(filed)
          else
            break
          end
        end
      ensure
        @storing = false # nothing yields between the empty inbox and here
      end

      private def store(filed : Filed) : Nil
        base = "#{filed.scheme}://#{Url.authority(filed.scheme, filed.host, filed.port)}"
        report = Report.parse(filed.body, base, @script.tag.size)
        return if report.empty?
        @store.record_dom_events(filed.host, report.entries)
        @store.record_page_routes(filed.scheme, filed.host, filed.port, report.routes, report.document)
        @reports.add(1_i64)
      rescue ex
        ::Log.warn(exception: ex) { "DOM hooks: a page report was not stored" }
      end

      # Whether the browser asked for this as a document, and not from a script of the page's.
      # `Sec-Fetch-Dest` says so on https and localhost. Over plain http the browser does not send
      # it, and only a navigation asks for XHTML by name.
      private def navigation?(request : Proxy::Codec::RawRequest) : Bool
        if dest = request.headers.get?("Sec-Fetch-Dest")
          return dest.strip.downcase.in?("document", "iframe", "frame")
        end
        accept = request.headers.get?("Accept") || return false
        accept.downcase.delete(' ').starts_with?("text/html,application/xhtml+xml")
      end

      # The CSP source expression for the report path. A host CSP cannot spell, such as an IPv6
      # literal, falls back to the page's own origin.
      def self.report_source(host : String?, path : String) : String
        host && host.matches?(/\A[A-Za-z0-9._-]+(?::\d{1,5})?\z/) ? "#{host}#{path}" : "'self'"
      end

      # One page request in flight.
      class Page < Proxy::PageHook::Page
        HOOKED = "DOM hooks were on. gori asked the origin for this page uncompressed and without " \
                 "conditional headers, and the browser got it with gori's script added, the script and " \
                 "its reports allowed in the Content-Security-Policy, and caching off. The response " \
                 "recorded here is the one the origin sent"
        MISSED = "DOM hooks were on, so gori asked the origin for this page uncompressed and without " \
                 "conditional headers, but it did not hook it: "

        def initialize(@script : Script, @report_source : String)
        end

        # Never a 304 either: it would leave the browser with the copy it cached before the hooks
        # were on.
        def request_head(head : Bytes) : Bytes
          Head.edit(head) do |name, value|
            case name
            when "accept-encoding"                    then "identity"
            when "if-none-match", "if-modified-since" then nil
            else                                           value
            end
          end
        end

        def takes?(head : Bytes) : Bool
          @taken = false
          @note = nil
          status = Proxy::Codec::Http1.parse_response_head(head).status
          return false if status < 200 || status.in?(204, 205) || 300 <= status < 400
          type = MediaType.of(head)
          case MediaType.essence(type)
          when "text/html"
          when "application/xhtml+xml" then return miss("it is XHTML, and one byte out of place stops an XML parser")
          else                              return false
          end
          if reason = refusal(head, status, type)
            return miss(reason)
          end
          @note = HOOKED
          @taken = true
        end

        def response_head(head : Bytes) : Bytes
          edited = Head.edit(head) do |name, value|
            if Csp::HEADERS.includes?(name)
              Csp.allow(value, @script.csp_hash, @report_source)
            elsif name == "cache-control"
              nil
            else
              value
            end
          end
          Head.add(edited, "Cache-Control: no-store")
        end

        def response_body(head : Bytes, body : Bytes) : Bytes
          if Markup.wide?(body)
            miss("it is UTF-16")
            return body
          end
          Markup.inject(body, @script.tag, declared: !charset(MediaType.of(head)).nil?) do |policy|
            Csp.allow(policy, @script.csp_hash, @report_source)
          end
        end

        def give_up(why : String) : Nil
          miss(why)
        end

        private def refusal(head : Bytes, status : Int32, type : String?) : String?
          if Proxy::Codec::ContentDecode.content_encoded?(head)
            "the origin compressed it although gori asked for it uncompressed"
          elsif status == 206
            "it is a partial response"
          elsif Proxy::Codec::Http1.lf_terminated_head?(head) || Proxy::Codec::Http1.obfuscated_header?(head)
            "its header lines are malformed, and an edit could change how the browser reads them"
          elsif attachment?(head)
            "the browser downloads it"
          elsif charset(type).try { |c| c.starts_with?("utf-16") || c.starts_with?("utf-32") }
            "it is #{charset(type)}"
          end
        end

        private def attachment?(head : Bytes) : Bool
          value = Proxy::Codec::Http1.parse_response_head(head).headers.get?("Content-Disposition")
          !!value && value.lstrip.downcase.starts_with?("attachment")
        end

        private def charset(type : String?) : String?
          type.try &.[/;\s*charset\s*=\s*"?([^\s";]+)/i, 1]?.try(&.downcase)
        end

        private def miss(why : String) : Bool
          @note = "#{MISSED}#{why}"
          @taken = false
        end
      end
    end
  end
end
