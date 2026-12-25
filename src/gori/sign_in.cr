require "./utf8"

module Gori
  # What a sign-in step or a denial page looks like from outside: the names its path goes by, and
  # the field its form has. Shared by Probe's Next.js middleware rule and Authorize.
  module SignIn
    # A path segment (extension dropped) that names a sign-in step or a denial page.
    SEGMENTS = Set{"login", "log-in", "log_in", "logon", "signin", "sign-in", "sign_in", "auth",
                   "authenticate", "authorize", "sso", "wp-login", "session", "sessions", "oauth", "oauth2", "saml",
                   "unauthorized", "unauthorised", "not-authorized", "forbidden", "denied",
                   "access-denied", "access_denied", "accessdenied", "no-access", "401", "403"}

    # The ones that are also ordinary directory names, so they say something only as the last
    # segment: `/auth/realms/x/auth` asks for a sign-in, `/auth/dashboard` need not.
    AMBIGUOUS = Set{"auth", "authorize", "session", "sessions", "oauth", "oauth2", "saml", "401", "403"}

    # The ones that also end the path of a record or a list (`/orders/403`, `/account/sessions`):
    # they count alone, or as an error page's name.
    ALONE      = Set{"401", "403", "session", "sessions"}
    ERROR_DIRS = Set{"error", "errors", "status"}

    # Other names a sign-in page goes by, as the end of a path.
    PAGE_NAME = /\A(?:(?:re|user|member|admin|account|customer|sso|web|mobile)[-_]?(?:login|logon|signin)|(?:login|logon|signin)[-_]?(?:form|page|view|main|index|required)|session[-_]?(?:expired|timeout|timedout|invalid)|(?:expired|invalid)[-_]?session)\z/

    class_getter password_field : Regex do
      Utf8.tolerant(/<input\b[^>]{0,512}\btype\s*=\s*["']?password\b/i)
    end

    # Does any segment of `path` name one?
    def self.path?(path : String) : Bool
      segments(path).any? { |seg| SEGMENTS.includes?(seg) }
    end

    # `path?`, with the ambiguous names counted only at the end of the path, and the longer names a
    # sign-in page has there.
    def self.page?(path : String) : Bool
      segs = segments(path).reject(&.empty?)
      return false if segs.empty?
      return true if segs.any? { |seg| SEGMENTS.includes?(seg) && !AMBIGUOUS.includes?(seg) }
      return true if segs.last.valid_encoding? && segs.last.matches?(PAGE_NAME)
      return false unless AMBIGUOUS.includes?(segs.last)
      !ALONE.includes?(segs.last) || segs.size == 1 || ERROR_DIRS.includes?(segs[-2])
    end

    private def self.segments(path : String) : Array(String)
      path.downcase.split('/').map(&.partition('.')[0])
    end
  end
end
