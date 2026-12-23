module Gori
  module Dom
    # The smallest edit to a Content-Security-Policy that lets one inline script run and one path
    # be reported to. Everything the policy already said stays as it was written, so the page is
    # tested under the policy it shipped with.
    module Csp
      HEADERS = {"content-security-policy", "content-security-policy-report-only"}

      # `value` with `hash` (a `'sha256-…'` source) allowed to run and `report` (a source
      # expression) allowed to be contacted. The same string when it already allows both.
      #
      # One header may carry several policies, comma-joined, and all of them apply. A comma cannot
      # appear inside a source expression, so the split is exact.
      def self.allow(value : String, hash : String, report : String) : String
        value.split(',').map { |policy| allow_policy(policy, hash, report) }.join(',')
      end

      private def self.allow_policy(policy : String, hash : String, report : String) : String
        return policy if policy.blank?
        directives = policy.split(';')
        # A repeated directive is ignored after its first, so the first is the one to edit.
        script = find(directives, "script-src-elem") || find(directives, "script-src")
        fallback = find(directives, "default-src")
        edited = add(directives, script, fallback, "script-src", hash) { |sources| runs_inline?(sources) }
        reports = add(directives, find(directives, "connect-src"), fallback, "connect-src", report, &.any?(&.downcase.in?("'self'", "*")))
        edited || reports ? directives.join(';') : policy
      end

      # Add `source` to the directive at `at`, or to a new `name` directive that starts from what
      # `default-src` says. Nothing when neither exists (nothing is restricted) or the block says
      # the sources already allow it.
      private def self.add(directives : Array(String), at : Int32?, fallback : Int32?, name : String,
                           source : String, & : Array(String) -> Bool) : Bool
        from = at || fallback || return false
        sources = directives[from].split[1..]
        return false if yield sources
        # `'none'` beside another source is ignored by a browser, with a console warning.
        kept = sources.reject(&.downcase.==("'none'")) << source
        if at
          lead = directives[at][/\A\s*/]
          directives[at] = "#{lead}#{directives[at].split.first} #{kept.join(' ')}"
        else
          directives.pop if directives.last.blank?
          directives << " #{name} #{kept.join(' ')}"
        end
        true
      end

      # Whether an inline script with no nonce already runs under these sources. A hash must not
      # be added then: any hash or nonce in the list switches `'unsafe-inline'` off, and every
      # inline script of the page's own would stop (CSP3 §6.7.3.2).
      private def self.runs_inline?(sources : Array(String)) : Bool
        lower = sources.map(&.downcase)
        lower.includes?("'unsafe-inline'") && lower.none?(&.starts_with?(/'(?:strict-dynamic'|nonce-|sha(?:256|384|512)-)/))
      end

      private def self.find(directives : Array(String), name : String) : Int32?
        directives.index { |d| d.split(limit: 2).first?.try(&.compare(name, case_insensitive: true)) == 0 }
      end
    end
  end
end
