require "html"
require "./rule"
require "./cacheable_api"
require "./cookies"
require "./markup"
require "../../ascii_bytes"
require "../../import/xml_mini"
require "../../saml"
require "../../sign_in"
require "../../url"

module Gori
  module Probe
    module Passive
      # What a SAML login accepts, read off the `SAMLResponse` that a browser carries from the identity
      # provider to the application (category "headers"). The browser's owner can edit it on the way, so the
      # signature is all that says who signed in.
      #
      #   * `saml_unsigned_assertion`: neither the Response nor its Assertion is signed, and the application
      #     sent the browser on to somewhere that is neither an error nor a sign-in page. High when it set a
      #     session cookie on the way, which is a login as any user by editing one name. Medium without one, or
      #     when the way leads to the front page, where some send a login that failed.
      #   * `saml_weak_assertion` (Low): signed with SHA-1, or without the two limits that the Web Browser
      #     SSO profile asks for: an audience, without which another application's assertion works here,
      #     and an end (`NotOnOrAfter`), without which a copied one works for good.
      #
      # Going on is a redirect, or a page whose script or `<meta>` spells out the address it leads to: an answer
      # that is a page itself is as often the error, with the session cookie that any first request gets. So an
      # application that shows its own page there is missed.
      #
      # An encrypted assertion hides its own signature and limits, so nothing is said of one. A message the
      # application refused says nothing about it either.
      #
      # The finding keeps the endpoint's URL without its query, where the redirect binding has the message.
      class SamlWeakAssertion < Rule
        def info : RuleInfo
          RuleInfo.new("saml_weak_assertion", "SAML response weaknesses",
            "Flags a SAML login that accepts an unsigned response, and assertions signed with SHA-1 or without an audience or an expiry.",
            Category::HEADERS)
        end

        PARAM     = "SAMLResponse="
        PROTOCOL  = "urn:oasis:names:tc:SAML:2.0:protocol"
        ASSERTION = "urn:oasis:names:tc:SAML:2.0:assertion"
        SIGNATURE = "http://www.w3.org/2000/09/xmldsig#"
        LIMITS    = Import::XmlMini::Limits.new(max_bytes: 256 * 1024, max_nodes: 8192, max_depth: 64, max_ns_entries: 20_000)

        alias Node = Import::XmlMini::Node

        # Where an application sends a login that failed.
        class_getter failed : Regex { Utf8.tolerant(/error|fail|denied|invalid|unauth|not[ \-_]?(?:authori[sz]ed|signed|found|allowed)|forbidden|reject|expired(?!=(?:0|false))|(?:\ba |saml\/|sso\/)problem|went wrong|could not|no signature|(?<![a-z])bad[\-_ ](?:signature|assertion|request|response|credentials|login)/i) }
        class_getter nowhere : Regex { Utf8.tolerant(/log-?out[^\/=]{0,16}\z|\A(?:https?:\/\/[^\/]{1,255})?\/[45]0\d(?:\.\w{1,8})?\z|SAMLRequest=/i) }
        class_getter complains : Regex { Utf8.tolerant(/\balert\(|\berr(?:or)?\w{0,16}\s{0,4}[=:]\s{0,4}["'][^"']/i) }
        # Where a page's own script or `<meta>` leads by itself, not on a click.
        class_getter leads_to : Regex { Utf8.tolerant(/(?:(?<![\w.$\-"'])|(?<=onload=["'])|(?<=setTimeout\(["']))(?:(?:window|document|self|top|parent|opener)\.){0,3}location(?:(?:\.href)?\s{0,8}=\s{0,8}|\.(?:replace|assign)\(\s{0,8})["'`]([^"'`\r\n]{1,2048})|<meta\s(?=[^<>]{0,256}refresh)[^<>]{0,128};\s{0,8}url\s{0,8}=\s{0,8}["']?([^"'<>\s]{1,2048})/i) }
        class_getter anti_forgery : Regex { /csrf|xsrf/i }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless carries?(ctx) && (resp = ctx.response) && (landing = goes_on_to(ctx, resp))
          return unless response = message(ctx)
          assertions = response.elements(ASSERTION, "Assertion")
          return if assertions.empty? || response.element?(ASSERTION, "EncryptedAssertion")

          signatures = [response, *assertions].compact_map(&.element?(SIGNATURE, "Signature"))
          unsigned(ctx, resp, landing, acc) if signatures.empty? && !signed_apart?(ctx)
          weak(ctx, signatures, assertions, acc)
        end

        private def message(ctx : Context) : Node?
          # No browser compresses a form, and unpacking one costs more than it is worth.
          return if ctx.detail.request_body_truncated? || ctx.req.headers.has?("Content-Encoding")
          doc = Saml.from_flow(ctx.req.target, ctx.detail.request_head, ctx.detail.request_body, nil, nil)
          return unless doc && doc.param == "SAMLResponse" && doc.xml.bytesize <= LIMITS.max_bytes
          root = Import::XmlMini.parse(doc.xml, LIMITS)
          root if root.uri == PROTOCOL && root.local == "Response"
        rescue Gori::Error
          nil
        end

        private def carries?(ctx : Context) : Bool
          return true if ctx.req.target.includes?(PARAM)
          ctx.detail.request_body.try { |body| !AsciiBytes.index(body, PARAM.to_slice).nil? } || false
        end

        # The redirect binding signs the query, and SimpleSign a field of the form beside the message.
        private def signed_apart?(ctx : Context) : Bool
          return true if ctx.query_pairs.any? { |(name, _)| name == "Signature" }
          ctx.detail.request_body.try { |body| !AsciiBytes.index(body, "&Signature=".to_slice).nil? } || false
        end

        # The path that the answer sends the browser on to, nil when that is an error, a sign-in or nowhere. A
        # 307 or 308 has the browser post the message again, so nobody has read it yet.
        private def goes_on_to(ctx : Context, resp : Proxy::Codec::RawResponse) : String?
          location = case resp.status
                     when 301, 302, 303 then resp.headers.get?("Location")
                     when 200           then led_to(ctx)
                     end
          return if location.nil? || location.empty?
          location = Utf8.subject(location)
          path = Url.origin_path(location).partition(/[?#]/)[0]
          path unless {SamlWeakAssertion.failed, SamlWeakAssertion.nowhere}.any?(&.matches?(location)) || signs_in_at?(path, location)
        end

        # A sign-in page, by its path or by the route of a page that keeps it behind the `#` (`/app/#/login`).
        # `/sso/complete` only names the sign-in that is done.
        private def signs_in_at?(path : String, location : String) : Bool
          return true if SignIn.page?(path) && !path.matches?(/\/(?:complete|success|done|finish)(?:ed)?\/?\z/i)
          route = location.partition('#')[2].lchop('!')
          route = route.partition('?')[0]
          route.starts_with?('/') && SignIn.page?(route) && !route.matches?(/\/(?:callback|redirect|complete|success|done|finish)(?:ed)?\/?\z/i)
        end

        private def led_to(ctx : Context) : String?
          return unless (text = ctx.body_text) && (m = SamlWeakAssertion.leads_to.match(text))
          # `alert('Authentication failed'); location.href='/portal'`: nobody is told so that all went well.
          HTML.unescape(m[1]? || m[2]) unless SamlWeakAssertion.complains.matches?(text) || SamlWeakAssertion.failed.matches?(Passive.markup(text))
        end

        private def unsigned(ctx : Context, resp : Proxy::Codec::RawResponse, landing : String, acc : Array(Detection)) : Nil
          if landing != "/" && signs_in?(ctx, resp)
            add(ctx, acc, "saml_unsigned_assertion", "Unsigned SAML response accepted", Store::Severity::High, "a session cookie was set")
          else
            add(ctx, acc, "saml_unsigned_assertion", "Unsigned SAML response not refused", Store::Severity::Medium, "redirected on")
          end
        end

        private def signs_in?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          resp.headers.get_all("Set-Cookie").any? do |line|
            segments = Utf8.subject(line).split(';')
            CacheableApi.session_cookie?(segments[0]) && !SamlWeakAssertion.anti_forgery.matches?(segments[0].partition('=')[0]) &&
              !Cookies.deletion?(segments, ctx)
          end
        end

        private def weak(ctx : Context, signatures : Array(Node), assertions : Array(Node), acc : Array(Detection)) : Nil
          found = [] of String
          found << "SHA-1 signature" if signatures.any? { |signature| sha1?(signature) }
          found << "no Audience" unless assertions.all? { |assertion| audience?(assertion) }
          found << "no NotOnOrAfter" unless assertions.all? { |assertion| ends?(assertion) }
          return if found.empty?
          add(ctx, acc, "saml_weak_assertion", "SAML assertion is weakly protected", Store::Severity::Low, found.join(", "))
        end

        private def sha1?(signature : Node) : Bool
          return false unless info = signature.element?(SIGNATURE, "SignedInfo")
          methods = info.elements(SIGNATURE, "SignatureMethod")
          info.elements(SIGNATURE, "Reference").each { |reference| methods.concat(reference.elements(SIGNATURE, "DigestMethod")) }
          methods.any? { |method| method.attr?("Algorithm").try(&.ends_with?("sha1")) }
        end

        private def audience?(assertion : Node) : Bool
          return false unless conditions = assertion.element?(ASSERTION, "Conditions")
          conditions.elements(ASSERTION, "AudienceRestriction").any?(&.elements(ASSERTION, "Audience").any?(&.text.strip.presence))
        end

        private def ends?(assertion : Node) : Bool
          return true if assertion.element?(ASSERTION, "Conditions").try(&.attr?("NotOnOrAfter")).try(&.presence)
          subject = assertion.element?(ASSERTION, "Subject") || return false
          subject.elements(ASSERTION, "SubjectConfirmation").any? do |confirmation|
            confirmation.element?(ASSERTION, "SubjectConfirmationData").try(&.attr?("NotOnOrAfter")).try(&.presence)
          end
        end

        private def add(ctx : Context, acc : Array(Detection), code : String, title : String, severity : Store::Severity, evidence : String) : Nil
          url = Url.request_url(ctx.scheme, ctx.host, Url.origin_path(ctx.req.target).partition('?')[0], ctx.row.port)
          acc << Detection.new(code, Category::HEADERS, ctx.host, url, title, severity, evidence, ctx.fid)
        end
      end
    end
  end
end
