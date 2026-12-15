require "./scope_url"
require "./ip_fold"

module Gori
  # The ONE host-pattern dialect, shared by Scope's `host` rules (Scope::Rule#host_match?),
  # TLS passthrough, upstream rules and the project's Destination host gate. Shared
  # deliberately: a pattern the operator learned in one editor must mean the same thing in
  # another, and copies of the glob/suffix decision would be places to drift.
  #
  #   acme.test    → the host itself AND any subdomain (api.acme.test)
  #   *.acme.test  → a glob (File.match?) — matches subdomains but NOT the bare host
  #   ::1 / [::1]  → an IPv6 literal; bracketed and bare forms both match either form
  #
  # Matching is case-insensitive. Patterns are COMPILED once (see Compiled) because both
  # callers evaluate the same patterns repeatedly on the proxy hot path — per captured row
  # for scope and per destination dial for routing/passthrough.
  module HostPattern
    # The form both sides of a host match compare: a SURROUNDING bracket pair peeled, and every
    # TRAILING ROOT DOT stripped.
    #
    # Brackets, because an IPv6 host arrives bracketed on some URL paths and bare on the
    # CONNECT/tunnel path, and a pattern must reach both.
    #
    # The root dot, because `acme.test.` and `acme.test` are one name to every resolver and gori
    # captures the `Host:` bytes as they arrived — a browser sends the dot when the user types
    # one, which is exactly why the dotted spelling is a standing WAF/cache bypass. To a string
    # compare it was a different host, so `acme.test.` escaped a scope EXCLUDE, a TLS-passthrough
    # entry and an upstream route written for `acme.test`, each in the permissive direction; and a
    # pattern typed WITH the dot was a rule no request could ever match. `OverrideHost.key` folds
    # it on the host-override table and `Upstream.strip_root_dot` on the self-loop gate, both for
    # this reason — this is the third table and the one the other two cite.
    #
    # `rstrip` rather than `chomp`, like `OverrideHost.key`: the pathological `acme.test..` folds
    # too instead of leaving a dot behind that still matches nothing.
    #
    # A GLOB pattern is matched against the UN-bared text (see `matches_bare?`), so a glob typed
    # with a trailing dot stays a rule that matches nothing — exactly as a bracketed glob does,
    # and `Scope.sql_native_host?` keeps the SQL lens agreeing with it either way.
    #
    # An IPv4 address is compared as the address it dials (`IpFold`): `2130706433`, `0x7f000001`,
    # `127.1` and `[::ffff:127.0.0.1]` are all `127.0.0.1`, on both sides of the match, so an
    # exclude written for the quad holds against every spelling the resolver accepts.
    def self.bare(host : String) : String
      h = (host.starts_with?('[') && host.ends_with?(']')) ? host[1...-1] : host
      h = h.rstrip('.') if h.ends_with?('.')
      IpFold.fold(h)
    end

    # `host` lowercased — returning `host` ITSELF when lowering it would change nothing.
    #
    # `String#downcase` builds a fresh String unconditionally, and this runs on the proxy hot
    # path once per host rule per request (`Compiled#matches?`) — a captured host is very
    # nearly always already lowercase, so that copy was pure garbage. The scan answers the
    # same question the copy would: an ASCII byte outside `A-Z` is its own lowercase, so a
    # string holding neither an ASCII capital nor a byte >= 0x80 is unchanged by `downcase`,
    # and anything else (including every non-ASCII case-folding rule) falls through to it.
    def self.down(host : String) : String
      host.each_byte do |b|
        return host.downcase if (0x41_u8 <= b <= 0x5a_u8) || b >= 0x80_u8
      end
      host
    end

    # The form `Compiled#matches_bare?` compares against, for a caller testing ONE host
    # against several patterns (a Scope evaluation walks every include and every exclude).
    # `Compiled#matches?` does exactly this per pattern; hoisting it means the lowering and
    # the peel happen once per request rather than once per rule.
    def self.normalize(host : String) : String
      h = bare(down(host))
      # An internationalized name compares in its ASCII (punycode) form, the one a client puts in
      # SNI and `Host`, so a rule typed in Unicode and a request in punycode — or the reverse —
      # are one name. ASCII, the common case, is returned as it is.
      h.ascii_only? ? h : ScopeUrl.ascii(h)
    end

    # One pattern with its derived forms precomputed: the lowercased text, its bracket-free
    # host form, and whether it is a glob. Built once per pattern (a Scope::Rule is rebuilt
    # rather than edited in place; the passthrough list recompiles on assignment), so
    # `matches?` on the hot path only normalizes the HOST.
    struct Compiled
      getter raw : String
      # The lowercased pattern.
      getter down : String

      def initialize(@raw : String)
        @down = ScopeUrl.ascii(@raw.downcase)
        @bare = HostPattern.bare(@down)
        # The subdomain suffix, built ONCE. `matches_bare?` used to interpolate `".#{@bare}"`
        # on every call, so a non-glob host rule minted a String per request it was tested
        # against — on the proxy hot path, times every host rule in the scope.
        @dot_bare = ".#{@bare}"
        @glob = @down.includes?('*')
        # What a glob is matched against. A bracketed IPv6 glob (`[2001:db8::*]`) is peeled like
        # the exact arm: unpeeled, `File.match?` read the outer `[…]` as a character class and
        # the rule matched nothing, so as an EXCLUDE it let that whole range through. Only a
        # pair around something with a `:`, so a real class like `[a-z]*[0-9]` stays a class.
        @glob_text = @down.starts_with?('[') && @down.ends_with?(']') && @down.includes?(':') ? @bare : @down
      end

      # Match `host` in any form (mixed case, bracketed IPv6).
      def matches?(host : String) : Bool
        matches_bare?(HostPattern.normalize(host))
      end

      # Match a host ALREADY lowercased and bracket-stripped — the form to use when testing
      # one host against many patterns, so the normalization happens once per host.
      def matches_bare?(host : String) : Bool
        if @glob
          # File.match? raises on a malformed glob; treat that as non-matching so an operator's
          # typo can never unwind onto the proxy hot path (mirrors SQLite GLOB's tolerance,
          # which is what keeps the live scope lens and the History SQL view consistent).
          begin
            File.match?(@glob_text, host) ||
              (@glob_text.includes?(':') && IpFold.expanded_v6(host).any? { |h| File.match?(@glob_text, h) })
          rescue File::BadPatternError
            false
          end
        else
          host == @bare || host.ends_with?(@dot_bare)
        end
      end
    end

    # Compile a list of raw patterns, dropping blanks. The caller keeps the result and
    # matches against it with `match`.
    def self.compile(patterns : Enumerable(String)) : Array(Compiled)
      patterns.compact_map { |p| p.strip.presence.try { |s| Compiled.new(s) } }
    end

    # The FIRST pattern `host` matches, or nil. Normalizes the host ONCE for the whole list
    # (see Compiled#matches_bare?), and keeps the winner — for a caller that has to NAME the
    # rule that fired, not just know one did (Settings.tls_passthrough? records it so the TUI
    # can point at the rule to remove).
    def self.match(compiled : Array(Compiled), host : String) : Compiled?
      return nil if compiled.empty?
      h = normalize(host)
      compiled.find(&.matches_bare?(h))
    end
  end
end
