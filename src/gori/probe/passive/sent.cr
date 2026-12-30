require "./context"
require "./credential_to_third_party"
require "../../url"

module Gori
  module Probe
    module Passive
      # What the rules on an application's own requests (`Context#app`) share.
      module Sent
        # A path that takes reports about the visitor: what stands in one describes, and decides nothing.
        class_getter report_path : Regex { /\/(?:collect|track(?:ing)?|analytics|beacons?|telemetry|metrics|rum|pixel|envelope|e|t|i)(?:\/v\d+)?\/?\z|[\/._-](?:analytics|telemetry|tracking|collector)[\/._-]/i }
        # One that also names what a calendar or a log viewer reads.
        class_getter event_path : Regex { /\/(?:events?|logs?)(?:\/v\d+)?\/?\z/i }
        class_getter report_body : Regex { Utf8.tolerant(/"(?:events"\s{0,4}:\s{0,4}\[|(?:anonymous_?id|write_?key|distinct_id|session_?replay|resource(?:Spans|Logs|Metrics))"\s{0,4}:)/i) }

        class_getter weak_body : Regex { Utf8.tolerant(/"event(?:_?(?:name|type))?"\s{0,4}:\s{0,4}"/i) }
        # A report names its event at the top, and a query or an order somewhere below.
        class_getter weak_name : Regex { /\A(?:\[\]\.)?event(?:_?(?:name|type))?\z/i }

        # Services that keep what an application knows of its visitors, beside those of `CredentialToThirdParty`.
        PROFILES = {"onesignal.com", "statsig.com", "statsigapi.net", "featureassets.org", "braze.com", "braze.eu", "iterable.com"}

        # Is the request a report to analytics or error tracking, somebody else's or the site's own?
        def self.report?(ctx : Context, *, named : Bool = true) : Bool
          return true if CredentialToThirdParty.outsider?(ctx.host) || PROFILES.any? { |name| ctx.host.downcase.ends_with?(name) }
          path = path(ctx)
          return true if report_path.matches?(path) || (ctx.req.method == "POST" && event_path.matches?(path))
          return false unless text = ctx.input_text
          report_body.matches?(text) || (named && weak_body.matches?(text) && ctx.inputs.any? { |input| weak_name.matches?(input.path) })
        end

        # A GraphQL request: `query` or `mutation` (nil when it brings no document), and its names.
        record Operation, kind : String?, names : String do
          # Does it only read? A client that sends the hash of a stored document sends no kind.
          def query? : Bool
            kind == "query" || (kind.nil? && names.matches?(/\A(?:get|list|fetch|find|search|load)/i))
          end
        end

        class_getter document : Regex { /\A\s{0,64}(query|mutation|subscription)\b\s{0,16}(\w{0,64})[^{]{0,2048}\{\s{0,64}(\w{1,64})/ }

        def self.operation(inputs : Array(Context::Input)) : Operation?
          name = inputs.find(&.path.in?("operationName", "[].operationName")).try(&.value)
          m = inputs.find(&.path.in?("query", "[].query")).try { |input| document.match(input.value) }
          return unless name || m
          Operation.new(m.try(&.[1]), "#{name}/#{m.try(&.[2])}/#{m.try(&.[3])}")
        end

        # Without the host, which stands in the request line of plain HTTP and is no word of the path.
        def self.path(ctx : Context) : String
          Gori::Url.origin_path(Utf8.subject(ctx.req.target)).partition('?')[0]
        end

        # `/Account/signUp` as `/account/sign-up`, for the rules that look for a word in an address.
        def self.plain(address : String) : String
          address.gsub(/(?<=[a-z0-9])(?=[A-Z])/, "-").downcase
        end

        # The path of the page that sent the request.
        def self.page(ctx : Context) : String?
          ctx.req.headers.get?("Referer").try { |page| Gori::Url.origin_path(Utf8.subject(page)).partition(/[?#]/)[0] }
        end

        class_getter address : Regex { /\A([a-z][a-z0-9+.\-]{0,20}:\/\/)(?:[^\/?#\s]{0,256}@)?(\[[^\]\s]{0,45}\]|[^\/?#:,;@\s]{0,253})(:\d{1,5}(?![^\/?#,;\s]))?(\/[^?#;\s]{0,512})?/i }

        # An address as a finding may show it: no login, no query, no fragment, nothing behind a `;`, where SQL
        # Server has its password. An `@` further on may end a password that holds a `/`, so the host is all
        # that is left then.
        def self.shown(url : String) : String
          return "" unless m = address.match(url)
          m[4]?.try(&.includes?('@')) ? "#{m[1]}#{m[2]}" : "#{m[1]}#{m[2]}#{m[3]?}#{m[4]?}"
        end

        # Did the server take the request?
        def self.taken?(ctx : Context) : Bool
          ctx.response.try { |resp| (200..399).includes?(resp.status) } || false
        end

        LONGEST_NAME = 64

        # In lower case, without what separates its words. Empty for a name longer than anybody gives one:
        # the rules look for a word at every place in it, for each of up to 2000 values.
        def self.bare(name : String) : String
          return "" if name.bytesize > LONGEST_NAME
          name.downcase.delete("_\\- .")
        end
      end
    end
  end
end
