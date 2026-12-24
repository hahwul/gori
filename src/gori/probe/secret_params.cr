require "./passive/secret_in_url"

module Gori
  module Probe
    # Which request parameter names carry a per-session secret. One home for the active rules
    # that must leave such a value alone (`verbose_error`) or cannot replay it cross-site
    # (`websocket_origin_active`); the credential tiers are the passive `secret_in_url` rule's.
    module SecretParams
      # The last lines are page state a framework signs and refuses when one byte differs (ASP.NET,
      # JSF), which turns a probe away the same way.
      ANTI_CSRF_EXACT = Set{"_wpnonce", "authenticity_token", "__requestverificationtoken", "_token", "nonce",
                            "form_token", "form_key", "form_build_id", "sesskey", "_ajax_nonce", "jenkins-crumb", "wpedittoken",
                            "__viewstate", "__viewstategenerator", "__eventvalidation", "javax.faces.viewstate",
                            "jakarta.faces.viewstate"}

      def self.anti_csrf?(name : String) : Bool
        n = name.downcase
        return true if n.includes?("csrf") || n.includes?("xsrf") || ANTI_CSRF_EXACT.includes?(n)
        # Symfony names a field after its form: `registration[_token]`.
        n.ends_with?(']') && (open = n.rindex('[')) ? ANTI_CSRF_EXACT.includes?(n[open + 1...-1]) : false
      end

      def self.secret?(name : String) : Bool
        anti_csrf?(name) || Passive::SecretInUrl.credential_name?(name)
      end
    end
  end
end
