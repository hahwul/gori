require "./passive/secret_in_url"

module Gori
  module Probe
    # Which request parameter names carry a per-session secret. One home for the active rules
    # that must leave such a value alone (`verbose_error`) or cannot replay it cross-site
    # (`websocket_origin_active`); the credential tiers are the passive `secret_in_url` rule's.
    module SecretParams
      ANTI_CSRF_EXACT = Set{"_wpnonce", "authenticity_token", "__requestverificationtoken", "_token", "nonce"}

      def self.anti_csrf?(name : String) : Bool
        n = name.downcase
        n.includes?("csrf") || n.includes?("xsrf") || ANTI_CSRF_EXACT.includes?(n)
      end

      def self.secret?(name : String) : Bool
        anti_csrf?(name) || Passive::SecretInUrl.credential_name?(name)
      end
    end
  end
end
