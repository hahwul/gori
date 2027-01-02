require "./rule"
require "./sri"

module Gori
  module Probe
    module Passive
      # A wildcard Flash/Silverlight cross-domain policy (category "cors"). `crossdomain.xml`
      # (Flash) and `clientaccesspolicy.xml` (Silverlight) grant OTHER origins read access to this
      # host's authenticated responses. A `domain="*"` / `uri="*"` grant means any site's plugin
      # content can read this origin's data with the user's cookies — the pre-CORS equivalent of
      # `Access-Control-Allow-Origin: *` with credentials.
      #
      # Judged on the RESPONSE BODY, not the URL: the policy is a risk wherever it is served, and a
      # body gate (the policy ROOT element) means a page that merely links to crossdomain.xml is
      # never flagged. Worth reporting though these plugins are near-dead — a live wildcard policy
      # is a standing misconfiguration and a signpost for a forgotten legacy surface.
      class OpenCrossDomainPolicy < Rule
        def info : RuleInfo
          RuleInfo.new("open_cross_domain_policy", "Permissive cross-domain policy",
            "Flags a Flash/Silverlight cross-domain policy that grants access to all origins " \
            "(domain=\"*\").",
            Category::CORS)
        end

        # Prefilter: the policy root element. An ordinary XML/HTML body never carries it, so the
        # wildcard scan is skipped for essentially all traffic. It opens on the literal both names
        # end in and looks back for the rest: opening on `<` made every tag of a page a start to
        # try (13.5µs over an 18 KB page, 0.5µs this way).
        class_getter root : Regex { Utf8.tolerant(/-policy\b(?<=<cross-domain-policy|<access-policy)/i) }

        # The policy is the whole body, where an article or a script quotes one.
        class_getter opening : Regex { Utf8.tolerant(/\A\x{FEFF}?\s*+(?:<\?[\w\-]++[^>]{0,200}+>\s*+|<!DOCTYPE\b[^>\[]{0,400}+(?:\[[^\]]{0,4000}+\]\s*+)?+>\s*+|<!--(?:[^\-]++|-(?!->))*+-->\s*+)*+<(?:cross-domain|access)-policy\b/i) }

        # A wildcard grant in either dialect: Flash `<allow-access-from domain="*">` /
        # `<allow-http-request-headers-from domain="*">`, or Silverlight `<domain uri="*">`. The
        # value must be exactly `*` (closing quote right after), so a `domain="*.example.com"`
        # subdomain grant is not read as fully open.
        class_getter wildcard : Regex { Utf8.tolerant(/<(?:allow-access-from|allow-http-request-headers-from)\b[^>]*\bdomain\s*=\s*["']\*["']|<domain\b[^>]*\buri\s*=\s*["'](?:https?:\/\/)?\*["']/i) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response && ctx.sieve.may?(OpenCrossDomainPolicy.root)
          text = ctx.body_text
          return if text.nil? || !OpenCrossDomainPolicy.root.matches?(text) || !OpenCrossDomainPolicy.opening.matches?(text)
          # A commented-out grant is not one: sample policies ship `<allow-access-from domain="*"/>`
          # in a comment under a live `permitted-cross-domain-policies="none"`.
          return unless OpenCrossDomainPolicy.wildcard.matches?(text.gsub(Sri.comment, ""))
          acc << Detection.new("open_cross_domain_policy", Category::CORS, ctx.host, ctx.url,
            "Cross-domain policy allows all origins", Store::Severity::Medium,
            "wildcard domain in cross-domain policy", ctx.fid)
        end
      end
    end
  end
end
