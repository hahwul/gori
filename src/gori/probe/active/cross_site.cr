require "../passive/cacheable_api"
require "../secret_params"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # What a page of another site can have a visitor's browser send, for the rules about CSRF.
      module CrossSite
        ORIGIN = "https://gori-csrf-probe.example"

        # What a browser adds to a request of its own accord.
        BROWSER_HEADERS = Set{"host", "user-agent", "cookie", "accept-language"}

        # The headers of a link that is followed, which is what takes `SameSite=Lax` cookies along.
        NAVIGATION = ["Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                      "Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document"]

        # A header that holds a credential, unless it is a CSRF token. An author or the index of a signed-in
        # account (`X-Goog-AuthUser`) is none.
        CREDENTIAL = /auth(?!or(?!i[sz])|user)|token|secret|session|credential|jwt|api[-_]?key|access[-_]?key/i
        # A CSRF token that `SecretParams` does not know, as ASP.NET Core and Nextcloud name theirs.
        ANTI_FORGERY = /forgery|request-?(?:verification-?)?token/i

        # Whether the cookies are what signs `req` in. With an `Authorization` or another credential header
        # beside them it has one that no other site can attach.
        def self.cookie_signs_in?(req : Proxy::Codec::RawRequest) : Bool
          return false unless req.headers.get_all("Cookie").any? { |line| line.split(';').any? { |crumb| session?(crumb) } }
          req.headers.none? { |header| credential?(header.name) && !header.value.strip.empty? }
        end

        # Whether anything in the captured request says who sent it. A server may refuse a question from
        # nobody that it answers a user, so a rule that asks once per endpoint asks for each of them.
        def self.signed_in?(detail : Store::FlowDetail) : Bool
          Proxy::Codec::Http1.parse_request_head(detail.request_head).headers.any? do |header|
            next header.value.split(';').any? { |crumb| session?(crumb) } if header.name.compare("cookie", case_insensitive: true) == 0
            credential?(header.name) && !header.value.strip.empty?
          end
        end

        # A `Cookie` line without the session, "" when nothing is left. The cookies of the edge and of
        # trackers stay: a bot check in front may ask for one.
        def self.without_session(line : String) : String
          kept = line.partition(':')[2].split(';').map(&.strip).reject { |crumb| crumb.empty? || Passive::CacheableApi.app_cookie?(crumb.to_slice) }
          kept.empty? ? "" : "Cookie: #{kept.join("; ")}"
        end

        # The name of a header or a field that holds an anti-CSRF token.
        def self.anti_csrf?(name : String) : Bool
          SecretParams.anti_csrf?(name) || ANTI_FORGERY.matches?(name)
        end

        private def self.credential?(name : String) : Bool
          name = name.scrub
          name.compare("cookie", case_insensitive: true) != 0 && CREDENTIAL.matches?(name) && !anti_csrf?(name)
        end

        private def self.session?(crumb : String) : Bool
          Passive::CacheableApi.app_cookie?(crumb.to_slice) && !SecretParams.anti_csrf?(crumb.partition('=')[0].strip.scrub)
        end
      end
    end
  end
end
